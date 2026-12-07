import 'package:intl/intl.dart';

/// Gates `time_from`, `time_to`, and `exclude_incomplete` on report calls.
///
/// Date bounds already use `date_from` / `date_to`. When this is off, or the
/// server rejects the new keys, those keys are omitted and the request matches
/// today's date-only call.
const bool kPosReportExtraFilters = true;

/// Set for the last report read that had to drop the extra filters.
class PosReportFilters {
  static bool lastRequestIgnoredFilters = false;

  static void beginRequest() {
    lastRequestIgnoredFilters = false;
  }

  static void markIgnored() {
    lastRequestIgnoredFilters = true;
  }
}

class PosReportFilterRejected implements Exception {
  const PosReportFilterRejected();
}

enum PosReportPreset {
  today,
  yesterday,
  last7Days,
  last30Days,
  thisMonth,
  lastMonth,
  custom,
}

enum PosReportRangeHint { pickStart, pickEnd, invalidTime, future, ready }

/// One reports-session range. A new screen starts at [PosReportPeriod.today].
class PosReportPeriod {
  const PosReportPeriod({
    required this.preset,
    required this.from,
    required this.to,
    this.timeFrom,
    this.timeTo,
    this.excludeIncomplete = false,
  });

  final PosReportPreset preset;
  final DateTime from;
  final DateTime to;

  /// `HH:mm` when the clock toggle applied a time. Omitted from the query when null.
  final String? timeFrom;
  final String? timeTo;
  final bool excludeIncomplete;

  static DateTime dateOnly(DateTime value) =>
      DateTime(value.year, value.month, value.day);

  factory PosReportPeriod.today({
    DateTime? now,
    bool excludeIncomplete = false,
  }) {
    return PosReportPeriod.fromPreset(
      PosReportPreset.today,
      now: now,
      excludeIncomplete: excludeIncomplete,
    );
  }

  factory PosReportPeriod.fromPreset(
    PosReportPreset preset, {
    DateTime? now,
    bool excludeIncomplete = false,
  }) {
    final bounds = presetBounds(preset, now ?? DateTime.now());
    return PosReportPeriod(
      preset: preset,
      from: bounds.from,
      to: bounds.to,
      excludeIncomplete: excludeIncomplete,
    );
  }

  PosReportPeriod copyWith({
    PosReportPreset? preset,
    DateTime? from,
    DateTime? to,
    String? timeFrom,
    String? timeTo,
    bool clearTimes = false,
    bool? excludeIncomplete,
  }) {
    return PosReportPeriod(
      preset: preset ?? this.preset,
      from: from ?? this.from,
      to: to ?? this.to,
      timeFrom: clearTimes ? null : (timeFrom ?? this.timeFrom),
      timeTo: clearTimes ? null : (timeTo ?? this.timeTo),
      excludeIncomplete: excludeIncomplete ?? this.excludeIncomplete,
    );
  }

  String get dateFrom => _ymd(from);
  String get dateTo => _ymd(to);

  /// `30/11/2026 - 06/12/2026`, with times only when they were applied.
  String get printsForLabel {
    final format = DateFormat('dd/MM/yyyy');
    final start = format.format(from);
    final end = format.format(to);
    if ((timeFrom == null || timeFrom!.isEmpty) &&
        (timeTo == null || timeTo!.isEmpty)) {
      return '$start - $end';
    }
    final startTime = (timeFrom == null || timeFrom!.isEmpty) ? '' : ' $timeFrom';
    final endTime = (timeTo == null || timeTo!.isEmpty) ? '' : ' $timeTo';
    return '$start$startTime - $end$endTime';
  }

  /// Orders-list `period` values this API already accepts.
  ///
  /// Anything else stays `all`. The thermal reports, not this list, own the
  /// sales totals.
  String ordersListPeriod(DateTime now) {
    final today = dateOnly(now);
    final todayText = _ymd(today);
    final yesterdayText = _ymd(today.subtract(const Duration(days: 1)));
    final weekText = _ymd(today.subtract(const Duration(days: 6)));
    if (dateFrom == todayText && dateTo == todayText && timeFrom == null && timeTo == null) {
      return 'today';
    }
    if (dateFrom == yesterdayText && dateTo == yesterdayText) return 'yesterday';
    if (dateFrom == weekText && dateTo == todayText) return 'last_7_days';
    return 'all';
  }

  @override
  bool operator ==(Object other) {
    return other is PosReportPeriod &&
        other.preset == preset &&
        other.from == from &&
        other.to == to &&
        other.timeFrom == timeFrom &&
        other.timeTo == timeTo &&
        other.excludeIncomplete == excludeIncomplete;
  }

  @override
  int get hashCode => Object.hash(
        preset,
        from,
        to,
        timeFrom,
        timeTo,
        excludeIncomplete,
      );
}

class PosReportBounds {
  const PosReportBounds(this.from, this.to);

