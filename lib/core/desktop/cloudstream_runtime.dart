import 'cloudstream_settings.dart';
import 'cloudstream_browser.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cs3_engine/cs3_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive/hive.dart';
import 'package:path/path.dart' as p;
import '../hive/safe_box.dart';
import '../logging/app_logger.dart';
import '../platform/app_paths.dart';
import 'cloudstream_catalog.dart';
import 'cloudstream_link_sessions.dart';
import '../provider/cf_clearance_store.dart';
import 'extension_runtime.dart';
import 'extension_load_failures.dart';
import 'desktop_storage.dart';
import 'desktop_flaresolverr.dart';
import 'desktop_cloudflare.dart';
import 'java_properties.dart';
import 'desktop_memory.dart';

/// Adapts the desktop CS3 protocol to Zangetsu's existing Android host contract.
/// Repository URLs are data; no repository-specific execution code is needed.
class DesktopCloudStream {
  DesktopCloudStream({
    this.engineFactory,
    this.dataDirectory,
    this.relocatePluginPath,
    CloudStreamCatalog? repositoryClient,
  }) : catalog = repositoryClient ?? CloudStreamCatalog();
  final Future<Cs3Engine> Function(String)? engineFactory;
  final Directory? dataDirectory;

  /// Injected only by isolated migration tests; production uses DesktopStorage.
  final String Function(String path)? relocatePluginPath;
  static final instance = DesktopCloudStream();
  final CloudStreamCatalog catalog;
  Box<dynamic>? _box;
  Future<Box<dynamic>>? _openingStore;
  Cs3Engine? _engine;
  Future<Cs3Engine>? _starting;
  Future<void> _mutation = Future.value();
  Future<dynamic> Function(MethodCall)? onEvent;

  /// Finished link answers for [call]'s `pollLinks`, used only with an older
  /// engine that sends no link events (the behaviour before live links).
  final _links = <String, Map<String, dynamic>>{};

  /// Live link sessions, filled from the engine's link events, so playback
  /// can start on the first link while the rest keep arriving (as on the
  /// phone). Used only when the running engine says it sends those events.
  final _linkSessions = CloudStreamLinkSessions();

  /// Whether the running engine sends link events (its hello said so).
  bool _linkEvents = false;

  /// Settings opened by the user may remain visible; unsolicited plugin UI
  /// from a background search is still closed without stealing focus.
  final Set<String> _settingsPlugins = {};

  /// Calls (and background link collections) still running, so an idle
  /// shutdown never stops the engine under one of them.
  int _inFlight = 0;

  /// When the engine was last used (a call finished, or it finished
  /// starting). Null before the first use.
  DateTime? _lastUsed;

  /// An idle shutdown still waiting for the old Java process to exit; a new
  /// start waits for it so two engines never share the data folder.
  Future<void>? _stopping;

  /// True while the next start may be a cold one: the first start of the
  /// app session, and the start after an idle shutdown (20+ minutes later
  /// the runtime files may have left the disk cache again). Only a restart
  /// right after a crash keeps the shorter [restartTimeout].
  bool _coldStartNext = true;

  /// True while the start in progress was begun by a quiet setup warm-up
  /// and no real call has joined it: its failure is then only logged, so
  /// opening the Sources page never raises the failure notice by itself.
  bool _quietStart = false;

  /// How long a cold engine start (see [_coldStartNext]) may take to answer.
  /// A cold Java start on a slow or busy PC (antivirus scanning the runtime,
  /// a disk still waking up) took over 20 seconds on a tester's PC, so a
  /// cold start gets a minute while the existing loading state shows.
  static const firstStartTimeout = Duration(seconds: 60);

  /// How long a restart right after a crash may take, as before: the
  /// runtime files are warm in the disk cache by then.
  static const restartTimeout = Duration(seconds: 20);

  /// The answer limit the next engine start will use.
  @visibleForTesting
  Duration get nextStartTimeout =>
      _coldStartNext ? firstStartTimeout : restartTimeout;

