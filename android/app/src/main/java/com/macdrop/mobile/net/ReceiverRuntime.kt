package com.macdrop.mobile.net

import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

object MobileLog {
    fun write(message: String) {
        // 注意：小米/澎湃OS 的 logd 会过滤应用 Log.i，实测 Log.w 才能稳定落 logcat 供真机排障
        Log.w("MoonDropMobile", message)
    }
}

object ReceiverRuntime {
    @Volatile var port: Int = 0
    @Volatile var receiving: Boolean = false
    @Volatile var progress: Double = 0.0
    @Volatile var statusText: String = ""
    @Volatile var lastResult: String = ""
    @Volatile var advertising: Boolean = false
    @Volatile var advertiseError: String = ""
    /** 一次性提示（如「已信任 X，自动接收中」），界面显示过就清空 */
    @Volatile var notice: String = ""
    /** 界面是否在前台：前台用弹框确认，后台改用通知，避免同一件事提示两遍 */
    @Volatile var appVisible: Boolean = false
    /** 当前进程里前台接收服务实例是否存活（闹钟自检据此判断要不要拉起服务） */
    @Volatile var serviceRunning: Boolean = false
    /** 服务注册的同步自检入口：后台线程调用，包含 loopback 探测与必要的监听/广播修复 */
    @Volatile var serviceHealthCheck: (() -> Boolean)? = null

    /**
     * 每次有文件接收完成就 +1。
     *
     * 界面靠它判断「有没有新的接收」：只看 lastResult 的文案会在同名文件、
     * 同一条结果连发两次时漏刷新，事件计数不会。
     */
    val receivedRevision = java.util.concurrent.atomic.AtomicInteger(0)

    fun markReceived() {
        receivedRevision.incrementAndGet()
    }

    private val confirmations = ConcurrentHashMap<String, ReceiveConfirmation>()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    val pendingConfirmations: List<ReceiveConfirmation>
        get() = confirmations.values.sortedBy { it.batchID }

    fun addConfirmation(request: ReceiveConfirmation) {
        confirmations[request.batchID] = request
    }

    fun removeConfirmation(batchID: String) {
        confirmations.remove(batchID)
    }

    fun clearConfirmations() {
        confirmations.clear()
    }

    fun addListener(listener: () -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: () -> Unit) {
        listeners.remove(listener)
    }

    fun notifyChanged() {
        main.post { listeners.forEach { it() } }
    }
}
