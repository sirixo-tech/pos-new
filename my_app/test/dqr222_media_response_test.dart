import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/services/customer_display/dqr222_customer_display_service_io.dart';
import 'package:my_app/services/customer_display/dqr222_media_protocol.dart';

void main() {
  test(
    'startrotation ignores missing slide log when firmware acknowledges rotation',
    () {
      const firmwareOutput = '''
New timer set to
5
 seconds.
exit
Failed to open file: /images/1.jpeg
Command received. Starting rotation mode...
Failed to open file: /images/1.jpeg
''';
      expect(
        () => validateDqr222ResponseForTest(
          dqr222StartAdvertisementCommands,
          firmwareOutput,
        ),
        returnsNormally,
      );
    },
  );

  test('startrotation still throws on genuine firmware errors', () {
    expect(
      () => validateDqr222ResponseForTest(
        dqr222StartAdvertisementCommands,
        'Error: invalid timer value',
      ),
      throwsStateError,
    );
  });

  test('non-rotation commands still reject Failed to open file', () {
    expect(
      () => validateDqr222ResponseForTest(
        const ['delete**images**1.jpeg'],
        'Failed to open file: /images/1.jpeg',
      ),
      throwsStateError,
    );
  });
}
