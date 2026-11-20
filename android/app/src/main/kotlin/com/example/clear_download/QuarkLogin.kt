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

internal class QuarkLogin(private val activity: Activity) {
    private val accountFile = AtomicFile(File(activity.noBackupFilesDir, "quark-account.bin"))
    private val alias = "clear-download.quark-account"
    private var dialog: Dialog? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "open") {
            open(result)
            return
        }
        try {
            when (call.method) {
                "account" -> result.success(readAccount()?.getString("name"))
                "previewCookie" -> result.success(readAccount()?.getString("cookie"))
                "save" -> {
                    val name = requireNotNull(call.argument<String>("name"))
                    val cookie = requireNotNull(call.argument<String>("cookie"))
                    require(name.isNotBlank() && cookie.isNotBlank() && cookie.length <= 16384)
                    writeAccount(JSONObject().put("name", name).put("cookie", cookie))
                    result.success(null)
                }
                "clear" -> {
                    accountFile.delete()
                    keyStore().deleteEntry(alias)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            result.error("account_storage_failed", "无法读取或保存本机夸克会话", null)
        }
    }

    fun close() {
        dialog?.dismiss()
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
        val label = TextView(activity).apply { text = "请在网页中登录夸克网盘" }
        val cancel = Button(activity).apply { text = "取消" }
        header.addView(label, LinearLayout.LayoutParams(0, -2, 1f))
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
                val cookie = cookies.getCookie("https://pan.quark.cn/account/info")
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
            // This app's Android WebView is dedicated to Quark login.
            cookies.removeAllCookies {
                cookies.flush()
                if (dialog === window) dialog = null
                result.success(selected)
            }
        }
        window.show()
        // Start fresh even if Android terminated a previous login window.
        cookies.removeAllCookies {
            if (window.isShowing) {
                web.loadUrl("https://pan.quark.cn/")
                web.post(poll)
            }
        }
    }

    private fun allowed(uri: Uri): Boolean {
        val host = uri.host?.lowercase() ?: return false
        return uri.scheme == "https" &&
            listOf("quark.cn", "uc.cn").any { host == it || host.endsWith(".$it") }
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
