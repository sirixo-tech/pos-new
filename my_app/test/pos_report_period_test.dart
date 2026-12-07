import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/services/pos_report_period.dart';

void main() {
  final now = DateTime(2026, 3, 15, 18, 45);

  test('presets use inclusive local calendar bounds', () {
    expect(
      _bounds(PosReportPreset.today, now),
      (from: '2026-03-15', to: '2026-03-15'),
    );
    expect(
      _bounds(PosReportPreset.yesterday, now),
      (from: '2026-03-14', to: '2026-03-14'),
    );
    expect(
      _bounds(PosReportPreset.last7Days, now),
      (from: '2026-03-09', to: '2026-03-15'),
    );
    expect(
      _bounds(PosReportPreset.last30Days, now),
      (from: '2026-02-14', to: '2026-03-15'),
    );
    expect(
      _bounds(PosReportPreset.thisMonth, now),
      (from: '2026-03-01', to: '2026-03-15'),
    );
    expect(
      _bounds(PosReportPreset.lastMonth, now),
      (from: '2026-02-01', to: '2026-02-28'),
    );
  });

  test('month edges and leap day stay inside the month', () {
    expect(
      _bounds(PosReportPreset.thisMonth, DateTime(2026, 1, 31)),
      (from: '2026-01-01', to: '2026-01-31'),
    );
    expect(
      _bounds(PosReportPreset.lastMonth, DateTime(2026, 3, 1)),
      (from: '2026-02-01', to: '2026-02-28'),
    );
    expect(
      _bounds(PosReportPreset.lastMonth, DateTime(2024, 3, 1)),
      (from: '2024-02-01', to: '2024-02-29'),
    );
    expect(
      _bounds(PosReportPreset.last7Days, DateTime(2026, 3, 1)),
      (from: '2026-02-23', to: '2026-03-01'),
    );
    expect(
      _bounds(PosReportPreset.last30Days, DateTime(2026, 3, 1)),
      (from: '2026-01-31', to: '2026-03-01'),
    );
  });

  test('default query is dates only', () {
    final period = PosReportPeriod.fromPreset(PosReportPreset.today, now: now);
    expect(
      thermalReportQuery(
        type: 'summary',
        dateFrom: period.dateFrom,
        dateTo: period.dateTo,
        excludeIncomplete: period.excludeIncomplete,
      ),
      {
        'type': 'summary',
        'date_from': '2026-03-15',
        'date_to': '2026-03-15',
      },
    );
  });

  test('times and exclude are sent only when set', () {
    expect(
      thermalReportQuery(
        type: 'item',
        dateFrom: '2026-11-30',
        dateTo: '2026-12-06',
        timeFrom: '09:00',
        timeTo: '18:30',
        excludeIncomplete: true,
      ),
      {
        'type': 'item',
        'date_from': '2026-11-30',
        'date_to': '2026-12-06',
        'time_from': '09:00',
        'time_to': '18:30',
        'exclude_incomplete': '1',
      },
    );
    expect(
      thermalReportQuery(
        type: 'item',
        dateFrom: '2026-11-30',
        dateTo: '2026-12-06',
        timeFrom: '09:00',
        timeTo: '18:30',
        excludeIncomplete: true,
        includeExtraFilters: false,
      ),
      {
        'type': 'item',
        'date_from': '2026-11-30',
        'date_to': '2026-12-06',
      },
    );
  });

  test('range validation matches the web rules', () {
    final today = DateTime(2026, 12, 6);
    expect(
      rangeHint(
        from: null,
        to: null,
        withTime: false,
        timeFrom: null,
        timeTo: null,
        today: today,
      ),
      PosReportRangeHint.pickStart,
    );
    expect(
      rangeCanApply(
        from: DateTime(2026, 12, 1),
        to: null,
        withTime: false,
        timeFrom: null,
        timeTo: null,
        today: today,
      ),
      isTrue,
    );
    expect(
      rangeCanApply(
        from: DateTime(2026, 12, 6),
        to: DateTime(2026, 12, 1),
        withTime: false,
        timeFrom: null,
        timeTo: null,
        today: today,
      ),
      isFalse,
    );
    expect(
      rangeCanApply(
        from: DateTime(2026, 12, 6),
        to: DateTime(2026, 12, 6),
        withTime: true,
        timeFrom: '22:00',
        timeTo: '02:00',
        today: today,
      ),
      isFalse,
    );
    expect(
      rangeCanApply(
        from: DateTime(2026, 12, 5),
        to: DateTime(2026, 12, 6),
        withTime: true,
        timeFrom: '22:00',
        timeTo: '02:00',
        today: today,
      ),
      isTrue,
    );
    expect(
      rangeCanApply(
        from: DateTime(2026, 12, 7),
        to: DateTime(2026, 12, 7),
        withTime: false,
        timeFrom: null,
        timeTo: null,
        today: today,
      ),
      isFalse,
    );
  });

  test('prints-for label uses dd/MM/yyyy and times only when set', () {
    expect(
      PosReportPeriod(
        preset: PosReportPreset.custom,
        from: DateTime(2026, 11, 30),
        to: DateTime(2026, 12, 6),
      ).printsForLabel,
      '30/11/2026 - 06/12/2026',
    );
    expect(
      PosReportPeriod(
        preset: PosReportPreset.custom,
        from: DateTime(2026, 11, 30),
        to: DateTime(2026, 12, 6),
        timeFrom: '09:00',
        timeTo: '18:00',
      ).printsForLabel,
      '30/11/2026 09:00 - 06/12/2026 18:00',
    );
  });

  test('filter rejection is detected from the server body', () {
    expect(
      reportQueryRejectedFilter({
        'errors': {'exclude_incomplete': 'unknown'},
      }),
      isTrue,
    );
    expect(reportQueryRejectedFilter({'message': 'Unknown type'}), isFalse);
  });

  test('typed times parse into 24-hour values', () {
    expect(parseReportTime('6:45 PM'), '18:45');
    expect(parseReportTime('6:45pm'), '18:45');
    expect(parseReportTime('18:45'), '18:45');
    expect(parseReportTime('645pm'), '18:45');
    expect(parseReportTime('6pm'), '18:00');
    expect(parseReportTime('12am'), '00:00');
    expect(parseReportTime('12pm'), '12:00');
    expect(parseReportTime('00:00'), '00:00');
    expect(parseReportTime('24:00'), isNull);
    expect(parseReportTime('6:60'), isNull);
    expect(parseReportTime('noon'), isNull);
  });

  test('partial times add hours to the duration', () {
    expect(
      reportDurationLabel(
        from: DateTime(2026, 12, 1),
        to: DateTime(2026, 12, 6),
      ),
      '6 days',
    );
    expect(
      reportDurationLabel(
        from: DateTime(2026, 12, 1),
        to: DateTime(2026, 12, 6),
        timeFrom: '09:00',
        timeTo: '23:59',
      ),
      '5 days 15 hrs',
    );
  });

  test('scope line is added only when the server marks completed orders', () {
    final plain = [
      {'type': 'text', 'text': 'SALES'},
      {'type': 'divider'},
    ];
    expect(
      withCompletedScopeLine({'orders_scope': 'all'}, plain),
      plain,
    );
    final decorated = withCompletedScopeLine(
      {'orders_scope': 'completed'},
      plain,
    );
    expect(decorated[2]['text'], reportExcludeScopeLine);
    expect(
      withCompletedScopeLine(
        {'orders_scope': 'completed'},
        [
          {'type': 'text', 'text': 'Excluding drafts'},
        ],
      ).length,
      1,
    );
  });
}

({String from, String to}) _bounds(PosReportPreset preset, DateTime now) {
  final period = PosReportPeriod.fromPreset(preset, now: now);
  return (from: period.dateFrom, to: period.dateTo);
}
