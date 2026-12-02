import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'selfie_studio_screen.dart';
import 'live_step_service.dart';
import 'fitness_history_service.dart';
import 'fitness_history_screen.dart';
import 'play_map_screen.dart';
import 'player_chat_screen.dart';
import 'stepcoins_audio_service.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

// Stepcoins dashboard shell. Fitness and map services are deliberately not
// simulated: connect verified device telemetry and GPS services in later phases.
const _navy = Color(0xFF101E2C);
const _panel = Color(0xFF192A39);
const _mint = Color(0xFFB9F581);
const _muted = Color(0xFF9EADB9);
const _blue = Color(0xFF369BFF);
const _cyan = Color(0xFF66DAFF);
const _gold = Color(0xFFFFC85C);

// Avatar catalog: 20 unique portraits and the specified 250-XP increments.
const _avatarNames = <String>[
  'Rookie',
  'Walker',
  'Explorer',
  'Hiker',
  'Trailblazer',
  'Adventurer',
  'Ranger',
  'Pathfinder',
  'Navigator',
  'Elite Hiker',
  'Legend',
  'City Scout',
  'Urban Trekker',
  'Fitness Ranger',
  'Step Champion',
  'Summit Guardian',
  'Sunrise Runner',
  'Aurora Scout',
  'Mystic Pathfinder',
  'Stepcoins Master',
];
const _avatarAccent = <Color>[
  Color(0xFF4CDD96),
  Color(0xFF8BC7FF),
  Color(0xFFF6BA5A),
  Color(0xFFD58AFF),
  Color(0xFF60B6FF),
  Color(0xFFC9D6EF),
  Color(0xFFEDC26D),
  Color(0xFFFFCA65),
  Color(0xFFB184FF),
  Color(0xFFC678FF),
  Color(0xFFFFCB63),
  Color(0xFF78E0D9),
  Color(0xFF5AA9FF),
  Color(0xFFE78CAF),
  Color(0xFFFFC86F),
  Color(0xFF87C0FA),
  Color(0xFFD1A6FF),
  Color(0xFFE66AE8),
  Color(0xFF9EA9FF),
  Color(0xFFFFD064),
];

