# T219b 报告：用户备份文件夹（SAF）+ 任务排队修正

## 改动文件
- `source/wardrobe-android/packages/backup_native/android/src/main/kotlin/com/mywardrobe/backup_native/BackupNativePlugin.kt`
- `source/wardrobe-android/lib/services/settings.dart`
- `source/wardrobe-android/lib/services/backup.dart`
- `source/wardrobe-android/lib/services/auto_backup.dart`
- `source/wardrobe-android/lib/pages/backup_page.dart`
- 新增 `source/wardrobe-android/test/t219b_backup_test.dart`

## 0. 任务排队修正
- 新增 `AutoBackupService.onceUniqueName = 'com.mywardrobe.my_wardrobe.autoBackupOnce'`；`enqueueOnLaunch` 与 `enqueueNow` 都使用它，不再与周期任务的 `uniqueName` 共用。
- 新增 `AutoBackupService.enqueuePolicy({launch})`：`enqueueOnLaunch` 返回 `ExistingWorkPolicy.keep`，`enqueueNow` 返回 `ExistingWorkPolicy.update`（workmanager 0.10.10 的 update 在 Android 原生映射为 `APPEND_OR_REPLACE`，即 appendOrReplace；Dart 侧枚举没有 appendOrReplace 这个名字）。
- worker 开头在 `Settings.reload()` 后检查互斥：`AutoBackupGate.isOtherRunning` 判断 `autoBackupRunning && now - runningSince < 30 分钟`。auto 模式直接返回 true 跳过；manual 模式每 2 秒 `reload()` 一次，最多等 10 分钟，再继续执行。只有真正取得运行标记的任务才在 finally 清 running 状态，避免跳过任务误清新任务的状态。
- 新增单元测试 `t219b_backup_test.dart`：唯一名、policy、源码断言、互斥判断（跳过/不跳过/30 分钟过期/manual 等待 10 分钟上限）。

## 1. SAF 备份文件夹
### 插件（Kotlin）
- 新增方法（IO 全部走单线程 Executor）：
  - `pickFolder`：需要 Activity，`ACTION_OPEN_DOCUMENT_TREE`，ActivityResult 回调中 `takePersistableUriPermission(READ|WRITE)`，返回 tree uri；取消返回 null。用 `ActivityAware` 的 `addActivityResultListener`。
  - `folderStatus(uri)`：检查 `contentResolver.persistedUriPermissions` 是否仍有该 uri 的读写权限，并查询文件夹显示名，返回 `{granted, name}`。
  - `listInFolder(uri)`：用 `DocumentsContract.buildChildDocumentsUriUsingTree` 查询子文件，只保留 `gongzhuriji_*.wrdx`，返回 name/docUri/modified/size，按修改时间倒序。
  - `deleteInFolder(uri, name)`：按名字找到子文档后 `DocumentsContract.deleteDocument`。
  - `openForWrite(uri, name)`：`DocumentsContract.createDocument(tree, "application/octet-stream", name)` → `openFileDescriptor(doc,"w")` → `detachFd()`，返回 `{fd, docUri, name}`；失败会删掉已创建的文档。
  - `closeFd(fd)`：`ParcelFileDescriptor.adoptFd(fd).close()`。
  - `copyToFolder(uri, name, srcPath)`：老路径回退用，创建文档后把本地临时文件拷进去。
  - `copyToCache(docUri)`：恢复用，把文档拷到 `cacheDir` 返回本地路径。
- 未用 androidx.documentfile，只用 `DocumentsContract`。

### Dart
- `Settings` 新增 `backupFolderUri`（String，默认空串）。
- `Backup.writeArchive` 支持 `out.path` 以 `/proc/self/fd/` 开头：此时不删除目标文件、临时 data.json 放系统临时目录，其余写 zip 逻辑不变。
- 新增 `SafBackupTarget implements DirectBackupTarget`（`DirectBackupTarget extends BackupTarget`）：
  - 写入：`openForWrite` 拿 fd → `Backup.writeArchive(File('/proc/self/fd/$fd'), tables)` 直接写入目标文档 → `closeFd`；若打开/写入失败，删掉半截文档，再退回 cacheDir 临时文件 + 原生 `copyToFolder` 拷贝。
  - `list`/`delete` 走文件夹方法；自动备份写完后的旧文件清理逻辑不变，只保留刚写的那份。
- 新增 `resolveBackupTarget()`：`backupFolderUri` 非空且 `folderStatus` 返回有权限 → `SafBackupTarget`；否则原 `ChannelBackupTarget`（老用户不受影响）。
- `AutoBackup` 未显式注入 target 时调用 `resolveBackupTarget()`，支持 `DirectBackupTarget` 直接写表。

### 备份页
- 显示“备份位置：<文件夹名> / 系统文档目录（未选择）”，按钮「选择备份文件夹」→ `pickFolder` → 保存 uri 并刷新状态。
- 未选择/无权限时，在自动备份开关下方显示粉色提示：“建议选一个备份文件夹，卸载重装后才能找回备份”。
- 打开自动备份开关时若未选择，先弹出选择文件夹。
- 新增「从备份文件夹恢复」：列出文件夹里的 .wrdx（按修改时间倒序），点一个 → 确认对话框 → `copyToCache` → 原有 `Backup.import` 流程。
- 手动“导出备份包”未改（仍后台生成 + 分享）。

## 测试结果
- `flutter analyze`：27 issues（与基线一致，无新增）。
- `NO_PROXY=127.0.0.1,localhost flutter test`：66 通过，仅已知 `test/screens_test.dart (setUpAll)` 缺字体 1 条失败。
- 新增 t219b 测试全部通过；t217/t219a2 回归通过。

## Kotlin 未编译说明
当前环境未做 Android/Kotlin 构建（沙盒无完整 Android 构建链），Kotlin 改动未编译验证，需在打包时确认编译通过。

## 遗留
- Kotlin 插件改动待真机/打包验证（SAF 选择、持久权限、直接写 fd、恢复读取）。
- 页面截图 golden `10_backup.png` 因备份页 UI 变化未更新（screens_test 本身缺字体无法生成）。
