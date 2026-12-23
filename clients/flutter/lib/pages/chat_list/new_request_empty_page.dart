import 'dart:async';

import 'package:flutter/material.dart';

import 'package:cross_file/cross_file.dart';
import 'package:go_router/go_router.dart';
import 'package:matrix/matrix.dart' hide Visibility;
import 'package:record/record.dart';

import 'package:liza/config/app_config.dart';
import 'package:liza/config/themes.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/chat/recording_input_row.dart';
import 'package:liza/pages/chat/recording_view_model.dart';
import 'package:liza/utils/voice_recording_guard.dart';
import 'package:liza/utils/composer_enter_key.dart';
import 'package:liza/utils/liza_new_request.dart';
import 'package:liza/utils/new_request_texts.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/voice_file_probe.dart';
import 'package:liza/utils/voice_recording_codec.dart';
import 'package:liza/utils/update_policy.dart';
import 'package:liza/widgets/matrix.dart';
import 'package:liza/widgets/update_read_only_bar.dart';

/// Правая панель на компьютере, когда чат не выбран (`/rooms` в column-mode):
/// вместо пустого силуэта — новый запрос к Лизе (задача 14, макет Надежды
/// «Какую задачу решим, Надежда?»). Отправка = «Новый запрос» с этим текстом
/// первым сообщением (`sendNewLizaRequest`).
///
/// Голосом (LABA-3257) — как в чатах: при пустом поле вместо стрелки микрофон,
/// нажатие открывает ту же панель записи (корзина, пауза, таймер, стрелка).
/// Стрелка создаёт чат запроса, голосовое уходит в него первым сообщением, Лиза
/// отвечает по расшифровке (`sendNewLizaVoiceRequest`).
class NewRequestEmptyPage extends StatefulWidget {
  const NewRequestEmptyPage({super.key, this.showBackButton = false});

  /// Узкий экран: окно открыто отдельным маршрутом и нуждается в «назад».
  final bool showBackButton;

  /// Подмены записи в тестах: рекордер, проверка файла, наличие микрофона.
  @visibleForTesting
  static AudioRecorder Function()? debugCreateRecorder;
  @visibleForTesting
  static VoiceFileProbe? debugProbeFile;
  @visibleForTesting
  static bool? debugCanRecord;

  static bool get canRecord =>
      debugCanRecord ?? PlatformInfos.platformCanRecord;

  @override
  State<NewRequestEmptyPage> createState() => _NewRequestEmptyPageState();
}

/// Имя для заголовка: первое слово displayname. Email/MXID вместо имени и
/// пустое имя — заголовок без обращения.
@visibleForTesting
String? greetingFirstName(String? displayName) {
  final first = (displayName ?? '').trim().split(RegExp(r'\s+')).first;
  if (first.isEmpty || first.contains('@')) return null;
  return first;
}

/// Серверные тексты — только русские: для остальных языков они не переведены.
List<String>? _remoteOr(List<String>? remote, String locale) =>
    (remote == null || remote.isEmpty || !locale.startsWith('ru'))
    ? null
    : remote;

@visibleForTesting
List<String> newRequestExamples(L10n l10n, [NewRequestContent? content]) =>
    _remoteOr(content?.examples, l10n.localeName) ??
    [
      l10n.newRequestExample1,
      l10n.newRequestExample2,
      l10n.newRequestExample3,
      l10n.newRequestExample4,
      l10n.newRequestExample5,
      l10n.newRequestExample6,
    ];

@visibleForTesting
List<String> newRequestPresets(L10n l10n, [NewRequestContent? content]) =>
    _remoteOr(content?.presets, l10n.localeName) ??
    [l10n.newRequestPreset1, l10n.newRequestPreset2, l10n.newRequestPreset3];

class _NewRequestEmptyPageState extends State<NewRequestEmptyPage> {
  static const double _maxWidth = 560;

  /// Морф «строка уезжает вниз, вопрос всплывает» (видео 23.10) — укладывается
  /// в создание комнаты (~1 с), переход его не ждёт.
  static const Duration _morph = Duration(milliseconds: 350);

  final TextEditingController _controller = TextEditingController();
  late final FocusNode _focusNode = FocusNode(onKeyEvent: _onKeyEvent);

  bool _sending = false;

  RecordingViewModelState? _recording;

