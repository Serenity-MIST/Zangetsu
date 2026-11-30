import '../mihon/mihon_extension_service.dart';

/// Opens the platform verification flow for a protected extension request.
///
/// On Windows the solve runs through the shared extension runtime's visible
/// Cloudflare solver ([MihonExtensionService.solveCloudflare]).
class MangayomiCloudflare {
  /// Shows the verification flow for [url] and waits for it to finish.
  static Future<void> solve(String url) async {
    await MihonExtensionService.solveCloudflare(url);
  }
}
