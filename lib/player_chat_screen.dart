import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cross_file/cross_file.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

const _navy = Color(0xFF101E2C);
const _panel = Color(0xFF192A39);
const _mint = Color(0xFFB9F581);
const _cyan = Color(0xFF66DAFF);
const _muted = Color(0xFF9EADB9);

// Spark-friendly prototype limits: no Cloud Storage or Cloud Functions.
// A short voice recording is stored as a Firestore Blob, not Base64.
// Android uses AAC/M4A; Chrome uses WebM/Opus when available.
const _maxVoiceSeconds = 20;
const _maxVoiceBytes = 180000;
const _maxTextLength = 1200;

String _conversationId(String firstUser, String secondUser) {
  final ids = [firstUser, secondUser]..sort();
  // Length-prefixing avoids collisions when a Firebase UID contains hyphens.
  return '${ids.first.length}-${ids.first}-${ids.last}';
}

String _shortTime(Timestamp? stamp, BuildContext context) {
  if (stamp == null) return 'Sending…';
  final date = stamp.toDate().toLocal();
  return TimeOfDay.fromDateTime(date).format(context);
}

// Each player acknowledges only their own side of a conversation.
// Legacy conversations can be missing the per-player counters; the timestamp
// acts as a one-message fallback until a new message creates the counters.
bool _hasUnreadMessage(Map<String, dynamic> data, String uid) {
  if (data['lastSenderId'] == uid) return false;
  final lastMessageAt = data['lastMessageAt'];
  if (lastMessageAt is! Timestamp) return false;
  final readKey = data['memberA'] == uid ? 'lastReadAtA' : 'lastReadAtB';
  final lastReadAt = data[readKey];
  return lastReadAt is! Timestamp ||
      lastReadAt.compareTo(lastMessageAt) < 0;
}

// Unread messages, not unread conversations. Both counters are maintained
// atomically with the message write in Firestore.
int _unreadMessageCount(Map<String, dynamic> data, String uid) {
  if (data['memberA'] != uid && data['memberB'] != uid) return 0;
  final key = data['memberA'] == uid ? 'unreadA' : 'unreadB';
  final count = data[key];
  if (count is int) return count < 0 ? 0 : count;
  // Backward compatibility for messages sent before this counter was added.
  return _hasUnreadMessage(data, uid) ? 1 : 0;
}

/// Exposes only the currently open chat, so the dashboard doesn't show an
/// incoming-message banner on top of that very conversation.
class PlayerChatVisibility {
  // Notifies the dashboard immediately when a chat opens, allowing it to
  // dismiss any banner for that conversation (regardless of how chat opened).
  static final ValueNotifier<String?> activeChat = ValueNotifier<String?>(null);

  static String? get activeChatId => activeChat.value;
  static set activeChatId(String? id) => activeChat.value = id;
}

/// A live unread-MESSAGE badge. Can be mounted in Play or the dashboard
/// header without manually synchronizing counter state across screens.
class PlayerInboxButton extends StatefulWidget {
  const PlayerInboxButton({
    super.key,
    required this.myName,
    this.color = _cyan,
  });

  final String myName;
  final Color color;

  @override
  State<PlayerInboxButton> createState() => _PlayerInboxButtonState();
}

class _PlayerInboxButtonState extends State<PlayerInboxButton> {
  late final String? _uid = FirebaseAuth.instance.currentUser?.uid;
  late final Stream<QuerySnapshot<Map<String, dynamic>>>? _chats =
      _uid == null ? null : FirebaseFirestore.instance
          .collection('playerChats')
          .where('members', arrayContains: _uid)
          .limit(60)
          .snapshots();

