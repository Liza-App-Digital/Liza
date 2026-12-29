import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';

/// Адрес и заголовки запроса к `/liza/chat-capsules…` от имени человека;
/// `null` — клиент не залогинен.
({Uri url, Map<String, String> headers})? capsulesRequest(
  Room room,
  String path,
) {
  final client = room.client;
  final host = client.homeserver?.host;
  final token = client.accessToken;
  if (host == null || host.isEmpty || token == null) return null;
  final base = AppConfig.lizaBotApiBaseForHomeserver(host);
  return (
    url: Uri.parse(
      '$base/liza/chat-capsules$path',
    ).replace(queryParameters: {'room_id': room.id}),
    headers: {
      'Authorization': 'Bearer $token',
      if (client.homeserver != null)
        'X-Liza-Homeserver': client.homeserver!.toString(),
    },
  );
}

enum CapsuleSection {
  decisions(Icons.check_circle_outline),
  actions(Icons.checklist_outlined),
  theses(Icons.notes_outlined),
  materials(Icons.link_outlined),
  files(Icons.attach_file);

  const CapsuleSection(this.icon);
  final IconData icon;

  String label(L10n l10n) => switch (this) {
    decisions => l10n.capsuleDecisions,
    theses => l10n.capsuleNoticeThesesHeader,
    actions => l10n.capsuleTasks,
    materials => l10n.capsuleMaterials,
    files => l10n.files,
  };
}

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

int? _count(Object? value) => value is int && value >= 0 ? value : null;

class CapsuleEntry {
  final String text;
  final String? detail;
  final int? seconds;

  const CapsuleEntry(this.text, {this.detail, this.seconds});

  static CapsuleEntry? parse(Object? raw) {
    if (raw is String) {
      return raw.trim().isEmpty ? null : CapsuleEntry(raw.trim());
    }
    if (raw is! Map) return null;
    final text = _text(raw['text']);
    if (text == null) return null;
    final details = [_text(raw['who']), _text(raw['due'])].nonNulls.join(' · ');
    var seconds = _count(raw['ts']);
    // В старых событиях таймкод задачи приходит строкой.
    final clock = _text(raw['timecode']);
    if (seconds == null &&
        clock != null &&
        RegExp(r'^\d{1,3}:[0-5]\d:[0-5]\d$').hasMatch(clock)) {
      seconds = clock
          .split(':')
          .fold<int>(0, (total, part) => total * 60 + int.parse(part));
    }
    return CapsuleEntry(text, detail: _text(details), seconds: seconds);
  }
}

class CapsulePreviewData {
  static const contentKey = 'com.liza.capsule_preview';
  final String? title;
  final DateTime? startedAt;
  final int? durationSec;
  final int? participantsCount;
  final String? annotation;
  final Map<CapsuleSection, List<CapsuleEntry>> sections;

  CapsulePreviewData.fromJson(Map raw, {Map? fallback})
    : title = _text(raw['title']),
      startedAt = DateTime.tryParse(
        _text(raw['started_at']) ?? _text(fallback?['started_at']) ?? '',
      )?.toLocal(),
      durationSec =
          _count(raw['duration_sec']) ?? _count(fallback?['duration_sec']),
      participantsCount =
          _count(raw['participants_count']) ??
          _count(fallback?['participants_count']),
      annotation = _text(raw['annotation']) ?? _text(fallback?['annotation']),
      sections = {} {
    for (final section in CapsuleSection.values) {
      if (section == CapsuleSection.theses &&
          (sections.containsKey(CapsuleSection.decisions) ||
              sections.containsKey(CapsuleSection.actions))) {
        continue;
      }
      final rows = raw[section.name] ?? fallback?[section.name];
      if (rows is! List) continue;
      final entries = rows.map(CapsuleEntry.parse).nonNulls.toList();
      if (entries.isNotEmpty) sections[section] = entries;
    }
  }
}

Future<Map<String, Map>> loadCapsulePreviews(
  Room room,
  List<String> ids,
) async {
  final req = capsulesRequest(room, '/previews');
  if (req == null || ids.isEmpty) return {};
  try {
    final url = req.url.replace(
      queryParameters: {...req.url.queryParameters, 'ids': ids},
    );
    final response = await room.client.httpClient
        .get(url, headers: req.headers)
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) return {};
    final result = jsonDecode(utf8.decode(response.bodyBytes));
    if (result is! Map || result['previews'] is! List) return {};
    return {
      for (final row in result['previews'] as List)
        if (row is Map && ids.contains(row['id']))
          row['id'] as String: {
            ...row,
            if (row['summary'] case final Map summary) ...summary,
          },
    };
  } catch (_) {
    // Список, меню и присланное превью доступны и при недоступности итогов.
    return {};
  }
}
