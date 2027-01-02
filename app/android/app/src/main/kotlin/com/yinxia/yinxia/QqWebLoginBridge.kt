package com.yinxia.yinxia

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 通道 yinxia/qq_web_login：Android 内置轻量系统 WebView 登录 QQ 音乐并自动读取 Cookie。
 * 登录完成后检测到 `uin`/`wxuin` + `qqmusic_key`/`qm_keyst`/`p_skey`/`skey` 即自动回传，
 * 也支持右上角手动点「完成」读取当前 Cookie。零第三方插件。
 */
class QqWebLoginBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL)
    private var pendingResult: MethodChannel.Result? = null
    private var dialog: Dialog? = null
    private var webView: WebView? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var disposed = false

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        dismissDialog()
        pendingResult = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "login" -> openLogin(result)
            else -> result.notImplemented()
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun openLogin(result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("busy", "login dialog already open", null)
            return
        }
        if (activity.isFinishing || activity.isDestroyed) {
            result.error("unavailable", "activity unavailable", null)
            return
        }
        pendingResult = result
        mainHandler.post {
            val container = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                setBackgroundColor(Color.WHITE)
            }

            // 顶部简易操作栏：取消 / 标题 / 完成读取
            val bar = LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(Color.parseColor("#F7F7F7"))
                setPadding(dp(8), dp(6), dp(8), dp(6))
            }
            val cancelBtn = Button(activity).apply {
                text = "取消"
                setBackgroundColor(Color.TRANSPARENT)
                setTextColor(Color.parseColor("#555555"))
                setOnClickListener {
                    finishWithCancel()
                }
            }
            val titleView = TextView(activity).apply {
                text = "登录 QQ 音乐"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
                setTextColor(Color.parseColor("#222222"))
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }
            val doneBtn = Button(activity).apply {
                text = "读取凭证"
                setBackgroundColor(Color.TRANSPARENT)
                setTextColor(Color.parseColor("#EC4141"))
                setOnClickListener {
                    val cookie = collectQqCookie()
                    if (cookie.isNotBlank()) {
                        finishWithSuccess(cookie)
                    }
                }
            }
            bar.addView(cancelBtn)
            bar.addView(titleView)
            bar.addView(doneBtn)

            val progressBar = ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 100
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(3))
            }

            val cookieManager = CookieManager.getInstance()
            cookieManager.setAcceptCookie(true)

            val wv = WebView(activity).apply {
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.useWideViewPort = true
                settings.loadWithOverviewMode = true
                cookieManager.setAcceptThirdPartyCookies(this, true)
                webChromeClient = object : WebChromeClient() {
                    override fun onProgressChanged(view: WebView?, newProgress: Int) {
                        progressBar.progress = newProgress
                        progressBar.visibility = if (newProgress >= 100) android.view.View.GONE else android.view.View.VISIBLE
                    }
                }
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                        return false
                    }

                    override fun onPageFinished(view: WebView?, url: String?) {
                        super.onPageFinished(view, url)
                        cookieManager.flush()
                        val cookie = collectQqCookie()
                        if (hasLoginKeys(cookie)) {
                            finishWithSuccess(cookie)
                        }
                    }
                }
            }
            webView = wv

            container.addView(bar)

            // 登录方式切换行：QQ 账号 / 微信扫码
            val modeBar = LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER
                setBackgroundColor(Color.parseColor("#FFFFFF"))
                setPadding(dp(12), dp(4), dp(12), dp(4))
            }
            val hintView = TextView(activity).apply {
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setTextColor(Color.parseColor("#666666"))
                gravity = Gravity.CENTER
                setPadding(dp(12), 0, dp(12), dp(6))
                text = "内置浏览器不支持跳 QQ 一键登录，请切到「微信扫码」或在电脑粘贴 Cookie"
            }
            val qqBtn = Button(activity).apply {
                text = "QQ 账号"
                setBackgroundColor(Color.TRANSPARENT)
                setTextColor(Color.parseColor("#EC4141"))
                setOnClickListener {
                    hintView.text = "内置浏览器不支持跳 QQ 一键登录，请切到「微信扫码」或在电脑粘贴 Cookie"
                    webView?.loadUrl(LOGIN_URL)
                }
            }
            val wxBtn = Button(activity).apply {
                text = "微信扫码"
                setBackgroundColor(Color.TRANSPARENT)
                setTextColor(Color.parseColor("#333333"))
                setOnClickListener {
                    hintView.text = "截图或用另一台设备微信扫码登录，成功后自动读取凭证"
                    webView?.loadUrl(WECHAT_LOGIN_URL)
                }
            }
            modeBar.addView(qqBtn)
            modeBar.addView(wxBtn)

            container.addView(modeBar)
            container.addView(hintView)
            container.addView(progressBar)
            container.addView(wv)

            val dlg = Dialog(activity, android.R.style.Theme_Material_Light_NoActionBar_Fullscreen).apply {
                setContentView(container)
                setOnCancelListener { finishWithCancel() }
            }
            dialog = dlg
            dlg.show()
            wv.loadUrl(LOGIN_URL)
        }
    }

    private fun collectQqCookie(): String {
        val cm = CookieManager.getInstance()
        val parts = linkedMapOf<String, String>()
        for (domain in listOf("https://y.qq.com/", "https://u6.y.qq.com/", "https://c.y.qq.com/", "https://qq.com/")) {
            val raw = cm.getCookie(domain) ?: continue
            for (pair in raw.split(";")) {
                val eq = pair.indexOf('=')
                if (eq <= 0) continue
                val key = pair.substring(0, eq).trim()
                val value = pair.substring(eq + 1).trim()
                if (key.isNotEmpty() && value.isNotEmpty()) {
                    parts[key] = value
                }
            }
        }
        return parts.entries.joinToString("; ") { "${it.key}=${it.value}" }
    }

    private fun hasLoginKeys(cookie: String): Boolean {
        val hasKey = cookie.contains("qqmusic_key=") ||
            cookie.contains("qm_keyst=") ||
            cookie.contains("p_skey=") ||
            cookie.contains("skey=")
        val hasUser = cookie.contains("uin=") || cookie.contains("wxuin=") || cookie.contains("wxunionid=")
        return hasKey && hasUser
    }

    private fun finishWithSuccess(cookie: String) {
        val r = pendingResult ?: return
        pendingResult = null
        dismissDialog()
        if (!disposed) r.success(cookie)
    }

    private fun finishWithCancel() {
        val r = pendingResult ?: return
        pendingResult = null
        dismissDialog()
        if (!disposed) r.error("cancelled", "login cancelled", null)
    }

    private fun dismissDialog() {
        mainHandler.post {
            try {
                webView?.stopLoading()
                webView?.destroy()
            } catch (_: Throwable) {
            }
            webView = null
            try {
                dialog?.dismiss()
            } catch (_: Throwable) {
            }
            dialog = null
        }
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), activity.resources.displayMetrics).toInt()

    companion object {
        const val CHANNEL = "yinxia/qq_web_login"
        // 直开 QQ 音乐官方 OAuth 移动 H5 登录入口（服务端会下发带 h5sig 签名的 style=35 登录页），
        // 登录完成后自动跳回 y.qq.com 并写入 .qq.com Cookie。
        private const val LOGIN_URL =
            "https://graph.qq.com/oauth2.0/authorize?response_type=code&client_id=100497308&redirect_uri=https%3A%2F%2Fy.qq.com%2Fportal%2Fwx_redirect.html%3Flogin_type%3D1&state=yinxia&display=mobile"
        private const val WECHAT_LOGIN_URL =
            "https://open.weixin.qq.com/connect/qrconnect?appid=wx48db31d50e334801&redirect_uri=https%3A%2F%2Fy.qq.com%2Fportal%2Fwx_redirect.html%3Flogin_type%3D2&response_type=code&scope=snsapi_login&state=yinxia"
    }
}
