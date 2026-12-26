import 'package:flutter/material.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/utils/role_view.dart';
import 'package:liza/utils/user_role_service.dart';
import 'package:liza/widgets/matrix.dart';

/// Тег роли рядом с username. Подпись и цвет приходят с сервера через каталог
/// user_roles (код, русская подпись, опциональный hex-цвет). Исключение —
/// носители роли `ai`, не являющиеся настоящим ИИ (боты BotFather, @support):
/// им показываем клиентскую плашку «Бот» вместо каталожного «ИИ» (см. _render).
/// Когда у юзера нет роли (или роль не в кэше клиента) — виджет ничего
/// не рисует.
class UserRoleBadge extends StatelessWidget {
  final String? userId;
  final RoleView? _explicitRole;
  final double fontSize;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;

  /// Коды ролей, для которых плашку НЕ рисуем в этом месте, даже если роль есть в
  /// каталоге. Фильтр по стабильному `role.code` (не по подписи — она приходит с
  /// сервера). Пустой набор по умолчанию → поведение всех прежних call-site не
  /// меняется. Поиск людей передаёт сюда `{admin, moderator}`, чтобы служебные
  /// плашки не мелькали в результатах.
  final Set<String> hideRoleCodes;

  const UserRoleBadge({
    required String this.userId,
    this.fontSize = 10,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    this.margin,
    this.hideRoleCodes = const <String>{},
    super.key,
  }) : _explicitRole = null;

  /// Конструктор для тестов: рендерит указанную роль без обращения к
  /// Matrix.of(context) и UserRoleService.
  @visibleForTesting
  const UserRoleBadge.forTest({
    required RoleView? role,
    this.fontSize = 10,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    this.margin,
    this.hideRoleCodes = const <String>{},
    super.key,
  }) : userId = null,
       _explicitRole = role;

  /// Дефолт фона если в каталоге не задан цвет. Совпадает с зелёным,
  /// которым раньше отрисовывалась захардкоженная роль `ai`.
  static const Color _defaultBg = Color(0xFF4CAF50);

  @override
  Widget build(BuildContext context) {
    if (_explicitRole != null || userId == null) {
      return _render(context, _explicitRole);
    }
    final service = Matrix.of(context).userRoleService;
    return ValueListenableBuilder(
      valueListenable: service.rolesVersion,
      builder: (context, _, _) => _render(context, service.getRole(userId!)),
    );
  }

  Widget _render(BuildContext context, RoleView? role) {
    if (role == null) return const SizedBox.shrink();
    final developer =
        role.hasRole(UserRoleService.developerRole) &&
        !hideRoleCodes.contains(UserRoleService.developerRole);
    final showBadge =
        role.code != UserRoleService.userRole &&
        role.code != UserRoleService.developerRole &&
        !hideRoleCodes.contains(role.code);
    if (!showBadge && !developer) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    final mark = developer
        ? () {
            final l10n = L10n.of(context);
            return Semantics(
              label: l10n.developerRoleLabel,
              excludeSemantics: true,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.onSurface,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  child: Text(
                    l10n.developerMarkLetter,
                    style: TextStyle(
                      color: colorScheme.surface,
                      fontSize: fontSize + 1,
                      fontWeight: FontWeight.bold,
                      height: 1.2,
                    ),
                  ),
                ),
              ),
            );
          }()
        : null;
    if (!showBadge) {
      return Padding(padding: margin ?? EdgeInsets.zero, child: mark);
    }
    // Роль `ai` навешивается сервером на ВСЕ бот-аккаунты (liza —
    // настоящий ИИ; боты BotFather, служба поддержки @support, вручную помеченные
    // люди — не ИИ). Каталог отдаёт для роли `ai` label «ИИ» независимо от того,
    // кто носитель. Различаем по localpart:
    //   • настоящий AI (liza) → каталожный тег «ИИ»;
    //   • прочие носители роли `ai` → зелёная плашка «Бот» (клиентский L10n-текст,
    //     НЕ role.label — иначе покажется «ИИ»). @support сюда тоже попадает —
    //     продуктовое решение: показывать его как обычного бота.
    // Роль `ai` при этом не снимается — она гейтит поведение (нативные
    // кнопки/карточки через isAiUser). (Поглощает прежний _isSupportServiceBot.)
    final isNonAiBot =
        role.code == UserRoleService.aiRole &&
        userId != null &&
        !UserRoleService.isRealAiLocalpart(userId!);
    final bg = role.color ?? _defaultBg;
    final badge = Container(
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        isNonAiBot ? L10n.of(context).roleBadgeBot : role.label,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w500,
          color: _contrastForeground(bg),
        ),
      ),
    );
    if (mark == null) return badge;
    return Wrap(
      spacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [badge, mark],
    );
  }

  /// Подбираем цвет текста под фон: тёмные фоны получают белый текст,
  /// светлые — чёрный. Это работает для любых цветов из каталога без
  /// необходимости хранить пары bg/fg явно.
  Color _contrastForeground(Color bg) {
    final luminance = bg.computeLuminance();
    return luminance > 0.5 ? Colors.black : Colors.white;
  }
}
