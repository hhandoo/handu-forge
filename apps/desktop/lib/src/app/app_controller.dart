import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import 'document_saver.dart';
import 'layout_prefs.dart';
import 'notifications.dart';
import 'relocation_controller.dart';
import 'startup_trace.dart';

enum Workspace {
  home,
  explorer,
  modeler,
  prep,
  pipelines,
  scheduler,
  connections,
  sqlStudio,
  notebooks,
  sourceControl,
  warehouse,
  python,
  catalog,
  settings,
}

/// A message for the user: shown briefly as a snackbar and kept in the
/// Messages panel for the rest of the session.
class Notice {
  const Notice(this.message, {this.isError = false});

  final String message;
  final bool isError;
}

/// How far the start of the app is.
enum StartPhase {
  /// The native library is being loaded: the engine cannot be asked anything.
  loading,

  /// The engine starts and the settings are read.
  starting,
  ready,
  failed,
}

/// Thrown by a handler of [AppController.addBeforeProjectChange] when the
/// person chose to stay: the project then stays open as it is.
class ProjectChangeCancelled implements Exception {
  const ProjectChangeCancelled();
}

/// A file of the project that may be open and edited in a page.
class OpenDocument {
  const OpenDocument({required this.save, this.read, this.reload});

  /// Saves what is unsaved. Returns how the document is called, such as
  /// `the recipe "Orders"`, when that failed; null when nothing is unsaved.
  final Future<String?> Function() save;

  /// What the engine reads from the file of the open document; null when none
  /// is open. It is not the text of the page: the engine may order fields and
  /// spell numbers and defaults in another way.
  final Future<String?> Function()? read;

  /// Reads the document again after something else changed the project's
  /// files, and closes it when that is not possible. It stays as it is when
  /// [read] still gives what it gave before. Null for a document that notices
  /// by itself that its file was changed.
  final Future<void> Function(String? before)? reload;
}

/// Application-wide state: engine status, theme, workspace, project.
class AppController extends ChangeNotifier {
  AppController(this.engine, {this.trace});

  final Engine engine;
  final StartupTrace? trace;
  final StreamController<Notice> _notices = StreamController<Notice>.broadcast();
  final NotificationCentre notifications = NotificationCentre();

  StartPhase phase = StartPhase.loading;
  EngineStatus? status;

  /// Why the start failed; only in [StartPhase.failed].
  Object? startupError;

  /// The engine's folders after a failed start, when it could name them.
  StartupPathsDto? startupPaths;

  /// Null until the native library is loaded.
  String? version;

  /// What the start is doing now, for the splash.
  String startupStatus = _startingText;
  ThemeMode themeMode = ThemeMode.system;
  Workspace workspace = Workspace.home;
  ProjectSummary? project;
  List<RecentProjectDto> recentProjects = <RecentProjectDto>[];
  NetworkSettingsDto network = const NetworkSettingsDto(offlineMode: false, blockDatabaseConnections: false, updateChecksEnabled: true);

  /// Whether a project or settings change is running.
  bool get busy => _guarded > 0;
  int _guarded = 0;
  LayoutPrefs layout = const LayoutPrefs();

  /// The move of an earlier version's data, asked about before the engine
  /// opens any.
  late final RelocationController relocation = RelocationController(engine);

  /// Where the data is; null when that could not be read.
  StorageInfoDto? storage;

  /// Where new projects go.
  String get projectsDir => storage?.projectsDir ?? status?.defaultProjectsDir ?? '';

  /// The section the Settings page opens at next.
  String? settingsSection;

  Stream<Notice> get notices => _notices.stream;
  bool get ready => phase == StartPhase.ready;

  void notify(String message, {bool isError = false}) {
    if (_notices.isClosed) {
      return;
    }
    final notice = Notice(message, isError: isError);
    notifications.add(notice, read: layout.messagesOpen);
    _notices.add(notice);
  }

  // ---- start-up --------------------------------------------------------

  static const String _startingText = 'Starting…';
  static const String _lookingText = 'Looking for data of an earlier version…';
  static const Duration _progressInterval = Duration(milliseconds: 100);
  static const Duration _longStart = Duration(seconds: 10);

  bool _disposed = false;
  bool _starting = false;
  Timer? _progress;
  Future<String?> Function() _dataDir = _noDataDir;
  static Future<String?> _noDataDir() async => null;

