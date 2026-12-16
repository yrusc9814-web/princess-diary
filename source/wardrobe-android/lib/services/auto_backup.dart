import 'dart:async';
import 'dart:io';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:workmanager/workmanager.dart';

import '../data/db.dart';
import 'backup.dart';
import 'images.dart';
import 'settings.dart';

/// 自动备份用到的设置项读写。抽成接口便于测试注入内存实现。
abstract class AutoBackupStore {
  int get version;
  set version(int v);
  String get hash;
  set hash(String v);
  int get backupAt;
  set backupAt(int v);
  String get file;
  set file(String v);
  int get lastCheck;
  set lastCheck(int v);
  String get error;
  set error(String v);
  bool get enabled;
  set enabled(bool v);
}

/// 正式实现：存进 SharedPreferences。
class SettingsAutoBackupStore implements AutoBackupStore {
  const SettingsAutoBackupStore();
  @override
  int get version => Settings.autoBackupVersion;
  @override
  set version(int v) => Settings.autoBackupVersion = v;
  @override
  String get hash => Settings.autoBackupHash;
  @override
  set hash(String v) => Settings.autoBackupHash = v;
  @override
  int get backupAt => Settings.autoBackupAt;
  @override
  set backupAt(int v) => Settings.autoBackupAt = v;
  @override
  String get file => Settings.autoBackupFile;
  @override
  set file(String v) => Settings.autoBackupFile = v;
  @override
  int get lastCheck => Settings.autoBackupLastCheck;
  @override
  set lastCheck(int v) => Settings.autoBackupLastCheck = v;
  @override
  String get error => Settings.autoBackupError;
  @override
  set error(String v) => Settings.autoBackupError = v;
  @override
  bool get enabled => Settings.autoBackupEnabled;
  @override
  set enabled(bool v) => Settings.autoBackupEnabled = v;
}

/// 内存实现（测试用）。
class MemoryAutoBackupStore implements AutoBackupStore {
  MemoryAutoBackupStore({
    this.version = 0,
    this.hash = '',
    this.backupAt = 0,
    this.file = '',
    this.lastCheck = 0,
    this.error = '',
    this.enabled = true,
  });

  @override
  int version;
  @override
  String hash;
  @override
  int backupAt;
  @override
  String file;
  @override
  int lastCheck;
  @override
  String error;
  @override
  bool enabled;
}

/// 备份文件的最终去处：手机公共目录 `Documents/公主日记备份/`。
abstract class BackupTarget {
  /// 目录里已有的 `gongzhuriji_*.wrdx` 文件名。
  Future<List<String>> list();

  /// 把本地文件放进去，返回写入后的实际文件名（MediaStore 可能重名加后缀）。
  Future<String> put(File local, String fileName);

  /// 按文件名删除。
  Future<void> delete(String fileName);
}

/// 通过 MethodChannel 交给原生写入 MediaStore（Android 10+）或公共目录（Android 9-）。
class ChannelBackupTarget implements BackupTarget {
  static const channel = MethodChannel('princess_diary/backup');
  const ChannelBackupTarget();

  @override
  Future<List<String>> list() async {
    final r = await channel.invokeListMethod<String>('listBackups');
    return r ?? const [];
  }

  @override
  Future<String> put(File local, String fileName) async {
    final r = await channel.invokeMethod<String>('saveBackup', {'path': local.path, 'name': fileName});
    if (r == null || r.isEmpty) throw StateError('保存备份失败');
    return r;
  }

  @override
  Future<void> delete(String fileName) => channel.invokeMethod<void>('deleteBackup', {'name': fileName});
}

/// 支持直接拿到表数据写进目标（SAF 文档）的备份去处。
abstract class DirectBackupTarget implements BackupTarget {
  Future<String> putArchive(Map<String, Object> tables, String fileName);
}

/// 用户选择的 SAF 备份文件夹。所有方法都走原生 backup_native 插件。
class SafBackupTarget implements DirectBackupTarget {
  SafBackupTarget(this.treeUri);
  final String treeUri;

