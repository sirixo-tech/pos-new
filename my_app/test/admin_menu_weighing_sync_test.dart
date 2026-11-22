import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_app/models/pos_models.dart';
import 'package:my_app/services/pos_api.dart';

void main() {
  final session = PosSession(
    serverUrl: 'https://example.test',
    token: 'test-token',
    restaurantId: 7,
    branchId: 3,
  );
  final body = {
    'name': 'Chicken Curry Cut (1 kg)',
    'price': 280,
    'sold_by': 'weight',
    'plu_code': '24',
    'min_weight': 0.1,
    'max_weight': 5,
    'weight_unit': 'kg',
  };

  test('weight save is written to the admin menu item the web uses', () async {
    final requests = <http.Request>[];
    final api = PosApi(
      client: MockClient((request) async {
        requests.add(request);
        expect(request.method, 'PATCH');
        expect(request.url.path, '/api/v1/admin/menu/items/12');
        expect(jsonDecode(request.body), body);
        return http.Response(
          jsonEncode({
            'data': {
              'item': {
                'id': 12,
                'sold_by': 'weight',
                'plu_code': '24',
              },
            },
          }),
          200,
        );
      }),
    );

    final stored = await api.syncAdminMenuItemWeighing(
      session,
      id: 12,
      body: body,
    );
    expect(stored, isTrue);
    expect(requests, hasLength(1));
  });

  test('a missing admin menu route does not pretend the weight was stored', () async {
    var calls = 0;
    final api = PosApi(
      client: MockClient((request) async {
        calls++;
        return http.Response('{"message":"Not found"}', 404);
      }),
    );

    final stored = await api.syncAdminMenuItemWeighing(
      session,
      id: 12,
      body: body,
    );
    expect(stored, isFalse);
    expect(calls, 3);
  });

  test('falls back to CSRF-protected web admin/menu-items/{id} on 303 redirect', () async {
    final requests = <http.BaseRequest>[];
    final api = PosApi(
      client: MockClient((request) async {
        requests.add(request);
        if (request.url.path == '/api/v1/admin/menu/items/12') {
          return http.Response('{"message":"Not found"}', 404);
        }
        if (request.url.path == '/sanctum/csrf-cookie') {
          return http.Response(
            '',
            204,
            headers: {
              'set-cookie': 'XSRF-TOKEN=abc123; Path=/, selfx_session=sess1; Path=/',
            },
          );
        }
        if (request.url.path == '/admin/menu-items/12') {
          expect(request.method, 'POST');
          expect(request.headers['X-XSRF-TOKEN'], 'abc123');
          expect(request.headers['Authorization'], 'Bearer test-token');
          expect(request.body, contains('name="_method"'));
          expect(request.body, contains('PUT'));
          expect(request.body, contains('weight'));
          expect(request.body, contains('24'));
          return http.Response(
            '',
            303,
            headers: {'location': 'https://example.test/admin/menu-items'},
          );
        }
        return http.Response('Not found', 404);
      }),
    );

    final stored = await api.syncAdminMenuItemWeighing(
      session,
      id: 12,
      body: body,
    );
    expect(stored, isTrue);
    expect(requests.map((r) => r.url.path), [
      '/api/v1/admin/menu/items/12',
      '/api/v1/admin/menu/items/12',
      '/sanctum/csrf-cookie',
      '/admin/menu-items/12',
    ]);
  });

  test('web route 422 validation error surfaces cleanly', () async {
    final api = PosApi(
      client: MockClient((request) async {
        if (request.url.path == '/api/v1/admin/menu/items/12') {
          return http.Response('{"message":"Not found"}', 404);
        }
        if (request.url.path == '/sanctum/csrf-cookie') {
          return http.Response(
            '',
            204,
            headers: {'set-cookie': 'XSRF-TOKEN=abc123; Path=/'},
          );
        }
        if (request.url.path == '/admin/menu-items/12') {
          return http.Response(
            jsonEncode({'message': 'The plu code has already been taken.'}),
            422,
          );
        }
        return http.Response('Not found', 404);
      }),
    );

    expect(
      () => api.syncAdminMenuItemWeighing(session, id: 12, body: body),
      throwsA(
        isA<PosApiException>().having(
          (error) => error.message,
          'message',
          contains('plu code'),
        ),
      ),
    );
  });

  test('PLU validation errors from the admin menu are shown', () async {
    final api = PosApi(
      client: MockClient((request) async {
        return http.Response(
          jsonEncode({
            'message': 'The plu code has already been taken.',
          }),
          422,
        );
      }),
    );

    expect(
      () => api.syncAdminMenuItemWeighing(session, id: 12, body: body),
      throwsA(
        isA<PosApiException>().having(
          (error) => error.message,
          'message',
          contains('plu code'),
        ),
      ),
    );
  });
}