  /// Loads the native library, starts the engine and reads the settings.
  /// Never throws: a failure is [startupError], and [retry] tries again.
  ///
  /// [findDataDir] is asked for the data folder where the engine cannot find
  /// it by itself; [dataDirOverride] wins over it.
  Future<void> start({String? dataDirOverride, Future<String?> Function()? findDataDir}) {
    _dataDir = dataDirOverride == null ? findDataDir ?? _noDataDir : () async => dataDirOverride;
    return _start();
  }

  /// Starts again after a failure; does nothing otherwise.
  Future<void> retry() async {
    if (phase == StartPhase.failed) {
      await _start();
    }
  }

  Future<void> _start() async {
    if (_starting) {
      return;
    }
    _starting = true;
    phase = StartPhase.loading;
    startupError = null;
    startupPaths = null;
    startupStatus = _startingText;
    notifyListeners();
    String? dataDir;
    var loaded = false;
    try {
      await engine.load();
      if (_disposed) {
        return;
      }
      loaded = true;
      trace?.mark('library_loaded');
      version = engine.appInfo().version;
      phase = StartPhase.starting;
      notifyListeners();
      dataDir = await _dataDir();
      if (_disposed) {
        return;
      }
      if (dataDir == null) {
        // A folder given from outside has nothing to move, and the engine
        // does not know yet that it was given.
        startupStatus = _lookingText;
        if (!await relocation.beforeOpening() || _disposed) {
          return;
        }
        startupStatus = _startingText;
        if (relocation.plan != null) {
          trace?.mark('move_answered');
        }
      }
      _progress = Timer.periodic(_progressInterval, (_) => _readProgress());
      final started = await engine.init(dataDirOverride: dataDir);
      if (_disposed) {
        return;
      }
      trace?.mark('engine_ready');
      await _readSettings();
      if (_disposed) {
        return;
      }
      trace?.mark('preferences_ready');
      status = started;
      phase = StartPhase.ready;
      if (started.migrationSummary.isNotEmpty) {
        notify('${started.migrationSummary}. A backup was kept at ${started.migrationBackup ?? 'the backups folder'}.');
      }
      _reportStorage();
    } on Object catch (e) {
      if (_disposed) {
        return;
      }
      final paths = loaded ? await _findPaths(dataDir) : null;
      if (_disposed) {
        return;
      }
      startupPaths = paths;
      startupError = e;
      phase = StartPhase.failed;
    } finally {
      _progress?.cancel();
      _progress = null;
      _starting = false;
    }
    notifyListeners();
  }

  /// The reads do not depend on each other. Nothing is kept unless all of
  /// them succeeded.
  Future<void> _readSettings() async {
    late String theme;
    late NetworkSettingsDto net;
    late List<RecentProjectDto> recent;
    late LayoutPrefs prefs;
    StorageInfoDto? folders;
    await Future.wait(<Future<void>>[
      () async {
        theme = await engine.themeMode();
      }(),
      () async {
        net = await engine.networkSettings();
      }(),
      () async {
        recent = await engine.recentProjects();
      }(),
      () async {
        prefs = await _loadLayout();
      }(),
      () async {
        folders = await _findStorage();
      }(),
    ]);
    themeMode = _parseTheme(theme);
    network = net;
    recentProjects = recent;
    layout = prefs;
    storage = folders;
    workspace = prefs.workspace;
  }

  /// Only shown, so a start does not fail for it.
  Future<StorageInfoDto?> _findStorage() async {
    try {
      return await engine.storageInfo();
    } on Object {
      return null;
    }
  }

  Future<StartupPathsDto?> _findPaths(String? dataDir) async {
    try {
      return await engine.startupPaths(dataDirOverride: dataDir);
    } on Object {
      return null; // The failure itself says more.
    }
  }

  void _readProgress() {
    final p = engine.startupProgress();
    final what = switch (p.stage) {
      'folders' || 'logging' || 'settings' => 'Starting the engine…',
      'metadata' => 'Opening your data…',
      _ => _startingText,
    };
    final text = p.elapsedMs < _longStart.inMilliseconds ? what : 'Still working: $what (${p.elapsedMs ~/ 1000} s)';
    if (text != startupStatus) {
      startupStatus = text;
      notifyListeners();
    }
  }

