import 'package:matrix/matrix.dart';

/// matrix 16 переименовал `directlyVerifiedOnly` в `verifiedOnly` и оставил
/// старое значение deprecated-дублем. У пользователей настройка хранится по
/// имени (`AppSettings.shareKeysWith`), поэтому старое имя ещё встретится:
/// сводим его к новому, иначе в выпадающем списке два одинаковых пункта, а
/// сохранённое старое значение не совпало бы ни с одним из них.
extension ShareKeysWithCurrent on ShareKeysWith {
  ShareKeysWith get current =>
      // ignore: deprecated_member_use
      this == ShareKeysWith.directlyVerifiedOnly
      ? ShareKeysWith.verifiedOnly
      : this;
}

ShareKeysWith shareKeysWithFromName(String? name) => ShareKeysWith.values
    .firstWhere((share) => share.name == name, orElse: () => ShareKeysWith.all)
    .current;
