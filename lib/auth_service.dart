import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';

class AuthService extends ChangeNotifier {
  final FirebaseAuth auth = FirebaseAuth.instance;

  bool busy = false;
  Future<void>? _googleInit;

  Future<void> perform(Future<void> Function() action) async {
    if (busy) return;

    busy = true;
    notifyListeners();

    try {
      await action();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> login(String email, String password) async {
    await auth.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
  }

  Future<void> register(
    String first,
    String last,
    String email,
    String password,
  ) async {
    final result = await auth.createUserWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );

    await result.user!.updateDisplayName(
      '${first.trim()} ${last.trim()}',
    );

    // The authenticated gate creates the player profile.
  }

  Future<void> google() async {
    try {
      if (kIsWeb) {
        final provider = GoogleAuthProvider();

        provider.setCustomParameters({
          'prompt': 'select_account',
        });

        await auth.signInWithPopup(provider);
        return;
      }

      _googleInit ??= GoogleSignIn.instance.initialize();
      await _googleInit;

      final account = await GoogleSignIn.instance.authenticate();
      final token = account.authentication.idToken;

      if (token == null) {
        throw StateError(
          'Google did not provide an identity token.',
        );
      }

      await auth.signInWithCredential(
        GoogleAuthProvider.credential(idToken: token),
      );
    } catch (error, stackTrace) {
      debugPrint('Google sign-in failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      rethrow;
    }
  }

  Future<void> reset(String email) {
    return auth.sendPasswordResetEmail(
      email: email.trim(),
    );
  }

  Future<void> signOut() async {
    await auth.signOut();

    // Native Google sign-out should not prevent Firebase sign-out.
    if (!kIsWeb && _googleInit != null) {
      try {
        await GoogleSignIn.instance.signOut();
      } catch (error) {
        debugPrint('Google session cleanup failed: $error');
      }
    }
  }

  Future<void> ensureProfile(User user) async {
    final ref = FirebaseFirestore.instance
        .collection('users')
        .doc(user.uid);

    await FirebaseFirestore.instance.runTransaction(
      (transaction) async {
        final snapshot = await transaction.get(ref);

        if (!snapshot.exists) {
          final displayName = user.displayName?.trim();

          transaction.set(ref, {
            'displayName': displayName == null || displayName.isEmpty
                ? 'Walker'
                : displayName,
            'createdAt': FieldValue.serverTimestamp(),
            'xp': 0,
            'lifetimeXp': 0,
            'equippedAvatar': 0,
            'unlockedAvatars': [0],
            'settings': {
              'theme': 'system',
              'music': true,
              'sound': true,
              'language': 'en',
              'visible': false,
            },
          });
        }
      },
    );
  }
}

String authError(Object error) {
  if (error is GoogleSignInException) {
    if (error.code == GoogleSignInExceptionCode.canceled) {
      return 'Google sign-in was cancelled. You can try again.';
    }

    return 'Google sign-in is unavailable. Check your connection or use email.';
  }

  if (error is FirebaseAuthException) {
    return switch (error.code) {
      'invalid-email' =>
        'Please enter a valid email address.',
      'invalid-credential' || 'wrong-password' || 'user-not-found' =>
        'The email or password is incorrect.',
      'email-already-in-use' =>
        'An account already uses this email. Try signing in.',
      'weak-password' =>
        'Choose a stronger password.',
      'network-request-failed' =>
        'You appear to be offline. Reconnect and try again.',
      'too-many-requests' =>
        'Too many attempts. Please wait before trying again.',
      'user-disabled' =>
        'This account has been disabled.',
      'operation-not-allowed' =>
        'This sign-in method has not been enabled in Firebase.',
      'account-exists-with-different-credential' =>
        'Use the sign-in method originally linked to this email.',
      'popup-blocked' =>
        'Your browser blocked Google sign-in. Allow popups and try again.',
      'popup-closed-by-user' || 'cancelled-popup-request' =>
        'Google sign-in was cancelled. Please try again.',
      'unauthorized-domain' =>
        'This website domain is not authorized in Firebase Authentication.',
      _ =>
        'We could not complete that request. Please try again.',
    };
  }

  return 'Something went wrong. Check your connection and try again.';
}