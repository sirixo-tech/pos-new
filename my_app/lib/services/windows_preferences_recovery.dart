import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Runs before any SharedPreferences consumer is created. The Windows plugin
/// otherwise throws on malformed JSON for every read, including sign-out.
class WindowsPreferencesRecovery {
  static Future<void> initialize() async {
    if (kIsWeb || !Platform.isWindows) return;
    final directory = await getApplicationSupportDirectory();
    await repairFile(File('${directory.path}/shared_preferences.json'));
  }

  /// Keeps the original bytes for support/recovery; never clears order data or
  /// secure credentials. Valid settings are left byte-for-byte unchanged.
  @visibleForTesting
  static Future<File?> repairFile(File file) async {
    if (!await file.exists()) return null;
    var invalid = false;
    try {
      final contents = utf8.decode(await file.readAsBytes());
      if (contents.isEmpty) return null; // Accepted by the preferences plugin.
      invalid = jsonDecode(contents) is! Map<String, dynamic>;
    } on FormatException {
      invalid = true;
    }
    if (!invalid) return null;

    final suffix = DateTime.now().microsecondsSinceEpoch;
    final backup = File('${file.path}.corrupt-$suffix.bak');
    final replacement = File('${file.path}.recovery-$suffix.tmp');
    // A failed backup must abort recovery, rather than discard settings.
    await file.copy(backup.path);
    await replacement.writeAsString('{}', flush: true);
    await replacement.rename(file.path);
    return backup;
  }
}
