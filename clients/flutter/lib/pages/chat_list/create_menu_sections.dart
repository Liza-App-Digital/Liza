enum CreateMenuAction { newRequest, group, channel, developers, invite }

/// Пункты, видимые только роли developer: рядом с подписью ставится
/// `DeveloperMark` (RL-developer-mark).
const developerOnlyActions = {CreateMenuAction.channel};

/// Пункты с визуальным акцентом (шестиугольник «+» и жирная подпись) — главное
/// действие меню (замечание Надежды 23.10: «сейчас все пункты равнозначны»).
const highlightedActions = {CreateMenuAction.newRequest};

/// Разделы меню «+» шапки списка чатов; между разделами — разделитель.
/// Пустой служебный блок не создаём, чтобы меню не заканчивалось разделителем.
List<List<CreateMenuAction>> createMenuSections({
  required bool isDeveloper,
  bool showNewRequest = true,
  bool showInvite = true,
}) => [
  [if (showNewRequest) CreateMenuAction.newRequest, CreateMenuAction.group],
  [if (showInvite) CreateMenuAction.invite, CreateMenuAction.developers],
  if (isDeveloper) [CreateMenuAction.channel],
];
