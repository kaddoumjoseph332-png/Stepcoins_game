import 'dart:async';
import 'dart:math' as math;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'match_result_logic.dart';

// This is a Spark-plan prototype: clients submit their own game scores.
// Firestore transactions prevent double payment but cannot prove fair play.
const _background = Color(0xFF101E2C);
const _surface = Color(0xFF192A39);
const _accent = Color(0xFF66DAFF);
const _success = Color(0xFFB9F581);
const _gold = Color(0xFFFFC85C);

int _stableSeed(String text) {
  var hash = 2166136261;
  for (final unit in text.codeUnits) {
    hash = ((hash ^ unit) * 16777619) & 0x7fffffff;
  }
  return hash;
}

class MultiplayerMatchScreen extends StatefulWidget {
  const MultiplayerMatchScreen({super.key, required this.challengeId});
  final String challengeId;

  @override
  State<MultiplayerMatchScreen> createState() => _MultiplayerMatchScreenState();
}

class _MultiplayerMatchScreenState extends State<MultiplayerMatchScreen> {
  final _db = FirebaseFirestore.instance;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _challengeSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _resultsSub;
  Timer? _ticker;
  Timer? _returnToMapTimer;
  Map<String, dynamic>? _challenge;
  final Map<String, Map<String, dynamic>> _results = {};
  bool _loading = true;
  bool _finished = false;
  bool _sendingResult = false;
  bool _settling = false;
  bool _navigated = false;
  String? _error;
  DateTime? _startedAt;
  int _elapsedMs = 0;
  int _score = 0;
  int _resultElapsedMs = 0;
  int _level = 1;
  String _game = 'Pattern Grid';
  String? _winnerId;
  bool _submitted = false;

  // Pattern Grid: tap the flashed cells in the correct ORDER.
  List<int> _pattern = [];
  int _patternCursor = 0;

  // Card Match: each participant plays an identical deterministic deck.
  List<int> _deck = [];
  final Set<int> _matched = {};
  final List<int> _flipped = [];
  bool _cardBusy = false;

  // Shell Game: both participants see the same 3 deterministic shuffles.
  final Map<int, int> _shellGuesses = {};
  final List<List<int>> _shellOrders = [];
  final List<int> _shellTargets = [];

  DocumentReference<Map<String, dynamic>> get _ref =>
      _db.collection('challenges').doc(widget.challengeId);
  String get _uid => FirebaseAuth.instance.currentUser?.uid ?? '';
  int get _durationMs => _game == 'Pattern Grid'
      ? 30000 : _game == 'Card Match' ? 45000 : 60000;
  int get _flashPerTileMs => _level == 1 ? 3000 :
      _level == 2 ? 2200 : 1500;
  int get _flashTotalMs => _pattern.length * _flashPerTileMs;
  int get _remainingMs => math.max(0, _durationMs - _elapsedMs).toInt();
  bool get _hasStarted => _startedAt != null &&
      !DateTime.now().isBefore(_startedAt!);
  bool get _isActive => _hasStarted && !_finished && !_submitted &&
      _challenge?['status'] == 'accepted';

