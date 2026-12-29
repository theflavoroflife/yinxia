package com.yinxia.yinxia

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var storage: StorageBridge? = null
    private var media: MediaBridge? = null
    private var credentials: CredentialBridge? = null
    private var googleAuth: GoogleAuthBridge? = null
    private var qqWebLogin: QqWebLoginBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        storage = StorageBridge(this, messenger)
        media = MediaBridge(this, messenger)
        credentials = CredentialBridge(this, messenger)
        googleAuth = GoogleAuthBridge(this, messenger)
        qqWebLogin = QqWebLoginBridge(this, messenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        storage?.dispose()
        storage = null
        media?.dispose()
        media = null
        credentials?.dispose()
        credentials = null
        googleAuth?.dispose()
        googleAuth = null
        qqWebLogin?.dispose()
        qqWebLogin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    /**
     * §18.7：在首页按返回键 = 退到后台，不是关掉 Activity。Flutter 引擎跟着
     * Activity 走，finish 了引擎就没了，正在放的歌会跟着停——音乐 App
     * 的返回键不该是「停止播放」。真要退出：从最近任务里划掉。
     */
    override fun popSystemNavigator(): Boolean {
        moveTaskToBack(true)
        return true
    }

    @Deprecated("FlutterActivity is a plain Activity; no ActivityResult API here")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (storage?.onActivityResult(requestCode, resultCode, data) == true) return
        if (googleAuth?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (storage?.onRequestPermissionsResult(requestCode, grantResults) == true) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
