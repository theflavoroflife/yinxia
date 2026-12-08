package com.yinxia.yinxia

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.net.Uri
import android.media.session.PlaybackState
import android.os.Build
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * design.md §18.7：Android 的系统媒体控制——通知栏 / 锁屏的播放卡片、
 * 耳机线控 / 蓝牙按键、后台不被杀。
 *
 * 和 Windows 的 SMTC 共用 channel `yinxia/desktop` 里的媒体那一半（协议见
 * lib/platform/desktop_host.dart）：
 *  · Dart → 原生  media {status, title, artist, album, coverPath, canPrevious,
 *                        canNext, positionMs, durationMs, rate}
 *  · 原生 → Dart  mediaButton play/pause/stop/next/previous；mediaSeek ms
 * 托盘那几个方法这里一律 notImplemented（Dart 侧本来也不会发）。
 *
 * 播放本身在 media_kit（libmpv）里，这一层只管「系统看到的样子」：
 *  · MediaSession：锁屏 / 通知卡片的元数据和按钮，耳机按键也经它进来；
 *  · PlaybackService（前台服务）：播放中把进程钉在前台，切到后台不被杀；
 *    暂停时退出前台但通知留着，点 ▶ 还能接着播；closed 才撤通知、停服务；
 *  · 音频焦点：别的 App 开始放声音（来电、视频）就暂停，临时失去焦点的
 *    （导航播报）回来后自动接着播；拔耳机（BECOMING_NOISY）暂停。
 * 首次真正开始播放之前不发通知——启动时恢复的上次会话是 paused，那时候
 * 冒一条通知出来只会让人困惑。
 */
