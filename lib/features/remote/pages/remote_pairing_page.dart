import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/section_card.dart';
import 'package:Kelivo/theme/app_font_weights.dart';

import '../controllers/remote_controller.dart';

/// Pairing form: a 6-digit code from the PC plus a label for this phone.
///
/// Pops with the [PairedDesktop] on success, so the caller can go straight to
/// the chat.
class RemotePairingPage extends StatefulWidget {
  const RemotePairingPage({super.key});

  @override
  State<RemotePairingPage> createState() => _RemotePairingPageState();
}

class _RemotePairingPageState extends State<RemotePairingPage> {
  final TextEditingController _codeCtl = TextEditingController();
  late final TextEditingController _labelCtl = TextEditingController(
    text: _defaultPhoneLabel(),
  );

  @override
  void dispose() {
    _codeCtl.dispose();
    _labelCtl.dispose();
    super.dispose();
  }

  /// Only a starting point: the relay shows this label on the PC.
  static String _defaultPhoneLabel() {
    final model = Platform.operatingSystem;
    return model.isEmpty ? 'phone' : 'phone-$model';
  }

  bool get _canSubmit => _codeCtl.text.trim().length == 6 && !_isBusy(context);

  bool _isBusy(BuildContext context) =>
      context.select<RemoteController, bool>((c) => c.pairing);

  Future<void> _submit() async {
    final controller = context.read<RemoteController>();
    final code = _codeCtl.text.trim();
    if (code.length != 6) return;
    final desktop = await controller.pair(
      code: code,
      phoneLabel: _labelCtl.text,
    );
    if (!mounted || desktop == null) return;
    Navigator.of(context).pop<PairedDesktop>(desktop);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final busy = controller.pairing;

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IosIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.remotePairingTitle),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        children: [
          SectionCard(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                child: TextField(
                  controller: _codeCtl,
                  autofocus: true,
                  enabled: !busy,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: const TextStyle(
                    fontSize: 22,
                    letterSpacing: 6,
                    fontWeight: FontWeight.w600,
                  ),
                  decoration: InputDecoration(
                    labelText: l10n.remotePairingCodeLabel,
                    counterText: '',
                    border: const OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) {
                    if (_canSubmit) _submit();
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: TextField(
                  controller: _labelCtl,
                  enabled: !busy,
                  decoration: InputDecoration(
                    labelText: l10n.remotePairingPhoneLabel,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
          if (controller.pairingError != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(
                    Lucide.CircleAlert,
                    size: 16,
                    color: cs.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      controller.pairingError!,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.35,
                        color: cs.onErrorContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: busy || !_canSubmit ? null : _submit,
            child: busy
                ? Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Text(l10n.remotePairingBusy),
                    ],
                  )
                : Text(
                    l10n.remotePairingSubmit,
                    style: TextStyle(fontWeight: AppFontWeights.semibold),
                  ),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.remotePairingHelp,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            l10n.remotePairingRevokedHelp,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
