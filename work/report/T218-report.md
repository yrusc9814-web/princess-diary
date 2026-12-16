# T218 排查报告：打开 App 卡在首页、点一下就闪退（只查未改）

版本：`2.1.4+7`（含 T217 自动备份）。设备：vivo X300 / Android。
排查范围：`source/wardrobe-android/lib` 启动链路、首页、T217 自动备份、数据库、原生备份通道。
**本次未改动任何代码、未动版本号、未做 git 操作。**

---

## 一句话结论

**卡死不是"偶发"，而是「有一次自动备份要跑」就卡。** T217 的自动备份被 `unawaited` 包了一下，但 Dart 的 `unawaited` / `Future(() async {...})` **不会换线程**——它照样跑在 Flutter 的 UI isolate（主线程）上。备份里"打包 zip"是把**整个图片目录**用纯 Dart 的 deflate 同步压缩，这一步在几百张照片时能连续占用主线程几十秒到几分钟，主线程一堵，首页就"完全不动"；这时你点屏幕，输入事件 5 秒内没人处理，系统判 ANR（vivo 常常直接杀掉而不是弹框），看起来就是"点一下就闪退"。

---

## 最可能原因（按可能性排序）

### 原因 1（最可能）：自动备份的 zip 打包跑在主线程上，把 UI 线程整个占死

**位置**
- `lib/services/auto_backup.dart:317-331` → `maybeRunOnLaunch()` 里 `unawaited(Future(() async { await AutoBackup().run(); }))`（第 322 行）
- `lib/services/auto_backup.dart:211-263` → `AutoBackup.run()`
- `lib/services/backup.dart:34-54` → `writeArchive()`：
  - 第 37 行 `jsonEncode(tables)`（全库 JSON，同步）
  - 第 38 行 `ZipFileEncoder()`；第 44-47 行 `await for (final f in dir.list()) { await enc.addFile(f, 'images/...'); }`
- `lib/data/db.dart:369-375` → `exportTables()` 把 10 张表全量查出来

**为什么会卡**
`unawaited(...)` 只是"不等待结果"，不是"换 isolate"。`Future(() async {...})` 里 `await` 之间的**同步代码全部在 UI isolate 上跑**。`archive 3.6.1` 的 `ZipFileEncoder.addFile()` 是**同步压缩**（纯 Dart deflate，不走原生 zlib、不开 isolate），每张图片都要读字节 + 压缩 + 写盘，全部串行阻塞事件循环。所以：

- 首页其实已经画出来了（所以用户看到"卡在首页"，不是白屏）；
- 画完第一帧后事件循环被备份占住，**不再处理任何输入、不再重绘**；
- 手指一碰 → 输入事件排队超过 5 秒 → ANR / 被系统杀 → "点一下就闪退"。

图片越多、越大，卡得越久。整个 App 里别处用到重活的地方（`images.dart:28`、`cutout.dart`、`image_edit_page.dart`）都老老实实用了 `compute(...)` 开 isolate，**唯独备份打包没有**，这就是差异点。

**为什么是"偶发"（重点，三个现象都能对上）**
1. **只有"该跑备份"的那次启动才卡**：`lib/services/auto_backup.dart:208-209` 的 `shouldRunOnLaunch()` 要求 `lastCheck == 0` 或距上次检查 ≥ 24 小时；`run()` 里第 218 行数据指纹相同就直接 `skipped`。所以大多数启动是瞬间跳过的，完全正常 —— 一天里只有一两次会真打包。
2. **"连试几次都卡"**：`run()` 第 229-236 行写盘/拷文件失败时**故意不更新 `lastCheck`**（注释写着"下次启动还会重试"）。如果这次打包被 ANR 打断/被杀，`lastCheck` 根本没写进去，于是**下次启动继续卡**，形成"连开几次都卡"。
3. **"过一阵退出再开又正常了"**：两个可能来源——(a) 某次终于让它跑完了（比如你把手机放着不动，系统没来得及杀，压缩跑完），或者 (b) **凌晨 03:00 的 WorkManager 后台任务**在后台 isolate 里跑完了同一件事（`auto_backup.dart:343-357`，那里没有界面可卡），成功写入 `hash + lastCheck`，之后前台启动就直接 `skipped`，一切恢复正常。
4. **"覆盖安装也卡"**：覆盖安装保留 `Documents/images` 里的图片和 `SharedPreferences`，数据照样大、`lastCheck` 照样过期，所以装完第一次打开还是卡。（若是**真卸载**重装，图片被清空、zip 很小，理论上不该卡这么久——见下面"需要用户配合确认"。）

