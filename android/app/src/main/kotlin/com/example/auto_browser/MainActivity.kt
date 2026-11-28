package com.example.auto_browser

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val KEEP_ALIVE_CHANNEL = "com.example.auto_browser/background_keep_alive"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, KEEP_ALIVE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startKeepAlive", "updateKeepAlive" -> {
                        val title = call.argument<String>("title") ?: "Auok脚本后台运行中"
                        val text = call.argument<String>("text") ?: "正在保持脚本任务执行，点击返回应用"
                        val serviceIntent = Intent(this, ScriptForegroundService::class.java).apply {
                            putExtra(ScriptForegroundService.EXTRA_TITLE, title)
                            putExtra(ScriptForegroundService.EXTRA_TEXT, text)
                        }
                        try {
                            ContextCompat.startForegroundService(this, serviceIntent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }

                    "stopKeepAlive" -> {
                        try {
                            val stopIntent = Intent(this, ScriptForegroundService::class.java)
                            stopService(stopIntent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }

                    "isIgnoringBatteryOptimizations" -> {
                        result.success(checkIgnoringBatteryOptimizations())
                    }

                    "requestIgnoreBatteryOptimizations" -> {
                        result.success(openIgnoreBatteryOptimizationSettings())
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun checkIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    private fun openIgnoreBatteryOptimizationSettings(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                true
            } catch (_: Throwable) {
                false
            }
        }
    }
}
