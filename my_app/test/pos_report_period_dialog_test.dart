import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/l10n/app_localizations.dart';
import 'package:my_app/services/pos_report_period.dart';
import 'package:my_app/widgets/pos_report_period_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpOpen(
    WidgetTester tester, {
    required PosReportPeriod initial,
    required DateTime now,
    required void Function(Future<PosReportPeriod?> pending) capture,
    Size size = const Size(420, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            return Scaffold(
              body: TextButton(
                onPressed: () {
                  capture(
                    showPosReportPeriodDialog(
                      context: context,
                      initial: initial,
                      now: now,
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('preset chip returns that period and keeps exclude off', (tester) async {
    Future<PosReportPeriod?>? pending;
    await pumpOpen(
      tester,
      initial: PosReportPeriod.today(now: DateTime(2026, 3, 15)),
      now: DateTime(2026, 3, 15),
      capture: (value) => pending = value,
    );

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Last 30 days'), findsOneWidget);
    expect(find.text('Last month'), findsOneWidget);
    await tester.tap(find.text('Yesterday'));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('report-range-apply')));
    await tester.tap(find.byKey(const Key('report-range-apply')));
    await tester.pumpAndSettle();

    final period = await pending;
    expect(period, isNotNull);
    expect(period!.preset, PosReportPreset.yesterday);
    expect(period.dateFrom, '2026-03-14');
    expect(period.dateTo, '2026-03-14');
    expect(period.excludeIncomplete, isFalse);
    expect(period.timeFrom, isNull);
  });

  testWidgets('custom range keeps Apply disabled until a start date is picked', (tester) async {
    Future<PosReportPeriod?>? pending;
    await pumpOpen(
      tester,
      initial: PosReportPeriod.today(now: DateTime(2026, 3, 15)),
      now: DateTime(2026, 3, 15),
      capture: (value) => pending = value,
    );

    await tester.tap(find.text('Custom range'));
    await tester.pumpAndSettle();
    expect(find.text('Pick a start date'), findsOneWidget);
    final apply = tester.widget<FilledButton>(find.byKey(const Key('report-range-apply')));
    expect(apply.onPressed, isNull);

    final future = tester.widget<InkWell>(
      find.byKey(const Key('report-day-2026-03-20')),
    );
    expect(future.onTap, isNull);

    await tester.ensureVisible(find.byKey(const Key('report-day-2026-03-10')));
    await tester.tap(find.byKey(const Key('report-day-2026-03-10')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Pick an end date'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('report-range-apply'))).onPressed,
      isNotNull,
    );

    await tester.ensureVisible(find.byKey(const Key('report-day-2026-03-12')));
    await tester.tap(find.byKey(const Key('report-day-2026-03-12')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('report-range-apply')));
    await tester.tap(find.byKey(const Key('report-range-apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final period = await pending;
    expect(period!.preset, PosReportPreset.custom);
    expect(period.dateFrom, '2026-03-10');
    expect(period.dateTo, '2026-03-12');
    expect(period.timeFrom, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('wide layout shows two months', (tester) async {
    await pumpOpen(
      tester,
      initial: PosReportPeriod.today(now: DateTime(2026, 3, 15)),
      now: DateTime(2026, 3, 15),
      capture: (_) {},
      size: const Size(1100, 1000),
    );
    expect(
      tester.getSize(find.ancestor(of: find.text('PERIOD'), matching: find.byType(Column)).first).height,
      lessThan(520),
    );
    await tester.tap(find.text('Custom range'));
    await tester.pump();
    expect(find.text('March 2026'), findsOneWidget);
    expect(find.text('April 2026'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('narrow layout shows one month', (tester) async {
    await pumpOpen(
      tester,
      initial: PosReportPeriod.today(now: DateTime(2026, 3, 15)),
      now: DateTime(2026, 3, 15),
      capture: (_) {},
      size: const Size(390, 800),
    );
    await tester.tap(find.text('Custom range'));
    await tester.pump();
    expect(find.text('March 2026'), findsOneWidget);
    expect(find.text('April 2026'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('exclude checkbox starts off and reports the web label', (tester) async {
    PosReportPeriod? next;
    final period = PosReportPeriod(
      preset: PosReportPreset.custom,
      from: DateTime(2026, 11, 30),
      to: DateTime(2026, 12, 6),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: PosReportFilterBar(
            period: period,
            branchName: 'BANGALORE',
            onChanged: (value) => next = value,
          ),
        ),
      ),
    );

    expect(find.text('PRINTS FOR'), findsOneWidget);
    expect(find.text('30 Nov – 06 Dec 2026'), findsOneWidget);
    expect(find.text('7 days'), findsOneWidget);
    expect(find.text('BANGALORE'), findsOneWidget);
    expect(
      find.text('Exclude drafts, failed, cancelled & abandoned'),
      findsOneWidget,
    );
    final box = tester.widget<Switch>(find.byKey(const Key('thermal-exclude-incomplete')));
    expect(box.value, isFalse);

    await tester.tap(find.text('Exclude drafts, failed, cancelled & abandoned'));
    await tester.pump();
    expect(next!.excludeIncomplete, isTrue);
    expect(next!.dateFrom, '2026-11-30');
  });
}