  static ThemeMode _parseTheme(String s) => switch (s) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  void setWorkspace(Workspace w) {
    if (workspace != w) {
      workspace = w;
      notifyListeners();
      if (LayoutPrefs.restorable.contains(w)) {
        unawaited(updateLayout(layout.copyWith(workspace: w)));
      }
    }
  }

  /// A layout that cannot be read is replaced by the defaults; it is never
  /// worth blocking startup for.
  Future<LayoutPrefs> _loadLayout() async {
    try {
      return LayoutPrefs.fromJson(await engine.uiLayout());
    } catch (_) {
      return const LayoutPrefs();
    }
  }

  /// Applies [next] immediately and persists it in the background.
  Future<void> updateLayout(LayoutPrefs next) async {
    if (next == layout) {
      return;
    }
    layout = next;
    notifyListeners();
    if (!ready) {
      return;
    }
    try {
      await engine.setUiLayout(next.toJson());
    } catch (e) {
      notify('Could not save the window layout: ${describeError(e)}', isError: true);
    }
  }

  void toggleNavCollapsed() => unawaited(updateLayout(layout.copyWith(navCollapsed: !layout.navCollapsed)));

  void toggleMessages() {
    final open = !layout.messagesOpen;
    if (open) {
      notifications.markAllRead();
    }
    unawaited(updateLayout(layout.copyWith(messagesOpen: open)));
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    notifyListeners();
    await _guard(() => engine.setThemeMode(mode.name));
  }

  Future<void> setNetwork(NetworkSettingsDto settings) async {
    final ok = await _guard(() => engine.setNetworkSettings(settings));
    if (ok) {
      network = settings;
      notifyListeners();
    }
  }

  Future<void> setOfflineMode(bool offline) => setNetwork(
    NetworkSettingsDto(
      offlineMode: offline,
      blockDatabaseConnections: network.blockDatabaseConnections,
      updateChecksEnabled: network.updateChecksEnabled,
    ),
  );

  void openSettings(String section) {
    settingsSection = section;
    setWorkspace(Workspace.settings);
  }

  // ---- folders ---------------------------------------------------------

  static const Duration _receiptInterval = Duration(seconds: 2);
  static const int _receiptReads = 30;
  Timer? _receipt;

  /// What the start has to say about the folders.
  void _reportStorage() {
    final s = storage;
    if (s == null) {
      return;
    }
    if (relocation.moved && s.relocation != null) {
      notify('Your data is now in ${s.relocation!.to}. The original is still in ${s.relocation!.from}.');
    }
    if (s.lastProblem != null && !s.usingOldFolder) {
      notify(asSentence(s.lastProblem!), isError: true);
    }
    // The engine looks at moved environments beside the start.
    var reads = 0;
    bool unfinished() {
      final r = storage?.relocation;
      return r != null && !r.seen && (r.unit == 'pending' || r.environments.any((RelocationItemDto e) => e.state == 'unchecked'));
    }

    if (unfinished()) {
      _receipt = Timer.periodic(_receiptInterval, (Timer t) async {
        if (++reads >= _receiptReads) {
          t.cancel();
        }
        await refreshStorage();
        if (!unfinished()) {
          t.cancel();
        }
      });
    }
  }

  /// Counts the reads and changes of [storage]: an answer that was overtaken
  /// by a later one is dropped.
  int _storageTurn = 0;

  /// Reads the folders again; keeps what is known when that fails.
  Future<void> refreshStorage() async {
    final turn = ++_storageTurn;
    final now = await _findStorage();
    if (now != null && !_disposed && turn == _storageTurn) {
      storage = now;
      notifyListeners();
    }
  }

  /// Chooses the folder for new projects; null goes back to the default one.
  Future<bool> setProjectsDir(String? dir) => _guard(() async {
    final now = await engine.setProjectsDir(dir);
    _storageTurn++;
    storage = now;
  });

  /// The person has read the notice about the move. The engine may first
  /// have to finish its checks after the move, so this holds up nothing else
  /// and does not make the app [busy].
  Future<bool> acknowledgeRelocation() async {
    try {
      await engine.acknowledgeRelocation();
    } catch (e) {
      notify(describeError(e), isError: true);
      return false;
    }
    await refreshStorage();
    return true;
  }

  /// Offers the move without a warning at the next start.
  Future<bool> retryRelocationAtNextStart() => _guard(() async {
    await engine.retryRelocationAtNextStart();
    await refreshStorage();
  });

