// Страж реестра регрессии: ledger:RL-matrix-sdk-upgrade (см. tests/registry/).
//
// Нижние границы `environment` в pubspec.yaml не ниже того, что реально
// требуют зависимости: matrix ≥7.5 — Dart 3.11 (Flutter 3.41). Иначе pub
// честно разрешает дерево только на нашем тулчейне, а у сборщика со старым
// Flutter ошибка всплывает в чужом пакете, а не в нашем pubspec.
// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

Version _lower(Object? constraint, String what) {
  expect(constraint, isA<String>(), reason: '$what не задан');
  final c = VersionConstraint.parse(constraint as String);
  expect(c, isA<VersionRange>(), reason: '$what: $constraint');
  final min = (c as VersionRange).min;
  expect(min, isNotNull, reason: '$what без нижней границы');
  return min!;
}

YamlMap _yaml(String path) =>
    loadYaml(File(path).readAsStringSync()) as YamlMap;

/// pubspec.yaml пакета [name] из `.dart_tool/package_config.json`.
YamlMap _dependencyPubspec(String name) {
  final config =
      jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
          as Map<String, Object?>;
  final pkg = (config['packages'] as List)
      .cast<Map<String, Object?>>()
      .singleWhere((p) => p['name'] == name);
  final root = Uri.parse('${pkg['rootUri']}/');
  final dir = root.isAbsolute
      ? root
      : Uri.file('${Directory.current.path}/.dart_tool/').resolveUri(root);
  return _yaml(dir.resolve('pubspec.yaml').toFilePath());
}

void main() {
  final env = _yaml('pubspec.yaml')['environment'] as YamlMap;
  final lockSdks = _yaml('pubspec.lock')['sdks'] as YamlMap;

  test('environment не ниже требований зависимостей '
      '[AC:RL-matrix-sdk-upgrade/16]', () {
    final sdk = _lower(env['sdk'], 'environment.sdk');
    final flutter = _lower(env['flutter'], 'environment.flutter');
    final matrixEnv = _dependencyPubspec('matrix')['environment'] as YamlMap;

    expect(
      sdk,
      greaterThanOrEqualTo(_lower(matrixEnv['sdk'], 'matrix: sdk')),
      reason: 'environment.sdk ниже требования matrix',
    );
    expect(
      sdk,
      greaterThanOrEqualTo(_lower(lockSdks['dart'], 'pubspec.lock: dart')),
      reason: 'environment.sdk ниже максимума зависимостей (pubspec.lock)',
    );
    expect(sdk, greaterThanOrEqualTo(Version(3, 11, 0)));
    expect(flutter, greaterThanOrEqualTo(Version(3, 41, 0)));
  });

  // С4 (спека 2026-11-27-matrix-18-vodozemac-010): matrix 18.0.0 требует
  // vodozemac ^0.10.0, нативная библиотека — из flutter_vodozemac той же
  // версии. Каретка пустила бы непроверенный minor в сторовую сборку.
  test('точные пины matrix 18.0.0 / vodozemac 0.10.0 '
      '[AC:RL-matrix-sdk-upgrade/22]', () {
    final deps = _yaml('pubspec.yaml')['dependencies'] as YamlMap;
    final locked = _yaml('pubspec.lock')['packages'] as YamlMap;
    const pins = {
      'matrix': '18.0.0',
      'vodozemac': '0.10.0',
      'flutter_vodozemac': '0.10.0',
    };
    for (final MapEntry(key: name, value: version) in pins.entries) {
      expect(deps[name], version, reason: '$name в pubspec.yaml');
      expect(
        (locked[name] as YamlMap)['version'],
        version,
        reason: '$name в pubspec.lock',
      );
    }
  });
}
