package com.offshare.offshare_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var networkPlugin: OffShareNetworkPlugin? = null
    private var mediaStorePlugin: OffShareMediaStorePlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val net = OffShareNetworkPlugin(this)
        networkPlugin = net
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            OffShareNetworkPlugin.METHOD_CHANNEL
        ).setMethodCallHandler(net)
        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            OffShareNetworkPlugin.EVENT_CHANNEL
        ).setStreamHandler(net)

        val media = OffShareMediaStorePlugin(applicationContext)
        mediaStorePlugin = media
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            OffShareMediaStorePlugin.CHANNEL
        ).setMethodCallHandler(media)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        networkPlugin?.onRequestPermissionsResult(requestCode)
    }

    override fun onDestroy() {
        networkPlugin?.cleanup()
        mediaStorePlugin?.cleanup()
        super.onDestroy()
    }
}