  /// Deletes the unfinished copy of an earlier attempt. Returns the copies of
  /// projects that stay, or null when it failed.
  Future<List<String>?> relocationStartOver() async {
    List<String>? kept;
    await _guard(() async {
      kept = await engine.relocationStartOver();
      await refreshStorage();
    });
    return kept;
  }

  // ---- projects --------------------------------------------------------

  final List<Future<void> Function()> _beforeProjectChange = <Future<void> Function()>[];

  /// How often documents that are edited again and again are saved before a
  /// project change is called off.
  static const int _maxSaveRounds = 10;

  ProjectChange? _change;

  /// Whether the engine is closing, opening or copying a project. What is
  /// written now could land in either project, so nothing may be.
  bool get changingProject => _changing;
  bool _changing = false;

  /// Register work that must finish before the open project is closed,
  /// replaced or copied, such as saving unsaved edits into it. A handler
  /// throws [ProjectChangeCancelled] to keep the project as it is. One that
  /// flushes a [DocumentSaver] runs again when the document was edited since;
  /// any other must itself keep its work from changing.
  void addBeforeProjectChange(Future<void> Function() handler) => _beforeProjectChange.add(handler);

  void removeBeforeProjectChange(Future<void> Function() handler) => _beforeProjectChange.remove(handler);

  final List<OpenDocument> _documents = <OpenDocument>[];

  /// Register a page's document for [changeFiles] and [backupProject].
  void addDocument(OpenDocument document) => _documents.add(document);

  void removeDocument(OpenDocument document) => _documents.remove(document);

  /// Counts the times [changeFiles] ran: what was read from a file before may
  /// be old afterwards.
  int get filesVersion => _filesVersion;
  int _filesVersion = 0;

  /// Runs [op], which writes files of the open project, such as a pull. The
  /// open documents are saved first and read again afterwards; between that
  /// they cannot be edited ([changingProject]). A page that went on with the
  /// old text would write it over what [op] brought. Throws
  /// [ProjectChangeCancelled], after a notice, when one cannot be saved.
  Future<T> changeFiles<T>(Future<T> Function() op) async {
    final path = project?.path;
    while (_change != null) {
      await _change!.over;
    }
    if (project?.path != path) {
      throw Exception('Another project is open now, so nothing was done.');
    }
    final change = _change = ProjectChange();
    final documents = _documents.where((OpenDocument d) => d.reload != null).toList();
    Future<void> save(OpenDocument d) async {
      if (await d.save() case final String name) {
        notify('Nothing was done: $name is not saved, and its changes could be lost.', isError: true);
        throw const ProjectChangeCancelled();
      }
    }

    try {
      await commitFocusedField();
      await _flushProject(change, <Future<void> Function()>[
        for (final d in documents) () => save(d),
      ], refused: 'The project was not changed');
      change.hold();
      _changing = true;
      notifyListeners();
      final before = <OpenDocument, String?>{};
      for (final d in documents) {
        try {
          before[d] = await d.read?.call();
        } catch (_) {
          // It cannot be read, so it counts as changed.
        }
      }
      try {
        return await op();
      } finally {
        // Also after a failure: some files may be changed already.
        _filesVersion++;
        for (final d in documents) {
          try {
            await d.reload!(before[d]);
          } catch (e) {
            notify(describeError(e), isError: true);
          }
        }
      }
    } finally {
      _change = null;
      _changing = false;
      notifyListeners();
      change.end();
    }
  }

  /// Failures are reported by the handlers themselves; they never block
  /// the project change. Only [ProjectChangeCancelled] stops it, and edits
  /// that do not come to an end.
  Future<void> _flushProject(
    ProjectChange change,
    List<Future<void> Function()> before, {
    String refused = 'The project stays open',
  }) async {
    var handlers = List<Future<void> Function()>.of(before);
    for (var round = 0; round < _maxSaveRounds; round++) {
      for (final h in handlers) {
        try {
          await change.run(h);
        } on ProjectChangeCancelled {
          rethrow;
        } catch (e) {
          notify(describeError(e), isError: true);
        }
      }
      // One page could be edited while another was saving.
      await commitFocusedField();
      handlers = change.unsaved.toList();
      if (handlers.isEmpty) {
        return;
      }
    }
    notify('$refused: something in it is still being changed. Try again in a moment.', isError: true);
    throw const ProjectChangeCancelled();
  }

