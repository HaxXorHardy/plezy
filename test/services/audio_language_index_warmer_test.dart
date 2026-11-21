import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/library_change_event.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_library.dart';
import 'package:plezy/services/audio_language_index_warmer.dart';
import 'package:plezy/services/jellyfin_client.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/http_fixtures.dart';

void main() {
  late List<Uri> indexRequests;
  late JellyfinClient client;
  late ValueNotifier<List<MediaLibrary>> libraries;
  late StreamController<LibraryChangeEvent> changes;
  late bool paused;

  MediaLibrary library(String id, MediaKind kind) =>
      MediaLibrary(id: id, backend: MediaBackend.emby, title: id, kind: kind, serverId: client.serverId);

  setUp(() {
    indexRequests = [];
    paused = false;
    client = testEmbyClient(
      handler: (http.Request request) async {
        if (request.url.queryParameters['IncludeItemTypes'] == 'Movie,Episode') {
          indexRequests.add(request.url);
          return jsonResponse({
            'Items': [
              {
                'Id': 'e1',
                'SeriesId': 's1',
                'MediaStreams': [
                  {'Type': 'Audio', 'Language': 'ger'},
                ],
              },
            ],
            'TotalRecordCount': 1,
          });
        }
        return jsonResponse({'Items': <Object>[]});
      },
    );
    libraries = ValueNotifier(const []);
    changes = StreamController<LibraryChangeEvent>.broadcast();
  });

  tearDown(() {
    client.close();
    libraries.dispose();
    changes.close();
  });

  AudioLanguageIndexWarmer warmer() => AudioLanguageIndexWarmer(
    librariesListenable: libraries,
    libraries: () => libraries.value,
    clientFor: (serverId) => serverId == client.serverId ? client : null,
    isPaused: () => paused,
    libraryChanges: changes.stream,
  );

  test('builds the index of every movie and show library after startup, not music', () {
    fakeAsync((async) {
      final subject = warmer();
      libraries.value = [library('anime', MediaKind.show), library('music', MediaKind.artist)];

      async.elapse(const Duration(seconds: 29));
      expect(indexRequests, isEmpty, reason: 'waits for the startup delay');

      async.elapse(const Duration(seconds: 2));
      expect(indexRequests.map((uri) => uri.queryParameters['ParentId']), ['anime']);
      expect(indexRequests.single.queryParameters.containsKey('MinDateLastSaved'), isFalse);

      // A filter opened afterwards is answered from the built index.
      unawaited(client.fetchAudioLanguageFilterValues('anime'));
      async.flushMicrotasks();
      expect(indexRequests, hasLength(1));

      // The periodic pass tops up with the rows saved since.
      async.elapse(const Duration(minutes: 10));
      expect(indexRequests, hasLength(2));
      expect(indexRequests.last.queryParameters.containsKey('MinDateLastSaved'), isTrue);

      subject.dispose();
    });
  });

  test('a server change event tops up the affected library shortly after', () {
    fakeAsync((async) {
      final subject = warmer();
      libraries.value = [library('anime', MediaKind.show), library('films', MediaKind.movie)];
      async.elapse(const Duration(seconds: 31));
      expect(indexRequests, hasLength(2));

      changes.add(LibraryChangeEvent(serverId: ServerId(client.serverId), libraryIds: {'anime'}, itemsAdded: true));
      async.elapse(const Duration(seconds: 61));
      expect(indexRequests, hasLength(3));
      expect(indexRequests.last.queryParameters['ParentId'], 'anime');
      expect(indexRequests.last.queryParameters.containsKey('MinDateLastSaved'), isTrue);

      subject.dispose();
    });
  });

  test('waits while playback runs and catches up on the next tick', () {
    fakeAsync((async) {
      paused = true;
      final subject = warmer();
      libraries.value = [library('anime', MediaKind.show)];
      async.elapse(const Duration(minutes: 5));
      expect(indexRequests, isEmpty);

      paused = false;
      async.elapse(const Duration(minutes: 5));
      expect(indexRequests, hasLength(1));

      subject.dispose();
    });
  });

  test('stops after dispose', () {
    fakeAsync((async) {
      final subject = warmer();
      libraries.value = [library('anime', MediaKind.show)];
      subject.dispose();
      async.elapse(const Duration(minutes: 30));
      expect(indexRequests, isEmpty);
    });
  });
}