  /// True while a Java engine is running.
  bool get isRunning => _engine?.isRunning == true;

  /// True while a call, a background link collection or a start is running.
  bool get isBusy => _inFlight > 0 || _starting != null;

  /// When the engine was last used, or null before its first use.
  DateTime? get lastUsed => _lastUsed;

  /// Whether any CloudStream plugin is installed (reads the stored list
  /// without starting Java).
  Future<bool> hasInstalledPlugins() async {
    await _store();
    return _installed.isNotEmpty;
  }

  /// Starts the engine ahead of use (Home just appeared, the Sources page
  /// opened, a restore is about to install plugins), so the first search or
  /// install does not wait for Java. Joins a start already running.
  ///
  /// With [quiet] (a setup warm-up for a user with no CloudStream plugins
  /// yet) a failed start is only logged, not listed in the failure notice;
  /// the first real use still reports it as before.
  Future<void> warmUp({bool quiet = false}) => _track(() async {
    await _store();
    await _mutation;
    await _ready(quiet: quiet && _installed.isEmpty);
  });

  /// Stops the engine to free its memory when nothing used it for [idle]
  /// and nothing is running on it. The next call starts it again, reloading
  /// every installed plugin, exactly as after a crash. Returns true when it
  /// stopped the engine. Waits for installs and removals in progress.
  Future<bool> stopIfIdle(Duration idle, {DateTime? now}) => _serial(() async {
    final engine = _engine;
    if (engine == null || !engine.isRunning || isBusy) return false;
    final last = _lastUsed;
    if (last != null && (now ?? DateTime.now()).difference(last) < idle) {
      return false;
    }
    _engine = null;
    _links.clear();
    _linkSessions.clear();
    // The restart may be much later, with cold runtime files: give it the
    // long first-start limit again.
    _coldStartNext = true;
    final stopping = engine.dispose().catchError((Object _) {});
    _stopping = stopping;
    try {
      await stopping;
    } finally {
      if (identical(_stopping, stopping)) _stopping = null;
    }
    return true;
  });

  /// Runs [action] counted as engine use: an idle shutdown waits while it
  /// runs, and the idle clock restarts when it ends.
  Future<T> _track<T>(Future<T> Function() action) async {
    _inFlight++;
    try {
      return await action();
    } finally {
      _inFlight--;
      _lastUsed = DateTime.now();
    }
  }

  /// Opens installed-plugin metadata without starting the Java process.
  Future<Box<dynamic>> _store() => _openingStore ??= _openStore().catchError((
    Object error,
    StackTrace stack,
  ) {
    _openingStore = null;
    Error.throwWithStackTrace(error, stack);
  });

  /// Rebase once per host, never scanning the filesystem on every search.
  Future<Box<dynamic>> _openStore() async {
    final box = _box ??= await openBoxSafely<dynamic>('desktop_cs_plugins');
    // Plugin metadata predates standard AppData storage and stores absolute
    // paths. Rewrite only a known app-owned path whose migrated file exists;
    // this same record then drives startup, update, unload and uninstall.
    final relocate = relocatePluginPath ?? DesktopStorage.relocatedAppPath;
    for (final key in box.keys.toList()) {
      final raw = box.get(key);
      if (raw is! Map || raw['path'] is! String) continue;
      final oldPath = raw['path'] as String;
      final newPath = relocate(oldPath);
      if (newPath == oldPath || !await File(newPath).exists()) continue;
      await box.put(key, {...raw, 'path': newPath});
    }
    return box;
  }

  /// Uses the selected storage root, or an injected directory in engine tests.
  Future<Directory> _directory() async =>
      dataDirectory ?? await writableAppSubdir('cloudstream');

  /// Snapshots valid stored plugin records, tolerating unrelated Hive values.
  List<Map<String, dynamic>> get _installed => [
    for (final item in _box?.values ?? const [])
      if (item is Map) Map<String, dynamic>.from(item),
  ];

  /// Flattens plugin providers and attaches the plugin identity for dispatch.
  List<dynamic> _sources() => [
    for (final item in _installed)
      for (final provider in item['providers'] as List? ?? const [])
        if (provider is Map) {...provider, 'sourcePlugin': item['id']},
  ];

