package com.macdrop.mobile.net

import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

object MobileLog {
    fun write(message: String) {
        Log.i("MoonDropMobile", message)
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
