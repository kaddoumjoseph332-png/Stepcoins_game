import 'dart:convert';
import 'dart:ui' as ui;
import 'package:camera/camera.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:share_plus/share_plus.dart';

/// Stepcoins selfie studio. Captures with the device camera and lets the user
/// position their equipped avatar over the resulting selfie.
///
/// Full-resolution selfies stay on the device (unless explicitly shared).
/// A SMALL thumbnail can be saved privately in Firestore as the profile photo.
/// This is a no-billing prototype; use dedicated image storage for production.
class SelfieStudioScreen extends StatefulWidget {
  const SelfieStudioScreen({super.key, required this.equippedAvatar});

  final int equippedAvatar;

  @override
  State<SelfieStudioScreen> createState() => _SelfieStudioScreenState();
}

class _SelfieStudioScreenState extends State<SelfieStudioScreen> {
  final GlobalKey _pictureKey = GlobalKey();
  final ImagePicker _picker = ImagePicker();
  Uint8List? _selfieBytes;
  bool _working = false;
  double _avatarX = .62;
  double _avatarY = .55;
  double _avatarScale = 1;

  int get _tier => widget.equippedAvatar.clamp(0, 19).toInt();
  String get _avatarAsset =>
      'assets/avatars/tier_${_tier.toString().padLeft(2, '0')}.png';

