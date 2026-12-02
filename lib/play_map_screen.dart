import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_compass/flutter_compass.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'multiplayer_match_screen.dart';
import 'player_chat_screen.dart';

const _navy = Color(0xFF101E2C);
const _panel = Color(0xFF192A39);
const _blue = Color(0xFF369BFF);
const _cyan = Color(0xFF66DAFF);
const _mint = Color(0xFFB9F581);
const _gold = Color(0xFFFFC85C);


// Keep these tier names aligned with DashboardScreen's 20 avatar portraits.
const _avatarNames = <String>[
  'Rookie', 'Walker', 'Explorer', 'Hiker', 'Trailblazer',
  'Adventurer', 'Ranger', 'Pathfinder', 'Navigator', 'Elite Hiker',
  'Legend', 'City Scout', 'Urban Trekker', 'Fitness Ranger',
  'Step Champion', 'Summit Guardian', 'Sunrise Runner',
  'Aurora Scout', 'Mystic Pathfinder', 'Stepcoins Master',
];

String _avatarAsset(int index) =>
    "assets/avatars/tier_${index.clamp(0, 19).toString().padLeft(2, '0')}.png";

/// Stepcoins: no-billing prototype.
/// - Real GPS + OpenStreetMap
/// - Locally generated GPS coins and persistent prototype XP in Firestore
/// - Firestore realtime approximate player presence and challenge invitations
///
/// IMPORTANT: coin rewards persist, but client-side GPS/coin locations are not
/// independently trusted. This is NOT anti-cheat secure for a public economy.
/// A trusted backend is needed before the game is publicly released.
class PlayMapScreen extends StatefulWidget {
  const PlayMapScreen({super.key});

  @override
  State<PlayMapScreen> createState() => _PlayMapScreenState();
}

class _Coin {
  const _Coin(this.id, this.location, this.createdAt, this.spawnCenter);
  final String id;
  final LatLng location;
  final DateTime createdAt;
  // Original position from which this coin was spawned. It never changes.
  final LatLng spawnCenter;
}

// A claimed coin gets a replacement *10 seconds after* Firebase confirms it.
// The old position is excluded from its replacement to keep the new location
// different. Other coins are never moved or expired by this scheduler.
class _PendingCoinRespawn {
  const _PendingCoinRespawn(this.dueAt, this.oldLocation);
  final DateTime dueAt;
  final LatLng oldLocation;
}

// Shared rules for ALL accounts. Each account receives a fresh, independent
// 100-coin board when the signed-in app session starts at its current location.
const _coinCount = 100;
const _minSpawnDistanceMeters = 20.0;
const _maxCoinDistanceMeters = 35000.0; // 35 kilometers
const _minCoinSeparationMeters = 25.0;
const _collectDistanceMeters = 10.0;
const _respawnDelay = Duration(seconds: 10);

// Distribution by radius: ensure some coins remain realistically walkable,
// while the farthest range extends to 35 km. These five bands total 100 coins:
// 20 in 20-250m; 25 in 250m-1km; 25 in 1-5km; 20 in 5-15km; 10 in 15-35km.
(double, double) _spawnBandForSlot(int slot) {
  if (slot < 20) return (20.0, 250.0);
  if (slot < 45) return (250.0, 1000.0);
  if (slot < 70) return (1000.0, 5000.0);
  if (slot < 90) return (5000.0, 15000.0);
  return (15000.0, 35000.0);
}

class _NearbyPlayer {
  const _NearbyPlayer({
    required this.uid,
    required this.name,
    required this.tier,
    required this.avatarIndex,
    required this.heading,
    required this.position,
    required this.distance,
  });
  final String uid;
  final String name;
  final String tier;
  final int avatarIndex;
  final double? heading;
  final LatLng position;
  final double distance;
}

enum _PeerAction { challenge, chat }

