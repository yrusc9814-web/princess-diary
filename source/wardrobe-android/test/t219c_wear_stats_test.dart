import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_wardrobe/data/db.dart';
import 'package:my_wardrobe/data/models.dart';
import 'package:my_wardrobe/services/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('穿着统计 SQL 聚合与原 Dart 全表循环结果一致', () async {
    final tmp = Directory.systemTemp.createTempSync('t219c_wear_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (c) async => tmp.path);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    await Settings.init();
    await AppDb.I.open();

    // 三件衣物、两套穿搭
    final c1 = await AppDb.I.saveClothes(Clothes(name: 'A', status: '拥有'));
    final c2 = await AppDb.I.saveClothes(Clothes(name: 'B', status: '拥有'));
    final c3 = await AppDb.I.saveClothes(Clothes(name: 'C', status: '拥有'));
    final o1 = await AppDb.I.saveOutfit(Outfit(name: 'O1', clothesIds: [c1, c2]));
    final o2 = await AppDb.I.saveOutfit(Outfit(name: 'O2', clothesIds: [c1, c3]));

    final recs = [
      CalRecord(date: '2026-01-01', clothesId: c1),
      CalRecord(date: '2026-01-02', clothesId: c1),
      CalRecord(date: '2026-01-05', outfitId: o1),
      CalRecord(date: '2026-01-03', outfitId: o2),
      CalRecord(date: '2026-01-03', clothesId: c2),
      CalRecord(date: '2026-01-04', outfitId: o1),
    ];
    for (final r in recs) {
      await AppDb.I.addCal(r);
    }

    // 参考实现：原 Dart 全表循环语义
    final outfitsById = {for (final o in await AppDb.I.outfits()) o.id!: o};
    final expectMap = <int, ({int n, String? last})>{};
    for (final r in recs) {
      final ids = r.clothesId != null ? [r.clothesId!] : (outfitsById[r.outfitId]?.clothesIds ?? const <int>[]);
      for (final id in ids.toSet()) {
        final cur = expectMap[id];
        final last = cur?.last == null || r.date.compareTo(cur!.last!) > 0 ? r.date : cur.last;
        expectMap[id] = (n: (cur?.n ?? 0) + 1, last: last);
      }
    }

    final all = await AppDb.I.allClothes();
    for (final c in all) {
      final e = expectMap[c.id];
      expect(c.calWear, e?.n ?? 0, reason: 'allClothes 次数 ${c.name}');
      expect(c.lastWear, e?.last, reason: 'allClothes 最后日期 ${c.name}');
      final one = await AppDb.I.clothesById(c.id!);
      expect(one!.calWear, e?.n ?? 0, reason: 'clothesById 次数 ${c.name}');
      expect(one.lastWear, e?.last, reason: 'clothesById 最后日期 ${c.name}');
    }
    // 具体期望值
    expect(all.firstWhere((c) => c.id == c1).calWear, 5);
    expect(all.firstWhere((c) => c.id == c1).lastWear, '2026-01-05');
    expect(all.firstWhere((c) => c.id == c2).calWear, 3);
    expect(all.firstWhere((c) => c.id == c2).lastWear, '2026-01-05');
    expect(all.firstWhere((c) => c.id == c3).calWear, 1);
    expect(all.firstWhere((c) => c.id == c3).lastWear, '2026-01-03');

    tmp.deleteSync(recursive: true);
  });
}
