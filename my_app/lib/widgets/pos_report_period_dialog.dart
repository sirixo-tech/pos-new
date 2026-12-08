import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../l10n/pos_l10n.dart';
import '../services/pos_report_period.dart';
import '../theme/pos_theme.dart';

Future<PosReportPeriod?> showPosReportPeriodDialog({
  required BuildContext context,
  required PosReportPeriod initial,
  DateTime? now,
  String? branchName,
}) {
  return showDialog<PosReportPeriod>(
    context: context,
    builder: (context) => PosReportPeriodDialog(
      initial: initial,
      now: now,
      branchName: branchName,
    ),
  );
}

class PosReportPeriodDialog extends StatefulWidget {
  const PosReportPeriodDialog({
    super.key,
    required this.initial,
    this.now,
    this.branchName,
  });

  final PosReportPeriod initial;
  final DateTime? now;
  final String? branchName;

  @override
  State<PosReportPeriodDialog> createState() => _PosReportPeriodDialogState();
}

class _PosReportPeriodDialogState extends State<PosReportPeriodDialog> {
  late DateTime _today;
  late DateTime _visibleMonth;
  DateTime? _from;
  DateTime? _to;
  var _customOpen = false;
  var _withTime = false;
  var _timesTouched = false;
  String? _timeFrom;
  String? _timeTo;
  PosReportPreset? _selected;
  int _timeMenu = 0;
  String? _timeError;
  final _timeInput = TextEditingController();

  static const _presets = <PosReportPreset>[
    PosReportPreset.today,
    PosReportPreset.yesterday,
    PosReportPreset.last7Days,
    PosReportPreset.last30Days,
    PosReportPreset.thisMonth,
    PosReportPreset.lastMonth,
  ];

  @override
  void dispose() {
    _timeInput.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    final now = widget.now ?? DateTime.now();
    _today = PosReportPeriod.dateOnly(now);
    _visibleMonth = DateTime(
      widget.initial.from.year,
      widget.initial.from.month,
    );
    if (widget.initial.preset == PosReportPreset.custom) {
      _customOpen = true;
      _selected = PosReportPreset.custom;
      _from = widget.initial.from;
      _to = widget.initial.to;
      _withTime = widget.initial.timeFrom != null || widget.initial.timeTo != null;
      _timesTouched = _withTime;
      _timeFrom = widget.initial.timeFrom ?? '00:00';
      _timeTo = widget.initial.timeTo ?? '23:59';
    } else {
      _selected = widget.initial.preset;
      _timeFrom = '00:00';
      _timeTo = '23:59';
    }
  }

  bool get _canApply {
    if (!_customOpen && _selected != null && _selected != PosReportPreset.custom) {
      return true;
    }
    return rangeCanApply(
      from: _from,
      to: _to,
      withTime: _timesTouched,
      timeFrom: _timeFrom,
      timeTo: _timeTo,
      today: _today,
    );
  }

  void _applyPreset(PosReportPreset preset) {
    setState(() {
      _selected = preset;
      _customOpen = false;
      _timeMenu = 0;
      _timesTouched = false;
      _from = null;
      _to = null;
      _timeFrom = '00:00';
      _timeTo = '23:59';
    });
  }

  void _applyCustom() {
    if (_timeMenu != 0 && _timeInput.text.trim().isNotEmpty) {
      final parsed = parseReportTime(_timeInput.text);
      if (parsed != null) {
        _timesTouched = true;
        _withTime = true;
        if (_timeMenu == 1) {
          _timeFrom = parsed;
        } else {
          _timeTo = parsed;
        }
        _timeMenu = 0;
      }
    }
    if (!_canApply) return;
    final exclude = widget.initial.excludeIncomplete;
    if (!_customOpen && _selected != null && _selected != PosReportPreset.custom) {
      Navigator.of(context).pop(
        PosReportPeriod.fromPreset(
          _selected!,
          now: _today,
          excludeIncomplete: exclude,
        ),
      );
      return;
    }
    final start = _from;
    if (start == null) return;
    final end = _to ?? start;
    final sendTimes = _timesTouched &&
        !(_timeFrom == '00:00' && (_timeTo == '23:59' || _timeTo == null));
    Navigator.of(context).pop(
      PosReportPeriod(
        preset: PosReportPreset.custom,
        from: PosReportPeriod.dateOnly(start),
        to: PosReportPeriod.dateOnly(end),
        timeFrom: sendTimes ? _timeFrom : null,
        timeTo: sendTimes ? _timeTo : null,
        excludeIncomplete: exclude,
      ),
    );
  }

