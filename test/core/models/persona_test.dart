import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/persona.dart';

void main() {
  test('bundled personas.json parses into complete Persona models', () async {
    final raw = await File('assets/personas/personas.json').readAsString();
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    expect(decoded['version'], 1);
    expect(decoded['generatedFrom'], 'deeptutor/services/persona/presets');
    final items = (decoded['items'] as List)
        .cast<Map<String, dynamic>>()
        .map(Persona.fromJson)
        .toList();

    expect(items, hasLength(51));
    for (final persona in items) {
      expect(persona.slug, isNotEmpty, reason: persona.displayName);
      expect(persona.displayName, isNotEmpty, reason: persona.slug);
      expect(persona.category, isNotEmpty, reason: persona.slug);
      expect(persona.description, isNotEmpty, reason: persona.slug);
      expect(persona.body.trim(), isNotEmpty, reason: persona.slug);
    }

    final bySlug = {for (final persona in items) persona.slug: persona};
    expect(bySlug['teacher']!.displayName, '老师');
    expect(bySlug['peer']!.displayName, '学伴');
    expect(bySlug['research-assistant']!.displayName, '研究助理');
    expect(bySlug['teacher']!.category, 'education');
  });

  test('folded frontmatter descriptions are joined, not truncated', () async {
    final raw = await File('assets/personas/personas.json').readAsString();
    final items = (jsonDecode(raw) as Map<String, dynamic>)['items'] as List;
    final teacher = items
        .cast<Map<String, dynamic>>()
        .map(Persona.fromJson)
        .firstWhere((persona) => persona.slug == 'teacher');
    expect(
      teacher.description,
      'Patient Socratic tutor who guides through questions instead of giving '
      'direct answers',
    );
  });

  test('initial and estimatedTokens follow the display name and body', () {
    const persona = Persona(
      slug: 'teacher',
      displayName: '老师',
      category: 'education',
      description: '',
      body: 'abcde',
    );
    expect(persona.initial, '老');
    expect(persona.estimatedTokens, (5 / 2.2).ceil() + 120);

    const emoji = Persona(
      slug: 'emoji',
      displayName: '👩‍🏫 Tutor',
      category: 'education',
      description: '',
      body: '',
    );
    expect(emoji.initial, '👩‍🏫');

    const empty = Persona(
      slug: 'empty',
      displayName: '   ',
      category: 'general',
      description: '',
      body: '',
    );
    expect(empty.initial, '?');
  });

  test('fromJson defaults a missing category to general', () {
    final persona = Persona.fromJson(const {
      'slug': 'x',
      'displayName': 'X',
      'description': 'd',
      'body': 'b',
    });
    expect(persona.category, 'general');
  });
}
