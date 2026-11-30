// How extension install errors are worded: an engine that is running but
// could not build a source from the extension must not read as "Extension
// engine not running".

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/provider/extension_install_failure.dart';

void main() {
  /// Reason shown for a platform error with [code] and [message].
  String reasonFor(String code, String message) => ExtensionInstallFailure.from(
    PlatformException(code: code, message: message),
  ).reason;

  test('no compatible source is "could not be loaded", not engine down', () {
    const message =
        'Extension could not create a compatible mihon source. Check '
        'extension-engine.log.';
    final failure = ExtensionInstallFailure.from(
      PlatformException(code: 'EXTENSION', message: message),
    );
    expect(failure.reason, 'The extension could not be loaded');
    expect(failure.details, contains(message));
    expect(
      reasonFor(
        'EXTENSION',
        'Extension could not create a compatible aniyomi '
            'source. Check extension-engine.log.',
      ),
      'The extension could not be loaded',
    );
  });

  test('a mention of the engine log alone is not engine down', () {
    expect(
      reasonFor('EXTENSION', 'Something failed. Check extension-engine.log.'),
      'The extension could not be loaded',
    );
  });

  test('real engine-down errors still say the engine is not running', () {
    expect(
      reasonFor(
        'DESKTOP_RUNTIME',
        'The extension engine did not start. Check extension-engine.log.',
      ),
      'Extension engine not running',
    );
    expect(
      reasonFor(
        'DESKTOP_RUNTIME',
        'The Windows extension engine is missing. Extract the complete app '
            'folder.',
      ),
      'Extension engine not running',
    );
    expect(
      reasonFor('DESKTOP_RUNTIME', 'Extension engine HTTP 500'),
      'Extension engine not running',
    );
    expect(
      reasonFor('EXTENSION', 'Extension engine not running'),
      'Extension engine not running',
    );
    expect(
      reasonFor('EXTENSION', 'The extension engine did not start'),
      'Extension engine not running',
    );
    expect(
      ExtensionInstallFailure.from(MissingPluginException()).reason,
      'Extension engine not running',
    );
  });

  test('other platform reasons are unchanged', () {
    expect(
      reasonFor('LOAD', 'lib version 16 too new'),
      'Extension needs a newer app version',
    );
    expect(
      reasonFor('SOURCE_TIMEOUT', 'Source timed out'),
      'The extension engine took too long to load it',
    );
  });
}