  Future<void> _takeSelfie() async {
    if (_working) return;
    setState(() => _working = true);
    try {
      Uint8List? bytes;
      if (kIsWeb) {
        // image_picker does not reliably open a live camera on desktop Chrome.
        // The camera package supports a real webcam preview in web browsers.
        bytes = await Navigator.of(context).push<Uint8List>(
          MaterialPageRoute(
            builder: (_) => const _WebSelfieCameraScreen(),
          ),
        );
      } else {
        final shot = await _picker.pickImage(
          source: ImageSource.camera,
          preferredCameraDevice: CameraDevice.front,
          maxWidth: 1600,
          imageQuality: 90,
        );
        bytes = await shot?.readAsBytes();
      }
      if (!mounted || bytes == null) return;
      setState(() {
        _selfieBytes = bytes;
        _avatarX = .62;
        _avatarY = .55;
        _avatarScale = 1;
      });
    } catch (e) {
      _message('Could not open the camera: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _choosePhoto() async {
    if (_working) return;
    setState(() => _working = true);
    try {
      final photo = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        imageQuality: 90,
      );
      if (photo == null) return;
      final bytes = await photo.readAsBytes();
      if (!mounted) return;
      setState(() {
        _selfieBytes = bytes;
        _avatarX = .62;
        _avatarY = .55;
        _avatarScale = 1;
      });
    } catch (e) {
      _message('Could not choose a picture: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
  }

  Future<Uint8List> _renderSelfie() async {
    if (_selfieBytes == null) {
      throw StateError('Take a selfie first.');
    }
    await WidgetsBinding.instance.endOfFrame;
    final renderObject = _pictureKey.currentContext?.findRenderObject();
    if (renderObject is! RenderRepaintBoundary) {
      throw StateError('The selfie preview is not ready.');
    }
    final ui.Image image = await renderObject.toImage(pixelRatio: 2);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Could not export this selfie.');
      return data.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  Future<void> _saveGallery() async {
    if (_working || _selfieBytes == null) return;
    setState(() => _working = true);
    try {
      if (kIsWeb) {
        throw StateError('Gallery saving is available in the Android app.');
      }
      final bytes = await _renderSelfie();
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putImageBytes(bytes);
      _message('Selfie saved to your phone gallery!');
    } catch (e) {
      _message('Could not save your picture: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _shareSelfie() async {
    if (_working || _selfieBytes == null) return;
    setState(() => _working = true);
    try {
      final bytes = await _renderSelfie();
      await SharePlus.instance.share(ShareParams(
        text: 'My Stepcoins adventure 🪙',
        files: [XFile.fromData(bytes,
            mimeType: 'image/png', name: 'stepcoins_avatar_selfie.png')],
      ));
    } catch (e) {
      _message('Could not share the selfie: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  /// A tiny JPEG thumbnail fits Firestore's 1 MiB document limit and the
  /// additional conservative 100k-character security-rule cap.
  /// It is stored privately in profilePhotos/{uid}, never in users/{uid},
  /// so existing XP and user-profile write protections remain intact.
  Future<String> _smallProfileImage(Uint8List original) async {
    for (final size in [256, 192, 144]) {
      for (final quality in [65, 45, 30]) {
        final compressed = await FlutterImageCompress.compressWithList(
          original,
          minWidth: size,
          minHeight: size,
          quality: quality,
          format: CompressFormat.jpeg,
        );
        final encoded = base64Encode(compressed);
        if (encoded.length < 100000) return encoded;
      }
    }
    throw StateError('The image is too large for a profile thumbnail.');
  }

  Future<void> _setProfilePicture() async {
    if (_working || _selfieBytes == null) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      _message('Please sign in to save a profile picture.');
      return;
    }
    setState(() => _working = true);
    try {
      final pngBytes = await _renderSelfie();
      final thumbnail = await _smallProfileImage(pngBytes);
      await FirebaseFirestore.instance.collection('profilePhotos').doc(uid).set({
        'photoBase64': thumbnail,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      _message('Your Stepcoins profile picture has been updated!');
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      _message('Could not update your profile picture: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    const dark = Color(0xFF101E2C);
    const panel = Color(0xFF192A39);
    const blue = Color(0xFF369BFF);
    const mint = Color(0xFFB9F581);
    return Scaffold(
      backgroundColor: dark,
      appBar: AppBar(
        title: const Text('Selfie with my avatar',
            style: TextStyle(fontWeight: FontWeight.w900)),
        backgroundColor: dark,
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
              children: [
                const Text('Create your Stepcoins memory ✨',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900,
                        color: Colors.white)),
                const SizedBox(height: 7),
                const Text('Take a selfie, drag your avatar into place, then save, share, or use it as your profile photo.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: Color(0xFFB2C2D2))),
                const SizedBox(height: 18),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: panel,
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(color: blue.withValues(alpha: .55)),
                  ),
                  child: RepaintBoundary(
                    key: _pictureKey,
                    child: AspectRatio(
                      aspectRatio: 3 / 4,
                      child: LayoutBuilder(
                        builder: (context, c) {
                          final width = c.maxWidth;
                          final height = c.maxHeight;
                          return ClipRRect(
                            borderRadius: BorderRadius.circular(18),
                            child: Stack(children: [
                              Positioned.fill(
                                child: _selfieBytes == null
                                    ? Container(
                                        color: const Color(0xFF203B59),
                                        child: const Center(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(Icons.camera_alt_rounded,
                                                  size: 64, color: blue),
                                              SizedBox(height: 10),
                                              Text('Take a selfie to begin',
                                                  style: TextStyle(color: Colors.white)),
                                            ],
                                          ),
                                        ),
                                      )
                                    : Image.memory(_selfieBytes!, fit: BoxFit.cover),
                              ),
                              if (_selfieBytes != null)
                                Positioned(
                                  left: _avatarX * width,
                                  top: _avatarY * height,
                                  child: GestureDetector(
                                    onPanUpdate: (details) => setState(() {
                                      _avatarX = (_avatarX + details.delta.dx / width).clamp(0.0, .78);
                                      _avatarY = (_avatarY + details.delta.dy / height).clamp(0.0, .70);
                                    }),
                                    child: Transform.scale(
                                      scale: _avatarScale,
                                      alignment: Alignment.topLeft,
                                      child: Container(
                                        width: 104,
                                        padding: const EdgeInsets.all(5),
                                        decoration: BoxDecoration(
                                          gradient: const LinearGradient(
                                            colors: [blue, Color(0xFF6D52E8)]),
                                          borderRadius: BorderRadius.circular(18),
                                          border: Border.all(color: Colors.white, width: 2),
                                          boxShadow: const [BoxShadow(
                                              color: Colors.black45, blurRadius: 12)],
                                        ),
                                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                                          ClipRRect(
                                            borderRadius: BorderRadius.circular(12),
                                            child: Image.asset(_avatarAsset,
                                                width: 92, height: 92,
                                                fit: BoxFit.cover),
                                          ),
                                          const SizedBox(height: 4),
                                          Text('TIER ${_tier + 1}',
                                              style: const TextStyle(fontSize: 10,
                                                  fontWeight: FontWeight.w900,
                                                  color: Colors.white)),
                                        ]),
                                      ),
                                    ),
                                  ),
                                ),
                              if (_selfieBytes != null)
                                const Positioned(
                                  bottom: 12,
                                  left: 12,
                                  child: Text('✦ STEPCOINS',
                                      style: TextStyle(fontWeight: FontWeight.w900,
                                          color: Colors.white, fontSize: 14,
                                          shadows: [Shadow(color: Colors.black,
                                              blurRadius: 6)])),
                                ),
                            ]),
                          );
                        },
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 15),
                FilledButton.icon(
                  onPressed: _working ? null : _takeSelfie,
                  icon: const Icon(Icons.camera_front_rounded),
                  label: Text(_selfieBytes == null ? 'TAKE SELFIE' : 'RETAKE SELFIE'),
                  style: FilledButton.styleFrom(
                    backgroundColor: blue,
                    foregroundColor: Colors.white,
                    minimumSize: const Size.fromHeight(54),
                  ),
                ),
                if (kIsWeb) ...[
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: _working ? null : _choosePhoto,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: const Text('Choose an existing photo instead'),
                  ),
                ],
                if (_selfieBytes != null) ...[
                  const SizedBox(height: 13),
                  Row(children: [
                    const Icon(Icons.zoom_out_map_rounded, color: mint),
                    const SizedBox(width: 10),
                    const Text('Avatar size', style: TextStyle(color: Colors.white)),
                    Expanded(child: Slider(
                      value: _avatarScale, min: .6, max: 1.6,
                      activeColor: mint,
                      onChanged: _working ? null : (v) => setState(() => _avatarScale = v),
                    )),
                  ]),
                  const SizedBox(height: 10),
                  Wrap(spacing: 10, runSpacing: 10, children: [
                    OutlinedButton.icon(
                      onPressed: _working ? null : _saveGallery,
                      icon: const Icon(Icons.download_rounded),
                      label: const Text('Save to Gallery'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _working ? null : _shareSelfie,
                      icon: const Icon(Icons.share_rounded),
                      label: const Text('Share'),
                    ),
                  ]),
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    onPressed: _working ? null : _setProfilePicture,
                    icon: const Icon(Icons.account_circle_rounded),
                    label: const Text('USE AS MY PROFILE PICTURE'),
                    style: FilledButton.styleFrom(
                      backgroundColor: mint,
                      foregroundColor: dark,
                      minimumSize: const Size.fromHeight(52),
                    ),
                  ),
                ],
                if (_working) ...[
                  const SizedBox(height: 14),
                  const Center(child: CircularProgressIndicator(color: mint)),
                ],
                const SizedBox(height: 16),
                const Text('Your photo is private by default. Sharing uses your phone\'s share menu. The account profile stores only a small thumbnail; it does not change your XP or avatar tier.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF9EADB9), fontSize: 11)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


/// Live webcam preview for Flutter Web. The camera plugin automatically
/// includes camera_web, and Chrome can access webcams on localhost / HTTPS.
class _WebSelfieCameraScreen extends StatefulWidget {
  const _WebSelfieCameraScreen();

  @override
  State<_WebSelfieCameraScreen> createState() => _WebSelfieCameraScreenState();
}

class _WebSelfieCameraScreenState extends State<_WebSelfieCameraScreen> {
  CameraController? _camera;
  bool _taking = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initializeCamera();
  }

  Future<void> _initializeCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        throw StateError('No webcam detected. Connect a webcam or choose a photo.');
      }
      final frontCameras = cameras.where(
        (camera) => camera.lensDirection == CameraLensDirection.front,
      );
      final selectedCamera = frontCameras.isEmpty
          ? cameras.first
          : frontCameras.first;
      final controller = CameraController(
        selectedCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );
      _camera = controller;
      await controller.initialize();
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _capture() async {
    final controller = _camera;
    if (controller == null || !controller.value.isInitialized || _taking) {
      return;
    }
    setState(() => _taking = true);
    try {
      final image = await controller.takePicture();
      final bytes = await image.readAsBytes();
      if (mounted) Navigator.of(context).pop(bytes);
    } catch (error) {
      if (mounted) setState(() => _error = 'Capture failed: $error');
    } finally {
      if (mounted) setState(() => _taking = false);
    }
  }

  @override
  void dispose() {
    _camera?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _camera;
    final ready = controller != null && controller.value.isInitialized;
    return Scaffold(
      backgroundColor: const Color(0xFF101E2C),
      appBar: AppBar(
        backgroundColor: const Color(0xFF101E2C),
        title: const Text('Stepcoins webcam'),
      ),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 650),
              child: Column(
                children: [
                  Expanded(
                    child: Center(
                      child: _error != null
                          ? Text(
                              _error!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.orangeAccent),
                            )
                          : !ready
                              ? const CircularProgressIndicator()
                              : ClipRRect(
                                  borderRadius: BorderRadius.circular(20),
                                  child: AspectRatio(
                                    aspectRatio: controller.value.aspectRatio,
                                    child: CameraPreview(controller),
                                  ),
                                ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (_error != null)
                    const Text(
                      'Check Chrome camera permissions and that no other app is using your webcam.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white70),
                    ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: ready && !_taking ? _capture : null,
                      icon: const Icon(Icons.camera_alt_rounded),
                      label: Text(_taking ? 'CAPTURING...' : 'CAPTURE SELFIE'),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF369BFF),
                        foregroundColor: Colors.white,
                        minimumSize: const Size.fromHeight(54),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