  final DateTime from;
  final DateTime to;
}

/// Inclusive calendar bounds, matching the web preset function.
///
/// Uses the device's local calendar date. The web does the same with the
/// browser clock and does not send a timezone. India (UTC+5:30, no DST)
/// matches when the register clock is set to India.
PosReportBounds presetBounds(PosReportPreset preset, DateTime now) {
  final today = PosReportPeriod.dateOnly(now);
  switch (preset) {
    case PosReportPreset.today:
    case PosReportPreset.custom:
      return PosReportBounds(today, today);
    case PosReportPreset.yesterday:
      final day = today.subtract(const Duration(days: 1));
      return PosReportBounds(day, day);
    case PosReportPreset.last7Days:
      return PosReportBounds(today.subtract(const Duration(days: 6)), today);
    case PosReportPreset.last30Days:
      return PosReportBounds(today.subtract(const Duration(days: 29)), today);
    case PosReportPreset.thisMonth:
      return PosReportBounds(DateTime(today.year, today.month, 1), today);
    case PosReportPreset.lastMonth:
      final start = DateTime(today.year, today.month - 1, 1);
      final end = DateTime(today.year, today.month, 0);
      return PosReportBounds(start, end);
  }
}

PosReportRangeHint rangeHint({
  required DateTime? from,
  required DateTime? to,
  required bool withTime,
  required String? timeFrom,
  required String? timeTo,
  required DateTime today,
}) {
  if (from == null) return PosReportRangeHint.pickStart;
  final start = PosReportPeriod.dateOnly(from);
  final end = PosReportPeriod.dateOnly(to ?? from);
  final day = PosReportPeriod.dateOnly(today);
  if (start.isAfter(day) || end.isAfter(day)) return PosReportRangeHint.future;
  if (to == null) return PosReportRangeHint.pickEnd;
  if (_endBeforeStart(
    from: start,
    to: end,
    withTime: withTime,
    timeFrom: timeFrom,
    timeTo: timeTo,
  )) {
    return PosReportRangeHint.invalidTime;
  }
  return PosReportRangeHint.ready;
}

bool rangeCanApply({
  required DateTime? from,
  required DateTime? to,
  required bool withTime,
  required String? timeFrom,
  required String? timeTo,
  required DateTime today,
}) {
  if (from == null) return false;
  final hint = rangeHint(
    from: from,
    to: to ?? from,
    withTime: withTime,
    timeFrom: timeFrom,
    timeTo: timeTo,
    today: today,
  );
  return hint == PosReportRangeHint.ready || hint == PosReportRangeHint.pickEnd;
}

bool _endBeforeStart({
  required DateTime from,
  required DateTime to,
  required bool withTime,
  required String? timeFrom,
  required String? timeTo,
}) {
  if (!withTime) return to.isBefore(from);
  final start = _stamp(from, timeFrom, fallback: '00:00');
  final end = _stamp(to, timeTo, fallback: '23:59');
  return end.isBefore(start);
}

DateTime _stamp(DateTime day, String? hhmm, {required String fallback}) {
  final parts = (hhmm == null || hhmm.isEmpty ? fallback : hhmm).split(':');
  final hour = parts.isNotEmpty ? int.tryParse(parts[0]) ?? 0 : 0;
  final minute = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
  return DateTime(day.year, day.month, day.day, hour, minute);
}

int inclusiveDayCount(DateTime from, DateTime to) {
  final start = PosReportPeriod.dateOnly(from);
  final end = PosReportPeriod.dateOnly(to);
  return end.difference(start).inDays + 1;
}

/// Parses a typed time into `HH:mm`.
///
/// Accepts `6:45 PM`, `6:45pm`, `18:45`, `645pm`, `6pm`, `12am`, `12pm`,
/// and `00:00`. `24:00` and other out-of-range values are rejected.
String? parseReportTime(String raw) {
  var text = raw.trim().toLowerCase().replaceAll('.', '').replaceAll(RegExp(r'\s+'), '');
  if (text.isEmpty) return null;
  String? meridian;
  final marker = RegExp(r'(am|pm)$').firstMatch(text);
  if (marker != null) {
    meridian = marker.group(1);
    text = text.substring(0, text.length - 2);
  }
  int? hour;
  int? minute;
  if (text.contains(':')) {
    final parts = text.split(':');
    if (parts.length != 2) return null;
    hour = int.tryParse(parts[0]);
    minute = int.tryParse(parts[1]);
  } else if (RegExp(r'^\d{1,4}$').hasMatch(text)) {
    if (text.length <= 2) {
      hour = int.tryParse(text);
      minute = 0;
    } else if (text.length == 3) {
      hour = int.tryParse(text[0]);
      minute = int.tryParse(text.substring(1));
    } else {
      hour = int.tryParse(text.substring(0, 2));
      minute = int.tryParse(text.substring(2));
    }
  } else {
    return null;
  }
  if (hour == null || minute == null || minute < 0 || minute > 59) return null;
  if (meridian != null) {
    if (hour < 1 || hour > 12) return null;
    if (hour == 12) hour = 0;
    if (meridian == 'pm') hour += 12;
  } else if (hour == 24 || hour < 0 || hour > 23) {
    return null;
  }
  return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
}