  /// Resolves a provider by plugin identity, keeping equal names in different
  /// repositories separate while accepting legacy unqualified host keys.
  ({Map<String, dynamic> entry, String name}) _providerEntry(String key) {
    final parts = key.split('\u0001');
    final name = parts.last;
    final matches = _installed.where(
      (item) =>
          (parts.length == 1 || item['id'] == parts.first) &&
          (item['providers'] as List).any(
            (provider) => provider['name'] == name,
          ),
    );
    if (matches.isEmpty)
      throw StateError('This CloudStream extension is not installed.');
    return (entry: matches.first, name: name);
  }

  /// Restarts the engine around a scoped properties edit so its cached Android
  /// preferences cannot overwrite the reset. Other providers' bytes are retained.
  Future<bool> _resetProvider(String key) async {
    final provider = _providerEntry(key);
    final active = _engine ?? await _starting;
    var url =
        '${(provider.entry['providers'] as List).firstWhere((item) => item['name'] == provider.name)['mainUrl'] ?? ''}';
    if (active?.isRunning == true) {
      try {
        final current = (await active!.providers()).whereType<Map>().firstWhere(
          (item) =>
              item['name'] == provider.name &&
              item['plugin'] ==
                  p.basenameWithoutExtension(provider.entry['path'] as String),
        );
        url = '${current['mainUrl'] ?? url}';
      } catch (_) {
        /* A broken provider can still have its own state reset. */
      }
      await active!.dispose();
    }
    _engine = null;
    _links.clear();
    _linkSessions.clear();
    var cleared = false;
    final file = File(
      p.join(
        (await _directory()).path,
        'shared_prefs',
        'rebuild_preference.properties',
      ),
    );
    if (await file.exists()) {
      final result = removeJavaPropertyNamespace(
        latin1.decode(await file.readAsBytes()),
        provider.name,
      );
      if (result.removed > 0) {
        final staged = File('${file.path}.reset.part');
        try {
          await staged.writeAsBytes(latin1.encode(result.text), flush: true);
          await staged.rename(file.path);
          cleared = true;
        } finally {
          if (await staged.exists()) await staged.delete();
        }
      }
    }
    final host = Uri.tryParse(url)?.host;
    if (host != null && host.isNotEmpty) {
      cleared =
          cleared ||
          CfClearanceStore().restore().containsKey(host) ||
          DesktopFlareSolverr.hasVerifiedUrl(url);
      CfClearanceStore().forget(host);
      DesktopFlareSolverr.forgetVerifiedUrl(url);
      // Injected runtimes have private test data and must never touch the real
      // app browser profile. The normal app also clears this site's WebView jar.
      if (dataDirectory == null) {
        cleared = await DesktopCloudflare.clearSiteCookies(url) || cleared;
      }
    }
    await _ready();
    return cleared;
  }

  /// Joins concurrent startup calls and reuses a running engine. A [quiet]
  /// caller starting the engine marks the start quiet; any other caller
  /// (starting or joining) makes it report failures as usual.
  Future<Cs3Engine> _ready({bool quiet = false}) async {
    if (_engine?.isRunning == true) return _engine!;
    if (_starting == null) {
      _quietStart = quiet;
    } else if (!quiet) {
      _quietStart = false;
    }
    return _starting ??= _startAfterStop().whenComplete(
      () => _starting = null,
    );
  }

  /// Lets an idle shutdown's old process exit first, then starts.
  Future<Cs3Engine> _startAfterStop() async {
    final stopping = _stopping;
    if (stopping != null) await stopping;
    return _start();
  }

  /// Ecosystem name used in the extension load-failure notice.
  // Brand name, so it is not translated.
  static const _noticeEcosystem = 'CloudStream';

