import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/services/windows_preferences_recovery.dart';

void main() {
  late Directory directory;
  late File settings;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('pos-prefs-recovery-');
    settings = File('${directory.path}/shared_preferences.json');
  });
  tearDown(() async => directory.delete(recursive: true));

  test('truncated JSON is backed up and becomes readable on next startup', () async {
    final bytes = utf8.encode('{"flutter.pos_server_url":"https://example.test",');
    await settings.writeAsBytes(bytes);
    final orderDb = File('${directory.path}/orders.sqlite');
    await orderDb.writeAsBytes([1, 2, 3, 4]);
    final backup = await WindowsPreferencesRecovery.repairFile(settings);
    expect(backup, isNotNull);
    expect(await backup!.readAsBytes(), bytes);
    expect(jsonDecode(await settings.readAsString()), isEmpty);
    expect(await orderDb.readAsBytes(), [1, 2, 3, 4]);
    expect(await WindowsPreferencesRecovery.repairFile(settings), isNull);
    expect(await backup.exists(), isTrue);
  });

  test('valid settings remain unchanged, including saved server and printer', () async {
    const contents = '{ "flutter.pos_server_url": "https://example.test", '
        '"flutter.printer": "COM3", "flutter.flag": true }';
    await settings.writeAsString(contents);
    expect(await WindowsPreferencesRecovery.repairFile(settings), isNull);
    expect(await settings.readAsString(), contents);
    expect(await directory.list().length, 1);
  });

  test('invalid UTF-8 is backed up byte for byte', () async {
    await settings.writeAsBytes([0xff, 0xfe, 0x00]);
    final backup = await WindowsPreferencesRecovery.repairFile(settings);
    expect(await backup!.readAsBytes(), [0xff, 0xfe, 0x00]);
    expect(jsonDecode(await settings.readAsString()), isEmpty);
  });

  test('missing or empty settings need no repair', () async {
    expect(await WindowsPreferencesRecovery.repairFile(settings), isNull);
    await settings.writeAsString('');
    expect(await WindowsPreferencesRecovery.repairFile(settings), isNull);
    expect(await settings.readAsString(), '');
  });
}
