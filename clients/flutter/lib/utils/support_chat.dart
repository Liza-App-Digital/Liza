import 'package:flutter/material.dart';

import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/composer_draft.dart';
import 'package:liza/utils/direct_chat_ensure.dart';
import 'package:liza/utils/support_intent.dart';
import 'package:liza/widgets/adaptive_dialogs/adaptive_dialog_action.dart';
import 'package:liza/widgets/future_loading_dialog.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/app_toast.dart';

export 'package:liza/utils/support_intent.dart';

// Входов в поддержку четыре (меню аватара, «+» на rail, плашка на «Компаниях»,
// «Удалить компанию через поддержку»), а гейт один на клиента — UI-уровня:
// второй тап в 300-мс окне до показа LoadingDialog не открывает второй диалог
// и второй переход. Дедуп самого DM — в `ensureDirectChat`.
final _opening = Expando<bool>('openSupportChat');

/// Подмена старта DM для стражей, у которых нет доступа к параметру `start`
/// (меню зовёт `requestCompanyDeletion(context, room)` без инъекций): реальный
/// `startDirectChat` ждёт комнату в sync, которого в widget-тесте нет.
@visibleForTesting
Future<String> Function(String mxid)? supportChatStartOverride;

/// Открыть чат с ботом поддержки: создать (или переиспользовать) DM и перейти
/// в него. Кросс-инстанс — DM инициирует клиент со своего homeserver, бот
/// живёт на bots.liza.ru (федерация, как @botfather).
///
/// [composerDraft] — текст, который ляжет в композер открывшегося чата
/// (LABA-2533: готовая заявка «удалить компанию»). Ничего не отправляется —
/// отправляет пользователь. Пишется только после успешного старта DM и до
/// перехода, иначе `ChatController._loadDraft` его не увидит.
///
/// [intent] — намерение для бота ([supportIntentStateType]). Сбой `PUT /state`
/// в существующий DM не отменяет переход: чат откроется без карточки, как у
/// старых сборок, а пользователь увидит SnackBar.
Future<void> openSupportChat(
  BuildContext context, {
  String? composerDraft,
  SupportIntent? intent,
  @visibleForTesting Client? client,
  @visibleForTesting Future<String> Function(String mxid)? start,
}) async {
  start ??= supportChatStartOverride;
  final matrix = Matrix.of(context);
  final activeClient = client ?? matrix.client;
  if (_opening[activeClient] == true) return;
  _opening[activeClient] = true;
  final supportBot = AppConfig.supportBotMxidForHomeserver(
    activeClient.homeserver?.host,
  );
  final store = matrix.store;
  final messenger = AppToastMessenger.of(context);
  final errorText = L10n.of(context).oopsSomethingWentWrong;
  // Тот же предикат, что у SDK внутри startDirectChat: DM есть → initial_state
  // не применится, интент ставим отдельным PUT.
  final existing = activeClient.getDirectChatFromUserId(supportBot) != null;
  try {
    var intentFailed = false;
    final result = await showFutureLoadingDialog<String>(
      context: context,
      future: () async {
        final roomId =
            await (start?.call(supportBot) ??
                activeClient.ensureDirectChat(
                  supportBot,
                  initialState: intent == null || existing
                      ? null
                      : [
                          StateEvent(
                            type: supportIntentStateType,
                            stateKey: '',
                            content: intent.content,
                          ),
                        ],
                ));
        if (intent != null && existing) {
          try {
            await activeClient.setRoomStateWithKey(
              roomId,
              supportIntentStateType,
              '',
              intent.content,
            );
          } catch (e, s) {
            Logs().w(
              '[SupportChat] интент ${intent.wireValue} не записан',
              e,
              s,
            );
            intentFailed = true;
          }
        }
        return roomId;
      },
    );
    final roomId = result.result;
    if (roomId == null || !context.mounted) return;
    if (intentFailed) {
      messenger.show(errorText, tone: AppToastTone.error);
    }
    if (composerDraft != null) {
      await writeComposerDraft(store, roomId, composerDraft);
      if (!context.mounted) return;
    }
    context.go('/rooms/$roomId');
  } finally {
    _opening[activeClient] = null;
  }
}