  /// Records a plugin that could not be restored (log + startup notice).
  /// Only the production runtime reports; injected test runtimes stay quiet.
  void _reportRestoreFailure(String id, Object error) {
    if (engineFactory != null) return;
    _registerRetry();
    ExtensionLoadFailures.report(
      ExtensionLoadFailure(
        ecosystem: _noticeEcosystem,
        name: id,
        message: '$error',
      ),
    );
  }

  /// Registers the notice's Retry: start the engine if needed, then reload
  /// each plugin still listed as failed. Re-registering just replaces it.
  void _registerRetry() {
    ExtensionLoadFailures.registerRetry(_noticeEcosystem, () async {
      // Engine failure entry clears once the engine is up again.
      ExtensionLoadFailures.clear(_noticeEcosystem, name: 'CloudStream engine');
      final engine = await _ready();
      final failed = {
        for (final f in ExtensionLoadFailures.failures.value)
          if (f.ecosystem == _noticeEcosystem) f.name,
      };
      for (final item in _installed) {
        final id = '${item['id']}';
        if (!failed.contains(id)) continue;
        try {
          await engine.loadPlugin(
            item['path'] as String,
            url: item['url'] as String,
          );
          ExtensionLoadFailures.clear(_noticeEcosystem, name: id);
        } catch (error) {
          _reportRestoreFailure(id, error);
        }
      }
    });
  }

  /// Starts the bundled runtime and restores plugins; individual restore
  /// failures are logged without preventing other installed providers loading.
  Future<Cs3Engine> _start() async {
    await _store();
    final engine = engineFactory != null
        ? await engineFactory!((await _directory()).path)
        : await Cs3Engine.start(
            dataDir: (await _directory()).path,
            java: p.join(
              DesktopExtensionRuntime.engineDirectory,
              'runtime',
              'bin',
              'javaw.exe',
            ),
            jvmArgs: cloudStreamJvmArgs(await DesktopMemory.load()),
          );
    engine.events.listen((event) {
      // Link events go straight into their session (no awaiting, so they
      // keep the engine's order); everything else is handled as before.
      if (_linkSessions.handleEvent(event)) return;
      unawaited(_event(engine, event));
    });
    try {
      final hello = await engine.hello().timeout(nextStartTimeout);
      _coldStartNext = false;
      // An older engine jar has no link events: then links are loaded
      // exactly as before (wait for every link, then answer).
      _linkEvents = hello['linkEvents'] == true;
      if (Hive.isBoxOpen('cs_repos')) {
        final repos = Hive.box('cs_repos').get('repos') as List? ?? [];
        await engine.setRepositories([
          for (final repo in repos)
            if (repo is Map) Map<String, Object?>.from(repo),
        ]);
      }
      for (final item in _installed) {
        try {
          await engine.loadPlugin(
            item['path'] as String,
            url: item['url'] as String,
          );
          ExtensionLoadFailures.clear(_noticeEcosystem, name: '${item['id']}');
        } catch (error) {
          // Logged and listed in the startup notice (with Retry) instead of
          // only reaching debugPrint, so a missing plugin is explained.
          _reportRestoreFailure('${item['id']}', error);
        }
      }
      _engine = engine;
      _lastUsed = DateTime.now();
      return engine;
    } catch (error) {
      // The engine itself did not start: every CloudStream source is gone,
      // so list that in the startup notice too (production runtime only).
      // A quiet setup warm-up (no plugins installed, nothing waiting on it)
      // only logs: the first real use reports it as before.
      if (_quietStart) {
        AppLogger.instance.log(
          '[extensions] CloudStream engine warm-up failed: $error',
          level: 'W',
        );
      } else if (engineFactory == null) {
        _registerRetry();
        ExtensionLoadFailures.report(
          ExtensionLoadFailure(
            ecosystem: _noticeEcosystem,
            // Fixed id (cleared by name); translated on show.
            name: 'CloudStream engine',
            message: '$error',
          ),
        );
      }
      await engine.dispose();
      rethrow;
    }
  }

  /// Waits for installs/removals before terminating the runtime process.
  Future<void> dispose() async {
    await _mutation;
    await _engine?.dispose();
    _engine = null;
  }

