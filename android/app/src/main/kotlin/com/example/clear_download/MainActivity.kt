package com.example.clear_download

import android.os.Environment
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.ByteArrayOutputStream
import java.io.File
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        const val SHOW_DOWNLOADS = "com.example.clear_download.SHOW_DOWNLOADS"
    }

    private var quarkLogin: QuarkLogin? = null
    private var videoWebSessions: VideoWebSessions? = null
    private var browserCredentialVault: BrowserCredentialVault? = null
    private var torrentPicker: MethodChannel.Result? = null
    private var mediaResult: MethodChannel.Result? = null
    private var exportResult: Pair<File, MethodChannel.Result>? = null
    private var downloadsChannel: MethodChannel? = null
    private val incomingLinks = ArrayDeque<String>()
    private var downloadsRequested = false
    private val browserPreferences by lazy { getSharedPreferences("mobile-browser", MODE_PRIVATE) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) handleIncoming(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncoming(intent)
    }

    private fun handleIncoming(intent: Intent) {
        when (intent.action) {
            SHOW_DOWNLOADS -> {
                downloadsRequested = true
                downloadsChannel?.invokeMethod("downloadsRequested", null)
            }
            Intent.ACTION_SEND -> {
                val link = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim()
                if (!link.isNullOrEmpty() && link.length <= 32768) {
                    if (incomingLinks.size >= 8) incomingLinks.removeFirst()
                    incomingLinks.addLast(link)
                    downloadsChannel?.invokeMethod("linksAvailable", null)
                }
            }
            Intent.ACTION_VIEW -> {
                val uri = intent.data?.takeIf { it.scheme == "content" } ?: return
                val mime = intent.type ?: contentResolver.getType(uri) ?: return
                if (mime == "application/pdf" || mime.startsWith("video/")) {
                    startActivity(mediaIntent(uri, mime, displayName(uri)))
                }
            }
        }
    }

    private fun displayName(uri: Uri): String? = runCatching {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull()

    private fun mediaIntent(uri: Uri, mime: String, title: String?, position: Int = 0) =
        Intent(this, MobileMediaActivity::class.java).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            putExtra("title", title)
            putExtra("positionMs", position)
        }

    private fun verifiedDownload(path: String?): File {
        val file = File(requireNotNull(path)).canonicalFile
        val roots = listOfNotNull(
            getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), filesDir.resolve("Downloads"),
        )
        require(file.isFile && roots.any { file.path.startsWith(it.canonicalPath + File.separator) })
        return file
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        browserCredentialVault = BrowserCredentialVault(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "clear_download/mobile_browser",
            MobileBrowserFactory(flutterEngine.dartExecutor.binaryMessenger),
        )
        val login = QuarkLogin(this)
        val video = VideoWebSessions(this)
        quarkLogin = login
        videoWebSessions = video
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler { call, result ->
                if (!video.handleLogin(call, result)) login.handle(call, result)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/douyin")
            .setMethodCallHandler(video::handleResolver)
        downloadsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/android_downloads")
        downloadsChannel?.setMethodCallHandler { call, result ->
                if (call.method == "paths") {
                    result.success(mapOf(
                        "files" to filesDir.absolutePath,
                        "downloads" to (getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
                            ?: filesDir.resolve("Downloads")).absolutePath,
                        "nativeLibraries" to applicationInfo.nativeLibraryDir,
                    ))
                } else if (call.method == "openXunleiShare") {
                    val id = call.argument<String>("id")
                    val passcode = call.argument<String>("passcode").orEmpty()
                    if (id == null || !id.matches(Regex("[A-Za-z0-9_-]+")) ||
                        !passcode.matches(Regex("[A-Za-z0-9]*"))) {
                        result.error("invalid_xunlei_share", null, null)
                        return@setMethodCallHandler
                    }
                    val url = Uri.Builder().scheme("https").authority("pan.xunlei.com")
                        .appendPath("s").appendPath(id)
                        .apply { if (passcode.isNotEmpty()) appendQueryParameter("pwd", passcode) }
                        .build()
                    try {
                        startActivity(Intent(Intent.ACTION_VIEW, url).addCategory(Intent.CATEGORY_BROWSABLE))
                        result.success(null)
                    } catch (_: ActivityNotFoundException) {
                        result.error("xunlei_browser_unavailable", null, null)
                    }
                } else if (call.method == "pickTorrent") {
                    if (torrentPicker != null) {
                        result.error("busy", "正在选择种子文件", null)
                        return@setMethodCallHandler
                    }
                    torrentPicker = result
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }, 4102)
                    } catch (_: android.content.ActivityNotFoundException) {
                        torrentPicker = null
                        result.error("picker_unavailable", "无法打开文件选择器", null)
                    }
                } else if (call.method == "takeIncomingLink") {
                    result.success(incomingLinks.removeFirstOrNull())
                } else if (call.method == "takeDownloadsRequest") {
                    val requested = downloadsRequested
                    downloadsRequested = false
                    result.success(requested)
                } else if (call.method == "readBrowserData") {
                    result.success(browserPreferences.all.filterKeys {
                        it in setOf("tabs", "bookmarks", "history")
                    })
                } else if (call.method == "saveBrowserData") {
                    val edit = browserPreferences.edit()
                    for (key in listOf("tabs", "bookmarks", "history")) {
                        call.argument<String>(key)?.let { edit.putString(key, it) }
                    }
                    edit.apply()
                    result.success(null)
                } else if (call.method == "clearBrowserData") {
                    val edit = browserPreferences.edit().remove("bookmarks")
                    if (call.argument<Boolean>("history") == true) edit.remove("history")
                    if (edit.commit()) result.success(null)
                    else result.error("browser_data", "无法清除本机浏览记录", null)
                } else if (call.method == "sharePage") {
                    val url = webAddress(call.argument<String>("url"))
                    if (url == null) {
                        result.error("invalid_url", "无法分享当前网页", null)
                    } else {
                        startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, url.toString())
                        }, "分享网页"))
                        result.success(null)
                    }
                } else if (call.method == "setBackgroundDownload") {
                    try {
                        val intent = Intent(this, DownloadForegroundService::class.java)
                        if (call.argument<Boolean>("active") == true) {
                            if (android.os.Build.VERSION.SDK_INT >= 26) startForegroundService(intent)
                            else startService(intent)
                        } else {
                            stopService(intent)
                        }
                        result.success(null)
                    } catch (_: IllegalStateException) {
                        result.error("background_denied", "系统暂不允许启动后台下载", null)
                    }
                } else if (call.method == "pickMedia") {
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/pdf", "video/*"))
                        }, 4104)
                        result.success(null)
                    } catch (_: android.content.ActivityNotFoundException) {
                        result.error("picker_unavailable", "无法打开文件选择器", null)
                    }
                } else if (call.method == "playMedia") {
                    if (mediaResult != null) {
                        result.error("busy", "播放器已打开", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val source = requireNotNull(call.argument<String>("source"))
                        val parsed = Uri.parse(source)
                        val uri = if (parsed.scheme == "http" && parsed.host == "127.0.0.1" &&
                            parsed.path?.startsWith("/preview/") == true) {
                            parsed
                        } else {
                            Uri.fromFile(verifiedDownload(source))
                        }
                        mediaResult = result
                        startActivityForResult(mediaIntent(uri, "video/*",
                            call.argument<String>("title"), call.argument<Int>("positionMs") ?: 0), 4105)
                    } catch (_: Exception) {
                        mediaResult = null
                        result.error("file_unavailable", "无法打开此视频", null)
                    }
                } else if (call.method == "exportDownload") {
                    if (exportResult != null) {
                        result.error("busy", "正在保存文件", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val file = verifiedDownload(call.argument<String>("path"))
                        exportResult = Pair(file, result)
                        startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                                ?: "application/octet-stream"
                            putExtra(Intent.EXTRA_TITLE, file.name)
                        }, 4106)
                    } catch (_: Exception) {
                        exportResult = null
                        result.error("export_unavailable", "无法保存此下载文件", null)
                    }
                } else if (call.method == "openDownload") {
                    try {
                        val file = verifiedDownload(call.argument<String>("path"))
                        val uri = FileProvider.getUriForFile(this, "$packageName.download_files", file)
                        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                            ?: "application/octet-stream"
                        if (mime == "application/pdf" || mime.startsWith("video/")) {
                            startActivity(mediaIntent(uri, mime, file.name))
                        } else try {
                            startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, mime)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                        } catch (_: android.content.ActivityNotFoundException) {
                            startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                                type = mime
                                putExtra(Intent.EXTRA_STREAM, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }, "分享下载文件"))
                        }
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("file_unavailable", "无法打开下载文件", null)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }

    @Deprecated("Uses the activity result callback supported by FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            4104 -> {
                val uri = data?.data ?: return
                if (resultCode != Activity.RESULT_OK || uri.scheme != "content") return
                val mime = contentResolver.getType(uri) ?: return
                if (mime == "application/pdf" || mime.startsWith("video/")) {
                    startActivity(mediaIntent(uri, mime, displayName(uri)))
                }
                return
            }
            4105 -> {
                val result = mediaResult
                mediaResult = null
                result?.success(if (resultCode == Activity.RESULT_OK) data?.getIntExtra("positionMs", 0) else null)
                return
            }
            4106 -> {
                val (file, result) = exportResult ?: return
                exportResult = null
                val uri = data?.data
                if (resultCode != Activity.RESULT_OK || uri == null) {
                    result.success(false)
                    return
                }
                Thread {
                    try {
                        file.inputStream().use { input ->
                            requireNotNull(contentResolver.openOutputStream(uri)).use(input::copyTo)
                        }
                        runOnUiThread { result.success(true) }
                    } catch (_: Exception) {
                        runOnUiThread { result.error("export_failed", "无法保存此下载文件", null) }
                    }
                }.start()
                return
            }
        }
        if (requestCode != 4102) return
        val result = torrentPicker ?: return
        torrentPicker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        Thread {
            try {
                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "download.torrent"
                val bytes = requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                    val output = ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        require(output.size() + read <= 4 * 1024 * 1024)
                        output.write(buffer, 0, read)
                    }
                    output.toByteArray()
                }
                runOnUiThread { result.success(mapOf("name" to name, "bytes" to bytes)) }
            } catch (_: Exception) {
                runOnUiThread { result.error("torrent_unreadable", "无法读取种子文件", null) }
            }
        }.start()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        torrentPicker?.success(null)
        torrentPicker = null
        mediaResult?.success(null)
        mediaResult = null
        exportResult?.second?.success(false)
        exportResult = null
        downloadsChannel?.setMethodCallHandler(null)
        downloadsChannel = null
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/douyin")
            .setMethodCallHandler(null)
        videoWebSessions?.close()
        videoWebSessions = null
        browserCredentialVault?.close()
        browserCredentialVault = null
        quarkLogin?.close()
        quarkLogin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