  Future<void> _pickTime({required bool start}) async {
    final current = _parseTime(start ? _timeFrom : _timeTo) ??
        const TimeOfDay(hour: 0, minute: 0);
    final picked = await showTimePicker(context: context, initialTime: current);
    if (picked == null || !mounted) return;
    final text =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    setState(() {
      if (start) {
        _timeFrom = text;
      } else {
        _timeTo = text;
      }
    });
  }

  TimeOfDay? _parseTime(String? value) {
    if (value == null || !value.contains(':')) return null;
    final parts = value.split(':');
    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts[1]);
    if (hour == null || minute == null) return null;
    return TimeOfDay(hour: hour, minute: minute);
  }

  void _selectDay(DateTime day) {
    if (day.isAfter(_today)) return;
    setState(() {
      _timeMenu = 0;
      if (_from == null || _to != null) {
        _from = day;
        _to = null;
      } else if (day.isBefore(_from!)) {
        _to = _from;
        _from = day;
      } else {
        _to = day;
      }
    });
  }

  String _helper(BuildContext context) {
    final hint = rangeHint(
      from: _from,
      to: _to,
      withTime: _withTime,
      timeFrom: _timeFrom,
      timeTo: _timeTo,
      today: _today,
    );
    switch (hint) {
      case PosReportRangeHint.pickStart:
        return context.posText('reportsPickStart', 'Pick a start date');
      case PosReportRangeHint.pickEnd:
        return context.posText('reportsPickEnd', 'Pick an end date');
      case PosReportRangeHint.invalidTime:
        return context.posText(
          'reportsRangeInvalid',
          'End is before the start',
        );
      case PosReportRangeHint.future:
        return context.posText(
          'reportsFutureDisabled',
          'Future dates are not available',
        );
      case PosReportRangeHint.ready:
        final days = inclusiveDayCount(_from!, _to!);
        final count = days == 1 ? '1 day' : '$days days';
        return '${DateFormat('dd/MM/yyyy').format(_from!)} - ${DateFormat('dd/MM/yyyy').format(_to!)} · $count';
    }
  }

  @override
  Widget build(BuildContext context) {
    PosTheme.bind(context);
    final wide = MediaQuery.sizeOf(context).width >= 760;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.enter): () {
          if (_canApply) _applyCustom();
        },
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _nudgeDay(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _nudgeDay(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _nudgeDay(-7),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _nudgeDay(7),
        const SingleActivator(LogicalKeyboardKey.pageUp): () => _shiftMonth(-1),
        const SingleActivator(LogicalKeyboardKey.pageDown): () => _shiftMonth(1),
      },
      child: Focus(
        autofocus: true,
        child: Dialog(
          backgroundColor: PosTheme.surface,
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: wide ? 640 : 440, maxHeight: 760),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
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
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.posText('reportsPrintTitle', 'Print report'),
                              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.3,
                                  ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _customOpen
                                  ? context.posText(
                                      'reportsSheetHint',
                                      'Pick a period, then print a report.',
                                    )
                                  : context.posText(
                                      'reportsPrintHint',
                                      'Pick a period, then print a report. Today is the default.',
                                    ),
                              style: TextStyle(color: PosTheme.inkMuted, fontSize: 12.5, height: 1.3),
                            ),
                          ],
                        ),
                      ),
                      Material(
                        color: PosTheme.surfaceMuted,
                        shape: const CircleBorder(),
                        child: IconButton(
                          tooltip: context.l10n.commonClose,
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close_rounded, size: 18),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    context.posText('reportsPeriodLabel', 'PERIOD'),
                    style: TextStyle(
                      color: PosTheme.inkMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (!_customOpen) ...[
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final columns = constraints.maxWidth >= 560 ? 3 : 2;
                        return GridView.count(
                          crossAxisCount: columns,
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: columns == 3 ? 2.15 : 2.4,
                          children: [
                            for (final preset in _presets)
                              _PresetCard(
                                title: _presetLabel(context, preset),
                                range: _presetRangeLabel(preset),
                                selected: _selected == preset,
                                onTap: () => _applyPreset(preset),
                              ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 10),
                    _customRangeCard(context, wide),
                  ] else
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final preset in _presets)
                                  _PresetChip(
                                    label: _presetLabel(context, preset),
                                    selected: false,
                                    onTap: () => _applyPreset(preset),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _customRangeCard(context, wide),
                          ],
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  _footer(context),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _customRangeCard(BuildContext context, bool wide) {
    final accent = const Color(0xFFE85D04);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      decoration: BoxDecoration(
        color: PosTheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: _customOpen ? const Color(0xFFF0A070) : const Color(0xFFE6EAF2),
          width: _customOpen ? 1.4 : 1,
        ),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () => setState(() {
              _customOpen = !_customOpen;
              _timeMenu = 0;
              if (_customOpen) {
                _selected = PosReportPreset.custom;
                _from = null;
                _to = null;
              }
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: _customOpen
                          ? accent.withValues(alpha: 0.12)
                          : const Color(0xFFF1F4F9),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.calendar_today_outlined,
                      size: 18,
                      color: _customOpen ? accent : const Color(0xFF141A2E),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.posText('reportsCustomRange', 'Custom range'),
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                        ),
                        Text(
                          _customOpen
                              ? 'Pick dates, then set the time'
                              : 'Pick exact dates and times',
                          style: TextStyle(color: PosTheme.inkMuted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    _customOpen ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    color: PosTheme.inkMuted,
                  ),
                ],
              ),
            ),
          ),
          if (_customOpen) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: _timeMenu != 0 ? 364 : 0,
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Column(
                      children: [
                        _boundRow(context),
                        const SizedBox(height: 8),
                        _MonthBoard(
                        month: _visibleMonth,
                        months: wide ? 2 : 1,
                        today: _today,
                        from: _from,
                        to: _to,
                        onSelect: _selectDay,
                        onPrevious: () => setState(() {
                          _timeMenu = 0;
                          _visibleMonth = DateTime(
                            _visibleMonth.year,
                            _visibleMonth.month - 1,
                          );
                        }),
                        onNext: () => setState(() {
                          _timeMenu = 0;
                          _visibleMonth = DateTime(
                            _visibleMonth.year,
                            _visibleMonth.month + 1,
                          );
                        }),
                      ),
                      ],
                    ),
                    if (_timeMenu != 0)
                      Positioned(
                        top: 78,
                        left: _timeMenu == 1 ? 0 : null,
                        right: _timeMenu == 2 ? 0 : null,
                        width: wide ? 280 : 240,
                        child: _timeMenuPanel(context),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (_customOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _helper(context),
                  key: const Key('report-range-helper'),
                  style: TextStyle(
                    color: rangeHint(
                              from: _from,
                              to: _to,
                              withTime: _timesTouched,
                              timeFrom: _timeFrom,
                              timeTo: _timeTo,
                              today: _today,
                            ) ==
                            PosReportRangeHint.invalidTime
                        ? const Color(0xFFDC2626)
                        : PosTheme.inkMuted,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _footer(BuildContext context) {
    final accent = const Color(0xFFE85D04);
    final summary = _footerSummary();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'PRINTS FOR',
                style: TextStyle(
                  color: PosTheme.inkMuted,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.6,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                summary.$1,
                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
              ),
              Text(
                summary.$2,
                style: TextStyle(color: PosTheme.inkMuted, fontSize: 12),
              ),
            ],
          ),
        ),
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF141A2E),
            backgroundColor: Colors.white,
            side: const BorderSide(color: Color(0xFFD9DDE5)),
            shape: const StadiumBorder(),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          ),
          child: Text(context.posText('reportsCancel', 'Cancel')),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: const Key('report-range-apply'),
          onPressed: _canApply ? _applyCustom : null,
          style: FilledButton.styleFrom(
            backgroundColor: accent,
            shape: const StadiumBorder(),
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
          ),
          child: Text(context.posText('reportsApply', 'Apply')),
        ),
      ],
    );
  }

  void _shiftMonth(int delta) {
    if (!_customOpen) return;
    setState(() {
      _visibleMonth = DateTime(_visibleMonth.year, _visibleMonth.month + delta);
    });
  }

  void _nudgeDay(int delta) {
    if (!_customOpen) return;
    final base = _to ?? _from ?? _today;
    final next = PosReportPeriod.dateOnly(base).add(Duration(days: delta));
    if (next.isAfter(_today) || next.isBefore(DateTime(2020))) return;
    _selectDay(next);
  }

  (String, String) _footerSummary() {
    final branch = widget.branchName?.trim() ?? '';
    late final DateTime from;
    late final DateTime to;
    var caption = '';
    if (!_customOpen && _selected != null && _selected != PosReportPreset.custom) {
      final bounds = presetBounds(_selected!, _today);
      from = bounds.from;
      to = bounds.to;
      caption = '${_presetLabel(context, _selected!)} · ${reportDurationLabel(from: from, to: to, timeFrom: _timeFrom, timeTo: _timeTo)}';
    } else if (_from != null) {
      from = _from!;
      to = _to ?? _from!;
      caption = reportDurationLabel(
        from: from,
        to: to,
        timeFrom: _timesTouched ? _timeFrom : null,
        timeTo: _timesTouched ? _timeTo : null,
      );
      if (branch.isNotEmpty) {
        caption = '$caption · ${context.posText('reportsTimesIn', 'times in')} $branch';
      }
    } else {
      return (context.posText('reportsSelectDates', 'Select dates'), '');
    }
    final start = DateFormat('dd MMM yyyy').format(from);
    final fromTime = _clock(_timeFrom ?? '00:00');
    final toTime = _clock(_timeTo ?? '23:59');
    final line = from == to
        ? '$start · $fromTime – $toTime'
        : '${DateFormat('dd MMM').format(from)}, $fromTime – ${DateFormat('dd MMM').format(to)}, $toTime';
    return (line, caption);
  }

  String _clock(String hhmm) {
    final parts = hhmm.split(':');
    final hour = int.tryParse(parts.first) ?? 0;
    final minute = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
    final day = DateTime(2026, 1, 1, hour, minute);
    return DateFormat('h:mm a').format(day);
  }

  String _presetRangeLabel(PosReportPreset preset) {
    final bounds = presetBounds(preset, _today);
    final start = DateFormat('dd MMM').format(bounds.from);
    final end = DateFormat('dd MMM').format(bounds.to);
    if (bounds.from == bounds.to) return start;
    if (bounds.from.month == bounds.to.month) {
      return '${bounds.from.day.toString().padLeft(2, '0')} – $end';
    }
    return '$start – $end';
  }

  Widget _timeQuick(String label, String value) {
    return Material(
      color: const Color(0xFFF1F4F9),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _chooseTime(value),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: Color(0xFF141A2E),
            ),
          ),
        ),
      ),
    );
  }

  void _chooseTime(String hhmm) {
    setState(() {
      _timesTouched = true;
      _withTime = true;
      if (_timeMenu == 1) {
        _timeFrom = hhmm;
      } else {
        _timeTo = hhmm;
      }
      _timeMenu = 0;
    });
  }

  Widget _boundRow(BuildContext context) {
    return Row(
      children: [
        Expanded(child: _dateTimeBox('FROM', _from, _timeFrom ?? '00:00', 1)),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 8),
          child: Icon(Icons.arrow_forward_rounded, size: 16),
        ),
        Expanded(child: _dateTimeBox('TO', _to ?? _from, _timeTo ?? '23:59', 2)),
      ],
    );
  }

  Widget _dateTimeBox(String label, DateTime? day, String time, int menu) {
    final accent = const Color(0xFFE85D04);
    final active = _timeMenu == menu;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: const Color(0xFFF4F6F9),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: active ? accent : Colors.transparent,
          width: 1.5,
        ),
        boxShadow: active
            ? [BoxShadow(color: accent.withValues(alpha: 0.18), spreadRadius: 3)]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              color: PosTheme.inkMuted,
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (context, constraints) {
              final date = day == null
                  ? Text('—', style: TextStyle(color: PosTheme.inkFaint, fontWeight: FontWeight.w800, fontSize: 15))
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          DateFormat('dd MMM').format(day),
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, height: 1.05),
                        ),
                        Text(
                          DateFormat('yyyy').format(day),
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, height: 1.05),
                        ),
                      ],
                    );
              final pill = Material(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                child: InkWell(
                  key: Key(menu == 1 ? 'report-time-from' : 'report-time-to'),
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => setState(() {
                    if (_timeMenu == menu) {
                      _timeMenu = 0;
                    } else {
                      _timeMenu = menu;
                      _timeInput.clear();
                      _timeError = null;
                    }
                  }),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(7, 4, 8, 4),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.schedule_rounded, size: 13, color: active ? accent : const Color(0xFF5B6478)),
                          const SizedBox(width: 3),
                          Text(
                            _clock(time),
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 11,
                              color: active ? accent : const Color(0xFF141A2E),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
              if (constraints.maxWidth < 168) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    date,
                    const SizedBox(height: 6),
                    pill,
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: date),
                  pill,
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _timeMenuPanel(BuildContext context) {
    const accent = Color(0xFFE85D04);
    final now = TimeOfDay.fromDateTime(widget.now ?? DateTime.now());
    final nowText =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final slots = <String>[
      for (var hour = 8; hour <= 22; hour++)
        for (final minute in const [0, 30])
          '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}',
    ];
    final current = _timeMenu == 1 ? _timeFrom : _timeTo;
    return Container(
      constraints: const BoxConstraints(maxHeight: 280),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE6EAF2)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x38141A2E),
            blurRadius: 44,
            offset: Offset(0, 18),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
            child: TextField(
              key: const Key('report-time-input'),
              controller: _timeInput,
              autofocus: true,
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: Colors.white,
                prefixIcon: const Icon(Icons.schedule_rounded, size: 16, color: accent),
                prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                hintText: context.posText('reportsTypeTime', 'Type a time, e.g. 6:45 PM'),
                hintStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: Color(0xFF8B93A1)),
                errorText: _timeError,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: Color(0xFFE6EAF2)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: accent, width: 1.5),
                ),
              ),
              onChanged: (value) {
                final parsed = parseReportTime(value);
                setState(() {
                  _timeError = value.trim().isEmpty || parsed != null
                      ? null
                      : context.posText('reportsTimeInvalid', 'Enter a time like 6:45 PM');
                });
              },
              onSubmitted: (value) {
                final parsed = parseReportTime(value);
                if (parsed == null) {
                  setState(() {
                    _timeError = context.posText('reportsTimeInvalid', 'Enter a time like 6:45 PM');
                  });
                  return;
                }
                _chooseTime(parsed);
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _timeQuick('Start of day', '00:00'),
                _timeQuick('Now', nowText),
                _timeQuick('End of day', '23:59'),
              ],
            ),
          ),
          SizedBox(
            height: 168,
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
              children: [
                for (final slot in slots)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 1),
                    child: Material(
                      color: current == slot ? const Color(0xFFFDEBDD) : Colors.transparent,
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => _chooseTime(slot),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _clock(slot),
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: current == slot ? FontWeight.w700 : FontWeight.w500,
                                    color: const Color(0xFF141A2E),
                                  ),
                                ),
                              ),
                              if (current == slot)
                                const Icon(Icons.check_rounded, size: 18, color: accent),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _boundText(DateTime? day, String? time) {
    if (day == null) return '';
    final date = DateFormat('dd/MM/yyyy').format(day);
    if (time == null || time.isEmpty) return date;
    return '$date $time';
  }

  String _presetLabel(BuildContext context, PosReportPreset preset) {
    return switch (preset) {
      PosReportPreset.today => context.posText('reportsPresetToday', 'Today'),
      PosReportPreset.yesterday =>
        context.posText('reportsPresetYesterday', 'Yesterday'),
      PosReportPreset.last7Days =>
        context.posText('reportsPresetLast7', 'Last 7 days'),
      PosReportPreset.last30Days =>
        context.posText('reportsPresetLast30', 'Last 30 days'),
      PosReportPreset.thisMonth =>
        context.posText('reportsPresetThisMonth', 'This month'),
      PosReportPreset.lastMonth =>
        context.posText('reportsPresetLastMonth', 'Last month'),
      PosReportPreset.custom =>
        context.posText('reportsCustomRange', 'Custom range'),
    };
  }
}

