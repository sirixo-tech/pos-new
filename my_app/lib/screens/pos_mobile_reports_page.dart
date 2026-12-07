import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/pos_controller.dart';
import '../services/pos_report_period.dart';
import '../theme/pos_theme.dart';
import '../widgets/day_end_reports_sheet.dart';
import '../widgets/pos_report_period_dialog.dart';
import 'pos_view_reports_page.dart';

/// Phone reports tab: owner-style figures, or the printable slips.
class PosMobileReportsPage extends StatefulWidget {
  const PosMobileReportsPage({super.key, required this.onPrint});

  final Future<void> Function(String type, PosReportPeriod period) onPrint;

  @override
  State<PosMobileReportsPage> createState() => _PosMobileReportsPageState();
}

class _PosMobileReportsPageState extends State<PosMobileReportsPage> {
  var _viewReports = true;
  var _period = PosReportPeriod.today();

  void _remember(PosReportPeriod period) {
    setState(() => _period = period);
  }

  @override
  Widget build(BuildContext context) {
    PosTheme.bind(context);
    final accent = Theme.of(context).colorScheme.primary;
    final branch = context.select(
      (PosController pos) => pos.bootstrap?.branch.name,
    );

    return ColoredBox(
      color: PosTheme.canvas,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(
              children: [
                Expanded(child: _modeButton('View reports', true, accent)),
                const SizedBox(width: 8),
                Expanded(child: _modeButton('Print reports', false, accent)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: PosReportFilterBar(
              period: _period,
              branchName: branch,
              onChanged: _remember,
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: _viewReports ? 0 : 1,
              children: [
                PosViewReportsPage(period: _period),
                DayEndReportsSheet(
                  embedded: true,
                  showFilters: false,
                  period: _period,
                  onPrint: widget.onPrint,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _modeButton(String label, bool view, Color accent) {
    final selected = _viewReports == view;
    return Material(
      color: selected ? posAccentSoft(accent).bg : PosTheme.surface,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => setState(() => _viewReports = view),
        child: Container(
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: selected ? accent.withValues(alpha: 0.35) : PosTheme.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: selected ? posAccentSoft(accent).fg : PosTheme.ink,
            ),
          ),
        ),
      ),
    );
  }
}