  /// Bridges engine browser/repository events into Flutter. Background
  /// challenges are flagged for manual verification instead of opening tabs.
  Future<void> _event(Cs3Engine engine, Map<String, dynamic> event) async {
    try {
      if (event['event'] == 'repositoryAdded') {
        await onEvent?.call(MethodCall('onRepoAdded', event['url']));
      } else if (event['event'] == 'webRequest') {
        final rid = (event['rid'] as num).toInt();
        if (event['op'] == 'solve') {
          final url = event['url'] as String;
          final host = Uri.parse(url).host;
          final sources = _sources().where(
            (item) => Uri.tryParse('${item['mainUrl']}')?.host == host,
          );
          if (sources.isEmpty) {
            await onEvent?.call(
              MethodCall('onCfChallenge', {'host': host, 'url': url}),
            );
          } else {
            for (final source in sources) {
              await onEvent?.call(
                MethodCall('onCfChallenge', {
                  'host': host,
                  'url': url,
                  'sourceId':
                      '${source['sourcePlugin']}\u0001${source['name']}',
                }),
              );
            }
          }
          // Source matching runs many searches in the background. Flag the
          // challenge for the existing Verify action; never open surprise tabs.
          await engine.webReply(rid);
        } else if (event['op'] == 'fetch' || event['op'] == 'resolve') {
          await cloudStreamBrowserRequest(engine, event);
        } else {
          // End unsupported browser requests explicitly instead of leaving a
          // plugin awaiting an answer forever. The error remains visible.
          await engine.webAnswer(rid);
        }
      } else if (event['event'] == 'uiOpened' &&
          !_settingsPlugins.contains(event['plugin'])) {
        await engine.closeUi((event['session'] as num).toInt(), force: true);
      }
    } catch (error) {
      debugPrint('[cloudstream] Browser request failed: $error');
      if (event['rid'] is num) {
        await engine.webAnswer((event['rid'] as num).toInt());
      }
    }
  }

  /// Stable repository suffix that separates identically named plugins.
  /// This is an identity hash, not a cryptographic integrity check.
  static String repoTag(String url) {
    var hash = 0;
    for (final code in url.toLowerCase().codeUnits) {
      hash = (31 * hash + code) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  /// Serializes storage mutations while allowing work after a failed mutation.
  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _mutation.then((_) => action());
    _mutation = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  /// Stages and loads a CS3 archive before replacing the previous version.
  /// Failed downloads/loads leave the old installation intact.
  Future<List<dynamic>> _install(Map<String, dynamic> args) async {
    final engine = await _ready();
    final name = '${args['internalName']}';
    if (!RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(name)) {
      throw const FormatException('Invalid extension filename.');
    }
    final repo = '${args['repoUrl'] ?? ''}';
    final id = '$name@${args['version']}@${repoTag(repo)}';
    final previous = _installed
        .where(
          (item) => item['internalName'] == name && item['repoUrl'] == repo,
        )
        .toList();
    if (previous.any((item) => item['id'] == id)) return _sources();
    final directory = Directory(p.join((await _directory()).path, 'plugins'));
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, '$id.cs3'));
    final partial = File('${file.path}.part');
    try {
      await catalog.client.downloadUri(
        CloudStreamCatalog.httpUri('${args['url']}'),
        partial.path,
      );
      final bytes = await partial.open();
      final header = await bytes.read(4);
      await bytes.close();
      if (header.length < 4 || header[0] != 0x50 || header[1] != 0x4b) {
        throw const FormatException(
          'The extension download is not a CS3 archive.',
        );
      }
      await partial.rename(file.path);
      final loaded = await engine.loadPlugin(file.path, url: '${args['url']}');
      await _box!.put(id, {
        ...args,
        'id': id,
        'path': file.path,
        'providers': loaded['providers'] ?? [],
        'hasSettings': loaded['hasSettings'] == true,
      });
      for (final old in previous) {
        await engine.unloadPlugin(old['path'] as String);
        await _box!.delete(old['id']);
        final oldFile = File(old['path'] as String);
        if (await oldFile.exists()) await oldFile.delete();
      }
      return _sources();
    } catch (_) {
      if (!_box!.containsKey(id) && await file.exists()) await file.delete();
      rethrow;
    } finally {
      if (await partial.exists()) await partial.delete();
    }
  }

