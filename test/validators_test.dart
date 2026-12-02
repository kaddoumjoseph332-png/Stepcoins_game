import 'package:flutter_test/flutter_test.dart';
import 'package:stepcoins_game/validators.dart';

void main() {
  test('email rejects missing address and whitespace but trims outer spaces', () {
    expect(emailValidator(''), isNotNull);
    expect(emailValidator('a b@example.com'), isNotNull);
    expect(emailValidator(' joseph@example.com '), isNull);
  });
  test('registration enforces password policy without trimming secrets', () {
    expect(passwordValidator('short'), isNotNull);
    expect(passwordValidator('abcdefgh1'), isNotNull);
    expect(passwordValidator('ABCDEFGH1'), isNotNull);
    expect(passwordValidator('Abcdefgh'), isNotNull);
    expect(passwordValidator('Abcdefg1'), isNull);
  });
  test('names support Arabic and accented characters', () {
    expect(nameValidator('جوزيف'), isNull);
    expect(nameValidator('Élie'), isNull);
    expect(nameValidator('  '), isNotNull);
  });
}
