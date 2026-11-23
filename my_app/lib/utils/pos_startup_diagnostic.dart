import 'package:flutter/services.dart';

import '../config/pos_app_info.dart';
import '../services/pos_api.dart';

/// A screenshot-safe reference: never includes API bodies, tokens, or paths.
String posStartupDiagnostic(String stage, Object error) {
  final lines = <String>[
    'SELFX POS ${PosAppInfo.version} (${PosAppInfo.buildNumber})',
    'Startup stage: $stage',
    'Error type: ${error.runtimeType}',
  ];
  if (error is PlatformException) {
    // Native plugin codes are identifiers; do not expose message/details,
    // which may contain local paths or credential-store contents.
    final code = error.code.replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
    lines.add('Plugin code: ${code.substring(0, code.length.clamp(0, 80))}');
  }
  if (error is PosApiException && error.statusCode != null) {
    lines.add('HTTP status: ${error.statusCode}');
  }
  return lines.join('\n');
}