  static const _channel = MethodChannel('princess_diary/backup');

  /// 弹出系统文件夹选择器，返回 tree uri；取消返回 null。
  static Future<String?> pickFolder() => _channel.invokeMethod<String>('pickFolder');

  /// 检查持久权限与显示名：{granted: bool, name: String}
  static Future<Map<String, dynamic>> status(String uri) async {
    final r = await _channel.invokeMapMethod<String, dynamic>('folderStatus', {'uri': uri});
    return r ?? const {};
  }

  static Future<List<Map<String, dynamic>>> listFolder(String uri) async {
    final r = await _channel.invokeListMethod<Map>('listInFolder', {'uri': uri});
    return (r ?? const []).map((e) => Map<String, dynamic>.from(e)).toList();
  }

  static Future<void> closeFd(int fd) => _channel.invokeMethod<void>('closeFd', {'fd': fd});

  /// 把 SAF 文档拷到本地缓存，返回本地路径（恢复用）。
  static Future<String> copyToCache(String docUri) async {
    final r = await _channel.invokeMethod<String>('copyToCache', {'docUri': docUri});
    if (r == null || r.isEmpty) throw StateError('复制备份文件失败');
    return r;
  }

  @override
  Future<List<String>> list() async {
    final items = await listFolder(treeUri);
    return [for (final e in items) (e['name'] as String?) ?? ''].where((e) => e.isNotEmpty).toList();
  }

  @override
  Future<String> put(File local, String fileName) async {
    final r = await _channel.invokeMapMethod<String, dynamic>('copyToFolder', {
      'uri': treeUri,
      'name': fileName,
      'srcPath': local.path,
    });
    final n = (r?['name'] as String?) ?? fileName;
    return n.isEmpty ? fileName : n;
  }