**修复方案（不改，先写清楚）**
- 把"打包"整段挪出 UI isolate。最小改动：`writeArchive()` 里先在外面把 `data.json` 字符串和图片绝对路径清单准备好，然后 `await Isolate.run(() => _zipToFile(outPath, jsonString, imagePaths))`（或 `compute`）——纯 `dart:io` + `archive` 的代码在后台 isolate 里能正常跑，不碰插件通道就行。`exportTables()`（sqflite）必须留在主 isolate，它的结果当参数传进去。
- `maybeRunOnLaunch()` 改成"空闲时再启动"：用 `SchedulerBinding.instance.addPostFrameCallback` + `WidgetsBinding.instance.waitUntilFirstFrameRasterized`，确保首页真正可见之后再开始，别和首帧抢。
- 顺带把 `run()` 的失败路径改成"也更新 `lastCheck`（比如 +6 小时的退避）"，避免一次失败就每次启动都重打，把偶发变成连环卡。

---

### 原因 2：原生 `saveBackup` 在 Android 主线程上整文件拷贝，同样触发 ANR

**位置**
- `android/app/src/main/kotlin/com/mywardrobe/my_wardrobe/MainActivity.kt:35`（`setMethodCallHandler`，回调默认跑在**平台主线程/Android UI 线程**）
- `MainActivity.kt:119-158` `saveBackup()`
  - 第 135-136 行 `resolver.openOutputStream(uri)?.use { out -> src.inputStream().use { it.copyTo(out) } }`
  - 第 151 行 Android 9- 分支的 `src.copyTo(target, overwrite = true)`
  - 第 122 行 `deleteBackup(name)`、第 126/158 行 MediaStore 的 insert/update/query 也都在主线程

**为什么会卡**
Dart 侧辛苦压出来的 `.wrdx` 可能有几百 MB（整个图片目录），这里用 `copyTo` **在 Android UI 线程同步拷贝**。这段时间 Flutter 的渲染线程虽然在跑，但平台侧主线程被占住：`Choreographer` 帧回调、输入分发、`onPause` 全部卡住，观感同样是"画面不动、点一下就没反应 → ANR"。
即使原因 1 修好了（打包进了后台 isolate），只要这个拷贝还在主线程，**卡死照样会出现**，只是时间点从"启动"变成"打包完成的那一刻"。所以两个都必须改。

**为什么是"偶发"**：同原因 1——只有真要写备份文件时才走这条通道；文件越大越久。

**修复方案**
- `saveBackup` 里把文件拷贝放到工作线程：`Thread { ... }.start()`，或 `Executors.newSingleThreadExecutor()`，完成后 `runOnUiThread { result.success(...) }`（`MethodChannel.Result` 只能在主线程回调）。
- `listBackups()` / `deleteBackup()` 也是同步查询，建议一起挪到后台线程；至少 `saveBackup` 必须挪。

---

### 原因 3（次要，但会放大卡顿和"锁库"风险）：启动时一次性把 5 个 Tab 全建起来 + 反复全表扫描；前后台同时开库又没开 WAL

**位置**
- `lib/main.dart:214` `IndexedStack(index: idx, children: const [HomePage(), WardrobePage(), OutfitsPage(), CalendarPage(), MinePage()])`
  → `IndexedStack` **会立刻构建全部 5 个子页**，5 个页面的 `initState` 在同一帧里一起发 DB 请求。
- `lib/pages/home_page.dart:54-74` `reload()`：`allClothes()` + `outfits()` + 2 次 `calendarRange()`
- `lib/data/db.dart:152-161` `allClothes()` → 内部又调 `_wearStats()`（`db.dart:137-149`），`_wearStats()` 每次都会 **再查一遍 outfits 全表 + calendar 全表**，然后按条 `for` 循环算穿着次数；`clothesById()` 也是每条都重算一遍。
  于是首页 + 单品页 + 搭配页三处同时调 `allClothes()`，等于同一份"全表 + 全表 + 逐条循环"被跑 3~4 次，而且是**串行 await 在 UI isolate 上**。
