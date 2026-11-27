package com.example.clear_download

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

internal class BrowserCredentialVault(context: Context, messenger: BinaryMessenger) {
    companion object {
        private val worker = Executors.newSingleThreadExecutor()
    }

    private val channel = MethodChannel(messenger, "clear_download/browser_passwords")
    private val ui = Handler(Looper.getMainLooper())
    private val file = AtomicFile(File(context.noBackupFilesDir, "browser-credentials.bin"))
    private val changed = File(context.filesDir, "passwords-changed")
    private val alias = "lightly.browser.credentials"
    private val syncId = "ffffffffffffffffffffffffffffffff"
    private val ids = Regex("[a-f0-9]{32}")

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method !in setOf("list", "read", "save", "delete", "clear")) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            worker.execute {
                try {
                    val id = call.argument<String>("id")
                    val value = when (call.method) {
                        "list" -> {
                            val data = read()
                            data.keys().asSequence().filter { it != syncId }.map { key ->
                                val entry = data.getJSONObject(key)
                                mapOf("id" to key, "site" to entry.getString("site"),
                                    "username" to entry.getString("username"))
                            }.toList()
                        }
                        "read" -> read().optJSONObject(requireId(id))?.getString("password")
                        "save" -> {
                            val key = requireId(id)
                            val site = requireNotNull(call.argument<String>("site"))
                            val username = requireNotNull(call.argument<String>("username"))
                            val password = requireNotNull(call.argument<String>("password"))
                            require(webAddress(site) != null && site.length <= 256 && username.length <= 513 &&
                                password.isNotEmpty() && password.toByteArray(Charsets.UTF_8).size <= 2560)
                            val data = read()
                            data.put(key, JSONObject().put("site", site).put("username", username)
                                .put("password", password))
                            write(data)
                            if (key != syncId) markChanged()
                            null
                        }
                        "delete" -> {
                            val data = read()
                            val key = requireId(id)
                            if (data.remove(key) != null) {
                                write(data)
                                if (key != syncId) markChanged()
                            }
                            null
                        }
                        else -> {
                            file.delete()
                            check(!file.baseFile.exists())
                            keyStore().deleteEntry(alias)
                            changed.delete()
                            null
                        }
                    }
                    ui.post { result.success(value) }
                } catch (_: Exception) {
                    ui.post { result.error("credential_store", "无法读写本机浏览器凭据", null) }
                }
            }
        }
    }

    private fun requireId(value: String?) = requireNotNull(value).also { require(ids.matches(it)) }

    private fun markChanged() {
        changed.writeText(System.nanoTime().toString())
    }

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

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

    private fun read(): JSONObject {
        val blob = try {
            file.readFully()
        } catch (_: FileNotFoundException) {
            return JSONObject()
        }
        require(blob.size > 29 && blob[0] == 1.toByte())
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(create = false),
            GCMParameterSpec(128, blob.copyOfRange(1, 13)))
        return JSONObject(cipher.doFinal(blob, 13, blob.size - 13).toString(Charsets.UTF_8))
    }

    private fun write(data: JSONObject) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(create = true))
        check(cipher.iv.size == 12)
        val encrypted = cipher.doFinal(data.toString().toByteArray(Charsets.UTF_8))
        val stream = file.startWrite()
        try {
            stream.write(1)
            stream.write(cipher.iv)
            stream.write(encrypted)
            file.finishWrite(stream)
        } catch (error: Exception) {
            file.failWrite(stream)
            throw error
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
    }
}
