package com.yinxia.yinxia

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import android.content.ContentValues
import android.media.MediaScannerConnection
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * design.md §18.8：Android 选音乐目录。
 *
 * 用 SAF 目录选择器（ACTION_OPEN_DOCUMENT_TREE）让用户挑目录，但不走
 * content:// 读文件——本机存储（内部共享存储 / SD 卡）上的树 URI 能还原成
 * 真实路径，有了音频读取权限（13+ 是 READ_MEDIA_AUDIO，以下是
 * READ_EXTERNAL_STORAGE），核心照桌面那套按路径 walk / 读标签，mpv 也按
 * 路径播。还原不了的（U 盘、云盘之类的 DocumentsProvider）返回 path=null，
 * Dart 侧提示暂不支持。
 *
 * 通道 yinxia/storage：
 *  · pickMusicFolder → null（用户取消）| {"uri": String, "path": String?}
 *  · requestAudioPermission → Boolean（已有或刚授予）
 *  · requestExportPermission → Boolean：FR-3.8 导出要的写权限（10+ 恒 true）
 *  · exportToMusic(source, relativeDir, fileName) → Boolean：把 source 拷进公共
 *    Music/Yinxia/<relativeDir>/（design.md §18.12）。false = 那儿已有同名同大小
 *    的文件，没拷；失败报 export_failed。拷贝在后台线程，结果回主线程。
 *  · shareFiles(paths: List<String>, title: String) → Boolean：把 <filesDir>/log-export
 *    下的文件交给系统分享面板（导出日志，§7.2）。目录外的路径报 bad_path。
 */
class StorageBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL)
    private var pendingPick: MethodChannel.Result? = null
    private var pendingPermission: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickMusicFolder" -> pickMusicFolder(result)
            "requestAudioPermission" -> requestPermission(audioPermission(), result)
            // FR-3.8 导出：10+ 走 MediaStore 不要权限；9 及以下按路径写公共
            // Music，要 WRITE_EXTERNAL_STORAGE（清单里封顶 28）。
            "requestExportPermission" ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) result.success(true)
                else requestPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE, result)
            "exportToMusic" -> exportToMusic(call, result)
            "shareFiles" -> shareFiles(call, result)
            "isMeteredNetwork" -> {
                // §18.9 仅 Wi-Fi 下载：移动数据、手机热点都算计费网络。
                val cm = activity.getSystemService(android.content.Context.CONNECTIVITY_SERVICE)
                    as android.net.ConnectivityManager
                result.success(cm.isActiveNetworkMetered)
            }
            "transcodeToAac" -> transcodeToAac(call, result)
            else -> result.notImplemented()
        }
    }

    private fun transcodeToAac(call: MethodCall, result: MethodChannel.Result) {
        val input = call.argument<String>("input")?.trim().orEmpty()
        val output = call.argument<String>("output")?.trim().orEmpty()
        val bitrate = call.argument<Int>("bitrate") ?: 192_000
        if (input.isEmpty() || output.isEmpty()) {
            result.error("bad_args", "缺少 input 或 output 路径", null)
            return
        }
        Thread {
            try {
                AudioTranscoder.transcodeToAac(input, output, bitrate)
                activity.runOnUiThread { result.success(true) }
            } catch (e: Throwable) {
                activity.runOnUiThread {
                    result.error(
                        "transcode_failed",
                        e.message ?: e.javaClass.simpleName,
                        null,
                    )
                }
            }
        }.start()
    }

    private fun pickMusicFolder(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "folder picker already open", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        try {
            activity.startActivityForResult(intent, REQUEST_PICK)
        } catch (e: Exception) {
            pendingPick = null
            result.error("unavailable", "no folder picker: ${e.message}", null)
        }
    }

    private fun audioPermission(): String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    private fun requestPermission(permission: String, result: MethodChannel.Result) {
        if (activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
            return
        }
        if (pendingPermission != null) {
            result.error("busy", "permission request already pending", null)
            return
        }
        pendingPermission = result
        activity.requestPermissions(arrayOf(permission), REQUEST_PERMISSION)
    }

    private fun shareFiles(call: MethodCall, result: MethodChannel.Result) {
        val paths = call.argument<List<String>>("paths").orEmpty()
        val title = call.argument<String>("title") ?: ""
        if (paths.isEmpty()) {
            result.error("bad_args", "no files to share", null)
            return
        }
        val authority = "${activity.packageName}.fileprovider"
        val uris = ArrayList<Uri>()
        try {
            for (p in paths) uris.add(FileProvider.getUriForFile(activity, authority, File(p)))
        } catch (e: IllegalArgumentException) {
            // 不在 share_paths.xml 开放的 log-export/ 下面。
            result.error("bad_path", e.message, null)
            return
        }
        val intent = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0])
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
        }
        intent.type = "text/plain"
        intent.putExtra(Intent.EXTRA_SUBJECT, title)
        // 读授权跟着 ClipData 走：只靠 EXTRA_STREAM 的话，部分接收方
        // （选择器转一手之后）拿不到授权。
        val clip = android.content.ClipData.newRawUri(title, uris[0])
        for (i in 1 until uris.size) clip.addItem(android.content.ClipData.Item(uris[i]))
        intent.clipData = clip
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            activity.startActivity(Intent.createChooser(intent, title))
            result.success(true)
        } catch (e: Exception) {
            result.error("unavailable", "no share target: ${e.message}", null)
        }
    }

    /**
     * FR-3.8 导出（§18.12）：下载目录是 App 私有的，别的播放器 / 文件管理器 /
     * 电脑连线都看不见，拷一份进公共 Music/Yinxia/ 才算「导出」。拷贝放后台
     * 线程（一张无损专辑几百 MB），结果 post 回主线程——MethodChannel.Result
     * 只能在主线程回。
     */
    private fun exportToMusic(call: MethodCall, result: MethodChannel.Result) {
        val source = File(call.argument<String>("source") ?: "")
        val relativeDir = (call.argument<String>("relativeDir") ?: "").trim('/')
        val fileName = call.argument<String>("fileName") ?: ""
        // Dart 侧已经清洗过（album_export.dart 的 safePathSegment），这里只挡
        // 越界：relativeDir 里出现 .. 就能写出 Music/Yinxia 之外。
        if (!source.isFile || fileName.isEmpty() || fileName.contains('/') ||
            relativeDir.split('/').any { it == ".." }
        ) {
            result.error("bad_args", "bad export arguments", null)
            return
        }
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        Thread {
            try {
                val copied = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    exportViaMediaStore(source, relativeDir, fileName)
                } else {
                    exportViaPath(source, relativeDir, fileName)
                }
                main.post { result.success(copied) }
            } catch (e: Exception) {
                main.post { result.error("export_failed", e.message ?: e.toString(), null) }
            }
        }.start()
    }

    /** 10+：MediaStore 插一行（IS_PENDING 期间别的 App 看不见半截文件）。 */
    @androidx.annotation.RequiresApi(Build.VERSION_CODES.Q)
    private fun exportViaMediaStore(source: File, relativeDir: String, fileName: String): Boolean {
        val resolver = activity.contentResolver
        val collection = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val relPath = "${Environment.DIRECTORY_MUSIC}/Yinxia/" +
            (if (relativeDir.isEmpty()) "" else "$relativeDir/")
        // 同名同大小已在：跳过。同名不同大小的交给 MediaStore 自己改名成「x (1)」，
        // 不覆盖——那可能是用户自己放的文件。查得到的只有我们写的和有读权限能
        // 看到的，看不到的照样不会被覆盖（insert 自动改名）。
        resolver.query(
            collection,
            arrayOf(MediaStore.MediaColumns.SIZE),
            "${MediaStore.MediaColumns.RELATIVE_PATH}=? AND ${MediaStore.MediaColumns.DISPLAY_NAME}=?",
            arrayOf(relPath, fileName),
            null
        )?.use { c ->
            if (c.moveToFirst() && c.getLong(0) == source.length()) return false
        }
        val ext = fileName.substringAfterLast('.', "").lowercase()
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "audio/*"
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relPath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values)
            ?: throw java.io.IOException("MediaStore refused $fileName")
        try {
            val out = resolver.openOutputStream(uri)
                ?: throw java.io.IOException("cannot open $uri")
            out.use { o -> source.inputStream().use { it.copyTo(o) } }
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return true
    }

    /** 9 及以下：按路径写公共 Music，再让媒体扫描器收录。 */
    private fun exportViaPath(source: File, relativeDir: String, fileName: String): Boolean {
        @Suppress("DEPRECATION")
        val music = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC)
        val dir = File(music, if (relativeDir.isEmpty()) "Yinxia" else "Yinxia/$relativeDir")
        val dest = File(dir, fileName)
        if (dest.isFile && dest.length() == source.length()) return false
        if (!dir.isDirectory && !dir.mkdirs()) throw java.io.IOException("cannot create $dir")
        val part = File(dir, "$fileName.part")
        source.copyTo(part, overwrite = true)
        if (!part.renameTo(dest)) {
            dest.delete()
            if (!part.renameTo(dest)) throw java.io.IOException("cannot rename to $dest")
        }
        MediaScannerConnection.scanFile(activity, arrayOf(dest.path), null, null)
        return true
    }

    /** MainActivity.onActivityResult 转进来；不是我们的请求返回 false。 */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_PICK) return false
        val result = pendingPick ?: return true
        pendingPick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        // 留着授权：以后要走 content:// 兜底（§18.2 的 fd 路线）时还用得上，
        // 不留的话重启后这棵树就读不到了。拿不到持久授权不影响按路径读。
        try {
            activity.contentResolver.takePersistableUriPermission(
                uri, Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (_: SecurityException) {
        }
        result.success(mapOf("uri" to uri.toString(), "path" to treeUriToPath(uri)))
        return true
    }

    /** MainActivity.onRequestPermissionsResult 转进来。 */
    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQUEST_PERMISSION) return false
        val result = pendingPermission ?: return true
        pendingPermission = null
        result.success(
            grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        )
        return true
    }

    companion object {
        const val CHANNEL = "yinxia/storage"
        private const val REQUEST_PICK = 0x5901
        private const val REQUEST_PERMISSION = 0x5902
        private const val EXTERNAL_STORAGE_AUTHORITY = "com.android.externalstorage.documents"

        /**
         * 外部存储提供者的树 URI → 真实路径。文档 id 形如 "primary:Music/Pop"
         * （内部共享存储）或 "1A2B-3C4D:Music"（SD 卡，卷 UUID 即 /storage 下的
         * 目录名）。别的提供者、或拼出来的目录不存在，返回 null。
         */
        fun treeUriToPath(uri: Uri): String? {
            if (uri.authority != EXTERNAL_STORAGE_AUTHORITY) return null
            val docId = try {
                DocumentsContract.getTreeDocumentId(uri)
            } catch (_: IllegalArgumentException) {
                return null
            }
            val colon = docId.indexOf(':')
            if (colon <= 0) return null
            val volume = docId.substring(0, colon)
            val relative = docId.substring(colon + 1).trim('/')
            @Suppress("DEPRECATION")
            val base = if (volume.equals("primary", ignoreCase = true)) {
                Environment.getExternalStorageDirectory().path
            } else {
                "/storage/$volume"
            }
            val path = if (relative.isEmpty()) base else "$base/$relative"
            return if (File(path).isDirectory) path else null
        }
    }
}
