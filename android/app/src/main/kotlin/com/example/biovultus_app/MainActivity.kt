package com.example.biovultus_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private lateinit var retinaFaceTflitePlugin: RetinaFaceTflitePlugin

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        retinaFaceTflitePlugin = RetinaFaceTflitePlugin(this)
        retinaFaceTflitePlugin.register(flutterEngine)
    }
}
