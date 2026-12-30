import 'dart:async';

import 'package:flutter/material.dart';

import 'package:async/async.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/localized_exception_extension.dart';
import 'package:liza/widgets/adaptive_dialogs/adaptive_dialog_action.dart';

/// Displays a loading dialog which reacts to the given [future]. The dialog
/// will be dismissed and the value will be returned when the future completes.
/// If an error occured, then [onError] will be called and this method returns
/// null.
Future<Result<T>> showFutureLoadingDialog<T>({
  required BuildContext context,
  Future<T> Function()? future,
  Future<T> Function(void Function(double?) setProgress)? futureWithProgress,
  String? title,
  String? backLabel,
  bool barrierDismissible = false,
  bool delay = true,
  ExceptionContext? exceptionContext,
  bool ignoreError = false,
  VoidCallback? onCancel,
  bool allowRetry = false,
}) async {
  assert(future != null || futureWithProgress != null);
  final onProgressStream = StreamController<double?>.broadcast();
  var cancelNotified = false;
  void notifyCancel() {
    if (cancelNotified) return;
    cancelNotified = true;
    onCancel?.call();
  }

  Future<T> runAttempt() =>
      futureWithProgress?.call((p) {
        if (!onProgressStream.isClosed) onProgressStream.add(p);
      }) ??
      future!();

  final futureExec = runAttempt();
  final resultFuture = ResultFuture(futureExec);

  if (delay) {
    var i = 3;
    while (i > 0) {
      final result = resultFuture.result;
      if (result != null) {
        if (result.isError) break;
        unawaited(onProgressStream.close());
        return result;
      }
      await Future.delayed(const Duration(milliseconds: 100));
      i--;
    }
    // Вызывающий виджет мог исчезнуть за время задержки (GlitchTip #92):
    // диалог показать негде, но операция уже запущена — дожидаемся её.
    if (!context.mounted) {
      try {
        return await Result.capture(futureExec);
      } finally {
        unawaited(onProgressStream.close());
      }
    }
  }

  try {
    final result = await showAdaptiveDialog<Result<T>>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (BuildContext context) => LoadingDialog<T>(
        future: futureExec,
        title: title,
        backLabel: backLabel,
        exceptionContext: exceptionContext,
        onProgressStream: onProgressStream.stream,
        onCancel: onCancel == null ? null : notifyCancel,
        retryBuilder: allowRetry
            ? () {
                cancelNotified = false;
                if (!onProgressStream.isClosed) onProgressStream.add(null);
                return runAttempt();
              }
            : null,
      ),
    );
    if (result == null) {
      notifyCancel();
      return Result.error(
        Exception('FutureDialog canceled'),
        StackTrace.current,
      );
    }
    return result;
  } finally {
    unawaited(onProgressStream.close());
  }
}

class LoadingDialog<T> extends StatefulWidget {
  final String? title;
  final String? backLabel;
  final Future<T> future;
  final ExceptionContext? exceptionContext;
  final Stream<double?> onProgressStream;
  final VoidCallback? onCancel;
  final Future<T> Function()? retryBuilder;

  const LoadingDialog({
    super.key,
    required this.future,
    this.title,
    this.backLabel,
    this.exceptionContext,
    required this.onProgressStream,
    this.onCancel,
    this.retryBuilder,
  });

  @override
  LoadingDialogState<T> createState() => LoadingDialogState<T>();
}

class LoadingDialogState<T> extends State<LoadingDialog<T>> {
  Object? exception;
  StackTrace? stackTrace;
  int _attemptToken = 0;
  bool _settled = false;

  /// Свой роут — чтобы завершать ИМЕННО его. `Navigator.pop` снимает верхний
  /// роут навигатора: при двух стековых диалогах первый завершившийся снимал
  /// чужой (и отдавал ему свой результат), а свой висел модально до перезапуска
  /// приложения (инцидент 2026-09-16, Windows).
  ModalRoute<Object?>? _route;

  @override
  void initState() {
    super.initState();
    _bindFuture(widget.future);
  }

  void _bindFuture(Future<T> future) {
    final token = ++_attemptToken;
    future.then(
      (result) {
        if (!mounted || token != _attemptToken) return;
        _settled = true;
        _finish(Result.value(result));
      },
      onError: (Object e, StackTrace s) {
        if (!mounted || token != _attemptToken) return;
        setState(() {
          exception = e;
          stackTrace = s;
        });
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route ??= ModalRoute.of(context);
  }

  @override
  void dispose() {
    if (!_settled && exception == null) {
      widget.onCancel?.call();
    }
    super.dispose();
  }

  void _finish(Result<T>? result) {
    final route = _route;
    if (!mounted || route == null) return;
    final navigator = route.navigator;
    if (navigator == null) return;
    if (route.isCurrent) {
      navigator.pop<Result<T>>(result);
    } else {
      navigator.removeRoute(route, result);
    }
  }

  void _cancelLoading() {
    widget.onCancel?.call();
    _finish(null);
  }

  void _retry() {
    final builder = widget.retryBuilder;
    if (builder == null) return;
    setState(() {
      exception = null;
      stackTrace = null;
    });
    _bindFuture(builder());
  }

  @override
  Widget build(BuildContext context) {
    final exception = this.exception;
    final titleLabel = exception != null
        ? exception.toLocalizedString(context, widget.exceptionContext)
        : widget.title ?? L10n.of(context).loadingPleaseWait;

    return AlertDialog.adaptive(
      title: exception == null
          ? null
          : Icon(
              Icons.error_outline_outlined,
              color: Theme.of(context).colorScheme.error,
              size: 48,
            ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 256),
        child: Row(
          crossAxisAlignment: .center,
          children: [
            if (exception == null) ...[
              StreamBuilder(
                stream: widget.onProgressStream,
                builder: (context, snapshot) =>
                    CircularProgressIndicator.adaptive(value: snapshot.data),
              ),
              const SizedBox(width: 20),
            ],
            Expanded(
              child: Text(
                titleLabel,
                maxLines: 4,
                textAlign: exception == null ? TextAlign.left : null,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
      actions: exception == null
          ? (widget.onCancel == null
                ? null
                : [
                    AdaptiveDialogAction(
                      onPressed: _cancelLoading,
                      child: Text(L10n.of(context).cancel),
                    ),
                  ])
          : [
              if (widget.retryBuilder != null)
                AdaptiveDialogAction(
                  onPressed: _retry,
                  child: Text(L10n.of(context).retry),
                ),
              AdaptiveDialogAction(
                onPressed: () {
                  _settled = true;
                  _finish(Result.error(exception, stackTrace));
                },
                child: Text(widget.backLabel ?? L10n.of(context).close),
              ),
            ],
    );
  }
}

extension DeprecatedApiAccessExtension<T> on Result<T> {
  T? get result => asValue?.value;

  Object? get error => asError?.error;
}
