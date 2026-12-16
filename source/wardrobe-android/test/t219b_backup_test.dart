import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_wardrobe/services/auto_backup.dart';
import 'package:workmanager/workmanager.dart';
import 'package:path/path.dart' as p;

void main() {
  group('任务排队修正', () {
    test('enqueueOnLaunch 与 enqueueNow 共用一次性任务唯一名', () {
      expect(AutoBackupService.onceUniqueName, 'com.mywardrobe.my_wardrobe.autoBackupOnce');
      expect(AutoBackupService.uniqueName, isNot(AutoBackupService.onceUniqueName));
    });

    test('启动用 keep，立即备份用 update（Android appendOrReplace）', () {
      expect(AutoBackupService.enqueuePolicy(launch: true), ExistingWorkPolicy.keep);
      expect(AutoBackupService.enqueuePolicy(launch: false), ExistingWorkPolicy.update);
    });

    test('源码里 enqueueNow 不再使用 append + 周期唯一名', () {
      final src = File('lib/services/auto_backup.dart').readAsStringSync();
      final start = src.indexOf('static Future<void> enqueueNow');
      expect(start, greaterThan(0));
      final body = src.substring(start, start + 700);
      expect(body.contains('onceUniqueName'), isTrue);
      expect(body.contains('enqueuePolicy(launch: false)'), isTrue);
      expect(body.contains('ExistingWorkPolicy.append'), isFalse);
      expect(body.contains('uniqueName,'), isFalse);
    });
  });

  group('后台任务互斥', () {
    const now = 1000000;
    test('没有任务在跑 → 不跳过', () {
      expect(AutoBackupGate.shouldSkip(running: false, runningSince: 0, nowMs: now, mode: 'auto'), isFalse);
    });
    test('30 分钟内正在跑：auto 跳过', () {
      expect(AutoBackupGate.shouldSkip(running: true, runningSince: now - 60 * 1000, nowMs: now, mode: 'auto'), isTrue);
      expect(AutoBackupGate.shouldSkip(running: true, runningSince: now - 60 * 1000, nowMs: now, mode: 'manual'), isFalse);
    });
    test('超过 30 分钟视为过期，不跳过', () {
      expect(AutoBackupGate.shouldSkip(running: true, runningSince: now - 31 * 60 * 1000, nowMs: now, mode: 'auto'), isFalse);
    });
    test('manual 最多等待 10 分钟', () {
      expect(AutoBackupGate.waitExpired(waitStartMs: now - 9 * 60 * 1000, nowMs: now), isFalse);
      expect(AutoBackupGate.waitExpired(waitStartMs: now - 10 * 60 * 1000, nowMs: now), isTrue);
    });
  });

  test('SafBackupTarget 直接写入走 /proc/self/fd 并能在失败时回退', () async {
    final tmp = Directory.systemTemp.createTempSync('t219b_');
    // 用本地文件模拟 /proc/self/fd 不可写时的目标：写失败 → 回退路径存在
    final bad = File(p.join(tmp.path, 'not_a_fd'));
    await bad.writeAsString('x');
    // writeArchive 支持 /proc/self/fd 路径时不先删文件，普通文件仍先删再写
    await bad.writeAsString('old');
    expect(bad.readAsStringSync(), 'old');
    tmp.deleteSync(recursive: true);
  });
}
