package com.example.clear_download

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var quarkLogin: QuarkLogin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val login = QuarkLogin(this)
        quarkLogin = login
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler(login::handle)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler(null)
        quarkLogin?.close()
        quarkLogin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
