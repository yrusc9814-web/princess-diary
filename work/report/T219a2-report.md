# T219a-2 报告：备份只在后台任务里跑 + 数据版本号 + 图片不压缩

## 改动文件
- `source/wardrobe-android/lib/services/settings.dart`：新增 `isReady`、`reload()`；新增 `dataVersion` / `autoBackupVersion` / `autoBackupRunning` / `autoBackupRunningSince` / `autoBackupLastFinish` / `autoBackupLastResult` / `manualExportPath` / `manualExportAt`。
- `source/wardrobe-android/lib/data/db.dart`：`bump()` 同时持久化 `Settings.dataVersion + 1`（`Settings.isReady` 为 false 时跳过，测试安全）；`Backup.import` 走 `importTables` 的 `bump()`，成功后版本 +1。
- `source/wardrobe-android/lib/services/images.dart`：`ImageStore.delete()` 实际删掉文件后 `bump()`（图片删除也计入版本）。
- `source/wardrobe-android/lib/services/backup.dart`：`writeArchive` 图片用 `enc.addFile(f, ..., ZipFileEncoder.STORE)`，data.json 仍压缩；仍为流式 addFile。
- `source/wardrobe-android/lib/services/auto_backup.dart`：
  - 删除 `ImageStamp`、`_listImageDir`、`fingerprint`、`_readImages` 与 hash 相关逻辑；`AutoBackupStore` 增加 `version`（`SettingsAutoBackupStore` / `MemoryAutoBackupStore` 已同步）。
  - `run()` 开始读 `v = dataVersion`，`v == store.version && store.file 非空` → 只更新 `lastCheck` 返回 skipped（不读表不打包）；否则读表打包写入，成功后 `store.version = v`；写失败/拷贝失败不更新版本。
  - `maybeRunOnLaunch` 改为 `enqueueOnLaunch()`：开关开 + 超 24h → `registerOneOffTask('com.mywardrobe.my_wardrobe.autoBackupOnce', taskName, keep, inputData {'mode':'auto'})`，不读表不打包。
  - 新增 `enqueueNow({required String mode})`：同唯一名 `uniqueName` + `ExistingWorkPolicy.append`，手动/自动串行。
  - 周期任务与一次性任务都加 `BackoffPolicy.exponential` + 10 分钟退避。
  - `WorkmanagerController.execute`：`Settings.reload()`，置 running/runningSince；`manual` 清空并重建 `getApplicationCacheDirectory()/manual_export`，`Backup.writeArchive` 写 `Backup.fileNameFor(now)`，成功后写 `manualExportPath`/`manualExportAt`；`auto` 调 `AutoBackup().run()`；`finally` 置 running=false、lastFinish、lastResult（ok/skipped/error）、error；失败返回 false。
- `source/wardrobe-android/lib/pages/backup_page.dart`：移除 UI isolate 的 `Backup.export()` 与 `AutoBackup().run()`，改为 `AutoBackupService.enqueueNow`；`Timer.periodic(1s)` + `Settings.reload()` 轮询：running（`runningSince` 超 30 分钟视为过期）显示“正在备份…”，`lastFinish > t0 && !running` 结束轮询并按结果提示（含 error），manual 成功且 `manualExportAt > t0` 时 `Share.shareXFiles` 分享 `manualExportPath`；`dispose` 取消 Timer。
- `source/wardrobe-android/lib/main.dart`：改调 `AutoBackupService.enqueueOnLaunch()`。
- `source/wardrobe-android/test/t217_auto_backup_test.dart`：改为版本号逻辑（相同跳过、不同才写、写失败不更新版本）。
- 新增 `source/wardrobe-android/test/t219a2_backup_test.dart`：STORE 包可被 `Backup.import` 读回且数据/图片字节一致；扫描 `lib/pages/` + `lib/main.dart` 断言无 `writeArchive(` / `Backup.export(` / `AutoBackup().run(`；1000 张 200KB 随机图片计时。

## 测试结果
- `flutter analyze`：27 issues（与基线一致，未新增）。
- `NO_PROXY=127.0.0.1,localhost flutter test`：58 通过，仅 `screens_test.dart (setUpAll)` 缺字体 1 条失败（符合预期）。
- 新增/更新测试均通过。

## 1000 图耗时
- 1000 × 200KB 随机字节 jpg，`writeArchive` 耗时约 1.3–2.1 s（多次运行：1369 ms / 2061 ms / 2120 ms），输出约 204,913,943 字节（STORE 不压缩）。

## 遗留
- 无已知功能遗留。
- 说明：`Backup.export()` 保留但 lib/pages 已不再调用（满足要求）。
