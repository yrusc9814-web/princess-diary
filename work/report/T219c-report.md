# T219c 启动只做首屏需要的事 + 试衣分辨率

工作目录 `source/wardrobe-android`。

## 改动文件
- `lib/main.dart`：底栏页懒加载
- `lib/data/db.dart`：WAL/busy_timeout、SQL 穿着统计、单品查询只查单 id
- `lib/services/tryon.dart`：固定 size、请求体抽出、价格注释修正
- `test/tryon_prompt_test.dart`：新增两种模型 size 断言
- `test/t219c_wear_stats_test.dart`（新增）：新旧穿着统计一致性测试

## 每条实现
1. **底栏懒加载**：`_ShellState` 维护 `Set<int> _visited`（initState 先加入 `Shell.tab.value`，监听回调里把新 tab 加入），`build` 里 `IndexedStack` 对未访问位置放 `const SizedBox.shrink()`，访问过的页面仍保留在 IndexedStack 中，切走再切回不丢状态。5 个页面实例改为 `static const _pages`。
2. **穿着统计交给数据库**：`_wearStats()` 改为一条 `WITH wear AS (... UNION ALL ... json_each(outfits.clothes_ids)) ... SELECT cid, COUNT(*), MAX(date) GROUP BY cid` 的 SQL 聚合；用 `DISTINCT rid, cid, date` 保持原 Dart 实现里同一日历记录内重复单品只算一次（`ids.toSet()`）的语义，`json_valid` 保护非法 JSON。新增 `_wearStatOf(id)`，`clothesById` 只按该 id 聚合查询（WHERE/je.value 条件），不再拉全量 map。`allClothes()` 仍用一次聚合填充，返回结构 `Map<int, ({int n, String? last})>` 不变，调用方未改。
3. **数据库并发**：`openDatabase` 加 `onConfigure: (d) async { await d.rawQuery('PRAGMA journal_mode=WAL'); await d.rawQuery('PRAGMA busy_timeout=5000'); }`，PRAGMA 用 rawQuery。sqflite_common_ffi 下 `AppDb.I.open()` 测试通过，无报错。
4. **试衣固定分辨率**：`TryOn.sizeFor(model)`：`qwen-image-3.0` → `1664*2496`（2:3，4,153,344 像素 ≤ 2048*2048，2K 档），`qwen-image-3.0-pro` → `1024*1536`（2:3，1,572,864 ≤ 225 万像素，1K 档）；`buildRequestBody` 组装请求体并把 `size` 放进 `parameters`，`run()` 改用该函数。价格注释改为：输入 0.02 元/张；标准输出 0.18 元/张；pro 1K 0.25 / 2K 0.5 元/张。

## 测试结果
- `flutter analyze`：27 issues（≤ 27，均为既有 info）。
- `NO_PROXY=127.0.0.1,localhost flutter test`：70 通过，1 失败，仅 `test/screens_test.dart` setUpAll 缺 `/tmp/shot_fonts` 字体，符合验收预期。
- 新增/相关测试：`t219c_wear_stats_test.dart`（新旧次数与最后穿着日期一致，并断言具体值：c1=5/2026-01-05、c2=3/2026-01-05、c3=1/2026-01-03）、`tryon_prompt_test.dart`（两种模型请求体 size 及像素约束）全部通过。

## 遗留
- 无。screens_test 缺字体为环境问题，未处理。
