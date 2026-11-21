import 'dart:async';

import 'package:flutter/foundation.dart';

import '../media/library_change_event.dart';
import '../media/media_kind.dart';
import '../media/media_library.dart';
import '../media/media_server_client.dart';
import '../utils/app_logger.dart';
import '../utils/library_content_notifier.dart';
import 'jellyfin_client.dart';

/// Keeps the audio-language index of every Jellyfin/Emby movie and show
/// library current while the app runs, so the audio-language filter answers
/// at once instead of reading the whole library when it is first opened.
///
/// Passes run one library at a time:
/// - [startupDelay] after the libraries first load, so the index reads do not
///   compete with the home screen's own requests;
/// - every [refreshInterval] after that (a top-up of rows saved since the last
///   read, or a full read once the index is a week old);
/// - [changeDelay] after the server reports changed content in a library.
///
/// While [isPaused] holds (playback), a due pass waits for the next tick.
class AudioLanguageIndexWarmer {
  AudioLanguageIndexWarmer({
    required this._librariesListenable,
    required this._libraries,
    required this._clientFor,
    bool Function()? isPaused,
    Stream<LibraryChangeEvent>? libraryChanges,
    this.startupDelay = const Duration(seconds: 30),
    this.refreshInterval = const Duration(minutes: 10),
    this.changeDelay = const Duration(minutes: 1),
  }) : _isPaused = isPaused ?? _never {
    _librariesListenable.addListener(_onLibrariesChanged);
    _changeSubscription = (libraryChanges ?? LibraryContentNotifier().stream).listen(_onLibraryChanged);
    _periodic = Timer.periodic(refreshInterval, (_) => _scheduleAll(Duration.zero));
    _onLibrariesChanged();
  }

  static bool _never() => false;

  /// Notifies when the library list changes (the profile's `LibrariesProvider`).
  final Listenable _librariesListenable;
  final List<MediaLibrary> Function() _libraries;
  final MediaServerClient? Function(String serverId) _clientFor;
  final bool Function() _isPaused;
  final Duration startupDelay;
  final Duration refreshInterval;
  final Duration changeDelay;

  StreamSubscription<LibraryChangeEvent>? _changeSubscription;
  Timer? _periodic;
  Timer? _pending;
  bool _startedOnce = false;
  bool _running = false;
  bool _disposed = false;

  /// Libraries the next pass reads, by global key, with how old their last
  /// read may be before it is topped up.
  final Map<String, Duration> _due = {};

  /// A periodic pass tops up anything read before the previous tick; half the
  /// interval leaves room for a read that finished just before it.
  Duration get _periodicRefreshAfter => refreshInterval ~/ 2;

  /// Libraries the index applies to: MediaBrowser libraries that hold movies
  /// or episodes.
  static bool isIndexable(MediaLibrary library) =>
      library.backend.usesMediaBrowserApi &&
      library.serverId != null &&
      !library.kind.isMusic &&
      library.kind != MediaKind.photo;

  List<MediaLibrary> get _indexable => _libraries().where(isIndexable).toList();

  void _onLibrariesChanged() {
    if (_disposed || _indexable.isEmpty) return;
    if (!_startedOnce) {
      _startedOnce = true;
      _scheduleAll(startupDelay);
      return;
    }
    // A library that appeared later (a server that came online late) is read
    // on the next pass; ones already indexed only top up there.
    _scheduleAll(changeDelay);
  }

  void _onLibraryChanged(LibraryChangeEvent event) {
    if (_disposed || !event.hasChanges) return;
    final affected = _indexable.where(
      (library) =>
          library.serverId == event.serverId.value &&
          (event.targetsWholeServer || event.libraryIds.contains(library.id)),
    );
    if (affected.isEmpty) return;
    // The server just reported new or changed rows, so top up regardless of
    // when the index was last read.
    for (final library in affected) {
      _due[library.globalKey] = Duration.zero;
    }
    _schedule(changeDelay);
  }

  void _scheduleAll(Duration delay) {
    if (_disposed) return;
    for (final library in _indexable) {
      _due.putIfAbsent(library.globalKey, () => _periodicRefreshAfter);
    }
    _schedule(delay);
  }

  void _schedule(Duration delay) {
    if (_due.isEmpty) return;
    // Keep an earlier pending pass; a later request is covered by it.
    if (_pending?.isActive ?? false) return;
    _pending = Timer(delay, () => unawaited(_runPass()));
  }

  Future<void> _runPass() async {
    if (_disposed || _running) return;
    if (_isPaused()) return; // The periodic tick retries; [_due] is kept.
    _running = true;
    try {
      while (_due.isNotEmpty && !_disposed && !_isPaused()) {
        final MapEntry(:key, value: refreshAfter) = _due.entries.first;
        _due.remove(key);
        final library = _indexable.where((library) => library.globalKey == key).firstOrNull;
        if (library == null) continue;
        final client = _clientFor(library.serverId!);
        if (client is! JellyfinClient || client.isOfflineMode) continue;
        try {
          await client.warmAudioLanguageIndex(library.id, refreshAfter: refreshAfter);
        } catch (e, st) {
          appLogger.w('Background audio language index failed for ${library.title}', error: e, stackTrace: st);
        }
      }
    } finally {
      _running = false;
    }
  }

  void dispose() {
    _disposed = true;
    _librariesListenable.removeListener(_onLibrariesChanged);
    unawaited(_changeSubscription?.cancel());
    _changeSubscription = null;
    _periodic?.cancel();
    _pending?.cancel();
    _due.clear();
  }
}
