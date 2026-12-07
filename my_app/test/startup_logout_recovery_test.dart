import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:my_app/models/pos_models.dart';
import 'package:my_app/providers/pos_controller.dart';
import 'package:my_app/services/pos_api.dart';
import 'package:my_app/services/pos_storage.dart';

class _Storage extends PosStorage {
  bool cleared = false;

  @override
  Future<void> clearSession() async => cleared = true;
}

class _Api extends PosApi {
  final pendingLogout = Completer<void>();

  @override
  Future<void> logout(PosSession session) => pendingLogout.future;
}

class _BrokenSettings extends _Storage {
  @override
  Future<String?> getServerUrl() async =>
      throw PlatformException(code: 'path_error');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('startup reports the failing native settings step', () async {
    final controller = PosController(storage: _BrokenSettings());
    await controller.initialize();
    expect(controller.phase, PosAppPhase.error);
    expect(controller.startupDiagnostic, contains('server-settings'));
    expect(controller.startupDiagnostic, contains('path_error'));
    controller.dispose();
  });

  test('error screen can sign out while server logout never responds', () async {
    final storage = _Storage();
    final api = _Api();
    final controller = PosController(storage: storage, api: api)
      ..phase = PosAppPhase.error
      ..session = PosSession(
        serverUrl: 'https://example.test',
        token: 'test-token',
        restaurantId: 1,
        branchId: 1,
      );
    await controller.logout().timeout(const Duration(seconds: 1));
    expect(storage.cleared, isTrue);
    expect(controller.session, isNull);
    expect(controller.phase, PosAppPhase.login);
    api.pendingLogout.completeError(Exception('Server unavailable'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, PosAppPhase.login);
    controller.dispose();
  });
}