  @override
  Widget build(BuildContext context) {
    final uid = _uid;
    if (uid == null) return const SizedBox.shrink();
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _chats,
      builder: (context, snapshot) {
        final unread = snapshot.data?.docs.fold<int>(
              0,
              (total, chat) => total + _unreadMessageCount(chat.data(), uid),
            ) ?? 0;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            IconButton(
              tooltip: unread > 0
                  ? '$unread unread messages'
                  : 'Messages',
              visualDensity: VisualDensity.compact,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => PlayerInboxScreen(myName: widget.myName),
                ),
              ),
              icon: Icon(Icons.mark_chat_unread_outlined,
                  color: widget.color),
            ),
            if (unread > 0)
              Positioned(
                top: 0,
                right: 0,
                child: IgnorePointer(
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 18,
                        minHeight: 18),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.redAccent,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(unread > 99 ? '99+' : '$unread',
                        style: const TextStyle(color: Colors.white,
                            fontSize: 10, fontWeight: FontWeight.w900)),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Inbox allows returning to an existing conversation even after the players
/// move apart. Only chats where the signed-in user is a member are queried.
class PlayerInboxScreen extends StatelessWidget {
  const PlayerInboxScreen({super.key, required this.myName});

  final String myName;

  @override
  Widget build(BuildContext context) {
    final me = FirebaseAuth.instance.currentUser?.uid;
    if (me == null) {
      return const Scaffold(body: Center(child: Text('Please sign in.')));
    }
    return Scaffold(
      backgroundColor: _navy,
      appBar: AppBar(
        backgroundColor: _navy,
        title: const Text('Messages',
            style: TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: FirebaseFirestore.instance
            .collection('playerChats')
            .where('members', arrayContains: me)
            .limit(60)
            .snapshots(),
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('Could not load conversations. Check your '
                    'Firestore rules and internet connection.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _muted)),
              ),
            );
          }
          if (!snapshot.hasData) {
            return const Center(
                child: CircularProgressIndicator(color: _mint));
          }
          final chats = snapshot.data!.docs.toList()
            ..sort((a, b) {
              final at = (a.data()['lastMessageAt'] as Timestamp?)
                      ?.millisecondsSinceEpoch ?? 0;
              final bt = (b.data()['lastMessageAt'] as Timestamp?)
                      ?.millisecondsSinceEpoch ?? 0;
              return bt.compareTo(at);
            });
          if (chats.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(28),
                child: Text('No conversations yet. Tap a nearby avatar on '
                    'the Play map, then choose Message Player.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _muted, fontSize: 16)),
              ),
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.all(14),
            itemCount: chats.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final d = chats[index].data();
              final meIsA = d['memberA'] == me;
              final peerId =
                  (meIsA ? d['memberB'] : d['memberA'])?.toString() ?? '';
              final peerName =
                  (meIsA ? d['nameB'] : d['nameA'])?.toString() ?? 'Explorer';
              if (peerId.isEmpty) return const SizedBox.shrink();
              final preview = d['lastPreview']?.toString() ?? 'Conversation';
              final unread = _unreadMessageCount(d, me);
              return Material(
                color: _panel,
                borderRadius: BorderRadius.circular(16),
                child: ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14, vertical: 7),
                  leading: CircleAvatar(
                    backgroundColor: _cyan.withValues(alpha: .14),
                    child: Text(peerName.isEmpty
                        ? '?' : peerName.substring(0, 1).toUpperCase(),
                        style: const TextStyle(color: _cyan,
                            fontWeight: FontWeight.w900)),
                  ),
                  title: Text(peerName,
                      style: const TextStyle(
                        color: Colors.white, fontWeight: FontWeight.w800)),
                  subtitle: Text(preview, maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: _muted)),
                  trailing: unread > 0
                      ? Badge(
                          label: Text(unread > 99 ? '99+' : '$unread'),
                          child: const Icon(Icons.chevron_right_rounded,
                              color: _mint),
                        )
                      : const Icon(Icons.chevron_right_rounded, color: _muted),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => PlayerChatScreen(
                        peerId: peerId,
                        peerName: peerName,
                        myName: myName,
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// Real-time one-to-one chat. First write atomically creates the conversation
/// and its first message; later writes only update preview metadata.
class PlayerChatScreen extends StatefulWidget {
  const PlayerChatScreen({
    super.key,
    required this.peerId,
    required this.peerName,
    required this.myName,
    this.peerAvatarIndex,
  });

  final String peerId;
  final String peerName;
  final String myName;
  final int? peerAvatarIndex;

  @override
  State<PlayerChatScreen> createState() => _PlayerChatScreenState();
}

class _PlayerChatScreenState extends State<PlayerChatScreen> {
  final _input = TextEditingController();
  final _recorder = AudioRecorder();
  final _audioPlayer = AudioPlayer();
  StreamSubscription<void>? _completedSubscription;
  late final String? _me = FirebaseAuth.instance.currentUser?.uid;
  late final DocumentReference<Map<String, dynamic>>? _chat =
      _me == null || _me == widget.peerId
          ? null
          : FirebaseFirestore.instance
              .collection('playerChats')
              .doc(_conversationId(_me!, widget.peerId));
  // Metadata changes are needed for the very first message: the locally
  // created conversation initially has pending writes, then becomes confirmed
  // by Firestore. Without metadata events the UI can stay in the waiting state.
  late final Stream<DocumentSnapshot<Map<String, dynamic>>>? _chatStream =
      _chat?.snapshots(includeMetadataChanges: true);
  // Only the signed-in user can see their own block list. A server-side
  // rule on chat writes ALSO checks both users' block lists; this is not
  // just a disabled button and cannot be bypassed by another client.
  late final DocumentReference<Map<String, dynamic>>? _myBlockRef =
      _me == null ? null : FirebaseFirestore.instance
          .collection('users').doc(_me)
          .collection('blockedUsers').doc(widget.peerId);
  late final Stream<DocumentSnapshot<Map<String, dynamic>>>? _myBlockStream =
      _myBlockRef?.snapshots();
  bool _changingBlock = false;

  // Only subscribe to messages AFTER the parent conversation is confirmed.
  // Our Firestore rules authorize message reads using that parent document;
  // starting the query against a not-yet-committed parent can permanently end
  // the listener with permission-denied until the entire page is reopened.
  late Stream<QuerySnapshot<Map<String, dynamic>>>? _messagesStream =
      _newMessagesStream();
  bool _initialChatConfirmed = false;

  Stream<QuerySnapshot<Map<String, dynamic>>>? _newMessagesStream() =>
      _chat?.collection('messages')
          .orderBy('sentAt', descending: true)
          .limit(80)
          .snapshots();

  Timer? _recordTicker;
  Timer? _recordDeadline;
  DateTime? _recordStarted;
  bool _recordStarting = false;
  bool _voiceMode = false;
  bool _sendWhenReady = false;
  int _recordAttempt = 0;
  String _recordStatus = 'Preparing microphone…';
  String? _voiceError;
  bool _recording = false;
  bool _stopping = false;
  bool _sending = false;
  int _elapsedSeconds = 0;
  Uint8List? _voiceDraft;
  int? _draftDurationMs;
  String? _playingMessageId;
  DateTime? _lastMessageTime;
  String? _markingReadId;
  String? _lastMarkedReadId;

  @override
  void initState() {
    super.initState();
    PlayerChatVisibility.activeChatId = _chat?.id;
    _completedSubscription = _audioPlayer.onPlayerComplete.listen((_) {
      if (mounted) setState(() => _playingMessageId = null);
    });
  }

  @override
  void dispose() {
    if (PlayerChatVisibility.activeChatId == _chat?.id) {
      PlayerChatVisibility.activeChatId = null;
    }
    _recordTicker?.cancel();
    _recordDeadline?.cancel();
    unawaited(_closeRecorder());
    unawaited(_audioPlayer.dispose());
    _completedSubscription?.cancel();
    _input.dispose();
    super.dispose();
  }

  Future<void> _closeRecorder() async {
    try {
      if (_recording || _recordStarting || _voiceMode) await _recorder.cancel();
    } catch (_) {
      // The recorder may have already stopped while the page was closing.
    } finally {
      await _recorder.dispose();
    }
  }

  void _notice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text)));
  }

  Future<void> _markLatestMessageRead(String messageId) async {
    final chat = _chat;
    final me = _me;
    if (chat == null || me == null || !mounted) return;
    if (_markingReadId != null || _lastMarkedReadId == messageId) return;
    _markingReadId = messageId;
    try {
      // The Firestore rules allow each member to update their own read field
      // only; no one can acknowledge the other player's messages for them.
      // The transaction retries if a new message arrives while the player
      // is reading, preventing a race with an incoming +1 counter update.
      await FirebaseFirestore.instance.runTransaction<void>((transaction) async {
        final snapshot = await transaction.get(chat);
        if (!snapshot.exists) return;
        final data = snapshot.data() ?? <String, dynamic>{};
        if (_unreadMessageCount(data, me) == 0) return;
        final isA = data['memberA'] == me;
        transaction.update(chat, {
          (isA ? 'lastReadAtA' : 'lastReadAtB'): FieldValue.serverTimestamp(),
          (isA ? 'unreadA' : 'unreadB'): 0,
        });
      });
      _lastMarkedReadId = messageId;
    } catch (error) {
      debugPrint('Stepcoins: could not mark chat read: $error');
    } finally {
      _markingReadId = null;
    }
  }

  Future<void> _blockPeer() async {
    final ref = _myBlockRef;
    if (ref == null || _changingBlock) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Block player?'),
        content: Text('Block ${widget.peerName}? Neither of you will be able '
            'to send text or voice messages to the other until you unblock '
            'them. Previous messages will stay in the conversation.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Block'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _changingBlock = true);
    try {
      // Once the server commits this document, its Firestore rules reject
      // message writes in BOTH directions for this pair of users.
      await ref.set({'blockedAt': FieldValue.serverTimestamp()});
      if (_voiceMode && mounted) await _cancelVoice();
      _notice('${widget.peerName} is blocked. New messages will not arrive.');
    } catch (error) {
      _notice('Could not block this player. Check your connection and '
          'publish the updated Firestore rules. ($error)');
    } finally {
      if (mounted) setState(() => _changingBlock = false);
    }
  }

  Future<void> _unblockPeer() async {
    final ref = _myBlockRef;
    if (ref == null || _changingBlock) return;
    setState(() => _changingBlock = true);
    try {
      await ref.delete();
      _notice('${widget.peerName} is unblocked. Messaging is enabled again.');
    } catch (error) {
      _notice('Could not unblock this player: $error');
    } finally {
      if (mounted) setState(() => _changingBlock = false);
    }
  }

  Future<void> _sendText() async {
    if (_sending || _voiceMode || _recording || _recordStarting ||
        _stopping || _voiceDraft != null) return;
    final value = _input.text.trim();
    if (value.isEmpty) return;
    if (value.length > _maxTextLength) {
      _notice('Messages must be at most $_maxTextLength characters.');
      return;
    }
    final sent = await _sendMessage(text: value);
    if (sent && mounted) _input.clear();
  }

  Future<bool> _sendMessage({
    String? text,
    Uint8List? voice,
    int? durationMs,
  }) async {
    final chat = _chat;
    final me = _me;
    if (chat == null || me == null || _sending) return false;
    if (_lastMessageTime != null &&
        DateTime.now().difference(_lastMessageTime!) <
            const Duration(milliseconds: 900)) {
      _notice('Please wait a moment before sending another message.');
      return false;
    }
    final isVoice = voice != null;
    if (voice != null && (voice.isEmpty || voice.length > _maxVoiceBytes ||
        (durationMs ?? 0) < 500 || (durationMs ?? 0) > 20000)) {
      _notice('That voice note is too long. Please record a shorter one.');
      return false;
    }
    setState(() => _sending = true);
    try {
      final existing = await chat.get();
      final ids = [me, widget.peerId]..sort();
      final amA = ids.first == me;
      final newMessage = chat.collection('messages').doc();
      final voiceLabel = '🎤 Voice message';
      final preview = isVoice
          ? voiceLabel
          : (text!.length > 85 ? '${text.substring(0, 85)}…' : text);
      final metadata = <String, dynamic>{
        'lastMessageId': newMessage.id,
        'lastMessageAt': FieldValue.serverTimestamp(),
        'lastSenderId': me,
        'lastType': isVoice ? 'voice' : 'text',
        'lastPreview': preview,
      };
      final messageData = <String, dynamic>{
        'senderId': me,
        'type': isVoice ? 'voice' : 'text',
        'sentAt': FieldValue.serverTimestamp(),
        if (isVoice) ...{
          'audioBytes': Blob(voice!),
          'durationMs': durationMs,
        } else 'text': text,
      };
      final batch = FirebaseFirestore.instance.batch();
      if (existing.exists) {
        // Increment ONLY the receiver's unread counter. FieldValue.increment
        // is atomic even when two messages arrive close together.
        final recipientCounter = amA ? 'unreadB' : 'unreadA';
        batch.update(chat, {
          ...metadata,
          recipientCounter: FieldValue.increment(1),
        });
      } else {
        // The first message also starts the receiver's counter at one.
        batch.set(chat, {
          'memberA': ids.first,
          'memberB': ids.last,
          'members': ids,
          'nameA': amA ? widget.myName : widget.peerName,
          'nameB': amA ? widget.peerName : widget.myName,
          'createdAt': FieldValue.serverTimestamp(),
          'unreadA': amA ? 0 : 1,
          'unreadB': amA ? 1 : 0,
          ...metadata,
        });
      }
      batch.set(newMessage, messageData);
      await batch.commit();
      _lastMessageTime = DateTime.now();
      return true;
    } on FirebaseException catch (error) {
      if (error.code == 'permission-denied') {
        _notice('Message not delivered. Messaging may be blocked or '
            'unavailable in this conversation.');
      } else {
        _notice('Message not sent: ${error.message ?? error.code}');
      }
      return false;
    } catch (error) {
      _notice('Message not sent: $error');
      return false;
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  // The same send icon is always visible. It sends text in normal mode,
  // or finishes and sends the microphone recording in voice mode.
  Future<void> _sendComposer() async {
    if (_sending || _stopping) return;
    if (!_voiceMode) {
      await _sendText();
      return;
    }
    if (_recordStarting) {
      // A tap immediately after the Android permission dialog is not lost.
      setState(() {
        _sendWhenReady = true;
        _recordStatus = 'Microphone starting; will send when ready…';
      });
      return;
    }
    if (_recording || _voiceDraft != null) {
      await _stopVoice(send: true);
      return;
    }
    _notice('Microphone is not recording. Tap RETRY or X to cancel.');
  }

  Future<void> _startVoice() async {
    if (!mounted || _recordStarting || _recording || _sending || _stopping ||
        _voiceDraft != null) return;

    // UI changes immediately on tap; the Android permission request may take
    // several seconds, but the send icon NEVER disappears from the composer.
    final attempt = ++_recordAttempt;
    FocusScope.of(context).unfocus();
    setState(() {
      _voiceMode = true;
      _recordStarting = true;
      _recordStatus = 'Allow microphone permission if requested…';
      _voiceError = null;
      _sendWhenReady = false;
      _elapsedSeconds = 0;
      _recordStarted = null;
    });

    bool activeAttempt() => mounted && _voiceMode && attempt == _recordAttempt;
    try {
      // Stop voice-note playback before opening the microphone. The game's
      // separate background music player is not disposed or modified.
      try { await _audioPlayer.stop(); } catch (error) {
        debugPrint('Stepcoins voice playback stop: $error');
      }
      if (!activeAttempt()) return;
      if (mounted) setState(() => _playingMessageId = null);

      // record 7.x will request Android RECORD_AUDIO on the first call.
      var granted = await _recorder.hasPermission()
          .timeout(const Duration(seconds: 15));
      if (!activeAttempt()) return;
      if (!granted) {
        // Some Android devices report stale permission immediately after the
        // first system dialog is closed. Recheck without another prompt.
        await Future<void>.delayed(const Duration(milliseconds: 350));
        granted = await _recorder.hasPermission(request: false)
            .timeout(const Duration(seconds: 8));
      }
      if (!activeAttempt()) return;
      if (!granted) {
        throw StateError('Microphone permission is off. In Android Settings, '
            'open Apps → Stepcoins → Permissions → Microphone and select '
            'Allow while using the app.');
      }
      setState(() => _recordStatus = 'Starting microphone…');

      // Android often resumes after its native permission dialog asynchronously.
      // Never call the native recorder while the Flutter activity is paused.
      if (!kIsWeb) {
        for (var retry = 0; retry < 20; retry++) {
          if (!activeAttempt()) return;
          final lifecycle = WidgetsBinding.instance.lifecycleState;
          if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      if (!activeAttempt()) return;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (!activeAttempt()) return;

      final suffix = DateTime.now().microsecondsSinceEpoch;
      final path = kIsWeb
          ? 'stepcoins_voice_$suffix.webm'
          : '${(await getTemporaryDirectory()).path}/stepcoins_voice_$suffix.m4a';
      if (!activeAttempt()) return;
      final config = kIsWeb
          ? const RecordConfig(
              encoder: AudioEncoder.opus,
              bitRate: 24000,
              numChannels: 1,
            )
          : const RecordConfig(
              encoder: AudioEncoder.aacLc,
              bitRate: 24000,
              numChannels: 1,
              audioInterruption: AudioInterruptionMode.none,
            );
      await _recorder.start(config, path: path)
          .timeout(const Duration(seconds: 12));
      if (!activeAttempt()) {
        // The user tapped X while native start() was running.
        try { await _recorder.cancel(); } catch (_) {}
        return;
      }

      // Some devices briefly return false just after start completes. Wait
      // for the actual recorder state rather than immediately resetting UI.
      var confirmed = false;
      for (var retry = 0; retry < 10; retry++) {
        if (!activeAttempt()) {
          try { await _recorder.cancel(); } catch (_) {}
          return;
        }
        confirmed = await _recorder.isRecording();
        if (confirmed) break;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (!confirmed) {
        throw StateError('Recorder did not start even though permission was '
            'granted. Check the phone Microphone access switch and try again.');
      }
      if (!activeAttempt()) {
        try { await _recorder.cancel(); } catch (_) {}
        return;
      }

      _recordStarted = DateTime.now();
      _recordTicker?.cancel();
      _recordDeadline?.cancel();
      setState(() {
        _recordStarting = false;
        _recording = true;
        _recordStatus = 'Recording';
        _voiceError = null;
        _elapsedSeconds = 0;
      });
      _recordTicker = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (!mounted || !_recording || _recordStarted == null) return;
        final seconds = DateTime.now()
            .difference(_recordStarted!)
            .inSeconds.clamp(0, _maxVoiceSeconds).toInt();
        if (seconds != _elapsedSeconds) {
          setState(() => _elapsedSeconds = seconds);
        }
      });
      // Limit the capture only, not the user's decision to send it.
      _recordDeadline = Timer(
        const Duration(seconds: _maxVoiceSeconds),
        () => unawaited(_stopVoice(send: false)),
      );
      if (_sendWhenReady) {
        _sendWhenReady = false;
        // Give the audio encoder time to write a nonempty voice clip.
        await Future<void>.delayed(const Duration(milliseconds: 650));
        if (mounted && _voiceMode && _recording) {
          await _stopVoice(send: true);
        }
      }
    } catch (error) {
      // Keep the recording bar and SEND visible. Show a retry control instead
      // of silently going back to the text input or leaving a disabled X.
      try { await _recorder.cancel(); } catch (_) {}
      if (activeAttempt()) {
        setState(() {
          _recordStarting = false;
          _recording = false;
          _sendWhenReady = false;
          _voiceError = error.toString();
          _recordStatus = 'Microphone could not start';
        });
        _notice('Could not start microphone. Tap RETRY in the recording bar.');
      }
      debugPrint('Stepcoins voice recording start failed: $error');
    } finally {
      if (activeAttempt() && _recordStarting) {
        setState(() => _recordStarting = false);
      }
    }
  }

  Future<void> _cancelVoice() async {
    if (_stopping || _sending) return;
    // Invalidate async permission/start work BEFORE changing composer state.
    ++_recordAttempt;
    _sendWhenReady = false;
    if (_recordStarting) {
      setState(() {
        _recordStarting = false;
        _voiceMode = false;
        _recording = false;
        _voiceError = null;
      });
      // _startVoice cancels any recorder that starts after this point.
      return;
    }
    if (_recording) {
      await _stopVoice(send: false, discard: true);
      return;
    }
    _recordTicker?.cancel();
    _recordDeadline?.cancel();
    if (mounted) {
      setState(() {
        _voiceMode = false;
        _voiceDraft = null;
        _draftDurationMs = null;
        _voiceError = null;
        _recordStarted = null;
      });
    }
  }

  Future<void> _stopVoice({required bool send, bool discard = false}) async {
    if (_recordStarting || _stopping ||
        (!_recording && _voiceDraft == null)) return;
    final wasRecording = _recording;
    setState(() {
      _stopping = true;
      _recording = false;
      _recordStatus = send ? 'Sending voice message…' : 'Finishing recording…';
    });
    _recordTicker?.cancel();
    _recordDeadline?.cancel();
    final elapsed = DateTime.now()
        .difference(_recordStarted ?? DateTime.now())
        .inMilliseconds.clamp(0, 20000).toInt();
    try {
      if (wasRecording) {
        if (discard) {
          await _recorder.cancel();
        } else {
          final path = await _recorder.stop();
          if (path == null || path.isEmpty) {
            throw StateError('Android did not return an audio file.');
          }
          final bytes = await XFile(path).readAsBytes();
          if (elapsed < 500 || bytes.isEmpty) {
            throw StateError('Voice note is empty. Record for at least '
                'one second, then press Send.');
          }
          if (bytes.length > _maxVoiceBytes) {
            throw StateError('Voice note exceeded $_maxVoiceBytes bytes. '
                'Try a shorter recording.');
          }
          _voiceDraft = bytes;
          _draftDurationMs = elapsed;
        }
      }
      if (discard) {
        if (mounted) setState(() {
          _voiceMode = false;
          _voiceDraft = null;
          _draftDurationMs = null;
          _voiceError = null;
          _recordStarted = null;
        });
      } else if (send && _voiceDraft != null) {
        final success = await _sendMessage(
          voice: _voiceDraft,
          durationMs: _draftDurationMs,
        );
        if (success && mounted) {
          // Only after Firebase confirms the message do we show typing again.
          setState(() {
            _voiceMode = false;
            _voiceDraft = null;
            _draftDurationMs = null;
            _voiceError = null;
            _recordStarted = null;
          });
        } else if (mounted) {
          setState(() => _voiceError = 'Voice was recorded but not sent. '
              'Check your connection and tap Send again.');
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() => _voiceError = 'Could not finish voice: $error');
        _notice('Voice error: $error');
      }
    } finally {
      _stopping = false;
      if (mounted) setState(() {});
    }
  }

  String _voiceMimeType(Uint8List bytes) {
    // WebM starts with the EBML header; native AAC recordings use MP4/M4A.
    if (bytes.length >= 4 &&
        bytes[0] == 0x1A && bytes[1] == 0x45 &&
        bytes[2] == 0xDF && bytes[3] == 0xA3) {
      return 'audio/webm';
    }
    return 'audio/mp4';
  }

  Future<void> _playVoice(String id, Object? rawBytes) async {
    if (rawBytes is! Blob) {
      _notice('This voice message could not be opened.');
      return;
    }
    try {
      if (_playingMessageId == id) {
        await _audioPlayer.stop();
        if (mounted) setState(() => _playingMessageId = null);
        return;
      }
      await _audioPlayer.stop();
      if (mounted) setState(() => _playingMessageId = id);
      // On Android/iOS a temporary M4A/WebM file is more reliable than an
      // in-memory data URI when using the native audio player.
      final bytes = rawBytes.bytes;
      final mime = _voiceMimeType(bytes);
      if (kIsWeb) {
        await _audioPlayer.play(BytesSource(bytes, mimeType: mime));
      } else {
        final suffix = mime == 'audio/webm' ? 'webm' : 'm4a';
        final directory = await getTemporaryDirectory();
        final output = '${directory.path}/stepcoins_incoming_$id.$suffix';
        await XFile.fromData(bytes, mimeType: mime).saveTo(output);
        await _audioPlayer.play(DeviceFileSource(output));
      }
    } catch (error) {
      if (mounted) setState(() => _playingMessageId = null);
      _notice('Could not play the voice note: $error');
    }
  }

  Widget _messageBubble(
    QueryDocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data();
    final mine = data['senderId'] == _me;
    final isVoice = data['type'] == 'voice';
    final time = _shortTime(data['sentAt'] as Timestamp?, context);
    final duration = (data['durationMs'] as num?)?.toInt() ?? 0;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * .80),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          padding: const EdgeInsets.fromLTRB(13, 10, 13, 8),
          decoration: BoxDecoration(
            color: mine ? const Color(0xFF245A63) : _panel,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isVoice)
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _playVoice(doc.id, data['audioBytes']),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        vertical: 6, horizontal: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _playingMessageId == doc.id
                              ? Icons.stop_circle_outlined
                              : Icons.play_circle_outline_rounded,
                          color: _mint,
                          size: 32,
                        ),
                        const SizedBox(width: 8),
                        Text('Voice note • ${(duration / 1000).ceil()}s',
                            style: const TextStyle(color: Colors.white)),
                      ],
                    ),
                  ),
                )
              else
                Text(data['text']?.toString() ?? '',
                    style: const TextStyle(
                        color: Colors.white, fontSize: 15, height: 1.35)),
              const SizedBox(height: 4),
              Text(time, style: const TextStyle(
                  color: Color(0xFFB3C5D0), fontSize: 10)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _messages() {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _chatStream,
      builder: (context, chatSnapshot) {
        if (chatSnapshot.hasError) {
          return const Center(
            child: Text('Unable to load chat. Check Firestore access rules.',
                style: TextStyle(color: _muted)),
          );
        }
        if (!chatSnapshot.hasData) {
          return const Center(
              child: CircularProgressIndicator(color: _mint));
        }
        if (!chatSnapshot.data!.exists) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(28),
              child: Text(
                'Say hello! Your first message will start this private chat. '
                'You can keep talking after you walk away.',
                textAlign: TextAlign.center,
                style: TextStyle(color: _muted, fontSize: 15),
              ),
            ),
          );
        }
        // The first sent message creates both chat and message in one batch.
        // Firestore emits the chat immediately from local cache before the
        // server commits it. Don't subscribe to messages during that gap,
        // otherwise the message-list rules may deny the initial listener.
        // Once confirmed, keep the listener mounted while later messages are
        // being sent, so the conversation never flickers during normal use.
        if (!_initialChatConfirmed) {
          if (chatSnapshot.data!.metadata.hasPendingWrites) {
            return const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: _mint),
                  SizedBox(height: 14),
                  Text('Starting your conversation…',
                      style: TextStyle(color: _muted)),
                ],
              ),
            );
          }
          _initialChatConfirmed = true;
        }
        final latestChat = chatSnapshot.data!.data() ?? <String, dynamic>{};
        final lastMessageId = latestChat['lastMessageId']?.toString();
        final me = _me;
        if (me != null && lastMessageId != null &&
            _unreadMessageCount(latestChat, me) > 0 &&
            _markingReadId != lastMessageId &&
            _lastMarkedReadId != lastMessageId) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) unawaited(_markLatestMessageRead(lastMessageId));
          });
        }
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: _messagesStream,
          builder: (context, messages) {
            if (messages.hasError) {
              final error = messages.error;
              final errorCode = error is FirebaseException
                  ? error.code : 'connection-error';
              debugPrint('Stepcoins chat messages stream error: $error');
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.wifi_off_rounded,
                          size: 34, color: _muted),
                      const SizedBox(height: 10),
                      const Text('Could not load chat messages.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white)),
                      const SizedBox(height: 7),
                      Text('Error: $errorCode',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: _muted,
                              fontSize: 12)),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: () => setState(() {
                          _messagesStream = _newMessagesStream();
                        }),
                        icon: const Icon(Icons.refresh_rounded),
                        label: const Text('Retry loading'),
                      ),
                    ],
                  ),
                ),
              );
            }
            if (!messages.hasData) {
              return const Center(
                  child: CircularProgressIndicator(color: _mint));
            }
            return ListView.builder(
              reverse: true,
              padding: const EdgeInsets.symmetric(vertical: 10),
              itemCount: messages.data!.docs.length,
              itemBuilder: (context, index) =>
                  _messageBubble(messages.data!.docs[index]),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final chat = _chat;
    final avatar = widget.peerAvatarIndex;
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _myBlockStream,
      builder: (context, blockSnapshot) {
        final blockedByMe = blockSnapshot.data?.exists ?? false;
        final blockUnavailable = blockSnapshot.hasError;
        final blockLoading = !blockSnapshot.hasData && !blockUnavailable;
        // Wait for the private block-list read before enabling messaging.
        final canMessage = blockSnapshot.hasData &&
            !blockedByMe && !blockUnavailable;
        return Scaffold(
      backgroundColor: _navy,
      appBar: AppBar(
        backgroundColor: _navy,
        titleSpacing: 0,
        title: Row(
          children: [
            CircleAvatar(
              radius: 18,
              backgroundColor: _panel,
              backgroundImage: avatar == null ? null : AssetImage(
                'assets/avatars/tier_${avatar.clamp(0, 19).toString().padLeft(2, '0')}.png'),
              child: avatar == null
                  ? const Icon(Icons.person, color: _mint) : null,
            ),
            const SizedBox(width: 9),
            Flexible(
              child: Text(widget.peerName,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontWeight: FontWeight.w800, fontSize: 19)),
            ),
          ],
        ),
        actions: [
          if (_myBlockRef != null)
            PopupMenuButton<String>(
              tooltip: 'Conversation options',
              enabled: !blockUnavailable &&
                  blockSnapshot.hasData && !_changingBlock,
              icon: const Icon(Icons.more_vert_rounded),
              onSelected: (value) {
                if (value == 'block') {
                  unawaited(_blockPeer());
                } else if (value == 'unblock') {
                  unawaited(_unblockPeer());
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem<String>(
                  value: blockedByMe ? 'unblock' : 'block',
                  child: Row(
                    children: [
                      Icon(blockedByMe
                          ? Icons.lock_open_rounded : Icons.block_rounded),
                      const SizedBox(width: 10),
                      Text(blockedByMe ? 'Unblock player' : 'Block player'),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
      body: chat == null
          ? const Center(child: Text('Please sign in to chat.'))
          : Column(
              children: [
                Expanded(child: _messages()),
                if (!canMessage)
                  SafeArea(
                    top: false,
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 18),
                      color: _panel,
                      child: Row(
                        children: [
                          if (blockLoading)
                            const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2, color: _mint),
                            )
                          else
                            Icon(blockUnavailable
                                    ? Icons.error_outline_rounded
                                    : Icons.block_rounded,
                                color: Colors.redAccent),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              blockLoading
                                  ? 'Checking your messaging preferences…'
                                  : blockUnavailable
                                      ? 'Could not check your block list. '
                                        'Check your Firestore rules or connection.'
                                      : 'You blocked ${widget.peerName}. '
                                        'Neither player can send new messages '
                                        'until you unblock them from the menu.',
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (canMessage) SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                    color: _panel,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Stable composer: microphone/cancel on the left,
                        // recording status OR typing in the middle, and ONE
                        // send icon on the right throughout the whole flow.
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            IconButton(
                              tooltip: _voiceMode
                                  ? 'Cancel and return to typing'
                                  : 'Start voice recording',
                              onPressed: _sending || _stopping
                                  ? null
                                  : (_voiceMode ? _cancelVoice : _startVoice),
                              icon: Icon(
                                _voiceMode ? Icons.close_rounded : Icons.mic,
                                color: _voiceMode ? Colors.redAccent : _mint,
                              ),
                            ),
                            Expanded(
                              child: _voiceMode
                                  ? Container(
                                      constraints: const BoxConstraints(
                                          minHeight: 55),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 12, vertical: 7),
                                      decoration: BoxDecoration(
                                        color: _navy,
                                        borderRadius: BorderRadius.circular(18),
                                        border: Border.all(
                                          color: _voiceError != null
                                              ? Colors.redAccent
                                              : Colors.redAccent.withValues(
                                                  alpha: .45),
                                        ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Row(
                                            children: [
                                              Icon(
                                                _voiceError != null
                                                    ? Icons.error_outline
                                                    : _recordStarting
                                                        ? Icons.mic_none_rounded
                                                        : _voiceDraft != null
                                                            ? Icons.check_circle
                                                            : Icons.fiber_manual_record,
                                                size: 17,
                                                color: _voiceError != null ||
                                                        _recording
                                                    ? Colors.redAccent
                                                    : _mint,
                                              ),
                                              const SizedBox(width: 7),
                                              Expanded(
                                                child: Text(
                                                  _voiceError != null
                                                      ? (_voiceDraft != null
                                                          ? 'Voice ready — not sent'
                                                          : 'Microphone failed')
                                                      : _recordStarting
                                                          ? _recordStatus
                                                          : _stopping || _sending
                                                              ? _recordStatus
                                                              : _recording
                                                                  ? 'REC ${_elapsedSeconds}s / ${_maxVoiceSeconds}s'
                                                                  : 'Voice ready • ${((_draftDurationMs ?? 0) / 1000).ceil()}s',
                                                  maxLines: 2,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                              if (_recordStarting)
                                                const SizedBox(
                                                  width: 16,
                                                  height: 16,
                                                  child: CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                    color: _mint,
                                                  ),
                                                ),
                                            ],
                                          ),
                                          const SizedBox(height: 5),
                                          if (_voiceError != null) ...[
                                            Text(
                                              _voiceError!,
                                              style: const TextStyle(
                                                color: Color(0xFFFFB6B6),
                                                fontSize: 11,
                                              ),
                                            ),
                                            if (_voiceDraft == null)
                                              TextButton.icon(
                                                onPressed: _sending || _stopping
                                                    ? null : _startVoice,
                                                icon: const Icon(Icons.refresh,
                                                    size: 17),
                                                label: const Text('RETRY MICROPHONE'),
                                                style: TextButton.styleFrom(
                                                  foregroundColor: _mint,
                                                  visualDensity: VisualDensity.compact,
                                                ),
                                              ),
                                          ] else
                                            LinearProgressIndicator(
                                              value: _recording ||
                                                      _voiceDraft != null
                                                  ? (_recording
                                                      ? _elapsedSeconds /
                                                          _maxVoiceSeconds
                                                      : 1.0)
                                                  : 0,
                                              minHeight: 4,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                              color: Colors.redAccent,
                                              backgroundColor:
                                                  const Color(0xFF445565),
                                            ),
                                        ],
                                      ),
                                    )
                                  : TextField(
                                      controller: _input,
                                      maxLength: _maxTextLength,
                                      maxLines: 4,
                                      minLines: 1,
                                      textCapitalization:
                                          TextCapitalization.sentences,
                                      style: const TextStyle(color: Colors.white),
                                      decoration: InputDecoration(
                                        hintText:
                                            'Message ${widget.peerName}…',
                                        hintStyle:
                                            const TextStyle(color: _muted),
                                        counterText: '',
                                        filled: true,
                                        fillColor: _navy,
                                        isDense: true,
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(22),
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                    ),
                            ),
                            IconButton(
                              tooltip: _voiceMode
                                  ? 'Stop and send voice message'
                                  : 'Send text message',
                              onPressed: _sending || _stopping
                                  ? null : _sendComposer,
                              icon: _sending || _stopping
                                  ? const SizedBox(
                                      width: 21,
                                      height: 21,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2, color: _mint),
                                    )
                                  : const Icon(Icons.send_rounded,
                                      color: _cyan),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
        );
      },
    );
  }
}