  /// Unloads matching plugins, removes their files/records and drops link cache.
  Future<void> _remove(bool Function(Map<String, dynamic>) matches) async {
    for (final item in _installed.where(matches)) {
      if (_engine?.isRunning == true)
        await _engine!.unloadPlugin(item['path'] as String);
      await _box!.delete(item['id']);
      final file = File(item['path'] as String);
      if (await file.exists()) await file.delete();
    }
    _links.clear();
    _linkSessions.clear();
  }

  /// Dispatches the existing Android host method names to the desktop engine.
  /// Browsing starts Java lazily; installs/removals share the mutation queue.
  /// Every call counts as use for the idle shutdown.
  Future<dynamic> call(String method, [dynamic arguments]) =>
      _track(() => _call(method, arguments));

  /// The dispatch behind [call].
  Future<dynamic> _call(String method, [dynamic arguments]) async {
    await _store();
    final args = arguments is Map
        ? Map<String, dynamic>.from(arguments)
        : <String, dynamic>{};
    switch (method) {
      case 'listSources':
        return _sources();
      case 'addRepo':
        return catalog.fetch('${args['url']}');
      case 'installPlugin':
      case 'updatePlugin':
        return _serial(() => _install(args));
      case 'resetPluginData':
        return _serial(() => _resetProvider('${args['name']}'));
      case 'uninstallPlugin':
        return _serial(() async {
          await _remove(
            (item) =>
                item['internalName'] == args['internalName'] &&
                item['repoUrl'] == args['repoUrl'],
          );
          return _sources();
        });
      case 'deleteRepo':
        return _serial(() async {
          await _remove((item) => (args['files'] as List).contains(item['id']));
          return _sources();
        });
      case 'checkRepoUpdates':
      case 'updateRepo':
        final repo = await catalog.fetch('${args['url']}');
        final updates = <Map<String, dynamic>>[];
        for (final plugin in repo['plugins'] as List) {
          for (final installed in _installed.where(
            (item) =>
                item['repoUrl'] == args['url'] &&
                item['internalName'] == plugin['internalName'],
          )) {
            if ((plugin['version'] as num) > (installed['version'] as num)) {
              updates.add({
                ...Map<String, dynamic>.from(plugin),
                'installedVersion': installed['version'],
                'onlineVersion': plugin['version'],
              });
            }
          }
        }
        if (method == 'checkRepoUpdates') return {'outdated': updates};
        for (final update in updates) {
          await _serial(() => _install({...update, 'repoUrl': args['url']}));
        }
        return {...repo, 'sources': _sources(), 'updated': updates.length};
      case 'cancelLinks':
        _links.remove('${args['name']}|${args['data']}');
        // Also stops a live session's engine call (newer engines only).
        _linkSessions.cancel('${args['name']}|${args['data']}');
        return null;
      case 'pollLinks':
        // A live session reports the links found so far and whether more
        // may come; otherwise the finished answer, as before.
        return _linkSessions.poll('${args['name']}|${args['data']}') ??
            _links['${args['name']}|${args['data']}'] ??
            {'sources': [], 'done': true};
    }
    // Installs and resets may replace the engine or its plugin files. Browsing
    // must wait for that mutation to finish before using the shared runtime.
    await _mutation;
    final engine = await _ready();
    await engine.setClearances([
      for (final entry in CfClearanceStore().restore().entries)
        {
          'site': entry.key,
          'userAgent': entry.value.ua,
          'browserOnly': DesktopFlareSolverr.hasVerifiedUrl(
            'https://${entry.key}',
          ),
          'cookies': {
            for (final cookie in entry.value.cookie.split(';'))
              if (cookie.contains('='))
                cookie.substring(0, cookie.indexOf('=')).trim(): cookie
                    .substring(cookie.indexOf('=') + 1)
                    .trim(),
          },
        },
    ]);
    final selected = _providerEntry('${args['apiName'] ?? args['name']}');
    final name = selected.name;
    final plugin = selected.entry['path'] as String;
    switch (method) {
      case 'hasPluginSettings':
        return selected.entry['hasSettings'] == true;
      case 'openPluginSettings':
        _settingsPlugins.add(plugin);
        try {
          await showCloudStreamSettings(engine, plugin);
        } finally {
          _settingsPlugins.remove(plugin);
        }
        return null;
      case 'liveMainUrl':
        // Plugins can change domains in their settings. Query the running API
        // rather than returning the installation-time metadata snapshot.
        final provider = (await engine.providers()).whereType<Map>().firstWhere(
          (item) =>
              item['name'] == name &&
              item['plugin'] == p.basenameWithoutExtension(plugin),
          orElse: () =>
              throw StateError('CloudStream provider $name is unavailable.'),
        );
        return provider['mainUrl'];
      case 'search':
      case 'searchStatus':
        final result = await engine.search(
          name,
          '${args['query']}',
          page: (args['page'] as int?) ?? 1,
          plugin: plugin,
        );
        return method == 'search' ? result['items'] : result;
      case 'load':
        return adaptCloudStreamDetail(
          await engine.load(name, '${args['url']}', plugin: plugin),
          '${args['category'] ?? 'sub'}',
        );
      case 'loadLinks':
        if (_linkEvents) {
          // Playback asks with fast: true and gets the first link(s) early;
          // the engine call keeps going and pollLinks reads what follows.
          // Downloads (fast: false) still get every link, as before.
          return _linkSessions.load(
            '${args['name']}|${args['data']}',
            fast: args['fast'] == true,
            // Tracked: the engine keeps collecting links after this call
            // returns, and an idle shutdown must not cut that off.
            call: (tag) => _track(
              () => engine.loadLinks(
                name,
                '${args['data']}',
                timeoutMs: 60000,
                plugin: plugin,
                tag: tag,
              ),
            ),
            cancel: engine.cancelLinks,
          );
        }
        final result = await engine.loadLinks(
          name,
          '${args['data']}',
          timeoutMs: 60000,
          plugin: plugin,
        );
        final mapped = adaptCloudStreamLinks(result);
        if ((mapped['sources'] as List).isEmpty && result['error'] != null)
          throw StateError('${result['error']}');
        if (_links.length >= 24) _links.remove(_links.keys.first);
        _links['${args['name']}|${args['data']}'] = mapped;
        return mapped;
      case 'getHome':
      case 'getMainPagePaged':
        // The engine selects a main-page request by its original name. Paging
        // every request merged unrelated rows and made "See all" repeat Home.
        final categoryData = '${args['data'] ?? ''}';
        final category = categoryData.isNotEmpty
            ? categoryData
            : '${args['name'] ?? ''}';
        final result = await engine.call('mainPage', {
          'provider': name,
          'plugin': plugin,
          'page': args['page'] ?? 1,
          if (method == 'getMainPagePaged') 'section': category,
        });
        final provider = (selected.entry['providers'] as List).firstWhere(
          (item) => item['name'] == name,
        );
        final categories = (provider['sections'] as List? ?? const []).toSet();
        final sections = [
          for (final section in result['sections'] as List? ?? const [])
            if (section is Map)
              {
                'title': section['name'],
                'items': section['items'] ?? [],
                if (categories.contains(section['name'])) ...{
                  'categoryName': section['name'],
                  'categoryData': section['name'],
                },
              },
        ];
        return method == 'getHome'
            ? jsonEncode(sections)
            : [for (final section in sections) ...section['items'] as List];
      default:
        throw UnsupportedError(
          'CloudStream operation $method is not available on Windows.',
        );
    }
  }
}