class MediaBridge(private val activity: Activity, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL)
    private val session = MediaSession(activity, "Yinxia")
    private val audio = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val notifications =
        activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    private var status = "closed"
    private var notificationShown = false
    private var coverPathLoaded: String? = null
    private var cover: Bitmap? = null

    /** 临时失去焦点时正在播：焦点回来要接着播。 */
    private var resumeOnFocusGain = false
    private var focusRequest: AudioFocusRequest? = null
    private var noisyRegistered = false

    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) send("pause")
        }
    }

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS -> {
                resumeOnFocusGain = false
                send("pause")
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                resumeOnFocusGain = status == "playing"
                send("pause")
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                if (resumeOnFocusGain) send("play")
                resumeOnFocusGain = false
            }
            // LOSS_TRANSIENT_CAN_DUCK：8.0 起系统自己压低音量，不用管。
        }
    }

    init {
        channel.setMethodCallHandler(this)
        current = this
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() = send("play")
            override fun onPause() = send("pause")
            override fun onStop() = send("stop")
            override fun onSkipToNext() = send("next")
            override fun onSkipToPrevious() = send("previous")
            override fun onSeekTo(pos: Long) {
                channel.invokeMethod("mediaSeek", pos.toInt())
            }
        })
        // 点通知卡片回到 App。
        session.setSessionActivity(contentIntent())
        ensureNotificationChannel()
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        apply(mapOf("status" to "closed"))
        session.release()
        if (current === this) current = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "media" -> {
                @Suppress("UNCHECKED_CAST")
                apply(call.arguments as? Map<String, Any?> ?: emptyMap())
                result.success(null)
            }
            // 首页按返回：退到后台而不是销毁 Activity（引擎跟着 Activity，
            // 销毁就停播）。预测性返回下 popSystemNavigator 不会被调，只能
            // 由 Dart 侧 PopScope 拦下后显式要求。
            "moveTaskToBack" -> {
                activity.moveTaskToBack(true)
                result.success(null)
            }
            // 在浏览器里打开一个已知的页面（design.md §19.5.3 落地注：百度网盘的设备码
            // 授权页；§7.2「发现」页的「查看来源」：Jamendo / Internet Archive 的曲目页）。
            // 只放行已知的地址前缀，别把这个通道变成「打开任意网址」；没有浏览器能接时
            // 回 false，Dart 侧提示手动打开。
            "openUrl" -> {
                val url = (call.arguments as? Map<String, Any?>)?.get("url") as? String
                val allowed = url != null && ALLOWED_URL_PREFIXES.any { url.startsWith(it) } &&
                    !url.contains('\n') && !url.contains('\r')
                if (!allowed) {
                    result.error("invalid_url", null, null)
                } else {
                    try {
                        activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                        result.success(true)
                    } catch (e: ActivityNotFoundException) {
                        result.success(false)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun send(button: String) {
        channel.invokeMethod("mediaButton", button)
    }

    private fun apply(state: Map<String, Any?>) {
        val newStatus = state["status"] as? String ?: "closed"
        status = newStatus
        if (newStatus == "closed") {
            session.isActive = false
            abandonFocus()
            setNoisyReceiver(false)
            PlaybackService.stop()
            notifications.cancel(NOTIFICATION_ID)
            notificationShown = false
            return
        }

        val title = state["title"] as? String ?: ""
        val artist = state["artist"] as? String ?: ""
        val album = state["album"] as? String ?: ""
        val duration = (state["durationMs"] as? Number)?.toLong() ?: 0L
        val position = (state["positionMs"] as? Number)?.toLong() ?: 0L
        val rate = (state["rate"] as? Number)?.toFloat() ?: 1f
        val canPrevious = state["canPrevious"] as? Boolean ?: false
        val canNext = state["canNext"] as? Boolean ?: false
        val playing = newStatus == "playing"

        loadCover(state["coverPath"] as? String ?: "")
        val meta = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, album)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, duration)
        cover?.let { meta.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, it) }
        session.setMetadata(meta.build())

        var actions = PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_STOP or
            PlaybackState.ACTION_SEEK_TO
        if (canPrevious) actions = actions or PlaybackState.ACTION_SKIP_TO_PREVIOUS
        if (canNext) actions = actions or PlaybackState.ACTION_SKIP_TO_NEXT
        val playbackState = when (newStatus) {
            "playing" -> PlaybackState.STATE_PLAYING
            "paused" -> PlaybackState.STATE_PAUSED
            else -> PlaybackState.STATE_STOPPED
        }
        session.setPlaybackState(
            PlaybackState.Builder()
                .setActions(actions)
                // 系统按「速度 × elapsedRealtime」自己外推进度条，我们隔几秒校一次；
                // 倍速时给真实速度，否则进度条和声音走得不一样快。
                .setState(playbackState, position, if (playing) rate else 0f,
                    SystemClock.elapsedRealtime())
                .build()
        )
        session.isActive = true

        if (playing) {
            requestFocus()
            setNoisyReceiver(true)
        } else {
            setNoisyReceiver(false)
            // 暂停时焦点留着（别人抢走会通知我们）；closed 才还。
        }

        if (!playing && !notificationShown) return // 还没真正播过，不冒通知。
        val notification = buildNotification(title, artist, playing, canPrevious, canNext)
        notificationShown = true
        if (playing) {
            PlaybackService.startForeground(activity, NOTIFICATION_ID, notification)
        } else {
            PlaybackService.leaveForeground()
            notifications.notify(NOTIFICATION_ID, notification)
        }
    }

    private fun loadCover(path: String) {
        if (path == coverPathLoaded) return
        coverPathLoaded = path
        cover = if (path.isEmpty()) null else try {
            BitmapFactory.decodeFile(path)
        } catch (_: Exception) {
            null
        }
    }

    private fun contentIntent(): PendingIntent {
        val intent = Intent(activity, activity.javaClass)
            .setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        return PendingIntent.getActivity(
            activity, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun actionIntent(button: String): PendingIntent {
        val intent = Intent(activity, PlaybackService::class.java)
            .setAction(PlaybackService.ACTION_BUTTON)
            .putExtra(PlaybackService.EXTRA_BUTTON, button)
        return PendingIntent.getService(
            activity, button.hashCode(), intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun buildNotification(
        title: String,
        artist: String,
        playing: Boolean,
        canPrevious: Boolean,
        canNext: Boolean,
    ): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(activity, NOTIFICATION_CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(activity)
        }
        // 13+ 的媒体卡片按钮取自 MediaSession 的 PlaybackState，这几个 action
        // 是给 12 及以下的通知栏用的。
        val actions = mutableListOf<Notification.Action>()
        if (canPrevious) actions += action(android.R.drawable.ic_media_previous, "上一首", "previous")
        actions += if (playing) {
            action(android.R.drawable.ic_media_pause, "暂停", "pause")
        } else {
            action(android.R.drawable.ic_media_play, "播放", "play")
        }
        if (canNext) actions += action(android.R.drawable.ic_media_next, "下一首", "next")
        actions.forEach { builder.addAction(it) }
        val compact = IntArray(actions.size) { it }
        return builder
            .setSmallIcon(R.drawable.ic_stat_yinxia)
            .setContentTitle(title)
            .setContentText(artist)
            .setLargeIcon(cover)
            .setContentIntent(contentIntent())
            .setDeleteIntent(actionIntent("stop"))
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(playing)
            .setShowWhen(false)
            .setStyle(
                Notification.MediaStyle()
                    .setMediaSession(session.sessionToken)
                    .setShowActionsInCompactView(*compact)
            )
            .build()
    }

    private fun action(icon: Int, label: String, button: String): Notification.Action =
        Notification.Action.Builder(
            android.graphics.drawable.Icon.createWithResource(activity, icon),
            label,
            actionIntent(button),
        ).build()

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val ch = NotificationChannel(
            NOTIFICATION_CHANNEL, "播放控制", NotificationManager.IMPORTANCE_LOW
        )
        ch.description = "正在播放的歌曲和播放按钮"
        ch.setShowBadge(false)
        notifications.createNotificationChannel(ch)
    }

    private fun requestFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (focusRequest != null) return
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build()
                )
                .setOnAudioFocusChangeListener(focusListener)
                .build()
            focusRequest = req
            audio.requestAudioFocus(req)
        } else {
            @Suppress("DEPRECATION")
            audio.requestAudioFocus(
                focusListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN
            )
        }
    }

    private fun abandonFocus() {
        resumeOnFocusGain = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { audio.abandonAudioFocusRequest(it) }
            focusRequest = null
        } else {
            @Suppress("DEPRECATION")
            audio.abandonAudioFocus(focusListener)
        }
    }

    private fun setNoisyReceiver(on: Boolean) {
        if (on == noisyRegistered) return
        noisyRegistered = on
        if (on) {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activity.registerReceiver(noisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                activity.registerReceiver(noisyReceiver, filter)
            }
        } else {
            activity.unregisterReceiver(noisyReceiver)
        }
    }

    /** 通知栏按钮（12 及以下）经 PlaybackService 转进来。 */
    fun onNotificationButton(button: String) = send(button)

    companion object {
        const val CHANNEL = "yinxia/desktop"
        const val NOTIFICATION_CHANNEL = "playback"
        const val NOTIFICATION_ID = 0x5960

        /** openUrl 只放行这几个前缀（和 Windows 侧 desktop_host.cpp 保持一致）。 */
        const val GOOGLE_AUTH_PREFIX = "https://accounts.google.com/o/oauth2/v2/auth?"
        const val BAIDU_DEVICE_PAGE = "https://openapi.baidu.com/device"
        /** 发现页「查看来源」：Jamendo 的曲目页（接口给的 shareurl）、Internet Archive 的条目页。 */
        const val JAMENDO_PAGE_PREFIX = "https://www.jamendo.com/"
        const val ARCHIVE_PAGE_PREFIX = "https://archive.org/"
        val ALLOWED_URL_PREFIXES = listOf(
            GOOGLE_AUTH_PREFIX, BAIDU_DEVICE_PAGE, JAMENDO_PAGE_PREFIX, ARCHIVE_PAGE_PREFIX)

        /** 当前活着的那一个（PlaybackService 转发通知栏按钮用）。 */
        @Volatile
        var current: MediaBridge? = null
    }
}
