package com.example.clear_download

import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.webkit.URLUtil
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

internal fun webAddress(value: String?): Uri? {
    val uri = value?.let(Uri::parse) ?: return null
    return uri.takeIf {
        (it.scheme == "https" || it.scheme == "http") &&
            !it.host.isNullOrEmpty() && it.userInfo == null
    }
}

internal class MobileBrowserFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        MobileBrowserView(context, messenger, viewId)
}

private class MobileBrowserView(
    private val context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
) : PlatformView {
    private val surface = FrameLayout(context)
    private val channel = MethodChannel(messenger, "clear_download/mobile_browser/$viewId")
    private val pages = mutableMapOf<Int, WebView>()
    private var selected: Int? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    override fun getView() = surface

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<Int>("id")
        if (id == null) {
            result.error("missing_tab", "浏览器标签页不存在", null)
            return
        }
        val url = webAddress(call.argument<String>("url"))?.toString()
        when (call.method) {
            "select" -> {
                val existing = pages[id]
                if (existing != null) attach(id, existing)
                else if (url != null) selectAndLoad(id, url)
                else {
                    selected = null
                    surface.removeAllViews()
                }
            }
            "navigate" -> if (url != null) selectAndLoad(id, url)
            "back" -> pages[id]?.takeIf { it.canGoBack() }?.goBack()
            "forward" -> pages[id]?.takeIf { it.canGoForward() }?.goForward()
            "reload" -> pages[id]?.reload()
            "close" -> {
                if (selected == id) {
                    selected = null
                    surface.removeAllViews()
                }
                pages.remove(id)?.destroy()
            }
            else -> {
                result.notImplemented()
                return
            }
        }
        result.success(null)
    }

    private fun selectAndLoad(id: Int, url: String) {
        val web = pages.getOrPut(id) { createWebView(id) }
        attach(id, web)
        web.loadUrl(url)
    }

    private fun attach(id: Int, web: WebView) {
        if (selected != id) {
            surface.removeAllViews()
            surface.addView(web, FrameLayout.LayoutParams(-1, -1))
            selected = id
        }
    }

    private fun createWebView(id: Int) = WebView(context).apply {
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        settings.builtInZoomControls = true
        settings.displayZoomControls = false
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val target = request.url
                if (request.isForMainFrame && request.hasGesture() && target.scheme == "magnet") {
                    channel.invokeMethod("download", mapOf(
                        "id" to id, "url" to target.toString(), "page" to view.url,
                    ))
                }
                return webAddress(target.toString()) == null
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                publishState(id, view, url, 0)
            }

            override fun onPageFinished(view: WebView, url: String?) {
                if (url == view.url) publishState(id, view, url, 100, visited = true)
            }

            override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
                publishState(id, view, url, view.progress)
            }
        }
        webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView, newProgress: Int) {
                publishState(id, view, view.url, newProgress)
            }

            override fun onReceivedTitle(view: WebView, title: String?) {
                publishState(id, view, view.url, view.progress)
            }
        }
        setDownloadListener { link, _, disposition, mime, _ ->
            if (webAddress(link) != null && pages[id] === this) {
                channel.invokeMethod("download", mapOf(
                    "id" to id,
                    "url" to link,
                    "filename" to URLUtil.guessFileName(link, disposition, mime),
                    "page" to url,
                ))
            }
        }
        setOnLongClickListener {
            val hit = hitTestResult
            val link = hit.extra
            if (hit.type != WebView.HitTestResult.SRC_ANCHOR_TYPE || webAddress(link) == null) {
                return@setOnLongClickListener false
            }
            channel.invokeMethod("linkOptions", mapOf("id" to id, "url" to link))
            true
        }
    }

    private fun publishState(id: Int, web: WebView, url: String?, progress: Int, visited: Boolean = false) {
        if (pages[id] !== web || webAddress(url) == null) return
        channel.invokeMethod("page", mapOf(
            "id" to id,
            "url" to url,
            "title" to web.title,
            "progress" to progress,
            "back" to web.canGoBack(),
            "forward" to web.canGoForward(),
            "visited" to visited,
        ))
    }

    override fun dispose() {
        channel.setMethodCallHandler(null)
        surface.removeAllViews()
        val closing = pages.values.toList()
        pages.clear()
        closing.forEach(WebView::destroy)
    }
}
