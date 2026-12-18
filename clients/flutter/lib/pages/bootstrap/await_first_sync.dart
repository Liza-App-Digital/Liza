/// Ждёт первую синхронизацию перед настройкой ключей шифрования.
///
/// Сразу после входа `client.accountData` пуст: SDK объявляет `loggedIn` раньше
/// первого `/sync`. `Bootstrap`, созданный в этот момент, считает, что
/// шифрования у аккаунта нет, и заводит НОВЫЙ ключ хранилища поверх имеющегося
/// (на проде 07.12 — 33 аккаунта из 40, где основной ключ не открывает секреты).
///
/// `if`, а не `while`: SDK шлёт `onSync` до записи `prevBatch`, цикл ждал бы
/// лишний long-poll.
Future<void> awaitFirstSync({
  required String? prevBatch,
  required Stream<Object?> onSync,
}) async {
  if (prevBatch == null) await onSync.first;
}
