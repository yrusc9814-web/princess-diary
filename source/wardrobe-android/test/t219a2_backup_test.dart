import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_wardrobe/data/db.dart';
import 'package:my_wardrobe/data/models.dart';
import 'package:my_wardrobe/services/backup.dart';
import 'package:my_wardrobe/services/images.dart';
import 'package:my_wardrobe/services/settings.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('STORE 打出来的包能被 Backup.import 读回，数据和图片字节一致', () async {
    final tmp = Directory.systemTemp.createTempSync('t219a2_import_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (c) async => tmp.path);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    await Settings.init();
    ImageStore.root = p.join(tmp.path, 'images');
    Directory(ImageStore.root).createSync(recursive: true);
    await AppDb.I.open();
    await AppDb.I.importTables({'schema': 2});
    await AppDb.I.saveClothes(Clothes(name: '白T', image: 'orig_1.jpg', status: '拥有'));

    final imgBytes = Uint8List.fromList(List.generate(300000, (i) => (i * 37 + 11) % 256));
    File(p.join(ImageStore.root, 'orig_1.jpg')).writeAsBytesSync(imgBytes);
    final tables = await AppDb.I.exportTables();
    final out = File(p.join(tmp.path, Backup.fileNameFor(DateTime(2026, 11, 16, 3, 0))));
    await Backup.writeArchive(out, tables);

    final archive = ZipDecoder().decodeBytes(out.readAsBytesSync());
    final imgFile = archive.findFile('images/orig_1.jpg')!;
    expect(imgFile.compress, isFalse); // STORE 不压缩

    // 清空后导入
    await AppDb.I.importTables({...tables, 'clothes': <Object>[]});
    File(p.join(ImageStore.root, 'orig_1.jpg')).deleteSync();
    final n = await Backup.import(out.path);
    expect(n, 1);
    final clothes = await AppDb.I.allClothes();
    expect(clothes.single.name, '白T');
    expect(File(p.join(ImageStore.root, 'orig_1.jpg')).readAsBytesSync(), imgBytes);
    tmp.deleteSync(recursive: true);
  });

  test('lib/pages 和 lib/main.dart 不在 UI isolate 直接打包或跑备份', () {
    final files = <File>[
      File('lib/main.dart'),
      ...Directory('lib/pages').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')),
    ];
    for (final f in files) {
      final src = f.readAsStringSync();
      expect(src.contains('writeArchive('), isFalse, reason: '${f.path} 出现 writeArchive(');
      expect(src.contains('Backup.export('), isFalse, reason: '${f.path} 出现 Backup.export(');
      expect(src.contains('AutoBackup().run('), isFalse, reason: '${f.path} 出现 AutoBackup().run(');
    }
  });

  test('1000 张 200KB 图片打包耗时', () async {
    final tmp = Directory.systemTemp.createTempSync('t219a2_perf_');
    ImageStore.root = p.join(tmp.path, 'images');
    Directory(ImageStore.root).createSync(recursive: true);
    final rnd = Random(42);
    final one = Uint8List.fromList(List.generate(200 * 1024, (_) => rnd.nextInt(256)));
    for (var i = 0; i < 1000; i++) {
      File(p.join(ImageStore.root, 'orig_$i.jpg')).writeAsBytesSync(one);
    }
    final out = File(p.join(tmp.path, 'perf.wrdx'));
    final sw = Stopwatch()..start();
    await Backup.writeArchive(out, {'schema': 2, 'app': 'my_wardrobe', 'clothes': <Object>[]});
    sw.stop();
    // ignore: avoid_print
    print('1000 x 200KB writeArchive elapsed: ${sw.elapsedMilliseconds} ms, size=${out.lengthSync()}');
    expect(out.existsSync(), isTrue);
    tmp.deleteSync(recursive: true);
  });
}
