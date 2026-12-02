import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'auth_service.dart';
import 'firebase_options.dart';
import 'auth_ui.dart';
import 'splash_screen.dart';
import 'dashboard_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const preview = bool.fromEnvironment('AUTH_PREVIEW');

  if (preview) {
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: stepcoinsTheme(),
        home: const SplashScreen(
          nextScreen: AuthScreen(service: null),
        ),
      ),
    );
    return;
  }

  bool configured = true;

  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (_) {
    configured = false;
  }

  runApp(StepcoinsApp(configured: configured));
}

class StepcoinsApp extends StatefulWidget {
  const StepcoinsApp({
    super.key,
    required this.configured,
  });

  final bool configured;

  @override
  State<StepcoinsApp> createState() => _StepcoinsAppState();
}

class _StepcoinsAppState extends State<StepcoinsApp> {
  late final AuthService? service =
      widget.configured ? AuthService() : null;

  @override
  void dispose() {
    service?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Stepcoins',
      debugShowCheckedModeBanner: false,
      theme: stepcoinsTheme(),
      home: SplashScreen(
        nextScreen: service == null
            ? const SetupScreen()
            : AuthGate(service: service!),
      ),
    );
  }
}

// Authentication state management
class AuthGate extends StatelessWidget {
  const AuthGate({
    super.key,
    required this.service,
  });

  final AuthService service;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: service.auth.userChanges(),
      builder: (context, snapshot) {
        return ListenableBuilder(
          listenable: service,
          builder: (context, _) {
            if (snapshot.hasError) {
              return const Scaffold(
                body: Center(
                  child: Text(
                    'Unable to restore your session. '
                    'Please restart the app.',
                  ),
                ),
              );
            }

            if (snapshot.connectionState ==
                ConnectionState.waiting) {
              return const LoadingScreen();
            }

            final user = snapshot.data;

            // Not authenticated: show login/register page.
            if (user == null || service.busy) {
              return AuthScreen(service: service);
            }

            // Authenticated: verify Firebase profile.
            return ProfileGate(
              key: ValueKey(user.uid),
              service: service,
              user: user,
            );
          },
        );
      },
    );
  }
}

// Firebase profile verification before entering dashboard
class ProfileGate extends StatefulWidget {
  const ProfileGate({
    super.key,
    required this.service,
    required this.user,
  });

  final AuthService service;
  final User user;

  @override
  State<ProfileGate> createState() => _ProfileGateState();
}

class _ProfileGateState extends State<ProfileGate> {
  late Future<void> profile =
      widget.service.ensureProfile(widget.user);

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: profile,
      builder: (context, snapshot) {
        if (snapshot.connectionState !=
            ConnectionState.done) {
          return const LoadingScreen();
        }

        if (snapshot.hasError) {
          return Scaffold(
            body: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.cloud_off_rounded,
                        size: 48,
                        color: mint,
                      ),
                      const SizedBox(height: 20),
                      const Text(
                        'Your account is signed in.',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'We could not load your player profile. '
                        'Check your connection and try again.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      FilledButton(
                        onPressed: () {
                          setState(() {
                            profile = widget.service
                                .ensureProfile(widget.user);
                          });
                        },
                        child: const Text('Try again'),
                      ),
                      TextButton(
                        onPressed: () async {
                          try {
                            await widget.service.signOut();
                          } catch (_) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Could not sign out. Try again.',
                                  ),
                                ),
                              );
                            }
                          }
                        },
                        child: const Text('Sign out'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        return const DashboardScreen();
      },
    );
  }
}