/// Converts CS3 details to the app's host payload, including movie data URLs
/// and the requested sub/dub episode list without discarding other metadata.
Map<String, dynamic> adaptCloudStreamDetail(
  Map<String, dynamic> result,
  String category,
) {
  final episodes = [
    for (final item in result['episodes'] as List? ?? const [])
      if (item is Map) Map<String, dynamic>.from(item),
  ];
  final sub = episodes.where((item) => item['dub'] != 'Dubbed').toList();
  final dub = episodes.where((item) => item['dub'] == 'Dubbed').toList();
  return {
    ...result,
    'syncData': result['syncIds'],
    'subCount': sub.length,
    'dubCount': dub.length,
    'episodes': episodes.isEmpty && result['dataUrl'] != null
        ? [
            {'name': result['name'], 'episode': 1, 'data': result['dataUrl']},
          ]
        : category == 'dub' && dub.isNotEmpty
        ? dub
        : sub.isNotEmpty
        ? sub
        : dub,
  };
}

/// Preserves stream/subtitle fields while adding the legacy HLS and DRM keys.
Map<String, dynamic> adaptCloudStreamLinks(Map<String, dynamic> result) => {
  'sources': [
    for (final link in result['links'] as List? ?? const [])
      if (link is Map)
        {
          ...link,
          'isM3u8': link['type'] == 'M3U8',
          if (link['drm'] is Map) 'drmKid': link['drm']['kid'],
          if (link['drm'] is Map) 'drmKey': link['drm']['key'],
        },
  ],
  'subtitles': result['subtitles'] ?? [],
  'done': true,
};

