import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

import 'snapshot_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final merchantUrl = Uri.parse('https://merchant.test/binding');

  test('HTTPS options with just a bank name resolve to bundled logos',
      () async {
    const banks = {
      'Т-Банк': '100000000004',
      'Банк ВТБ': '100000000005',
      'АЛЬФА-БАНК': '100000000008',
      'Газпромбанк': '100000000001',
      'Райффайзен Банк': '100000000007',
      'Совкомбанк': '100000000013',
      'Озон Банк': '100000000273',
      'Сбербанк': '100000000111',
    };
    for (final bank in banks.entries) {
      final option = SbpBankOption(name: bank.key, url: merchantUrl);
      expect(option.memberId, bank.value, reason: bank.key);
      final logo =
          await rootBundle.load('assets/banks/${option.memberId}.webp');
      expect(logo.lengthInBytes, greaterThan(0), reason: bank.key);
    }
  });

  test('names tolerate punctuation, spelling variants and common aliases', () {
    for (final bank in {
      '  «аЛьФа — БаНк»  ': '100000000008',
      'КБ "Пойдем!"': '100000000103',
      'Тинькофф': '100000000004',
      'МКБ': '100000000025',
      'Россельхозбанк': '100000000020',
      'ОТП Банк': '100000000018',
      'Ренессанс': '100000000032',
      'ФИНСТАР БАНК': '100000000278',
      'ФИНКОРП БАНК': '100000000278',
    }.entries) {
      expect(
          SbpBankOption(name: bank.key, url: merchantUrl).memberId, bank.value,
          reason: bank.key);
    }
  });

  test('a unique HTTPS host identifies a bank, a shared host needs a name', () {
    String? resolve(String host, [String name = 'Банк']) =>
        SbpBankOption(name: name, url: Uri.https(host, '/binding')).memberId;
    expect(resolve('online.vneshtbank.ru'), '100000000005');
    expect(resolve('sbpgpb.ru'), '100000000001');
    expect(resolve('mdeng.ru', 'МТС-Банк'), '100000000017');
    expect(resolve('mdeng.ru', 'МТС Деньги (ЭКСИ Банк)'), '100000000289');
    expect(resolve('mdeng.ru'), isNull);
    expect(resolve('sub.nspk.ru'), isNull);
    expect(resolve('sbpgpb.ru.example.com'), isNull);
  });

  test('merchant memberId takes priority, then the bank scheme, then name', () {
    const qr = 'AR50803R2RH0LJ2A9RTU038L6NT5RU1M';
    final options = CheckoutSnapshot.fromJson(
      snapshot(binding: 'pending', url: 'https://sub.nspk.ru/$qr')
        ..['bindingBankOptions'] = [
          for (final id in ['100000000111', null])
            {
              'name': 'Сбербанк',
              'url': 'bank100000000004://sub.nspk.ru/$qr',
              'memberId': id,
            },
          {'name': 'Т-Банк', 'url': 'https://bank.test/$qr', 'memberId': 'bad'},
        ],
    ).bindingBankOptions;
    expect(options.map((bank) => bank.memberId),
        ['100000000111', '100000000004', '100000000004']);
  });
}
