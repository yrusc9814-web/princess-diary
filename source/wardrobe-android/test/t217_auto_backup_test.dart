import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_wardrobe/services/images.dart';
import 'package:my_wardrobe/services/auto_backup.dart';
import 'package:my_wardrobe/services/backup.dart';
import 'package:path/path.dart' as p;

/// 内存里的备份目录，模拟 MediaStore / 公共目录。
class FakeTarget implements BackupTarget {
  FakeTarget([List<String>? initial]) : files = [...?initial];

  final List<String> files;
  bool failPut = false;
  int puts = 0;
  int deletes = 0;

  @override
  Future<List<String>> list() async => [...files];

  @override
  Future<String> put(File local, String fileName) async {
    puts++;
    if (failPut) throw const FileSystemException('磁盘已满');
    if (!local.existsSync()) throw const FileSystemException('临时文件不存在');
    files.add(fileName);
    return fileName;
  }

  @override
  Future<void> delete(String fileName) async {
    deletes++;
    files.remove(fileName);
  }
}

Map<String, Object> tables({String name = '白T', int count = 1}) => {
      'schema': 2,
      'app': 'my_wardrobe',
      // exportedAt 每次都变，但不能影响指纹
      'exportedAt': DateTime.now().toIso8601String(),
      'clothes': [
        for (var i = 0; i < count; i++) {'id': i + 1, 'name': name, 'price': 99.0},
      ],
      'outfits': <Object>[],
    };

AutoBackup build({
  required AutoBackupStore store,
  required BackupTarget target,
  Map<String, Object> Function()? data,
  int Function()? version,
  bool failWrite = false,
  DateTime? now,
}) {
  final dir = Directory.systemTemp.createTempSync('t217_');
  return AutoBackup(
    store: store,
    target: target,
    readTables: () async => (data ?? tables)(),
    readVersion: version ?? () => 1,
    writeArchive: (out, t) async {
      if (failWrite) throw const FileSystemException('没有空间');
      out.writeAsStringSync('fake archive ${t.length}');
    },
    tempDir: () async => dir,
    now: () => now ?? DateTime(2026, 11, 16, 3, 0),
  );
}

