import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/media/library_query.dart';
import 'package:plezy/media/media_filter.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/audio_language_index.dart';
import 'package:plezy/services/library_query_translator.dart';

import '../test_helpers/backend_client_fixtures.dart';
import '../test_helpers/http_fixtures.dart';

Map<String, dynamic> _episode(String id, String seriesId, List<String?> languages, {String? seasonId}) => {
  'Id': id,
  'Type': 'Episode',
  'SeriesId': seriesId,
  'SeasonId': ?seasonId,
  'MediaStreams': [
    {'Type': 'Video', 'Language': 'jpn'},
    for (final language in languages) {'Type': 'Audio', 'Language': ?language},
  ],
};

Map<String, dynamic> _movie(String id, List<String?> languages) => {
  'Id': id,
  'Type': 'Movie',
  'MediaStreams': [
    for (final language in languages) {'Type': 'Audio', 'Language': ?language},
  ],
};

void main() {
  group('AudioLanguageIndex', () {
    test('normalizes ISO 639-2 codes and missing languages', () {
      expect(AudioLanguageIndex.normalizeLanguage('ger'), 'de');
      expect(AudioLanguageIndex.normalizeLanguage('deu'), 'de');
      expect(AudioLanguageIndex.normalizeLanguage('DE'), 'de');
      expect(AudioLanguageIndex.normalizeLanguage('jpn'), 'ja');
      expect(AudioLanguageIndex.normalizeLanguage(null), 'und');
      expect(AudioLanguageIndex.normalizeLanguage(' '), 'und');
      expect(AudioLanguageIndex.normalizeLanguage('und'), 'und');
    });

    test('reads audio streams from MediaStreams or the first media source', () {
      final direct = AudioLanguageIndex.leafFromDto(_episode('e1', 's1', ['ger', 'jpn'], seasonId: 'p1'))!;
      expect(direct.languages, {'de', 'ja'});
      expect(direct.seriesId, 's1');
      expect(direct.seasonId, 'p1');

      final viaSource = AudioLanguageIndex.leafFromDto({
        'Id': 'm1',
        'MediaSources': [
          {
            'MediaStreams': [
              {'Type': 'Audio', 'Language': 'eng'},
              {'Type': 'Subtitle', 'Language': 'ger'},
            ],
          },
        ],
      })!;
      expect(viaSource.languages, {'en'});

      expect(AudioLanguageIndex.leafFromDto({'Id': 'x'}), isNull);
    });

    test('a series matches when at least one episode has the language', () {
      final index = AudioLanguageIndex(
        builtAt: DateTime(2026),
        updatedAt: DateTime(2026),
        leaves: {
          'e1': AudioLanguageIndex.leafFromDto(_episode('e1', 's1', ['jpn'], seasonId: 'p1'))!,
          'e2': AudioLanguageIndex.leafFromDto(_episode('e2', 's1', ['jpn', 'ger'], seasonId: 'p2'))!,
          'e3': AudioLanguageIndex.leafFromDto(_episode('e3', 's2', ['jpn']))!,
          'm1': AudioLanguageIndex.leafFromDto(_movie('m1', ['deu']))!,
        },
      );

      expect(index.idsWithAnyLanguage(['de']), {'e2', 'p2', 's1', 'm1'});
      expect(index.languageCounts(), {'ja': 2, 'de': 2});

      final ordered = ['s2', 'm1', 's1', 'unknown'];
      expect(
        filterIdsByAudioLanguage(ordered, index, [
          (values: ['de'], negated: false),
        ]),
        ['m1', 's1'],
      );
      expect(
        filterIdsByAudioLanguage(ordered, index, [
          (values: ['ja'], negated: true),
        ]),
        ['m1', 'unknown'],
      );
      expect(
        filterIdsByAudioLanguage(ordered, index, [
          (values: ['de'], negated: false),
          (values: ['ja'], negated: false),
        ]),
        ['s1'],
      );
    });

    test('builds over every page and merges an incremental read over the base', () async {
      final requests = <({int startIndex, DateTime? since})>[];
      final full = await AudioLanguageIndex.build(({required startIndex, required limit, minDateLastSaved}) async {
        requests.add((startIndex: startIndex, since: minDateLastSaved));
        // The server caps every page at two rows; the reported total keeps
        // the read going.
        final all = [
          _movie('m1', ['jpn']),
          _movie('m2', ['ger']),
          _movie('m3', ['eng']),
        ];
        return (items: all.skip(startIndex).take(2).toList(), totalCount: all.length);
      }, now: () => DateTime(2026, 1, 1, 12));
      expect(requests.map((r) => r.startIndex), [0, 2]);
      expect(requests.every((r) => r.since == null), isTrue);
      expect(full.leaves.keys, unorderedEquals(['m1', 'm2', 'm3']));
      expect(full.builtAt, DateTime(2026, 1, 1, 12));

      requests.clear();
      final refreshed = await AudioLanguageIndex.build(
        ({required startIndex, required limit, minDateLastSaved}) async {
          requests.add((startIndex: startIndex, since: minDateLastSaved));
          return (
            items: [
              _movie('m1', ['jpn', 'ger']),
            ],
            totalCount: 1,
          );
        },
        base: full,
        now: () => DateTime(2026, 1, 1, 13),
      );
      expect(requests.single.since, DateTime(2026, 1, 1, 11, 58));
      expect(refreshed.leaves['m1']!.languages, {'ja', 'de'});
      expect(refreshed.leaves.keys, unorderedEquals(['m1', 'm2', 'm3']));
      expect(refreshed.builtAt, DateTime(2026, 1, 1, 12));
      expect(refreshed.updatedAt, DateTime(2026, 1, 1, 13));
    });

    test('round-trips through JSON', () {
      final index = AudioLanguageIndex(
        builtAt: DateTime(2026, 3, 4),
        updatedAt: DateTime(2026, 3, 5),
        leaves: {
          'e1': AudioLanguageIndex.leafFromDto(_episode('e1', 's1', ['ger'], seasonId: 'p1'))!,
        },
      );
      final decoded = AudioLanguageIndex.fromJson(index.toJson())!;
      expect(decoded.builtAt, index.builtAt);
      expect(decoded.updatedAt, index.updatedAt);
      expect(decoded.leaves['e1']!.languages, {'de'});
      expect(decoded.leaves['e1']!.seriesId, 's1');
      expect(decoded.leaves['e1']!.seasonId, 'p1');
      expect(AudioLanguageIndex.fromJson('not json'), isNull);
      expect(AudioLanguageIndex.fromJson('{"v": 0}'), isNull);
    });
  });

  test('the Jellyfin translator sends no parameter for an audio-language clause', () {
    const translator = JellyfinLibraryQueryTranslator(userId: 'u', parentId: 'lib', fields: '');
    final params = translator.toQueryParameters(
      const LibraryQuery(
        kind: MediaKind.show,
        filters: [
          LibraryFilter(field: MediaFilterField.audioLanguage, values: ['de']),
        ],
      ),
    );
    expect(params.keys.where((key) => key.toLowerCase().contains('language')), isEmpty);
    expect(params.containsKey('Filters'), isFalse);
  });

  group('JellyfinClient audio-language browsing', () {
    // Library: three series, sorted by the server as s3, s1, s2. Only s1 has
    // an episode with a German track.
    Future<http.Response> handler(http.Request request, List<Uri> seen) async {
      seen.add(request.url);
      final query = request.url.queryParameters;
      if (query['IncludeItemTypes'] == 'Movie,Episode') {
        return jsonResponse({
          'Items': [
            _episode('e1', 's1', ['jpn']),
            _episode('e2', 's1', ['jpn', 'ger']),
            _episode('e3', 's2', ['jpn']),
            _episode('e4', 's3', ['jpn', 'eng']),
          ],
          'TotalRecordCount': 4,
        });
      }
      if (query.containsKey('Ids')) {
        final ids = query['Ids']!.split(',');
        // Answer in a different order than asked to prove the client reorders.
        return jsonResponse({
          'Items': [
            for (final id in ids.reversed) {'Id': id, 'Type': 'Series', 'Name': 'Series $id'},
          ],
        });
      }
      if (query['IncludeItemTypes'] == 'Series') {
        return jsonResponse({
          'Items': [
            for (final id in ['s3', 's1', 's2']) {'Id': id, 'Type': 'Series', 'Name': 'Series $id'},
          ],
        });
      }
      return jsonResponse({'Items': <Object>[]});
    }

    test('lists the languages found in the library, app language first', () async {
      final seen = <Uri>[];
      final client = testEmbyClient(handler: (request) => handler(request, seen));
      addTearDown(client.close);

      final values = await client.fetchAudioLanguageFilterValues('lib-1');
      // Tests run with the English app locale, so English leads; the rest
      // follow by how many series carry them.
      expect(values.map((value) => value.key), ['en', 'ja', 'de']);
      expect(values[1].title, 'Japanese');

      final indexRequest = seen.firstWhere((uri) => uri.queryParameters['IncludeItemTypes'] == 'Movie,Episode');
      expect(indexRequest.queryParameters['Fields'], 'MediaStreams');
      expect(indexRequest.queryParameters['ParentId'], 'lib-1');
      expect(indexRequest.queryParameters['Recursive'], 'true');
    });

    test('returns only matching series in server order with the filtered total', () async {
      final seen = <Uri>[];
      final client = testEmbyClient(handler: (request) => handler(request, seen));
      addTearDown(client.close);

      final page = await client.fetchLibraryPagedContent(
        'lib-1',
        libraryKind: MediaKind.show,
        query: const LibraryQuery(
          limit: 50,
          filters: [
            LibraryFilter(field: MediaFilterField.audioLanguage, op: LibraryFilterOperator.isNot, values: ['de']),
          ],
        ),
      );
      expect(page.items.map((item) => item.id), ['s3', 's2']);
      expect(page.totalCount, 2);

      final idListRequest = seen.firstWhere(
        (uri) => uri.queryParameters['IncludeItemTypes'] == 'Series' && !uri.queryParameters.containsKey('Ids'),
      );
      expect(idListRequest.queryParameters.containsKey('Limit'), isFalse);
      expect(idListRequest.queryParameters['EnableImages'], 'false');

      final german = await client.fetchLibraryPagedContent(
        'lib-1',
        libraryKind: MediaKind.show,
        query: const LibraryQuery(
          limit: 50,
          filters: [
            LibraryFilter(field: MediaFilterField.audioLanguage, values: ['de']),
          ],
        ),
      );
      expect(german.items.map((item) => item.id), ['s1']);
      expect(german.totalCount, 1);

      // The index was read once and reused for the second query.
      expect(seen.where((uri) => uri.queryParameters['IncludeItemTypes'] == 'Movie,Episode'), hasLength(1));
    });
  });
}
