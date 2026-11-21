import 'dart:convert';

import 'package:clock/clock.dart';

import '../utils/language_codes.dart';

/// One indexed movie or episode: the languages of its audio tracks plus the
/// season and series it belongs to, so a match rolls up to those rows.
class AudioLanguageLeaf {
  /// Normalized language codes, see [AudioLanguageIndex.normalizeLanguage].
  /// Empty when the item has no audio track at all.
  final Set<String> languages;
  final String? seriesId;
  final String? seasonId;

  const AudioLanguageLeaf({required this.languages, this.seriesId, this.seasonId});

  Map<String, dynamic> toJson() => {
    'l': languages.toList(),
    if (seriesId != null) 's': seriesId,
    if (seasonId != null) 'p': seasonId,
  };

  static AudioLanguageLeaf? fromJson(Object? json) {
    if (json is! Map) return null;
    final languages = json['l'];
    if (languages is! List) return null;
    return AudioLanguageLeaf(
      languages: languages.whereType<String>().toSet(),
      seriesId: json['s'] as String?,
      seasonId: json['p'] as String?,
    );
  }
}

DateTime _clockNow() => clock.now();

/// One page of `/Items` rows for [AudioLanguageIndex.build].
typedef AudioLanguagePage = ({List<Map<String, dynamic>> items, int? totalCount});

/// Fetches movies and episodes of a library, with their audio streams, in
/// pages. [minDateLastSaved] narrows the request to rows changed since then.
typedef AudioLanguagePageFetcher =
    Future<AudioLanguagePage> Function({required int startIndex, required int limit, DateTime? minDateLastSaved});

/// Audio track languages of every movie and episode in one Jellyfin/Emby
/// library.
///
/// Neither server can filter `/Items` by audio language, so the client reads
/// the streams once, keeps them in [leaves], and answers a filter by item id:
/// a movie or episode matches when one of its tracks has the language, and a
/// season or series matches when at least one of its episodes does.
class AudioLanguageIndex {
  static const _formatVersion = 1;

  /// Page size of the build requests. Rows carry their stream list, so this
  /// stays well below the browse grid's unbounded id queries.
  static const pageSize = 500;

  /// Slack subtracted from [updatedAt] for an incremental refresh, so a row
  /// saved while the previous refresh was running is not missed.
  static const _refreshOverlap = Duration(minutes: 2);

  /// When the last full read of the library started.
  final DateTime builtAt;

  /// When the last read, full or incremental, started.
  final DateTime updatedAt;

  /// Indexed movies and episodes by item id.
  final Map<String, AudioLanguageLeaf> leaves;

  AudioLanguageIndex({required this.builtAt, required this.updatedAt, required this.leaves});

  /// Normalize a stream's `Language` to an ISO 639-1 code (`ger`/`deu` → `de`).
  /// Codes without a two-letter form stay as given, lowercased (`mul`); a
  /// missing language becomes `und`.
  static String normalizeLanguage(Object? raw) {
    if (raw is! String) return 'und';
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return 'und';
    return LanguageCodes.getIso6391Code(trimmed) ?? trimmed;
  }

  /// Read the audio languages from an `/Items` row. Accepts the streams at the
  /// top level (`Fields=MediaStreams`) or inside the first media source
  /// (`Fields=MediaSources`). Returns null when the row carries neither, i.e.
  /// the server did not say anything about its streams.
  static AudioLanguageLeaf? leafFromDto(Map<String, dynamic> dto) {
    Object? streams = dto['MediaStreams'];
    if (streams is! List) {
      final sources = dto['MediaSources'];
      if (sources is List && sources.isNotEmpty && sources.first is Map) {
        streams = (sources.first as Map)['MediaStreams'];
      }
    }
    if (streams is! List) return null;
    final languages = <String>{};
    for (final stream in streams.whereType<Map>()) {
      if (stream['Type'] != 'Audio') continue;
      languages.add(normalizeLanguage(stream['Language']));
    }
    String? nonEmpty(Object? value) => value is String && value.isNotEmpty ? value : null;
    return AudioLanguageLeaf(
      languages: languages,
      seriesId: nonEmpty(dto['SeriesId']),
      seasonId: nonEmpty(dto['SeasonId']),
    );
  }

