package dev.flstudy

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.webkit.JavascriptInterface
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File

/**
 * 离屏 Android WebView Mermaid 离线渲染桥接。
 * 复用应用内置 assets/mermaid/render.html 与 mermaid.min.js，彻底禁止联网请求。
 */
internal class MermaidBridge(private val context: Context) {
    private data class RenderRequest(
        val id: String,
        val source: String,
        val dark: Boolean,
        val hostDir: String,
        val result: MethodChannel.Result,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var loadedHostDir: String? = null
    private var pageReady = false
    private var pendingReadyRequest: RenderRequest? = null
    private var activeRequest: RenderRequest? = null
    private var activeTimeout: Runnable? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "checkStatus" -> {
                mainHandler.post {
                    result.success(queryWebViewStatus())
                }
            }
            "render" -> {
                val id = call.argument<String>("id")
                val source = call.argument<String>("source")
                val dark = call.argument<Boolean>("dark") ?: false
                val hostDir = call.argument<String>("hostDir")
                if (id.isNullOrBlank() || source == null || hostDir.isNullOrBlank()) {
                    result.success(mapOf("error" to "Mermaid 渲染参数缺失"))
                    return
                }
                val req = RenderRequest(id, source, dark, hostDir, result)
                mainHandler.post { enqueueRender(req) }
            }
            "dispose" -> {
                mainHandler.post {
                    dispose()
                    result.success(null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun queryWebViewStatus(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val pkg = runCatching { WebView.getCurrentWebViewPackage() }.getOrNull()
            val ver = pkg?.versionName
            if (!ver.isNullOrBlank()) {
                return "Android WebView $ver"
            }
        }
        return "Android WebView（系统内置）"
    }

    private fun enqueueRender(req: RenderRequest) {
        val htmlFile = File(req.hostDir, "render.html")
        if (!htmlFile.isFile) {
            req.result.success(mapOf("error" to "缺少离线 Mermaid 渲染资源"))
            return
        }

        if (activeRequest != null || pendingReadyRequest != null) {
            req.result.success(mapOf("error" to "Mermaid 渲染队列繁忙"))
            return
        }

        val wv = ensureWebView(req.hostDir)
        if (wv == null) {
            req.result.success(mapOf("error" to "Android WebView 不可用"))
            return
        }

        if (pageReady && loadedHostDir == req.hostDir) {
            dispatchRender(wv, req)
        } else {
            pendingReadyRequest = req
            scheduleTimeout(req, 14_000L, "Mermaid 渲染引擎初始化超时")
            if (loadedHostDir != req.hostDir) {
                pageReady = false
                loadedHostDir = req.hostDir
                wv.loadUrl(htmlFile.toURI().toString())
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    private fun ensureWebView(hostDir: String): WebView? {
        webView?.let { return it }
        return runCatching {
            val wv = WebView(context.applicationContext)
            wv.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                allowFileAccess = true
                @Suppress("DEPRECATION")
                allowFileAccessFromFileURLs = true
                @Suppress("DEPRECATION")
                allowUniversalAccessFromFileURLs = false
                blockNetworkLoads = true
                cacheMode = WebSettings.LOAD_NO_CACHE
            }
            val wSpec = View.MeasureSpec.makeMeasureSpec(1280, View.MeasureSpec.EXACTLY)
            val hSpec = View.MeasureSpec.makeMeasureSpec(900, View.MeasureSpec.EXACTLY)
            wv.measure(wSpec, hSpec)
            wv.layout(0, 0, 1280, 900)
            wv.addJavascriptInterface(JsCallback(), "MermaidBridge")
            wv.webViewClient = object : WebViewClient() {
                override fun onReceivedError(
                    view: WebView?,
                    request: WebResourceRequest?,
                    error: WebResourceError?,
                ) {
                    if (request?.isForMainFrame == true) {
                        val pending = pendingReadyRequest
                        if (pending != null) {
                            clearPendingAndTimeout()
                            pending.result.success(
                                mapOf("error" to "离线 Mermaid 页面加载失败"),
                            )
                        }
                    }
                }
            }
            webView = wv
            loadedHostDir = null
            pageReady = false
            wv
        }.getOrNull()
    }

    private fun dispatchRender(wv: WebView, req: RenderRequest) {
        activeRequest = req
        scheduleTimeout(req, 12_000L, "Mermaid 渲染超时（12 秒）")
        val payload = JSONObject().apply {
            put("type", "render")
            put("id", req.id)
            put("source", req.source)
            put("dark", req.dark)
        }
        val script = "window.__renderMermaid(${JSONObject.quote(payload.toString())});"
        wv.evaluateJavascript(script, null)
    }

    private fun scheduleTimeout(req: RenderRequest, delayMs: Long, message: String) {
        activeTimeout?.let { mainHandler.removeCallbacks(it) }
        val task = Runnable {
            if (activeRequest?.id == req.id) {
                activeRequest = null
                activeTimeout = null
                req.result.success(mapOf("error" to message))
            } else if (pendingReadyRequest?.id == req.id) {
                pendingReadyRequest = null
                activeTimeout = null
                req.result.success(mapOf("error" to message))
            }
        }
        activeTimeout = task
        mainHandler.postDelayed(task, delayMs)
    }

    private fun clearPendingAndTimeout() {
        activeTimeout?.let { mainHandler.removeCallbacks(it) }
        activeTimeout = null
        pendingReadyRequest = null
    }

    private inner class JsCallback {
        @JavascriptInterface
        fun postMessage(raw: String) {
            mainHandler.post { handleJsMessage(raw) }
        }
    }

    private fun handleJsMessage(raw: String) {
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        if (obj.optString("type") == "ready") {
            pageReady = true
            val pending = pendingReadyRequest
            val wv = webView
            if (pending != null && wv != null) {
                clearPendingAndTimeout()
                dispatchRender(wv, pending)
            }
            return
        }

        val current = activeRequest ?: return
        val id = obj.optString("id")
        if (id != current.id) return

        activeTimeout?.let { mainHandler.removeCallbacks(it) }
        activeTimeout = null
        activeRequest = null

        val out = HashMap<String, Any>()
        if (obj.has("error") && !obj.isNull("error")) {
            out["error"] = obj.optString("error")
        } else if (obj.has("png") && !obj.isNull("png")) {
            out["png"] = obj.optString("png")
        } else if (obj.has("svg") && !obj.isNull("svg")) {
            out["svg"] = obj.optString("svg")
        } else {
            out["error"] = "Mermaid 未返回图像数据"
        }
        current.result.success(out)
    }

    fun dispose() {
        activeTimeout?.let { mainHandler.removeCallbacks(it) }
        activeTimeout = null
        pendingReadyRequest?.result?.success(mapOf("error" to "Mermaid 渲染引擎已释放"))
        pendingReadyRequest = null
        activeRequest?.result?.success(mapOf("error" to "Mermaid 渲染引擎已释放"))
        activeRequest = null
        webView?.let { wv ->
            runCatching {
                wv.removeJavascriptInterface("MermaidBridge")
                wv.stopLoading()
                wv.destroy()
            }
        }
        webView = null
        loadedHostDir = null
        pageReady = false
    }
}
