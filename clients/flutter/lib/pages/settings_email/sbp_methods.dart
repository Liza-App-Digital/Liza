import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/settings_email/sbp_sdk_adapter.dart';

/// Привязанный счёт СБП, как его отдаёт auth-proxy.
///
/// Полного номера телефона/счёта здесь нет и быть не должно: только маска.
class SbpMethod {
  const SbpMethod({
    required this.bindingId,
    required this.state,
    this.bank,
    this.mask,
    this.bankName,
    this.last4,
    this.chargeable = false,
    this.isDefault = false,
    this.activatedAt,
  });

  final String bindingId;
  final String state;

  /// Идентификатор участника СБП (цифры НСПК), не название банка — человеку
  /// его не показываем.
  final String? bank;
  final String? mask;

  /// Название банка из справочника СБП и последние 4 цифры номера (сервер,
  /// SDK 0.3.0). Старый сервер их не отдаёт — тогда подпись по маске.
  final String? bankName;
  final String? last4;
  final bool chargeable;
  final bool isDefault;
  final DateTime? activatedAt;

  bool get isPending => state == 'pending';
  bool get isRevoked => state == 'revoked';

  factory SbpMethod.fromJson(Map<String, dynamic> json) => SbpMethod(
    bindingId: (json['binding_id'] ?? '').toString(),
    state: (json['state'] ?? '').toString(),
    bank: json['bank'] as String?,
    mask: json['mask'] as String?,
    bankName: json['bank_name'] as String?,
    last4: json['last4'] as String?,
    chargeable: json['chargeable'] == true,
    isDefault: json['is_default'] == true,
    activatedAt: DateTime.tryParse((json['activated_at'] ?? '').toString()),
  );
}

/// Подпись счёта для человека. Маска и банк у шлюза необязательны (симулятор
/// SDK не отдаёт ни того, ни другого), поэтому без маски различаем счета по
/// времени привязки, а не показываем пустую строку или binding_id.
String sbpMethodLabel(L10n l10n, SbpMethod method, {bool seconds = false}) {
  final mask = method.mask?.trim() ?? '';
  final bank = method.bankName?.trim() ?? '';
  final last4 = method.last4 ?? '';
  final digits = RegExp(r'^[0-9]{4}$').hasMatch(last4)
      ? '${last4.substring(0, 2)}-${last4.substring(2)}'
      : null;
  if (bank.isNotEmpty) {
    if (digits != null) return l10n.sbpMethodBankLast4(bank, digits);
    if (mask.isNotEmpty) return l10n.sbpMethodBankMask(bank, mask);
    return l10n.sbpMethodBank(bank);
  }
  if (digits != null) return l10n.sbpMethodWithMask('•••• $digits');
  if (mask.isNotEmpty) return l10n.sbpMethodWithMask(mask);
  final at = method.activatedAt;
  if (at != null) {
    final pattern = seconds ? 'dd.MM.yyyy HH:mm:ss' : 'dd.MM.yyyy HH:mm';
    return l10n.sbpMethodBoundAt(DateFormat(pattern).format(at.toLocal()));
  }
  return l10n.sbpMethodGeneric;
}

/// Подписи для списка. Два счёта без маски, привязанные в одну минуту,
/// получают время с секундами — оно одинаково в кабинете и в окне оплаты, в
/// отличие от номера по порядку (списки там разные). Совпали и секунды —
/// тогда номер.
List<String> sbpMethodLabels(L10n l10n, List<SbpMethod> methods) {
  List<String> collide(List<String> labels) {
    final total = <String, int>{};
    for (final l in labels) {
      total[l] = (total[l] ?? 0) + 1;
    }
    return [
      for (final l in labels)
        if (total[l]! > 1) l,
    ];
  }

  final base = [for (final m in methods) sbpMethodLabel(l10n, m)];
  final dup = collide(base).toSet();
  final precise = [
    for (final (i, m) in methods.indexed)
      dup.contains(base[i]) ? sbpMethodLabel(l10n, m, seconds: true) : base[i],
  ];
  final still = collide(precise).toSet();
  final seen = <String, int>{};
  return [
    for (final l in precise)
      if (still.contains(l)) '$l · ${seen[l] = (seen[l] ?? 0) + 1}' else l,
  ];
}

