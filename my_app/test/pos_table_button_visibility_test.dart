import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/models/pos_models.dart';
import 'package:my_app/providers/pos_controller.dart';
import 'package:my_app/providers/pos_register_preferences.dart';

void main() {
  group('PosOrderingSettings.allowsPosDineIn', () {
    test('true when enabled and present in pos_order_types', () {
      final settings = PosOrderingSettings.fromJson({
        'enable_dine_in': true,
        'pos_order_types': ['dine_in', 'takeaway'],
      });
      expect(settings.allowsPosDineIn, isTrue);
    });

    test('false when enable_dine_in is false', () {
      final settings = PosOrderingSettings.fromJson({
        'enable_dine_in': false,
        'pos_order_types': ['dine_in', 'takeaway'],
      });
      expect(settings.allowsPosDineIn, isFalse);
    });

    test('false when dine_in is missing from pos_order_types', () {
      final settings = PosOrderingSettings.fromJson({
        'enable_dine_in': true,
        'pos_order_types': ['takeaway', 'delivery'],
      });
      expect(settings.allowsPosDineIn, isFalse);
    });

    test('false when pos_order_types is empty', () {
      final settings = PosOrderingSettings.fromJson({
        'enable_dine_in': true,
        'pos_order_types': <String>[],
      });
      expect(settings.allowsPosDineIn, isFalse);
    });
  });

  group('PosController.hasTablesInSnapshot', () {
    test('false for null or empty snapshots', () {
      expect(PosController.hasTablesInSnapshot(null), isFalse);
      expect(PosController.hasTablesInSnapshot({}), isFalse);
      expect(
        PosController.hasTablesInSnapshot({
          'tables': [],
          'tables_without_area': [],
          'table_areas': [
            {'id': 1, 'name': 'Main', 'tables': []},
          ],
        }),
        isFalse,
      );
    });

    test('true when tables list is non-empty', () {
      expect(
        PosController.hasTablesInSnapshot({
          'tables': [
            {'id': 10, 'name': 'T1'},
          ],
        }),
        isTrue,
      );
    });

    test('true when tables_without_area is non-empty', () {
      expect(
        PosController.hasTablesInSnapshot({
          'tables': [],
          'tables_without_area': [
            {'id': 11, 'name': 'T2'},
          ],
        }),
        isTrue,
      );
    });

    test('true when an area has tables', () {
      expect(
        PosController.hasTablesInSnapshot({
          'tables': [],
          'table_areas': [
            {'id': 1, 'name': 'Patio', 'tables': []},
            {
              'id': 2,
              'name': 'Indoor',
              'tables': [
                {'id': 12, 'name': 'T3'},
              ],
            },
          ],
        }),
        isTrue,
      );
    });
  });

  group('visiblePosOrderTypes dine_in gating', () {
    test('excludes dine_in when locally disabled and another type exists', () {
      final visible = visiblePosOrderTypes(
        serverAllowed: const ['dine_in', 'takeaway', 'delivery'],
        dineIn: false,
        takeaway: true,
        delivery: true,
      );
      expect(visible.contains('dine_in'), isFalse);
    });

    test('excludes dine_in when server omits it even if local toggle is on', () {
      final visible = visiblePosOrderTypes(
        serverAllowed: const ['takeaway'],
        dineIn: true,
        takeaway: true,
        delivery: true,
      );
      expect(visible.contains('dine_in'), isFalse);
    });
  });
}
