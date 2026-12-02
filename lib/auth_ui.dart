import 'dart:math' as math;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'auth_service.dart';
import 'validators.dart';

const navy = Color(0xFF101E2C);
const mint = Color(0xFFB9F581);
const muted = Color(0xFF9EADB9);
const panel = Color(0xFF192A39);

ThemeData stepcoinsTheme() => ThemeData(
  useMaterial3: true, brightness: Brightness.dark,
  scaffoldBackgroundColor: navy,
  colorScheme: ColorScheme.fromSeed(seedColor: mint, brightness: Brightness.dark, primary: mint, surface: navy),
  inputDecorationTheme: InputDecorationTheme(
    filled: true, fillColor: panel,
    contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 19),
    labelStyle: const TextStyle(color: muted),
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(17), borderSide: const BorderSide(color: Color(0xFF324352))),
    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(17), borderSide: const BorderSide(color: Color(0xFF324352))),
    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(17), borderSide: const BorderSide(color: mint, width: 1.5)),
  ),
  filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
    minimumSize: const Size(double.infinity, 56), backgroundColor: mint,
    foregroundColor: navy, textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(17)),
  )),
  outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
    minimumSize: const Size(double.infinity, 56), foregroundColor: Colors.white,
    side: const BorderSide(color: Color(0xFF435260)),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(17)),
  )),
);

class Brand extends StatelessWidget {
  const Brand({super.key});
  @override
  Widget build(BuildContext context) => const Row(mainAxisSize: MainAxisSize.min, children: [
    DecoratedBox(decoration: BoxDecoration(color: mint, borderRadius: BorderRadius.all(Radius.circular(12))),
      child: Padding(padding: EdgeInsets.all(9), child: Icon(Icons.route_rounded, color: navy, size: 24))),
    SizedBox(width: 11),
    Text('stepcoins', style: TextStyle(fontSize: 25, fontWeight: FontWeight.w800, letterSpacing: -1)),
  ]);
}

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key, required this.service});
  final AuthService? service;
  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

enum AuthMode { login, register, reset }
class _AuthScreenState extends State<AuthScreen> {
  final form = GlobalKey<FormState>();
  final first = TextEditingController();
  final last = TextEditingController();
  final email = TextEditingController();
  final password = TextEditingController();
  final confirm = TextEditingController();
  AuthMode mode = AuthMode.login;
  bool hidden = true;
  String? error;
  String? success;
  bool get registering => mode == AuthMode.register;
  bool get resetting => mode == AuthMode.reset;
  bool get busy => widget.service?.busy ?? false;

  @override
  void dispose() {
    for (final controller in [first, last, email, password, confirm]) { controller.dispose(); }
    super.dispose();
  }

  void changeMode(AuthMode next) {
    if (busy) return;
    FocusScope.of(context).unfocus();
    form.currentState?.reset();
    setState(() { mode = next; error = null; success = null; password.clear(); confirm.clear(); });
  }