String _avatarAsset(int index) =>
    "assets/avatars/tier_${index.toString().padLeft(2, '0')}.png";

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key, this.onOpenMap, this.onDeleteAccount});
  final VoidCallback? onOpenMap;
  // Retained only for compatibility with callers of older dashboard versions.
  // No account-deletion control is displayed in Settings.
  final VoidCallback? onDeleteAccount;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))..repeat(reverse: true);
  final LiveStepService liveSteps = LiveStepService();
  FitnessHistoryRecorder? _fitnessHistory;
  final StepcoinsAudioService _audio = StepcoinsAudioService();
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>?
      _chatNotificationSubscription;
  // Keep only one transient incoming-message banner at a time.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>?
      _activeChatBanner;
  Timer? _chatBannerTimer;
  String? _activeChatBannerChatId;
  final Map<String, String> _observedChatMessages = {};
  bool _chatNotificationsInitialized = false;
  String _chatDisplayName = 'Explorer';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PlayerChatVisibility.activeChat.addListener(_hideBannerWhenChatOpened);
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null) {
      // The user document is the single source of truth for both audio
      // preferences. The service listens even when Play/Chat is on top.
      _audio.startForUser(uid);
      _fitnessHistory = FitnessHistoryRecorder(uid: uid);
      _listenForNewChatMessages(uid);
      // Load any unsynced session from a previous forced app close.
      unawaited(_fitnessHistory!.initialize());
    }
    liveSteps.addListener(_refreshSteps);
    unawaited(liveSteps.start());
  }

  void _refreshSteps() {
    _fitnessHistory?.record(
      steps: liveSteps.steps,
      distanceKm: liveSteps.distanceKm,
      caloriesKcal: liveSteps.estimatedKcal,
    );
    if (mounted) setState(() {});
  }

  void _dismissChatBanner() {
    _chatBannerTimer?.cancel();
    _chatBannerTimer = null;
    _activeChatBanner?.close();
    _activeChatBanner = null;
    _activeChatBannerChatId = null;
  }

  void _hideBannerWhenChatOpened() {
    if (PlayerChatVisibility.activeChatId == _activeChatBannerChatId &&
        _activeChatBannerChatId != null) {
      _dismissChatBanner();
    }
  }

  // Show a lightweight notification while Stepcoins is open, even if the
  // player is browsing Fitness, Avatars, Settings, or Play. The first snapshot
  // is a baseline: old messages are represented by the unread badge instead.
  void _listenForNewChatMessages(String myUid) {
    _chatNotificationSubscription = FirebaseFirestore.instance
        .collection('playerChats')
        .where('members', arrayContains: myUid)
        .limit(60)
        .snapshots()
        .listen((snapshot) {
      for (final chat in snapshot.docs) {
        final data = chat.data();
        final latestId = data['lastMessageId']?.toString();
        if (latestId == null || latestId.isEmpty) continue;
        final previous = _observedChatMessages[chat.id];
        _observedChatMessages[chat.id] = latestId;
        if (!_chatNotificationsInitialized || previous == latestId ||
            data['lastSenderId'] == myUid ||
            PlayerChatVisibility.activeChatId == chat.id || !mounted) {
          continue;
        }
        final meIsA = data['memberA'] == myUid;
        final peerId = (meIsA ? data['memberB'] : data['memberA'])?.toString();
        if (peerId == null || peerId.isEmpty) continue;
        final peerName = (meIsA ? data['nameB'] : data['nameA'])
                ?.toString() ?? 'Explorer';
        final preview = data['lastType'] == 'voice'
            ? 'sent you a voice message'
            : 'sent you a message';
        // Replace the previous message banner and never let a queued banner
        // linger. The unread badge is tracked separately in Firestore.
        _dismissChatBanner();
        final messenger = ScaffoldMessenger.of(context);
        final banner = messenger.showSnackBar(
          SnackBar(
            content: Text('$peerName $preview'),
            duration: const Duration(seconds: 3),
            action: SnackBarAction(
              label: 'OPEN',
              onPressed: () {
                _dismissChatBanner();
                if (!mounted) return;
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => PlayerChatScreen(
                    peerId: peerId,
                    peerName: peerName,
                    myName: _chatDisplayName,
                  ),
                ));
              },
            ),
          ),
        );
        _activeChatBanner = banner;
        _activeChatBannerChatId = chat.id;
        // Force dismissal after three seconds even if an accessibility
        // service extends SnackBarAction's normal timeout on Android.
        _chatBannerTimer = Timer(const Duration(seconds: 3), () {
          if (identical(_activeChatBanner, banner)) {
            _dismissChatBanner();
          }
        });
        unawaited(banner.closed.then((_) {
          if (identical(_activeChatBanner, banner)) {
            _chatBannerTimer?.cancel();
            _chatBannerTimer = null;
            _activeChatBanner = null;
            _activeChatBannerChatId = null;
          }
        }));
      }
      _chatNotificationsInitialized = true;
    }, onError: (Object error) {
      debugPrint('Stepcoins chat notifications unavailable: $error');
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _audio.onLifecycleChanged(state);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.inactive) {
      // Android may kill a process without ever calling dispose().
      // Each step has already been journaled locally; flush to cloud too.
      final recorder = _fitnessHistory;
      if (recorder != null) unawaited(recorder.flush());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    PlayerChatVisibility.activeChat.removeListener(_hideBannerWhenChatOpened);
    _dismissChatBanner();
    unawaited(_chatNotificationSubscription?.cancel() ?? Future<void>.value());
    unawaited(_audio.dispose());
    liveSteps.removeListener(_refreshSteps);
    liveSteps.dispose();
    final recorder = _fitnessHistory;
    if (recorder != null) {
      unawaited(recorder.finish());
      recorder.dispose();
    }
    _pulse.dispose();
    super.dispose();
  }
  int selected = 0;
  bool darkMode = true;
  // Optimistic values while the corresponding Firestore write is pending.
  bool? _pendingMusic;
  bool? _pendingSound;
  bool _visibilitySaving = false;
  bool signingOut = false;

  User? get user => FirebaseAuth.instance.currentUser;
  Stream<DocumentSnapshot<Map<String, dynamic>>>? get profileStream {
    final uid = user?.uid;
    if (uid == null) return null;
    return FirebaseFirestore.instance.collection('users').doc(uid).snapshots();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: profileStream,
      builder: (context, snapshot) {
        final profile = snapshot.data?.data() ?? <String, dynamic>{};
        final xp = _integer(profile['xp'] ?? profile['totalXP'] ?? profile['xpBalance']);
        final lifetime = _integer(profile['lifetimeXP'] ?? profile['lifetimeXp'] ?? profile['totalXpEarned']);
        final name = _displayName(profile, user);
        _chatDisplayName = name;
        final headings = ['Your activity', 'Explore & play', 'Avatar collection', 'Your settings'];
        return Theme(
          data: ThemeData(
            useMaterial3: true,
            brightness: darkMode ? Brightness.dark : Brightness.light,
            scaffoldBackgroundColor: darkMode ? _navy : const Color(0xFFF2F5F7),
            colorScheme: ColorScheme.fromSeed(seedColor: _mint, brightness: darkMode ? Brightness.dark : Brightness.light),
          ),
          child: Scaffold(
            backgroundColor: darkMode ? _navy : const Color(0xFFF2F5F7),
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              title: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.route_rounded, color: _mint), SizedBox(width: 9),
                Text('stepcoins', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: -0.7)),
              ]),
              actions: [
                if (selected != 1)
                  PlayerInboxButton(myName: name),
                Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: Center(child: _Pill(icon: Icons.bolt_rounded, text: xp == null ? 'XP —' : '$xp XP', color: _blue)),
                ),
              ],
            ),
            body: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  // Keep one PlayMapScreen mounted for the entire signed-in
                  // dashboard session.  GPS and compass start on Fitness, and
                  // leaving/re-entering Play does not dispose FlutterMap/tiles.
                  child: SizedBox.expand(
                    child: Stack(children: [
                      Offstage(
                        offstage: selected == 1,
                        child: ListView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
                    children: [
                      TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0, end: 1),
                        duration: const Duration(milliseconds: 650),
                        curve: Curves.easeOutCubic,
                        builder: (context, value, child) => Opacity(
                          opacity: value,
                          child: Transform.translate(offset: Offset(0, 18 * (1 - value)), child: child),
                        ),
                        child: Container(
                          padding: const EdgeInsets.all(18),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(colors: darkMode
                              ? [const Color(0xFF183B65), const Color(0xFF172B41)]
                              : [const Color(0xFFD9EDFF), Colors.white]),
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(color: _blue.withValues(alpha: .45)),
                          ),
                          child: Row(children: [
                            Container(
                              width: 50, height: 50,
                              decoration: BoxDecoration(color: _blue.withValues(alpha: .20), borderRadius: BorderRadius.circular(16)),
                              child: const Icon(Icons.waving_hand_rounded, color: _gold, size: 28),
                            ),
                            const SizedBox(width: 13),
                            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              const Text('WELCOME BACK, EXPLORER', style: TextStyle(color: _cyan, fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
                              const SizedBox(height: 4),
                              Text('Hey, ${name.split(' ').first}!', maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900, letterSpacing: -.8)),
                              const SizedBox(height: 3),
                              const Text('Make every step count ✨', style: TextStyle(fontSize: 12, color: _muted)),
                            ])),
                          ]),
                        ),
                      ),
                      const SizedBox(height: 20),
                      Row(children: [
                        Expanded(child: Text(headings[selected], style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900, letterSpacing: -1))),
                        if (selected == 1) AnimatedBuilder(
                          animation: _pulse,
                          builder: (context, child) => Transform.scale(scale: 1 + _pulse.value * .12, child: child),
                          child: const Icon(Icons.sports_esports_rounded, color: _blue, size: 32),
                        ),
                      ]),
                      const SizedBox(height: 8),
                      Text(['Every step takes you further.', 'Your city is your playground.', 'Keep walking. Unlock your next look.', 'Make Stepcoins yours.'][selected], style: TextStyle(color: darkMode ? _muted : Colors.blueGrey)),
                      const SizedBox(height: 22),
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 320),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        transitionBuilder: (child, animation) => FadeTransition(
                          opacity: animation,
                          child: SlideTransition(position: Tween<Offset>(begin: const Offset(.04, .04), end: Offset.zero).animate(animation), child: child),
                        ),
                        child: KeyedSubtree(
                          key: ValueKey(selected),
                          child: selected == 0 ? _fitness(profile)
                            : selected == 1 ? const SizedBox.shrink()
                            : selected == 2 ? _shop(xp, lifetime, profile)
                            : _settings(name, profile),
                        ),
                      ),
                    ],
                        ), // dashboard scrolling content
                      ), // hidden only while Play is selected
                      // This map is NEVER conditional or inside AnimatedSwitcher.
                      // Offstage still lays out and retains its State, allowing
                      // GPS to warm up before Play is tapped.
                      Offstage(
                        offstage: selected != 1,
                        child: SizedBox.expand(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                            child: const PlayMapScreen(),
                          ),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
            bottomNavigationBar: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
                child: Container(
                  decoration: BoxDecoration(
                    color: darkMode ? _panel : Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: darkMode ? const Color(0xFF2C4050) : const Color(0xFFE2E8ED), width: 1.2),
                    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: .12), blurRadius: 18, offset: const Offset(0, 5))],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: NavigationBar(
                    height: 72,
                    backgroundColor: Colors.transparent,
                    elevation: 0,
                    selectedIndex: selected,
                    onDestinationSelected: (index) => setState(() => selected = index),
                    indicatorColor: _blue.withValues(alpha: .16),
                    labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                    destinations: [
                      const NavigationDestination(icon: Icon(Icons.monitor_heart_outlined), selectedIcon: Icon(Icons.monitor_heart, color: _mint), label: 'Fitness'),
                      NavigationDestination(
                        icon: AnimatedBuilder(
                          animation: _pulse,
                          builder: (context, child) => Transform.scale(scale: 1 + _pulse.value * .08, child: child),
                          child: Container(
                            padding: const EdgeInsets.all(9),
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(colors: [_blue, _cyan]),
                              borderRadius: BorderRadius.circular(14),
                              boxShadow: [BoxShadow(color: _blue.withValues(alpha: .28), blurRadius: 10)],
                            ),
                            child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 23),
                          ),
                        ),
                        selectedIcon: Container(
                          padding: const EdgeInsets.all(9),
                          decoration: BoxDecoration(color: _blue, borderRadius: BorderRadius.circular(14)),
                          child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 23),
                        ),
                        label: 'Play',
                      ),
                      const NavigationDestination(icon: Icon(Icons.emoji_events_outlined), selectedIcon: Icon(Icons.emoji_events, color: _gold), label: 'Avatars'),
                      const NavigationDestination(icon: Icon(Icons.tune_outlined), selectedIcon: Icon(Icons.tune, color: _mint), label: 'Settings'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _fitness(Map<String, dynamic> data) {
    final steps = liveSteps.steps;
    final km = liveSteps.distanceKm;
    final kcal = liveSteps.estimatedKcal;
    final progress = (km / 25).clamp(0.0, 1.0);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const _SectionLabel('LIVE WALKING SESSION', Icons.directions_walk_rounded),
        const SizedBox(height: 10),
        Text(liveSteps.status, style: const TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 16),
        LayoutBuilder(builder: (context, c) {
          final narrow = c.maxWidth < 440;
          return Wrap(spacing: 8, runSpacing: 12, children: [
            SizedBox(width: narrow ? (c.maxWidth - 8) / 2 : (c.maxWidth - 16) / 3,
              child: _metric(Icons.directions_walk, 'Steps', '$steps', 'steps')),
            SizedBox(width: narrow ? (c.maxWidth - 8) / 2 : (c.maxWidth - 16) / 3,
              child: _metric(Icons.route, 'Distance', km.toStringAsFixed(2), 'km')),
            SizedBox(width: narrow ? c.maxWidth : (c.maxWidth - 16) / 3,
              child: _metric(Icons.local_fire_department_outlined, 'Est. burn', kcal.toStringAsFixed(0), 'kcal')),
          ]);
        }),
        const SizedBox(height: 12),
        const Text('Distance assumes 0.75 m per step; calories are estimates, not medical measurements.',
          style: TextStyle(color: _muted, fontSize: 11)),
        if (!liveSteps.running) ...[
          const SizedBox(height: 12),
          OutlinedButton.icon(onPressed: liveSteps.start,
            icon: const Icon(Icons.refresh), label: const Text('Enable step tracking')),
        ],
      ])),
      const SizedBox(height: 16),
      _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(padding: const EdgeInsets.all(11), decoration: BoxDecoration(color: _blue.withValues(alpha: .16), borderRadius: BorderRadius.circular(15)), child: const Icon(Icons.flag_rounded, color: _cyan, size: 25)),
          const SizedBox(width: 12),
          const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('THE 25 KM QUEST', style: TextStyle(color: _cyan, fontSize: 11, fontWeight: FontWeight.w900, letterSpacing: 1.5)),
            SizedBox(height: 3),
            Text('Walk your way to glory', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
          ])),
          const _Pill(icon: Icons.bolt_rounded, text: '+75 XP', color: _blue),
        ]),
        const SizedBox(height: 23),
        LayoutBuilder(builder: (context, constraints) => Column(children: [
          TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0, end: progress),
            duration: const Duration(milliseconds: 1100),
            curve: Curves.easeOutCubic,
            builder: (context, animated, _) => Column(children: [
              Stack(clipBehavior: Clip.none, children: [
                Container(height: 23, decoration: BoxDecoration(color: _navy.withValues(alpha: .75), borderRadius: BorderRadius.circular(16), border: Border.all(color: _blue.withValues(alpha: .25)))),
                FractionallySizedBox(
                  widthFactor: animated,
                  child: Container(height: 23, decoration: BoxDecoration(
                    gradient: const LinearGradient(colors: [_blue, _cyan, _mint]),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [BoxShadow(color: _blue.withValues(alpha: .35), blurRadius: 12)],
                  )),
                ),
                Positioned.fill(child: Center(child: Text('${(animated * 100).toStringAsFixed(1)}% COMPLETE', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: Colors.white, shadows: [Shadow(color: Colors.black, blurRadius: 5)])))),
              ]),
            ]),
          ),
          const SizedBox(height: 12),
          Row(children: [
            const Icon(Icons.directions_walk_rounded, color: _cyan, size: 18),
            const SizedBox(width: 5),
            Text('${km.toStringAsFixed(2)} km walked', style: const TextStyle(fontWeight: FontWeight.w800, color: _cyan)),
            const Spacer(),
            Text('${(25 - km).clamp(0.0, 25.0).toStringAsFixed(2)} km to go', style: const TextStyle(color: _muted, fontSize: 12)),
            const SizedBox(width: 4),
            const Icon(Icons.flag_rounded, color: _gold, size: 18),
          ]),
        ])),
        const SizedBox(height: 14),
        Text(progress >= 1 ? 'Quest distance completed! Reward awaits server verification.' : 'Every step fills your quest bar. Keep moving! 🚀',
          style: const TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 5),
        const Text('Distance is estimated from this app session; XP requires server verification.', style: TextStyle(color: _muted, fontSize: 10)),
      ])),
      const SizedBox(height: 16),
      _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const _SectionLabel('YOUR WALKING ADVENTURE', Icons.auto_awesome_rounded),
        const SizedBox(height: 12),
        const Text('Ready for your next adventure?', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w900)),
        const SizedBox(height: 6),
        const Text('Tap Play and explore your world!', style: TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 18),
        AnimatedBuilder(
          animation: _pulse,
          builder: (context, child) => Transform.scale(
            scale: 1 + _pulse.value * .035,
            child: child,
          ),
          child: SizedBox(
            width: double.infinity,
            height: 75,
            child: ElevatedButton.icon(
              onPressed: () => setState(() => selected = 1),
              icon: const Icon(Icons.play_arrow_rounded, size: 35),
              label: const Text(
                'PLAY NOW',
                style: TextStyle(fontSize: 23, fontWeight: FontWeight.w900, letterSpacing: 2),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: _blue,
                foregroundColor: Colors.white,
                elevation: 10,
                shadowColor: _blue.withValues(alpha: .55),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              ),
            ),
          ),
        ),
      ])),
      const SizedBox(height: 16),
      _surface(
        InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            final recorder = _fitnessHistory;
            final currentUser = user;
            if (recorder == null || currentUser == null) return;
            Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => FitnessHistoryScreen(
                uid: currentUser.uid,
                recorder: recorder,
              ),
            ));
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: _blue.withValues(alpha: .17),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(Icons.history_rounded,
                    color: _cyan, size: 28),
              ),
              const SizedBox(width: 13),
              const Expanded(child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('HISTORY', style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 17,
                    letterSpacing: .7,
                  )),
                  SizedBox(height: 4),
                  Text('Your steps, distance and calories, saved as you walk',
                      style: TextStyle(color: _muted, fontSize: 12)),
                ],
              )),
              const Icon(Icons.chevron_right_rounded, color: _cyan),
            ]),
          ),
        ),
      ),
    ]);
  }

  Widget _adventureCheckpoint(IconData icon, String title, bool reached, String target) => Container(
    padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 5),
    decoration: BoxDecoration(
      color: reached ? _mint.withValues(alpha: .13) : _navy.withValues(alpha: .42),
      borderRadius: BorderRadius.circular(15),
      border: Border.all(color: reached ? _mint.withValues(alpha: .7) : const Color(0xFF33495A)),
    ),
    child: Column(children: [
      Icon(reached ? Icons.check_circle_rounded : icon, color: reached ? _mint : _cyan, size: 24),
      const SizedBox(height: 7),
      Text(title, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 11)),
      const SizedBox(height: 3),
      Text(reached ? 'Reached!' : target, textAlign: TextAlign.center, style: TextStyle(fontSize: 10, color: reached ? _mint : _muted)),
    ]),
  );

  Widget _shop(int? xp, int? lifetime, Map<String, dynamic> profile) {
    final earned = lifetime ?? 0;
    final unlocked = ((earned ~/ 250) + 1).clamp(1, 20).toInt();
    final equipped = (_integer(profile['equippedAvatar']) ?? 0).clamp(0, 19).toInt();
    final nextTierIndex = unlocked == 20 ? null : unlocked;
    final nextCost = nextTierIndex == null ? 4750 : nextTierIndex * 250;
    final progress = nextTierIndex == null ? 1.0
        : ((earned - (nextTierIndex - 1) * 250) / 250).clamp(0.0, 1.0).toDouble();

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: [Color(0xFF43328C), Color(0xFF37206F), Color(0xFF182B58)],
          ),
          borderRadius: BorderRadius.circular(23),
          border: Border.all(color: const Color(0xFF926EEB).withValues(alpha: .55)),
        ),
        child: Row(children: [
          const Icon(Icons.hiking_rounded, color: Color(0xFFFFD777), size: 45),
          const SizedBox(width: 13),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('YOUR AVATAR COLLECTION',
                style: TextStyle(color: Colors.white, fontSize: 18,
                  fontWeight: FontWeight.w900)),
              const SizedBox(height: 5),
              Text('$unlocked of 20 avatars unlocked',
                style: const TextStyle(color: Color(0xFFDBD2FF), fontSize: 12)),
              const SizedBox(height: 10),
              ClipRRect(borderRadius: BorderRadius.circular(20),
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: progress),
                  duration: const Duration(milliseconds: 850),
                  builder: (context, value, _) => LinearProgressIndicator(
                    value: value, minHeight: 9,
                    backgroundColor: const Color(0xFF201E57),
                    valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF6DE8BF)),
                  ),
                ),
              ),
              const SizedBox(height: 5),
              Text(nextTierIndex == null ? 'All tiers unlocked!'
                : '${(nextCost - earned).clamp(0, 250)} XP until ${_avatarNames[nextTierIndex]}',
                style: const TextStyle(color: Color(0xFFE3DDFD), fontSize: 11)),
            ],
          )),
        ]),
      ),
      const SizedBox(height: 15),
      Row(children: [
        Expanded(child: _smallInfo(xp == null ? '—' : '$xp',
          'XP balance', Icons.bolt_rounded)),
        const SizedBox(width: 12),
        Expanded(child: _smallInfo(lifetime == null ? '—' : '$lifetime',
          'Lifetime XP', Icons.stars_rounded)),
      ]),
      const SizedBox(height: 17),
      const Padding(
        padding: EdgeInsets.only(bottom: 12),
        child: Row(children: [
          Icon(Icons.auto_awesome_rounded, color: _gold),
          SizedBox(width: 7),
          Expanded(child: Text('CHOOSE YOUR ADVENTURER',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900,
              letterSpacing: .5))),
        ]),
      ),
      LayoutBuilder(builder: (context, constraints) {
        final columns = constraints.maxWidth >= 600 ? 4
            : constraints.maxWidth >= 420 ? 3 : 2;
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: _avatarNames.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: 10,
            mainAxisSpacing: 11,
            mainAxisExtent: 270,
          ),
          itemBuilder: (context, index) {
            final cost = index * 250;
            final unlockedTier = index == 0 || (lifetime != null && lifetime >= cost);
            final isEquipped = unlockedTier && index == equipped;
            final accent = _avatarAccent[index];
            return Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => _avatarPreview(
                  context, index, unlockedTier, isEquipped, earned),
                child: Ink(
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter, end: Alignment.bottomCenter,
                      colors: [Color(0xFF1B2C45), Color(0xFF111E35)],
                    ),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: isEquipped ? const Color(0xFF5DF6A2)
                        : accent.withValues(alpha: .57),
                      width: isEquipped ? 2.2 : 1.2,
                    ),
                    boxShadow: isEquipped ? [BoxShadow(
                      color: const Color(0xFF5DF6A2).withValues(alpha: .19),
                      blurRadius: 15, spreadRadius: 1,
                    )] : [],
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 11, 10, 10),
                    child: Column(children: [
                      Expanded(child: Center(child: AspectRatio(
                        aspectRatio: 1,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: Image.asset(
                            _avatarAsset(index), fit: BoxFit.cover,
                            filterQuality: FilterQuality.medium,
                            errorBuilder: (context, error, stack) => Container(
                              color: const Color(0xFF274365),
                              child: Icon(Icons.person_rounded,
                                color: accent, size: 60),
                            ),
                          ),
                        ),
                      ))),
                      const SizedBox(height: 7),
                      SizedBox(height: 32, child: Row(
                        mainAxisAlignment: MainAxisAlignment.center, children: [
                        Icon(_tierBadgeIcon(index), size: 17, color: accent),
                        const SizedBox(width: 4),
                        Flexible(child: Text(_avatarNames[index],
                          textAlign: TextAlign.center, maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white,
                            fontSize: 12, fontWeight: FontWeight.w900))),
                      ])),
                      const SizedBox(height: 3),
                      Text('Tier ${index + 1}',
                        style: const TextStyle(fontSize: 11,
                          color: Color(0xFFAFBED3))),
                      const SizedBox(height: 5),
                      Text(cost == 0 ? 'FREE' : '$cost XP',
                        style: TextStyle(fontSize: 12, color: accent,
                          fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      Container(
                        alignment: Alignment.center,
                        height: 31,
                        decoration: BoxDecoration(
                          color: isEquipped ? const Color(0xFF0B8053)
                            : unlockedTier ? accent.withValues(alpha: .22)
                              : const Color(0xFF2A3B59),
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(color: isEquipped
                              ? const Color(0xFF5AF7A2) : const Color(0xFF445879)),
                        ),
                        child: Row(mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min, children: [
                          Icon(isEquipped ? Icons.check_circle_rounded
                            : unlockedTier ? Icons.lock_open_rounded : Icons.lock_rounded,
                            color: isEquipped ? Colors.white : const Color(0xFFD5DFEF),
                            size: 15),
                          const SizedBox(width: 6),
                          Text(isEquipped ? 'EQUIPPED'
                            : unlockedTier ? 'UNLOCKED' : 'LOCKED',
                            style: const TextStyle(color: Colors.white,
                              fontSize: 11, fontWeight: FontWeight.w800)),
                        ]),
                      ),
                    ]),
                  ),
                ),
              ),
            );
          },
        );
      }),
      const SizedBox(height: 13),
      const Text('Tier 1 is free. Each next tier requires 250 more lifetime XP, '
          'up to 4,750 XP. Tap an unlocked avatar and choose EQUIP to '
          'display it on your live map and in Selfie Studio.',
        style: TextStyle(color: _muted, fontSize: 11)),
    ]);
  }

  IconData _tierBadgeIcon(int index) {
    if (index < 2) return Icons.keyboard_double_arrow_up_rounded;
    if (index < 4) return Icons.military_tech_rounded;
    if (index < 8) return Icons.stars_rounded;
    if (index < 12) return Icons.workspace_premium_rounded;
    if (index < 16) return Icons.emoji_events_rounded;
    return Icons.auto_awesome_rounded;
  }

  void _avatarPreview(BuildContext context, int index,
      bool available, bool equipped, int lifetimeEarned) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: const Color(0xFF17263D),
      builder: (context) => SafeArea(child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ClipRRect(borderRadius: BorderRadius.circular(25),
            child: Image.asset(_avatarAsset(index),
              width: 190, height: 190, fit: BoxFit.cover)),
          const SizedBox(height: 14),
          Text('TIER ${index + 1}', style: TextStyle(
            color: _avatarAccent[index], fontWeight: FontWeight.w900,
            letterSpacing: 1.5)),
          const SizedBox(height: 5),
          Text(_avatarNames[index], textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900,
              color: Colors.white)),
          const SizedBox(height: 8),
          Text(index == 0 ? 'Free starter avatar'
              : '${index * 250} lifetime XP required',
            style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 12),
          Text(equipped ? 'Currently equipped'
              : available ? 'Unlocked — ready to equip'
                : '${index * 250 - lifetimeEarned} XP left to unlock',
            style: TextStyle(color: available ? _mint : _gold,
              fontWeight: FontWeight.w700)),
          const SizedBox(height: 20),
          if (available && !equipped) ...[
            SizedBox(width: double.infinity, child: FilledButton.icon(
              onPressed: () {
                Navigator.pop(context);
                _equipAvatar(index);
              },
              icon: const Icon(Icons.check_circle_outline_rounded),
              label: const Text('EQUIP THIS AVATAR'),
              style: FilledButton.styleFrom(
                backgroundColor: _mint,
                foregroundColor: _navy,
                minimumSize: const Size.fromHeight(50)),
            )),
            const SizedBox(height: 10),
          ],
          SizedBox(width: double.infinity, child: OutlinedButton(
            onPressed: () => Navigator.pop(context),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(48)),
            child: const Text('BACK TO AVATARS'),
          )),
        ]),
      )),
    );
  }

  Future<void> _equipAvatar(int index) async {
    final uid = user?.uid;
    if (uid == null || index < 0 || index >= 20) return;
    try {
      // The Firestore rule independently checks that lifetimeXp qualifies.
      // No XP fields or unlock lists are modified by the client.
      await FirebaseFirestore.instance.collection('users').doc(uid).update({
        'equippedAvatar': index,
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${_avatarNames[index]} equipped! Open Play to see it on your map.'),
          backgroundColor: const Color(0xFF1B5078),
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Could not equip avatar: $e'),
        ));
      }
    }
  }

  Widget _settings(String name, Map<String, dynamic> profile) {
    final currentUserId = user?.uid;
    final equipped = (_integer(profile['equippedAvatar']) ?? 0).clamp(0, 19).toInt();
    final savedSettings = profile['settings'];
    final visible = savedSettings is Map
        ? savedSettings['visible'] != false
        : true;
    final savedMusic = savedSettings is Map
        ? savedSettings['music'] != false
        : true;
    final savedSound = savedSettings is Map
        ? savedSettings['sound'] != false
        : true;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      // Keep YOUR PROFILE as the first Settings section.
      _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const _SectionLabel('YOUR PROFILE', Icons.account_circle_outlined),
        const SizedBox(height: 15),
        Row(children: [
          StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: currentUserId == null ? null
                : FirebaseFirestore.instance.collection('profilePhotos')
                    .doc(currentUserId).snapshots(),
            builder: (context, snapshot) {
              final raw = snapshot.data?.data()?['photoBase64'];
              Uint8List? picture;
              if (raw is String && raw.isNotEmpty) {
                try {
                  picture = base64Decode(raw);
                } catch (_) {
                  picture = null;
                }
              }
              return Stack(children: [
                CircleAvatar(
                  radius: 37,
                  backgroundColor: _blue,
                  backgroundImage: picture == null ? null : MemoryImage(picture),
                  child: picture == null
                      ? const Icon(Icons.person_rounded, color: Colors.white, size: 38)
                      : null,
                ),
                if (picture != null)
                  Positioned(bottom: 0, right: 0, child: InkWell(
                    onTap: () async {
                      if (currentUserId == null) return;
                      try {
                        await FirebaseFirestore.instance.collection('profilePhotos')
                            .doc(currentUserId).delete();
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Could not remove picture: $e')));
                        }
                      }
                    },
                    child: const CircleAvatar(radius: 12,
                        backgroundColor: _navy,
                        child: Icon(Icons.close_rounded, size: 14, color: Colors.white)),
                  )),
              ]);
            },
          ),
          const SizedBox(width: 15),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, style: const TextStyle(fontSize: 22,
                fontWeight: FontWeight.w900)),
            const SizedBox(height: 3),
            Text(user?.email ?? 'No email available',
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: _muted, fontSize: 12)),
            const SizedBox(height: 4),
            Text('Equipped avatar: ${_avatarNames[equipped]}',
                style: const TextStyle(color: _cyan, fontSize: 12,
                    fontWeight: FontWeight.w700)),
          ])),
        ]),
        const SizedBox(height: 17),
        FilledButton.icon(
          onPressed: currentUserId == null ? null : () {
            Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => SelfieStudioScreen(equippedAvatar: equipped),
            ));
          },
          icon: const Icon(Icons.camera_alt_rounded),
          label: const Text('SELFIE WITH MY AVATAR'),
          style: FilledButton.styleFrom(backgroundColor: _blue,
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(54)),
        ),
        const SizedBox(height: 8),
        const Text('Take a photo, save it, share it, or make it your Stepcoins profile picture.',
            style: TextStyle(color: _muted, fontSize: 12)),
      ])),
      const SizedBox(height: 16),
      // Change name follows the profile card, before Preferences.
      _surface(ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const CircleAvatar(
          backgroundColor: Color(0xFF263E52),
          child: Icon(Icons.edit_rounded, color: _mint),
        ),
        title: const Text('Change name',
            style: TextStyle(fontWeight: FontWeight.w800)),
        subtitle: Text('Current name: $name', maxLines: 1,
            overflow: TextOverflow.ellipsis),
        trailing: const Icon(Icons.chevron_right_rounded, color: _muted),
        onTap: currentUserId == null ? null : () => _changeProfileName(name),
      )),
      const SizedBox(height: 16),
      _surface(Column(children: [
        const _SectionLabel('PREFERENCES', Icons.tune_rounded),
        SwitchListTile(title: const Text('Dark mode'), secondary: const Icon(Icons.dark_mode_outlined), value: darkMode, activeThumbColor: _mint, onChanged: (v) => setState(() => darkMode = v)),
        SwitchListTile(
          title: const Text('Background music'),
          subtitle: const Text('Soft looping music throughout Stepcoins'),
          secondary: const Icon(Icons.music_note_outlined),
          value: _pendingMusic ?? savedMusic,
          activeThumbColor: _mint,
          onChanged: currentUserId == null || _pendingMusic != null
              ? null
              : (next) => _setAudioPreference('music', next),
        ),
        SwitchListTile(
          title: const Text('Sound effects'),
          subtitle: const Text('A light sound when you tap the screen'),
          secondary: const Icon(Icons.volume_up_outlined),
          value: _pendingSound ?? savedSound,
          activeThumbColor: _mint,
          onChanged: currentUserId == null || _pendingSound != null
              ? null
              : (next) => _setAudioPreference('sound', next),
        ),
        SwitchListTile(
          title: const Text('Visible to nearby players'),
          subtitle: const Text('Also controls the eye icon in Play Mode'),
          secondary: const Icon(Icons.visibility_outlined),
          value: visible,
          activeThumbColor: _mint,
          onChanged: currentUserId == null || _visibilitySaving
              ? null
              : _setVisibilityPreference,
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            'Player visibility, background music, and sound effects are '
            'saved to your account. Music pauses when the app is in the background.',
            style: TextStyle(color: _muted, fontSize: 12),
          ),
        ),
      ])),
      const SizedBox(height: 16),
      _surface(Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        OutlinedButton.icon(onPressed: signingOut ? null : _signOut, icon: const Icon(Icons.logout), label: Text(signingOut ? 'Signing out…' : 'Sign out')),
      ])),
    ]);
  }

  // Update only one nested setting. This preserves visibility and the other
  // settings, and never modifies protected XP or avatar unlock fields.
  Future<void> _setAudioPreference(String field, bool next) async {
    final uid = user?.uid;
    if (uid == null) return;

    final isMusic = field == 'music';
    final previous = isMusic ? _audio.musicEnabled : _audio.soundEnabled;
    setState(() {
      if (isMusic) {
        _pendingMusic = next;
      } else {
        _pendingSound = next;
      }
    });
    _audio.setPreferences(
      musicEnabled: isMusic ? next : null,
      soundEnabled: isMusic ? null : next,
    );

    try {
      await FirebaseFirestore.instance.collection('users').doc(uid)
          .update({'settings.$field': next});
    } catch (error) {
      // Restore playback when a security rule or network rejects the write.
      _audio.setPreferences(
        musicEnabled: isMusic ? previous : null,
        soundEnabled: isMusic ? null : previous,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Could not save audio preference: $error'),
        ));
      }
    } finally {
      if (mounted) {
        setState(() {
          // A second, newer tap may have started another write. Only clear
          // this optimistic state if it still corresponds to this request.
          if (isMusic && _pendingMusic == next) _pendingMusic = null;
          if (!isMusic && _pendingSound == next) _pendingSound = null;
        });
      }
    }
  }

  // Both Settings and Play Mode edit the same per-account Firestore field.
  // The dashboard rebuilds from the profile stream, so the switch stays in sync
  // when Play Mode (or a second signed-in device) changes the eye icon.
  Future<void> _setVisibilityPreference(bool next) async {
    final uid = user?.uid;
    if (uid == null || _visibilitySaving) return;
    setState(() => _visibilitySaving = true);
    try {
      if (!next) {
        // Hide promptly even if the Play widget has yet to process the
        // profile snapshot. The map listener handles subsequent cleanup.
        unawaited(FirebaseFirestore.instance
            .collection('locations').doc(uid).delete().catchError((Object _) {}));
      }
      await FirebaseFirestore.instance.collection('users').doc(uid)
          .update({'settings.visible': next});
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not update player visibility: $error')),
      );
    } finally {
      if (mounted) setState(() => _visibilitySaving = false);
    }
  }

  // Updates the signed-in player's public display name, without touching
  // stored XP, avatar progress, coin layouts, or other profile fields.
  Future<void> _changeProfileName(String currentName) async {
    final activeUser = FirebaseAuth.instance.currentUser;
    if (activeUser == null) return;

    String draftName = currentName;
    final formKey = GlobalKey<FormState>();
    bool saving = false;
    String? saveError;
    final changed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            Future<void> saveName() async {
              if (saving || !formKey.currentState!.validate()) return;
              final newName = draftName.trim()
                  .replaceAll(RegExp(r'\s+'), ' ');
              if (newName == currentName) {
                Navigator.of(dialogContext).pop(false);
                return;
              }
              setDialogState(() {
                saving = true;
                saveError = null;
              });
              try {
                // Firestore is the source of truth. Its owner-only rules
                // permit displayName edits but keep XP immutable.
                await FirebaseFirestore.instance
                    .collection('users').doc(activeUser.uid)
                    .update({'displayName': newName});
                // Keep Firebase Authentication's display name in sync.
                // If this secondary write fails, Firestore remains correct.
                try {
                  await activeUser.updateDisplayName(newName);
                } catch (_) { /* Firestore profile is authoritative. */ }
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop(true);
                }
              } catch (e) {
                if (dialogContext.mounted) {
                  setDialogState(() {
                    saving = false;
                    saveError = 'Could not save name. Check your connection '
                        'and Firestore permissions. ($e)';
                  });
                }
              }
            }

            return PopScope(
              canPop: !saving,
              child: AlertDialog(
                title: const Text('Change name'),
                content: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text('Choose the name other Stepcoins players '
                          'will see when you appear nearby or send a challenge.'),
                      const SizedBox(height: 18),
                      TextFormField(
                        initialValue: currentName,
                        onChanged: (value) => draftName = value,
                        enabled: !saving,
                        autofocus: true,
                        maxLength: 40,
                        textCapitalization: TextCapitalization.words,
                        textInputAction: TextInputAction.done,
                        decoration: const InputDecoration(
                          labelText: 'Profile name',
                          prefixIcon: Icon(Icons.person_outline_rounded),
                          border: OutlineInputBorder(),
                        ),
                        validator: (value) {
                          final name = (value ?? '').trim()
                              .replaceAll(RegExp(r'\s+'), ' ');
                          if (name.isEmpty) return 'Enter your profile name';
                          if (name.length < 2) return 'Use at least 2 characters';
                          if (name.length > 40) return 'Maximum 40 characters';
                          if (name.contains(RegExp(r'[\x00-\x1F\x7F]'))) {
                            return 'Remove line breaks and control characters';
                          }
                          return null;
                        },
                        onFieldSubmitted: (_) { if (!saving) saveName(); },
                      ),
                      if (saveError != null) ...[
                        const SizedBox(height: 8),
                        Text(saveError!, style: const TextStyle(
                            color: Colors.redAccent, fontSize: 12)),
                      ],
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: saving
                        ? null : () => Navigator.of(dialogContext).pop(false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: saving ? null : saveName,
                    child: saving
                        ? const SizedBox(width: 18, height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Save name'),
                  ),
                ],
              ),
            );
          },
        ),
      );
      if (changed == true && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Profile name updated successfully!')));
      }
  }

  Future<void> _signOut() async {
    setState(() => signingOut = true);
    try {
      await _fitnessHistory?.finish();
      await FirebaseAuth.instance.signOut();
      // The existing AuthGate should observe authStateChanges and redirect.
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not sign out: $e')));
    } finally {
      if (mounted) setState(() => signingOut = false);
    }
  }

  Widget _surface(Widget child) => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(color: darkMode ? _panel : Colors.white, borderRadius: BorderRadius.circular(22), border: Border.all(color: darkMode ? const Color(0xFF2C4050) : const Color(0xFFE2E8ED))),
    child: child,
  );

  Widget _metric(IconData icon, String label, String value, String unit) => Column(children: [
    Icon(icon, color: _mint, size: 24), const SizedBox(height: 8),
    Text(value, style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w900)),
    Text(unit, style: const TextStyle(fontSize: 11, color: _muted)),
    const SizedBox(height: 6),
    Text(label, style: const TextStyle(fontSize: 12, color: _muted), textAlign: TextAlign.center),
  ]);

  Widget _smallInfo(String value, String label, IconData icon) => _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Icon(icon, color: _mint), const SizedBox(height: 12),
    Text(value, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900)),
    Text(label, style: const TextStyle(color: _muted, fontSize: 12)),
  ]));

  Widget _actionCard(String title, String subtitle, IconData icon, String button, VoidCallback onTap) => _surface(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Icon(icon, color: _mint, size: 32), const SizedBox(height: 10),
    Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
    const SizedBox(height: 6), Text(subtitle, style: const TextStyle(color: _muted)),
    const SizedBox(height: 16), FilledButton(onPressed: onTap, style: FilledButton.styleFrom(backgroundColor: _mint, foregroundColor: _navy), child: Text(button)),
  ]));
}