  /// Whether rows of a page carry stream information at all. A page of video
  /// rows where none does means the server ignored the requested field.
  static bool pageHasStreams(List<Map<String, dynamic>> items) =>
      items.isEmpty || items.any((item) => item['MediaStreams'] is List || item['MediaSources'] is List);

  /// Read the library through [fetch]. With [base], only rows saved since its
  /// last read are requested and merged over it; without, every row is read.
  static Future<AudioLanguageIndex> build(
    AudioLanguagePageFetcher fetch, {
    AudioLanguageIndex? base,
    DateTime Function() now = _clockNow,
  }) async {
    final startedAt = now();
    final since = base?.updatedAt.subtract(_refreshOverlap);
    final leaves = <String, AudioLanguageLeaf>{...?base?.leaves};
    var startIndex = 0;
    while (true) {
      final page = await fetch(startIndex: startIndex, limit: pageSize, minDateLastSaved: since);
      for (final item in page.items) {
        final id = item['Id'];
        if (id is! String || id.isEmpty) continue;
        final leaf = leafFromDto(item);
        if (leaf != null) leaves[id] = leaf;
      }
      startIndex += page.items.length;
      // Trust the server's total when it reports one: a server that caps
      // `Limit` below [pageSize] would otherwise end the read after page 1.
      final total = page.totalCount;
      if (page.items.isEmpty) break;
      if (total != null ? startIndex >= total : page.items.length < pageSize) break;
    }
    return AudioLanguageIndex(builtAt: base?.builtAt ?? startedAt, updatedAt: startedAt, leaves: leaves);
  }

  /// Ids of every movie, episode, season and series with an audio track in
  /// one of [languages].
  Set<String> idsWithAnyLanguage(Iterable<String> languages) {
    final wanted = languages.map(normalizeLanguage).toSet();
    final ids = <String>{};
    for (final MapEntry(key: id, value: leaf) in leaves.entries) {
      if (!leaf.languages.any(wanted.contains)) continue;
      ids.add(id);
      if (leaf.seasonId != null) ids.add(leaf.seasonId!);
      if (leaf.seriesId != null) ids.add(leaf.seriesId!);
    }
    return ids;
  }

  /// How many top-level rows (series for episodes, the movie itself
  /// otherwise) have a track in each language.
  Map<String, int> languageCounts() {
    final owners = <String, Set<String>>{};
    for (final MapEntry(key: id, value: leaf) in leaves.entries) {
      final owner = leaf.seriesId ?? id;
      for (final language in leaf.languages) {
        (owners[language] ??= <String>{}).add(owner);
      }
    }
    return {for (final entry in owners.entries) entry.key: entry.value.length};
  }

  String toJson() => jsonEncode({
    'v': _formatVersion,
    'builtAt': builtAt.millisecondsSinceEpoch,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'items': {for (final entry in leaves.entries) entry.key: entry.value.toJson()},
  });

  /// Parse [toJson] output; null for anything unreadable or of another format
  /// version, which then simply triggers a fresh build.
  static AudioLanguageIndex? fromJson(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map || json['v'] != _formatVersion) return null;
      final builtAt = json['builtAt'];
      final updatedAt = json['updatedAt'];
      final items = json['items'];
      if (builtAt is! int || updatedAt is! int || items is! Map) return null;
      final leaves = <String, AudioLanguageLeaf>{};
      for (final entry in items.entries) {
        final leaf = AudioLanguageLeaf.fromJson(entry.value);
        if (entry.key is String && leaf != null) leaves[entry.key as String] = leaf;
      }
      return AudioLanguageIndex(
        builtAt: DateTime.fromMillisecondsSinceEpoch(builtAt),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(updatedAt),
        leaves: leaves,
      );
    } on FormatException {
      return null;
    }
  }
}

/// Keep the ids of [orderedIds] that pass every audio-language clause, in the
/// order given. A clause keeps ids with a track in one of its [values], or,
/// when [negated], ids without one.
List<String> filterIdsByAudioLanguage(
  List<String> orderedIds,
  AudioLanguageIndex index,
  Iterable<({List<String> values, bool negated})> clauses,
) {
  var result = orderedIds;
  for (final clause in clauses) {
    if (clause.values.isEmpty) continue;
    final matching = index.idsWithAnyLanguage(clause.values);
    result = result.where((id) => matching.contains(id) != clause.negated).toList();
  }
  return result;
}
