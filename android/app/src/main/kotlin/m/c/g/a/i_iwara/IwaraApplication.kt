package m.c.g.a.i_iwara

import android.app.Application
import android.util.Log
import echproxy.Echproxy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File

/**
 * 内置 ECH 代理：App 启动时自动拉起 ech-proxy-go
 * 监听 127.0.0.1:8080（只本机可用）
 *
 * Flutter 侧 dio/图片经 CONNECT 隧道走本代理（DoH 干净解析去污染）；
 * media_kit 播放器走 path-prefix（Go 上游 ECH 直连，见 _toPlayerProxyUrl）
 */
class IwaraApplication : Application() {

    companion object {
        private const val TAG = "IwaraEchProxy"
        private const val LISTEN = "127.0.0.1:8080"

        @Volatile
        var proxyRunning: Boolean = false
            private set

        @Volatile
        var proxyStatus: String = "not started"
            private set

        /** DoH 端点：seed TXT 下发的 Cloudflare Gateway（海外干净、JSON 格式） */
        // DoH 端点不硬编码：传空给 Go，Go 同步拉种子 TXT 拿干净 DoH 再启动
        // （私人端点不进源码/APK；严禁先用基础 DoH，首请求会被污染）。
        private const val DOH = ""
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onCreate() {
        super.onCreate()
        startEchProxy()
    }

    /** 后台线程启动 ECH 代理（不能卡主线程） */
    private fun startEchProxy() {
        scope.launch {
            // ech-proxy-go 已移除 MITM：CONNECT 隧道零证书，
            // path-prefix 由 Go 做上游 ECH。首次启动 DoH/ECH 配置可能未就绪，
            // 失败重试两次（间隔 700ms），别一次失败就整会话没代理。
            var lastError: Throwable? = null
            for (attempt in 1..3) {
                try {
                    val cachePath = File(cacheDir, "ech-cache").absolutePath
                    Echproxy.start(LISTEN, DOH, cachePath, true) // noDowngrade: ECH 失败不降级明文 SNI
                    // Start 是异步拉起的：以 Go 侧 IsRunning 为准，别谎报运行中
                    // （端口被占时 ListenAndServe 会立刻失败）。
                    delay(300)
                    if (Echproxy.isRunning()) {
                        proxyRunning = true
                        proxyStatus = "running on $LISTEN"
                        Log.i(TAG, "ECH proxy started: $proxyStatus")
                        return@launch
                    }
                    lastError = IllegalStateException(Echproxy.lastStatus())
                } catch (e: Throwable) {
                    lastError = e
                }
                proxyRunning = false
                proxyStatus = "start failed (attempt $attempt): $lastError"
                Log.e(TAG, "ECH proxy $proxyStatus")
                if (attempt < 3) delay(700)
            }
        }
    }

    /** Flutter 查询代理状态 */
    fun getStatus(): Map<String, Any?> {
        // 状态以 Go 侧为准，本地标志只作兜底说明
        val running = try { Echproxy.isRunning() } catch (e: Throwable) { proxyRunning }
        proxyRunning = running
        return mapOf(
            "running" to running,
            "status" to if (running) "running on $LISTEN" else proxyStatus
        )
    }

    /** 开关代理（UI 调用） */
    fun toggleProxy() {
        if (proxyRunning) {
            stopProxy()
        } else {
            startEchProxy()
        }
    }

    fun isProxyRunning(): Boolean =
        try { Echproxy.isRunning() } catch (e: Throwable) { proxyRunning }

    fun proxyPort(): Int = LISTEN.substringAfterLast(':').toIntOrNull() ?: 8080

    /** Go 内部诊断日志 */
    fun diag(): String {
        return try {
            Echproxy.diagnostics()
        } catch (e: Throwable) {
            "diagnostics error: $e"
        }
    }

    private fun stopProxy() {
        scope.launch {
            try {
                Echproxy.stop()
                proxyRunning = false
                proxyStatus = "stopped"
                Log.i(TAG, "ECH proxy stopped")
            } catch (e: Throwable) {
                proxyStatus = "stop failed: $e"
            }
        }
    }
}