  @override
  void initState() {
    super.initState();
    _challengeSub = _ref.snapshots().listen(_onChallenge,
        onError: (Object e) => _showError('Match sync: $e'));
    _resultsSub = _ref.collection('results').snapshots().listen((snapshot) {
      _results
        ..clear()
        ..addEntries(snapshot.docs.map((d) => MapEntry(d.id, d.data())));
      if (mounted) setState(() {});
      _resolveIfReady();
      _maybeScheduleReturnToMap();
    }, onError: (Object e) => _showError('Results sync: $e'));
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) => _tick());
  }

  @override
  void dispose() {
    _challengeSub?.cancel();
    _resultsSub?.cancel();
    _ticker?.cancel();
    _returnToMapTimer?.cancel();
    super.dispose();
  }

  void _showError(String error) {
    if (mounted) setState(() => _error = error);
  }

  void _onChallenge(DocumentSnapshot<Map<String, dynamic>> snapshot) {
    if (!mounted) return;
    if (!snapshot.exists) {
      _showError('Match no longer exists.');
      return;
    }
    final data = snapshot.data()!;
    if (_challenge?['startedAt'] is! Timestamp) {
      _game = (data['game'] ?? 'Pattern Grid').toString();
      _level = ((data['level'] as num?)?.toInt() ?? 1).clamp(1, 3).toInt();
      final stamp = data['startedAt'];
      if (stamp is Timestamp) {
        // Let both phones load the screen before the synchronized countdown.
        _startedAt = stamp.toDate().add(const Duration(seconds: 5));
        _setupGames();
      }
    }
    setState(() {
      _challenge = data;
      _loading = false;
      _winnerId = data['winnerId']?.toString();
    });
    if (data['status'] == 'completed') {
      _maybeScheduleReturnToMap();
    } else {
      _resolveIfReady();
    }
  }

  // Only begin the return countdown when BOTH score documents have arrived
  // and the saved Firestore result agrees with the shared comparison rule.
  // This prevents a slow device from leaving before showing the outcome.
  void _maybeScheduleReturnToMap() {
    if (_navigated || !mounted || _challenge?['status'] != 'completed') return;
    final c = _challenge!;
    final senderId = c['senderId']?.toString() ?? '';
    final receiverId = c['receiverId']?.toString() ?? '';
    final senderResult = _results[senderId];
    final receiverResult = _results[receiverId];
    if (senderResult == null || receiverResult == null) return;
    final winner = _winner(c, senderResult, receiverResult);
    if (_winnerId != (winner ?? '')) return;
    _navigated = true;
    _returnToMapTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) Navigator.of(context).pop();
    });
  }

  void _setupGames() {
    final random = math.Random(_stableSeed(widget.challengeId));
    final side = _level + 2;
    final patternLength = _level == 1 ? 3 : _level == 2 ? 5 : 7;
    final tiles = List<int>.generate(side * side, (i) => i)..shuffle(random);
    _pattern = tiles.take(patternLength).toList();
    final pairCount = _level == 1 ? 4 : _level == 2 ? 6 : 8;
    _deck = [...List<int>.generate(pairCount, (i) => i),
      ...List<int>.generate(pairCount, (i) => i)]..shuffle(random);
    _shellOrders.clear();
    _shellTargets.clear();
    for (var round = 0; round < 3; round++) {
      final n = _level + 2;
      final order = List<int>.generate(n, (i) => i);
      _shellTargets.add(random.nextInt(n));
      final steps = <int>[];
      // Each shuffle has a deterministic series of swaps, encoded as
      // flattened [a,b] pairs; the animation computes the same positions.
      for (var s = 0; s < 8 + _level * 2; s++) {
        final a = random.nextInt(n);
        var b = random.nextInt(n - 1);
        if (b >= a) b++;
        steps.addAll([a, b]);
        final saved = order[a];
        order[a] = order[b];
        order[b] = saved;
      }
      _shellOrders.add(steps);
    }
  }

  void _tick() {
    if (!mounted || _startedAt == null || _challenge?['status'] != 'accepted') {
      return;
    }
    if (_submitted) return;
    // Refresh the 5-second pre-match countdown even while elapsed remains 0.
    if (!_hasStarted) {
      setState(() {});
      return;
    }
    final next = DateTime.now().difference(_startedAt!).inMilliseconds;
    final elapsed = next.clamp(0, _durationMs).toInt();
    if (elapsed != _elapsedMs) {
      setState(() => _elapsedMs = elapsed);
    }
    if (next >= _durationMs && !_finished) {
      _finishGame();
    }
  }

  void _finishGame() {
    if (_finished) return;
    setState(() {
      _finished = true;
      _resultElapsedMs = _elapsedMs.clamp(0, _durationMs).toInt();
    });
    unawaited(_submitResult());
  }

  Future<void> _submitResult() async {
    if (_sendingResult || _uid.isEmpty) return;
    _sendingResult = true;
    try {
      // Create-only. Reopening a finished game cannot overwrite its result.
      final resultRef = _ref.collection('results').doc(_uid);
      final existing = await resultRef.get();
      if (!existing.exists) {
        await resultRef.set({
          'score': _score,
          'elapsedMs': _resultElapsedMs,
          'finishedAt': FieldValue.serverTimestamp(),
        });
      }
      if (mounted) setState(() => _submitted = true);
      _resolveIfReady();
    } catch (e) {
      _showError('Submitting score: $e. Tap Retry.');
    } finally {
      _sendingResult = false;
    }
  }

  // Identical outcome for both devices. The *Firestore* challenge winnerId
  // is the final shared result; local scores alone never pay XP.
  StepcoinsMatchDecision _decision(Map<String, dynamic> c,
      Map<String, dynamic> a, Map<String, dynamic> b) {
    return StepcoinsMatchDecision.fromScores(
      senderId: c['senderId'] as String,
      receiverId: c['receiverId'] as String,
      senderScore: (a['score'] as num).toInt(),
      receiverScore: (b['score'] as num).toInt(),
    );
  }

  String? _winner(Map<String, dynamic> c,
      Map<String, dynamic> a, Map<String, dynamic> b) =>
      _decision(c, a, b).winnerId;

  void _resolveIfReady() {
    if (_settling || _challenge?['status'] != 'accepted' || _uid.isEmpty) return;
    final c = _challenge!;
    final sender = c['senderId']?.toString();
    final receiver = c['receiverId']?.toString();
    if (sender == null || receiver == null ||
        !_results.containsKey(sender) || !_results.containsKey(receiver)) return;
    final winner = _winner(c, _results[sender]!, _results[receiver]!);
    // Only the winner can credit their own XP under existing account rules.
    // Any participant may close a draw; it pays no XP.
    if (winner != null && winner != _uid) return;
    _settling = true;
    unawaited(_completeMatch(winner));
  }

  Future<void> _completeMatch(String? winner) async {
    try {
      final userRef = _db.collection('users').doc(_uid);
      final receiptRef = userRef.collection('matchWins').doc(widget.challengeId);
      await _db.runTransaction<void>((tx) async {
        final challengeSnap = await tx.get(_ref);
        if (challengeSnap.data()?['status'] != 'accepted') return;
        // Read all participants' immutable results within the transaction.
        final senderId = challengeSnap.data()!['senderId'] as String;
        final receiverId = challengeSnap.data()!['receiverId'] as String;
        final senderResult = await tx.get(_ref.collection('results').doc(senderId));
        final receiverResult = await tx.get(_ref.collection('results').doc(receiverId));
        if (!senderResult.exists || !receiverResult.exists) return;
        final computed = _winner(challengeSnap.data()!,
            senderResult.data()!, receiverResult.data()!);
        if (computed != winner) return;
        DocumentSnapshot<Map<String, dynamic>>? profile;
        DocumentSnapshot<Map<String, dynamic>>? receipt;
        if (winner != null) {
          if (winner != _uid) return;
          profile = await tx.get(userRef);
          receipt = await tx.get(receiptRef);
          if (!profile.exists || receipt.exists) return;
        }
        // All reads above; now write the challenge and atomic +100 XP payout.
        tx.update(_ref, {
          'status': 'completed',
          'winnerId': winner ?? '',
          'completedAt': FieldValue.serverTimestamp(),
        });
        if (winner != null) {
          final user = profile!.data()!;
          tx.update(userRef, {
            'xp': ((user['xp'] as num?)?.toInt() ?? 0) + 100,
            'lifetimeXp': ((user['lifetimeXp'] as num?)?.toInt() ?? 0) + 100,
            'lastMatchWinId': widget.challengeId,
            'lastMatchWinAt': FieldValue.serverTimestamp(),
          });
          tx.set(receiptRef, {
            'matchId': widget.challengeId,
            'xpAwarded': 100,
            'awardedAt': FieldValue.serverTimestamp(),
          });
        }
      });
    } catch (e) {
      _showError('Match payout: $e (safe to retry)');
    } finally {
      _settling = false;
    }
  }

  void _tapPattern(int index) {
    if (!_isActive || _game != 'Pattern Grid' || _patternCursor >= _pattern.length ||
        _elapsedMs < _flashTotalMs) return;
    if (index == _pattern[_patternCursor]) _score++;
    setState(() => _patternCursor++);
    if (_patternCursor == _pattern.length) _finishGame();
  }

  void _flipCard(int index) {
    if (!_isActive || _game != 'Card Match' || _cardBusy ||
        _matched.contains(index) || _flipped.contains(index)) return;
    setState(() => _flipped.add(index));
    if (_flipped.length != 2) return;
    if (_deck[_flipped[0]] == _deck[_flipped[1]]) {
      setState(() {
        _score++;
        _matched.addAll(_flipped);
        _flipped.clear();
      });
      if (_matched.length == _deck.length) _finishGame();
    } else {
      _cardBusy = true;
      Future<void>.delayed(Duration(milliseconds:
          _level == 1 ? 850 : _level == 2 ? 600 : 350), () {
        if (!mounted) return;
        setState(() {
          _flipped.clear();
          _cardBusy = false;
        });
      });
    }
  }

  int _shellRound() => math.min(2, _elapsedMs ~/ 20000).toInt();
  int _shellWithinRound() => _elapsedMs % 20000;
  int _shellSwapCount() {
    final time = _shellWithinRound();
    if (time < 1500) return 0;
    final swaps = _shellOrders[_shellRound()].length ~/ 2;
    return ((time - 1500) ~/ 550).clamp(0, swaps).toInt();
  }

  List<int> _shellOrder() {
    final n = _level + 2;
    final order = List<int>.generate(n, (i) => i);
    final swaps = _shellOrders[_shellRound()];
    for (var s = 0; s < _shellSwapCount(); s++) {
      final a = swaps[s * 2];
      final b = swaps[s * 2 + 1];
      final saved = order[a];
      order[a] = order[b];
      order[b] = saved;
    }
    return order;
  }

  void _chooseShell(int physicalCup) {
    if (!_isActive || _game != 'Shell Game') return;
    final round = _shellRound();
    if (_shellGuesses.containsKey(round) ||
        _shellSwapCount() < _shellOrders[round].length ~/ 2) return;
    setState(() {
      _shellGuesses[round] = physicalCup;
      if (physicalCup == _shellTargets[round]) _score++;
    });
    if (round == 2) _finishGame();
  }

  Widget _patternGame() {
    final side = _level + 2;
    final flashing = _elapsedMs < _flashTotalMs;
    return Column(children: [
      Text(flashing ? 'Memorize the glowing sequence!' :
        'Tap the squares in the SAME order', style: const TextStyle(color: _accent)),
      const SizedBox(height: 12),
      AspectRatio(
        aspectRatio: 1,
        child: GridView.builder(
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: side, crossAxisSpacing: 6, mainAxisSpacing: 6),
          itemCount: side * side,
          itemBuilder: (context, index) {
            final flashIndex = (_elapsedMs ~/ _flashPerTileMs)
                .clamp(0, _pattern.length - 1).toInt();
            final lit = flashing && _pattern[flashIndex] == index;
            return Material(
              color: lit ? _gold : _surface,
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _tapPattern(index),
                child: Center(child: Icon(Icons.bolt,
                  color: lit ? _background : Colors.white30)),
              ),
            );
          },
        ),
      ),
      const SizedBox(height: 10),
      Text('Sequence: $_patternCursor/${_pattern.length}   •   Correct: $_score'),
    ]);
  }

  Widget _cardGame() {
    const icons = [Icons.star, Icons.favorite, Icons.bolt, Icons.pets,
      Icons.local_fire_department, Icons.rocket_launch,
      Icons.park, Icons.emoji_events];
    return Column(children: [
      Text('Find matching pairs • $_score/${_deck.length ~/ 2}',
        style: const TextStyle(color: _accent)),
      const SizedBox(height: 12),
      AspectRatio(
        aspectRatio: 1,
        child: GridView.builder(
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 4, crossAxisSpacing: 6, mainAxisSpacing: 6),
          itemCount: _deck.length,
          itemBuilder: (context, index) {
            final face = _matched.contains(index) || _flipped.contains(index);
            return Material(
              color: _matched.contains(index) ? const Color(0xFF205F48) : _surface,
              borderRadius: BorderRadius.circular(12),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _flipCard(index),
                child: Center(child: Icon(
                  face ? icons[_deck[index]] : Icons.question_mark_rounded,
                  size: 29, color: face ? _gold : _accent,
                )),
              ),
            );
          },
        ),
      ),
    ]);
  }

  Widget _shellGame() {
    final round = _shellRound();
    final within = _shellWithinRound();
    final order = _shellOrder();
    final completeShuffle = _shellSwapCount() == _shellOrders[round].length ~/ 2;
    final answered = _shellGuesses.containsKey(round);
    final n = order.length;
    return Column(children: [
      Text('Round ${round + 1}/3 • $_score correct',
        style: const TextStyle(color: _accent, fontSize: 18)),
      const SizedBox(height: 10),
      Text(within < 1500 ? 'Remember the cup with the GOLD ball!' :
        !completeShuffle ? 'Watch the cups shuffle...' :
        answered ? 'Answer locked. Next round starts on the timer.' :
        'Tap the cup hiding the ball!', textAlign: TextAlign.center),
      const SizedBox(height: 14),
      SizedBox(height: 160, child: LayoutBuilder(builder: (context, bounds) {
        final width = bounds.maxWidth / n;
        return Stack(children: [
          for (var cupId = 0; cupId < n; cupId++)
            AnimatedPositioned(
              key: ValueKey('shell-$round-$cupId'),
              left: order.indexOf(cupId) * width,
              top: 28,
              width: width,
              height: 115,
              duration: const Duration(milliseconds: 490),
              curve: Curves.easeInOut,
              child: InkWell(
                onTap: () => _chooseShell(cupId),
                child: Column(children: [
                  if ((within < 1500 || answered) &&
                      cupId == _shellTargets[round])
                    const Icon(Icons.circle, color: _gold, size: 16)
                  else
                    const SizedBox(height: 16),
                  Icon(Icons.local_cafe, size: math.min(55.0, width * 0.75),
                    color: answered && _shellGuesses[round] == cupId
                        ? _success : _accent),
                  Text('${order.indexOf(cupId) + 1}',
                    style: const TextStyle(color: Colors.white54)),
                ]),
              ),
            ),
        ]);
      })),
      const SizedBox(height: 12),
      Text('Each round: 20 seconds • Best of 3 • ${n} cups'),
    ]);
  }

  Widget _finalView() {
    final c = _challenge ?? {};
    final status = c['status'];
    final sender = c['senderId']?.toString() ?? '';
    final receiver = c['receiverId']?.toString() ?? '';
    if (status == 'completed') {
      final senderResult = _results[sender];
      final receiverResult = _results[receiver];
      // The Firestore challenge is the source of truth. Wait for both score
      // documents before displaying a player-specific winner/loser claim.
      if (senderResult == null || receiverResult == null) {
        return const Column(mainAxisSize: MainAxisSize.min, children: [
          CircularProgressIndicator(color: _accent),
          SizedBox(height: 16),
          Text('Loading the official match result...'),
        ]);
      }
      final decision = _decision(c, senderResult, receiverResult);
      final serverWinner = _winnerId;
      if (serverWinner == null || serverWinner != (decision.winnerId ?? '')) {
        // Never show a false win or XP credit if a previous app version or
        // inconsistent rules wrote a result that disagrees with both scores.
        return Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.warning_amber_rounded,
            color: Colors.orangeAccent, size: 64),
          const SizedBox(height: 12),
          const Text('MATCH RESULT NEEDS REVIEW',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
          const SizedBox(height: 12),
          const Text('The saved outcome does not match the submitted scores. '
            'No new XP is being awarded by this screen.',
            textAlign: TextAlign.center),
          const SizedBox(height: 18),
          FilledButton(onPressed: () => Navigator.pop(context),
            child: const Text('Back to Play')),
        ]);
      }

      final isDraw = decision.isDraw;
      final isWinner = !isDraw && serverWinner == _uid;
      final title = isDraw ? 'DRAW' : isWinner ? 'WINNER!' : 'LOSER — Hard luck!';
      final subtitle = isDraw
          ? 'Both players tied. Nobody earns XP.'
          : isWinner
              ? '+100 XP earned and saved permanently!'
              : 'The other player won. You earn 0 XP this match.';
      final icon = isDraw
          ? Icons.handshake_rounded
          : isWinner ? Icons.emoji_events_rounded : Icons.sentiment_dissatisfied;
      final color = isDraw
          ? _accent : isWinner ? _gold : Colors.orangeAccent;
      final senderScore = (senderResult['score'] as num).toInt();
      final receiverScore = (receiverResult['score'] as num).toInt();
      final myScore = sender == _uid ? senderScore : receiverScore;
      final theirScore = sender == _uid ? receiverScore : senderScore;
      final otherName = sender == _uid
          ? (c['receiverName']?.toString() ?? 'Opponent')
          : (c['senderName']?.toString() ?? 'Opponent');
      return Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 76, color: color),
        const SizedBox(height: 12),
        Text(title, textAlign: TextAlign.center,
          style: TextStyle(color: color, fontSize: 27,
            fontWeight: FontWeight.w900)),
        const SizedBox(height: 10),
        Text(subtitle, textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 16)),
        const SizedBox(height: 20),
        Card(color: _surface, child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(children: [
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              const Text('Your score'),
              Text('$myScore', style: const TextStyle(
                color: _gold, fontSize: 19, fontWeight: FontWeight.bold)),
            ]),
            const SizedBox(height: 8),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              Expanded(child: Text('$otherName score',
                overflow: TextOverflow.ellipsis)),
              Text('$theirScore', style: const TextStyle(
                color: _accent, fontSize: 19, fontWeight: FontWeight.bold)),
            ]),
          ]),
        )),
        const SizedBox(height: 12),
        const Text('Returning to Play automatically...'),
        const SizedBox(height: 12),
        FilledButton(onPressed: () => Navigator.pop(context),
          child: const Text('Back to Play')),
      ]);
    }
    final myResult = _results.containsKey(_uid);
    final other = sender == _uid ? receiver : sender;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      const CircularProgressIndicator(color: _accent),
      const SizedBox(height: 20),
      Text(myResult ? (_results.containsKey(other)
          ? 'Both scores received. Finalizing the result...'
          : 'Score submitted. Waiting for the other player...')
          : 'Finishing your game...', textAlign: TextAlign.center),
      const SizedBox(height: 12),
      Text('Your score: $_score', style: const TextStyle(color: _gold)),
      if (_error != null) ...[
        const SizedBox(height: 14),
        Text(_error!, textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.orangeAccent)),
        TextButton(onPressed: _submitResult,
          child: const Text('Retry score upload')),
        if (myResult) TextButton(onPressed: () => _resolveIfReady(),
          child: const Text('Retry match settlement')),
      ],
      const SizedBox(height: 16),
      TextButton(onPressed: () => Navigator.pop(context),
        child: const Text('Back to Play (result continues in Firebase)')),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final c = _challenge;
    final status = c?['status'];
    final completed = status == 'completed';
    final isDone = _finished || _submitted || completed;
    return Scaffold(
      backgroundColor: _background,
      appBar: AppBar(
        backgroundColor: _background,
        title: Text('$_game • Level $_level',
          style: const TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: SafeArea(
        child: Center(child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: _loading || _startedAt == null
                ? Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    const CircularProgressIndicator(color: _accent),
                    const SizedBox(height: 12),
                    Text(_error ?? 'Synchronizing game with other player...'),
                  ])
                : Column(children: [
                    Card(color: _surface, child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('Score: $_score',
                            style: const TextStyle(color: _gold, fontWeight: FontWeight.bold)),
                          Text('Time: ${(_remainingMs / 1000).ceil()}s',
                            style: const TextStyle(color: _success, fontWeight: FontWeight.bold)),
                        ]),
                    )),
                    const SizedBox(height: 16),
                    Expanded(child: Center(child: SingleChildScrollView(
                      child: isDone ? _finalView() : !_hasStarted
                          ? Column(mainAxisSize: MainAxisSize.min, children: [
                              const Icon(Icons.sports_esports,
                                size: 75, color: _accent),
                              const SizedBox(height: 18),
                              const Text('Both players connected',
                                style: TextStyle(fontSize: 22,
                                  fontWeight: FontWeight.w800)),
                              const SizedBox(height: 10),
                              Text('Starting in ${math.max(1, (_startedAt!.difference(DateTime.now()).inMilliseconds / 1000).ceil())} seconds',
                                style: const TextStyle(fontSize: 20, color: _success)),
                            ])
                          : _game == 'Pattern Grid' ? _patternGame()
                          : _game == 'Card Match' ? _cardGame() : _shellGame(),
                    ))),
                    const SizedBox(height: 8),
                    if (_error != null && !isDone)
                      Text(_error!, style: const TextStyle(color: Colors.orangeAccent),
                        textAlign: TextAlign.center),
                  ]),
          ),
        )),
      ),
    );
  }
}
