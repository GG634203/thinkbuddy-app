import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/persona.dart';
import '../../../core/models/persona_binding.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/persona/persona_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/custom_bottom_sheet.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../shared/widgets/plain_text_input.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';

/// Opens the persona picker. The returned value is the chosen slug, an empty
/// string for "no persona", or null when the sheet was dismissed unchanged.
Future<String?> showPersonaPickerSheet(
  BuildContext context, {
  required String conversationId,
}) {
  final l10n = AppLocalizations.of(context)!;
  return showCustomBottomSheet<String>(
    context: context,
    title: l10n.personaPickerTitle,
    partialHeightFactor: 0.6,
    expandedHeightFactor: 0.92,
    builder: (context, scrollController) => _PersonaPickerBody(
      conversationId: conversationId,
      scrollController: scrollController,
    ),
  );
}

class _PersonaPickerBody extends StatefulWidget {
  const _PersonaPickerBody({
    required this.conversationId,
    required this.scrollController,
  });

  final String conversationId;
  final ScrollController scrollController;

  @override
  State<_PersonaPickerBody> createState() => _PersonaPickerBodyState();
}

class _PersonaPickerBodyState extends State<_PersonaPickerBody> {
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _category = 'all';

  @override
  void initState() {
    super.initState();
    unawaited(context.read<PersonaService>().load());
    _search.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onSearchChanged() => setState(() {});

  String? _selectedSlug(BuildContext context) =>
      context.select<ChatService, String?>(
        (chat) => PersonaBinding.fromExtras(
          chat.getConversation(widget.conversationId)?.extras ?? const {},
        ).slug,
      );

  Future<void> _openDetail(Persona persona) async {
    final slug = await showCustomBottomSheet<String>(
      context: context,
      title: persona.displayName,
      partialHeightFactor: 0.7,
      expandedHeightFactor: 0.95,
      builder: (context, scrollController) => _PersonaDetailBody(
        persona: persona,
        scrollController: scrollController,
      ),
    );
    if (slug != null && mounted) Navigator.of(context).pop(slug);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final service = context.watch<PersonaService>();
    final selectedSlug = _selectedSlug(context);
    final results = service.search(_search.text, category: _category);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: context.appColors.surfaceFill.withValues(alpha: .8),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              children: [
                Icon(
                  Lucide.Search,
                  size: 16,
                  color: cs.onSurface.withValues(alpha: .55),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: PlainTextInput(
                    controller: _search,
                    focusNode: _searchFocus,
                    autofocus: true,
                    placeholder: l10n.personaSearchHint,
                    textInputAction: TextInputAction.search,
                    style: TextStyle(fontSize: 14, color: cs.onSurface),
                    placeholderStyle: TextStyle(
                      fontSize: 14,
                      color: cs.onSurface.withValues(alpha: .55),
                    ),
                    onSubmitted: (_) => _searchFocus.unfocus(),
                  ),
                ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 28,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              _categoryChip(
                label: l10n.personaCategoryAll,
                selected: _category == 'all',
                onTap: () => setState(() => _category = 'all'),
              ),
              for (final category in service.categories)
                _categoryChip(
                  label: _categoryLabel(l10n, category),
                  selected: _category == category,
                  onTap: () => setState(() => _category = category),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: !service.isLoaded
              ? const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : results.isEmpty
              ? _EmptyResult(
                  onClearSearch: () {
                    _search.clear();
                    setState(() {});
                  },
                )
              : ListView.builder(
                  controller: widget.scrollController,
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                  itemCount: results.length + 1,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      return _NoneRow(
                        selected: selectedSlug == null,
                        onTap: () => Navigator.of(context).pop(''),
                      );
                    }
                    final persona = results[index - 1];
                    return _PersonaRow(
                      persona: persona,
                      selected: persona.slug == selectedSlug,
                      onTap: () => Navigator.of(context).pop(persona.slug),
                      onLongPress: () => _openDetail(persona),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _categoryChip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 6),
      child: SizedBox(
        height: 28,
        child: IosCardPress(
          baseColor: selected
              ? cs.primary.withValues(alpha: .14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          border: selected ? null : Border.all(color: cs.outlineVariant),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          onTap: onTap,
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 12,
                color: selected ? cs.primary : cs.onSurfaceVariant,
                fontWeight: selected
                    ? AppFontWeights.semibold
                    : AppFontWeights.regular,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NoneRow extends StatelessWidget {
  const _NoneRow({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return IosCardPress(
      key: const ValueKey<String>('persona-row-none'),
      baseColor: Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      onTap: onTap,
      child: Row(
        children: [
          Icon(Lucide.X, size: 18, color: cs.onSurface.withValues(alpha: .55)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              l10n.personaNone,
              style: const TextStyle(fontSize: 14.5),
            ),
          ),
          if (selected) Icon(Lucide.Check, size: 18, color: cs.primary),
        ],
      ),
    );
  }
}

class _PersonaRow extends StatelessWidget {
  const _PersonaRow({
    required this.persona,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });

  final Persona persona;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final description = persona.description.trim();
    return IosCardPress(
      key: ValueKey<String>('persona-row-${persona.slug}'),
      baseColor: selected
          ? cs.primary.withValues(alpha: .08)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: cs.primary.withValues(alpha: .12),
            ),
            child: Text(
              persona.initial,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.semibold,
                color: cs.primary,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  persona.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14.5),
                ),
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.3,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (selected) ...[
            const SizedBox(width: 8),
            Icon(Lucide.Check, size: 18, color: cs.primary),
          ],
        ],
      ),
    );
  }
}

class _EmptyResult extends StatelessWidget {
  const _EmptyResult({required this.onClearSearch});

  final VoidCallback onClearSearch;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Lucide.Search,
            size: 28,
            color: cs.onSurface.withValues(alpha: .35),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.personaEmptyResult,
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          IosTextButton(
            label: l10n.personaClearSearch,
            onPressed: onClearSearch,
          ),
        ],
      ),
    );
  }
}

