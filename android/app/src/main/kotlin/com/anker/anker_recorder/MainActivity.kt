package com.anker.anker_recorder

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.anker.anker_recorder/background_sync",
        ).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "start" -> {
                        RecordingSyncService.start(applicationContext)
                        result.success(null)
                    }
                    "stop" -> {
                        RecordingSyncService.stop(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error(
                    "background_sync_error",
                    error.message ?: "Background sync service failed",
                    null,
                )
            }
        }

        val playbackChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.capyvibe.soundcore/background_playback",
        )
        BackgroundPlaybackService.commandListener = { method, args ->
            mainHandler.post {
                playbackChannel.invokeMethod(method, args)
            }
        }
        playbackChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "updateState" -> {
                        val title = call.argument<String>("title") ?: "安克录音豆"
                        val artist = call.argument<String>("artist") ?: "安克录音豆"
                        val durationMs = (call.argument<Number>("durationMs") ?: 0).toLong()
                        val positionMs = (call.argument<Number>("positionMs") ?: 0).toLong()
                        val playing = call.argument<Boolean>("playing") ?: false
                        val speed = (call.argument<Number>("speed") ?: 1.0).toFloat()
                        BackgroundPlaybackService.update(
                            context = applicationContext,
                            title = title,
                            artist = artist,
                            durationMs = durationMs,
                            positionMs = positionMs,
                            playing = playing,
                            speed = speed,
                        )
                        result.success(null)
                    }
                    "clear" -> {
                        BackgroundPlaybackService.stop(applicationContext)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error(
                    "background_playback_error",
                    error.message ?: "Background playback service failed",
                    null,
                )
            }
        }
    }

    override fun onDestroy() {
        BackgroundPlaybackService.commandListener = null
        super.onDestroy()
    }
}
