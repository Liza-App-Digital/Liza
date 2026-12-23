// ledger:RL-stories-create-all-platforms
// Настоящий StoriesBar: «плюс» на «Моём сторис» виден и открывает выбор файла
// на компьютере и на телефоне. Web хостовым тестом не подменить (kIsWeb).

// ignore_for_file: depend_on_referenced_packages

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:matrix/matrix.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/stories/stories_bar.dart';
import 'package:liza/utils/platform_infos.dart';
import 'package:liza/utils/stories/frequent_contacts.dart';
import 'package:liza/widgets/app_lock.dart';
import 'package:liza/widgets/matrix.dart';

import '../../utils/test_client.dart';

class _Matrix extends MatrixState {
  _Matrix(this._client, this._store);
  final Client _client;
  final SharedPreferences _store;
  @override
  Client get client => _client;
  @override
  SharedPreferences get store => _store;
  @override
  bool isAiUser(String userId) => false;
}

class _FilePicker extends FilePicker with MockPlatformInterfaceMixin {
  final requested = <List<String>?>[];
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool? allowCompression,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    requested.add(allowedExtensions);
    return null;
  }
}

class _ImagePicker extends ImagePickerPlatform with MockPlatformInterfaceMixin {
  int calls = 0;
  @override
  Future<List<XFile>> getMedia({required MediaOptions options}) async {
    calls++;
    return const [];
  }
}

void main() {
  setUp(FrequentContactsCache.instance.reset);
  tearDown(() => PlatformInfos.debugIsMobileOverride = null);

  for (final mobile in [false, true]) {
    testWidgets('«плюс» виден и открывает выбор медиа, телефон: $mobile '
        'AC:RL-stories-create-all-platforms/4', (tester) async {
      PlatformInfos.debugIsMobileOverride = mobile;
      final files = _FilePicker();
      FilePicker.platform = files;
      final images = _ImagePicker();
      ImagePickerPlatform.instance = images;
      late Client client;
      late SharedPreferences prefs;
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        client = await prepareTestClient(loggedIn: true);
        await client.abortSync();
        client.rooms.clear();
      });
      await tester.pumpWidget(
        Provider<MatrixState>.value(
          value: _Matrix(client, prefs),
          child: Provider<AppLock>.value(
            value: AppLock(),
            child: const MaterialApp(
              locale: Locale('ru'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: Scaffold(body: StoriesBar()),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
        }
      }

      await settle();
      final plus = find.descendant(
        of: find.byKey(const ValueKey('myStory')),
        matching: find.byIcon(Icons.add_outlined),
      );
      expect(plus, findsOneWidget);
      await tester.tap(plus);
      await settle();
      if (mobile) {
        expect(images.calls, 1);
      } else {
        expect(files.requested, hasLength(1));
        expect(files.requested.single, containsAll(['jpg', 'mp4']));
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 70));
      await tester.runAsync(() => client.dispose(closeDatabase: true));
    });
  }
}