/// Largest heap the CloudStream engine may grow to, in megabytes, for a PC
/// with [systemMemoryMb] of installed memory (0 when unknown).
///
/// Big plugins need far more than small ones: StreamPlay registers hundreds
/// of extractors while it loads and ran out of a 512 MB heap ("Java heap
/// space", engine exit code 3). The limit is a quarter of the PC's memory
/// (Java's own default share), never below [cloudStreamMinHeapMb] so big
/// plugins always fit and never above [cloudStreamMaxHeapMb] so one engine
/// cannot take over a large PC. Unknown memory gets
/// [cloudStreamUnknownHeapMb]. This is only a ceiling: the heap starts small
/// and grows only as far as the loaded plugins really need (see
/// [cloudStreamJvmArgs]). Examples: 4 GB -> 1024, 8 GB -> 2048,
/// 16 GB and more -> 3072.
int cloudStreamHeapMb(int systemMemoryMb) {
  if (systemMemoryMb <= 0) return cloudStreamUnknownHeapMb;
  return (systemMemoryMb ~/ 4).clamp(cloudStreamMinHeapMb, cloudStreamMaxHeapMb);
}

/// Smallest CloudStream heap limit, in megabytes (see [cloudStreamHeapMb]).
const cloudStreamMinHeapMb = 1024;

/// Largest CloudStream heap limit, in megabytes (see [cloudStreamHeapMb]).
const cloudStreamMaxHeapMb = 3072;

/// CloudStream heap limit when the PC's memory could not be read.
const cloudStreamUnknownHeapMb = 1536;

/// Java options for the Windows CloudStream engine, chosen from the PC's
/// installed memory in megabytes (0 when unknown).
///
/// The heap limit comes from [cloudStreamHeapMb]. The simple serial
/// collector suits this one-request-at-a-time engine, and the free-ratio
/// options keep the heap close to what is really in use and let it shrink
/// back after a busy search, so a high limit does not mean high memory use.
///
/// If the heap still runs out, Java normally keeps a broken engine running.
/// ExitOnOutOfMemoryError makes it quit instead, so the next search or link
/// request starts a fresh engine rather than failing until the app restarts.
List<String> cloudStreamJvmArgs(int systemMemoryMb) {
  return [
    '-Xmx${cloudStreamHeapMb(systemMemoryMb)}m',
    '-Xms32m',
    '-XX:+UseSerialGC',
    '-XX:MinHeapFreeRatio=10',
    '-XX:MaxHeapFreeRatio=30',
    '-XX:ReservedCodeCacheSize=64m',
    '-XX:+ExitOnOutOfMemoryError',
  ];
}
