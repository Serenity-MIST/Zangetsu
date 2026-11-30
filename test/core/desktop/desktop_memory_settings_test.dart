import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/cloudstream_runtime.dart';
import 'package:watch_app/core/desktop/desktop_image_cache.dart';
import 'package:watch_app/core/desktop/desktop_memory.dart';
import 'package:watch_app/core/desktop/extension_runtime.dart';

void main() {
  tearDown(() => DesktopMemory.systemMemoryMb = 0);

  test('low-memory flag needs a known size of 8 GB or less', () {
    DesktopMemory.systemMemoryMb = 0;
    expect(DesktopMemory.isLowMemory, isFalse);
    DesktopMemory.systemMemoryMb = 8192;
    expect(DesktopMemory.isLowMemory, isTrue);
    DesktopMemory.systemMemoryMb = 16384;
    expect(DesktopMemory.isLowMemory, isFalse);
  });

  test('CloudStream engine heap follows the PC memory with a floor and cap', () {
    // A quarter of the memory, at least 1 GB (big plugins such as StreamPlay
    // ran out of 512 MB) and at most 3 GB.
    expect(cloudStreamJvmArgs(4096), contains('-Xmx1024m'));
    expect(cloudStreamJvmArgs(2048), contains('-Xmx1024m'));
    expect(cloudStreamJvmArgs(8192), contains('-Xmx2048m'));
    expect(cloudStreamJvmArgs(12288), contains('-Xmx3072m'));
    expect(cloudStreamJvmArgs(16384), contains('-Xmx3072m'));
    expect(cloudStreamJvmArgs(65536), contains('-Xmx3072m'));
    // Unknown memory gets a middle value.
    expect(cloudStreamJvmArgs(0), contains('-Xmx1536m'));
    for (final mb in [0, 4096, 8192, 65536]) {
      final args = cloudStreamJvmArgs(mb);
      expect(args.where((a) => a.startsWith('-Xmx')), hasLength(1));
      expect(args, isNot(contains('-Xmx512m')), reason: '$mb MB');
      // The heap still starts small and shrinks back after use.
      expect(args, contains('-Xms32m'));
      expect(args, contains('-XX:+UseSerialGC'));
      expect(args, contains('-XX:MaxHeapFreeRatio=30'));
    }
  });

  test('Aniyomi / Mihon engine heap follows the PC memory too', () {
    expect(extensionEngineJvmArgs(4096), contains('-Xmx512m'));
    expect(extensionEngineJvmArgs(8192), contains('-Xmx1024m'));
    expect(extensionEngineJvmArgs(16384), contains('-Xmx1536m'));
    expect(extensionEngineJvmArgs(65536), contains('-Xmx1536m'));
    expect(extensionEngineJvmArgs(0), contains('-Xmx768m'));
    for (final mb in [0, 8192]) {
      final args = extensionEngineJvmArgs(mb);
      expect(args, contains('-Xms64m'));
      expect(args, contains('-XX:+UseSerialGC'));
      expect(args, contains('-XX:+ExitOnOutOfMemoryError'));
    }
  });

  test('a CloudStream engine that runs out of heap exits so it restarts', () {
    for (final mb in [0, 8192, 32768]) {
      expect(
        cloudStreamJvmArgs(mb),
        contains('-XX:+ExitOnOutOfMemoryError'),
        reason: '$mb MB',
      );
    }
  });

  test('the Home banner decode cap is lower on low-memory Windows PCs', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    DesktopMemory.systemMemoryMb = 8192;
    expect(desktopBannerDecodeWidth(), 2560);
    DesktopMemory.systemMemoryMb = 0;
    expect(desktopBannerDecodeWidth(), 2560);
    DesktopMemory.systemMemoryMb = 32768;
    expect(desktopBannerDecodeWidth(), 3840);
    // Other platforms never change.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    DesktopMemory.systemMemoryMb = 8192;
    expect(desktopBannerDecodeWidth(), 3840);
  });
}
