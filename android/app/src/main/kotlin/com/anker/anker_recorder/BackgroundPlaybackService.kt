package com.anker.anker_recorder

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.IBinder

class BackgroundPlaybackService : Service() {
    private var mediaSession: MediaSession? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createNotificationChannel()
        mediaSession = MediaSession(this, "SoundcoreBackgroundPlayback").apply {
            setCallback(
                object : MediaSession.Callback() {
                    override fun onPlay() {
                        commandListener?.invoke("play", null)
                    }

                    override fun onPause() {
                        commandListener?.invoke("pause", null)
                    }

                    override fun onStop() {
                        commandListener?.invoke("stop", null)
                    }

                    override fun onRewind() {
                        commandListener?.invoke("seekBy", mapOf("deltaMs" to -5000))
                    }

                    override fun onFastForward() {
                        commandListener?.invoke("seekBy", mapOf("deltaMs" to 5000))
                    }

                    override fun onSeekTo(pos: Long) {
                        commandListener?.invoke("seekTo", mapOf("positionMs" to pos.coerceAtLeast(0L).toInt()))
                    }
                },
            )
            isActive = true
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_TOGGLE -> {
                commandListener?.invoke("togglePlayPause", null)
                return START_NOT_STICKY
            }
            ACTION_REWIND -> {
                commandListener?.invoke("seekBy", mapOf("deltaMs" to -5000))
                return START_NOT_STICKY
            }
            ACTION_FORWARD -> {
                commandListener?.invoke("seekBy", mapOf("deltaMs" to 5000))
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                commandListener?.invoke("stop", null)
                stopSelf()
                return START_NOT_STICKY
            }
        }

        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "安克录音豆"
        val artist = intent?.getStringExtra(EXTRA_ARTIST) ?: "安克录音豆"
        val durationMs = intent?.getLongExtra(EXTRA_DURATION_MS, 0L) ?: 0L
        val positionMs = intent?.getLongExtra(EXTRA_POSITION_MS, 0L) ?: 0L
        val playing = intent?.getBooleanExtra(EXTRA_PLAYING, false) ?: false
        val speed = intent?.getFloatExtra(EXTRA_SPEED, 1.0f) ?: 1.0f

        updateSession(title, artist, durationMs, positionMs, playing, speed)
        val notification = buildNotification(title, artist, playing)
        if (playing) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_DETACH)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(false)
            }
            val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            manager.notify(NOTIFICATION_ID, notification)
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        isRunning = false
        mediaSession?.isActive = false
        mediaSession?.release()
        mediaSession = null
        super.onDestroy()
    }

    private fun updateSession(
        title: String,
        artist: String,
        durationMs: Long,
        positionMs: Long,
        playing: Boolean,
        speed: Float,
    ) {
        val session = mediaSession ?: return
        val metadata = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .apply {
                if (durationMs > 0L) {
                    putLong(MediaMetadata.METADATA_KEY_DURATION, durationMs)
                }
            }
            .build()
        session.setMetadata(metadata)

        val actions = PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_STOP or
            PlaybackState.ACTION_REWIND or
            PlaybackState.ACTION_FAST_FORWARD or
            if (durationMs > 0L) PlaybackState.ACTION_SEEK_TO else 0L
        val state = PlaybackState.Builder()
            .setActions(actions)
            .setState(
                if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED,
                positionMs.coerceAtLeast(0L),
                if (playing) speed else 0f,
            )
            .build()
        session.setPlaybackState(state)
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            "录音播放",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "支持在后台和锁屏播放录音"
            setSound(null, null)
        }
        manager.createNotificationChannel(channel)
    }

    private fun actionIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(this, BackgroundPlaybackService::class.java).apply {
            this.action = action
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
        return PendingIntent.getService(this, requestCode, intent, flags)
    }

    private fun buildNotification(
        title: String,
        artist: String,
        playing: Boolean,
    ): Notification {
        val openApp = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_IMMUTABLE
            } else {
                0
            }
        val contentIntent = PendingIntent.getActivity(this, 10, openApp, pendingFlags)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val mediaStyle = Notification.MediaStyle()
            .setShowActionsInCompactView(0, 1, 2)
        mediaSession?.sessionToken?.let { mediaStyle.setMediaSession(it) }

        val playPauseIcon = if (playing) {
            android.R.drawable.ic_media_pause
        } else {
            android.R.drawable.ic_media_play
        }
        val playPauseTitle = if (playing) "暂停" else "播放"

        return builder
            .setSmallIcon(R.drawable.ic_sync_notification)
            .setContentTitle(title)
            .setContentText(artist)
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setContentIntent(contentIntent)
            .setOngoing(playing)
            .setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_rew,
                    "后退 5 秒",
                    actionIntent(ACTION_REWIND, 11),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    playPauseIcon,
                    playPauseTitle,
                    actionIntent(ACTION_TOGGLE, 12),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_ff,
                    "前进 5 秒",
                    actionIntent(ACTION_FORWARD, 13),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "停止",
                    actionIntent(ACTION_STOP, 14),
                ).build(),
            )
            .setStyle(mediaStyle)
            .build()
    }

    companion object {
        private const val CHANNEL_ID = "recording_playback"
        private const val NOTIFICATION_ID = 3201

        private const val ACTION_TOGGLE = "com.anker.anker_recorder.playback.TOGGLE"
        private const val ACTION_REWIND = "com.anker.anker_recorder.playback.REWIND"
        private const val ACTION_FORWARD = "com.anker.anker_recorder.playback.FORWARD"
        private const val ACTION_STOP = "com.anker.anker_recorder.playback.STOP"

        private const val EXTRA_TITLE = "title"
        private const val EXTRA_ARTIST = "artist"
        private const val EXTRA_DURATION_MS = "durationMs"
        private const val EXTRA_POSITION_MS = "positionMs"
        private const val EXTRA_PLAYING = "playing"
        private const val EXTRA_SPEED = "speed"

        @Volatile
        private var isRunning = false

        @Volatile
        var commandListener: ((String, Map<String, Any>?) -> Unit)? = null

        fun update(
            context: Context,
            title: String,
            artist: String,
            durationMs: Long,
            positionMs: Long,
            playing: Boolean,
            speed: Float,
        ) {
            // Never start a foreground service while paused/stopped (avoids
            // Android 12+ ForegroundServiceStartNotAllowedException).
            if (!playing && !isRunning) return

            val intent = Intent(context, BackgroundPlaybackService::class.java).apply {
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_ARTIST, artist)
                putExtra(EXTRA_DURATION_MS, durationMs)
                putExtra(EXTRA_POSITION_MS, positionMs)
                putExtra(EXTRA_PLAYING, playing)
                putExtra(EXTRA_SPEED, speed)
            }
            if (!isRunning && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            if (!isRunning) return
            context.stopService(Intent(context, BackgroundPlaybackService::class.java))
        }
    }
}
