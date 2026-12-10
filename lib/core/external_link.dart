import 'package:url_launcher/url_launcher.dart';

import 'log.dart';

/// Opens an external [uri] (`http` / `https` / `mailto`) with platform-safe fallback.
Future<bool> openExternalUri(Uri uri) async {
  try {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      return true;
    }
  } catch (e) {
    Log.warn('launchUrl externalApplication failed for $uri: $e');
  }
  try {
    return await launchUrl(uri, mode: LaunchMode.platformDefault);
  } catch (e) {
    Log.warn('launchUrl platformDefault failed for $uri: $e');
    return false;
  }
}
