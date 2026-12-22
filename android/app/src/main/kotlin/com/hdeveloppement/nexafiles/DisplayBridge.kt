package com.hdeveloppement.nexafiles

import android.app.Activity
import android.content.Context
import android.media.AudioManager
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Screen and sound controls for the video player ("nexa_file/display"):
 * keep the screen on while playing, this window's brightness (never the
 * system setting) and the media volume, for the swipe gestures.
 */
class DisplayBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "nexa_file/display")
    private val audio = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "keepScreenOn" -> {
                        if (call.arguments == true) activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        else activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(null)
                    }
                    // -1: follows the system brightness.
                    "brightness" -> result.success(activity.window.attributes.screenBrightness.toDouble())
                    "setBrightness" -> {
                        val value = (call.arguments as Number).toFloat()
                        val attributes = activity.window.attributes
                        attributes.screenBrightness = if (value < 0f) WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE else value.coerceIn(0.01f, 1f)
                        activity.window.attributes = attributes
                        result.success(null)
                    }
                    "volume" -> result.success(mapOf(
                        "current" to audio.getStreamVolume(AudioManager.STREAM_MUSIC),
                        "max" to audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC),
                    ))
                    "setVolume" -> {
                        val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
                        audio.setStreamVolume(AudioManager.STREAM_MUSIC, (call.arguments as Number).toInt().coerceIn(0, max), 0)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("DISPLAY", e.message, null)
            }
        }
    }
}
