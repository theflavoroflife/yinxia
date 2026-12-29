package com.yinxia.yinxia

import android.accounts.Account
import android.app.Activity
import android.content.Intent
import android.content.IntentSender
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.ClearTokenRequest
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Task
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * design.md §19.6：Android 上的 Google 授权走 Google Play 服务的
 * AuthorizationClient（Identity API）。它按「包名 + 签名 SHA-1」认 App，代码里
 * 不带 client ID（注册步骤见 design.md §19.6 落地注）；发的是约一小时有效的
 * 访问令牌，没有 refresh token，过期后 Dart 侧再调 authorize——已授权过的话
 * 这一次不弹窗。桌面那条路（系统浏览器 + PKCE + refresh token）在
 * google_auth.dart 的 GoogleDesktopAuth。
 *
 * 通道 yinxia/google_auth：
 *  · available → Boolean：这台设备有没有 Google Play 服务。没有的机型 Dart 侧
 *    不显示 Google Drive 入口（版本太旧算有，点了再提示升级）。
 *  · authorize {clearToken?: String} → {"accessToken": String}。第一次要用户
 *    在 Google 的界面上选账号、点同意，结果经 MainActivity.onActivityResult
 *    转回来。clearToken 是过期 / 被拒的旧令牌，先从 Google Play 服务的缓存里
 *    清掉再要新的，不然 authorize() 可能把同一个令牌原样发回来。
 *    错误码：cancelled / network / update / unavailable / developer / failed / busy。
 *  · revoke {account: String?} → null。撤销本 App 对该账号的授权并清缓存；
 *    失败也回 null——Dart 侧当尽力而为，本地记录照删。
 */
class GoogleAuthBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL)
    private var pendingAuthorize: MethodChannel.Result? = null
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        // 引擎走了就没法再回结果；挂着的请求作废（Dart 侧那只 Future 的主人
        // 已经不在了）。
        pendingAuthorize = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "available" -> result.success(servicesProblem() != "unavailable")
            "authorize" -> authorize(call.argument("clearToken"), result)
            "revoke" -> revoke(call.argument("account"), result)
            else -> result.notImplemented()
        }
    }

    /**
     * Google Play 服务能不能用：能用返回 null；没装 / 停用 / 坏了是 unavailable
     * （Dart 侧不显示入口），版本太旧是 update（入口照常显示，点了提示升级）。
     */
    private fun servicesProblem(): String? =
        when (GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(activity)) {
            ConnectionResult.SUCCESS -> null
            ConnectionResult.SERVICE_VERSION_UPDATE_REQUIRED -> "update"
            else -> "unavailable"
        }

    private fun authorize(clearToken: String?, result: MethodChannel.Result) {
        if (pendingAuthorize != null) {
            result.error("busy", "authorization already in progress", null)
            return
        }
        when (val problem = servicesProblem()) {
            "unavailable" -> {
                result.error(problem, "Google Play services not available", null)
                return
            }
            "update" -> {
                result.error(problem, "Google Play services out of date", null)
                return
            }
        }
        pendingAuthorize = result
        val client = Identity.getAuthorizationClient(activity)
        val request = AuthorizationRequest.builder()
            .setRequestedScopes(listOf(Scope(DRIVE_SCOPE), Scope(DRIVE_APPDATA_SCOPE)))
            .build()
        val ask = Runnable {
            // 监听器缺省在主线程跑：MethodChannel.Result 只能在主线程回。
            client.authorize(request).addOnCompleteListener { onAuthorized(it, result) }
        }
        if (clearToken == null) {
            ask.run()
        } else {
            // 清不掉（令牌已不在缓存里）不影响后面照常要新的。
            client.clearToken(ClearTokenRequest.builder().setToken(clearToken).build())
                .addOnCompleteListener { ask.run() }
        }
    }

    /** authorize() 的 Task 回来：没拿到的按状态码报错；要用户点同意的去拉界面。 */
    private fun onAuthorized(task: Task<AuthorizationResult>, result: MethodChannel.Result) {
        if (disposed || pendingAuthorize !== result) return
        val exception = task.exception
        if (exception is ApiException) {
            pendingAuthorize = null
            result.error(errorCode(exception.statusCode), exception.message ?: "authorize failed", null)
            return
        }
        if (!task.isSuccessful || task.result == null) {
            pendingAuthorize = null
            result.error("failed", exception?.message ?: "authorize failed", null)
            return
        }
        val authorization = task.result
        if (authorization.hasResolution()) {
            // hasResolution() 为真时 pendingIntent 一定有；判空只是给编译器看。
            val sender = authorization.pendingIntent?.intentSender
            if (sender == null) {
                pendingAuthorize = null
                result.error("failed", "no resolution intent", null)
                return
            }
            try {
                // FlutterActivity 不是 ComponentActivity，没有 Activity Result API；
                // 和 StorageBridge 一样走 startActivityForResult 那一套。
                activity.startIntentSenderForResult(sender, REQUEST_AUTHORIZE, null, 0, 0, 0)
            } catch (e: IntentSender.SendIntentException) {
                pendingAuthorize = null
                result.error("failed", "cannot launch Google authorization: ${e.message}", null)
            }
            return
        }
        pendingAuthorize = null
        val token = authorization.accessToken
        if (token.isNullOrEmpty()) {
            result.error("failed", "no access token", null)
        } else {
            result.success(mapOf("accessToken" to token))
        }
    }

    /** MainActivity.onActivityResult 转进来；不是我们的请求返回 false。 */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_AUTHORIZE) return false
        val result = pendingAuthorize ?: return true
        pendingAuthorize = null
        if (data == null) {
            result.error("cancelled", "Google authorization was not completed", null)
            return true
        }
        try {
            // 先让 Google Play 服务解析 Intent：即便 resultCode 为 RESULT_CANCELED，
            // data 里也可能携带 DEVELOPER_ERROR / NETWORK_ERROR 等真实 ApiException，
            // 不能在解析前直接归类成 cancelled 吞掉报错原因。
            val authorization = Identity.getAuthorizationClient(activity)
                .getAuthorizationResultFromIntent(data)
            if (resultCode != Activity.RESULT_OK) {
                result.error("cancelled", "Google authorization was not completed", null)
                return true
            }
            val token = authorization.accessToken
            if (token.isNullOrEmpty()) {
                result.error("failed", "no access token", null)
            } else {
                result.success(mapOf("accessToken" to token))
            }
        } catch (e: ApiException) {
            result.error(errorCode(e.statusCode), e.message ?: "authorization failed", null)
        }
        return true
    }

    private fun revoke(account: String?, result: MethodChannel.Result) {
        val builder = RevokeAccessRequest.builder()
        if (!account.isNullOrEmpty()) builder.setAccount(Account(account, "com.google"))
        Identity.getAuthorizationClient(activity).revokeAccess(builder.build())
            .addOnCompleteListener {
                // 尽力而为：账号已从设备上删掉时 Task 会失败，Dart 侧照样删本地记录。
                if (!disposed) result.success(null)
            }
    }

    companion object {
        const val CHANNEL = "yinxia/google_auth"

        // StorageBridge 占着 0x5901 / 0x5902。
        private const val REQUEST_AUTHORIZE = 0x5903
        // 升级为完整 drive 读写权限，支持手机端直接上传歌曲和新建目录（与 Dart 侧
        // googleDriveScopes 保持一致）。
        private const val DRIVE_SCOPE = "https://www.googleapis.com/auth/drive"
        // 投递箱同步往应用数据目录写（design.md §19.14 落地注）；和 Dart 侧
        // googleDriveScopes 保持一致。
        private const val DRIVE_APPDATA_SCOPE = "https://www.googleapis.com/auth/drive.appdata"

        /** ApiException 状态码 → 通道错误码（Dart 侧 GooglePlayAuth 按它挑文案）。 */
        fun errorCode(status: Int): String = when (status) {
            CommonStatusCodes.CANCELED -> "cancelled"
            CommonStatusCodes.NETWORK_ERROR -> "network"
            CommonStatusCodes.SERVICE_VERSION_UPDATE_REQUIRED -> "update"
            // 包名 / 签名和 Google Cloud 里登记的对不上就是它。
            CommonStatusCodes.DEVELOPER_ERROR -> "developer"
            else -> "failed"
        }
    }
}
