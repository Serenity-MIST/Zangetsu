import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Writable app-private directory for durable-ish files (logs, staged fonts,
/// extension payloads, …).
///
/// On Windows this is the Application Support directory.
Future<Directory> getWritableAppDirectory() => getApplicationSupportDirectory();

/// A named subdirectory under [getWritableAppDirectory], created if missing.
Future<Directory> writableAppSubdir(String name) async {
  final root = await getWritableAppDirectory();
  final dir = Directory('${root.path}/$name');
  if (!dir.existsSync()) dir.createSync(recursive: true);
  return dir;
}
