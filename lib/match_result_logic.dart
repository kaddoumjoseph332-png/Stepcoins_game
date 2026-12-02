enum StepcoinsMatchResult { draw, senderWins, receiverWins }

class StepcoinsMatchDecision {
  const StepcoinsMatchDecision._(this.result, this.winnerId);

  final StepcoinsMatchResult result;
  final String? winnerId;

  bool get isDraw => result == StepcoinsMatchResult.draw;

  int xpForPlayer(String uid) => winnerId == uid && !isDraw ? 100 : 0;

  static StepcoinsMatchDecision fromScores({
    required String senderId,
    required String receiverId,
    required int senderScore,
    required int receiverScore,
  }) {
    if (senderId.isEmpty || receiverId.isEmpty || senderId == receiverId) {
      throw ArgumentError('A match must have two different authenticated players.');
    }
    if (senderScore < 0 || receiverScore < 0) {
      throw ArgumentError('Match scores must be nonnegative.');
    }
    if (senderScore == receiverScore) {
      return const StepcoinsMatchDecision._(StepcoinsMatchResult.draw, null);
    }
    return senderScore > receiverScore
        ? StepcoinsMatchDecision._(StepcoinsMatchResult.senderWins, senderId)
        : StepcoinsMatchDecision._(StepcoinsMatchResult.receiverWins, receiverId);
  }
}