class _PresetCard extends StatelessWidget {
  const _PresetCard({
    required this.title,
    required this.range,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String range;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const accent = Color(0xFFE85D04);
    return Material(
      color: selected ? const Color(0xFF141A2E) : const Color(0xFFF4F6FA),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: selected ? Colors.white : const Color(0xFF141A2E),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    range,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: selected ? Colors.white70 : const Color(0xFF8B93A1),
                    ),
                  ),
                ],
              ),
              if (selected)
                const Positioned(
                  top: 0,
                  right: 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(2),
                      child: Icon(Icons.check_rounded, size: 14, color: Colors.white),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PresetChip extends StatelessWidget {
  const _PresetChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? const Color(0xFF141A2E) : const Color(0xFFF1F4F9),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: selected ? Colors.white : const Color(0xFF141A2E),
            ),
          ),
        ),
      ),
    );
  }
}

class _BoundField extends StatelessWidget {
  const _BoundField({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(color: PosTheme.inkMuted, fontSize: 11)),
        const SizedBox(height: 4),
        Container(
          height: 44,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: PosTheme.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: PosTheme.border),
          ),
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: value.isEmpty ? PosTheme.inkFaint : PosTheme.ink,
              fontSize: 13,
            ),
          ),
        ),
      ],
    );
  }
}

