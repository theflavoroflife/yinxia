package com.yinxia.yinxia

import android.app.Notification
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * design.md §18.7：播放中的前台服务。它自己不放声音（声音在 media_kit
 * 里），作用只有一个——播放时让进程算「前台」，切到后台、锁屏后不被
 * 系统回收；顺带承接 12 及以下通知栏按钮的 PendingIntent。
 *
 * 同进程直接持有实例（[instance]），MediaBridge 换通知 / 退前台都是直接
 * 方法调用，不再走 startService（App 在后台时 startService 会被拦）。
 */
class PlaybackService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_BUTTON) {
            intent.getStringExtra(EXTRA_BUTTON)?.let { MediaBridge.current?.onNotificationButton(it) }
            return START_NOT_STICKY
        }
        // startForegroundService 之后 5 秒内必须 startForeground。
        pending?.let { (id, notification) -> enterForeground(id, notification) }
        return START_NOT_STICKY
    }

    private fun enterForeground(id: Int, notification: Notification): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(id, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            } else {
                startForeground(id, notification)
            }
            inForeground = true
            true
        } catch (e: Exception) {
            // 12+ 后台起前台服务受限（ForegroundServiceStartNotAllowedException）：
            // 媒体按键 / 通知按钮触发的有豁免，真被拦了也只是丢了「保活」，
            // 声音照放，返回 false 由 MediaBridge 改走 NotificationManager.notify 刷新卡片。
            Log.w(TAG, "startForeground refused: ${e.message}")
            false
        }
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 用户从最近任务里划掉了 App：Flutter 引擎跟着 Activity 走，界面没了
        // 播放器也就没人管了，整个进程一起收掉（通知也随之消失）。
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        android.os.Process.killProcess(android.os.Process.myPid())
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        inForeground = false
        super.onDestroy()
    }

    companion object {
        private const val TAG = "PlaybackService"
        const val ACTION_BUTTON = "com.yinxia.yinxia.MEDIA_BUTTON"
        const val EXTRA_BUTTON = "button"

        @Volatile private var instance: PlaybackService? = null
        @Volatile private var inForeground = false
        @Volatile private var pending: Pair<Int, Notification>? = null

        /**
         * 播放中：进前台（服务没起就起）。
         * 返回 true 表示本次由前台服务接管了通知展示；返回 false 表示服务已在前台
         * （不应重复调用 startForeground）或后台启动被系统拦截，调用方应通过
         * NotificationManager.notify 直接刷新通知，避免切歌后锁屏卡片停在上一首。
         */
        fun startForeground(context: Context, id: Int, notification: Notification): Boolean {
            pending = id to notification
            val service = instance
            if (service != null) {
                if (inForeground) return false
                return service.enterForeground(id, notification)
            }
            val intent = Intent(context, PlaybackService::class.java)
            return try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                true
            } catch (e: Exception) {
                Log.w(TAG, "start service refused: ${e.message}")
                false
            }
        }

        /** 暂停：退出前台，通知留着（MediaBridge 随后 notify 一份暂停态的）。 */
        fun leaveForeground() {
            val service = instance ?: return
            if (!inForeground) return
            service.stopForeground(STOP_FOREGROUND_DETACH)
            inForeground = false
        }

        /** closed：撤通知、停服务。 */
        fun stop() {
            pending = null
            val service = instance ?: return
            service.stopForeground(STOP_FOREGROUND_REMOVE)
            inForeground = false
            service.stopSelf()
        }
    }
}
