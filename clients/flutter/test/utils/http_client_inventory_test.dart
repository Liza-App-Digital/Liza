// Инвентарь сетевых клиентов: каждый прямой `http.Client()` / `HttpClient(` /
// `IOClient(` / `BrowserClient(` в lib/** — либо транспорт единой политики
// (custom_http_client.dart), либо осознанное место из белого списка с причиной.
// Новый вызов без политики (connect/idle/дедлайн, пересоздание после фона)
// роняет `make client-test` — так появлялись «вечные загрузки» (F6 плана
// LABA-3012, корень R1 systems.md: «у новых мест нет никакого дедлайна»).
//
// Добавить место можно, только вписав его в [_allowed] с причиной; удалённое
// место обязано уйти из списка (иначе тест краснеет — инвентарь не врёт).
//
// ledger:RL-net-policy-inventory

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Прямое создание сетевого клиента. Без префикса-идентификатора слева, чтобы
/// не ловить обёртки вроде `UploadProgressHttpClient(` и `customHttpClient(`.
/// `Client()` без аргументов — голый клиент package:http без префикса импорта
/// (у matrix `Client(` всегда есть имя, пустых скобок не бывает).
final _ctor = RegExp(
  r'(?<![A-Za-z0-9_$.])(?:http\.Client\s*\(|HttpClient\s*\(|IOClient\s*\(|'
  r'BrowserClient\s*\(|Client\s*\(\s*\))',
);

/// файл → (сколько вызовов, причина одной строкой).
const _allowed = <String, (int, String)>{
  'lib/utils/custom_http_client.dart': (
    6,
    'единая политика: HttpClient с connect/idle 15 с, IOClient, Web — BrowserClient; пробы доступности тем же стеком',
  ),
  'lib/main.dart': (
    1,
    'фабрика runWithClient вне iOS/macOS: прежний клиент по умолчанию',
  ),
  'lib/utils/e2ee_media_proxy.dart': (
    1,
    'loopback-прокси видео: свои headers 30/idle 60/progress 120 с поверх сокета',
  ),
  'lib/utils/stream_cache_proxy.dart': (
    1,
    'loopback-прокси кэша видео-стриминга: connect 15 с / idle 60 с поверх сокета',
  ),
  'lib/pages/image_viewer/video_player.dart': (
    1,
    'скачивание видео со своим idle-таймаутом 60 с и swap; клиент подменяем в тестах',
  ),
  'lib/utils/reach_probe.dart': (
    1,
    'проба фаз соединения: свой connect-таймаут, закрывается сразу',
  ),
  'lib/utils/phone_country_resolver.dart': (
    1,
    'дефолт инъекции: один GET гео auth-proxy с собственным .timeout',
  ),
  'lib/utils/version_gate_service.dart': (
    1,
    'дефолт инъекции: короткий GET version-gate, провал = «гейт не знает»',
  ),
  'lib/utils/bot_commands_registry.dart': (
    1,
    'меню команд бота: мелкий JSON, отказ не блокирует чат',
  ),
  'lib/utils/bot_miniapp_registry.dart': (
    1,
    'реестр miniApp ботов: мелкий JSON, отменяемый фон через HttpStackState',
  ),
  'lib/utils/test_push_probe.dart': (
    1,
    'дефолт инъекции: ручная проверка пуша из настроек',
  ),
  'lib/utils/account_delete_service.dart': (
    1,
    'дефолт инъекции: разовый POST удаления аккаунта, ответ ждёт человек',
  ),
  'lib/utils/push_probe_api.dart': (
    2,
    'дефолт инъекции: probe-API пушей liza-bot-api, вызовы с .timeout',
  ),
  'lib/utils/push_report_outbox.dart': (
    1,
    'дефолт инъекции: outbox отчётов доставки, повтор при следующем запуске',
  ),
  'lib/utils/user_handle_service.dart': (
    1,
    'дефолт инъекции: @-ник через auth-proxy, мелкий JSON',
  ),
  'lib/utils/web_update_checker.dart': (
    1,
    'только Web: опрос version.json бандла',
  ),
  'lib/pages/chat/tg_widget/tg_widget_api.dart': (
    1,
    'дефолт инъекции: API TG-виджета, мелкий JSON',
  ),
  'lib/pages/settings_email/settings_email.dart': (
    1,
    'экран почты: разовые запросы к auth-proxy по действию человека',
  ),
  'lib/pages/chat_details/chat_capsules_section.dart': (
    1,
    'дефолт инъекции: действия с капсулами, разовый запрос по тапу',
  ),
  'lib/pages/settings_email/sbp_methods.dart': (
    1,
    'дефолт инъекции: методы СБП, разовые запросы по тапу',
  ),
  'lib/pages/demo_auth/demo_auth_service.dart': (
    1,
    'дефолт инъекции: демо-вход через auth-proxy',
  ),
};