class _MonthBoard extends StatelessWidget {
  const _MonthBoard({
    required this.month,
    required this.months,
    required this.today,
    required this.from,
    required this.to,
    required this.onSelect,
    required this.onPrevious,
    required this.onNext,
  });

  final DateTime month;
  final int months;
  final DateTime today;
  final DateTime? from;
  final DateTime? to;
  final ValueChanged<DateTime> onSelect;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final next = DateTime(month.year, month.month + 1);
    return Column(
      children: [
        Row(
          children: [
            IconButton(
              key: const Key('report-month-previous'),
              onPressed: onPrevious,
              icon: const Icon(Icons.chevron_left_rounded),
            ),
            Expanded(child: _MonthTitle(month: month)),
            if (months == 1)
              IconButton(
                key: const Key('report-month-next'),
                onPressed: onNext,
                icon: const Icon(Icons.chevron_right_rounded),
              )
            else ...[
              const SizedBox(width: 12),
              Expanded(child: _MonthTitle(month: next)),
              IconButton(
                key: const Key('report-month-next'),
                onPressed: onNext,
                icon: const Icon(Icons.chevron_right_rounded),
              ),
            ],
          ],
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _MonthGrid(
                month: month,
                today: today,
                from: from,
                to: to,
                onSelect: onSelect,
              ),
            ),
            if (months > 1) ...[
              const SizedBox(width: 12),
              Expanded(
                child: _MonthGrid(
                  month: next,
                  today: today,
                  from: from,
                  to: to,
                  onSelect: onSelect,
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _MonthTitle extends StatelessWidget {
  const _MonthTitle({required this.month});

  final DateTime month;

  @override
  Widget build(BuildContext context) {
    return Text(
      DateFormat('MMMM yyyy').format(month),
      textAlign: TextAlign.center,
      style: const TextStyle(fontWeight: FontWeight.w800),
    );
  }
}

class _MonthGrid extends StatelessWidget {
  const _MonthGrid({
    required this.month,
    required this.today,
    required this.from,
    required this.to,
    required this.onSelect,
  });

  final DateTime month;
  final DateTime today;
  final DateTime? from;
  final DateTime? to;
  final ValueChanged<DateTime> onSelect;

  @override
  Widget build(BuildContext context) {
    const accent = Color(0xFFEE5F2B);
    final first = DateTime(month.year, month.month, 1);
    final days = DateTime(month.year, month.month + 1, 0).day;
    final leading = first.weekday % 7;
    final cells = leading + days;
    return Column(
      children: [
        Row(
          children: [
            for (final label in const ['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa'])
              Expanded(
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: PosTheme.inkMuted, fontSize: 11),
                ),
              ),
          ],
        ),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: cells,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 7,
            mainAxisExtent: 40,
          ),
          itemBuilder: (context, index) {
            if (index < leading) return const SizedBox.shrink();
            final day = DateTime(month.year, month.month, index - leading + 1);
            final disabled = day.isAfter(today);
            final start = from != null && PosReportPeriod.dateOnly(from!) == day;
            final end = to != null && PosReportPeriod.dateOnly(to!) == day;
            final inside = from != null &&
                to != null &&
                !day.isBefore(PosReportPeriod.dateOnly(from!)) &&
                !day.isAfter(PosReportPeriod.dateOnly(to!));
            final key =
                'report-day-${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
            final middle = inside && !start && !end;
            final prev = day.subtract(const Duration(days: 1));
            final next = day.add(const Duration(days: 1));
            bool middleDay(DateTime value) {
              if (from == null || to == null) return false;
              final startDay = PosReportPeriod.dateOnly(from!);
              final endDay = PosReportPeriod.dateOnly(to!);
              if (value == startDay || value == endDay) return false;
              return !value.isBefore(startDay) && !value.isAfter(endDay);
            }
            final hasRange = from != null &&
                to != null &&
                PosReportPeriod.dateOnly(from!) != PosReportPeriod.dateOnly(to!);
            final roundLeft = middle &&
                (day.weekday == DateTime.sunday || !middleDay(prev));
            final roundRight = middle &&
                (day.weekday == DateTime.saturday || !middleDay(next));
            return InkWell(
              key: Key(key),
              onTap: disabled ? null : () => onSelect(day),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (hasRange && start && day.weekday != DateTime.saturday)
                    Positioned.fill(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: FractionallySizedBox(
                          widthFactor: 0.5,
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            color: const Color(0xFFFDEBDD),
                          ),
                        ),
                      ),
                    ),
                  if (hasRange && end && day.weekday != DateTime.sunday)
                    Positioned.fill(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: FractionallySizedBox(
                          widthFactor: 0.5,
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            color: const Color(0xFFFDEBDD),
                          ),
                        ),
                      ),
                    ),
                  if (middle)
                    Positioned.fill(
                      child: Container(
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFDEBDD),
                          borderRadius: BorderRadius.horizontal(
                            left: roundLeft ? const Radius.circular(16) : Radius.zero,
                            right: roundRight ? const Radius.circular(16) : Radius.zero,
                          ),
                        ),
                      ),
                    ),
                  if (start || end)
                    Container(
                      width: 32,
                      height: 32,
                      decoration: const BoxDecoration(
                        color: accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                  Text(
                    '${day.day}',
                    style: TextStyle(
                      fontWeight: start || end ? FontWeight.w800 : FontWeight.w600,
                      color: disabled
                          ? const Color(0xFFC5CAD3)
                          : start || end
                              ? Colors.white
                              : const Color(0xFF141A2E),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}

class PosReportFilterBar extends StatelessWidget {
  const PosReportFilterBar({
    super.key,
    required this.period,
    required this.onChanged,
    this.branchName,
    this.now,
  });

  final PosReportPeriod period;
  final ValueChanged<PosReportPeriod> onChanged;
  final String? branchName;
  final DateTime? now;

  Future<void> _open(BuildContext context) async {
    final next = await showPosReportPeriodDialog(
      context: context,
      initial: period,
      now: now,
      branchName: branchName,
    );
    if (next != null) onChanged(next);
  }

  String _clockLabel(String hhmm) {
    final parts = hhmm.split(':');
    final hour = int.tryParse(parts.first) ?? 0;
    final minute = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
    return DateFormat('h:mm a').format(DateTime(2026, 1, 1, hour, minute));
  }

  String _rangeHeadline() {
    final start = PosReportPeriod.dateOnly(period.from);
    final end = PosReportPeriod.dateOnly(period.to);
    final hasTimes =
        (period.timeFrom != null && period.timeFrom!.isNotEmpty) ||
        (period.timeTo != null && period.timeTo!.isNotEmpty);
    final fromTime = _clockLabel(period.timeFrom ?? '00:00');
    final toTime = _clockLabel(period.timeTo ?? '23:59');
    if (start == end) {
      final date = DateFormat('dd MMM yyyy').format(start);
      return hasTimes ? '$date · $fromTime – $toTime' : date;
    }
    if (hasTimes) {
      return '${DateFormat('dd MMM').format(start)}, $fromTime – ${DateFormat('dd MMM').format(end)}, $toTime';
    }
    if (start.year == end.year && start.month == end.month) {
      return '${start.day.toString().padLeft(2, '0')} – ${DateFormat('dd MMM yyyy').format(end)}';
    }
    if (start.year == end.year) {
      return '${DateFormat('dd MMM').format(start)} – ${DateFormat('dd MMM yyyy').format(end)}';
    }
    return '${DateFormat('dd MMM yyyy').format(start)} – ${DateFormat('dd MMM yyyy').format(end)}';
  }

  String _badgeLabel(BuildContext context) {
    return switch (period.preset) {
      PosReportPreset.today => context.posText('reportsPresetToday', 'Today'),
      PosReportPreset.yesterday =>
        context.posText('reportsPresetYesterday', 'Yesterday'),
      PosReportPreset.last7Days =>
        context.posText('reportsPresetLast7', 'Last 7 days'),
      PosReportPreset.last30Days =>
        context.posText('reportsPresetLast30', 'Last 30 days'),
      PosReportPreset.thisMonth =>
        context.posText('reportsPresetThisMonth', 'This month'),
      PosReportPreset.lastMonth =>
        context.posText('reportsPresetLastMonth', 'Last month'),
      PosReportPreset.custom => reportDurationLabel(
          from: period.from,
          to: period.to,
          timeFrom: period.timeFrom,
          timeTo: period.timeTo,
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    PosTheme.bind(context);
    final branch = branchName?.trim();
    final isToday = period.preset == PosReportPreset.today;
    final badgeBg =
        isToday ? const Color(0xFFDDF6E8) : const Color(0xFFFFF1E8);
    final badgeFg =
        isToday ? const Color(0xFF178A45) : const Color(0xFFE85D04);
    return Material(
      color: PosTheme.surface,
      borderRadius: BorderRadius.circular(PosTheme.radiusMd),
        child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        decoration: BoxDecoration(
          color: const Color(0xFFF7F8FA),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFFE6E8EE)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              key: const Key('report-prints-for'),
              onTap: () => _open(context),
              borderRadius: BorderRadius.circular(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Text(
                              'PRINTS FOR',
                              style: TextStyle(
                                color: PosTheme.inkMuted,
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.6,
                              ),
                            ),
                            if (branch != null && branch.isNotEmpty) ...[
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6),
                                child: Text(
                                  '·',
                                  style: TextStyle(
                                    color: PosTheme.inkFaint,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                              Icon(Icons.place_outlined, size: 13, color: PosTheme.inkMuted),
                              const SizedBox(width: 2),
                              Flexible(
                                child: Text(
                                  branch,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: PosTheme.inkMuted,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        onPressed: () => _open(context),
                        style: OutlinedButton.styleFrom(
                          shape: const StadiumBorder(),
                          foregroundColor: PosTheme.ink,
                          side: const BorderSide(color: Color(0xFFD9DDE5)),
                          backgroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                          minimumSize: const Size(0, 30),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                        ),
                        child: const Text('Change'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(Icons.calendar_today_outlined, size: 15, color: PosTheme.inkMuted),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          _rangeHeadline(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: (period.timeFrom != null || period.timeTo != null) ? 13 : 14.5,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                          color: badgeBg,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          _badgeLabel(context),
                          style: TextStyle(
                            color: badgeFg,
                            fontWeight: FontWeight.w700,
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Divider(height: 1, color: Color(0xFFE6E8EE)),
            ),
            Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: () => onChanged(
                      period.copyWith(excludeIncomplete: !period.excludeIncomplete),
                    ),
                    child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.posText(
                          'reportsExcludeIncomplete',
                          'Exclude drafts, failed, cancelled & abandoned',
                        ),
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Only completed sales are counted',
                        style: TextStyle(color: PosTheme.inkMuted, fontSize: 12),
                      ),
                    ],
                    ),
                  ),
                ),
                Switch(
                  key: const Key('thermal-exclude-incomplete'),
                  value: period.excludeIncomplete,
                  activeThumbColor: Colors.white,
                  activeTrackColor: const Color(0xFFE85D04),
                  onChanged: (value) => onChanged(
                    period.copyWith(excludeIncomplete: value),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
