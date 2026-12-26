import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/failover_routing_http_client.dart';
import 'package:liza/utils/mirror_manifest.dart';
import 'package:liza/utils/platform_infos.dart';
import 'settings_about_view.dart';

/// Экран «О приложении»: юридическая информация и атрибуция форкнутых компонентов.
///
/// Заменяет системный `showAboutDialog`: Flutter принудительно добавляет в него
/// кнопку «Посмотреть лицензии» (`MaterialLocalizations.viewLicensesButtonLabel`),
/// убрать её из `showAboutDialog` нельзя, а по требованию она показываться не
/// должна. `PlatformInfos.showDialog` при этом жив — у него остались вызовы с
/// экрана входа.
class SettingsAbout extends StatefulWidget {
  const SettingsAbout({super.key});

  @override
  SettingsAboutController createState() => SettingsAboutController();
}

class SettingsAboutController extends State<SettingsAbout> {
  static const int _debugTapThreshold = 7;

  /// Версия приложения; до загрузки `PackageInfo` строка пуста.
  String version = '';

  /// Номер сборки (`+NNNN`); пуст, если платформа его не отдала.
  String buildNumber = '';

  int _versionTapCount = 0;
  DateTime? _lastVersionTap;

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    final version = await PlatformInfos.getVersion();
    final buildNumber = await PlatformInfos.getBuildNumber();
    if (!mounted) return;
    setState(() {
      this.version = version;
      this.buildNumber = buildNumber;
    });
  }

  /// Скрытый QA/support вход в переключатель контура подключения (LABA-3210):
  /// 7 быстрых тапов по строке версии. Для обычных пользователей визуально
  /// ничего не меняется.
  void onVersionTap() {
    final now = DateTime.now();
    if (_lastVersionTap == null ||
        now.difference(_lastVersionTap!) > const Duration(seconds: 2)) {
      _versionTapCount = 1;
    } else {
      _versionTapCount++;
    }
    _lastVersionTap = now;
    if (_versionTapCount >= _debugTapThreshold) {
      _versionTapCount = 0;
      _showContourDebugDialog();
    }
  }

  Future<void> _showContourDebugDialog() async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final l10n = L10n.of(context);
          final selected = FailoverState.modeOverride;
          final activeLabel = FailoverState.isOnMirror
              ? l10n.debugContourStateMirror
              : l10n.debugContourStatePrimary;
          final manifestVersion = MirrorManifestStore.instance.current.version;

          Future<void> choose(ContourModeOverride mode) async {
            await FailoverState.setModeOverride(mode);
            setDialogState(() {});
          }

          return AlertDialog(
            title: Text(l10n.debugContourTitle),
            content: RadioGroup<ContourModeOverride>(
              groupValue: selected,
              onChanged: (v) {
                if (v != null) choose(v);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.debugContourStatus(activeLabel, manifestVersion),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  RadioListTile<ContourModeOverride>(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: ContourModeOverride.auto,
                    title: Text(l10n.debugContourModeAuto),
                  ),
                  RadioListTile<ContourModeOverride>(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: ContourModeOverride.forcePrimary,
                    title: Text(l10n.debugContourModePrimary),
                  ),
                  RadioListTile<ContourModeOverride>(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: ContourModeOverride.forceMirror,
                    title: Text(l10n.debugContourModeMirror),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  final ok = await MirrorManifestStore.instance.refresh();
                  if (!context.mounted) return;
                  setDialogState(() {});
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        ok
                            ? l10n.debugContourMirrorsUpdated
                            : l10n.debugContourMirrorsNotUpdated,
                      ),
                    ),
                  );
                },
                child: Text(l10n.debugContourRefreshMirrors),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(l10n.close),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SettingsAboutView(this);
}