/// Полностью закомментированные строки (в т.ч. `///`) не считаются: в доках
/// клиенты упоминаются по имени.
int _count(String source) => source
    .split('\n')
    .where((l) => !l.trimLeft().startsWith('//'))
    .map((l) => _ctor.allMatches(l).length)
    .fold(0, (a, b) => a + b);

Map<String, int> _scan(Directory lib) {
  final found = <String, int>{};
  for (final f in lib.listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart') || f.path.endsWith('.g.dart')) continue;
    final n = _count(f.readAsStringSync());
    if (n == 0) continue;
    final rel = f.path
        .substring(f.path.indexOf('lib${Platform.pathSeparator}'))
        .replaceAll(Platform.pathSeparator, '/');
    found[rel] = n;
  }
  return found;
}

void main() {
  test('AC-1: каждый прямой сетевой клиент в lib/** — в белом списке '
      'с причиной, и не больше вызовов, чем записано', () {
    // AC:RL-net-policy-inventory/1
    final found = _scan(Directory('lib'));
    final unlisted = <String>[
      for (final MapEntry(key: path, value: n) in found.entries)
        if (_allowed[path] == null)
          '$path: $n — нет в белом списке'
        else if (n > _allowed[path]!.$1)
          '$path: $n > ${_allowed[path]!.$1} — новый вызов без политики',
    ];
    expect(
      unlisted,
      isEmpty,
      reason:
          'Сетевой клиент мимо custom_http_client.dart. Возьми клиент '
          'единой политики или впиши место в _allowed с причиной '
          '(таймауты, фон, повтор).',
    );
  });

  test('AC-2: белый список не врёт — у каждой записи ровно столько вызовов, '
      'причина непустая и в одну строку', () {
    // AC:RL-net-policy-inventory/2
    final found = _scan(Directory('lib'));
    for (final MapEntry(key: path, value: (n, why)) in _allowed.entries) {
      expect(found[path] ?? 0, n, reason: '$path: запись устарела');
      expect(why.trim(), isNotEmpty, reason: path);
      expect(why.contains('\n'), isFalse, reason: path);
    }
  });

  test('AC-3: детектор ловит все формы и не ловит обёртки и комментарии', () {
    // AC:RL-net-policy-inventory/3
    const hits = [
      'final c = http.Client();',
      'final c = HttpClient();',
      'final c = HttpClient(context: ctx);',
      'final c = IOClient(inner);',
      'final c = BrowserClient();',
      'final c = Client();',
      'x ?? http.Client ( )',
    ];
    for (final line in hits) {
      expect(_count(line), 1, reason: line);
    }
    const misses = [
      'final c = UploadProgressHttpClient(inner);',
      'final c = customHttpClient(cert);',
      'final c = TimeoutHttpClient(inner);',
      "final c = Client('liza', database: db);",
      '/// поднимал `HttpClient()` на каждый запрос',
      '  // голый http.Client() не задаёт таймаутов',
      'http.Client? client,',
      'final http.Client _http;',
    ];
    for (final line in misses) {
      expect(_count(line), 0, reason: line);
    }
  });
}
