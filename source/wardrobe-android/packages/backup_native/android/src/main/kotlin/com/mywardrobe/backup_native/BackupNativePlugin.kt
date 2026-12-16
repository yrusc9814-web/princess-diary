package com.mywardrobe.backup_native

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.MediaStore
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 自动备份的落盘通道（插件形式，置于 GeneratedPluginRegistrant，主引擎和
 * WorkManager 后台引擎都会自动注册）：
 *  - Android 10+ 走 MediaStore.Files（external_primary），RELATIVE_PATH = Documents/公主日记备份
 *  - Android 9 及以下走 WRITE_EXTERNAL_STORAGE 直接写公共 Documents
 * 所有文件 IO 都在单线程 Executor 上执行，结果切回主线程回调。
 */
class BackupNativePlugin : FlutterPlugin, MethodCallHandler, ActivityAware,
    PluginRegistry.RequestPermissionsResultListener, PluginRegistry.ActivityResultListener {

    private lateinit var context: Context
    private var channel: MethodChannel? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var activity: Activity? = null

    private var executor: ExecutorService? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private var pendingResult: MethodChannel.Result? = null
    private var pendingAction: (() -> Unit)? = null
    private var pendingPickResult: MethodChannel.Result? = null
    private val pickRequestCode = 21702

    // list/save/delete 三处共用；Files 集合才允许任意 RELATIVE_PATH（API 29+ 用 external_primary）
    private val backupCollection: Uri
        get() = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    private val relPath = "Documents/公主日记备份"
    private val prefix = "gongzhuriji_"
    private val suffix = ".wrdx"

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        executor = Executors.newSingleThreadExecutor()
        channel = MethodChannel(binding.binaryMessenger, "princess_diary/backup").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        pendingResult = null
        pendingAction = null
        executor?.shutdown()
        executor = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "listBackups" -> withStoragePermission(result) {
                submit(result, "list_failed") { listBackups() }
            }
            "saveBackup" -> {
                val path = call.argument<String>("path")
                val name = call.argument<String>("name")
                if (path == null || name == null) {
                    result.error("bad_args", "path/name 不能为空", null)
                    return
                }
                withStoragePermission(result) {
                    submit(result, "save_failed") { saveBackup(File(path), name) }
                }
            }
            "deleteBackup" -> {
                val name = call.argument<String>("name")
                if (name == null) {
                    result.error("bad_args", "name 不能为空", null)
                    return
                }
                withStoragePermission(result) {
                    submit(result, "delete_failed") {
                        deleteBackup(name)
                        true
                    }
                }
            }
            "pickFolder" -> pickFolder(result)
            "folderStatus" -> {
                val uri = call.argument<String>("uri")
                if (uri == null) {
                    result.error("bad_args", "uri 不能为空", null)
                    return
                }
                submit(result, "folder_status_failed") { folderStatus(uri) }
            }
            "listInFolder" -> {
                val uri = call.argument<String>("uri")
                if (uri == null) {
                    result.error("bad_args", "uri 不能为空", null)
                    return
                }
                submit(result, "list_folder_failed") { listInFolder(uri) }
            }
            "deleteInFolder" -> {
                val uri = call.argument<String>("uri")
                val name = call.argument<String>("name")
                if (uri == null || name == null) {
                    result.error("bad_args", "uri/name 不能为空", null)
                    return
                }
                submit(result, "delete_folder_failed") { deleteInFolder(uri, name) }
            }
            "openForWrite" -> {
                val uri = call.argument<String>("uri")
                val name = call.argument<String>("name")
                if (uri == null || name == null) {
                    result.error("bad_args", "uri/name 不能为空", null)
                    return
                }
                submit(result, "open_for_write_failed") { openForWrite(uri, name) }
            }
            "closeFd" -> {
                val fd = call.argument<Int>("fd")
                if (fd == null) {
                    result.error("bad_args", "fd 不能为空", null)
                    return
                }
                submit(result, "close_fd_failed") {
                    ParcelFileDescriptor.adoptFd(fd).close()
                    true
                }
            }
            "copyToFolder" -> {
                val uri = call.argument<String>("uri")
                val name = call.argument<String>("name")
                val path = call.argument<String>("srcPath")
                if (uri == null || name == null || path == null) {
                    result.error("bad_args", "uri/name/srcPath 不能为空", null)
                    return
                }
                submit(result, "copy_to_folder_failed") { copyToFolder(uri, name, path) }
            }
            "copyToCache" -> {
                val docUri = call.argument<String>("docUri")
                if (docUri == null) {
                    result.error("bad_args", "docUri 不能为空", null)
                    return
                }
                submit(result, "copy_to_cache_failed") { copyToCache(docUri) }
            }
            else -> result.notImplemented()
        }
    }

    /** 在单线程 Executor 上执行 IO，结果回到主线程回调。 */
    private fun submit(result: MethodChannel.Result, errorCode: String, block: () -> Any?) {
        executor?.execute {
            try {
                val value = block()
                mainHandler.post { result.success(value) }
            } catch (e: Exception) {
                mainHandler.post { result.error(errorCode, e.message, null) }
            }
        }
    }

    /** Android 9 及以下需要写外部存储权限；先请求再执行。后台引擎无 Activity 时直接报错。 */
    private fun withStoragePermission(result: MethodChannel.Result, action: () -> Unit) {
        if (Build.VERSION.SDK_INT >= 29 ||
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        ) {
            action()
            return
        }
        val act = activity
        if (act == null) {
            result.error("permission_denied", "没有外部存储写入权限", null)
            return
        }
        pendingResult = result
        pendingAction = action
        act.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), 21701)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode != 21701) return false
        val action = pendingAction
        val result = pendingResult
        pendingAction = null
        pendingResult = null
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted && action != null) {
            action()
        } else {
            result?.error("permission_denied", "没有外部存储写入权限", null)
        }
        return true
    }

    private fun legacyDir(): File =
        File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS), "公主日记备份")

    private fun listBackups(): List<String> {
        val out = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= 29) {
            val projection = arrayOf(MediaStore.MediaColumns.DISPLAY_NAME)
            val selection = "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? AND ${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ?"
            val args = arrayOf("$relPath%", "$prefix%")
            context.contentResolver.query(backupCollection, projection, selection, args, null)?.use { c ->
                while (c.moveToNext()) {
                    val n = c.getString(0) ?: continue
                    if (n.startsWith(prefix) && n.endsWith(suffix)) out.add(n)
                }
            }
        } else {
            legacyDir().listFiles()?.forEach { f ->
                if (f.isFile && f.name.startsWith(prefix) && f.name.endsWith(suffix)) out.add(f.name)
            }
        }
        out.sort()
        return out
    }

    private fun saveBackup(src: File, name: String): String {
        if (!src.exists()) throw IllegalStateException("临时备份文件不存在")
        if (Build.VERSION.SDK_INT >= 29) {
            val resolver = context.contentResolver
            // 同一分钟再次备份时文件名相同：先删掉同名旧文件，保证目录里只有一份
            deleteBackup(name)
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, "application/octet-stream")
                put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri: Uri = resolver.insert(backupCollection, values)
                ?: throw IllegalStateException("MediaStore 无法创建文件")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    src.inputStream().use { it.copyTo(out) }
                } ?: throw IllegalStateException("无法写入文件")
                val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                resolver.update(uri, done, null, null)
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
            return queryName(uri) ?: name
        } else {
            val dir = legacyDir()
            if (!dir.exists() && !dir.mkdirs()) throw IllegalStateException("无法创建备份目录")
            val target = File(dir, name)
            // 同名文件直接覆盖（与 MediaStore 行为不同，去掉再拷）
            if (target.exists()) target.delete()
            src.copyTo(target, overwrite = true)
            return name
        }
    }

    private fun queryName(uri: Uri): String? {
        context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) return c.getString(0)
        }
        return null
    }

    private fun deleteBackup(name: String) {
        if (Build.VERSION.SDK_INT >= 29) {
            val selection = "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? AND ${MediaStore.MediaColumns.DISPLAY_NAME} = ?"
            val args = arrayOf("$relPath%", name)
            context.contentResolver.delete(backupCollection, selection, args)
        } else {
            val f = File(legacyDir(), name)
            if (f.exists()) f.delete()
        }
    }

    private fun pickFolder(result: MethodChannel.Result) {
        val act = activity
        if (act == null) {
            result.error("no_activity", "需要前台界面才能选择备份文件夹", null)
            return
        }
        if (pendingPickResult != null) {
            result.error("busy", "正在选择文件夹", null)
            return
        }
        pendingPickResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        try {
            @Suppress("DEPRECATION")
            act.startActivityForResult(intent, pickRequestCode)
        } catch (e: Exception) {
            pendingPickResult = null
            result.error("pick_failed", e.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != pickRequestCode) return false
        val result = pendingPickResult ?: return true
        pendingPickResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        try {
            val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            context.contentResolver.takePersistableUriPermission(uri, flags)
            result.success(uri.toString())
        } catch (e: Exception) {
            result.error("permission_failed", e.message, null)
        }
        return true
    }

    private fun folderStatus(uriStr: String): Map<String, Any?> {
        val uri = Uri.parse(uriStr)
        val granted = context.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        }
        var name = ""
        try {
            val docUri = DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
            context.contentResolver.query(
                docUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null, null, null
            )?.use { c ->
                if (c.moveToFirst()) name = c.getString(0) ?: ""
            }
        } catch (_: Exception) {
        }
        if (name.isEmpty()) name = uri.lastPathSegment ?: uriStr
        return mapOf("granted" to granted, "name" to name)
    }

    private fun listInFolder(uriStr: String): List<Map<String, Any?>> {
        val tree = Uri.parse(uriStr)
        val treeDocId = DocumentsContract.getTreeDocumentId(tree)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, treeDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            DocumentsContract.Document.COLUMN_SIZE
        )
        val out = ArrayList<Map<String, Any?>>()
        context.contentResolver.query(childrenUri, projection, null, null, null)?.use { c ->
            while (c.moveToNext()) {
                val docId = c.getString(0) ?: continue
                val n = c.getString(1) ?: continue
                if (!n.startsWith(prefix) || !n.endsWith(suffix)) continue
                val modified = if (c.isNull(2)) 0L else c.getLong(2)
                val size = if (c.isNull(3)) 0L else c.getLong(3)
                val docUri = DocumentsContract.buildDocumentUriUsingTree(tree, docId)
                out.add(mapOf("name" to n, "docUri" to docUri.toString(), "modified" to modified, "size" to size))
            }
        }
        out.sortWith(
            compareByDescending<Map<String, Any?>> { (it["modified"] as? Long) ?: 0L }
                .thenByDescending { (it["name"] as? String) ?: "" }
        )
        return out
    }

    private fun findChild(tree: Uri, name: String): Uri? {
        val treeDocId = DocumentsContract.getTreeDocumentId(tree)
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, treeDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME
        )
        context.contentResolver.query(childrenUri, projection, null, null, null)?.use { c ->
            while (c.moveToNext()) {
                val docId = c.getString(0) ?: continue
                val n = c.getString(1) ?: continue
                if (n == name) return DocumentsContract.buildDocumentUriUsingTree(tree, docId)
            }
        }
        return null
    }

    private fun deleteInFolder(uriStr: String, name: String): Boolean {
        val tree = Uri.parse(uriStr)
        val docUri = findChild(tree, name) ?: return false
        return try {
            DocumentsContract.deleteDocument(context.contentResolver, docUri)
        } catch (_: Exception) {
            false
        }
    }

    private fun queryDisplayName(docUri: Uri): String? {
        context.contentResolver.query(
            docUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null, null, null
        )?.use { c ->
            if (c.moveToFirst()) return c.getString(0)
        }
        return null
    }

    private fun openForWrite(uriStr: String, name: String): Map<String, Any> {
        val tree = Uri.parse(uriStr)
        val resolver = context.contentResolver
        val docUri = DocumentsContract.createDocument(resolver, tree, "application/octet-stream", name)
            ?: throw IllegalStateException("无法创建备份文件")
        val actualName = queryDisplayName(docUri) ?: name
        try {
            val pfd = resolver.openFileDescriptor(docUri, "w")
                ?: throw IllegalStateException("无法打开备份文件")
            val fd = pfd.detachFd()
            return mapOf("fd" to fd, "docUri" to docUri.toString(), "name" to actualName)
        } catch (e: Exception) {
            try {
                DocumentsContract.deleteDocument(resolver, docUri)
            } catch (_: Exception) {
            }
            throw e
        }
    }

    private fun copyToFolder(uriStr: String, name: String, srcPath: String): Map<String, Any> {
        val src = File(srcPath)
        if (!src.exists()) throw IllegalStateException("临时备份文件不存在")
        val tree = Uri.parse(uriStr)
        val resolver = context.contentResolver
        val docUri = DocumentsContract.createDocument(resolver, tree, "application/octet-stream", name)
            ?: throw IllegalStateException("无法创建备份文件")
        val actualName = queryDisplayName(docUri) ?: name
        try {
            resolver.openOutputStream(docUri)?.use { out ->
                src.inputStream().use { it.copyTo(out) }
            } ?: throw IllegalStateException("无法写入备份文件")
        } catch (e: Exception) {
            try {
                DocumentsContract.deleteDocument(resolver, docUri)
            } catch (_: Exception) {
            }
            throw e
        }
        return mapOf("name" to actualName, "docUri" to docUri.toString())
    }

    private fun copyToCache(docUriStr: String): String {
        val docUri = Uri.parse(docUriStr)
        val name = queryDisplayName(docUri) ?: "backup.wrdx"
        val safe = name.replace(Regex("[^A-Za-z0-9._-]"), "_")
        val out = File(context.cacheDir, "restore_${System.currentTimeMillis()}_$safe")
        context.contentResolver.openInputStream(docUri)?.use { input ->
            out.outputStream().use { input.copyTo(it) }
        } ?: throw IllegalStateException("无法读取备份文件")
        return out.absolutePath
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addRequestPermissionsResultListener(this)
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attachActivity(binding)
    }

    override fun onDetachedFromActivity() {
        detachActivity()
    }

    private fun attachActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addRequestPermissionsResultListener(this)
        binding.addActivityResultListener(this)
    }

    private fun detachActivity() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
        val pending = pendingPickResult
        pendingPickResult = null
        pending?.error("no_activity", "界面已关闭", null)
    }
}
