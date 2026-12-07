# Reports period filter

Shipped on the existing thermal-print call. Billing, payments, KOT, shifts, cash drawer, sync, and auth are unchanged. Close-shift still prints today.

## What changed

- Reports session starts at Today. The choice stays while that reports screen is open, including rotation and resize. A new open starts at Today again.
- Presets: Today, Yesterday, Last 7 days, Last 30 days, This month, Last month. Custom range has from/to, an optional clock, and a one-month calendar on narrow screens or two months on wide screens. Future dates cannot be selected. Apply stays off until a start date is chosen and the end is not before the start.
- Prints-for bar shows `dd/MM/yyyy - dd/MM/yyyy` and the branch. Tap it to change the period. The same range is used for every slip on that screen and for the view-report figures.
- Exclude drafts, failed, cancelled & abandoned is off by default. When on, the request adds `exclude_incomplete=1`. Times add `time_from` and `time_to` only when the clock was applied. Otherwise the query stays `type`, `date_from`, `date_to`.
- If the server rejects those extra keys, the app retries once without them and says so. It does not crash.
- An empty slip prints "No data for this period". When the server marks `orders_scope` as completed and the commands do not already say so, the slip adds "Excluding drafts, failed, cancelled & abandoned".

## Flag

`kPosReportExtraFilters` in `lib/services/pos_report_period.dart`. Set it to `false` to stop sending `time_from`, `time_to`, and `exclude_incomplete`. Date bounds still send.

## Rollback

Set the flag to `false`, or revert the reports files listed below. Callers that do not pass a time or the exclude flag produce the previous query.

## Files

Created:

- `lib/services/pos_report_period.dart`
- `lib/widgets/pos_report_period_dialog.dart`
- `test/pos_report_period_test.dart`
- `test/pos_report_period_dialog_test.dart`
- `docs/reports-period-filter.md`

Modified:

- `lib/services/pos_daily_report.dart`
- `lib/services/printing/pos_receipt_printer_io.dart`
- `lib/services/printing/pos_receipt_printer_stub.dart`
- `lib/widgets/day_end_reports_sheet.dart`
- `lib/screens/pos_mobile_reports_page.dart`
- `lib/screens/pos_view_reports_page.dart`
- `lib/screens/pos_shell.dart`
- `lib/screens/admin/admin_shell.dart`
- `lib/screens/mode_picker_screen.dart`

Not modified: close-shift print, checkout, KOT, sync, printer drivers, order APIs.

## Manual UAT

Use one branch and compare the POS slip with the web thermal print for the same moment. Expected request on Today with the box unchecked: `type`, `date_from` = today, `date_to` = today. No `exclude_incomplete`.

| Check | Expected |
|---|---|
| Today | Both dates are the branch's local today |
| Yesterday | Both dates are the previous calendar day |
| Last 7 days | Start is today minus 6 days, end is today |
| Last 30 days | Start is today minus 29 days, end is today |
| This month | Start is the 1st, end is today |
| Last month | Start is the 1st of the previous month, end is its last day, including 29 Feb in a leap year |
| Custom same day | `date_from` equals `date_to` |
| Custom with clock | `time_from` and `time_to` are `HH:mm`. Clock off omits them |
| End before start | Apply stays disabled |
| A date after today | The day cannot be selected |
| Exclude off | Parameter absent. Totals match the web box unchecked |
| Exclude on | `exclude_incomplete=1`. Totals match the web box checked for consolidated, summary, item, category, order type, channel, and tax |
| Prints for | `dd/MM/yyyy - dd/MM/yyyy` and the branch name. Tap reopens the picker |
| Empty period | Slip says "No data for this period" |
| Close shift | Still prints today only |
| Leave reports and open again | Period is Today again |

The 7-day overview chart stays labeled "Revenue (last 7 days)" and is not the selected period.