  /// Saves what is open, then lets [swap] change the engine's project; it
  /// returns the one that is open afterwards. One change runs at a time.
  Future<void> _changeProject(Future<ProjectSummary?> Function() swap) async {
    while (_change != null) {
      await _change!.over;
    }
    final change = _change = ProjectChange();
    try {
      await _flushProject(change, _beforeProjectChange);
      change.hold();
      _changing = true;
      notifyListeners();
      project = await swap();
    } finally {
      _change = null;
      _changing = false;
      // The documents of the old project close before anything is saved again.
      notifyListeners();
      change.end();
    }
  }

  Future<bool> createProject(String parentDir, String name) async {
    return _guard(() async {
      await _changeProject(() => engine.createProject(parentDir, name));
      notify('Created project "${project!.name}"');
      await _refreshRecent();
    });
  }

  Future<bool> openProject(String path) async {
    return _guard(() async {
      await _changeProject(() => engine.openProject(path));
      if (project!.migrationNote.isNotEmpty) {
        notify(project!.migrationNote);
      }
      await _refreshRecent();
    });
  }

  Future<void> closeProject() async {
    await _guard(
      () => _changeProject(() async {
        await engine.closeProject();
        return null;
      }),
    );
  }

  Future<void> renameProject(String name) async {
    await _guard(() async {
      final path = project?.path;
      while (_change != null) {
        await _change!.over;
      }
      if (project?.path != path) {
        throw Exception('Another project is open now, so it was not renamed.');
      }
      project = await engine.renameProject(name);
      await _refreshRecent();
    });
  }

  Future<void> forgetRecent(String path) async {
    await _guard(() async {
      await engine.forgetRecentProject(path);
      await _refreshRecent();
    });
  }

  Future<List<String>?> checkIntegrity() async {
    List<String>? issues;
    await _guard(() async => issues = await engine.checkProjectIntegrity());
    return issues;
  }

  /// Copies the project with what is open in it. A document that cannot be
  /// saved does not stop the copy, but the notice names it.
  Future<void> backupProject() async {
    await _guard(() async {
      await commitFocusedField();
      final unsaved = <String>[
        for (final d in List<OpenDocument>.of(_documents))
          if (await d.save() case final String name) name,
      ];
      final path = await engine.backupProject();
      if (unsaved.isEmpty) {
        notify('Backup saved to $path');
      } else {
        notify('Backup saved to $path without the latest changes to ${unsaved.join(' and ')}, which could not be saved.', isError: true);
      }
    });
  }

  Future<void> saveProjectAs(String dest) async {
    await _guard(() async {
      await _changeProject(() => engine.saveProjectAs(dest));
      notify('Project saved as ${project!.path}');
      await _refreshRecent();
    });
  }

  Future<void> _refreshRecent() async {
    recentProjects = await engine.recentProjects();
  }

  /// Runs [action], reporting failures as notices. Returns success.
  Future<bool> _guard(Future<void> Function() action) async {
    _guarded++;
    notifyListeners();
    try {
      await action();
      return true;
    } on ProjectChangeCancelled {
      return false;
    } catch (e) {
      notify(describeError(e), isError: true);
      return false;
    } finally {
      _guarded--;
      notifyListeners();
    }
  }

  /// Work that is still running when the app goes away has nobody to tell.
  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _progress?.cancel();
    _receipt?.cancel();
    relocation.dispose();
    _notices.close();
    notifications.dispose();
    super.dispose();
  }
}

/// An engine timestamp (RFC 3339, UTC) as local `yyyy-MM-dd HH:mm`; text
/// that is not a timestamp is returned as it is.
String describeTime(String stamp) {
  final t = DateTime.tryParse(stamp)?.toLocal();
  if (t == null) {
    return stamp;
  }
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// Turn bridge exceptions into readable text.
String describeError(Object e) {
  var s = e.toString();
  const prefixes = <String>['AnyhowException(', 'Exception: '];
  for (final p in prefixes) {
    if (s.startsWith(p)) {
      final inner = s.substring(p.length);
      s = inner.endsWith(')') && p.endsWith('(') ? inner.substring(0, inner.length - 1) : inner;
      break;
    }
  }
  // anyhow appends a captured stack trace when backtraces are enabled (the
  // bridge turns them on for panics); it is noise for the user.
  final trace = s.indexOf(RegExp(r'\n\s*Stack backtrace:'));
  return trace < 0 ? s : s.substring(0, trace).trimRight();
}
