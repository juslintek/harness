package dev.harness.mobile.server

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.Inet4Address
import java.net.NetworkInterface

sealed class LocalServerState {
    data object Stopped : LocalServerState()
    data class Running(val port: Int, val lanOrigin: String, val pairUri: String) : LocalServerState()
    data class Error(val message: String) : LocalServerState()
}

class HarnessServerService : Service() {

    companion object {
        const val ACTION_START = "dev.harness.mobile.server.START"
        const val ACTION_STOP = "dev.harness.mobile.server.STOP"
        const val EXTRA_PORT = "port"
        private const val CHANNEL_ID = "harness_local_server"
        private const val NOTIFICATION_ID = 4100

        private val _state = MutableStateFlow<LocalServerState>(LocalServerState.Stopped)
        val state: StateFlow<LocalServerState> = _state.asStateFlow()

        @Volatile
        var activeServer: LocalHarnessServer? = null
            private set

        fun start(context: Context, port: Int = 4100) {
            val intent = Intent(context, HarnessServerService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_PORT, port)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.startService(Intent(context, HarnessServerService::class.java).apply {
                action = ACTION_STOP
            })
        }

        fun detectLanIp(): String {
            return try {
                val ifaces = NetworkInterface.getNetworkInterfaces()
                while (ifaces.hasMoreElements()) {
                    val iface = ifaces.nextElement()
                    if (!iface.isUp || iface.isLoopback) continue
                    val addrs = iface.inetAddresses
                    while (addrs.hasMoreElements()) {
                        val addr = addrs.nextElement()
                        if (addr is Inet4Address && !addr.isLoopbackAddress) {
                            return addr.hostAddress ?: "127.0.0.1"
                        }
                    }
                }
                "127.0.0.1"
            } catch (_: Exception) {
                "127.0.0.1"
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            activeServer?.stop()
            activeServer = null
            _state.value = LocalServerState.Stopped
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }

        val port = intent?.getIntExtra(EXTRA_PORT, 4100) ?: 4100
        ensureChannel()
        try {
            val lanIp = detectLanIp()
            val lanOrigin = "http://$lanIp:$port"
            val server = activeServer ?: LocalHarnessServer(
                store = InMemoryHubStore(),
                bindAddress = "0.0.0.0",
                requestedPort = port,
                originOverride = lanOrigin
            ).also {
                it.start()
                activeServer = it
            }
            val boundOrigin = "http://$lanIp:${server.port}"
            val pairCode = server.createPairCodeForAdmin()
            val pairUri = "harness://pair?origin=${java.net.URLEncoder.encode(boundOrigin, "UTF-8")}&code=$pairCode"
            _state.value = LocalServerState.Running(server.port, boundOrigin, pairUri)
            val notification = buildNotification(boundOrigin)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            _state.value = LocalServerState.Error(e.message ?: "Failed to start Android server")
            stopSelf()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        activeServer?.stop()
        activeServer = null
        _state.value = LocalServerState.Stopped
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(NotificationManager::class.java)
            mgr?.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Harness Server", NotificationManager.IMPORTANCE_LOW)
            )
        }
    }

    private fun buildNotification(origin: String): Notification {
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, HarnessServerService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("Harness server running")
            .setContentText("Control plane listening on $origin")
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .addAction(Notification.Action.Builder(null, "Stop", stopIntent).build())
            .setOngoing(true)
            .build()
    }
}
