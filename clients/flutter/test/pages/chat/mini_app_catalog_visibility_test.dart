import 'package:flutter_test/flutter_test.dart';

import 'package:liza/pages/chat/events/mini_app_launch_content.dart';
import 'package:liza/pages/chat/mini_app_catalog_page.dart';
import 'package:liza/pages/chat/mini_app_registry.dart';

void main() {
  test('parseResponse читает in_catalog и считает его true по умолчанию', () {
    final parsed = CatalogApp.parseResponse({
      'apps': {
        'prodamus-store': {
          'name': 'Магазин Prodamus',
          'url': 'https://store.app.tech.liza.ru',
          'type': 'first_party',
        },
        'memory': {
          'name': 'Память',
          'url': 'https://memory.tech.liza.ru/',
          'type': 'first_party',
          'in_catalog': true,
        },
        'capsules': {
          'name': 'Капсулы созвонов',
          'url': 'https://platform.capsule.laba.pro/',
          'type': 'first_party',
          'in_catalog': true,
        },
        'app_77ZK99Q8DXA1MD1111ZA7DDXGR': {
          'name': 'Партнерский кабинет Pay',
          'url': 'https://partner.prodamus.ru/',
          'type': 'third_party',
          'in_catalog': true,
        },
        'mobio-shell': {
          'name': 'Личный кабинет покупок',
          'url': 'https://shell.mobio.laba.pro/',
          'type': 'first_party',
          'in_catalog': false,
        },
      },
    });

    final byId = {for (final app in parsed) app.appId: app};
    expect(byId['prodamus-store']?.inCatalog, isTrue);
    expect(byId['memory']?.inCatalog, isTrue);
    expect(byId['capsules']?.inCatalog, isTrue);
    expect(byId['app_77ZK99Q8DXA1MD1111ZA7DDXGR']?.inCatalog, isTrue);
    expect(byId['mobio-shell']?.inCatalog, isFalse);

    final visibleIds = visibleCatalogApps(parsed).map((a) => a.appId).toList();
    expect(
      visibleIds,
      [
        'prodamus-store',
        'memory',
        'capsules',
        'app_77ZK99Q8DXA1MD1111ZA7DDXGR',
      ],
    );
  });

  test('скрытый first_party app остаётся first_party для launch-карточки', () {
    final registry = CatalogApp.parseResponse({
      'apps': {
        'mobio-shell': {
          'name': 'Личный кабинет покупок',
          'url': 'https://shell.mobio.laba.pro/',
          'type': 'first_party',
          'in_catalog': false,
        },
      },
    });

    expect(visibleCatalogApps(registry), isEmpty);

    final target = resolveLaunchTarget(
      appId: 'mobio-shell',
      eventUrl: 'https://evil.example.test/steal',
      catalog: registry,
    );
    expect(target?.url, 'https://shell.mobio.laba.pro/');
    expect(target?.type, 'first_party');
  });
}
