import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/persona.dart';
import '../../../core/models/persona_binding.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/persona/persona_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/snackbar.dart';
import '../../../theme/app_font_weights.dart';
import 'persona_picker_sheet.dart';

/// Conversation-level persona entry, always visible above the composer.
///
/// A persona belongs to the conversation rather than to one message, so a
/// persistent chip states the selection directly. The input's left action row
/// already holds model and search; another button there falls into the "+"
/// overflow on narrow screens, which would hide the only entry. The drawer is
/// the conversation list and already owns the assistant picker, so a second
/// "choose something assistant-like" row there would read as the same choice
/// and cost an extra swipe plus tap. Hence this chip is the only entry.
class PersonaChip extends StatelessWidget {
  const PersonaChip({super.key, this.conversationId});

  /// Null until the first conversation exists. The chip still renders so the
  /// feature is discoverable; choosing then asks the user to start a chat.
  final String? conversationId;

  static const ValueKey<String> chipKey = ValueKey<String>('persona-chip');
  static const ValueKey<String> clearKey = ValueKey<String>(
    'persona-chip-clear',
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final slug = context.select<ChatService, String?>((chat) {
      final id = conversationId;
      if (id == null) return null;
      return PersonaBinding.fromExtras(
        chat.getConversation(id)?.extras ?? const {},
      ).slug;
    });
    final persona = context.select<PersonaService, Persona?>(
      (service) => service.bySlug(slug),
    );
    final catalogLoaded = context.select<PersonaService, bool>(
      (service) => service.isLoaded,
    );
    final invalid = slug != null && catalogLoaded && persona == null;
    final selected = slug != null && persona != null;

    final Color background;
    final Color foreground;
    final BoxBorder? border;
    if (invalid) {
      background = Colors.transparent;
      foreground = cs.error;
      border = Border.all(color: cs.error);
    } else if (selected) {
      background = cs.primaryContainer;
      foreground = cs.onPrimaryContainer;
      border = null;
    } else {
      background = Colors.transparent;
      foreground = cs.onSurfaceVariant;
      border = Border.all(color: cs.outlineVariant);
    }

    final label = invalid
        ? l10n.personaInvalid
        : selected
        ? '${l10n.personaLabel} · ${persona.displayName}'
        : l10n.personaSelectAction;

    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: SizedBox(
        height: 28,
        child: IosCardPress(
          key: chipKey,
          baseColor: background,
          borderRadius: BorderRadius.circular(14),
          border: border,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          onTap: () => _openPicker(context),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                invalid
                    ? Lucide.TriangleAlert
                    : selected
                    ? Lucide.Sparkles
                    : Lucide.Plus,
                size: 14,
                color: foreground,
              ),
              const SizedBox(width: 4),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 180),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: foreground,
                    fontWeight: AppFontWeights.medium,
                  ),
                ),
              ),
              if (selected) ...[
                const SizedBox(width: 6),
                Semantics(
                  button: true,
                  label: l10n.personaClearTooltip,
                  child: GestureDetector(
                    key: clearKey,
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _clear(context),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Icon(Lucide.X, size: 14, color: foreground),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openPicker(BuildContext context) async {
    final id = conversationId;
    if (id == null) {
      showAppSnackBar(
        context,
        message: AppLocalizations.of(context)!.personaNeedConversation,
      );
      return;
    }
    final slug = await showPersonaPickerSheet(context, conversationId: id);
    if (slug == null || !context.mounted) return;
    await context.read<ChatService>().updateConversationExtras(
      id,
      (extras) =>
          PersonaBinding(slug: slug.isEmpty ? null : slug).applyTo(extras),
    );
  }

  Future<void> _clear(BuildContext context) async {
    final id = conversationId;
    if (id == null) return;
    await context.read<ChatService>().updateConversationExtras(
      id,
      (extras) => const PersonaBinding().applyTo(extras),
    );
  }
}
