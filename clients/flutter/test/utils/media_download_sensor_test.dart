// Датчик скачивания файлов и честные имена/ошибки (LABA-3011).
// ledger:RL-media-download-sensor
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:path/path.dart' as p;

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/matrix_sdk_extensions/event_extension.dart';
import 'package:liza/utils/media_download_journey.dart';
import 'package:liza/utils/media_qoe_session.dart';

class _Sink implements MediaQoeSink {
  final open = <String, Map<String, Object>>{};
  final done = <Map<String, Object>>[];

  @override
  void opened(Map<String, Object> event) =>
      open[event['attempt_id'] as String] = event;

  @override
  void finished(Map<String, Object> event) {
    open.remove(event['attempt_id']);
    done.add(event);
  }

  @override
  void dropped(String attemptId) => open.remove(attemptId);
}

MatrixFile _file(String name) =>
    MatrixFile(bytes: Uint8List.fromList([1, 2, 3]), name: name);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Sink sink;
  late Directory tmp;

  setUp(() async {
    Journey.resetForTest();
    sink = _Sink();
    Journey.sink = sink;
    tmp = await Directory.systemTemp.createTemp('laba3011');
  });

  tearDown(() async {
    Journey.sink = null;
    await tmp.delete(recursive: true);
  });

  MediaDownloadAttempt attempt([String action = 'save']) => MediaDownloadAttempt(
    action: action,
    msgType: 'm.file',
    e2ee: true,
    size: 267386880,
  );

  test('AC:RL-media-download-sensor/10 смерть процесса: в открытой записи '
      'есть размер, действие и стадия', () {
    attempt().stage('write');
    final open = sink.open.values.single;
    expect(open['outcome'], 'abandoned_unknown');
    expect(open['last_stage'], 'write');
    expect(open['size_bytes'], 267386880);
    expect(open['action'], 'save');
    expect(open['media_kind'], 'file');
    expect(open['e2ee'], true);
  });

  test('AC:RL-media-download-sensor/8 у попытки ровно один исход', () {
    final a = attempt();
    a.downloaded();
    a.complete(const FileActionResult.ok());
    a.canceled();
    a.failed('write', Exception('x'));
    expect(sink.done.map((e) => e['outcome']), ['ok']);
    expect(sink.open, isEmpty);
    expect(sink.done.single.containsKey('download_ms'), true);
  });

  test('отказ несёт стадию, класс и HTTP-код, без имени файла', () {
    attempt().failed(
      'download',
      const MediaDownloadException(statusCode: 502),
      httpStatus: 502,
    );
    final event = sink.done.single;
    expect(event['outcome'], 'failed');
    expect(event['fail_phase'], 'download');
    expect(event['err_class'], 'http5xx');
    expect(event['http_status'], 502);
    expect(event.keys, isNot(contains('name')));
  });

  test('AC:RL-media-download-sensor/5 открытие чистит «:» и путь из имени',
      () async {
    String? opened;
    var errors = 0;
    final result = await openDownloadedFile(
      _file('../Отчёт 09:33.txt'),
      'key',
      tmpRoot: tmp,
      onError: () => errors++,
      opener: (path) async {
        opened = path;
        return null;
      },
    );
    expect(result.outcome, 'ok');
    expect(opened, p.join(tmp.path, 'attachments', 'key', 'Отчёт 09_33.txt'));
    expect(errors, 0);
  });

  test('AC:RL-media-download-sensor/6 любой отказ открытия виден', () async {
    var errors = 0;
    final noApp = await openDownloadedFile(
      _file('a.xyz'),
      'key',
      tmpRoot: tmp,
      onError: () => errors++,
      opener: (_) async => 'open: noAppToOpen',
    );
    expect([noApp.outcome, noApp.phase], ['failed', 'handoff']);

    final blocked = '${tmp.path}/not-a-dir';
    File(blocked).writeAsStringSync('x');
    final noDisk = await openDownloadedFile(
      _file('a.xyz'),
      'key',
      tmpRoot: Directory(blocked),
      onError: () => errors++,
      opener: (_) async => null,
    );
    expect([noDisk.outcome, noDisk.phase], ['failed', 'write']);
    expect(errors, 2);
  });

  test('AC:RL-media-download-sensor/9 префетч, голосовые и превью не считаются',
      () {
    for (final path in [
      'lib/pages/chat/events/audio_prefetch.dart',
      'lib/utils/transcription_service.dart',
      'lib/widgets/mxc_image.dart',
    ]) {
      expect(
        File(path).readAsStringSync(),
        isNot(contains('MediaDownloadAttempt')),
        reason: path,
      );
    }
  });
}
