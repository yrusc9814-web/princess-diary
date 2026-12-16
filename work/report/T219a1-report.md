# T219a-1 报告：原生备份通道做成插件

## 改了哪些文件
- 新增本地插件 `source/wardrobe-android/packages/backup_native/`：
  - `pubspec.yaml`（name backup_native，仅 android 平台，package `com.mywardrobe.backup_native`，pluginClass `BackupNativePlugin`）
  - `lib/backup_native.dart`（一行空库，无 Dart 插件类）
  - `android/build.gradle`（compileSdk 36 / minSdk 24 / Java 17 / Kotlin jvmTarget 17，与主工程一致；AGP 9.1.0、Kotlin 2.4.0 与主工程 `android/settings.gradle.kts` 一致）
  - `android/settings.gradle`、`android/src/main/AndroidManifest.xml`（空 manifest）
  - `android/src/main/kotlin/com/mywardrobe/backup_native/BackupNativePlugin.kt`
- 修改 `source/wardrobe-android/pubspec.yaml`：dependencies 加 `backup_native: path: packages/backup_native`；`pubspec.lock` 随之更新。
- 修改 `source/wardrobe-android/android/app/src/main/kotlin/com/mywardrobe/my_wardrobe/MainActivity.kt`：删掉原 `princess_diary/backup` 通道及全部备份逻辑，只剩普通 `FlutterActivity`。
- 修改 `source/wardrobe-android/lib/services/auto_backup.dart`：`AutoBackupService.initBackground()` 里在 `DartPluginRegistrant.ensureInitialized()` 前加了 `WidgetsFlutterBinding.ensureInitialized()`（原有 DartPluginRegistrant 初始化保留）。
- 生成/更新：`android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`、`.flutter-plugins-dependencies`。
- Dart 侧 `ChannelBackupTarget` 未改（通道名、方法名、参数不变）。

## 插件实现要点
- `BackupNativePlugin` 实现 `FlutterPlugin` + `MethodCallHandler` + `ActivityAware` + `PluginRegistry.RequestPermissionsResultListener`。
- 原 MainActivity 的 `listBackups` / `saveBackup` / `deleteBackup` / `withStoragePermission` / `onRequestPermissionsResult` 逻辑原样搬入：Files 集合、`RELATIVE_PATH = Documents/公主日记备份`、前缀 `gongzhuriji_`、后缀 `.wrdx` 均不变；改用 `binding.applicationContext` 的 context。
- 所有 list/save/delete 文件 IO 放入单线程 `ExecutorService`，结果用主线程 `Handler(Looper.getMainLooper())` 回调 `result`。
- 权限：API>=29 直接执行；API<29 已授权直接执行；未授权且有 Activity 时沿用原 pendingResult/pendingAction 逻辑申请（requestCode 21701）；未授权且无 Activity（后台引擎）直接 `result.error("permission_denied", ...)`。

## GeneratedPluginRegistrant 是否包含新插件
是。`android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java` 第 19 行已包含：
`flutterEngine.getPlugins().add(new com.mywardrobe.backup_native.BackupNativePlugin());`
`.flutter-plugins-dependencies` 的 android 列表和 dependencyGraph 中也都有 `backup_native`（native_build=true）。主引擎和 WorkManager 后台引擎都会通过 GeneratedPluginRegistrant 自动注册该插件。

## 测试结果
- `flutter analyze`：27 issues（与基线 27 条一致，无新增）。
- `NO_PROXY=127.0.0.1,localhost flutter test`：+60 通过，仅 1 个失败，为已知的 `test/screens_test.dart (setUpAll)` 缺字体问题。
- Kotlin/Android 插件未编译，待打包验证（沙盒无 javac/Android 构建环境，无法编译 Kotlin）。
