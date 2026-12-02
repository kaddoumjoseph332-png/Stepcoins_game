import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepcoins_game/auth_ui.dart';

void main() {
  Future<void> showPreview(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(theme: stepcoinsTheme(), home: const AuthScreen(service: null)));
  }

  testWidgets('preview navigates between authentication forms without Firebase', (tester) async {
    await showPreview(tester);
    expect(find.text('Welcome,\nexplorer.'), findsOneWidget);
    await tester.tap(find.text('Create account'));
    await tester.pumpAndSettle();
    expect(find.text('First name'), findsOneWidget);
    expect(find.text('Confirm password'), findsOneWidget);
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Forgot password?'));
    await tester.tap(find.text('Forgot password?'));
    await tester.pumpAndSettle();
    expect(find.text('Forgot your\npassword?'), findsOneWidget);
    expect(find.text('Password'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('registration remains scrollable on a small phone', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await showPreview(tester);
    await tester.ensureVisible(find.text('Create account'));
    await tester.tap(find.text('Create account'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Confirm password'));
    expect(tester.takeException(), isNull);
  });
}