  Future<void> submit({bool google = false}) async {
    if (widget.service == null) {
      setState(() => error = 'Design preview only. Connect Firebase to use authentication.');
      return;
    }
    if (busy || (!google && !form.currentState!.validate())) return;
    FocusScope.of(context).unfocus();
    setState(() { error = null; success = null; });
    try {
      await widget.service!.perform(() async {
        if (google) {
          await widget.service!.google();
        } else if (resetting) {
          await widget.service!.reset(email.text);
          if (mounted) setState(() => success = 'If an account exists for this email, a reset link will arrive shortly. Check your spam folder too.');
        } else if (registering) {
          await widget.service!.register(first.text, last.text, email.text, password.text);
        } else {
          await widget.service!.login(email.text, password.text);
        }
      });
    } catch (e) {
      if (mounted) setState(() => error = authError(e));
    }
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: SystemUiOverlayStyle.light,
    child: Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/images/auth_background.png',
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                const ColoredBox(color: navy),
          ),
          // A dark tint preserves contrast with the existing light text.
          Container(color: navy.withValues(alpha: 0.76)),
          SafeArea(child: LayoutBuilder(builder: (context, constraints) {
      final wide = constraints.maxWidth >= 880;
      final content = SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(wide ? 48 : 24, 26, wide ? 48 : 24, 28),
        child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 440), child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Brand(),
            if (!wide) ...[
              const SizedBox(height: 22),
              AnimatedContainer(duration: const Duration(milliseconds: 280),
                height: registering || resetting ? 105 : 172,
                width: double.infinity,
                child: const ClipRRect(borderRadius: BorderRadius.all(Radius.circular(22)), child: TrailArtwork())),
            ] else const SizedBox(height: 58),
            const SizedBox(height: 27),
            Text(resetting ? 'LET’S GET YOU BACK' : registering ? 'YOUR NEXT CHAPTER' : 'A LITTLE MOVEMENT. A LOT OF POSSIBILITY.',
              style: const TextStyle(color: mint, fontSize: 10, letterSpacing: 1.5, fontWeight: FontWeight.w700)),
            const SizedBox(height: 10),
            Text(resetting ? 'Forgot your\npassword?' : registering ? 'Make every\nstep count.' : 'Welcome back,\nexplorer.',
              style: const TextStyle(fontSize: 36, height: 1.08, fontWeight: FontWeight.w800, letterSpacing: -1.4)),
            const SizedBox(height: 12),
            Text(resetting ? 'Enter your email and we’ll send a reset link.' : registering ? 'Your everyday walk is about to become an adventure.' : 'Your next adventure starts with a single step.',
              style: const TextStyle(color: muted, fontSize: 14, height: 1.5)),
            const SizedBox(height: 25),
            if (!resetting) ...[
              Container(padding: const EdgeInsets.all(5), decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(16)),
                child: Row(children: [tab('Sign in', AuthMode.login), tab('Create account', AuthMode.register)])),
              const SizedBox(height: 22),
            ],
            AutofillGroup(child: Form(key: form, child: Column(children: [
              if (registering) ...[
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: TextFormField(controller: first, enabled: !busy, validator: nameValidator,
                    autofillHints: const [AutofillHints.givenName], textCapitalization: TextCapitalization.words,
                    textInputAction: TextInputAction.next, decoration: const InputDecoration(labelText: 'First name'))),
                  const SizedBox(width: 12),
                  Expanded(child: TextFormField(controller: last, enabled: !busy, validator: nameValidator,
                    autofillHints: const [AutofillHints.familyName], textCapitalization: TextCapitalization.words,
                    textInputAction: TextInputAction.next, decoration: const InputDecoration(labelText: 'Last name'))),
                ]),
                const SizedBox(height: 15),
              ],
              TextFormField(controller: email, enabled: !busy, validator: emailValidator,
                keyboardType: TextInputType.emailAddress, autocorrect: false,
                autofillHints: const [AutofillHints.email], textInputAction: resetting ? TextInputAction.done : TextInputAction.next,
                onFieldSubmitted: (_) { if (resetting) submit(); },
                decoration: const InputDecoration(labelText: 'Email address', prefixIcon: Icon(Icons.alternate_email_rounded, size: 20))),
              if (!resetting) ...[
                const SizedBox(height: 15),
                TextFormField(controller: password, enabled: !busy, obscureText: hidden, autocorrect: false,
                  enableSuggestions: false,
                  autofillHints: [registering ? AutofillHints.newPassword : AutofillHints.password],
                  validator: registering ? passwordValidator : (v) => (v == null || v.isEmpty) ? 'Enter your password.' : null,
                  textInputAction: registering ? TextInputAction.next : TextInputAction.done,
                  onFieldSubmitted: (_) { if (!registering) submit(); },
                  decoration: InputDecoration(labelText: 'Password', prefixIcon: const Icon(Icons.lock_outline_rounded, size: 20),
                    suffixIcon: IconButton(tooltip: hidden ? 'Show password' : 'Hide password',
                      onPressed: busy ? null : () => setState(() => hidden = !hidden),
                      icon: Icon(hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 20)))),
                if (registering) ...[
                  const Padding(padding: EdgeInsets.only(top: 8, bottom: 15), child: Align(alignment: Alignment.centerLeft,
                    child: Text('8+ characters, uppercase, lowercase & a number', style: TextStyle(fontSize: 11, color: muted)))),
                  TextFormField(controller: confirm, enabled: !busy, obscureText: hidden, autocorrect: false, enableSuggestions: false,
                    autofillHints: const [AutofillHints.newPassword], textInputAction: TextInputAction.done,
                    validator: (v) => v != password.text || (v?.isEmpty ?? true) ? 'Passwords must match.' : null,
                    onFieldSubmitted: (_) => submit(),
                    decoration: const InputDecoration(labelText: 'Confirm password', prefixIcon: Icon(Icons.verified_user_outlined, size: 20))),
                ] else Align(alignment: Alignment.centerRight, child: TextButton(
                  onPressed: busy ? null : () => changeMode(AuthMode.reset), child: const Text('Forgot password?', style: TextStyle(fontSize: 12)))),
              ],
              if (error != null) Notice(text: error!, isError: true),
              if (success != null) Notice(text: success!),
              const SizedBox(height: 17),
              FilledButton(onPressed: busy ? null : () => submit(), child: busy
                ? const SizedBox(height: 22, width: 22, child: CircularProgressIndicator(strokeWidth: 2, color: mint))
                : Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text(resetting ? 'Send reset link' : registering ? 'Start my adventure' : 'Let’s go'),
                  const SizedBox(width: 12), const Icon(Icons.arrow_forward_rounded, size: 20),
                ])),
            ]))),
            if (!resetting) ...[
              const Padding(padding: EdgeInsets.symmetric(vertical: 21), child: Row(children: [
                Expanded(child: Divider(color: Color(0xFF334452))),
                Padding(padding: EdgeInsets.symmetric(horizontal: 15), child: Text('or continue with', style: TextStyle(fontSize: 12, color: muted))),
                Expanded(child: Divider(color: Color(0xFF334452))),
              ])),
              OutlinedButton(onPressed: busy ? null : () => submit(google: true),
                child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(Icons.account_circle_outlined, size: 21), SizedBox(width: 12), Text('Continue with Google'),
                ])),
            ],
            const SizedBox(height: 19),
            Center(child: resetting
              ? TextButton(onPressed: busy ? null : () => changeMode(AuthMode.login), child: const Text('← Back to sign in'))
              : Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  const Icon(Icons.shield_outlined, size: 14, color: muted), const SizedBox(width: 7),
                  const Flexible(child: Text('Your adventure. Your location. Your choice.', style: TextStyle(color: muted, fontSize: 11))),
                ])),
            const SizedBox(height: 8),
          ],
        ))),
      );
      return wide ? Row(children: [
        Expanded(child: Padding(padding: const EdgeInsets.all(22), child: ClipRRect(borderRadius: BorderRadius.circular(30), child: const TrailArtwork(expanded: true)))),
        Expanded(child: content),
      ]) : content;
          })),
        ],
      ),
    ),
  );

  Widget tab(String label, AuthMode target) => Expanded(child: Semantics(selected: mode == target, child: InkWell(
    borderRadius: BorderRadius.circular(12), onTap: busy ? null : () => changeMode(target),
    child: AnimatedContainer(duration: const Duration(milliseconds: 180), padding: const EdgeInsets.symmetric(vertical: 13),
      decoration: BoxDecoration(color: mode == target ? const Color(0xFF354757) : Colors.transparent, borderRadius: BorderRadius.circular(12)),
      child: Text(label, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: mode == target ? Colors.white : muted)),
    ),
  )));
}