class _PlayMapScreenState extends State<PlayMapScreen>
    with TickerProviderStateMixin {
  final _db = FirebaseFirestore.instance;
  final _rng = math.Random();
  final _map = MapController();

  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat(reverse: true);

  // GPS prewarms in the signed-in dashboard even outside Play (requested ~1s). We animate
  // ONLY between accepted real fixes, never predict or invent extra walking.
  late final AnimationController _gpsAnimation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
  );
  LatLng? _gpsFrom;
  LatLng? _gpsTo;
  DateTime? _lastFollowFrame;

  // Compass changes independently of the GPS stream: rotating a stationary
  // phone updates the avatar without moving its latitude/longitude.
  final ValueNotifier<double?> _compassHeading = ValueNotifier<double?>(null);
  StreamSubscription<CompassEvent>? _compassSubscription;

  LatLng? get _visualPlayerPosition {
    final p = _position;
    if (p == null) return null;
    final from = _gpsFrom;
    final to = _gpsTo;
    if (from == null || to == null) return LatLng(p.latitude, p.longitude);
    final t = Curves.easeOutCubic.transform(_gpsAnimation.value);
    return LatLng(
      from.latitude + (to.latitude - from.latitude) * t,
      from.longitude + (to.longitude - from.longitude) * t,
    );
  }

  // Move the map in sync with the animated marker. Cap follow-camera work to
  // ~25fps; compass updates do not invoke this and never move the map.
  void _followAnimatedPosition() {
    if (!mounted || !_following || !_mapReady) return;
    final now = DateTime.now();
    if (_lastFollowFrame != null &&
        now.difference(_lastFollowFrame!).inMilliseconds < 40 &&
        !_gpsAnimation.isCompleted) return;
    final point = _visualPlayerPosition;
    if (point != null) {
      _lastFollowFrame = now;
      _map.move(point, _map.camera.zoom);
    }
  }

  void _startCompass() {
    _compassSubscription?.cancel();
    final stream = FlutterCompass.events;
    if (stream == null) return; // Web or a device without compass support.
    _compassSubscription = stream.listen((event) {
      if (!mounted) return;
      final sample = event.heading;
      if (sample == null || !sample.isFinite) return;
      final heading = (sample % 360 + 360) % 360;
      final old = _compassHeading.value;
      if (old == null) {
        _compassHeading.value = heading;
        return;
      }
      // Wrap through 0° by the short direction; a light smoothing filter
      // removes sensor chatter while staying responsive to phone rotation.
      final delta = (heading - old + 540) % 360 - 180;
      if (delta.abs() < 0.65) return;
      _compassHeading.value = (old + delta * 0.72 + 360) % 360;
    }, onError: (Object e) {
      debugPrint('Stepcoins compass unavailable: $e');
    });
  }

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _profileSubscription;
  StreamSubscription<Position>? _gpsSubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _nearbySubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _incomingSubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _outgoingSubscription;
  Timer? _presenceTimer;
  Timer? _respawnTimer;
  Timer? _claimCheckTimer;
  Timer? _peerExpiryTimer;
  Timer? _gpsFreshnessTimer;
  Position? _possibleGpsJump;

  Position? _position;
  bool _starting = true;
  bool _isDisposing = false;
  bool _mapReady = false;
  bool _following = true;
  bool _visible = true; // Fallback for profiles without a visibility preference.
  bool _visibilityLoaded = false; // Never publish before the saved setting loads.
  bool _visibilitySaving = false;
  bool _publishing = false;
  bool _claimInProgress = false;
  bool _sendingChallenge = false;
  DateTime? _lastChallengeSent;
  bool _inviteShowing = false;
  String _status = 'Locating your avatar…';
  String? _error;
  String _playerName = 'Explorer';
  int _equippedAvatar = 0;
  bool _outgoingInitialized = false;
  String? _activeMatchId;
  String? _resumableMatchId;
  String? _waitingChallengeId;
  // If the receiver accepts while the sender's waiting dialog is on screen,
  // hold the accepted snapshot until that dialog has finished closing.
  // Pushing a game route *above* the dialog would cause its pop to dismiss
  // the game instead of the dialog.
  Map<String, dynamic>? _acceptedWhileWaiting;
  final Set<String> _dismissedMatches = {};

  DateTime? _lastPublished;
  double? _lastPublishedHeading;
  LatLng? _lastPublishedPosition;
  LatLng? _initialCoinCenter; // Stable launch GPS anchor for this session.
  bool _boardInitialized = false;
  bool _processingRespawns = false;
  final List<_PendingCoinRespawn> _pendingRespawns = [];
  String? _nearbyCellKey;
  final List<_Coin> _coins = [];
  int _savedXp = 0;
  List<_NearbyPlayer> _peers = [];
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _rawPeers = [];
  final Set<String> _seenInvitations = {};
  final Set<String> _seenResponses = {};
  final Queue<({String id, Map<String, dynamic> data})> _pendingInvites = Queue();

  User? get _user => FirebaseAuth.instance.currentUser;
  DocumentReference<Map<String, dynamic>>? get _presenceRef =>
      _user == null ? null : _db.collection('locations').doc(_user!.uid);

  // Stable, randomized 10-15 meter displacement for this Play session.
  // The exact GPS reading is NEVER stored in the shared locations document.
  late final double _privacyDistance = 10 + _rng.nextDouble() * 5;
  late final double _privacyAngle = _rng.nextDouble() * 2 * math.pi;

  @override
  void initState() {
    super.initState();
    _gpsAnimation.addListener(_followAnimatedPosition);
    _startCompass();
    _listenForChallenges();
    _listenToEquippedAvatar();
    _start();
  }

  @override
  void dispose() {
    _isDisposing = true;
    _profileSubscription?.cancel();
    _gpsSubscription?.cancel();
    _compassSubscription?.cancel();
    _nearbySubscription?.cancel();
    _incomingSubscription?.cancel();
    _outgoingSubscription?.cancel();
    _presenceTimer?.cancel();
    _respawnTimer?.cancel();
    _claimCheckTimer?.cancel();
    _peerExpiryTimer?.cancel();
    _gpsFreshnessTimer?.cancel();
    // Best-effort removal; stale records are ignored after 35 seconds anyway.
    final ref = _presenceRef;
    if (ref != null) unawaited(ref.delete().catchError((Object _) {}));
    _pulse.dispose();
    _gpsAnimation.removeListener(_followAnimatedPosition);
    _gpsAnimation.dispose();
    _compassHeading.dispose();
    _map.dispose();
    super.dispose();
  }

  // Read the *equipped* avatar, not the most expensive unlocked tier.
  // This stream also updates the marker if the player changes avatars.
  void _listenToEquippedAvatar() {
    final uid = _user?.uid;
    if (uid == null) return;
    _profileSubscription = _db.collection('users').doc(uid).snapshots().listen(
      (snapshot) {
        if (!mounted || !snapshot.exists) return;
        final data = snapshot.data() ?? <String, dynamic>{};
        final rawXp = data['xp'];
        final xp = rawXp is num ? rawXp.toInt() : 0;
        final rawTier = data['equippedAvatar'];
        final selectedTier = (rawTier is num ? rawTier.toInt() : 0)
            .clamp(0, 19).toInt();
        final name = (data['displayName'] ?? _user?.displayName ?? 'Explorer')
            .toString().trim();
        final newName = name.isEmpty ? 'Explorer' : name.substring(0, math.min(40, name.length));
        final storedSettings = data['settings'];
        // A missing setting keeps the previous default. Explicit false is
        // always honored, including when Settings is changed on another phone.
        final savedVisible = storedSettings is Map
            ? storedSettings['visible'] != false
            : true;
        final visibilityChanged = !_visibilityLoaded || _visible != savedVisible;
        final profileChanged = selectedTier != _equippedAvatar ||
            newName != _playerName || xp != _savedXp;
        if (!visibilityChanged && !profileChanged) return;
        setState(() {
          _equippedAvatar = selectedTier;
          _playerName = newName;
          _savedXp = xp;
          _visibilityLoaded = true;
          _visible = savedVisible;
        });
        if (savedVisible) {
          // Includes turning the eye back on from Settings.
          unawaited(_publishPresence(force: true));
        } else if (visibilityChanged) {
          // Immediately remove the existing shared location when hidden.
          unawaited(_removePresence());
        }
      },
      onError: (Object error) {
        if (mounted) setState(() => _error = 'Avatar sync: $error');
      },
    );
  }

  Future<void> _start() async {
    if (_gpsSubscription != null) {
      await _gpsSubscription!.cancel();
      _gpsSubscription = null;
    }
    if (!mounted) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      if (_user == null) throw StateError('Sign in before opening Play.');
      if (!await Geolocator.isLocationServiceEnabled()) {
        throw StateError('Turn on Location/GPS in Android settings.');
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        throw StateError('Allow precise location access to play.');
      }

      // A new signed-in app session always starts with a fresh empty board.
      // We NEVER restore coins from a previous launch or an old GPS origin.
      // The first fresh, accurate GPS fix creates the board exactly once.
      // This PlayMapScreen stays mounted across dashboard tabs, so the board
      // remains fixed during walking and while switching away from Play.
      // Start the continuous GPS stream immediately instead of waiting for
      // a potentially slow one-off getCurrentPosition() before listening.
      // 0m / 1s minimizes request-side latency; Android may still batch fixes.
      _gpsSubscription = Geolocator.getPositionStream(
        locationSettings: defaultTargetPlatform == TargetPlatform.android
            ? AndroidSettings(
                accuracy: LocationAccuracy.bestForNavigation,
                distanceFilter: 0,
                intervalDuration: Duration(seconds: 1),
              )
            : const LocationSettings(
                accuracy: LocationAccuracy.best,
                distanceFilter: 0,
              ),
      ).listen(_onGps, onError: (Object e) {
        if (mounted) setState(() => _status = 'GPS problem: $e');
      });
      // Also request an initial fix as fallback. Whichever returns first wins;
      // duplicate or older position timestamps are ignored in _onGps().
      unawaited(Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          timeLimit: Duration(seconds: 15),
        ),
      ).then<void>((fix) {
        if (mounted && (_position == null ||
            fix.timestamp.isAfter(_position!.timestamp))) {
          _onGps(fix);
        }
      }).catchError((Object e) {
        if (mounted && _position == null) {
          setState(() => _status = 'Waiting for GPS: $e');
        }
      }));
      // Coins never refresh on a clock or because the player walked far.
      // Only a confirmed collection schedules a 10-second replacement.
      _scheduleRespawnTimer();
      // Retry nearby coins after the Firestore anti-spam cooldown even if GPS
      // does not emit a new position while the player is standing still.
      _claimCheckTimer ??= Timer.periodic(const Duration(seconds: 12), (_) {
        if (_position != null) unawaited(_collectCoinsNear(_position!));
      });
      _presenceTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
        unawaited(_publishPresence());
      });
      _peerExpiryTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
        _filterPeers();
      });
      // Mark an old position as unverified instead of claiming it is LIVE.
      _gpsFreshnessTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
        if (!mounted || _position == null) return;
        final age = DateTime.now().difference(_position!.timestamp);
        if (age > const Duration(seconds: 8) &&
            !_status.startsWith('GPS signal delayed')) {
          setState(() {
            _status = 'GPS signal delayed — last verified position '
                '${age.inSeconds}s ago. Waiting for live GPS…';
          });
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _starting = false;
          _status = '$e';
        });
      }
    }
  }

  // Reliable GPS stream with short visual interpolation. Avoid the old
  // 3.5–8m noise floor: at normal walking speed that caused several seconds
  // of apparent delay before the marker finally moved.
  void _onGps(Position p) {
    if (!mounted) return;
    // Some Android fused-location callbacks return a historical fix first.
    // Reject stale and low-confidence fixes rather than starting the avatar
    // in the wrong place and teleporting it several seconds later.
    final age = DateTime.now().difference(p.timestamp);
    if (age > const Duration(seconds: 6) ||
        age < const Duration(seconds: -3)) {
      if (_position == null && _status != 'Waiting for a fresh GPS fix…') {
        setState(() => _status = 'Waiting for a fresh GPS fix…');
      }
      return;
    }
    if (p.isMocked ||
        !p.latitude.isFinite || !p.longitude.isFinite ||
        !p.accuracy.isFinite || p.accuracy <= 0 || p.accuracy > 30 ||
        (_position == null && p.accuracy > 15)) {
      if (_position == null || p.isMocked) {
        setState(() {
          // Preserve the GPS loading indicator until a dependable first fix.
          _starting = _position == null;
          _status = p.isMocked
              ? 'Mock location detected — movement paused'
              : 'Waiting for accurate GPS (±${p.accuracy.toStringAsFixed(0)} m). '
                  'Go outdoors and enable Precise Location.';
        });
      }
      return;
    }
    final previous = _position;
    if (previous != null) {
      final elapsed = p.timestamp.difference(previous.timestamp)
          .inMilliseconds / 1000.0;
      if (elapsed <= 0) return;
      final distance = Geolocator.distanceBetween(
        previous.latitude, previous.longitude, p.latitude, p.longitude);

      // Two successive high-quality fixes near the new location can confirm
      // a genuine correction; otherwise a lone GPS spike must not teleport
      // the avatar. This also avoids being stuck at a wrong initial fix.
      final maximumPlausibleJump = math.max(
          22.0, 7.0 * elapsed + previous.accuracy + p.accuracy);
      if (distance > maximumPlausibleJump) {
        final candidate = _possibleGpsJump;
        final confirmed = candidate != null && p.accuracy <= 15 &&
            candidate.accuracy <= 15 &&
            Geolocator.distanceBetween(candidate.latitude,
                candidate.longitude, p.latitude, p.longitude) <= 20;
        if (!confirmed) {
          _possibleGpsJump = p;
          if (!_status.startsWith('Confirming GPS')) {
            setState(() => _status =
                'Confirming GPS correction — waiting for another reading…');
          }
          return;
        }
      }
    }
    _possibleGpsJump = null;

    final next = LatLng(p.latitude, p.longitude);
    final from = _visualPlayerPosition ?? next;
    final visualDistance = _meters(from, next);
    // When standing still, hide sub-1.2m GPS noise, but never wait until
    // the player walks 4–8m. Actual position still updates for collections.
    final nearStationary = previous != null && p.speed >= 0 &&
        previous.speed >= 0 && p.speed < 0.4 && previous.speed < 0.4;
    final holdMarker = nearStationary && visualDistance < 1.2;

    setState(() {
      _position = p;
      _starting = false;
      _status = p.accuracy > 15
          ? 'GPS ±${p.accuracy.toStringAsFixed(0)} m • move outdoors for coin collection'
          : 'LIVE GPS ±${p.accuracy.toStringAsFixed(0)} m';
      if (!holdMarker) {
        _gpsFrom = from;
        _gpsTo = next;
        _gpsAnimation.forward(from: 0);
      }
    });
    // If the animation is not running, follow the new fix immediately.
    if (_following && _mapReady && !_gpsAnimation.isAnimating) {
      _map.move(_visualPlayerPosition ?? next, _map.camera.zoom);
    }
    // First accepted, fresh accurate fix per launch establishes the only
    // initial spawn origin. Subsequent position fixes update only the avatar.
    if (!_boardInitialized) _createInitialCoinBoard(p);
    // Fixed coins are never repositioned when the player moves.
    if (_pendingRespawns.isNotEmpty) unawaited(_processDueRespawns());
    unawaited(_collectCoinsNear(p));
    _watchNearbyCells();
    unawaited(_publishPresence());
  }

  // ---- Coins are local; XP claims are saved atomically to Firestore. ----

  // Great-circle destination. This is also accurate at 35 km; the previous
  // small-distance latitude/longitude offset was only suited for ~100 m.
  LatLng _offset(LatLng point, double distanceMeters, double bearing) {
    const earthRadiusMeters = 6371000.0;
    final lat1 = point.latitude * math.pi / 180;
    final lng1 = point.longitude * math.pi / 180;
    final angularDistance = distanceMeters / earthRadiusMeters;
    final lat2 = math.asin((
      math.sin(lat1) * math.cos(angularDistance) +
      math.cos(lat1) * math.sin(angularDistance) * math.cos(bearing)
    ).clamp(-1.0, 1.0));
    final lng2 = lng1 + math.atan2(
      math.sin(bearing) * math.sin(angularDistance) * math.cos(lat1),
      math.cos(angularDistance) - math.sin(lat1) * math.sin(lat2),
    );
    final longitude = ((lng2 * 180 / math.pi + 540) % 360) - 180;
    return LatLng(lat2 * 180 / math.pi, longitude);
  }


  // Coin boards are intentionally session-scoped, rather than persisted between
  // launches. Loading an older layout here would strand coins around the
  // player's PREVIOUS location after travelling while Stepcoins was closed.
  //
  // On each new launch, _onGps() accepts the first fresh accurate GPS fix and
  // calls _createInitialCoinBoard() exactly once. Within the current session,
  // positions NEVER shift on GPS movement, tab changes, or timer refreshes.

  void _createInitialCoinBoard(Position p) {
    if (_boardInitialized) return;
    final center = LatLng(p.latitude, p.longitude);
    _initialCoinCenter = center;
    _boardInitialized = true;
    // Generate 100 coins relative to THIS session's GPS launch location,
    // from 20m to 35km, with >=25m separation between every pair.
    // Distribute across distance bands so the nearest coins are walkable.
    for (var n = 0; n < _coinCount; n++) {
      final coin = _makeValidCoin(center, spawnSlot: n);
      if (coin == null) {
        // If placement is impossible, retry without relaxing any rule.
        _pendingRespawns.add(_PendingCoinRespawn(
          DateTime.now().add(const Duration(seconds: 3)), center));
      } else {
        _coins.add(coin);
      }
    }
    if (mounted) setState(() {});
    _scheduleRespawnTimer();
  }

  // Returns null instead of violating the spawn rules. The checks apply
  // both at initial generation and for EACH replacement coin 10 seconds later.
  // Existing coins never change location when the player walks or GPS moves.
  // A subsequent app launch creates a separate board at that launch's GPS.
  _Coin? _makeValidCoin(LatLng around, {
    LatLng? avoidOldLocation,
    int? spawnSlot,
  }) {
    final initial = _initialCoinCenter;
    final player = _position;
    if (initial == null || player == null) return null;
    final here = LatLng(player.latitude, player.longitude);
    final (bandMin, bandMax) =
        _spawnBandForSlot(spawnSlot ?? _rng.nextInt(_coinCount));
    // Keep a small margin at the edge of each range to absorb GPS math noise.
    final minRadius = math.max(_minSpawnDistanceMeters, bandMin) + 1.0;
    final maxRadius = math.min(_maxCoinDistanceMeters, bandMax) - 1.0;
    for (var attempt = 0; attempt < 1200; attempt++) {
      final radius = math.sqrt(minRadius * minRadius + _rng.nextDouble() *
          (maxRadius * maxRadius - minRadius * minRadius));
      final bearing = _rng.nextDouble() * 2 * math.pi;
      final candidate = _offset(around, radius, bearing);
      if (_meters(here, candidate) < _minSpawnDistanceMeters ||
          _meters(here, candidate) > _maxCoinDistanceMeters ||
          _meters(initial, candidate) < _minSpawnDistanceMeters ||
          (avoidOldLocation != null &&
              _meters(avoidOldLocation, candidate) <
                  _minCoinSeparationMeters) ||
          _coins.any((c) =>
              _meters(c.location, candidate) < _minCoinSeparationMeters)) {
        continue;
      }
      return _Coin(
        _db.collection('coinClaimIds').doc().id,
        candidate,
        DateTime.now(),
        around,
      );
    }
    return null;
  }

  void _scheduleRespawnTimer() {
    _respawnTimer?.cancel();
    _respawnTimer = null;
    if (_pendingRespawns.isEmpty || !mounted) return;
    final now = DateTime.now();
    final earliest = _pendingRespawns.reduce(
      (a, b) => a.dueAt.isBefore(b.dueAt) ? a : b,
    );
    final remaining = earliest.dueAt.difference(now);
    _respawnTimer = Timer(
      remaining.isNegative ? Duration.zero : remaining,
      () => unawaited(_processDueRespawns()),
    );
  }

  Future<void> _processDueRespawns() async {
    if (!mounted || _processingRespawns || !_boardInitialized) return;
    _processingRespawns = true;
    try {
      final now = DateTime.now();
      var changed = false;
      for (final pending in List<_PendingCoinRespawn>.from(_pendingRespawns)) {
        if (pending.dueAt.isAfter(now)) continue;
        final p = _position;
        if (p == null || p.isMocked || p.accuracy > 25) continue;
        final center = LatLng(p.latitude, p.longitude);
        final coin = _makeValidCoin(center,
            avoidOldLocation: pending.oldLocation);
        if (coin == null) continue; // Retry; NEVER relax the distance rules.
        _coins.add(coin);
        _pendingRespawns.remove(pending);
        changed = true;
      }
      if (changed) {
        setState(() {});
          }
    } finally {
      _processingRespawns = false;
      // Due but unplaceable coins retry in 3s, instead of busy looping.
      final overdue = _pendingRespawns.any(
          (p) => !p.dueAt.isAfter(DateTime.now()));
      if (overdue) {
        _respawnTimer?.cancel();
        _respawnTimer = Timer(const Duration(seconds: 3),
            () => unawaited(_processDueRespawns()));
      } else {
        _scheduleRespawnTimer();
      }
    }
  }

  void _onCoinClaimed(_Coin coin) {
    _coins.removeWhere((c) => c.id == coin.id);
    _pendingRespawns.add(_PendingCoinRespawn(
      DateTime.now().add(_respawnDelay), coin.location));
    if (mounted) setState(() {});
    _scheduleRespawnTimer();
  }

  /// Award exactly one coin through a Firestore transaction.
  /// A claim document and profile +20 XP update must be written atomically.
  /// Firestore rules require a 10-second gap between successful claims.
  /// Each confirmed collection schedules one replacement in 10 seconds.
  /// No XP is shown as earned until the transaction commits successfully.
  Future<void> _collectCoinsNear(Position p) async {
    if (_claimInProgress || !mounted) return;
    if (p.accuracy > 15 || p.isMocked || p.speed > 25 / 3.6) return;
    final uid = _user?.uid;
    if (uid == null) return;
    final current = LatLng(p.latitude, p.longitude);
    final nearby = _coins.where((c) =>
        _meters(current, c.location) <= _collectDistanceMeters);
    if (nearby.isEmpty) return;
    final coin = nearby.first;
    _claimInProgress = true;
    try {
      final profileRef = _db.collection('users').doc(uid);
      final claimRef = profileRef.collection('coinClaims').doc(coin.id);
      final result = await _db.runTransaction<String>((transaction) async {
        // All transaction reads must happen before any writes.
        final profileSnap = await transaction.get(profileRef);
        final claimSnap = await transaction.get(claimRef);
        if (claimSnap.exists) return 'already-claimed';
        if (!profileSnap.exists) {
          throw StateError('Player profile not found. Sign in again.');
        }
        final data = profileSnap.data()!;
        final lastClaim = data['lastCoinClaimAt'];
        // Small client-side buffer; Firestore rules enforce the real limit.
        if (lastClaim is Timestamp &&
            DateTime.now().difference(lastClaim.toDate()) <
                const Duration(seconds: 11)) {
          return 'cooldown';
        }
        final xp = (data['xp'] as num?)?.toInt() ?? 0;
        final lifetime = (data['lifetimeXp'] as num?)?.toInt() ?? 0;
        transaction.update(profileRef, {
          'xp': xp + 20,
          'lifetimeXp': lifetime + 20,
          'lastCoinClaimId': coin.id,
          'lastCoinClaimAt': FieldValue.serverTimestamp(),
        });
        transaction.set(claimRef, {
          'coinId': coin.id,
          'xpAwarded': 20,
          'claimedAt': FieldValue.serverTimestamp(),
        });
        return 'awarded';
      });
      if (!mounted) return;
      if (result == 'already-claimed') {
        // Handles a crash after Firebase committed but before the local save.
        _onCoinClaimed(coin);
        return;
      }
      if (result != 'awarded') return;
      _onCoinClaimed(coin);
      setState(() => _error = null);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('🪙 Coin collected! +20 permanent XP saved'),
        backgroundColor: Color(0xFF176847),
        duration: Duration(seconds: 2),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Coin XP not saved: $e');
      // Do not remove coin on failure. It can be retried when connected.
    } finally {
      _claimInProgress = false;
    }
  }

  double _meters(LatLng a, LatLng b) => Geolocator.distanceBetween(
        a.latitude, a.longitude, b.latitude, b.longitude);

  // ---- Approximate realtime multiplayer presence on Firestore Spark ----

  String _cell(LatLng point) =>
      '${(point.latitude / 0.001).floor()}:${(point.longitude / 0.001).floor()}';

  List<String> _surroundingCells(LatLng point) {
    final a = (point.latitude / 0.001).floor();
    final b = (point.longitude / 0.001).floor();
    return [
      for (var dx = -1; dx <= 1; dx++)
        for (var dy = -1; dy <= 1; dy++) '${a + dx}:${b + dy}',
    ];
  }

  LatLng _publicPosition(Position p) => _offset(
        LatLng(p.latitude, p.longitude), _privacyDistance, _privacyAngle);

  Future<void> _publishPresence({bool force = false}) async {
    final ref = _presenceRef;
    final p = _position;
    if (ref == null || p == null || _publishing || _isDisposing) return;
    if (!_visibilityLoaded || !_visible) return;
    final now = DateTime.now();
    final current = LatLng(p.latitude, p.longitude);
    final moved = _lastPublishedPosition == null ||
        _meters(_lastPublishedPosition!, current) >= 3;
    final seconds = _lastPublished == null
        ? 999
        : now.difference(_lastPublished!).inSeconds;
    final heading = _compassHeading.value ?? 0.0;
    final prior = _lastPublishedHeading;
    final turned = prior != null &&
        ((heading - prior + 540) % 360 - 180).abs() >= 15;
    if (!force && seconds < 3) return;
    if (!force && !moved && !turned && seconds < 10) return;

    _publishing = true;
    try {
      final publicLocation = _publicPosition(p);
      await ref.set({
        'publicLat': publicLocation.latitude,
        'publicLng': publicLocation.longitude,
        'cell': _cell(publicLocation),
        'name': _playerName.substring(0, math.min(40, _playerName.length)),
        'tier': _avatarNames[_equippedAvatar],
        'avatarIndex': _equippedAvatar,
        'heading': heading,
        'visible': true,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      _lastPublished = now;
      _lastPublishedHeading = heading;
      _lastPublishedPosition = current;
      if (mounted) setState(() => _error = null);
    } catch (e) {
      if (mounted) setState(() => _error = 'Player sync: $e');
    } finally {
      _publishing = false;
      // Turning visibility off / closing Play must win even if an older
      // Firestore location write was still in flight.
      if (!_visible || _isDisposing) {
        try { await ref.delete(); } catch (_) {}
      }
    }
  }

  Future<void> _removePresence() async {
    try {
      await _presenceRef?.delete();
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not hide player: $error');
    }
  }

  // The map eye now edits exactly the same Firestore setting as the
  // 'Visible to nearby players' switch in the dashboard Settings category.
  Future<void> _toggleVisibility() async {
    final uid = _user?.uid;
    if (uid == null || !_visibilityLoaded || _visibilitySaving) return;
    final next = !_visible;
    setState(() => _visibilitySaving = true);
    try {
      if (!next) {
        // Hide the public record promptly, even before the listener sees
        // the saved preference. _publishPresence is blocked afterwards.
        // Do not wait for network acknowledgment here: Firestore supports
        // local pending writes, and the UI should update even when offline.
        unawaited(_removePresence());
      }
      await _db.collection('users').doc(uid)
          .update({'settings.visible': next});
      // The users/{uid} snapshot listener owns _visible and presence writes.
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not save visibility: $error');
    } finally {
      if (mounted) setState(() => _visibilitySaving = false);
    }
  }

  void _watchNearbyCells() {
    final p = _position;
    if (p == null || _user == null) return;
    // Check cells based on PUBLIC positions; extends the 50 m neighborhood.
    final cells = _surroundingCells(LatLng(p.latitude, p.longitude));
    final signature = cells.join('|');
    if (_nearbyCellKey == signature) return;
    _nearbyCellKey = signature;
    _nearbySubscription?.cancel();
    _nearbySubscription = _db
        .collection('locations')
        .where('visible', isEqualTo: true)
        .where('cell', whereIn: cells)
        .snapshots()
        .listen((snapshot) {
      _rawPeers = snapshot.docs;
      _filterPeers();
    }, onError: (Object e) {
      if (mounted) setState(() => _error = 'Nearby players: $e');
    });
  }

  void _filterPeers() {
    final p = _position;
    if (p == null || !mounted) return;
    final me = LatLng(p.latitude, p.longitude);
    final now = DateTime.now();
    final peers = <_NearbyPlayer>[];
    for (final doc in _rawPeers) {
      if (doc.id == _user?.uid) continue;
      final d = doc.data();
      if (d['visible'] != true || d['publicLat'] is! num ||
          d['publicLng'] is! num || d['updatedAt'] is! Timestamp) {
        continue;
      }
      final stamp = (d['updatedAt'] as Timestamp).toDate();
      if (now.difference(stamp).inSeconds > 35) continue;
      final location = LatLng(
        (d['publicLat'] as num).toDouble(),
        (d['publicLng'] as num).toDouble(),
      );
      final distance = _meters(me, location);
      if (distance > 50) continue;
      peers.add(_NearbyPlayer(
        uid: doc.id,
        name: (d['name'] ?? 'Explorer').toString(),
        tier: (d['tier'] ?? 'Starter Avatar').toString(),
        avatarIndex: ((d['avatarIndex'] as num?)?.toInt() ??
            math.max(0, _avatarNames.indexOf(d['tier']?.toString() ?? 'Rookie'))).clamp(0, 19).toInt(),
        heading: (d['heading'] as num?)?.toDouble(),
        position: location,
        distance: distance,
      ));
    }
    if (mounted) setState(() => _peers = peers);
  }

  // ---- Firestore realtime invitation handshake: no Cloud Functions ----

  void _listenForChallenges() {
    final uid = _user?.uid;
    if (uid == null) return;
    // A single-field equality query needs no manually created composite
    // index. The old where()+orderBy() query could silently fail for the
    // sender if the corresponding composite index hadn't been deployed.
    // For a larger public game, add indexes and bounded/paginated queries.
    _incomingSubscription = _db.collection('challenges')
        .where('receiverId', isEqualTo: uid)
        .snapshots()
        .listen((snapshot) {
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final status = data['status'];
        if (status == 'accepted') {
          _resumeAcceptedMatch(doc.id, data);
          continue;
        }
        if (status != 'pending') continue;
        final expiration = data['expiresAt'];
        if (expiration is! Timestamp ||
            expiration.toDate().isBefore(DateTime.now())) continue;
        if (_seenInvitations.add(doc.id) && mounted) {
          _pendingInvites.add((id: doc.id, data: data));
        }
      }
      unawaited(_processInvitations());
    }, onError: (Object e) {
      if (mounted) setState(() => _error = 'Incoming challenges: $e');
    });

    _outgoingSubscription = _db.collection('challenges')
        .where('senderId', isEqualTo: uid)
        .snapshots()
        .listen((snapshot) {
      for (final doc in snapshot.docs) {
        final d = doc.data();
        final status = d['status'];
        if (status == 'accepted') {
          _resumeAcceptedMatch(doc.id, d);
          continue;
        }
        if (status != 'rejected') continue;
        // No historic decline notifications on first subscription.
        if (!_outgoingInitialized) {
          _seenResponses.add('${doc.id}:$status');
          continue;
        }
        if (!_seenResponses.add('${doc.id}:$status') || !mounted) continue;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${d['receiverName'] ?? 'Player'} declined your challenge.'),
        ));
      }
      _outgoingInitialized = true;
    }, onError: (Object e) {
      if (mounted) setState(() => _error = 'Sent challenges: $e');
    });
  }

  void _resumeAcceptedMatch(String id, Map<String, dynamic> data) {
    if (!mounted || _isDisposing || _activeMatchId != null ||
        _dismissedMatches.contains(id) || data['status'] != 'accepted') return;
    final started = data['startedAt'];
    if (started is! Timestamp) return;
    final age = DateTime.now().difference(started.toDate());
    // Firestore uses a SERVER timestamp. A phone clock can be a few seconds
    // behind it. Do not reject a just-accepted match because age is negative.
    // Still refuse stale or implausibly future-dated accepted matches.
    if (age > const Duration(minutes: 3) ||
        age < const Duration(seconds: -30)) return;

    if (_waitingChallengeId == id) {
      // Sender: wait until the waiting dialog has been popped BEFORE pushing
      // MultiplayerMatchScreen. A dialog pop must never pop the game itself.
      _acceptedWhileWaiting = Map<String, dynamic>.from(data);
      return;
    }
    // A Firestore callback may fire while a widget or dialog is rebuilding.
    // Schedule navigation safely, and recheck to prevent duplicate routes.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isDisposing || _activeMatchId != null ||
          _dismissedMatches.contains(id)) return;
      unawaited(_launchMatch(id));
    });
  }

  Future<void> _launchMatch(String id) async {
    if (!mounted || _activeMatchId != null || _dismissedMatches.contains(id)) return;
    _activeMatchId = id;
    try {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => MultiplayerMatchScreen(challengeId: id),
      ));
    } finally {
      _dismissedMatches.add(id);
      _activeMatchId = null;
      if (mounted) {
        try {
          final snapshot = await _db.collection('challenges').doc(id).get();
          if (mounted) {
            setState(() {
              _resumableMatchId = snapshot.data()?['status'] == 'accepted'
                  ? id : null;
            });
          }
        } catch (_) {
          if (mounted) setState(() => _resumableMatchId = id);
        }
      }
    }
  }

  Future<void> _processInvitations() async {
    if (_inviteShowing || !mounted) return;
    _inviteShowing = true;
    try {
      while (_pendingInvites.isNotEmpty && mounted) {
        final invite = _pendingInvites.removeFirst();
        await _showInvitation(invite.id, invite.data);
      }
    } finally {
      _inviteShowing = false;
    }
  }

  Future<void> _showInvitation(String id, Map<String, dynamic> data) async {
    if (!mounted) return;
    try {
      final accept = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('🎮 Player challenge'),
          content: Text(
            '${data['senderName'] ?? 'A player'} invited you to ${data['game'] ?? 'a game'}.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Decline'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Accept'),
            ),
          ],
        ),
      );
      if (accept == null) return;
      await _db.collection('challenges').doc(id).update({
        'status': accept ? 'accepted' : 'rejected',
        'respondedAt': FieldValue.serverTimestamp(),
        if (accept) 'startedAt': FieldValue.serverTimestamp(),
      });
      if (mounted && accept) unawaited(_launchMatch(id));
    } catch (e) {
      if (mounted) setState(() => _error = 'Challenge response: $e');
    }
  }

  Future<void> _openPlayerMenu(_NearbyPlayer player) async {
    final currentUser = _user;
    if (currentUser == null) return;
    final action = await showModalBottomSheet<_PeerAction>(
      context: context,
      backgroundColor: _panel,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _portraitMarker(player.avatarIndex, isMe: false),
              const SizedBox(height: 12),
              Text(player.name,
                  style: const TextStyle(
                      fontWeight: FontWeight.w900, fontSize: 22)),
              Text(
                '${player.tier} • approx. ${player.distance.round()}m away',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () =>
                      Navigator.pop(sheetContext, _PeerAction.chat),
                  icon: const Icon(Icons.chat_bubble_outline_rounded),
                  label: const Text('MESSAGE PLAYER'),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () =>
                      Navigator.pop(sheetContext, _PeerAction.challenge),
                  icon: const Icon(Icons.sports_esports_rounded),
                  label: const Text('REQUEST CHALLENGE'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (action == _PeerAction.chat) {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PlayerChatScreen(
          peerId: player.uid,
          peerName: player.name,
          myName: _playerName,
          peerAvatarIndex: player.avatarIndex,
        ),
      ));
    } else if (action == _PeerAction.challenge) {
      await _challengePlayer(player, skipIntro: true);
    }
  }

  Future<void> _challengePlayer(_NearbyPlayer player,
      {bool skipIntro = false}) async {
    if (_position == null) return;
    if (_activeMatchId != null || _waitingChallengeId != null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Finish your current challenge first.'),
      ));
      return;
    }
    if (_lastChallengeSent != null &&
        DateTime.now().difference(_lastChallengeSent!) <
            const Duration(seconds: 20)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Wait 20 seconds between challenge requests.'),
      ));
      return;
    }
    if (!_visible) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Turn on player visibility before sending a challenge.'),
      ));
      return;
    }
    if (player.distance > 50) return;
    final startRequest = skipIntro ? true : await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: _panel,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          _portraitMarker(player.avatarIndex, isMe: false),
          const SizedBox(height: 10),
          Text(player.name, style: const TextStyle(fontSize: 23,
            fontWeight: FontWeight.w900)),
          Text('${player.tier} • approx. ${player.distance.round()}m away',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: () => Navigator.pop(sheetContext, true),
            icon: const Icon(Icons.sports_esports),
            label: const Text('REQUEST CHALLENGE'),
          ),
        ]),
      )),
    );
    if (startRequest != true || !mounted) return;
    String selected = 'Pattern Grid';
    int level = 1;
    final game = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: _panel,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, update) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(Icons.sports_esports, color: _cyan, size: 48),
                const SizedBox(height: 10),
                Text(player.name, textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 23, fontWeight: FontWeight.w900)),
                Text('${player.tier} • Approx. ${player.distance.round()} m away',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70)),
                const SizedBox(height: 16),
                for (final option in const ['Pattern Grid', 'Card Match', 'Shell Game'])
                  RadioListTile<String>(
                    title: Text(option),
                    value: option,
                    groupValue: selected,
                    activeColor: _blue,
                    onChanged: (value) {
                      if (value != null) update(() => selected = value);
                    },
                  ),
                const SizedBox(height: 8),
                DropdownButtonFormField<int>(
                  initialValue: level,
                  decoration: const InputDecoration(
                    labelText: 'Difficulty', border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 1, child: Text('Level 1 • Easy')),
                    DropdownMenuItem(value: 2, child: Text('Level 2 • Medium')),
                    DropdownMenuItem(value: 3, child: Text('Level 3 • Hard')),
                  ],
                  onChanged: (value) { if (value != null) update(() => level = value); },
                ),
                const SizedBox(height: 10),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(sheetContext, selected),
                  icon: const Icon(Icons.send_rounded),
                  label: const Text('SEND CHALLENGE'),
                  style: FilledButton.styleFrom(
                    backgroundColor: _blue,
                    minimumSize: const Size.fromHeight(52),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (game == null || !mounted || _sendingChallenge) return;
    setState(() => _sendingChallenge = true);
    try {
      final uid = _user!.uid;
      // Client distance checking is for UX only. Rules cannot verify real GPS.
      final myName = _playerName;
      final challengeRef = await _db.collection('challenges').add({
        'senderId': uid,
        'receiverId': player.uid,
        'senderName': myName.substring(0, math.min(40, myName.length)),
        'receiverName': player.name.substring(0, math.min(40, player.name.length)),
        'game': game,
        'level': level,
        'status': 'pending',
        'createdAt': FieldValue.serverTimestamp(),
        'expiresAt': Timestamp.fromDate(DateTime.now().add(const Duration(seconds: 90))),
      });
      _lastChallengeSent = DateTime.now();
      if (mounted) {
        // Keep listening for accept/decline while the sender is on the map.
        unawaited(_waitForChallenge(challengeRef.id, player.name));
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Sending challenge failed: $e');
    } finally {
      if (mounted) setState(() => _sendingChallenge = false);
    }
  }

  // Keep the sender informed while the receiver decides. The Firestore
  // listener is authoritative; closing the dialog does not cancel the request.
  Future<void> _waitForChallenge(
      String id, String receiverName) async {
    if (!mounted) return;
    _waitingChallengeId = id;
    final ref = _db.collection('challenges').doc(id);
    BuildContext? waitingContext;
    final expiryTimer = Timer(const Duration(seconds: 92), () {
      final ctx = waitingContext;
      if (ctx != null && ctx.mounted && _waitingChallengeId == id &&
          Navigator.of(ctx).canPop()) {
        Navigator.of(ctx).pop();
      }
    });
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: true,
        builder: (dialogContext) {
          waitingContext = dialogContext;
          return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
          stream: ref.snapshots(),
          builder: (context, snapshot) {
            final data = snapshot.data?.data();
            final status = data?['status']?.toString() ?? 'pending';
            final expiresAt = data?['expiresAt'];
            final expired = expiresAt is Timestamp &&
                DateTime.now().isAfter(expiresAt.toDate());
            if (status != 'pending' || expired) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (dialogContext.mounted && Navigator.of(dialogContext).canPop()) {
                  Navigator.of(dialogContext).pop();
                }
              });
            }
            return AlertDialog(
              title: Text('Challenge to $receiverName'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                if (status == 'pending' && !expired)
                  const CircularProgressIndicator(color: _cyan),
                const SizedBox(height: 14),
                Text(status == 'accepted' ? 'Challenge accepted! Opening game...' :
                  status == 'rejected' ? 'Challenge declined.' :
                  expired ? 'Challenge expired.' :
                  'Waiting for the other player to accept or decline...',
                  textAlign: TextAlign.center),
              ]),
              actions: [TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Close'),
              )],
            );
          },
        );
        },
      );
    } finally {
      expiryTimer.cancel();
      _waitingChallengeId = null;
    }
    if (!mounted) return;
    // The sender's global challenge listener may have already received the
    // acceptance while the waiting dialog was covering the map. Use that
    // confirmed snapshot now; don't depend on a second network round trip.
    final queuedAcceptance = _acceptedWhileWaiting;
    _acceptedWhileWaiting = null;
    if (queuedAcceptance != null) {
      _resumeAcceptedMatch(id, queuedAcceptance);
      return;
    }
    // Also works when the sender dismissed the dialog before the receiver
    // responded, or the global outgoing listener has not delivered yet.
    try {
      final latest = await ref.get();
      if (!mounted) return;
      if (latest.data()?['status'] == 'accepted') {
        _resumeAcceptedMatch(id, latest.data()!);
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Challenge status: $e');
    }
  }

  Future<void> _openCredit(String address) async {
    final uri = Uri.parse(address);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication) && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open the attribution page.')),
      );
    }
  }

  // Render the player's real selected image instead of a generic map pin.
  Widget _portraitMarker(int avatarIndex, {required bool isMe}) {
    final color = isMe ? _cyan : const Color(0xFFA88AFB);
    return Container(
      width: isMe ? 60 : 45,
      height: isMe ? 60 : 45,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: _navy,
        shape: BoxShape.circle,
        border: Border.all(color: color, width: isMe ? 3 : 2),
        boxShadow: [BoxShadow(
          color: color.withValues(alpha: isMe ? 0.60 : 0.35),
          blurRadius: isMe ? 16 : 10,
          spreadRadius: isMe ? 2 : 0,
        )],
      ),
      child: ClipOval(
        child: Image.asset(
          _avatarAsset(avatarIndex),
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Container(
            color: const Color(0xFF294363),
            child: Icon(Icons.person_rounded, color: color,
                size: isMe ? 31 : 24),
          ),
        ),
      ),
    );
  }

  List<Marker> _buildMarkers() {
    final markers = <Marker>[];
    for (final coin in _coins) {
      markers.add(Marker(
        point: coin.location,
        width: 43,
        height: 43,
        child: AnimatedBuilder(
          animation: _pulse,
          builder: (context, child) => Transform.scale(
            scale: 0.92 + _pulse.value * 0.15,
            child: child,
          ),
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF6A460F),
              border: Border.all(color: _gold, width: 2),
              boxShadow: [BoxShadow(
                color: _gold.withValues(alpha: 0.45), blurRadius: 13,
              )],
            ),
            child: const Icon(Icons.monetization_on, color: _gold, size: 31),
          ),
        ),
      ));
    }
    for (final peer in _peers) {
      markers.add(Marker(
        point: peer.position,
        width: 56,
        height: 65,
        child: GestureDetector(
          onTap: () => _openPlayerMenu(peer),
          child: Column(children: [
            Transform.rotate(
              angle: ((peer.heading ?? 0) * math.pi / 180),
              child: _portraitMarker(peer.avatarIndex, isMe: false),
            ),
            Container(
              constraints: const BoxConstraints(maxWidth: 56),
              child: Text(peer.name, maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800,
                    color: Color(0xFF172B41), backgroundColor: Colors.white)),
            ),
          ]),
        ),
      ));
    }
    final avatarPoint = _visualPlayerPosition;
    if (avatarPoint != null) {
      markers.add(Marker(
        point: avatarPoint,
        // Keep marker upright relative to screen; the compass controls its
        // actual facing direction (map rotation gesture is disabled below).
        rotate: true,
        width: 90,
        height: 105,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            width: 76,
            height: 79,
            child: ValueListenableBuilder<double?>(
              valueListenable: _compassHeading,
              builder: (context, heading, _) => Transform.rotate(
                angle: (heading ?? 0) * math.pi / 180,
                alignment: Alignment.center,
                child: Stack(alignment: Alignment.center, children: [
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: _portraitMarker(_equippedAvatar, isMe: true),
                  ),
                  if (heading != null)
                    const Align(
                      alignment: Alignment.topCenter,
                      child: Icon(Icons.navigation_rounded,
                          color: _mint, size: 24,
                          shadows: [Shadow(color: Colors.black, blurRadius: 5)]),
                    ),
                ]),
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: _blue,
              borderRadius: BorderRadius.circular(9),
            ),
            child: const Text('YOU', style: TextStyle(
              color: Colors.white, fontSize: 10,
              fontWeight: FontWeight.w900,
            )),
          ),
        ]),
      ));
    }
    return markers;
  }

  @override
  Widget build(BuildContext context) {
    final p = _position;
    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: Stack(children: [
        if (p == null)
          Container(
            alignment: Alignment.center,
            color: _navy,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (_starting) const CircularProgressIndicator(color: _mint),
                const SizedBox(height: 18),
                Padding(padding: const EdgeInsets.all(18),
                    child: Text(_status, textAlign: TextAlign.center)),
                if (!_starting)
                  FilledButton(onPressed: _start, child: const Text('Retry GPS')),
              ],
            ),
          )
        else
          FlutterMap(
            mapController: _map,
            options: MapOptions(
              initialCenter: LatLng(p.latitude, p.longitude),
              initialZoom: 18,
              keepAlive: true,
              // North-up map: a compass heading of 270° always faces west.
              // Panning and zooming remain enabled.
              interactionOptions: const InteractionOptions(
                flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
              ),
              minZoom: 4,
              maxZoom: 19,
              onMapReady: () {
                _mapReady = true;
                // flutter_map must attach its controller before camera moves.
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted || !_mapReady || !_following ||
                      _position == null) return;
                  _map.move(_visualPlayerPosition ??
                      LatLng(_position!.latitude, _position!.longitude), 18);
                });
              },
              onPositionChanged: (camera, hasGesture) {
                if (hasGesture) _following = false;
              },
            ),
            children: [
              // OpenStreetMap street view only. All gameplay overlays remain.
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.example.stepcoins_game',
                maxNativeZoom: 19,
              ),
              // Rebuild marker positions for ~420ms per GPS fix, independent
              // of compass updates; tiles stay managed by FlutterMap.
              AnimatedBuilder(
                animation: _gpsAnimation,
                builder: (context, _) => MarkerLayer(markers: _buildMarkers()),
              ),
            ],
          ),
        Positioned(
          left: 10, right: 10, top: 10,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: _navy.withValues(alpha: 0.93),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(children: [
              Row(children: [
                const Icon(Icons.route_rounded, color: _mint),
                const SizedBox(width: 7),
                const Expanded(child: Text('STEP COINS • LIVE PLAY',
                  style: TextStyle(fontWeight: FontWeight.w900, fontSize: 12))),
                PlayerInboxButton(myName: _playerName),
                Tooltip(
                  message: _visible ? 'Hide my avatar from nearby players' :
                    'Show my approximate location to nearby players',
                  child: IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: !_visibilityLoaded || _visibilitySaving
                        ? null : _toggleVisibility,
                    icon: Icon(_visible ? Icons.visibility : Icons.visibility_off,
                      color: _visible ? _mint : Colors.white70),
                  ),
                ),
              ]),
              Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                Text('🪙 ${_coins.length} coins',
                    style: const TextStyle(color: _gold, fontSize: 12, fontWeight: FontWeight.bold)),
                Text('👥 ${_peers.length} nearby',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                Text('⚡ $_savedXp XP',
                    style: const TextStyle(color: _cyan, fontSize: 12, fontWeight: FontWeight.bold)),
                ValueListenableBuilder<double?>(
                  valueListenable: _compassHeading,
                  builder: (context, h, _) => Text(
                    h == null ? '🧭 —' : '🧭 ${h.round()}°',
                    style: const TextStyle(color: _mint, fontSize: 11,
                        fontWeight: FontWeight.bold),
                  ),
                ),
              ]),
            ]),
          ),
        ),
        if (_resumableMatchId != null)
          Positioned(
            left: 10, right: 65, bottom: 126,
            child: FilledButton.icon(
              onPressed: () {
                final id = _resumableMatchId;
                if (id == null) return;
                _dismissedMatches.remove(id);
                setState(() => _resumableMatchId = null);
                unawaited(_launchMatch(id));
              },
              icon: const Icon(Icons.sports_esports),
              label: const Text('Resume unfinished match'),
            ),
          ),
        if (p != null)
          Positioned(
            right: 13, bottom: 120,
            child: FloatingActionButton.small(
              heroTag: 'stepcoins_recenter',
              backgroundColor: _blue,
              foregroundColor: Colors.white,
              onPressed: () {
                _following = true;
                if (_mapReady) {
                  _map.move(_visualPlayerPosition ?? LatLng(p.latitude, p.longitude), 18);
                }
              },
              child: const Icon(Icons.my_location_rounded),
            ),
          ),
        Positioned(
          bottom: 34, left: 10, right: 10,
          child: Container(
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: _navy.withValues(alpha: 0.94),
              borderRadius: BorderRadius.circular(15),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(_status, maxLines: 2, overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: Colors.white)),
              if (!_visible)
                const Text('Tap the crossed-out eye to appear to nearby players',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _cyan, fontSize: 10)),
              const Text('Stay on safe public paths. Never cross roads or enter private property for coins.',
                  maxLines: 2, textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white54, fontSize: 9)),
              if (_error != null)
                Text(_error!, maxLines: 2, overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.orangeAccent, fontSize: 10)),
            ]),
          ),
        ),
        if (p != null)
          Positioned(
            bottom: 5,
            right: 7,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(6),
              ),
              child: InkWell(
                onTap: () => _openCredit('https://www.openstreetmap.org/copyright'),
                child: const Text('© OpenStreetMap contributors',
                  style: TextStyle(
                    fontSize: 9,
                    color: Color(0xFF1B344A),
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}
