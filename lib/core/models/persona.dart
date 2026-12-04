import 'package:flutter/widgets.dart';

/// One bundled AI persona: a Markdown body plus the metadata the picker shows.
///
/// Personas ship as `assets/personas/personas.json`, generated once by
/// `tool/gen_personas.py`. Nothing here parses Markdown or YAML at runtime.
class Persona {
  const Persona({
    required this.slug,
    required this.displayName,
    required this.category,
    required this.description,
    required this.body,
  });

  /// Directory name of the source preset. Stored in conversation extras as
  /// `persona.slug`; the body is looked up here on every request.
  final String slug;

  /// Localized name shown in the chip and picker (e.g. 老师).
  final String displayName;

  /// Source category (e.g. education, code, marketing).
  final String category;

  /// One-line summary shown as the picker row subtitle.
  final String description;

  /// Full Markdown instructions injected into the request's system message.
  final String body;

  /// First user-perceived character of [displayName], used by the round avatar.
  /// Uses [String.characters] so an emoji or multi-unit glyph stays intact.
  String get initial {
    final name = displayName.trim();
    if (name.isEmpty) return '?';
    return name.characters.first;
  }

  /// Rough prompt cost shown before selecting: the assistant-facing body is
  /// mostly English, so a divisor of 2.2 plus the wrapper's overhead is enough.
  int get estimatedTokens => (body.length / 2.2).ceil() + 120;

  factory Persona.fromJson(Map<String, dynamic> json) {
    final category = (json['category'] ?? '').toString().trim();
    return Persona(
      slug: (json['slug'] ?? '').toString(),
      displayName: (json['displayName'] ?? '').toString(),
      category: category.isEmpty ? 'general' : category,
      description: (json['description'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
    );
  }
}
