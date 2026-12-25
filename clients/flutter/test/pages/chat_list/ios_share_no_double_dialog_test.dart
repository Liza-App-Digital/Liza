// ledger:RL-ios-share-no-double-dialog — входящее «Поделиться» на iOS не
// открывает два диалога «Выбрать чат» подряд; отмена «×» срабатывает за 1 тап.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import 'package:liza/utils/incoming_share_dedup.dart';

SharedMediaFile _img(String path, {String? message}) => SharedMediaFile(
  path: path,
  mimeType: 'image/jpeg',
  message: message,
  type: SharedMediaType.image,
);

void main() {
  group('AC:RL-ios-share-no-double-dialog/1 — IncomingShareDeduplicator', () {
    test(
      'повторный батч при открытом пикере и в пределах окна дедупа отклоняется',
      () {
        var now = DateTime(2026, 12, 24, 9, 25, 0);
        final dedup = IncomingShareDeduplicator(now: () => now);
        final batch = [_img('file:///tmp/IMG_9223.jpeg')];

        expect(dedup.tryBegin(batch), isTrue);
        expect(dedup.isDialogOpen, isTrue);

        // Вторая доставка того же батча, пока диалог открыт (openURLContexts
        // + super.scene или getInitialMedia + getMediaStream).
        expect(dedup.tryBegin(batch), isFalse);

        // Закрыли пикер — немедленный повтор того же батча всё равно отсечён.
        dedup.markClosed();
        expect(dedup.isDialogOpen, isFalse);
        now = now.add(const Duration(seconds: 1));
        expect(dedup.tryBegin(batch), isFalse);

        // Другой файл открывается сразу после закрытия.
        expect(dedup.tryBegin([_img('file:///tmp/IMG_9224.jpeg')]), isTrue);
        dedup.markClosed();

        // Спустя окно дедупа тот же файл можно расшарить повторно.
        now = now.add(const Duration(seconds: 4));
        expect(dedup.tryBegin(batch), isTrue);
      },
    );
  });

  test(
    'AC:RL-ios-share-no-double-dialog/2 — AppDelegate не прокидывает '
    'обработанную ShareMedia-ссылку повторно в super.scene',
    () {
      final swift = File('ios/Runner/AppDelegate.swift').readAsStringSync();
      expect(swift, contains('if !LizaShareMedia.handle(context.url, initial: false)'));
      expect(swift, contains('if !remaining.isEmpty'));
      expect(swift, contains('super.scene(scene, openURLContexts: remaining)'));
      expect(
        swift,
        contains(
          'if !SwiftReceiveSharingIntentPlugin.instance.hasMatchingSchemePrefix(url: context.url)',
        ),
      );
    },
  );

  test(
    'AC:RL-ios-share-no-double-dialog/3 — ChatList сбрасывает буфер '
    'ReceiveSharingIntent и на getMediaStream, и на getInitialMedia',
    () {
      final dart = File('lib/pages/chat_list/chat_list.dart').readAsStringSync();
      final idx = dart.indexOf('void _initReceiveSharingIntent()');
      expect(idx, isPositive);
      final body = dart.substring(idx, idx + 1200);
      expect(
        RegExp(r'ReceiveSharingIntent\.instance\.reset\(\)').allMatches(body).length,
        greaterThanOrEqualTo(2),
      );
      expect(dart, contains('_shareDeduplicator.tryBegin(files)'));
      expect(dart, contains('_shareDeduplicator.markClosed()'));
    },
  );

  test(
    'FIFO-очередь IncomingShareDeduplicator не теряет B при последовательности A -> B -> C',
    () {
      final dedup = IncomingShareDeduplicator();
      final a = [SharedMediaFile(path: '/tmp/a.jpg', type: SharedMediaType.image)];
      final b = [SharedMediaFile(path: '/tmp/b.jpg', type: SharedMediaType.image)];
      final c = [SharedMediaFile(path: '/tmp/c.jpg', type: SharedMediaType.image)];

      expect(dedup.tryBegin(a), isTrue);
      expect(dedup.tryBegin(b), isFalse);
      expect(dedup.tryBegin(c), isFalse);
      // Дубль B не добавляется второй раз.
      expect(dedup.tryBegin(b), isFalse);

      final firstQueued = dedup.markClosed();
      expect(firstQueued?.single.path, '/tmp/b.jpg');
      expect(dedup.tryBegin(firstQueued!), isTrue);

      final secondQueued = dedup.markClosed();
      expect(secondQueued?.single.path, '/tmp/c.jpg');
      expect(dedup.tryBegin(secondQueued!), isTrue);
      expect(dedup.markClosed(), isNull);
    },
  );
}