class Notice extends StatelessWidget {
  const Notice({super.key, required this.text, this.isError = false});
  final String text;
  final bool isError;
  @override
  Widget build(BuildContext context) => Semantics(liveRegion: true, child: Container(
    margin: const EdgeInsets.only(top: 15), padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(color: isError ? const Color(0xFF452B32) : const Color(0xFF253D36), borderRadius: BorderRadius.circular(13)),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(isError ? Icons.info_outline : Icons.check_circle_outline, size: 18, color: isError ? const Color(0xFFFFB7BC) : mint),
      const SizedBox(width: 9), Expanded(child: Text(text, style: const TextStyle(fontSize: 13, height: 1.45))),
    ]),
  ));
}

class TrailArtwork extends StatelessWidget {
  const TrailArtwork({super.key, this.expanded = false});
  final bool expanded;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
      colors: [Color(0xFF29493F), Color(0xFF183338), Color(0xFF172D3A)])),
    child: Stack(fit: StackFit.expand, children: [
      const CustomPaint(painter: TrailPainter()),
      Positioned(top: 16, left: 16, child: Container(padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
        decoration: BoxDecoration(color: navy, borderRadius: BorderRadius.circular(30)),
        child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.explore_outlined, color: mint, size: 14), SizedBox(width: 6),
          Text('THE WORLD IS YOUR PLAYGROUND', style: TextStyle(fontSize: 8, letterSpacing: 1, fontWeight: FontWeight.bold))]))),
      Positioned(left: 18, bottom: 17, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(expanded ? 'Small steps.\nGreat adventures.' : 'Walk. Collect. Level up.',
          style: TextStyle(fontSize: expanded ? 42 : 18, height: 1.12, fontWeight: FontWeight.w800, letterSpacing: -0.6)),
        if (expanded) const Padding(padding: EdgeInsets.only(top: 16), child: Text('Find your rhythm. Discover your city.\nMake the everyday a little more rewarding.', style: TextStyle(color: muted, height: 1.6))),
      ])),
    ]),
  );
}

