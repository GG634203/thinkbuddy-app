import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../models/persona.dart';

/// Read-only catalog of the personas bundled with the app.
///
/// The JSON asset is generated ahead of time, so [load] only decodes it once.
/// Unlike user-authored skills this catalog never changes at runtime, which is
/// why every failure degrades to an empty list instead of surfacing an error.
class PersonaService extends ChangeNotifier {
  PersonaService({AssetBundle? bundle}) : _bundle = bundle ?? rootBundle;

  static const String assetPath = 'assets/personas/personas.json';

  /// Canonical display order for the picker's category chips. Categories the
  /// bundled presets do not contain are omitted; unknown ones follow, sorted.
  static const List<String> categoryOrder = [
    'education',
    'development',
    'marketing',
    'workplace',
    'content',
    'general',
  ];

  final AssetBundle _bundle;
  List<Persona> _all = const <Persona>[];
  Map<String, Persona> _bySlug = const <String, Persona>{};
  Future<void>? _loading;
  bool _loaded = false;

  bool get isLoaded => _loaded;

  List<Persona> get all => List<Persona>.unmodifiable(_all);

  /// Idempotent: concurrent callers share one decode, and a completed attempt
  /// (including a failed one) is never repeated.
  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final raw = await _bundle.loadString(assetPath);
      final decoded = jsonDecode(raw);
      final rawItems = decoded is Map ? decoded['items'] : null;
      final personas = <Persona>[
        if (rawItems is List)
          for (final item in rawItems)
            if (item is Map) Persona.fromJson(Map<String, dynamic>.from(item)),
      ].where((persona) => persona.slug.isNotEmpty).toList(growable: false);
      _all = List<Persona>.unmodifiable(personas);
      _bySlug = <String, Persona>{
        for (final persona in personas) persona.slug: persona,
      };
    } catch (error, stack) {
      _all = const <Persona>[];
      _bySlug = const <String, Persona>{};
      debugPrint('PersonaService.load failed: $error\n$stack');
    } finally {
      _loading = null;
      _loaded = true;
      notifyListeners();
    }
  }

  Persona? bySlug(String? slug) => slug == null ? null : _bySlug[slug];

  /// Case-insensitive match on display name, description, and slug.
  /// An empty query returns everything; [category] null or `all` means unfiltered.
  List<Persona> search(String query, {String? category}) {
    final needle = query.trim().toLowerCase();
    final filter = category == null || category == 'all' ? null : category;
    return <Persona>[
      for (final persona in _all)
        if ((filter == null || persona.category == filter) &&
            (needle.isEmpty ||
                persona.displayName.toLowerCase().contains(needle) ||
                persona.description.toLowerCase().contains(needle) ||
                persona.slug.toLowerCase().contains(needle)))
          persona,
    ];
  }

  /// Categories present in the catalog, canonical ones first.
  List<String> get categories {
    final present = <String>{for (final persona in _all) persona.category};
    final ordered = <String>[
      for (final category in categoryOrder)
        if (present.contains(category)) category,
    ];
    final extra = present.difference(ordered.toSet()).toList()..sort();
    return <String>[...ordered, ...extra];
  }
}
