import 'package:flutter/material.dart';

import 'package:provider/provider.dart';

import '../l10n/pos_l10n.dart';
import '../providers/pos_controller.dart';
import '../services/pos_report_period.dart';
import '../theme/pos_theme.dart';
import 'pos_overlay.dart';
import 'pos_report_period_dialog.dart';

class DayEndReportType {
  const DayEndReportType({
    required this.value,
    required this.label,
    required this.description,
    required this.icon,
  });

  final String value;
  final String label;
  final String description;
  final IconData icon;
}

List<DayEndReportType> dayEndReportTypes(AppLocalizations l10n) => [
      DayEndReportType(
        value: 'summary',
        label: l10n.reportsSalesSummary,
        description: l10n.reportsSalesSummaryDesc,
        icon: Icons.dashboard_outlined,
      ),
      DayEndReportType(
        value: 'consolidated',
        label: l10n.reportsTerminalConsolidated,
        description: l10n.reportsTerminalConsolidatedDesc,
        icon: Icons.payments_outlined,
      ),
      DayEndReportType(
        value: 'item',
        label: l10n.reportsItemWise,
        description: l10n.reportsItemWiseDesc,
        icon: Icons.list_alt_rounded,
      ),
      DayEndReportType(
        value: 'category',
        label: l10n.reportsCategoryWise,
        description: l10n.reportsCategoryWiseDesc,
        icon: Icons.folder_open_rounded,
      ),
      DayEndReportType(
        value: 'order_type',
        label: l10n.reportsOrderType,
        description: l10n.reportsOrderTypeDesc,
        icon: Icons.restaurant_rounded,
      ),
      DayEndReportType(
        value: 'channel',
        label: l10n.reportsSalesChannel,
        description: l10n.reportsSalesChannelDesc,
        icon: Icons.storefront_outlined,
      ),
      DayEndReportType(
        value: 'tax',
        label: l10n.reportsTaxSummary,
        description: l10n.reportsTaxSummaryDesc,
        icon: Icons.sell_outlined,
      ),
      DayEndReportType(
        value: 'shift',
        label: 'Shift report',
        description:
            'This shift’s sales, payments, and cash, on the same report printer.',
        icon: Icons.schedule_rounded,
      ),
    ];

/// Day-end reports for today’s branch sales (side panel on desktop).
class DayEndReportsSheet extends StatefulWidget {
  const DayEndReportsSheet({
    super.key,
    required this.onPrint,
    this.asSidePanel = false,
    this.embedded = false,
    this.showFilters = true,
    this.period,
  });

  final Future<void> Function(String type, PosReportPeriod period) onPrint;
  final bool asSidePanel;

  /// Full page inside the phone reports tab. Printing stays on this page.
  final bool embedded;

  /// The phone reports tab draws one shared filter bar for view and print.
  final bool showFilters;
  final PosReportPeriod? period;

  static Future<void> open(
    BuildContext context, {
    required Future<void> Function(String type, PosReportPeriod period) onPrint,
  }) {
    final side = preferPosSidePanel(context);
    return showPosOverlay<void>(
      context: context,
      sidePanelWidth: 440,
      useSafeArea: false,
      builder: (_) => DayEndReportsSheet(
        onPrint: onPrint,
        asSidePanel: side,
      ),
    );
  }

  @override
  State<DayEndReportsSheet> createState() => _DayEndReportsSheetState();
}

class _DayEndReportsSheetState extends State<DayEndReportsSheet> {
  String? _printingType;
  late PosReportPeriod _period;

  @override
  void initState() {
    super.initState();
    _period = widget.period ?? PosReportPeriod.today();
  }

  @override
  void didUpdateWidget(covariant DayEndReportsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.showFilters && widget.period != null && widget.period != _period) {
      _period = widget.period!;
    }
  }

  Future<void> _print(DayEndReportType report) async {
    if (_printingType != null) return;
    setState(() => _printingType = report.value);
    try {
      await widget.onPrint(report.value, _period);
      if (mounted && !widget.embedded) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _printingType = null);
    }
  }

  Widget _buildContent(BuildContext context) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    final branchName = context.select(
      (PosController pos) => pos.bootstrap?.branch.name,
    );
    final l10n = context.l10n;
    final reports = dayEndReportTypes(l10n);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(20, widget.asSidePanel ? 18 : 16, 12, 8),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: const Color(0xFF1C2430),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(Icons.print_rounded, color: Colors.white, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.reportsTitle,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                          ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      context.posText(
                        'reportsSheetHint',
                        'Pick a period, then print a report.',
                      ),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: PosTheme.inkMuted,
                            fontSize: 12.5,
                            height: 1.35,
                          ),
                    ),
                  ],
                ),
              ),
              if (!widget.embedded)
                Material(
                  color: const Color(0xFFF1F4F9),
                  shape: const CircleBorder(),
                  child: IconButton(
                    tooltip: l10n.commonClose,
                    onPressed: _printingType == null
                        ? () => Navigator.of(context).pop()
                        : null,
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ),
            ],
          ),
        ),
        if (widget.showFilters)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: PosReportFilterBar(
              period: _period,
              branchName: branchName,
              onChanged: (period) => setState(() => _period = period),
            ),
          ),
        Expanded(
          child: ListView.separated(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 16 + bottom),
            itemCount: reports.length,
            separatorBuilder: (context, index) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final report = reports[index];
              final busy = _printingType == report.value;
              final disabled =
                  _printingType != null && _printingType != report.value;

              final tone = _reportTone(report.value);
              return Material(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: disabled ? null : () => _print(report),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: const Color(0xFFE7E9EF)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: tone.$1,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Icon(report.icon, color: tone.$2, size: 20),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                report.label,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 15,
                                  letterSpacing: -0.2,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                report.description,
                                style: const TextStyle(
                                  color: Color(0xFF8B93A1),
                                  fontSize: 12.5,
                                  height: 1.3,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: disabled ? null : () => _print(report),
                          style: TextButton.styleFrom(
                            foregroundColor: const Color(0xFFE85D04),
                            backgroundColor: const Color(0xFFFFF1E8),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            shape: const StadiumBorder(),
                          ),
                          child: busy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Text(
                                  'Print',
                                  style: TextStyle(fontWeight: FontWeight.w800),
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) {
      return ColoredBox(
        color: PosTheme.canvas,
        child: _buildContent(context),
      );
    }
    if (widget.asSidePanel) {
      return PosSidePanelShell(
        color: Colors.white,
        child: _buildContent(context),
      );
    }

    return PosMobileSheetFrame(child: _buildContent(context));
  }
}

(Color, Color) _reportTone(String value) {
  return switch (value) {
    'summary' => (const Color(0xFFFDEBDD), const Color(0xFFE85D04)),
    'consolidated' => (const Color(0xFFD9F5E3), const Color(0xFF1F6B45)),
    'item' => (const Color(0xFFE8E7FF), const Color(0xFF5B6CFF)),
    'category' => (const Color(0xFFE7F0FF), const Color(0xFF3B82F6)),
    'order_type' => (const Color(0xFFFDEBDD), const Color(0xFFE07A3D)),
    'channel' => (const Color(0xFFE7F4FF), const Color(0xFF0EA5E9)),
    'tax' => (const Color(0xFFFCE7F3), const Color(0xFFDB2777)),
    _ => (const Color(0xFFF1F4F9), const Color(0xFF64748B)),
  };
}
