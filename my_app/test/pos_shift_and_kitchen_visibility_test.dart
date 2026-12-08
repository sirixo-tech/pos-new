import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_app/models/pos_models.dart';
import 'package:my_app/services/pos_api.dart';
import 'package:my_app/services/pos_storage.dart';
import 'package:my_app/utils/weighed_barcode.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PosStorage.moreMenuHiddenNotifier notifies when kitchen_display is toggled', () async {
    SharedPreferences.setMockInitialValues({});
    final storage = PosStorage();
    final seen = <Set<String>>[];
    void listener() => seen.add(PosStorage.moreMenuHiddenNotifier.value);
    PosStorage.moreMenuHiddenNotifier.addListener(listener);
    addTearDown(() => PosStorage.moreMenuHiddenNotifier.removeListener(listener));

    await storage.saveMoreMenuHiddenIds({'kitchen_display'});
    expect(PosStorage.moreMenuHiddenNotifier.value, contains('kitchen_display'));

    await storage.saveMoreMenuHiddenIds({});
    expect(PosStorage.moreMenuHiddenNotifier.value, isNot(contains('kitchen_display')));
    expect(seen.length, greaterThanOrEqualTo(2));
  });

  test('orderingRequireShiftUpdate preserves ordering & weighing fields', () {
    final current = {
      'ordering': {
        'enable_order_pickup': true,
        'require_shift_for_pos': false,
        'order_number_prefix': 'SX',
        'weighing': {'enabled': true, 'prefix': '21'},
      },
    };
    expect(parseRequireShiftForPos(current), isFalse);

    final updated = orderingRequireShiftUpdate(
      current: current,
      requireShiftForPos: true,
    );
    expect(updated['tab'], 'ordering');
    expect(updated['require_shift_for_pos'], 1);
    expect(updated['enable_order_pickup'], 1);
    expect(updated['order_number_prefix'], 'SX');
    expect(updated['weighing'], {'enabled': true, 'prefix': '21'});
  });

  test('PosApi.updateRequireShiftForPos syncs via PATCH /api/v1/admin/settings', () async {
    Map<String, dynamic>? sentBody;
    final api = PosApi(
      client: MockClient((request) async {
        expect(request.method, 'PATCH');
        expect(request.url.path, '/api/v1/admin/settings');
        sentBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(jsonEncode({'ok': true}), 200);
      }),
    );
    final session = PosSession(
      serverUrl: 'https://example.test',
      token: 'tok',
      restaurantId: 5,
      branchId: 7,
    );

    await api.updateRequireShiftForPos(
      session,
      current: const {
        'ordering': {
          'require_shift_for_pos': 0,
          'enable_order_delivery': 1,
        },
      },
      requireShiftForPos: true,
    );

    expect(sentBody, isNotNull);
    expect(sentBody!['tab'], 'ordering');
    expect(sentBody!['require_shift_for_pos'], 1);
    expect(sentBody!['enable_order_delivery'], 1);
  });
}
