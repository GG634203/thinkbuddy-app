import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/persona_binding.dart';

void main() {
  test('reads a trimmed slug', () {
    final binding = PersonaBinding.fromExtras(const {
      PersonaBinding.keySlug: '  teacher ',
    });
    expect(binding.slug, 'teacher');
  });

  test('missing, non-string, and blank values mean no persona', () {
    expect(PersonaBinding.fromExtras(const {}).slug, isNull);
    expect(
      PersonaBinding.fromExtras(const {PersonaBinding.keySlug: 3}).slug,
      isNull,
    );
    expect(
      PersonaBinding.fromExtras(const {PersonaBinding.keySlug: '   '}).slug,
      isNull,
    );
  });

  test('applyTo writes the slug and leaves the source untouched', () {
    final source = <String, dynamic>{'other': 1};
    final next = const PersonaBinding(slug: 'teacher').applyTo(source);
    expect(next[PersonaBinding.keySlug], 'teacher');
    expect(next['other'], 1);
    expect(source, {'other': 1});
  });

  test('clearing removes the key instead of storing an empty string', () {
    final source = <String, dynamic>{
      PersonaBinding.keySlug: 'teacher',
      'other': 1,
    };
    final next = const PersonaBinding().applyTo(source);
    expect(next.containsKey(PersonaBinding.keySlug), isFalse);
    expect(next, {'other': 1});
  });
}
