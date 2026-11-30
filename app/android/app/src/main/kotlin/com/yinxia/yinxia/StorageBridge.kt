package com.yinxia.yinxia

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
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
            "requestAudioPermission" -> requestAudioPermission(result)
            "shareFiles" -> shareFiles(call, result)
            "isMeteredNetwork" -> {
                // §18.9 仅 Wi-Fi 下载：移动数据、手机热点都算计费网络。
                val cm = activity.getSystemService(android.content.Context.CONNECTIVITY_SERVICE)
                    as android.net.ConnectivityManager
                result.success(cm.isActiveNetworkMetered)
            }
            else -> result.notImplemented()
        }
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

    private fun requestAudioPermission(result: MethodChannel.Result) {
        val permission = audioPermission()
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