- `lib/data/db.dart:45-55` `open()`：没有 `onConfigure` 设置 `PRAGMA journal_mode=WAL`，也没设 `busy_timeout`。
- `lib/services/auto_backup.dart:274-281` `initBackground()`：WorkManager 后台 isolate 也 `AppDb.I.open()` 同一个 `wardrobe.db`，**同一个文件的第二个连接**。

**为什么会卡**
- 这一条单独一般只造成"打开后 1-3 秒空白/转圈"，不至于 5 秒 ANR；但它和原因 1 叠加时，会把"刚好能过"的启动推过 ANR 阈值（系统对启动阶段更敏感）。
- 前后台两个 sqflite 连接 + 默认 rollback journal（非 WAL）：后台备份在 `exportTables()` 里逐表读、前台在写 `calendar`/`settings` 时，可能出现 `SQLiteException: database is locked`。目前这类异常在 `auto_backup.dart:229-236` 会被 catch 掉、只记 `error`，用户看不到，但会**导致备份反复失败重试**（又回到原因 1 的"连开几次都卡"）。

**为什么是"偶发"**：取决于衣橱数据量（衣服条数、日历记录条数）和"备份要不要跑"是否撞在同一帧；也取决于后台任务是否正好在跑。

**修复方案**
- `Shell` 改成懒加载：`IndexedStack` → 只在第一次切到某 Tab 时才构建（或用 `Visibility(maintainState: true)` + 首次选中再建），首屏只建 `HomePage`。
- `allClothes()` 把 `_wearStats()` 的结果**算一次缓存**（或改成一条 `LEFT JOIN`/`GROUP BY` 的 SQL），不要让每个页面各算一遍；`_recommend()` 也别在 `reload()` 里同步跑。
- `AppDb.open()` 加 `onConfigure: (db) async { await db.execute('PRAGMA journal_mode=WAL'); await db.execute('PRAGMA busy_timeout=5000'); }`。

---

## 为什么"以前也出现过同样情况"

T217（2.1.4）才加的启动补跑，`auto_backup.dart` 是新增文件。若 2.1.3 及以前没有这段，那"以前也出现过"更可能是原因 3（数据量涨上来后首屏加载变慢）+ 那时的手动"导出备份"（`backup.dart:26-31` 的 `Backup.export()`，同样在主线程同步打包）——用户在备份页点"导出"时也会卡死，观感一模一样。**手动导出和自动备份共用 `writeArchive()`，是同一个病根。**

---

## 需要用户在真机上配合的（用来一锤定音）

1. 卡死发生时（别点屏幕，等它自己恢复或被杀），让用户执行：
   ```
   adb logcat -d > log.txt
   ```
   重点抓这些关键字，任意一条命中就基本确认：
   - `ANR in com.mywardrobe.my_wardrobe` / `Input dispatching timed out` / `Reason: Input dispatching timed out`
   - `auto backup on launch:` / `auto backup on launch failed:`（`debugPrint` 输出，能看到有没有在跑、跑了多久、报什么错）
   - `database is locked` / `SQLiteException` / `save_failed`
   - `Growing heap`/`GC` 不是关键，别看这个。
2. **最省事的验证**：进「我的 → 备份」，把**「自动备份」开关关掉**，然后反复冷启动 10 次。
   - 不再卡 → 100% 是原因 1/2（自动备份链路）。
   - 还卡 → 转查原因 3（首屏数据量），请用户报一下"衣橱里大概多少件衣服、多少条日历记录"，以及 `adb shell dumpsys meminfo com.mywardrobe.my_wardrobe` 的 Java heap。
3. 确认一下"覆盖重装"到底是**覆盖安装（保留数据）**还是**卸载后重装（数据清空）**：
   - 覆盖安装还卡 = 与原因 1 完全吻合；
   - 卸载重装也卡很久 = 需要看 logcat 里 `auto backup on launch` 到底跑了多久（数据为空时不应超过 1 秒），若仍卡，则怀疑是 `MainActivity.kt:135` 的 MediaStore 写入卡在系统侧，或 `WorkerManager` 首次注册卡住（vivo 后台策略）。

---

## 附：本次排查排除掉的项