/// Ошибка платёжного API с машинным кодом (текст человеку даёт L10n).
class SbpMethodsException implements Exception {
  const SbpMethodsException(this.code);

  final String code;

  @override
  String toString() => 'SbpMethodsException($code)';
}

/// Клиент методов оплаты кабинета.
///
/// Ходит в auth-proxy (не в платёжный сервис): тот проверяет Matrix-токен и
/// сам пересылает запрос на сервер. Поэтому здесь только Bearer и server_name,
/// ровно как у привязки почты.
class SbpMethodsApi {
  SbpMethodsApi({
    required this.baseUrl,
    required this.token,
    required this.serverName,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final String token;
  final String serverName;
  final http.Client _client;

  void close() => _client.close();

  /// Область попытки привязки: аккаунт, а не сервер — два аккаунта одного
  /// homeserver не должны делить ключ, ссылку и привязку. Токен — прокси
  /// аккаунта на устройстве (после перевхода начнётся новая попытка).
  String get attemptScope =>
      '$baseUrl|$serverName|${sha256.convert(utf8.encode(token))}';

  Uri _uri(String suffix, [Map<String, String>? query]) =>
      Uri.https(baseUrl, '/api/account/payment-methods$suffix', query);

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    'Authorization': 'Bearer $token',
  };

  Future<List<SbpMethod>> list({bool refresh = false}) async {
    final uri = _uri('', {
      'server_name': serverName,
      if (refresh) 'refresh': '1',
    });
    final response = await _client.get(uri, headers: _headers);
    final body = _decode(response);
    if (response.statusCode == 404) {
      // Модуль платежей выключен на сервере — раздел не показываем вовсе.
      throw const SbpMethodsException('payments_disabled');
    }
    if (response.statusCode != 200) throw _error(body);
    final methods = body['methods'];
    return [
      for (final item in (methods is List ? methods : const []))
        if (item is Map<String, dynamic>) SbpMethod.fromJson(item),
    ];
  }

  Future<SbpAttachResult> attach(String attachKey) async {
    final response = await _client.post(
      _uri(''),
      headers: _headers,
      body: jsonEncode({'server_name': serverName, 'attach_key': attachKey}),
    );
    final body = _decode(response);
    if (response.statusCode != 200) throw _error(body);
    final raw = body['method'];
    final method = raw is Map<String, dynamic> ? SbpMethod.fromJson(raw) : null;
    final payload = raw is Map<String, dynamic>
        ? raw['link_payload'] as String?
        : null;
    final deepLink = raw is Map<String, dynamic>
        ? raw['link_deep_link'] as String?
        : null;
    final expires = raw is Map<String, dynamic>
        ? DateTime.tryParse((raw['expires_at'] ?? '').toString())
        : null;
    final options = raw is Map<String, dynamic> ? raw['bank_options'] : null;
    return SbpAttachResult(
      method,
      payload ?? deepLink,
      expires,
      deepLink,
      SbpBankOption.parseAll(options),
    );
  }

  /// Заказ бота для экрана оплаты. Это же и проверка прежнего списания:
  /// сервер при неизвестном исходе повторяет запрос тем же ключом.
  Future<SbpOrder> getOrder(String orderRef) async {
    final response = await _client.get(
      _uri('/order', {'server_name': serverName, 'order_ref': orderRef}),
      headers: _headers,
    );
    return _order(response);
  }

  Future<SbpOrder> charge(String orderRef, String bindingId) async {
    final response = await _client.post(
      _uri('/order'),
      headers: _headers,
      body: jsonEncode({
        'server_name': serverName,
        'order_ref': orderRef,
        'binding_id': bindingId,
      }),
    );
    return _order(response);
  }

  SbpOrder _order(http.Response response) {
    final body = _decode(response);
    if (response.statusCode != 200) throw _error(body);
    final raw = body['order'];
    if (raw is! Map<String, dynamic>) {
      throw const SbpMethodsException('network_error');
    }
    return SbpOrder.fromJson(raw);
  }

  Future<void> detach(String bindingId) => _updateMethod('/detach', bindingId);

  Future<void> setDefault(String bindingId) =>
      _updateMethod('/default', bindingId);

  Future<void> _updateMethod(String path, String bindingId) async {
    final response = await _client.post(
      _uri(path),
      headers: _headers,
      body: jsonEncode({'server_name': serverName, 'binding_id': bindingId}),
    );
    final body = _decode(response);
    if (response.statusCode != 200) throw _error(body);
  }

  Map<String, dynamic> _decode(http.Response response) {
    if (response.body.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(response.body);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  // auth-proxy отвечает `error`, а 4xx платёжного сервиса он пропускает как
  // есть — там FastAPI кладёт код в `detail`.
  SbpMethodsException _error(Map<String, dynamic> body) {
    final code = body['error'] ?? body['detail'];
    return SbpMethodsException(code is String ? code : 'network_error');
  }
}

/// Ответ привязки: созданный метод, ссылка в банк и срок её жизни.
class SbpAttachResult {
  const SbpAttachResult(
    this.method,
    this.link, [
    this.expiresAt,
    this.deepLink,
    this.bankOptions = const {},
  ]);

  final SbpMethod? method;

  /// Ссылка привязки для перехода в банк на телефоне и QR на компьютере.
  final String? link;
  final DateTime? expiresAt;

  /// Дополнительная ссылка шлюза, например `sberpay://…`.
  final String? deepLink;

  /// Справочники банков по платформам из ответа сервера.
  final Map<String, List<SbpBankOption>> bankOptions;
}

/// Банк из справочника СБП и ссылка в его приложение для этой привязки.
class SbpBankOption {
  const SbpBankOption(
    this.name,
    this.url, {
    this.logoUrl,
    this.popular = false,
  });

  final String name;
  final String url;
  final Uri? logoUrl;
  final bool popular;

  static final _scheme = RegExp(r'^(bank[0-9]+|sberpay)$');

  /// Открываем только схему банка на `sub.nspk.ru`/`sberpay` или обычный
  /// https без логина в адресе: ссылка уходит в чужое приложение, и подмена
  /// в ответе не должна вести человека куда угодно.
  static bool isSafeLink(String url) {
    if (url.contains(RegExp(r'[\s\\]'))) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.userInfo.isNotEmpty || uri.host.isEmpty) {
      return false;
    }
    if (uri.scheme == 'https') return !uri.hasPort || uri.port == 443;
    if (!_scheme.hasMatch(uri.scheme)) return false;
    return uri.scheme == 'sberpay' || uri.host == 'sub.nspk.ru';
  }

  static Uri? _logo(Object? value) {
    if (value is! String || !isSafeLink(value)) return null;
    final uri = Uri.parse(value);
    return uri.scheme == 'https' ? uri : null;
  }

  static Map<String, List<SbpBankOption>> parseAll(Object? raw) {
    if (raw is! Map) return const {};
    final result = <String, List<SbpBankOption>>{};
    for (final entry in raw.entries) {
      final rows = entry.value;
      if (entry.key is! String || rows is! List) continue;
      final options = [
        for (final row in rows)
          if (row is Map &&
              row['name'] is String &&
              (row['name'] as String).trim().isNotEmpty &&
              row['url'] is String &&
              isSafeLink(row['url'] as String))
            SbpBankOption(
              (row['name'] as String).trim(),
              row['url'] as String,
              logoUrl: _logo(row['logoUrl'] ?? row['logoURL']),
              popular: row['popular'] == true,
            ),
      ];
      if (options.isNotEmpty) result[entry.key as String] = options;
    }
    return result;
  }
}

/// Заказ бота так, как его видит покупатель.
class SbpOrder {
  const SbpOrder({
    required this.orderRef,
    required this.state,
    required this.amountMinor,
    required this.currency,
    this.title,
    this.bindingId,
    this.paid = false,
    this.needsStatusCheck = false,
  });

  final String orderRef;
  final String state;
  final int amountMinor;
  final String currency;
  final String? title;
  final String? bindingId;
  final bool paid;
  final bool needsStatusCheck;

  bool get isFailed => state == 'failed';

  /// Списание ещё ни разу не отправлялось — можно платить.
  bool get isOpen => state == 'open';

  factory SbpOrder.fromJson(Map<String, dynamic> json) => SbpOrder(
    orderRef: (json['order_ref'] ?? '').toString(),
    state: (json['state'] ?? '').toString(),
    amountMinor: (json['amount_minor'] as num?)?.toInt() ?? 0,
    currency: (json['currency'] ?? 'RUB').toString(),
    title: json['title'] as String?,
    bindingId: json['binding_id'] as String?,
    paid: json['paid'] == true,
    needsStatusCheck: json['needs_status_check'] == true,
  );
}

/// Текущая попытка привязки счёта — общая для кабинета и экрана заказа.
///
/// Пока ссылка банка жива, повторное открытие окна идёт с тем же ключом и
/// получает ту же ссылку (тот же QR). Истекла — ключ новый, и ссылка новая.
/// Ключ на аккаунт (`scope`): в одном приложении живут несколько аккаунтов.
class SbpAttachAttempt {
  SbpAttachAttempt._(this.key);

  final String key;
  String? bindingId;
  String? link;
  String? deepLink;
  DateTime? expiresAt;
  Map<String, List<SbpBankOption>> bankOptions = const {};

  static final Map<String, SbpAttachAttempt> _byScope = {};

  /// Запас до истечения: QR, который умрёт через секунды, не показываем.
  static const _margin = Duration(seconds: 30);

  bool get isExpired {
    final at = expiresAt;
    return at != null && DateTime.now().isAfter(at.subtract(_margin));
  }

  static SbpAttachAttempt of(String scope) {
    final current = _byScope[scope];
    if (current != null && !current.isExpired) return current;
    return _byScope[scope] = SbpAttachAttempt._(_newKey());
  }

  static SbpAttachAttempt? current(String scope) => _byScope[scope];

  static void reset(String scope) => _byScope.remove(scope);

  @visibleForTesting
  static void resetAll() => _byScope.clear();

  void remember(SbpAttachResult result) {
    bindingId = result.method?.bindingId ?? bindingId;
    final fresh = result.link != null && result.link!.isNotEmpty;
    // Новая ссылка — новая попытка: список банков прежней ведёт в чужой qrcId.
    if (fresh && result.link != link) bankOptions = const {};
    if (fresh) link = result.link;
    if (result.deepLink != null && result.deepLink!.isNotEmpty) {
      deepLink = result.deepLink;
    }
    expiresAt = result.expiresAt ?? expiresAt;
    if (result.bankOptions.isNotEmpty) bankOptions = result.bankOptions;
  }

  static String _newKey() {
    final random = Random.secure();
    final tail = List.generate(
      8,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
    return '${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}$tail';
  }
}

/// Раздел «Способы оплаты» на экране «Ваш ID»: список, привязка, отзыв.
///
/// Список тот же, что видит бот: один реестр на кабинет. Привязка идёт в окне
/// Flutter SDK (QR или банк + опрос) — счёт считается привязанным,
/// только когда банк подтвердил (active).
class SbpMethodsSection extends StatefulWidget {
  const SbpMethodsSection({
    required this.baseUrl,
    required this.token,
    required this.serverName,
    this.api,
    this.openLink,
    super.key,
  });

  final String baseUrl;
  final String token;
  final String serverName;

  /// Подменяется в тестах; в приложении создаётся сам (и сам закрывается).
  final SbpMethodsApi? api;

  /// Открытие банковской ссылки; подменяется в тестах.
  final Future<bool> Function(String url)? openLink;

  @override
  State<SbpMethodsSection> createState() => _SbpMethodsSectionState();
}

class _SbpMethodsSectionState extends State<SbpMethodsSection>
    with WidgetsBindingObserver {
  late SbpMethodsApi _api;
  SbpSdkAdapter? _sdk;
  List<SbpMethod> _methods = const [];
  String? _error;
  bool _loading = false;
  int _loadRevision = 0;

  SbpMethodsApi _newApi() =>
      widget.api ??
      SbpMethodsApi(
        baseUrl: widget.baseUrl,
        token: widget.token,
        serverName: widget.serverName,
      );

  @override
  void initState() {
    super.initState();
    _api = _newApi();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void didUpdateWidget(SbpMethodsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api == widget.api &&
        (widget.api != null ||
            oldWidget.baseUrl == widget.baseUrl &&
                oldWidget.token == widget.token &&
                oldWidget.serverName == widget.serverName)) {
      return;
    }
    if (oldWidget.api == null) _api.close();
    _api = _newApi();
    _sdk = null;
    _methods = const [];
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.api == null) _api.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Вернулись из банка — читаем фактическое состояние привязки.
    if (state == AppLifecycleState.resumed &&
        _methods.any((m) => m.isPending)) {
      _load(refresh: true);
    }
  }

  Future<void> _load({bool refresh = false}) async {
    if (!mounted) return;
    final revision = ++_loadRevision;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final methods = await _api.list(refresh: refresh);
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        _methods = methods;
        _loading = false;
      });
    } on SbpMethodsException catch (err) {
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        _error = err.code;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        _error = 'network_error';
        _loading = false;
      });
    }
  }

  Future<void> _changeMethod(Future<void> Function() change) async {
    if (_loading) return;
    final api = _api;
    setState(() => _loading = true);
    try {
      await change();
    } on SbpMethodsException catch (error) {
      if (mounted && _api == api) {
        setState(() {
          _error = error.code;
          _loading = false;
        });
      }
      return;
    } catch (_) {
      if (mounted && _api == api) {
        setState(() {
          _error = 'network_error';
          _loading = false;
        });
      }
      return;
    }
    if (mounted && _api == api) await _load(refresh: true);
  }

  String _errorText(L10n l10n, String code) => switch (code) {
    'no_contact' => l10n.settingsSbpNoContact,
    'bindings_limit' => l10n.settingsSbpLimit,
    'payments_unavailable' => l10n.settingsSbpUnavailable,
    'link_failed' => l10n.settingsSbpLinkFailed,
    _ => l10n.settingsSbpError,
  };

  @override
  Widget build(BuildContext context) {
    if (_error == 'payments_disabled') {
      // Серверный выключатель: фичи нет — не показываем ни заголовка, ни ошибки.
      return const SizedBox.shrink();
    }
    final l10n = L10n.of(context);
    if (!identical(_sdk?.l10n, l10n)) _sdk = SbpSdkAdapter(_api, l10n);
    final sdk = _sdk!;
    final english = Localizations.localeOf(context).languageCode != 'ru';
    final activeMethods = _methods
        .where((method) => method.state == 'active' && method.chargeable)
        .toList(growable: false);
    final labels = sbpMethodLabels(l10n, activeMethods);
    final labelsById = {
      for (final (index, method) in activeMethods.indexed)
        method.bindingId: labels[index],
    };
    return pf2.Pf2PaymentMethodsPanel(
      key: ObjectKey(_api),
      api: sdk,
      orderRef: SbpSdkAdapter.accountRef,
      enabledTypes: SbpSdkAdapter.methods,
      unavailableTypes: SbpSdkAdapter.unavailableTypes(english: english),
      methods: [
        for (final method in activeMethods)
          pf2.SavedPaymentMethod(
            bindingId: method.bindingId,
            status: method.state,
            display: sbpMethodDisplay(method),
            isDefault: method.isDefault,
          ),
      ],
      labelBuilder: (method) => labelsById[method.bindingId],
      loading: _loading,
      error: _error == null ? null : _errorText(l10n, _error!),
      onRefresh: () => _load(refresh: true),
      onBindingClosed: () => _load(refresh: true),
      onSetDefault: (method) =>
          _changeMethod(() => _api.setDefault(method.bindingId)),
      onRemove: (method) => _changeMethod(() => _api.detach(method.bindingId)),
      openBankUrl: widget.openLink == null
          ? null
          : (uri) => widget.openLink!(uri.toString()),
      strings: sdk.strings(english: english),
    );
  }
}
