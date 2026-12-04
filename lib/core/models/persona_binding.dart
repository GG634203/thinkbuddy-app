/// Conversation extras view for the per-chat persona selection.
///
/// A `null` [slug] means the conversation uses no persona. The key is removed
/// rather than stored empty so a previously selected persona cannot linger.
class PersonaBinding {
  static const String keySlug = 'persona.slug';

  final String? slug;

  const PersonaBinding({this.slug});

  factory PersonaBinding.fromExtras(Map<String, dynamic> extras) {
    final raw = extras[keySlug];
    if (raw is! String) return const PersonaBinding();
    final slug = raw.trim();
    return PersonaBinding(slug: slug.isEmpty ? null : slug);
  }

  /// Writes [slug] or removes [keySlug]. Returns a copy; [extras] is untouched.
  Map<String, dynamic> applyTo(Map<String, dynamic> extras) {
    final next = Map<String, dynamic>.from(extras);
    final value = slug?.trim();
    if (value == null || value.isEmpty) {
      next.remove(keySlug);
      return next;
    }
    next[keySlug] = value;
    return next;
  }
}
