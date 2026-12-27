import 'package:flutter/foundation.dart';
import 'package:localsend_app/util/update_checker.dart';
import 'package:test/test.dart';

void main() {
  group('isNewerVersion', () {
    test('detects newer semver tags with optional v prefix and build metadata', () {
      expect(isNewerVersion('v1.21.0', '1.20.0'), isTrue);
      expect(isNewerVersion('1.20.1', '1.20.0+68'), isTrue);
      expect(isNewerVersion('v2.0.0', '1.99.99'), isTrue);
      expect(isNewerVersion('1.20.10', '1.20.2'), isTrue);
      expect(isNewerVersion('V1.20.0.1', '1.20.0'), isTrue);
    });

    test('returns false for equal or older versions', () {
      expect(isNewerVersion('v1.20.0', '1.20.0'), isFalse);
      expect(isNewerVersion('1.20.0+99', '1.20.0+68'), isFalse);
      expect(isNewerVersion('v1.19.9', '1.20.0'), isFalse);
      expect(isNewerVersion('1.20', '1.20.0'), isFalse);
    });
  });

  group('selectPlatformAsset', () {
    const assets = [
      RmsendReleaseAsset(
        name: 'Rmsend-1.21.0-android-armeabi-v7a.apk',
        downloadUrl: 'https://example.com/v7a.apk',
        size: 1000,
      ),
      RmsendReleaseAsset(
        name: 'Rmsend-1.21.0-android-arm64.apk',
        downloadUrl: 'https://example.com/arm64.apk',
        size: 1200,
      ),
      RmsendReleaseAsset(
        name: 'Rmsend-1.21.0-windows-x64-portable.zip',
        downloadUrl: 'https://example.com/portable.zip',
        size: 2000,
      ),
      RmsendReleaseAsset(
        name: 'Rmsend-1.21.0-windows-x64-setup.exe',
        downloadUrl: 'https://example.com/setup.exe',
        size: 2200,
      ),
      RmsendReleaseAsset(
        name: 'rmsend-server-linux-x64',
        downloadUrl: 'https://example.com/server',
        size: 3000,
      ),
    ];

    test('prefers arm64 apk on Android', () {
      final selected = selectPlatformAsset(assets, platform: TargetPlatform.android);
      expect(selected?.name, 'Rmsend-1.21.0-android-arm64.apk');
    });

    test('prefers setup exe on Windows by default', () {
      final selected = selectPlatformAsset(assets, platform: TargetPlatform.windows);
      expect(selected?.name, 'Rmsend-1.21.0-windows-x64-setup.exe');
    });

    test('prefers portable zip on Windows in portable mode', () {
      final selected = selectPlatformAsset(assets, platform: TargetPlatform.windows, isPortable: true);
      expect(selected?.name, 'Rmsend-1.21.0-windows-x64-portable.zip');
    });

    test('does not pick server binary on Linux', () {
      final selected = selectPlatformAsset(assets, platform: TargetPlatform.linux);
      expect(selected, isNull);
    });
  });
}
