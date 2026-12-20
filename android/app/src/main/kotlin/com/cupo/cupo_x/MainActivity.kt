package com.cupo.cupo_x

import android.annotation.SuppressLint
import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.JavascriptInterface
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.LinkedHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    companion object {
        private const val DEVICE_CHANNEL = "com.cupo.x/device"
        private const val PLAYER_CONTROLS_CHANNEL = "com.cupo.x/player_controls"
        private const val UPDATER_CHANNEL = "com.cupo.x/updater"
        private const val JS_RUNTIME_CHANNEL = "com.cupo.x/js_runtime"
    }

    private var jsRuntime: CupoWebViewJsRuntime? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "isAndroidTv") {
                    result.success(detectAndroidTv())
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYER_CONTROLS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "beginSession", "endSession" -> result.success(null)
                    "getBrightness" -> result.success(readScreenBrightness())
                    "setBrightness" -> {
                        val raw = (call.argument<Number>("brightness"))?.toDouble() ?: 0.5
                        val clamped = raw.coerceIn(0.0, 1.0).toFloat()
                        applyScreenBrightness(clamped)
                        result.success(null)
                    }
                    "resetBrightness" -> {
                        applyScreenBrightness(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE)
                        result.success(null)
                    }
                    "getVolume" -> result.success(readMusicVolume())
                    "setVolume" -> {
                        val raw = (call.argument<Number>("volume"))?.toDouble() ?: 0.5
                        applyMusicVolume(raw.coerceIn(0.0, 1.0))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPrimaryAbi" -> {
                        val abi = Build.SUPPORTED_ABIS.firstOrNull() ?: ""
                        result.success(abi)
                    }
                    "canRequestPackageInstalls" -> {
                        val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            packageManager.canRequestPackageInstalls()
                        } else {
                            true
                        }
                        result.success(allowed)
                    }
                    "openUnknownSourcesSettings" -> {
                        openUnknownSourcesSettings()
                        result.success(true)
                    }
                    "installApk" -> {
                        val path = (call.argument<String>("path") ?: "").trim()
                        result.success(installApkFile(path))
                    }
                    "openUrl" -> {
                        val url = (call.argument<String>("url") ?: "").trim()
                        result.success(openExternalUrl(url))
                    }
                    "setKeepScreenOn" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        applyKeepScreenOn(enabled)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }

        val jsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, JS_RUNTIME_CHANNEL)
        jsRuntime?.disposeAll()
        jsRuntime = CupoWebViewJsRuntime(applicationContext, jsChannel).also { runtime ->
            jsChannel.setMethodCallHandler { call, result ->
                runtime.handleMethodCall(call.method, call.arguments, result)
            }
        }
    }

    override fun onDestroy() {
        jsRuntime?.disposeAll()
        jsRuntime = null
        super.onDestroy()
    }

    private fun applyKeepScreenOn(enabled: Boolean) {
        runOnUiThread {
            try {
                if (enabled) {
                    window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            } catch (_: Throwable) {
                // Ignore window flag restrictions on unsupported OEM ROMs.
            }
        }
    }

    private fun openUnknownSourcesSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
        } catch (_: Throwable) {
            // Fallback to general app details if OEM TV lacks unknown-sources intent.
            try {
                val fallback = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallback)
            } catch (_: Throwable) {
                // Ignore if device blocks settings intents.
            }
        }
    }

    private fun installApkFile(path: String): String {
        if (path.isEmpty()) return "invalid_path"
        val apkFile = File(path)
        if (!apkFile.isFile) return "file_not_found"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            openUnknownSourcesSettings()
            return "permission_required"
        }

        return try {
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                apkFile
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            "launched"
        } catch (e: Throwable) {
            "error:${e.message ?: "unknown"}"
        }
    }

    private fun openExternalUrl(url: String): Boolean {
        if (url.isEmpty()) return false
        return try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun readScreenBrightness(): Double {
        try {
            val current = window?.attributes?.screenBrightness ?: -1f
            if (current >= 0f) {
                return current.coerceIn(0f, 1f).toDouble()
            }
            val sysRaw = Settings.System.getInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS,
                128
            )
            val maxResId = resources.getIdentifier(
                "config_screenBrightnessSettingMaximum",
                "integer",
                "android"
            )
            var maxVal = if (maxResId != 0) {
                try {
                    resources.getInteger(maxResId)
                } catch (_: Throwable) {
                    255
                }
            } else {
                255
            }
            if (maxVal <= 0) maxVal = 255
            if (sysRaw > maxVal) {
                maxVal = if (sysRaw <= 2047) 2047 else 4095
            }
            return (sysRaw.toDouble() / maxVal.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            return 0.5
        }
    }

    private fun applyScreenBrightness(value: Float) {
        runOnUiThread {
            try {
                val win = window ?: return@runOnUiThread
                val attrs = win.attributes
                attrs.screenBrightness = value
                win.attributes = attrs
            } catch (_: Throwable) {
                // Ignore window attribute errors on unsupported ROMs.
            }
        }
    }

    private fun readMusicVolume(): Double {
        return try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return 0.5
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return 0.5
            val curVol = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
            (curVol.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            0.5
        }
    }

    private fun applyMusicVolume(normalized: Double) {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return
            val target = (normalized * maxVol).roundToInt().coerceIn(0, maxVol)
            audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
        } catch (_: Throwable) {
            // Ignore audio manager restrictions.
        }
    }

    private fun detectAndroidTv(): Boolean {
        val uiModeManager = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
        if (uiModeManager?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION) {
            return true
        }
        val pm = packageManager
        if (pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK)) {
            return true
        }
        // Many Chinese Android 9 TVs / set-top boxes omit FEATURE_LEANBACK but
        // report no touchscreen hardware.
        if (!pm.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN)) {
            return true
        }
        return false
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        disableDefaultFocusHighlights(window?.decorView)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            disableDefaultFocusHighlights(window?.decorView)
        }
    }

    private fun disableDefaultFocusHighlights(view: View?) {
        if (view == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        view.defaultFocusHighlightEnabled = false
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                disableDefaultFocusHighlights(view.getChildAt(i))
            }
        }
    }
}

