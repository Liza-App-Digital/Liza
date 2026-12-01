// С3 (задача 50 updateMatrix): рантайм-проверка прямых пользователей
// vodozemac на НАСТОЯЩЕЙ нативной библиотеке. Host-`flutter test` её не грузит
// (AES и Ed25519 там подменены), поэтому смена flutter_vodozemac 0.9.0→0.9.1
// (фикс GHSA-pqp6-f7wc-6498 / GHSA-v27v-f96q-qhjq) проверяется только на
// устройстве или симуляторе.
//
// Векторы стандартные, а не снятые со старой сборки: любая верная реализация
// обязана их дать. Проверены openssl 26.11.
//   - AES-256-CTR: NIST SP 800-38A F.5.5. Используется в `CryptoUtils.aesCtr`
//     (e2ee_media_proxy.dart, вложения E2EE).
//   - Ed25519: RFC 8032 §7.1, TEST 1. Используется в `VodozemacTgWidgetVerifier`
//     (tg_widget_trust.dart).
//
// Запуск: flutter test integration_test/sdk_upgrade/vodozemac_runtime_test.dart -d <сим>
// Windows (UTM-VM): scripts/windows-vm/pilot-vodozemac-runtime.sh — release-приложение из
// этого файла, итог каждого теста пишется строкой в файл `LIZA_PILOT_RESULT`.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_vodozemac/flutter_vodozemac.dart' as vod;
import 'package:integration_test/integration_test.dart';
import 'package:matrix/matrix.dart';
import 'package:vodozemac/vodozemac.dart' show CryptoUtils;

import 'package:liza/pages/chat/tg_widget/tg_widget_trust.dart';

Uint8List _hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

const _aesKey =
    '603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4';
const _aesIv = 'f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff';
const _aesPlain =
    '6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51'
    '30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710';
const _aesCipher =
    '601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c5'
    '2b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6';

const _edPublicKey = '11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo';
const _edSignature =
    '5VZDAMNgrHKQhuLMgG6CioSHfx645dl02HPgZSJJAVVfuIIVkKM7rMYeOXAc+bRr0lv18FlbviRlUUFDjnoQCw';

final _resultPath = Platform.environment['LIZA_PILOT_RESULT'];

void _step(String message) {
  if (_resultPath != null) {
    File(_resultPath!).writeAsStringSync('$message\n', mode: FileMode.append);
  }
}

Future<void> _reported(String name, Future<void> Function() body) async {
  try {
    await body();
    _step('$name OK');
  } catch (e) {
    _step('$name FAIL: $e');
    rethrow;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => vod.init(wasmPath: './assets/assets/vodozemac/'));
  tearDownAll(() => _step('done'));

  test(
    'AES-256-CTR: шифр и расшифровка дают вектор NIST',
    () => _reported('AES-CTR', () async {
      final encrypted = CryptoUtils.aesCtr(
        input: _hex(_aesPlain),
        key: _hex(_aesKey),
        iv: _hex(_aesIv),
      );
      expect(encrypted, _hex(_aesCipher));

      final decrypted = CryptoUtils.aesCtr(
        input: _hex(_aesCipher),
        key: _hex(_aesKey),
        iv: _hex(_aesIv),
      );
      expect(decrypted, _hex(_aesPlain));
    }),
  );

  test(
    'вложение E2EE: encryptFile → decryptFileImplementation',
    () => _reported('ENCRYPT-FILE', () async {
      final data = Uint8List.fromList(
        List.generate(70000, (i) => i * 31 % 251),
      );
      final file = await encryptFile(data);
      expect(file.data, isNot(data));
      expect(await decryptFileImplementation(file), data);
    }),
  );

  test(
    'Ed25519: подпись RFC 8032 принимается, порченая — нет',
    () => _reported('ED25519', () async {
      const verifier = VodozemacTgWidgetVerifier();
      expect(
        verifier.verify(
          publicKey: _edPublicKey,
          message: '',
          signature: _edSignature,
        ),
        isTrue,
      );
      expect(
        verifier.verify(
          publicKey: _edPublicKey,
          message: 'x',
          signature: _edSignature,
        ),
        isFalse,
        reason: 'подпись от другого сообщения',
      );
      final broken = 'A${_edSignature.substring(1)}';
      expect(
        verifier.verify(
          publicKey: _edPublicKey,
          message: '',
          signature: broken,
        ),
        isFalse,
      );
    }),
  );
}
