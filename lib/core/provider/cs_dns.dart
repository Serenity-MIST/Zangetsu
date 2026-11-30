/// Opt-in in-app DNS-over-HTTPS for CloudStream (`.cs3`) sources. Only the
/// native Android CloudStream host could apply it; the Windows runtime has no
/// such switch, so [get] always reports [off] and [set] does nothing. The
/// labels stay so the settings row reads the same.
class CsDns {
  CsDns._();

  static const int off = 0;
  static const int cloudflare = 1;
  static const int google = 2;
  static const int adguard = 3;
  static const int quad9 = 4;

  /// Display labels, in menu order.
  static const Map<int, String> labels = {
    off: 'Off',
    cloudflare: 'Cloudflare',
    google: 'Google',
    adguard: 'AdGuard',
    quad9: 'Quad9',
  };

  static String labelFor(int choice) => labels[choice] ?? 'Off';

  /// The provider currently applied. Always [off] on Windows.
  static Future<int> get() async => off;

  /// Select a provider. A no-op on Windows (no native DNS switch).
  static Future<void> set(int choice) async {}
}