/**
 * Offscreen Android WebView JS runtime for CatVodOpen / TVBox `.js` spiders.
 * Zero `.so` footprint and 100% compatible with 32-bit `armeabi-v7a` Android TVs.
 */
private class CupoWebViewJsRuntime(
    private val appContext: Context,
    private val channel: MethodChannel,
) {
    private data class PendingEval(
        val contextId: String,
        val result: MethodChannel.Result,
        val timeoutRunnable: Runnable,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val webViews = LinkedHashMap<String, WebView>()
    private val pendingInits = HashMap<String, MethodChannel.Result>()
    private val pendingInitTimeouts = HashMap<String, Runnable>()
    private val pendingCalls = HashMap<String, PendingEval>()
    private val callSeq = AtomicLong(1L)
    private val maxContexts = 10
    private val createTimeoutMs = 8000L

    private inner class JsBridge(private val contextId: String) {
        @JavascriptInterface
        fun onHostReq(reqId: String, url: String, optionsJson: String) {
            mainHandler.post {
                channel.invokeMethod(
                    "hostReq",
                    mapOf("url" to url, "optionsJson" to optionsJson),
                    object : MethodChannel.Result {
                        override fun success(res: Any?) {
                            val respStr = (res as? String)
                                ?: "{\"code\":0,\"content\":\"\",\"headers\":{}}"
                            val wv = webViews[contextId] ?: return
                            val js = "window.__cupoResolveReq(${JSONObject.quote(reqId)}, ${JSONObject.quote(respStr)});"
                            wv.evaluateJavascript(js, null)
                        }

                        override fun error(code: String, msg: String?, details: Any?) {
                            val wv = webViews[contextId] ?: return
                            val fallback = "{\"code\":0,\"content\":\"\",\"headers\":{}}"
                            val js = "window.__cupoResolveReq(${JSONObject.quote(reqId)}, ${JSONObject.quote(fallback)});"
                            wv.evaluateJavascript(js, null)
                        }

                        override fun notImplemented() {
                            error("NOT_IMPL", null, null)
                        }
                    },
                )
            }
        }

        @JavascriptInterface
        fun onFinish(callId: String, payloadJson: String) {
            mainHandler.post {
                val entry = pendingCalls.remove(callId) ?: return@post
                mainHandler.removeCallbacks(entry.timeoutRunnable)
                entry.result.success(payloadJson)
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    fun handleMethodCall(method: String, rawArgs: Any?, result: MethodChannel.Result) {
        val args = rawArgs as? Map<*, *>
        when (method) {
            "isAvailable" -> result.success(true)

            "createContext" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                val prelude = (args?.get("prelude") as? String).orEmpty()
                val initialLocalJson = (args?.get("initialLocalJson") as? String) ?: "{}"
                if (contextId.isEmpty()) {
                    result.error("INVALID_ARGS", "contextId required", null)
                    return
                }
                mainHandler.post {
                    try {
                        evictIfNeeded(contextId)
                        val wv = WebView(appContext)
                        wv.settings.javaScriptEnabled = true
                        wv.settings.domStorageEnabled = true
                        wv.settings.allowFileAccess = false
                        wv.settings.allowContentAccess = false
                        wv.settings.blockNetworkLoads = true
                        wv.addJavascriptInterface(JsBridge(contextId), "CupoBridge")

                        pendingInits[contextId] = result
                        val timeoutTask = Runnable {
                            val cb = pendingInits.remove(contextId) ?: return@Runnable
                            pendingInitTimeouts.remove(contextId)
                            webViews.remove(contextId)?.let { destroyWebView(it) }
                            cb.error("NO_CONTEXT", "WebView createContext timed out: $contextId", null)
                        }
                        pendingInitTimeouts[contextId] = timeoutTask
                        mainHandler.postDelayed(timeoutTask, createTimeoutMs)

                        wv.webViewClient = object : WebViewClient() {
                            override fun onPageFinished(view: WebView?, url: String?) {
                                val cb = pendingInits.remove(contextId) ?: return
                                pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
                                if (webViews[contextId] !== wv) {
                                    cb.error("NO_CONTEXT", "WebView context replaced before ready: $contextId", null)
                                    return
                                }
                                val bootstrap = """
                                    if (typeof globalThis === 'undefined') { window.globalThis = window; }
                                    window.__cupoNativeReq = function(reqId, url, optsJson) {
                                      CupoBridge.onHostReq(String(reqId), String(url), String(optsJson || '{}'));
                                    };
                                    window.__cupoFinish = function(callId, payload) {
                                      CupoBridge.onFinish(String(callId), String(payload));
                                    };
                                    try { window.__cupoLocal = JSON.parse(${JSONObject.quote(initialLocalJson)}); }
                                    catch (_) { window.__cupoLocal = {}; }
                                """.trimIndent() + "\n" + prelude
                                wv.evaluateJavascript(bootstrap) {
                                    cb.success(true)
                                }
                            }
                        }
                        webViews[contextId] = wv
                        wv.loadDataWithBaseURL(
                            "https://cupo.local/",
                            "<!DOCTYPE html><html><head><meta charset='utf-8'></head><body></body></html>",
                            "text/html",
                            "utf-8",
                            null,
                        )
                    } catch (e: Throwable) {
                        pendingInits.remove(contextId)
                        pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
                        webViews.remove(contextId)?.let { destroyWebView(it) }
                        result.error("WEBVIEW_INIT_FAILED", e.message, null)
                    }
                }
            }

            "evalAsync" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                val script = (args?.get("script") as? String).orEmpty()
                val timeoutMs = ((args?.get("timeoutMs") as? Number)?.toLong() ?: 25000L)
                    .coerceAtLeast(1000L)
                mainHandler.post {
                    val wv = webViews[contextId]
                    if (wv == null) {
                        result.error("NO_CONTEXT", "WebView context not found: $contextId", null)
                        return@post
                    }
                    val callId = "c_${callSeq.getAndIncrement()}"
                    val timeoutTask = Runnable {
                        val entry = pendingCalls.remove(callId) ?: return@Runnable
                        entry.result.success("{\"ok\":false,\"error\":\"JS execution timed out\"}")
                    }
                    pendingCalls[callId] = PendingEval(contextId, result, timeoutTask)
                    mainHandler.postDelayed(timeoutTask, timeoutMs)

                    val runner = """
                        (function() {
                          var __cid = ${JSONObject.quote(callId)};
                          var __src = ${JSONObject.quote(script)};
                          try {
                            var __fn = new Function(__src);
                            window.__cupoRunAsync(__cid, async function() {
                              return await __fn();
                            });
                          } catch (e) {
                            window.__cupoFinish(__cid, JSON.stringify({
                              ok: false,
                              error: e && e.stack ? String(e.stack) : String(e)
                            }));
                          }
                        })();
                    """.trimIndent()
                    wv.evaluateJavascript(runner, null)
                }
            }

            "disposeContext" -> {
                val contextId = (args?.get("contextId") as? String).orEmpty()
                mainHandler.post {
                    destroyContext(contextId, "WebView context disposed: $contextId")
                    result.success(null)
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun isContextBusy(contextId: String): Boolean {
        if (pendingInits.containsKey(contextId)) return true
        return pendingCalls.values.any { it.contextId == contextId }
    }

    private fun evictIfNeeded(incomingId: String) {
        if (webViews.containsKey(incomingId) || pendingInits.containsKey(incomingId)) {
            destroyContext(incomingId, "WebView context replaced: $incomingId")
        }
        while (webViews.size >= maxContexts) {
            val evictKey = webViews.keys.firstOrNull { !isContextBusy(it) } ?: break
            destroyContext(evictKey, "WebView context evicted (LRU): $evictKey")
        }
    }

    private fun destroyContext(contextId: String, reason: String) {
        pendingInitTimeouts.remove(contextId)?.let { mainHandler.removeCallbacks(it) }
        pendingInits.remove(contextId)?.error("NO_CONTEXT", reason, null)

        val toFail = pendingCalls.entries.filter { it.value.contextId == contextId }.map { it.key }
        for (callId in toFail) {
            val entry = pendingCalls.remove(callId) ?: continue
            mainHandler.removeCallbacks(entry.timeoutRunnable)
            entry.result.error("NO_CONTEXT", reason, null)
        }

        webViews.remove(contextId)?.let { destroyWebView(it) }
    }

    private fun destroyWebView(wv: WebView) {
        try {
            wv.stopLoading()
            wv.removeJavascriptInterface("CupoBridge")
            wv.destroy()
        } catch (_: Throwable) {
        }
    }

    fun disposeAll() {
        mainHandler.post {
            val allIds = (webViews.keys + pendingInits.keys + pendingCalls.values.map { it.contextId }).toSet()
            for (id in allIds) {
                destroyContext(id, "WebView runtime disposed")
            }
        }
    }
}
