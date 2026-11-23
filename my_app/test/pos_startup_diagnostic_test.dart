import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/services/pos_api.dart';
import 'package:my_app/utils/pos_startup_diagnostic.dart';

void main() {
  test('native failures identify the stage without exposing stored secrets', () {
    final diagnostic = posStartupDiagnostic(
      'server-settings',
      PlatformException(
        code: 'path_error',
        message: 'C:/Users/private-name/session.json bearer secret-token',
        details: {'token': 'secret-token'},
      ),
    );
    expect(diagnostic, contains('Startup stage: server-settings'));
    expect(diagnostic, contains('Plugin code: path_error'));
    expect(diagnostic, isNot(contains('private-name')));
    expect(diagnostic, isNot(contains('secret-token')));
  });

  test('HTTP failures report status without exposing response contents', () {
    final diagnostic = posStartupDiagnostic(
      'session-restore',
      PosApiException('private response payload', statusCode: 403),
    );
    expect(diagnostic, contains('HTTP status: 403'));
    expect(diagnostic, isNot(contains('private response payload')));
  });
}