void main() {
  group('文件名格式', () {
    test('gongzhuriji_yyyy-MM-dd_HHmm.wrdx', () {
      expect(Backup.fileNameFor(DateTime(2026, 11, 16, 3, 0)), 'gongzhuriji_2026-11-16_0300.wrdx');
      expect(Backup.fileNameFor(DateTime(2026, 1, 2, 23, 59)), 'gongzhuriji_2026-01-02_2359.wrdx');
      expect(Backup.fileNameFor(DateTime(2026, 12, 31, 0, 5)), 'gongzhuriji_2026-12-31_0005.wrdx');
    });

    test('前缀/后缀与自动清理用的常量一致', () {
      final name = Backup.fileNameFor(DateTime(2026, 11, 16, 3, 0));
      expect(name.startsWith(Backup.autoBackupPrefix), isTrue);
      expect(name.endsWith(Backup.autoBackupSuffix), isTrue);
    });
  });

  group('备份流程', () {
    test('首次备份：写一个新文件并记下版本号', () async {
      final store = MemoryAutoBackupStore();
      final target = FakeTarget(['gongzhuriji_2026-11-15_0300.wrdx']);
      final r = await build(store: store, target: target).run();
      expect(r.ok, isTrue);
      expect(r.skipped, isFalse);
      expect(r.fileName, 'gongzhuriji_2026-11-16_0300.wrdx');
      expect(target.files, ['gongzhuriji_2026-11-16_0300.wrdx']);
      expect(target.deletes, 1); // 旧的那份被删
      expect(store.version, 1);
      expect(store.file, r.fileName);
      expect(store.backupAt, DateTime(2026, 11, 16, 3, 0).millisecondsSinceEpoch);
      expect(store.lastCheck, store.backupAt);
    });

    test('版本号相同且有备份文件：跳过不写文件，只更新检查时间', () async {
      final store = MemoryAutoBackupStore(version: 5, file: 'gongzhuriji_2026-11-16_0300.wrdx');
      final target = FakeTarget();
      final r = await build(store: store, target: target, version: () => 5, now: DateTime(2026, 11, 17, 3, 0)).run();
      expect(r.skipped, isTrue);
      expect(r.ok, isTrue);
      expect(target.puts, 0);
      expect(target.files, isEmpty);
      expect(store.lastCheck, DateTime(2026, 11, 17, 3, 0).millisecondsSinceEpoch);
      expect(store.backupAt, 0);
      expect(store.version, 5);
    });

    test('版本号不同：写新文件、删旧文件、更新版本号', () async {
      final store = MemoryAutoBackupStore(version: 1, file: 'gongzhuriji_2026-11-16_0300.wrdx');
      final target = FakeTarget(['gongzhuriji_2026-11-16_0300.wrdx']);
      final r = await build(
        store: store,
        target: target,
        version: () => 2,
        now: DateTime(2026, 11, 17, 3, 0),
      ).run();
      expect(r.skipped, isFalse);
      expect(r.ok, isTrue);
      expect(target.files, ['gongzhuriji_2026-11-17_0300.wrdx']);
      expect(target.puts, 1);
      expect(store.version, 2);
      expect(store.file, 'gongzhuriji_2026-11-17_0300.wrdx');
    });

    test('写文件失败：旧文件保留、版本不变、报错', () async {
      final store = MemoryAutoBackupStore(version: 3, file: 'gongzhuriji_2026-11-15_0300.wrdx');
      final target = FakeTarget(['gongzhuriji_2026-11-15_0300.wrdx']);
      final r = await build(store: store, target: target, version: () => 4, failWrite: true).run();
      expect(r.ok, isFalse);
      expect(r.error, isNotNull);
      expect(target.files, ['gongzhuriji_2026-11-15_0300.wrdx']);
      expect(target.deletes, 0);
      expect(store.version, 3); // 版本没更新
      expect(store.backupAt, 0);
      expect(store.error, isNotEmpty);
    });

    test('拷贝进公共目录失败：同样保留旧文件、不更新版本', () async {
      final store = MemoryAutoBackupStore(version: 2, backupAt: 1, file: 'gongzhuriji_2026-11-15_0300.wrdx');
      final target = FakeTarget(['gongzhuriji_2026-11-15_0300.wrdx'])..failPut = true;
      final r = await build(store: store, target: target, version: () => 3, data: () => tables(name: '黑T')).run();
      expect(r.ok, isFalse);
      expect(target.files, ['gongzhuriji_2026-11-15_0300.wrdx']);
      expect(store.version, 2);
      expect(store.backupAt, 1);
    });

    test('只保留最新一份：目录里其它前缀的文件不动', () async {
      final store = MemoryAutoBackupStore();
      final target = FakeTarget(['gongzhuriji_2026-11-14_0300.wrdx', 'other.wrdx', 'gongzhuriji_2026-11-15_0300.wrdx']);
      await build(store: store, target: target).run();
      expect(target.files, ['other.wrdx', 'gongzhuriji_2026-11-16_0300.wrdx']);
    });
  });

  group('打包格式', () {
    test('writeArchive 产出 data.json + images/，文件名用新命名', () async {
      final dir = Directory.systemTemp.createTempSync('t217_zip_');
      ImageStore.root = p.join(dir.path, 'images');
      Directory(ImageStore.root).createSync(recursive: true);
      File(p.join(ImageStore.root, 'orig_1.jpg')).writeAsStringSync('fake-image');
      final out = File(p.join(dir.path, Backup.fileNameFor(DateTime(2026, 11, 16, 3, 0))));
      await Backup.writeArchive(out, tables());

      expect(p.basename(out.path), 'gongzhuriji_2026-11-16_0300.wrdx');
      final archive = ZipDecoder().decodeBytes(out.readAsBytesSync());
      final names = archive.files.map((f) => f.name).toSet();
      expect(names, contains('data.json'));
      expect(names, contains('images/orig_1.jpg'));
      final data = jsonDecode(utf8.decode(archive.findFile('data.json')!.content as List<int>));
      expect(data['schema'], 2);
      dir.deleteSync(recursive: true);
    });
  });

  group('下一个 03:00 的延迟', () {
    test('00:12 → 2h48m', () {
      expect(AutoBackup.untilNextRun(DateTime(2026, 11, 16, 0, 12)), const Duration(hours: 2, minutes: 48));
    });

    test('03:00 整 → 24h', () {
      expect(AutoBackup.untilNextRun(DateTime(2026, 11, 16, 3, 0)), const Duration(hours: 24));
    });

    test('23:59 → 3h01m', () {
      expect(AutoBackup.untilNextRun(DateTime(2026, 11, 16, 23, 59)), const Duration(hours: 3, minutes: 1));
    });

    test('跨月/跨年也对', () {
      expect(AutoBackup.untilNextRun(DateTime(2026, 12, 31, 23, 30)), const Duration(hours: 3, minutes: 30));
      expect(AutoBackup.untilNextRun(DateTime(2026, 11, 30, 4, 0)), const Duration(hours: 23));
    });
  });

  group('启动兜底', () {
    final now = DateTime(2026, 11, 16, 12, 0);
    test('从未检查过 → 要跑', () {
      expect(AutoBackup.shouldRunOnLaunch(0, now), isTrue);
    });
    test('23 小时前 → 不跑', () {
      expect(AutoBackup.shouldRunOnLaunch(now.subtract(const Duration(hours: 23)).millisecondsSinceEpoch, now), isFalse);
    });
    test('25 小时前 → 跑', () {
      expect(AutoBackup.shouldRunOnLaunch(now.subtract(const Duration(hours: 25)).millisecondsSinceEpoch, now), isTrue);
    });
    test('正好 24 小时 → 跑', () {
      expect(AutoBackup.shouldRunOnLaunch(now.subtract(const Duration(hours: 24)).millisecondsSinceEpoch, now), isTrue);
    });
  });
}