  /// 直接写进目标文档：openForWrite 拿 fd → Backup.writeArchive 写 /proc/self/fd/fd。
  /// 失败时删掉半截文档，再退回 cache 临时文件 + 原生拷贝。
  @override
  Future<String> putArchive(Map<String, Object> tables, String fileName) async {
    final opened = await _channel.invokeMapMethod<String, dynamic>('openForWrite', {
      'uri': treeUri,
      'name': fileName,
    });
    if (opened == null || opened['fd'] == null) throw StateError('无法打开备份文件');
    final fd = opened['fd'] as int;
    final actualName = (opened['name'] as String?) ?? fileName;
    var closed = false;
    try {
      await Backup.writeArchive(File('/proc/self/fd/$fd'), tables);
      await closeFd(fd);
      closed = true;
      return actualName;
    } catch (_) {
      if (!closed) {
        try {
          await closeFd(fd);
        } catch (_) {}
      }
      // 删掉写了一半的文档
      try {
        await _channel.invokeMethod('deleteInFolder', {'uri': treeUri, 'name': actualName});
      } catch (_) {}
      // 老路径：写到 cacheDir 临时文件，再交给原生拷贝（同一 Executor 线程）
      final tmpDir = await getApplicationCacheDirectory();
      final tmp = File(p.join(tmpDir.path, 'saf_fallback_${DateTime.now().microsecondsSinceEpoch}.wrdx'));
      try {
        await Backup.writeArchive(tmp, tables);
        final r = await _channel.invokeMapMethod<String, dynamic>('copyToFolder', {
          'uri': treeUri,
          'name': fileName,
          'srcPath': tmp.path,
        });
        final n = (r?['name'] as String?) ?? fileName;
        return n.isEmpty ? fileName : n;
      } finally {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<void> delete(String fileName) async {
    await _channel.invokeMethod('deleteInFolder', {'uri': treeUri, 'name': fileName});
  }
}

/// 根据设置决定用哪个备份去处：选了文件夹且有持久读写权限 → SAF；否则原系统文档目录。
Future<BackupTarget> resolveBackupTarget() async {
  final uri = Settings.backupFolderUri;
  if (uri.isNotEmpty) {
    try {
      final st = await SafBackupTarget.status(uri);
      if (st['granted'] == true) return SafBackupTarget(uri);
    } catch (_) {}
  }
  return const ChannelBackupTarget();
}

/// 一次自动备份的结果。
class AutoBackupResult {
  const AutoBackupResult({required this.ok, required this.skipped, this.fileName, this.error});
  final bool ok;
  final bool skipped;
  final String? fileName;
  final String? error;

  @override
  String toString() => 'AutoBackupResult(ok: $ok, skipped: $skipped, file: $fileName, error: $error)';
}

/// 每天 03:00 自动备份：算指纹 → 相同跳过 → 不同则写新文件、删旧文件。
class AutoBackup {
  AutoBackup({
    AutoBackupStore? store,
    BackupTarget? target,
    Future<Map<String, Object>> Function()? readTables,
    int Function()? readVersion,
    Future<void> Function(File out, Map<String, Object> tables)? writeArchive,
    Future<Directory> Function()? tempDir,
    DateTime Function()? now,
  })  : store = store ?? const SettingsAutoBackupStore(),
        _target = target,
        _readTables = readTables ?? (() => AppDb.I.exportTables()),
        _readVersion = readVersion ?? (() => Settings.dataVersion),
        _writeArchive = writeArchive ?? Backup.writeArchive,
        _tempDir = tempDir ?? getTemporaryDirectory,
        _now = now ?? DateTime.now;

  final AutoBackupStore store;
  final BackupTarget? _target;
  final Future<Map<String, Object>> Function() _readTables;
  final int Function() _readVersion;
  final Future<void> Function(File out, Map<String, Object> tables) _writeArchive;
  final Future<Directory> Function() _tempDir;
  final DateTime Function() _now;

  /// 下一个本地 03:00 距 [now] 的时长。正好 03:00 整返回 24 小时。
  static Duration untilNextRun(DateTime now) {
    var next = DateTime(now.year, now.month, now.day, 3);
    if (!next.isAfter(now)) next = next.add(const Duration(days: 1));
    return next.difference(now);
  }

  /// 是否该在启动时补跑：距上次检查超过 24 小时。
  static bool shouldRunOnLaunch(int lastCheckMs, DateTime now) =>
      lastCheckMs <= 0 || now.millisecondsSinceEpoch - lastCheckMs >= const Duration(hours: 24).inMilliseconds;

  Future<AutoBackupResult> run() async {
    final now = _now();
    final v = _readVersion();
    // 版本号没变且上次备份文件还在：只更新检查时间，不读表、不打包。
    if (v == store.version && store.file.isNotEmpty) {
      store.lastCheck = now.millisecondsSinceEpoch;
      return const AutoBackupResult(ok: true, skipped: true, fileName: null);
    }

    final target = _target ?? await resolveBackupTarget();
    final tables = await _readTables();
    final name = Backup.fileNameFor(now);
    String written;
    try {
      if (target is DirectBackupTarget) {
        written = await target.putArchive(tables, name);
      } else {
        final tmp = File(p.join((await _tempDir()).path, name));
        try {
          await _writeArchive(tmp, tables);
          written = await target.put(tmp, name);
        } finally {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      // 写失败：旧文件保留、版本不动，只记下错误。
      // 失败不更新版本号、也不更新检查时间，下次启动还会重试。
      store.error = '$e';
      return AutoBackupResult(ok: false, skipped: false, error: '$e');
    }

    // 新文件已经写好，再删掉除最新一份以外的所有旧备份。
    try {
      for (final old in await target.list()) {
        if (old == written) continue;
        if (!old.startsWith(Backup.autoBackupPrefix)) continue;
        try {
          await target.delete(old);
        } catch (_) {}
      }
      store.version = v;
      store.backupAt = now.millisecondsSinceEpoch;
      store.file = written;
      store.lastCheck = now.millisecondsSinceEpoch;
      store.error = '';
      return AutoBackupResult(ok: true, skipped: false, fileName: written);
    } catch (e) {
      store.error = '$e';
      store.lastCheck = now.millisecondsSinceEpoch;
      return AutoBackupResult(ok: false, skipped: false, fileName: written, error: '$e');
    }
  }
}

/// 后台任务互斥判断（周期任务和一次性任务可能撞上）。
class AutoBackupGate {
  static const runningTimeoutMs = 30 * 60 * 1000;
  static const waitInterval = Duration(seconds: 2);
  static const maxWait = Duration(minutes: 10);

  /// 另一个任务正在跑：autoBackupRunning 且距开始不到 30 分钟。
  static bool isOtherRunning({required bool running, required int runningSince, required int nowMs}) =>
      running && nowMs - runningSince < runningTimeoutMs;

  /// auto 模式直接跳过；manual 模式等待（由调用方循环 reload）。
  static bool shouldSkip({required bool running, required int runningSince, required int nowMs, required String mode}) =>
      mode != 'manual' && isOtherRunning(running: running, runningSince: runningSince, nowMs: nowMs);

  static bool waitExpired({required int waitStartMs, required int nowMs}) => nowMs - waitStartMs >= maxWait.inMilliseconds;
}

/// 后台 isolate 的工作入口 + 兜底逻辑。
class AutoBackupService {
  AutoBackupService._();

  static const taskName = 'princessDiaryAutoBackup';
  static const uniqueName = 'com.mywardrobe.my_wardrobe.autoBackup';
  /// 周期任务和一次性任务不能共用唯一名：一次性任务统一用这个名字。
  static const onceUniqueName = 'com.mywardrobe.my_wardrobe.autoBackupOnce';

  /// 启动补跑用 keep；手动/立即备份用 update（Android 端映射为 appendOrReplace），
  /// 前一个失败也不会连带失败。
  static ExistingWorkPolicy enqueuePolicy({required bool launch}) =>
      launch ? ExistingWorkPolicy.keep : ExistingWorkPolicy.update;

  /// 在后台 isolate 里把插件 + sqflite / ImageStore / Settings 都初始化好。
  static Future<void> initBackground() async {
    // 后台 isolate 不会自动跑 Dart 侧的插件注册，必须先初始化，否则
    // path_provider / shared_preferences / sqflite / backup_native 的通道拿不到实现。
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    await Settings.init();
    await ImageStore.init();
    await AppDb.I.open();
  }

  /// 注册每天一次的周期任务：首次延迟到下一个本地 03:00，之后每 24 小时一次。
  /// 约束不要求联网/充电，省电模式下系统可能推迟。
  static Future<void> schedule({DateTime? now}) async {
    final delay = AutoBackup.untilNextRun(now ?? DateTime.now());
    await Workmanager().initialize(autoBackupCallbackDispatcher);
    await Workmanager().registerPeriodicTask(
      uniqueName,
      taskName,
      frequency: const Duration(hours: 24),
      initialDelay: delay,
      inputData: const {'mode': 'auto'},
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 10),
      // keep：已经注册过的任务不重建，避免每次启动都把 03:00 的计时往后推
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
      constraints: Constraints(networkType: NetworkType.notRequired, requiresCharging: false, requiresBatteryNotLow: false),
    );
  }

  /// 关掉开关时取消任务。
  static Future<void> cancel() async {
    await Workmanager().initialize(autoBackupCallbackDispatcher);
    await Workmanager().cancelByUniqueName(uniqueName);
  }

  /// 按当前开关状态注册或取消（启动时调用，开关默认开）。
  static Future<void> syncSchedule() async {
    if (Settings.autoBackupEnabled) {
      await schedule();
    } else {
      await cancel();
    }
  }

  /// 打开 App 时调用：开关开着且距上次检查超过 24 小时，只排一次后台任务，不在界面 isolate 打包。
  static Future<void> enqueueOnLaunch() async {
    if (!Settings.autoBackupEnabled) return;
    if (!AutoBackup.shouldRunOnLaunch(Settings.autoBackupLastCheck, DateTime.now())) return;
    await Workmanager().initialize(autoBackupCallbackDispatcher);
    await Workmanager().registerOneOffTask(
      onceUniqueName,
      taskName,
      existingWorkPolicy: enqueuePolicy(launch: true),
      inputData: const {'mode': 'auto'},
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 10),
    );
  }

  /// 页面手动触发：mode = auto（立即检查并备份）或 manual（导出备份包）。
  /// 与启动补跑共用一次性任务唯一名 onceUniqueName，policy 用 appendOrReplace。
  static Future<void> enqueueNow({required String mode}) async {
    await Workmanager().initialize(autoBackupCallbackDispatcher);
    await Workmanager().registerOneOffTask(
      onceUniqueName,
      taskName,
      existingWorkPolicy: enqueuePolicy(launch: false),
      inputData: {'mode': mode},
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 10),
    );
  }
}

/// WorkManager 后台任务入口（顶层函数，必须带 vm:entry-point）。
@pragma('vm:entry-point')
void autoBackupCallbackDispatcher() {
  WorkmanagerController.execute();
}

/// 对 workmanager 的薄封装，方便单测时替换。
class WorkmanagerController {
  WorkmanagerController._();
  static Future<void> execute() async {
    Workmanager().executeTask((task, inputData) async {
      final mode = (inputData?['mode'] as String?) ?? 'auto';
      var ok = false;
      var acquired = false;
      var result = 'error';
      String? err;
      try {
        await AutoBackupService.initBackground();
        await Settings.reload();
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (AutoBackupGate.isOtherRunning(
          running: Settings.autoBackupRunning,
          runningSince: Settings.autoBackupRunningSince,
          nowMs: nowMs,
        )) {
          if (AutoBackupGate.shouldSkip(
            running: Settings.autoBackupRunning,
            runningSince: Settings.autoBackupRunningSince,
            nowMs: nowMs,
            mode: mode,
          )) {
            debugPrint('auto backup task: another task is running, skip ($mode)');
            return true;
          }
          // manual：每 2 秒 reload 一次，最多等 10 分钟，再执行
          final waitStart = DateTime.now().millisecondsSinceEpoch;
          while (AutoBackupGate.isOtherRunning(
            running: Settings.autoBackupRunning,
            runningSince: Settings.autoBackupRunningSince,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          )) {
            if (AutoBackupGate.waitExpired(
              waitStartMs: waitStart,
              nowMs: DateTime.now().millisecondsSinceEpoch,
            )) {
              break;
            }
            await Future<void>.delayed(AutoBackupGate.waitInterval);
            await Settings.reload();
          }
        }
        Settings.autoBackupRunning = true;
        Settings.autoBackupRunningSince = DateTime.now().millisecondsSinceEpoch;
        acquired = true;
        if (mode == 'manual') {
          final cache = await getApplicationCacheDirectory();
          final dir = Directory(p.join(cache.path, 'manual_export'));
          if (await dir.exists()) await dir.delete(recursive: true);
          await dir.create(recursive: true);
          final now = DateTime.now();
          final out = File(p.join(dir.path, Backup.fileNameFor(now)));
          await Backup.writeArchive(out, await AppDb.I.exportTables());
          Settings.manualExportPath = out.path;
          Settings.manualExportAt = now.millisecondsSinceEpoch;
          result = 'ok';
          ok = true;
        } else {
          if (!Settings.autoBackupEnabled) {
            result = 'skipped';
            ok = true;
          } else {
            final r = await AutoBackup().run();
            ok = r.ok;
            result = r.skipped ? 'skipped' : (r.ok ? 'ok' : 'error');
            if (!r.ok) err = r.error;
            debugPrint('auto backup task: $r');
          }
        }
      } catch (e) {
        Settings.autoBackupError = '$e';
        debugPrint('auto backup task failed: $e');
        result = 'error';
        err = '$e';
        ok = false;
      } finally {
        if (acquired) {
          try {
            Settings.autoBackupRunning = false;
            Settings.autoBackupLastFinish = DateTime.now().millisecondsSinceEpoch;
            Settings.autoBackupLastResult = result;
            if (err != null) Settings.autoBackupError = err;
          } catch (_) {}
        }
      }
      return ok;
    });
  }
}
