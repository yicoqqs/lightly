package com.example.clear_download

import android.app.Activity
import android.app.Dialog
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONTokener

internal class VideoWebSessions(private val activity: Activity) {
    private val handler = Handler(Looper.getMainLooper())
    private var dialog: Dialog? = null
    private var resolverId: String? = null
    private val cookies get() = CookieManager.getInstance()

    fun handleLogin(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "hasDouyinSession" -> result.success(douyinSignedIn())
            "bilibiliWebSession" -> result.success(bilibiliCookie())
            "clearBilibiliWebSession" -> cookies.setCookie(
                "https://api.bilibili.com/",
                "SESSDATA=; Domain=bilibili.com; Path=/; Max-Age=0; Secure",
            ) {
                cookies.flush()
                result.success(null)
            }
            "openDouyin" -> open(
                url = "https://www.douyin.com/",
                title = "抖音登录",
                allowed = { it.host?.let { host -> host == "douyin.com" || host.endsWith(".douyin.com") } == true },
                result = result,
                inspect = { _, done -> if (douyinSignedIn()) done(true) },
            )
            "openBilibili" -> open(
                url = "https://passport.bilibili.com/login",
                title = "哔哩哔哩登录",
                allowed = { it.host?.let { host -> host == "bilibili.com" || host.endsWith(".bilibili.com") } == true },
                result = result,
                inspect = { _, done -> bilibiliCookie()?.let { done(it) } },
            )
            else -> return false
        }
        return true
    }

    private fun douyinSignedIn() = listOf("sessionid", "sessionid_ss").any {
        containsCookie(cookies.getCookie("https://www.douyin.com/"), it)
    }

    private fun bilibiliCookie() = cookies.getCookie("https://api.bilibili.com/")
        ?.takeIf { containsCookie(it, "SESSDATA") }

    private fun containsCookie(header: String?, name: String) =
        header?.split(';')?.any { it.trim().startsWith("$name=") && it.trim().length > name.length + 1 } == true

    fun handleResolver(call: MethodCall, result: MethodChannel.Result) {
        val requestId = call.argument<String>("requestId")
        when (call.method) {
            "cancel" -> {
                if (requestId != null && resolverId == requestId) dialog?.dismiss()
                result.success(null)
            }
            "resolve" -> {
                val url = call.argument<String>("url")
                val script = call.argument<String>("script")
                val pattern = Regex("https://www\\.douyin\\.com/video/[0-9]{8,30}")
                if (requestId == null || url == null || !pattern.matches(url) || script.isNullOrEmpty()) {
                    result.error("invalid_work", "无效的抖音作品链接", null)
                    return
                }
                if (dialog != null) {
                    result.error("busy", "网页登录窗口已打开", null)
                    return
                }
                resolverId = requestId
                var injected = false
                open(
                    url = url,
                    title = "正在读取抖音视频",
                    allowed = { it.toString().substringBefore('?').substringBefore('#').trimEnd('/') == url },
                    result = result,
                    onDocument = { web ->
                        injected = false
                        web.evaluateJavascript(
                            "window.clearDownloadPublishWork=(data)=>{window.__lightlyWork=data;};\n$script",
                        ) { injected = true }
                    },
                    inspect = { web, done ->
                        if (injected) web.evaluateJavascript("window.__lightlyWork || null") { value ->
                            val work = runCatching { JSONTokener(value).nextValue() as? String }.getOrNull()
                            if (!work.isNullOrEmpty() && work.length < 65536) done(work)
                        }
                    },
                )
            }
            else -> result.notImplemented()
        }
    }

    private fun open(
        url: String,
        title: String,
        allowed: (Uri) -> Boolean,
        result: MethodChannel.Result,
        onDocument: (WebView) -> Unit = {},
        inspect: (WebView, (Any) -> Unit) -> Unit,
    ) {
        if (dialog != null) {
            result.error("busy", "网页登录窗口已打开", null)
            return
        }
        val web = try {
            WebView(activity)
        } catch (_: RuntimeException) {
            resolverId = null
            result.error("runtime_unavailable", "无法启动系统 WebView", null)
            return
        }
        val timeoutAt = android.os.SystemClock.uptimeMillis() + 45_000
        val resolving = resolverId != null
        val window = Dialog(activity, android.R.style.Theme_Material_Light_NoActionBar)
        dialog = window
        var returned = false
        fun done(value: Any) {
            if (returned || dialog != window) return
            returned = true
            cookies.flush()
            result.success(value)
            window.dismiss()
        }
        val poll = object : Runnable {
            override fun run() {
                if (dialog != window) return
                if (resolving && android.os.SystemClock.uptimeMillis() >= timeoutAt) {
                    returned = true
                    result.error("timed_out", "读取抖音视频超时", null)
                    window.dismiss()
                    return
                }
                if (webAddress(web.url)?.let(allowed) == true) inspect(web, ::done)
                if (dialog == window) handler.postDelayed(this, 600)
            }
        }
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            if (resolving || url.contains("douyin.com")) {
                userAgentString = "Mozilla/5.0 (Linux; x86_64) AppleWebKit/537.36 " +
                    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            }
        }
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                if (!request.isForMainFrame) return false
                return request.url.scheme != "https" || !allowed(request.url)
            }
            override fun onPageFinished(view: WebView, page: String?) {
                if (webAddress(page)?.let(allowed) == true) onDocument(web)
            }
        }
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(Button(context).apply {
                text = "$title · 关闭"
                setOnClickListener { window.dismiss() }
            })
            addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        window.setContentView(root)
        window.setOnDismissListener {
            val cancelled = resolverId != null
            resolverId = null
            dialog = null
            handler.removeCallbacks(poll)
            root.removeView(web)
            web.destroy()
            if (!returned) {
                if (cancelled) result.error("cancelled", "已取消解析", null)
                else result.success(null)
            }
        }
        window.show()
        window.window?.setLayout(-1, -1)
        web.loadUrl(url)
        handler.post(poll)
    }

    fun close() { dialog?.dismiss() }
}
