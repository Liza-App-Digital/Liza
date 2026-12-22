import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liza/utils/monitoring.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

void main() {
  group('Monitoring.isWebIndexedDbLifecycleNoise', () {
    test('фильтрует AbortError из IndexedDBBox в Web (#2402)', () {
      const err =
          '[IndexedDBBox] [put] Error - AbortError: The transaction was aborted, so the request cannot be fulfilled.';
      expect(Monitoring.isWebIndexedDbLifecycleNoise(err, isWeb: true), isTrue);
      expect(
        Monitoring.isWebIndexedDbLifecycleNoise(err, isWeb: false),
        isFalse,
      );
    });

    test(
      'фильтрует InvalidStateError закрывающегося IDBDatabase в Web (#2403)',
      () {
        const err =
            "InvalidStateError: Failed to execute 'transaction' on 'IDBDatabase': The database connection is closing.";
        expect(
          Monitoring.isWebIndexedDbLifecycleNoise(err, isWeb: true),
          isTrue,
        );
      },
    );

    test(
      'фильтрует Future already completed только из IDBTransaction (#2401)',
      () {
        final err = StateError('Future already completed');
        final idbStack = StackTrace.fromString(
          '#0 Object.p (main.dart.js:4492)\n'
          '#1 IDBTransaction.<anonymous> (main.dart.js:9595)\n',
        );
        expect(
          Monitoring.isWebIndexedDbLifecycleNoise(
            err,
            stack: idbStack,
            isWeb: true,
          ),
          isTrue,
        );

        final idbEvent = SentryEvent(
          exceptions: [
            SentryException(
              type: 'StateError',
              value: 'Bad state: Future already completed',
              stackTrace: SentryStackTrace(
                frames: [
                  SentryStackFrame(function: 'IDBTransaction.<anonymous>'),
                ],
              ),
            ),
          ],
        );
        expect(
          Monitoring.isWebIndexedDbLifecycleNoise(
            err,
            event: idbEvent,
            isWeb: true,
          ),
          isTrue,
        );

        // Настоящий Future already completed вне IDBTransaction не подавляется.
        final appStack = StackTrace.fromString(
          '#0 _MyWidgetState._submit (my_widget.dart:42)\n',
        );
        expect(
          Monitoring.isWebIndexedDbLifecycleNoise(
            err,
            stack: appStack,
            isWeb: true,
          ),
          isFalse,
        );
      },
    );

    test('не фильтрует обычные ошибки Web', () {
      expect(
        Monitoring.isWebIndexedDbLifecycleNoise(
          StateError('Unexpected null'),
          isWeb: true,
        ),
        isFalse,
      );
    });
  });

  group('Monitoring.isTransientKeychainLock', () {
    test('фильтрует KeychainLocked и errSecInteractionNotAllowed (-25308) (#2416)', () {
      expect(
        Monitoring.isTransientKeychainLock(
          PlatformException(
            code: 'KeychainLocked',
            message: 'Keychain returned null for existing database password.',
          ),
        ),
        isTrue,
      );
      expect(
        Monitoring.isTransientKeychainLock(
          PlatformException(
            code: 'Unexpected security result code',
            message: 'Code: -25308',
          ),
        ),
        isTrue,
      );
      expect(
        Monitoring.isTransientKeychainLock(
          PlatformException(code: 'other', message: 'real failure'),
        ),
        isFalse,
      );
      expect(
        Monitoring.isTransientKeychainLock(StateError('real error')),
        isFalse,
      );
    });
  });
}
