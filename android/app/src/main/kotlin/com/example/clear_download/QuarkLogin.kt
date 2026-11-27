package com.example.clear_download

import android.app.Activity
import android.app.Dialog
import android.net.Uri
import android.os.Build
import android.util.AtomicFile
import android.webkit.CookieManager
import android.webkit.PermissionRequest
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties

internal class QuarkLogin(private val activity: Activity, private val isUc: Boolean = false) {
    private val provider = if (isUc) "uc" else "quark"
    private val label = if (isUc) "UC 网盘" else "夸克网盘"
    private val loginUrl = if (isUc) "https://drive.uc.cn/" else "https://pan.quark.cn/"
    private val accountFile = AtomicFile(File(activity.noBackupFilesDir, "$provider-account.bin"))
    private val alias = "clear-download.$provider-account"
    private var dialog: Dialog? = null
    private var uc: QuarkLogin? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        val ucMethod = when (call.method) {
            "openUc" -> "open"
            "readUcAccount" -> "readSyncAccount"
            "saveUcAccount" -> "save"
            "clearUcAccount" -> "clear"
            else -> null
        }
        if (!isUc && ucMethod != null) {
            val handler = uc ?: QuarkLogin(activity, isUc = true).also { uc = it }
            handler.handle(MethodCall(ucMethod, call.arguments), result)
            return
        }
        if (call.method == "open") {
            open(result)
            return
        }
        try {
            when (call.method) {
                "account" -> result.success(readAccount()?.getString("name"))
                "previewCookie" -> result.success(readAccount()?.getString("cookie"))
                "readSyncAccount" -> result.success(syncAccount())
                "replaceSyncAccount" -> {
                    val expected = call.argument<Map<String, String>>("expected")
                    val next = call.argument<Map<String, String>>("next")
                    if (syncAccount() != expected) {
                        result.success(false)
                    } else {
                        if (next == null) clearAccount()
                        else saveAccount(next.getValue("nickname"), next.getValue("cookie"))
                        result.success(true)
                    }
                }
                "save" -> {
                    val name = requireNotNull(call.argument<String>("name"))
                    val cookie = requireNotNull(call.argument<String>("cookie"))
                    saveAccount(name, cookie)
                    result.success(null)
                }
                "clear" -> {
                    clearAccount()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            result.error("account_storage_failed", "无法读取或保存本机${label}会话", null)
        }
    }

    fun close() {
        dialog?.dismiss()
        uc?.close()
    }

    private fun syncAccount() = readAccount()?.let {
        mapOf("nickname" to it.getString("name"), "cookie" to it.getString("cookie"))
    }

    private fun saveAccount(name: String, cookie: String) {
        require(name.isNotBlank() && cookie.isNotBlank() && cookie.length <= 16384)
        writeAccount(JSONObject().put("name", name).put("cookie", cookie))
        markAccountChange()
    }

    private fun clearAccount() {
        accountFile.delete()
        keyStore().deleteEntry(alias)
        markAccountChange()
    }

    private fun markAccountChange() {
        if (isUc) return
        runCatching { File(activity.filesDir, "quark-session-changed").writeText(System.nanoTime().toString()) }
    }

    private fun open(result: MethodChannel.Result) {
        if (dialog != null) {
            result.error("already_open", null, null)
            return
        }
        val web: WebView
        val cookies: CookieManager
        try {
            if (Build.VERSION.SDK_INT >= 26 && WebView.getCurrentWebViewPackage() == null) {
                result.error("runtime_unavailable", null, null)
                return
            }
            cookies = CookieManager.getInstance()
            web = WebView(activity)
        } catch (_: RuntimeException) {
            result.error("runtime_unavailable", null, null)
            return
        }

        val window = Dialog(activity, android.R.style.Theme_Material_Light_NoActionBar)
        dialog = window
        val root = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
        val header = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
        val title = TextView(activity).apply { text = "请在网页中登录${label}" }
        val cancel = Button(activity).apply { text = "取消" }
        header.addView(title, LinearLayout.LayoutParams(0, -2, 1f))
        header.addView(cancel)
        root.addView(header)
        root.addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        window.setContentView(root)
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW
        }
        cookies.setAcceptThirdPartyCookies(web, true)
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                request.isForMainFrame && !allowed(request.url)
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(request: PermissionRequest) = request.deny()
        }
        var selected: String? = null
        val poll = object : Runnable {
            override fun run() {
                if (!window.isShowing) return
                val cookie = cookies.getCookie("${loginUrl}account/info")
                val fields = cookie.orEmpty().split(';')
                    .map { it.trim() }
                    .filter { it.substringAfter('=', "").isNotEmpty() }
                    .map { it.substringBefore('=') }
                if (cookie != null && "__pus" in fields && "__puus" in fields) {
                    selected = cookie
                    window.dismiss()
                    return
                }
                web.postDelayed(this, 1000)
            }
        }
        cancel.setOnClickListener { window.dismiss() }
        window.setOnDismissListener {
            web.removeCallbacks(poll)
            web.stopLoading()
            root.removeView(web)
            web.destroy()
            cookies.flush()
            if (dialog === window) dialog = null
            result.success(selected)
        }
        window.show()
        web.loadUrl(loginUrl)
        web.post(poll)
    }

    private fun allowed(uri: Uri): Boolean {
        val host = uri.host?.lowercase() ?: return false
        val domains = if (isUc) listOf("uc.cn") else listOf("quark.cn", "uc.cn")
        return uri.scheme == "https" && domains.any { host == it || host.endsWith(".$it") }
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun key(create: Boolean): SecretKey {
        val existing = keyStore().getKey(alias, null) as? SecretKey
        if (existing != null) return existing
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }

    private fun writeAccount(account: JSONObject) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(create = true))
        val encrypted = cipher.doFinal(account.toString().toByteArray(Charsets.UTF_8))
        val stream = accountFile.startWrite()
        try {
            stream.write(cipher.iv.size)
            stream.write(cipher.iv)
            stream.write(encrypted)
            accountFile.finishWrite(stream)
        } catch (error: Exception) {
            accountFile.failWrite(stream)
            throw error
        }
    }

    private fun readAccount(): JSONObject? {
        if (!accountFile.baseFile.exists()) return null
        val blob = accountFile.readFully()
        require(blob.size > 29 && blob[0].toInt() == 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(create = false), GCMParameterSpec(128, blob.copyOfRange(1, 13)))
        return JSONObject(cipher.doFinal(blob, 13, blob.size - 13).toString(Charsets.UTF_8))
    }
}