/// Day count for a full day, or days plus hours when a clock time was chosen.
String reportDurationLabel({
  required DateTime from,
  required DateTime to,
  String? timeFrom,
  String? timeTo,
}) {
  final fullDay = (timeFrom == null || timeFrom == '00:00') &&
      (timeTo == null || timeTo == '23:59');
  if (fullDay) {
    final days = inclusiveDayCount(from, to);
    return days == 1 ? '1 day' : '$days days';
  }
  final start = _stamp(from, timeFrom, fallback: '00:00');
  final end = _stamp(to, timeTo, fallback: '23:59');
  final minutes = end.difference(start).inMinutes;
  if (minutes <= 0) return '0 days';
  final hoursTotal = ((minutes + 30) ~/ 60);
  final days = hoursTotal ~/ 24;
  final hours = hoursTotal % 24;
  final dayText = days == 1 ? '1 day' : '$days days';
  final hourText = hours == 1 ? '1 hr' : '$hours hrs';
  if (days == 0) return hourText;
  if (hours == 0) return dayText;
  return '$dayText $hourText';
}

/// Query for `GET /api/v1/pos/reports/thermal-print`.
///
/// Extra keys are omitted unless the cashier set them and [includeExtraFilters]
/// is on, so the default request stays `type`, `date_from`, and `date_to`.
Map<String, String> thermalReportQuery({
  required String type,
  required String dateFrom,
  required String dateTo,
  String? timeFrom,
  String? timeTo,
  bool excludeIncomplete = false,
  bool includeExtraFilters = true,
}) {
  final params = <String, String>{
    'type': type,
    'date_from': dateFrom,
    'date_to': dateTo,
  };
  if (!includeExtraFilters || !kPosReportExtraFilters) return params;
  if (timeFrom != null && timeFrom.isNotEmpty) params['time_from'] = timeFrom;
  if (timeTo != null && timeTo.isNotEmpty) params['time_to'] = timeTo;
  if (excludeIncomplete) params['exclude_incomplete'] = '1';
  return params;
}

bool reportQueryRejectedFilter(Object? body) {
  final text = '${body ?? ''}'.toLowerCase();
  return text.contains('time_from') ||
      text.contains('time_to') ||
      text.contains('exclude_incomplete');
}

const reportExcludeScopeLine = 'Excluding drafts, failed, cancelled & abandoned';

/// The web preview adds a scope line only when the document says the server
/// already limited the slip to completed orders.
List<dynamic> withCompletedScopeLine(
  Map<String, dynamic> document,
  List<dynamic> commands,
) {
  final scope = _ordersScope(document);
  if (scope != 'completed') return commands;
  final blob = commands.map((command) {
    if (command is! Map) return '';
    return '${command['text'] ?? ''} ${command['left'] ?? ''} ${command['label'] ?? ''}';
  }).join('\n').toLowerCase();
  if (blob.contains('exclud') || blob.contains('draft')) return commands;
  final next = List<dynamic>.from(commands);
  final line = {
    'type': 'text',
    'text': reportExcludeScopeLine,
    'align': 'center',
  };
  final divider = next.indexWhere(
    (command) =>
        command is Map && '${command['type']}'.toLowerCase() == 'divider',
  );
  if (divider >= 0) {
    next.insert(divider + 1, line);
  } else if (next.isEmpty) {
    next.add(line);
  } else {
    next.insert(1, line);
  }
  return next;
}

String? _ordersScope(Map<String, dynamic> document) {
  final direct = document['orders_scope']?.toString().trim();
  if (direct != null && direct.isNotEmpty) return direct;
  final nested = document['document'];
  if (nested is Map) {
    final scope = nested['orders_scope']?.toString().trim();
    if (scope != null && scope.isNotEmpty) return scope;
  }
  return null;
}

List<Map<String, dynamic>> noDataReportCommands(String periodLabel) {
  return [
    {'type': 'init'},
    {
      'type': 'text',
      'text': 'NO DATA',
      'align': 'center',
      'style': 'bold',
    },
    {'type': 'divider'},
    {
      'type': 'text',
      'text': 'No data for this period',
      'align': 'center',
    },
    {
      'type': 'text',
      'text': periodLabel,
      'align': 'center',
    },
    {'type': 'feed', 'lines': 3},
    {'type': 'cut'},
  ];
}

String _ymd(DateTime day) {
  final month = day.month.toString().padLeft(2, '0');
  final value = day.day.toString().padLeft(2, '0');
  return '${day.year}-$month-$value';
}
