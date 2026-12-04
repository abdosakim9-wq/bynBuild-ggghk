package com.skim.vpn

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import com.wireguard.android.backend.BackendException
import com.wireguard.android.backend.GoBackend
import com.wireguard.android.backend.Tunnel
import com.wireguard.config.Config
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private var backend: GoBackend? = null
        private var since = 0L
        private val tunnel = object : Tunnel {
            override fun getName() = "skim"
            override fun onStateChange(newState: Tunnel.State) {
                if (newState == Tunnel.State.DOWN) since = 0L
            }
        }
        private val io = Executors.newSingleThreadExecutor()
    }

    private val main = Handler(Looper.getMainLooper())
    private var pendingVpn: MethodChannel.Result? = null
    private var pendingFile: MethodChannel.Result? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        if (backend == null) backend = GoBackend(applicationContext)
        val prefs = getSharedPreferences("skim", Context.MODE_PRIVATE)
        MethodChannel(engine.dartExecutor.binaryMessenger, "skim/vpn").setMethodCallHandler { call, result ->
            when (call.method) {
                "prepare" -> {
                    val intent = VpnService.prepare(this)
                    if (intent == null) result.success(true) else {
                        pendingVpn = result
                        startActivityForResult(intent, 1)
                    }
                }
                "online" -> result.success(isOnline())
                "validate" -> work(result) {
                    Config.parse(call.argument<String>("config")!!.byteInputStream())
                    true
                }
                "connect" -> work(result) {
                    val cfg = Config.parse(call.argument<String>("config")!!.byteInputStream())
                    backend!!.setState(tunnel, Tunnel.State.UP, cfg)
                    since = System.currentTimeMillis()
                    since
                }
                "disconnect" -> work(result) {
                    backend!!.setState(tunnel, Tunnel.State.DOWN, null)
                    since = 0L
                    true
                }
                "status" -> work(result) {
                    val up = backend!!.getState(tunnel) == Tunnel.State.UP
                    if (!up) since = 0L
                    val s = if (up) backend!!.getStatistics(tunnel) else null
                    mapOf(
                        "up" to up,
                        "since" to since,
                        "rx" to (s?.totalRx() ?: 0L),
                        "tx" to (s?.totalTx() ?: 0L)
                    )
                }
                "pickFile" -> {
                    pendingFile = result
                    val i = Intent(Intent.ACTION_OPEN_DOCUMENT)
                        .addCategory(Intent.CATEGORY_OPENABLE)
                        .setType("*/*")
                    startActivityForResult(i, 2)
                }
                "prefGet" -> result.success(prefs.getString(call.argument<String>("key"), null))
                "prefSet" -> {
                    prefs.edit().putString(call.argument<String>("key"), call.argument<String>("value")).apply()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun work(result: MethodChannel.Result, block: () -> Any?) {
        io.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                val msg = (e as? BackendException)?.reason?.name ?: e.message ?: e.javaClass.simpleName
                main.post { result.error("ERR", msg, null) }
            }
        }
    }

    private fun isOnline(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
            return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        }
        @Suppress("DEPRECATION")
        return cm.activeNetworkInfo?.isConnected == true
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            1 -> {
                pendingVpn?.success(resultCode == RESULT_OK)
                pendingVpn = null
            }
            2 -> {
                val r = pendingFile ?: return
                pendingFile = null
                val uri = data?.data
                if (resultCode != RESULT_OK || uri == null) {
                    r.success(null)
                    return
                }
                try {
                    var name = "server"
                    contentResolver.query(uri, null, null, null, null)?.use { c ->
                        val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (idx >= 0 && c.moveToFirst()) name = c.getString(idx) ?: name
                    }
                    val text = contentResolver.openInputStream(uri)!!.bufferedReader().use { it.readText() }
                    r.success(mapOf("name" to name.removeSuffix(".conf"), "text" to text))
                } catch (e: Exception) {
                    r.error("ERR", e.message ?: "READ_FAILED", null)
                }
            }
        }
    }
}
