// Windows picture-in-picture state: DesktopWindow asks the runner (here a
// fake standing in for the native channel) to shrink / restore the window
// and its flag follows the runner's answers and events. Off Windows nothing
// is sent.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_native.dart';
import 'package:watch_app/core/desktop/desktop_window.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Runner calls the fake received, in order.
  late List<String> calls;
  // What the fake runner answers to 'enterMiniPlayer' (null: no answer).
  bool? enterAnswer;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    calls = [];
    enterAnswer = true;
    DesktopWindow.miniPlayer.value = false;
    DesktopWindow.debugPipInvoker = (method) async {
      calls.add(method);
      return switch (method) {
        'enterMiniPlayer' => enterAnswer,
        // The runner reports the state after leaving: off.
        'exitMiniPlayer' => false,
        _ => null,
      };
    };
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    DesktopWindow.debugPipInvoker = null;
    DesktopWindow.miniPlayer.value = false;
  });

  test('enter, then exit, asks the runner and follows its answer', () async {
    await DesktopWindow.enterPictureInPicture();
    expect(calls, ['enterMiniPlayer']);
    expect(DesktopWindow.pictureInPicture.value, isTrue);
    // The same notifier the title bar and profile lock already watch.
    expect(DesktopWindow.miniPlayer.value, isTrue);

    await DesktopWindow.exitPictureInPicture();
    expect(calls, ['enterMiniPlayer', 'exitMiniPlayer']);
    expect(DesktopWindow.pictureInPicture.value, isFalse);
  });

  test('toggle switches between the two states', () async {
    await DesktopWindow.togglePictureInPicture();
    expect(DesktopWindow.pictureInPicture.value, isTrue);
    await DesktopWindow.togglePictureInPicture();
    expect(DesktopWindow.pictureInPicture.value, isFalse);
    expect(calls, ['enterMiniPlayer', 'exitMiniPlayer']);
  });

  test('repeated enter / exit calls are not sent twice', () async {
    await DesktopWindow.exitPictureInPicture();
    expect(calls, isEmpty, reason: 'already off');
    await DesktopWindow.enterPictureInPicture();
    await DesktopWindow.enterPictureInPicture();
    expect(calls, ['enterMiniPlayer']);
  });

  test('a runner that refuses or does not answer leaves it off', () async {
    enterAnswer = false;
    await DesktopWindow.enterPictureInPicture();
    expect(DesktopWindow.pictureInPicture.value, isFalse);
    enterAnswer = null;
    await DesktopWindow.enterPictureInPicture();
    expect(DesktopWindow.pictureInPicture.value, isFalse);
  });

  test('the runner leaving picture-in-picture by itself is followed', () async {
    await DesktopWindow.enterPictureInPicture();
    await DesktopNative.debugHandleNativeCall(
      const MethodCall('miniPlayerChanged', false),
    );
    expect(DesktopWindow.pictureInPicture.value, isFalse);
  });

  test('Esc anywhere leaves picture-in-picture first', () async {
    await DesktopWindow.enterPictureInPicture();
    await DesktopWindow.handleEscape();
    expect(calls, ['enterMiniPlayer', 'exitMiniPlayer']);
    expect(DesktopWindow.pictureInPicture.value, isFalse);
  });

  test('phones and TVs never send anything', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await DesktopWindow.enterPictureInPicture();
    await DesktopWindow.togglePictureInPicture();
    expect(calls, isEmpty);
    expect(DesktopWindow.pictureInPicture.value, isFalse);
  });
}