enum _CompanyChoice { request, details }

/// «Создать компанию» (rail-«+», плашка на чипе «Компании»): попап с описанием
/// компаний и тремя кнопками столбиком — «Оставить заявку» открывает чат
/// поддержки сразу в сборе заявки, «Узнать подробности» — с вопросом о
/// компаниях (без заявки), «Отмена» и тап по фону ничего не шлют.
/// Своя адаптивная обёртка, а не `showOkCancelAlertDialog`: тот режет ширину до
/// 256 и не прокручивается, а текст — три абзаца со списком.
/// Спека: docs/superpowers/specs/2026-10-14-create-company-popup-design.md,
/// третья кнопка (2026-10-19) — RL-create-company-support-entry AC-17…22,
/// короткий текст без прокрутки (2026-10-21) — AC-23,
/// docs/superpowers/specs/2026-10-21-create-company-popup-short-text-plus-align-design.md.
Future<void> confirmCreateCompanyRequest(BuildContext context) async {
  // Второго попапа от двойного тапа не будет без своего гейта: push маршрута
  // глушит указатели до следующего кадра, а дальше вход закрыт барьером.
  final l10n = L10n.of(context);
  final choice = await showAdaptiveDialog<_CompanyChoice>(
    context: context,
    useRootNavigator: true,
    builder: (context) {
      // Порядок сверху вниз — по постановщику: заявка главная, затем
      // подробности, затем отмена. Три подписи в строку не влезают.
      final actions = [
        AdaptiveDialogAction(
          key: const ValueKey('create_company_intro_request'),
          bigButtons: true,
          borderRadius: AdaptiveDialogAction.topRadius,
          onPressed: () =>
              Navigator.of(context).pop<_CompanyChoice>(_CompanyChoice.request),
          autofocus: true,
          child: Text(l10n.createCompanyLeaveRequest),
        ),
        AdaptiveDialogAction(
          key: const ValueKey('create_company_intro_details'),
          bigButtons: true,
          borderRadius: AdaptiveDialogAction.centerRadius,
          onPressed: () =>
              Navigator.of(context).pop<_CompanyChoice>(_CompanyChoice.details),
          child: Text(l10n.createCompanyLearnMore),
        ),
        AdaptiveDialogAction(
          key: const ValueKey('create_company_intro_cancel'),
          bigButtons: true,
          borderRadius: AdaptiveDialogAction.bottomRadius,
          onPressed: () => Navigator.of(context).pop<_CompanyChoice>(),
          child: Text(l10n.cancel),
        ),
      ];
      return AlertDialog.adaptive(
        scrollable: true,
        // Текст должен влезать на телефоне без прокрутки (AC-23): дефолтные
        // поля 40 сужали Material-диалог на 360 dp до 280. Cupertino поля
        // игнорирует (ширина 270) — там держит только длина текста.
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: Text(l10n.createCompanyViaSupport),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(
            l10n.createCompanyIntroText,
            key: const ValueKey('create_company_intro_text'),
          ),
        ),
        // Material прокручивает только заголовок и текст, а блок кнопок —
        // неподвижный: три большие кнопки при крупном шрифте на низком экране
        // переносят подписи и не влезают (переполнение диалога). Поэтому у
        // столбца кнопок потолок в полэкрана и своя прокрутка. Cupertino
        // прокручивает кнопки сам.
        actions: switch (Theme.of(context).platform) {
          TargetPlatform.iOS || TargetPlatform.macOS => actions,
          _ => [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height / 2,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: actions,
                ),
              ),
            ),
          ],
        },
      );
    },
  );
  if (choice == null || !context.mounted) return;
  await openSupportChat(
    context,
    intent: switch (choice) {
      _CompanyChoice.request => SupportIntent.createCompanyRequest,
      _CompanyChoice.details => SupportIntent.createCompanyQuestion,
    },
  );
}
