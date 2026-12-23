package com.offshare.offshare_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Collections

class OffShareNetworkPlugin(
    private val activity: Activity
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL = "com.offshare/network"
        const val EVENT_CHANNEL = "com.offshare/network_events"
        const val PERMISSION_REQUEST_CODE = 4401
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val wifiManager =
        activity.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val connectivityManager =
        activity.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private var eventSink: EventChannel.EventSink? = null
    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var activeNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "checkCapabilities" -> result.success(checkCapabilitiesMap())
            "requestPermissions" -> requestRequiredPermissions(result)
            "startHost" -> startLocalHotspot(result)
            "stopHost" -> {
                stopLocalHotspot()
                result.success(true)
            }
            "joinNetwork" -> {
                val ssid = call.argument<String>("ssid")
                val passphrase = call.argument<String>("passphrase")
                if (ssid.isNullOrBlank() || passphrase.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "SSID and passphrase are required", null)
                } else {
                    joinWifiNetwork(ssid, passphrase, result)
                }
            }
            "leaveNetwork" -> {
                leaveWifiNetwork()
                result.success(true)
            }
            "getHotspotInterfaces" -> result.success(enumerateHotspotInterfaces())
            else -> result.notImplemented()
        }
    }

    private fun requiredWifiPermission(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.NEARBY_WIFI_DEVICES
        } else {
            Manifest.permission.ACCESS_FINE_LOCATION
        }
    }

    private fun checkCapabilitiesMap(): Map<String, Any?> {
        val wifiGranted = ContextCompat.checkSelfPermission(
            activity,
            requiredWifiPermission()
        ) == PackageManager.PERMISSION_GRANTED

        val cameraGranted = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.CAMERA
        ) == PackageManager.PERMISSION_GRANTED

        return mapOf(
            "wifiPresent" to true,
            "wifiEnabled" to wifiManager.isWifiEnabled,
            "canHostHotspot" to (wifiManager.isWifiEnabled && wifiGranted),
            "mobileHotspotConflict" to false,
            "locationOrNearbyPermissionGranted" to wifiGranted,
            "cameraPermissionGranted" to cameraGranted,
            "platformDetails" to "Android API ${Build.VERSION.SDK_INT} (${Build.MODEL})"
        )
    }

    private fun requestRequiredPermissions(result: MethodChannel.Result) {
        val toRequest = mutableListOf<String>()
        val wifiPerm = requiredWifiPermission()
        if (ContextCompat.checkSelfPermission(activity, wifiPerm) != PackageManager.PERMISSION_GRANTED) {
            toRequest.add(wifiPerm)
        }
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            toRequest.add(Manifest.permission.CAMERA)
        }
        if (toRequest.isEmpty()) {
            result.success(checkCapabilitiesMap())
            return
        }
        pendingPermissionResult = result
        ActivityCompat.requestPermissions(activity, toRequest.toTypedArray(), PERMISSION_REQUEST_CODE)
    }

    fun onRequestPermissionsResult(requestCode: Int) {
        if (requestCode == PERMISSION_REQUEST_CODE) {
            val res = pendingPermissionResult
            pendingPermissionResult = null
            res?.success(checkCapabilitiesMap())
        }
    }

    @Suppress("DEPRECATION")
    private fun startLocalHotspot(result: MethodChannel.Result) {
        stopLocalHotspot()
        try {
            var completed = false
            wifiManager.startLocalOnlyHotspot(
                object : WifiManager.LocalOnlyHotspotCallback() {
                    override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                        hotspotReservation = reservation
                        val ssid: String
                        val passphrase: String
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            val cfg = reservation.softApConfiguration
                            ssid = cfg.ssid ?: "OffShare-Hotspot"
                            passphrase = cfg.passphrase ?: ""
                        } else {
                            val cfg = reservation.wifiConfiguration
                            ssid = cfg?.SSID ?: "OffShare-Hotspot"
                            passphrase = cfg?.preSharedKey ?: ""
                        }

                        val localIp = enumerateHotspotInterfaces()
                            .firstOrNull()?.get("localIp") as? String

                        if (!completed) {
                            completed = true
                            result.success(
                                mapOf(
                                    "ssid" to ssid,
                                    "passphrase" to passphrase,
                                    "localIp" to localIp,
                                    "interfaceName" to "LocalOnlyHotspot"
                                )
                            )
                        }
                        emitEvent("hostReady", ssid)
                    }

                    override fun onStopped() {
                        hotspotReservation = null
                        emitEvent("hostStopped", "LocalOnlyHotspot stopped by system")
                    }

                    override fun onFailed(reason: Int) {
                        hotspotReservation = null
                        val msg = when (reason) {
                            ERROR_NO_CHANNEL -> "No Wi-Fi channel available (ERROR_NO_CHANNEL)"
                            ERROR_GENERIC -> "Generic hotspot failure (ERROR_GENERIC)"
                            ERROR_INCOMPATIBLE_MODE -> "Incompatible Wi-Fi mode — disable existing Hotspot/tethering first"
                            ERROR_TETHERING_DISALLOWED -> "Hotspot tethering disallowed by device policy"
                            else -> "LocalOnlyHotspot failed with code $reason"
                        }
                        if (!completed) {
                            completed = true
                            result.error("HOTSPOT_FAILED", msg, reason)
                        }
                        emitEvent("hardwareError", msg)
                    }
                },
                mainHandler
            )
        } catch (sec: SecurityException) {
            result.error("PERMISSION_DENIED", "Missing Wi-Fi/Location permission: ${sec.message}", null)
        } catch (ex: Exception) {
            result.error("HOTSPOT_EXCEPTION", ex.message, null)
        }
    }

    private fun stopLocalHotspot() {
        try {
            hotspotReservation?.close()
        } catch (_: Exception) {
        } finally {
            hotspotReservation = null
        }
    }

    private fun joinWifiNetwork(
        ssid: String,
        passphrase: String,
        result: MethodChannel.Result
    ) {
        leaveWifiNetwork()
        val specifier = WifiNetworkSpecifier.Builder()
            .setSsid(ssid)
            .setWpa2Passphrase(passphrase)
            .build()

        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier)
            .build()

        var finished = false
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                // Force Dart SecureSocket & UDP sockets to traverse this hotspot instead of LTE.
                connectivityManager.bindProcessToNetwork(network)
                val linkProps = connectivityManager.getLinkProperties(network)
                val info = extractInterfaceFromLinkProperties(ssid, linkProps)

                mainHandler.post {
                    if (!finished) {
                        finished = true
                        result.success(info)
                    }
                    emitEvent("joinedNetworkAvailable", ssid)
                }
            }

            override fun onUnavailable() {
                mainHandler.post {
                    if (!finished) {
                        finished = true
                        result.error(
                            "JOIN_UNAVAILABLE",
                            "Hotspot connection declined or timed out.",
                            null
                        )
                    }
                }
            }

            override fun onLost(network: Network) {
                connectivityManager.bindProcessToNetwork(null)
                mainHandler.post {
                    emitEvent("joinedNetworkLost", "Disconnected from sender hotspot")
                }
            }
        }

        activeNetworkCallback = callback
        connectivityManager.requestNetwork(request, callback, 25000)
    }

    private fun leaveWifiNetwork() {
        connectivityManager.bindProcessToNetwork(null)
        activeNetworkCallback?.let { cb ->
            try {
                connectivityManager.unregisterNetworkCallback(cb)
            } catch (_: Exception) {
            }
        }
        activeNetworkCallback = null
    }

    private fun extractInterfaceFromLinkProperties(
        ssid: String,
        lp: LinkProperties?
    ): Map<String, Any?> {
        if (lp != null) {
            val v4Link = lp.linkAddresses.firstOrNull { it.address is Inet4Address }
            val localIp = v4Link?.address?.hostAddress
            val prefixLen = v4Link?.prefixLength ?: 24
            val mask = prefixToMask(prefixLen)
            val gatewayIp = lp.routes
                .firstOrNull { it.gateway is Inet4Address && it.isDefaultRoute }
                ?.gateway?.hostAddress
                ?: lp.routes.firstOrNull { it.gateway is Inet4Address }?.gateway?.hostAddress

            if (localIp != null) {
                val bcast = computeDirectedBroadcast(localIp, mask)
                return mapOf(
                    "interfaceName" to (lp.interfaceName ?: "wlan0"),
                    "localIp" to localIp,
                    "subnetMask" to mask,
                    "gatewayIp" to gatewayIp,
                    "broadcastIp" to bcast,
                    "ssid" to ssid,
                    "isWifiDirect" to false
                )
            }
        }
        return enumerateHotspotInterfaces().firstOrNull() ?: mapOf(
            "interfaceName" to "wlan0",
            "localIp" to "0.0.0.0",
            "subnetMask" to "255.255.255.0",
            "gatewayIp" to null,
            "broadcastIp" to null,
            "ssid" to ssid,
            "isWifiDirect" to false
        )
    }

    private fun enumerateHotspotInterfaces(): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        val ifaces = Collections.list(NetworkInterface.getNetworkInterfaces())
        for (iface in ifaces) {
            if (!iface.isUp || iface.isLoopback) continue
            val name = iface.name.lowercase()
            val isWifiOrAp = name.startsWith("wlan") ||
                name.startsWith("ap") ||
                name.startsWith("swlan") ||
                name.startsWith("p2p")
            if (!isWifiOrAp) continue

            for (ia in iface.interfaceAddresses) {
                val addr = ia.address
                if (addr is Inet4Address) {
                    val mask = prefixToMask(ia.networkPrefixLength.toInt())
                    val bcast = ia.broadcast?.hostAddress
                        ?: computeDirectedBroadcast(addr.hostAddress ?: continue, mask)
                    out.add(
                        mapOf(
                            "interfaceName" to iface.name,
                            "localIp" to addr.hostAddress,
                            "subnetMask" to mask,
                            "gatewayIp" to null,
                            "broadcastIp" to bcast,
                            "isWifiDirect" to name.startsWith("p2p")
                        )
                    )
                }
            }
        }
        return out
    }

    private fun prefixToMask(prefix: Int): String {
        val p = prefix.coerceIn(0, 32)
        val maskInt = if (p == 0) 0 else (-1 shl (32 - p))
        return "${(maskInt ushr 24) and 0xFF}.${(maskInt ushr 16) and 0xFF}.${(maskInt ushr 8) and 0xFF}.${maskInt and 0xFF}"
    }

    private fun computeDirectedBroadcast(ip: String, mask: String): String {
        val ipParts = ip.split(".").map { it.toIntOrNull() ?: 0 }
        val maskParts = mask.split(".").map { it.toIntOrNull() ?: 255 }
        if (ipParts.size != 4 || maskParts.size != 4) return "255.255.255.255"
        return (0..3).joinToString(".") { i ->
            ((ipParts[i] or (maskParts[i].inv() and 0xFF)) and 0xFF).toString()
        }
    }

    private fun emitEvent(type: String, message: String?) {
        mainHandler.post {
            eventSink?.success(mapOf("type" to type, "message" to message))
        }
    }

    fun cleanup() {
        stopLocalHotspot()
        leaveWifiNetwork()
    }
}
