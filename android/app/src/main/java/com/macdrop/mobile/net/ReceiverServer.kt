package com.macdrop.mobile.net

import com.macdrop.mobile.store.MediaStoreStore
import com.macdrop.mobile.store.ReceivedEntry
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

data class ReceiveConfirmation(
    val batchID: String,
    val senderName: String,
    val fileCount: Int,
    val totalBytes: Long,
    val firstName: String,
    /** 发送方的设备 ID；旧版本不发，这时只能按名字判断信任 */
    val senderID: String? = null
)

data class ReceiveProgress(val id: String, val name: String, val received: Long, val total: Long)
data class ReceiveStopped(val id: String, val name: String, val reason: String)

class ReceiverServer(
    private val store: MediaStoreStore,
    var deviceName: String,
    var deviceType: String = ""
) {
    private data class Begin(
        val id: String,
        val name: String,
        val path: String,
        val root: String,
        val total: Long,
        val batchID: String
    )

    private data class Batch(
        val confirmation: ReceiveConfirmation,
        var accepted: Boolean?,
        var touched: Long,
        val created: Long
    )

    private data class Entry(
        val file: File,
        val name: String,
        val path: String,
        val root: String,
        val total: Long,
        val batchID: String,
        val offsets: MutableSet<Long> = mutableSetOf(),
        var receivedBytes: Long = 0,
        var lastPercent: Int = -1,
        var lastActivity: Long = System.currentTimeMillis()
    )

    private val lock = Any()
    private val staging = ConcurrentHashMap<String, Entry>()
    private val pending = mutableMapOf<String, Begin>()
    private val batches = mutableMapOf<String, Batch>()
    /// 接收端主动取消后的传输 / 批次：后续请求返回 410
    private val cancelledTransfers = ConcurrentHashMap<String, Long>()
    private val cancelledBatches = ConcurrentHashMap<String, Long>()
    private var server: HttpServer? = null
    @Volatile private var stopped = false
    private val watchdog = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "macdrop-receive-watchdog").apply { isDaemon = true }
    }

    var onProgress: ((ReceiveProgress) -> Unit)? = null
    var onFinished: ((String, ReceivedEntry) -> Unit)? = null
    var onStopped: ((ReceiveStopped) -> Unit)? = null
    var onConfirm: ((ReceiveConfirmation) -> Unit)? = null
    var onConfirmationResolved: ((String) -> Unit)? = null
    /** 该发送方是否已被信任：信任时不弹确认框，直接接收 */
    var isTrusted: ((ReceiveConfirmation) -> Boolean)? = null
    /** 信任的设备发来文件、被直接接收时通知一次 */
    var onAutoAccepted: ((ReceiveConfirmation) -> Unit)? = null
    var port: Int = 0
        private set

    fun start(preferredPort: Int = 52345): Int {
        val http = HttpServer(preferredPort) { request -> route(request) }
        port = http.start()
        server = http
        watchdog.scheduleWithFixedDelay({ sweep() }, 5, 5, TimeUnit.SECONDS)
        return port
    }

    fun isRunning(): Boolean = server?.isRunning() == true

    fun stop() {
        stopped = true
        server?.stop()
        server = null
        watchdog.shutdownNow()
        staging.values.forEach { it.file.delete() }
        staging.clear()
        synchronized(lock) {
            pending.clear()
            batches.clear()
        }
        cancelledTransfers.clear()
        cancelledBatches.clear()
    }

    /** @return 本次是否真正完成了首次确认（重复点击或批次已失效返回 false；幂等，不允许已接受再翻成拒绝） */
    fun resolveConfirmation(batchID: String, accepted: Boolean): Boolean {
        val found = synchronized(lock) {
            val batch = batches[batchID] ?: return@synchronized false
            if (batch.accepted != null) return@synchronized false
            batch.accepted = accepted
            batch.touched = System.currentTimeMillis()
            true
        }
        MobileLog.write("确认结果批次 $batchID：accepted=$accepted，生效=$found")
        if (found && !stopped) onConfirmationResolved?.invoke(batchID)
        return found
    }

    /** 用户取消当前所有接收：删暂存、标记 410、通知界面 */
    fun cancelActiveReceives() {
        val now = System.currentTimeMillis()
        val stopped = mutableListOf<ReceiveStopped>()
        val entries = staging.entries.toList()
        for ((id, entry) in entries) {
            if (!staging.remove(id, entry)) continue
            cancelledTransfers[id] = now
            cancelledBatches[entry.batchID] = now
            entry.file.delete()
            stopped += ReceiveStopped(id, entry.name, "已取消接收")
        }
        if (stopped.isNotEmpty()) {
            MobileLog.write("用户取消接收（${stopped.size} 个文件）")
            stopped.forEach { onStopped?.invoke(it) }
        }
    }

    private fun route(request: HttpServer.Request): HttpServer.Response {
        if (stopped) return HttpServer.Response.text("接收服务已停止", 503)
        return when (request.method to request.path) {
            "GET" to "/macdrop/ping" -> HttpServer.Response.json(
                JSONObject().put("device", deviceName).put("version", 1)
                    .put("port", port).put("type", deviceType).toString()
            )
            "POST" to "/macdrop/begin" -> begin(request)
            "POST" to "/macdrop/chunk" -> chunk(request)
            "POST" to "/macdrop/finish" -> finish(request)
            "POST" to "/macdrop/abort" -> abort(request)
            "POST" to "/macdrop/quit" -> HttpServer.Response.text("仅桌面端支持", 403)
            else -> HttpServer.Response.text("未知接口", 404)
        }
    }

    private fun begin(request: HttpServer.Request): HttpServer.Response {
        val id = request.query["id"]
        val name = request.query["name"]
        val total = request.query["size"]?.toLongOrNull()
        if (id == null || name == null || total == null) return HttpServer.Response.text("缺少参数", 400)
        if (total < 0) return HttpServer.Response.text("文件大小无效", 400)
        if (staging.containsKey(id)) return HttpServer.Response.json("""{"ok":true}""")

        val batchID = request.query["batch"]?.ifBlank { id } ?: id
        val begin = Begin(
            id, name, request.query["path"] ?: "", request.query["root"] ?: "", total, batchID
        )
        val confirmation = ReceiveConfirmation(
            batchID = batchID,
            senderName = request.query["from"]?.ifBlank { "局域网设备" } ?: "局域网设备",
            fileCount = request.query["files"]?.toIntOrNull()?.coerceIn(1, 10_000) ?: 1,
            totalBytes = request.query["bytes"]?.toLongOrNull()?.coerceAtLeast(0L) ?: total,
            firstName = name,
            senderID = request.query["fromid"]?.ifBlank { null }
        )
        var response: HttpServer.Response
        var confirm: ReceiveConfirmation? = null
        var autoAccepted: ReceiveConfirmation? = null
        var started: ReceiveProgress? = null
        synchronized(lock) {
            if (cancelledBatches.containsKey(batchID) || cancelledTransfers.containsKey(id)) {
                return HttpServer.Response.text("接收方已取消接收", 410)
            }
            val batch = batches[batchID]
            val trusted = batch == null && isTrusted?.invoke(confirmation) == true
            when {
                batch?.accepted == false -> response = HttpServer.Response.text("对方已拒绝接收", 403)
                trusted -> {
                    // 已信任的设备：不弹框，直接建会话，发送端第一次 begin 就拿到 200
                    val now = System.currentTimeMillis()
                    batches[batchID] = Batch(confirmation, true, now, now)
                    response = createSessionLocked(begin).also { result ->
                        if (result.status == 200) started = ReceiveProgress(id, name, 0, total)
                    }
                    autoAccepted = confirmation
                }
                batch == null -> {
                    if (pending.size >= MAX_SESSIONS) {
                        response = HttpServer.Response.text("等待确认的传输过多", 429)
                    } else {
                        val now = System.currentTimeMillis()
                        batches[batchID] = Batch(confirmation, null, now, now)
                        pending[id] = begin
                        confirm = confirmation
                        response = pendingResponse()
                        MobileLog.write("收到接收请求：${confirmation.senderName}「$name」，等待确认（appVisible=${ReceiverRuntime.appVisible}）")
                    }
                }
                batch.accepted == null -> {
                    batch.touched = System.currentTimeMillis()
                    pending[id] = begin
                    response = pendingResponse()
                }
                else -> response = createSessionLocked(begin).also { result ->
                    if (result.status == 200) started = ReceiveProgress(id, name, 0, total)
                }
            }
        }
        autoAccepted?.let { onAutoAccepted?.invoke(it) }
        confirm?.let { onConfirm?.invoke(it) }
        started?.let { onProgress?.invoke(it) }
        return response
    }

    private fun createSessionLocked(begin: Begin): HttpServer.Response {
        if (staging.size >= MAX_SESSIONS) return HttpServer.Response.text("同时接收的文件过多", 429)
        if (begin.total > store.stagingDir.usableSpace) {
            return HttpServer.Response.text("接收设备剩余空间不足", 507)
        }
        val file = File(store.stagingDir, "${NetUtil.sanitizeName(begin.id)}__${NetUtil.sanitizeName(begin.name)}")
        if (file.exists()) file.delete()
        if (!file.createNewFile()) return HttpServer.Response.text("无法创建暂存文件", 500)
        staging[begin.id] = Entry(file, begin.name, begin.path, begin.root, begin.total, begin.batchID)
        pending.remove(begin.id)
        return HttpServer.Response.json("""{"ok":true}""")
    }

    private fun chunk(request: HttpServer.Request): HttpServer.Response {
        val id = request.query["id"]
        val offset = request.query["offset"]?.toLongOrNull()
        if (id == null || offset == null) return HttpServer.Response.text("缺少参数", 400)
        if (cancelledTransfers.containsKey(id)) {
            return HttpServer.Response.text("接收方已取消接收", 410)
        }
        val entry = staging[id]
        if (entry == null) {
            return if (cancelledTransfers.containsKey(id)) {
                HttpServer.Response.text("接收方已取消接收", 410)
            } else {
                HttpServer.Response.text("未知传输 ID", 404)
            }
        }
        synchronized(entry) {
            if (offset < 0 || offset % CHUNK_SIZE != 0L || offset >= entry.total) {
                return HttpServer.Response.text("分块偏移越界", 400)
            }
            val expected = minOf(CHUNK_SIZE.toLong(), entry.total - offset)
            if (request.body.size.toLong() != expected) {
                return HttpServer.Response.text("分块大小不符", 400)
            }
            return try {
                RandomAccessFile(entry.file, "rw").use { handle ->
                    handle.seek(offset)
                    handle.write(request.body)
                }
                if (entry.offsets.add(offset)) entry.receivedBytes += request.body.size
                entry.lastActivity = System.currentTimeMillis()
                val percent = ((entry.receivedBytes * 100) / entry.total).toInt().coerceIn(0, 100)
                if (entry.lastPercent != percent) {
                    entry.lastPercent = percent
                    onProgress?.invoke(ReceiveProgress(id, entry.name, entry.receivedBytes, entry.total))
                }
                HttpServer.Response.json("""{"ok":true}""")
            } catch (error: Exception) {
                HttpServer.Response.text(error.message ?: "写入失败", 500)
            }
        }
    }

    private fun finish(request: HttpServer.Request): HttpServer.Response {
        val id = request.query["id"] ?: return HttpServer.Response.text("缺少参数", 400)
        if (cancelledTransfers.containsKey(id)) {
            return HttpServer.Response.text("接收方已取消接收", 410)
        }
        val entry = synchronized(lock) { staging.remove(id) } ?: return if (cancelledTransfers.containsKey(id)) {
            HttpServer.Response.text("接收方已取消接收", 410)
        } else {
            HttpServer.Response.text("未知传输 ID", 404)
        }
        synchronized(entry) {
            if (entry.receivedBytes != entry.total || entry.file.length() != entry.total) {
                entry.file.delete()
                onStopped?.invoke(ReceiveStopped(id, entry.name, "文件不完整"))
                return HttpServer.Response.text("文件不完整：已收 ${entry.receivedBytes} / ${entry.total} 字节", 500)
            }
        }
        return try {
            val saved = store.save(entry.file, entry.name, entry.root, entry.path)
            entry.file.delete()
            onFinished?.invoke(id, saved)
            HttpServer.Response.json(JSONObject().put("ok", true)
                .put("path", saved.relativePath + saved.name).toString())
        } catch (error: Exception) {
            entry.file.delete()
            onStopped?.invoke(ReceiveStopped(id, entry.name, error.message ?: "保存失败"))
            HttpServer.Response.text(error.message ?: "保存失败", 500)
        }
    }

    private fun abort(request: HttpServer.Request): HttpServer.Response {
        val id = request.query["id"]
        val entry = id?.let { staging.remove(it) }
        if (entry != null) {
            entry.file.delete()
            onStopped?.invoke(ReceiveStopped(id, entry.name, "发送方已取消"))
        }
        return HttpServer.Response.json("""{"ok":true}""")
    }

    private fun sweep() {
        val now = System.currentTimeMillis()
        val stopped = mutableListOf<ReceiveStopped>()
        staging.values.forEach { entry ->
            if (now - entry.lastActivity > RECEIVE_IDLE_MS) {
                val id = staging.entries.firstOrNull { it.value === entry }?.key
                if (id != null && staging.remove(id, entry)) {
                    entry.file.delete()
                    stopped += ReceiveStopped(id, entry.name, "接收超时")
                }
            }
        }
        val expiredBatches = mutableListOf<String>()
        synchronized(lock) {
            // 发送端每 0.5 秒轮询一次：停止轮询 20 秒才过期，用户看弹窗期间不会被作废
            pending.entries.filter {
                val batch = batches[it.value.batchID]
                batch == null || now - batch.touched > CONFIRM_IDLE_TIMEOUT_MS || now - batch.created > CONFIRM_HARD_LIMIT_MS
            }
                .forEach { (id, begin) ->
                    pending.remove(id)
                    batches[begin.batchID]?.accepted = false
                    expiredBatches += begin.batchID
                }
            batches.entries.removeAll { (_, batch) ->
                batch.accepted != null && now - batch.created > BATCH_RETENTION_MS
            }
        }
        cancelledTransfers.entries.removeAll { now - it.value > CANCEL_RETENTION_MS }
        cancelledBatches.entries.removeAll { now - it.value > CANCEL_RETENTION_MS }
        stopped.forEach { onStopped?.invoke(it) }
        expiredBatches.distinct().forEach { onConfirmationResolved?.invoke(it) }
    }

    private fun pendingResponse() = HttpServer.Response(202, "application/json", """{"confirmation":true}""".toByteArray())

    companion object {
        private const val CHUNK_SIZE = 2 * 1024 * 1024
        private const val MAX_SESSIONS = 8
        private const val RECEIVE_IDLE_MS = 20_000L
        private const val CONFIRM_IDLE_TIMEOUT_MS = 20_000L
        private const val CONFIRM_HARD_LIMIT_MS = 600_000L
        private const val BATCH_RETENTION_MS = 600_000L
        private const val CANCEL_RETENTION_MS = 120_000L
    }
}