- `runApp` 之前的 3 个 `await`（`main.dart:20-22`：`Settings.init()` / `ImageStore.init()` / `AppDb.I.open()`）都是轻量的，且没有超时包装；即使失败会白屏而不是"卡在首页"，与现象不符，故不作为主因。
- 首页图片：`AppImage` 用 `Image.file(... cacheWidth: ...)`（`widgets/common.dart:136`），解码走 Flutter 的 IO 线程，不是主因。
- `siglip2` / ONNX：`onnxruntime` 只在抠图/识别时用（`cutout.dart`、`clip_tagger.dart` 都走 `compute`），启动链路里**没有**同步加载模型的代码，排除。
- 天气：`WeatherService.load()` 有 10 秒 timeout 和失败兜底（`weather.dart:75-85`），是异步的，不影响首帧。
- 数据库迁移：`migrate.dart` 只在 `onUpgrade` 且 `oldV < 2` 时跑，当前版本不会触发。

---

## 补充一：启动那一刻数据库被"放大 5 倍"地查（原因 3 的量化）

`IndexedStack`（`main.dart:214`）会**同时**构建 5 个页面，5 个 `initState` 在同一帧里全部发起 `reload()`：

| 页面 | 位置 | 发起的查询 |
|---|---|---|
| HomePage | `home_page.dart:54-74` | `allClothes()`、`outfits()`、2×`calendarRange()` |
| WardrobePage | `wardrobe_page.dart:42-50` | `allClothes()`、`customCats()` |
| OutfitsPage | `outfits_page.dart:71-82` | `outfits()`、`clothesMap()`（= `allClothes()` 再来一遍）、`dicts()` |
| CalendarPage | `calendar_page.dart:99-116` | `calendarRange()`、`dayNotesRange()`、`clothesMap()`（又一遍 `allClothes()`）、`outfits()` |
| MinePage | `mine_page.dart:35-44` | `allClothes()`、`outfits()` |

而 `allClothes()`（`db.dart:152-161`）内部每次都要跑 `_wearStats()`（`db.dart:137-149`）：**再查一遍 outfits 全表 + calendar 全表，并对每条日历记录做 Dart 层循环**。统计下来首帧约等于：

- `allClothes()` × 5 → clothes 全表 ×5、outfits 全表 ×5、calendar 全表 ×5
- 额外 outfits 全表 ×6 左右

sqflite 的 SQL 在原生线程跑，但**结果映射成对象（`Clothes.fromMap` / `CalRecord.fromMap`）和 `_wearStats()` 的双层 for 循环是在 UI isolate 上同步执行的**。几百件衣服 + 上千条日历记录时，这段就是几百毫秒到 2 秒；它本身不致命，但它挤在自动备份启动之前/期间，会把本来"刚好不 ANR"的启动推过 5 秒红线。

**另外**：`_wearStats()` 是 O(日历条数 × 每条的单品数)，`clothesById()`（`db.dart:163-171`）每条都重算一次整份统计 —— 单品详情页/批量操作时会明显变慢，属于同一类问题。

---

## 补充二：为什么现有测试没抓到

`test/t217_auto_backup_test.dart` 全部通过说明**逻辑正确**，但它靠注入 `MemoryAutoBackupStore` / 内存 `BackupTarget` / 假 `writeArchive` 来测（`auto_backup.dart:147-162` 的构造参数就是为此设计的），**没有任何用例验证"打包发生在哪个 isolate"**——而这正是线上卡死的原因。逻辑对、架构错，测试看不出来。

`test/screens_test.dart`（golden 截图）是同步 pump 一帧，也不会等到备份真正开始跑，所以同样测不到。

---

## 补充三：建议的修复优先级（均未实施）

1. **先做原因 1**：把 zip 打包挪到 `Isolate.run`/`compute`。改动集中在 `backup.dart:34-54` 一个函数内，风险最低。
2. **再做原因 2**：`MainActivity.kt:119` 的拷贝换线程。改动约 15 行，但要保证 `result.success` 回主线程。
3. **最后做原因 3**：Shell 懒加载 + `allClothes()` 统计只算一次 + `PRAGMA journal_mode=WAL`。这条是"降低基线卡顿"，属于体验优化，不解决致命卡死。
4. 顺手加：`run()` 失败时也写 `lastCheck`（带退避），避免"失败→每次启动重打→连环卡"。

**验证方式（修完以后）**：在真机上把 `lastCheck` 手动清成 0（或改动数据触发指纹变化），冷启动 10 次，用 `flutter run --profile` 观察是否还有 `Skipped N frames`；同时 `adb logcat | grep -E "ANR|auto backup"` 应只看到秒级完成的日志。
