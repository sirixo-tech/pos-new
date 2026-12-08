import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/pos_controller.dart';
import '../services/pos_api.dart';
import '../theme/pos_theme.dart';
import '../utils/weighed_barcode.dart';
import 'pos_ui.dart';

Future<void> showPosShiftSettingsDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    builder: (_) => const _PosShiftSettingsDialog(),
  );
}

class _PosShiftSettingsDialog extends StatefulWidget {
  const _PosShiftSettingsDialog();

  @override
  State<_PosShiftSettingsDialog> createState() => _PosShiftSettingsDialogState();
}

class _PosShiftSettingsDialogState extends State<_PosShiftSettingsDialog> {
  bool _requireShift = false;
  bool _loading = true;
  bool _saving = false;
  String? _error;
  Map<String, dynamic>? _currentSettings;

  @override
  void initState() {
    super.initState();
    final pos = context.read<PosController>();
    _requireShift = pos.bootstrap?.requireShiftForPos ?? false;
    _loadFromServer();
  }

  Future<void> _loadFromServer() async {
    final session = context.read<PosController>().session;
    if (session == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final api = context.read<PosApi>();
      final settings = await api.fetchAdminSettings(session);
      final parsed = parseRequireShiftForPos(settings);
      if (!mounted) return;
      setState(() {
        _currentSettings = settings;
        if (parsed != null) _requireShift = parsed;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  Future<void> _toggle(bool next) async {
    if (_saving) return;
    final pos = context.read<PosController>();
    final session = pos.session;
    if (session == null) return;
    final previous = _requireShift;
    setState(() {
      _requireShift = next;
      _saving = true;
      _error = null;
    });
    try {
      final api = context.read<PosApi>();
      final current = _currentSettings ?? await api.fetchAdminSettings(session);
      await api.updateRequireShiftForPos(
        session,
        current: current,
        requireShiftForPos: next,
      );
      _currentSettings = await api.fetchAdminSettings(session);
      await pos.refreshBootstrap();
      if (!mounted) return;
      setState(() => _saving = false);
      showPosSnackBar(
        context,
        next
            ? 'Open shift is now required for POS'
            : 'Open shift is now optional for POS',
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _requireShift = previous;
        _saving = false;
        _error = error.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    PosTheme.bind(context);
    return PosDialogShell(
      title: 'POS & shifts',
      subtitle: 'Shift requirements and behavior on the point of sale.',
      icon: Icons.lock_outline_rounded,
      maxWidth: 520,
      onClose: _saving ? null : () => Navigator.pop(context),
      footer: Row(
        children: [
          if (_loading || _saving)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Text(
                  _saving ? 'Syncing with web settings…' : 'Loading settings…',
                  style: TextStyle(fontSize: 12, color: PosTheme.inkMuted),
                ),
              ],
            ),
          const Spacer(),
          FilledButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error != null) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFFECACA)),
              ),
              child: Text(
                _error!,
                style: const TextStyle(
                  color: Color(0xFFB91C1C),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: PosTheme.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: PosTheme.border),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEE2E2),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.lock_outline_rounded,
                    color: Color(0xFFDC2626),
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Require open shift for POS',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: PosTheme.ink,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'When enabled, staff cannot add orders or charge on the POS until a shift is opened for the current branch. Guest online ordering is not affected.',
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.4,
                          color: PosTheme.inkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Switch(
                  key: const Key('pos-require-shift-switch'),
                  value: _requireShift,
                  onChanged: (_loading || _saving) ? null : _toggle,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