  // Чат, созданный под голосовое, которое ещё не отправлено.
  String? _voiceRoomId;
  Client? _voiceClient;

  NewRequestContent? _content;

  // Вопрос в пузыре морфа. Живёт дольше `_sending`: после успеха панель
  // уходит под чат, и откат анимации был бы виден в кроссфейде. Сбрасывается
  // при ошибке или когда панель снова на экране.
  String? _morphText;
  bool _visible = true;

  // После успеха панель ещё ~300 мс на экране под кроссфейдом: свёрнутые
  // плашки и кнопка не должны принять второй запрос (Tab + Enter).
  bool get _busy => _sending || _morphText != null;

  // Профиль кэшируется на клиента: при смене аккаунта страница не
  // пересоздаётся, а запрос в build на каждый кадр недопустим.
  Client? _profileClient;
  Future<Profile>? _profile;

  Future<Profile>? _ownProfile(Client client) {
    if (!identical(client, _profileClient)) {
      _profileClient = client;
      _profile = client.userID == null ? null : client.fetchOwnProfile();
    }
    return _profile;
  }

  @override
  void initState() {
    super.initState();
    final texts = NewRequestTexts.instance..applyFetched();
    _content = texts.current;
    texts.ensureLoaded().then((_) {
      if (!mounted || _content != null) return;
      setState(() => _content = texts.current);
    });
    texts.refresh(Matrix.of(context).client.homeserver?.host);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Панель снова на экране: Overlay вернул ей TickerMode, либо она снова
    // верхний маршрут — второе срабатывает и при «назад» посреди перехода,
    // когда панель ещё не успела уйти в offstage.
    final visible =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    if (visible && !_visible && !_sending) _morphText = null;
    _visible = visible;
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _send([String? preset]) async {
    final text = (preset ?? _controller.text).trim();
    if (_busy || text.isEmpty || (_recording?.isRecording ?? false)) return;
    if (blockedByUpdateReadOnly(context)) return;
    // Флаг — до первого await: Enter приходит в обход кнопки и раньше, чем
    // откроется барьер-диалог.
    setState(() {
      _sending = true;
      _morphText = text;
    });
    var opened = false;
    try {
      opened = await sendNewLizaRequest(context, text);
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          if (!opened) {
            _morphText = null;
            // Плашка не трогала поле — при ошибке её текст встаёт в него,
            // но только в пустое: набранное человеком не затираем.
            if (preset != null && _controller.text.trim().isEmpty) {
              _controller.text = preset;
            }
          }
        });
      }
    }
    // Панель остаётся под открытым чатом в стеке /rooms — без очистки текст
    // встретил бы человека при возврате. При ошибке текст остаётся; набранное
    // до тапа по плашке — тоже.
    if (opened && mounted && preset == null) _controller.clear();
  }

  void _startVoice(RecordingViewModelState recording) {
    if (_busy || recording.isRecording) return;
    if (blockedByUpdateReadOnly(context)) return;
    _voiceRoomId = null;
    recording.startRecording(
      Matrix.of(context).client,
      onMaxDurationReached: _sendVoice,
    );
  }

  /// Стрелка панели записи: байты читаются до возврата — после него модель
  /// записи сбрасывается и на Web освобождает blob.
  Future<void> _sendVoice(
    String path,
    int duration,
    List<int> waveform,
    String? fileName,
  ) async {
    // Выход без исключения модель записи считает отправкой и стирает файл.
    if (_busy) throw StateError('new request is busy');
    final audio = XFile(path);
    final bytes = await audio.readAsBytes();
    if (!mounted) return;
    // После смены аккаунта чужой чат повтору не годится.
    final client = Matrix.of(context).client;
    if (!identical(client, _voiceClient)) {
      _voiceClient = client;
      _voiceRoomId = null;
    }
    final name = fileName ?? audio.name;
    final file = MatrixAudioFile(
      bytes: bytes,
      name: name,
      mimeType: voiceMimeForFileName(
        name,
        isWeb: PlatformInfos.isWeb,
        isWindows: PlatformInfos.isWindows,
      ),
    );
    setState(() {
      _sending = true;
      _morphText = L10n.of(context).voiceMessage;
    });
    var opened = false;
    try {
      opened = await sendNewLizaVoiceRequest(
        context,
        file,
        duration: duration,
        waveform: waveform,
        roomId: _voiceRoomId,
        onRoomCreated: (id) => _voiceRoomId = id,
      );
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          if (!opened) _morphText = null;
        });
      }
    }
    if (!opened) throw StateError('voice request was not sent');
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent evt) =>
      composerEnterKey(
        evt,
        _controller.value,
        isMobile: PlatformInfos.isMobile,
        onSend: _send,
      ) ??
      KeyEventResult.ignored;

  /// Блок, который при морфе гаснет и сворачивается вверх.
  Widget _collapsing({required bool hidden, required Widget child}) => ClipRect(
    child: AnimatedAlign(
      duration: _morph,
      curve: Curves.easeInOut,
      alignment: Alignment.bottomCenter,
      heightFactor: hidden ? 0 : 1,
      child: AnimatedOpacity(
        duration: _morph,
        opacity: hidden ? 0 : 1,
        child: child,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final client = Matrix.of(context).client;
    final morphText = _morphText;
    final morphed = morphText != null;
    final page = Scaffold(
      // Невидимый appbar, как у EmptyPage: светлый статус-бар на Android-планшетах.
      appBar: AppBar(
        automaticallyImplyLeading: widget.showBackButton,
        elevation: 0,
        backgroundColor: Colors.transparent,
      ),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, viewport) {
            final compactHeight = viewport.maxHeight < 560;
            final logoSize = compactHeight ? 40.0 : 64.0;
            return AnimatedAlign(
              duration: _morph,
              curve: Curves.easeInOut,
              alignment: morphed ? Alignment.bottomCenter : Alignment.center,
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    // Панель бывает уже порога колонок: mini App сбоку форсирует их.
                    horizontal: constraints.maxWidth < 400 ? 16 : 32,
                    vertical: compactHeight ? 12 : 32,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: _maxWidth),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _collapsing(
                          hidden: morphed,
                          child: Column(
                            key: const Key('new_request_header'),
                            children: [
                              ClipRRect(
                                key: const Key('new_request_logo'),
                                borderRadius: BorderRadius.circular(20),
                                child: Container(
                                  color: Colors.black,
                                  padding: const EdgeInsets.all(8),
                                  child: Image.asset(
                                    'assets/logo.png',
                                    width: logoSize,
                                    height: logoSize,
                                    filterQuality: FilterQuality.medium,
                                  ),
                                ),
                              ),
                              SizedBox(height: compactHeight ? 12 : 24),
                              FutureBuilder<Profile>(
                                future: _ownProfile(client),
                                builder: (context, snapshot) {
                                  final name = greetingFirstName(
                                    snapshot.data?.displayName,
                                  );
                                  return Text(
                                    name == null
                                        ? l10n.newRequestGreetingNoName
                                        : l10n.newRequestGreeting(name),
                                    key: const Key('new_request_greeting'),
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.headlineSmall
                                        ?.copyWith(
                                          fontSize: compactHeight ? 20 : null,
                                          fontWeight: FontWeight.w600,
                                        ),
                                  );
                                },
                              ),
                              const SizedBox(height: 8),
                              Text(
                                NewRequestEmptyPage.canRecord
                                    ? l10n.newRequestSubtitleVoice
                                    : l10n.newRequestSubtitle,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                              SizedBox(height: compactHeight ? 16 : 24),
                            ],
                          ),
                        ),
                        _collapsing(
                          hidden: !morphed,
                          child: _questionBubble(theme, morphText ?? ''),
                        ),
                        ValueListenableBuilder<UpdatePolicy>(
                          valueListenable: UpdatePolicyController.current,
                          builder: (context, policy, _) => policy.readOnly
                              ? const UpdateReadOnlyBar()
                              : Column(
                                  children: [
                                    _composer(theme, l10n, morphed),
                                    _collapsing(
                                      hidden: morphed,
                                      child: _presets(l10n),
                                    ),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    // Узкий экран — отдельный маршрут: «назад» с идущей или неушедшей записью
    // спрашивает, как в чате.
    return ValueListenableBuilder<ActiveVoiceRecording?>(
      valueListenable: VoiceRecordingGuard.notifier,
      builder: (context, recording, child) => PopScope(
        canPop: !widget.showBackButton || recording == null,
        onPopInvokedWithResult: (pop, _) async {
          if (pop) return;
          final canLeave = await VoiceRecordingGuard.confirmLeave(context);
          if (canLeave && context.mounted && context.canPop()) context.pop();
        },
        child: child!,
      ),
      child: page,
    );
  }

  /// Вопрос справа в цветах своего сообщения — как он встанет в чате.
  Widget _questionBubble(ThemeData theme, String text) => Align(
    alignment: Alignment.centerRight,
    child: Padding(
      padding: const EdgeInsets.only(bottom: 16, left: 48),
      child: Container(
        key: const Key('new_request_bubble'),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: theme.bubbleColor,
          borderRadius: BorderRadius.circular(AppConfig.borderRadius),
        ),
        child: Text(
          text,
          maxLines: 6,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: theme.onBubbleColor,
          ),
        ),
      ),
    ),
  );

  Widget _presets(L10n l10n) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final presets = newRequestPresets(l10n, _content);
        final compact = constraints.maxWidth <= 520;
        final theme = Theme.of(context);
        final fontSize = constraints.maxWidth < 340 ? 12.0 : 13.0;
        final style =
            (theme.chipTheme.labelStyle ?? theme.textTheme.labelLarge!)
                .copyWith(
                  fontSize: compact ? fontSize : null,
                  fontWeight: MediaQuery.boldTextOf(context)
                      ? FontWeight.bold
                      : null,
                );
        final horizontalPadding = compact ? 8.0 : 16.0;
        final textScaler = MediaQuery.textScalerOf(context);
        final halfWidth = (constraints.maxWidth - 8) / 2;
        final enlarged = compact && textScaler.scale(fontSize) > fontSize * 1.3;
        var paired = compact && !enlarged;
        final naturalWidths = <double>[];
        // Измеряем тем же стилем, что RawChip, за вычетом полей и рамки.
        // Длинные подписи получают всю ширину, а не меньший системный шрифт.
        if (paired) {
          for (var i = 0; i < presets.length - presets.length % 2; i++) {
            final painter = TextPainter(
              text: TextSpan(text: presets[i], style: style),
              textDirection: Directionality.of(context),
              textScaler: textScaler,
              locale: Localizations.maybeLocaleOf(context),
              maxLines: 2,
            )..layout(maxWidth: halfWidth - horizontalPadding * 2 - 2);
            final naturalWidth =
                painter.maxIntrinsicWidth + horizontalPadding * 2 + 2;
            naturalWidths.add(naturalWidth < 48 ? 48 : naturalWidth);
            final exceeds = painter.didExceedMaxLines;
            painter.dispose();
            if (exceeds) {
              paired = false;
              break;
            }
          }
        }

        Widget chip(int i) => ActionChip(
          key: Key('new_request_preset_$i'),
          // RawChip задаёт подписи maxLines 1 без переноса: на узкой панели
          // (mini App сбоку, крупный системный шрифт) текст гас на краю.
          // maxLines: null не снимает лимит — Text берёт его из DefaultTextStyle.
          // Поля — внутри подписи, не у чипа: высоту RawChip меряет по
          // подписи во всю свою ширину, а кладёт её уже за вычетом полей и
          // срезает лишнюю строку (текст влез в ширину, но не в ширину − поля).
          padding: EdgeInsets.zero,
          labelPadding: EdgeInsets.zero,
          labelStyle: enlarged
              ? style.copyWith(
                  color: _busy
                      ? theme.colorScheme.onSurface.withValues(alpha: 0.38)
                      : theme.colorScheme.primary,
                )
              : style,
          backgroundColor: enlarged ? Colors.transparent : null,
          disabledColor: enlarged ? Colors.transparent : null,
          side: enlarged ? BorderSide.none : null,
          materialTapTargetSize: MaterialTapTargetSize.padded,
          visualDensity: VisualDensity.standard,
          label: SizedBox(
            width: enlarged ? double.infinity : null,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: horizontalPadding,
                vertical: 8,
              ),
              child: Text(
                presets[i],
                softWrap: true,
                // Сервер допускает до 80 символов: даже на узкой панели
                // при крупном шрифте каждая строка остаётся доступна.
                maxLines: 80,
                overflow: TextOverflow.ellipsis,
                textAlign: enlarged ? TextAlign.start : TextAlign.center,
              ),
            ),
          ),
          onPressed: _busy ? null : () => _send(presets[i]),
        );

        if (enlarged) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < presets.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                chip(i),
              ],
            ],
          );
        }
        if (!paired) {
          return Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [for (var i = 0; i < presets.length; i++) chip(i)],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < presets.length; i += 2) ...[
              if (i > 0) const SizedBox(height: 8),
              if (i + 1 == presets.length)
                Center(child: chip(i))
              else
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    // Не заставляем длинную подпись переноситься, если
                    // короткий сосед оставляет ей достаточно места в паре.
                    if (naturalWidths[i] + naturalWidths[i + 1] + 8 <=
                        constraints.maxWidth) ...[
                      chip(i),
                      const SizedBox(width: 8),
                      chip(i + 1),
                    ] else ...[
                      Flexible(child: chip(i)),
                      const SizedBox(width: 8),
                      Flexible(child: chip(i + 1)),
                    ],
                  ],
                ),
            ],
          ],
        );
      },
    ),
  );

  Widget _composer(ThemeData theme, L10n l10n, bool morphed) {
    final fieldStyle = theme.textTheme.bodyLarge;
    return AnimatedContainer(
      key: const Key('new_request_composer'),
      duration: _morph,
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        // При морфе рамка гаснет — поле становится похоже на строку чата.
        borderRadius: BorderRadius.circular(morphed ? 28 : 20),
        border: Border.all(
          color: morphed
              ? theme.colorScheme.outlineVariant
              : theme.colorScheme.primary,
        ),
      ),
      child: RecordingViewModel(
        createRecorder: NewRequestEmptyPage.debugCreateRecorder,
        probeFile: NewRequestEmptyPage.debugProbeFile,
        builder: (context, state) {
          // Плашки и Enter вне панели записи читают её состояние отсюда.
          final recording = _recording = state;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Stack(
                  children: [
                    // Поле остаётся в дереве под записью: фокус и набранный
                    // текст переживают её, а высота поля не прыгает.
                    Visibility(
                      visible: !recording.isRecording,
                      maintainState: true,
                      maintainAnimation: true,
                      maintainSize: true,
                      child: Stack(
                        children: [
                          Semantics(
                            hint: l10n.newRequestHint,
                            child: TextField(
                              key: const Key('new_request_field'),
                              controller: _controller,
                              focusNode: _focusNode,
                              readOnly: _busy,
                              autofocus: true,
                              minLines: 2,
                              maxLines: 8,
                              keyboardType: TextInputType.multiline,
                              textInputAction: TextInputAction.newline,
                              style: fieldStyle,
                              decoration: const InputDecoration(
                                border: InputBorder.none,
                                contentPadding: EdgeInsets.symmetric(
                                  vertical: 12,
                                ),
                              ),
                            ),
                          ),
                          // Подсказка — оверлеем: hintText перестраивал бы поле на
                          // каждый символ.
                          Positioned.fill(
                            child: IgnorePointer(
                              child: ExcludeSemantics(
                                child: ValueListenableBuilder<TextEditingValue>(
                                  valueListenable: _controller,
                                  builder: (context, value, _) {
                                    final empty = value.text.isEmpty;
                                    return Opacity(
                                      // Opacity, а не if: состояние кругов не сбрасывается от набора.
                                      opacity: empty && !morphed ? 1 : 0,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 12,
                                        ),
                                        child: NewRequestTypewriter(
                                          examples: newRequestExamples(
                                            l10n,
                                            _content,
                                          ),
                                          active: empty && !_busy,
                                          style: fieldStyle?.copyWith(
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant
                                                .withValues(alpha: 0.6),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Та же панель записи, что в чатах.
                    if (recording.isRecording)
                      Positioned.fill(
                        child: Align(
                          child: RecordingInputRow(
                            key: const Key('new_request_recording'),
                            state: recording,
                            onSend: _sendVoice,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (!recording.isRecording)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _controller,
                  builder: (context, value, _) =>
                      _actionButton(l10n, recording, value),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _actionButton(
    L10n l10n,
    RecordingViewModelState recording,
    TextEditingValue value,
  ) {
    if (value.text.trim().isEmpty &&
        !_sending &&
        NewRequestEmptyPage.canRecord) {
      return IconButton.filled(
        key: const Key('new_request_mic'),
        tooltip: l10n.voiceMessage,
        icon: const Icon(Icons.mic_none_outlined),
        onPressed: _busy ? null : () => _startVoice(recording),
      );
    }
    return IconButton.filled(
      key: const Key('new_request_send'),
      tooltip: l10n.send,
      // Барьер-диалога больше нет: пока создаётся чат (~1 с), отклик — здесь.
      icon: _sending
          ? const SizedBox.square(
              key: Key('new_request_sending'),
              dimension: 20,
              child: CircularProgressIndicator.adaptive(strokeWidth: 2),
            )
          : const Icon(Icons.arrow_upward),
      onPressed: _busy || value.text.trim().isEmpty ? null : _send,
    );
  }
}

/// Примеры запросов «печатаются» и стираются по кругу (видео 23.10: «как
/// будто они здесь автоматически вбиваются, стираются»).
///
/// AnimationController, а не Timer: под открытым чатом панель остаётся в
/// стеке, и Overlay глушит её тикеры — таймер крутился бы вхолостую. После
/// [loops] кругов встаёт на первом примере: бесконечная анимация вешает
/// `pumpAndSettle` интеграционных тестов на macOS. Новый показ панели
/// запускает круги заново.
class NewRequestTypewriter extends StatefulWidget {
  const NewRequestTypewriter({
    required this.examples,
    required this.active,
    this.style,
    super.key,
  });

  final List<String> examples;

  /// Поле пустое и запрос не отправляется.
  final bool active;
  final TextStyle? style;

  static const Duration typeStep = Duration(milliseconds: 45);
  static const Duration eraseStep = Duration(milliseconds: 25);
  static const Duration hold = Duration(milliseconds: 1600);
  static const Duration gap = Duration(milliseconds: 400);
  static const int loops = 2;

  static Duration cycleOf(String example) {
    final n = example.characters.length;
    return typeStep * n + hold + eraseStep * n + gap;
  }

  @override
  State<NewRequestTypewriter> createState() => _NewRequestTypewriterState();
}

class _NewRequestTypewriterState extends State<NewRequestTypewriter>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(vsync: this)
    ..addListener(_tick)
    ..addStatusListener(_onStatus);
  late final ValueNotifier<String> _shown = ValueNotifier(
    widget.examples.first,
  );

  int _index = 0;
  int _loopsLeft = NewRequestTypewriter.loops;
  bool _visible = true;

  bool get _done => _loopsLeft == 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible && !_visible) _restart();
    _visible = visible;
    _sync();
  }

  @override
  void didUpdateWidget(NewRequestTypewriter oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _anim.dispose();
    _shown.dispose();
    super.dispose();
  }

  void _restart() {
    _anim.stop();
    _index = 0;
    _loopsLeft = NewRequestTypewriter.loops;
  }

  void _sync() {
    final animate =
        widget.active && !_done && !MediaQuery.disableAnimationsOf(context);
    if (!animate) {
      _anim.stop();
      if (_done || MediaQuery.disableAnimationsOf(context)) {
        _shown.value = widget.examples.first;
      }
      return;
    }
    if (_anim.isAnimating) return;
    // Возобновление после паузы — с начала текущего примера.
    _anim.duration = NewRequestTypewriter.cycleOf(widget.examples[_index]);
    _anim.forward(from: 0);
  }

  void _tick() {
    final text = widget.examples[_index].characters;
    final n = text.length;
    final t = _anim.value * _anim.duration!.inMicroseconds;
    final typed = (NewRequestTypewriter.typeStep * n).inMicroseconds;
    final held = typed + NewRequestTypewriter.hold.inMicroseconds;
    final erased = held + (NewRequestTypewriter.eraseStep * n).inMicroseconds;
    final int visible;
    if (t < typed) {
      visible = (t / NewRequestTypewriter.typeStep.inMicroseconds).floor() + 1;
    } else if (t < held) {
      visible = n;
    } else if (t < erased) {
      visible =
          n -
          ((t - held) / NewRequestTypewriter.eraseStep.inMicroseconds).floor();
    } else {
      visible = 0;
    }
    _shown.value = text.take(visible.clamp(0, n)).toString();
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    _index = (_index + 1) % widget.examples.length;
    if (_index == 0) _loopsLeft--;
    _sync();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: _shown,
    builder: (context, text, _) => Text(
      text,
      key: const Key('new_request_typewriter'),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: widget.style,
    ),
  );
}