class _Pill extends StatelessWidget {
  const _Pill({required this.icon, required this.text, this.color = _mint});
  final IconData icon;
  final String text;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(color: color.withValues(alpha: .16), borderRadius: BorderRadius.circular(30), border: Border.all(color: color.withValues(alpha: .45))),
    child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, color: color, size: 17), const SizedBox(width: 6), Text(text, style: TextStyle(color: color, fontWeight: FontWeight.w900, fontSize: 13))]),
  );
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.title, this.icon);
  final String title;
  final IconData icon;
  @override
  Widget build(BuildContext context) => Row(children: [Icon(icon, color: _mint, size: 18), const SizedBox(width: 8), Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1, fontSize: 12)))]);
}

int? _integer(dynamic value) => value is num ? value.toInt() : int.tryParse(value?.toString() ?? '');
double? _number(dynamic value) => value is num ? value.toDouble() : double.tryParse(value?.toString() ?? '');
String _displayName(Map<String, dynamic> data, User? user) {
  // Explicit profile edits must take priority over legacy sign-up names.
  final display = (data['displayName'] ?? '').toString().trim();
  if (display.isNotEmpty) return display;
  final first = (data['firstName'] ?? data['first'] ?? '').toString().trim();
  final last = (data['lastName'] ?? data['last'] ?? '').toString().trim();
  final legacyName = [first, last].where((part) => part.isNotEmpty).join(' ');
  if (legacyName.isNotEmpty) return legacyName;
  final authName = (user?.displayName ?? '').trim();
  return authName.isNotEmpty ? authName : 'Explorer';
}