class TrailPainter extends CustomPainter {
  const TrailPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final street = Paint()..color = const Color(0xFF49645F)..strokeWidth = 1..style = PaintingStyle.stroke;
    for (int i = -3; i < 12; i++) {
      final x = i * 64.0;
      canvas.drawLine(Offset(x, 0), Offset(x + h * .45, h), street);
      canvas.drawLine(Offset(0, x), Offset(w, x + w * .24), street);
    }
    final route = Path()..moveTo(w * .25, h * .6)
      ..cubicTo(w * .36, h * .15, w * .54, h * .88, w * .67, h * .4)
      ..quadraticBezierTo(w * .8, h * .12, w * .88, h * .32);
    canvas.drawPath(route, Paint()..color = mint.withAlpha(25)..strokeWidth = 19..style = PaintingStyle.stroke);
    canvas.drawPath(route, Paint()..color = mint..strokeWidth = 3..style = PaintingStyle.stroke..strokeCap = StrokeCap.round);
    for (final point in [Offset(w * .45, h * .48), Offset(w * .7, h * .35), Offset(w * .87, h * .3)]) {
      canvas.drawCircle(point, 12, Paint()..color = const Color(0xFFE8BD59));
      canvas.drawCircle(point, 8, Paint()..color = const Color(0xFFFFDD82)..style = PaintingStyle.stroke..strokeWidth = 1.5);
      final text = TextPainter(text: const TextSpan(text: 'S', style: TextStyle(color: Color(0xFF79531C), fontSize: 12, fontWeight: FontWeight.w900)), textDirection: TextDirection.ltr)..layout();
      text.paint(canvas, point - Offset(text.width / 2, text.height / 2));
    }
    final player = Offset(w * .25, h * .6);
    canvas.drawCircle(player, 25, Paint()..color = mint.withAlpha(28));
    canvas.drawCircle(player, 16, Paint()..color = mint);
    final triangle = Path();
    for (int i = 0; i < 3; i++) {
      final a = -math.pi / 2 + i * math.pi * 2 / 3;
      final p = player + Offset(math.cos(a) * 8, math.sin(a) * 8);
      if (i == 0) { triangle.moveTo(p.dx, p.dy); } else { triangle.lineTo(p.dx, p.dy); }
    }
    canvas.drawPath(triangle..close(), Paint()..color = navy);
  }
  @override
  bool shouldRepaint(covariant TrailPainter oldDelegate) => false;
}

class LoadingScreen extends StatelessWidget {
  const LoadingScreen({super.key});
  @override
  Widget build(BuildContext context) => const Scaffold(body: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
    Brand(), SizedBox(height: 30), SizedBox(height: 24, width: 24, child: CircularProgressIndicator(strokeWidth: 2)),
    SizedBox(height: 15), Text('Getting your adventure ready…', style: TextStyle(color: muted)),
  ])));
}

class SetupScreen extends StatelessWidget {
  const SetupScreen({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(body: SafeArea(child: Center(child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 440), child: const Padding(padding: EdgeInsets.all(28), child: Column(mainAxisSize: MainAxisSize.min, children: [
      Brand(), SizedBox(height: 30), Icon(Icons.settings_outlined, color: mint, size: 48), SizedBox(height: 20),
      Text('One setup step left', style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold)), SizedBox(height: 16),
      Text('Firebase could not start. Connect this Android app to your Firebase project using the included README, then restart the app.', textAlign: TextAlign.center, style: TextStyle(color: muted, height: 1.6)),
    ])),
  ))));
}

class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key, required this.service, required this.user});
  final AuthService service;
  final User user;
  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}
class _WelcomeScreenState extends State<WelcomeScreen> {
  bool signingOut = false;
  @override
  Widget build(BuildContext context) => Scaffold(body: SafeArea(child: Center(child: SingleChildScrollView(
    padding: const EdgeInsets.all(28), child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 440), child: Column(children: [
      const Brand(), const SizedBox(height: 36),
      const SizedBox(height: 240, child: ClipRRect(borderRadius: BorderRadius.all(Radius.circular(24)), child: TrailArtwork())),
      const SizedBox(height: 30), const Icon(Icons.check_circle_rounded, color: mint, size: 48), const SizedBox(height: 16),
      Text('You’re in, ${widget.user.displayName?.split(' ').first ?? 'explorer'}!', textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
      const SizedBox(height: 12), const Text('Your Stepcoins account is ready.\nThe dashboard is the next development stage.',
        textAlign: TextAlign.center, style: TextStyle(color: muted, height: 1.6)),
      const SizedBox(height: 28), OutlinedButton(onPressed: signingOut ? null : () async {
        setState(() => signingOut = true);
        try { await widget.service.signOut(); } catch (e) {
          if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(authError(e))));
        } finally { if (mounted) setState(() => signingOut = false); }
      }, child: Text(signingOut ? 'Signing out…' : 'Sign out')),
    ])),
  ))));
}