class _PersonaDetailBody extends StatelessWidget {
  const _PersonaDetailBody({
    required this.persona,
    required this.scrollController,
  });

  final Persona persona;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final description = persona.description.trim();
    return Column(
      children: [
        Expanded(
          child: ListView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primary.withValues(alpha: .12),
                    ),
                    child: Text(
                      persona.initial,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: AppFontWeights.semibold,
                        color: cs.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          persona.displayName,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: AppFontWeights.semibold,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _categoryLabel(l10n, persona.category),
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (description.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  description,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.4,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Text(
                persona.body.trim(),
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.5,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SizedBox(
              width: double.infinity,
              height: 44,
              child: IosCardPress(
                baseColor: cs.primary,
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(context).pop(persona.slug),
                child: Center(
                  child: Text(
                    l10n.personaUseThis,
                    style: TextStyle(
                      fontSize: 15,
                      color: cs.onPrimary,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Chinese chip labels for the categories the presets actually use. The
/// generation source uses `code` / `work` / `media`, while the picker's
/// canonical list also allows `development` / `workplace` / `content`.
String _categoryLabel(AppLocalizations l10n, String category) {
  switch (category) {
    case 'all':
      return l10n.personaCategoryAll;
    case 'education':
      return l10n.personaCategoryEducation;
    case 'development':
    case 'code':
      return l10n.personaCategoryDevelopment;
    case 'marketing':
      return l10n.personaCategoryMarketing;
    case 'workplace':
    case 'work':
      return l10n.personaCategoryWorkplace;
    case 'content':
    case 'media':
      return l10n.personaCategoryContent;
    case 'general':
      return l10n.personaCategoryGeneral;
    case 'design':
      return l10n.personaCategoryDesign;
    default:
      return category;
  }
}
