# T219d 修 Kotlin 编译错误（只改一行）报告

## 修改文件
`source/wardrobe-android/packages/backup_native/android/src/main/kotlin/com/mywardrobe/backup_native/BackupNativePlugin.kt`

## 修改内容（仅新增一行 import）
在 import 区 `import io.flutter.plugin.common.MethodChannel` 的下一行新增：

```kotlin
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
```

修改后 import 区第 21–23 行：

```kotlin
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.PluginRegistry
```

## 说明
- 类声明 `BackupNativePlugin : FlutterPlugin, MethodCallHandler, ...` 原先因缺少 import 报 `Unresolved reference 'MethodCallHandler'`，现补上该 import。
- 未修改任何其他文件或代码；未执行 git 操作；未读取 pub-cache；未编译或打包。
