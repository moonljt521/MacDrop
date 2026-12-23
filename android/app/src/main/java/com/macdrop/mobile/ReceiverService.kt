package com.macdrop.mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import com.macdrop.mobile.net.MobileLog
import com.macdrop.mobile.net.ReceiveConfirmation
import com.macdrop.mobile.net.ReceiveProgress
import com.macdrop.mobile.net.ReceiverRuntime
import com.macdrop.mobile.net.ReceiverServer
import com.macdrop.mobile.net.SubnetScan
import com.macdrop.mobile.store.GallerySettings
import com.macdrop.mobile.store.MediaStoreStore
import com.macdrop.mobile.store.TrustStore
import com.macdrop.mobile.ui.MoonPrefs
import com.macdrop.mobile.ui.MoonStrings
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 前台服务：应用切到后台/锁屏后仍能继续接收文件。
 *
 * 关键设计：
 * - 用 connectedDevice 类型（局域网设备互联，已声明 CHANGE_WIFI_MULTICAST_STATE 满足前置条件），
 *   避开 dataSync 在 Android 15+ 上「后台累计 6 小时即超时、不打开前台就不准再启动」的限制。
 * - MulticastLock、NSD 注册、网络变化重广播、loopback 健康检查都由 Service 自己持有与维护，
 *   不再依赖 MainActivity 的存活——Activity 被划掉/回收时接收链路不受影响。
 * - 配合 KeepAliveReceiver 的系统闹钟心跳：进程被 ROM 冻结时由闹钟把进程解冻，在这里验证
 *   127.0.0.1 的 HTTP 接口真的能回包，坏了自动重建监听与广播。
 */
class ReceiverService : Service() {

    @Volatile private var server: ReceiverServer? = null
    private val serverLock = Any()
    @Volatile private var preferredBindPort = PREFERRED_PORT
    private lateinit var store: MediaStoreStore

    private var nsd: NsdManager? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var advertiseGeneration = 0
    private var registerAttempts = 0
    private var sameNameFailures = 0
    private var baseName = ""
    private var instanceSuffix = 0
    @Volatile private var lastAdvertiseAt = 0L
    private var silentCheckAttempts = 0
    private val multicastLockLock = Any()
    @Volatile private var foregroundStarted = false
    private var lastNetworkReregisterAt = 0L
    private var advertiseRunnable: Runnable? = null
    private var silentCheckRunnable: Runnable? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val activeLock = Any()
    private val active = mutableMapOf<String, ReceiveProgress>()

    private var multicastLock: WifiManager.MulticastLock? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastLocalIpsKey = ""
    private val healthExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "macdrop-service-health").apply { isDaemon = true }
    }
    private val healthRunning = AtomicBoolean(false)
    private val healthCheckDelegate: () -> Boolean = { performHealthCheckSync() }
    private var lastHealthTickElapsed = 0L
    private var lastServerRestartAt = 0L
    @Volatile private var destroyed = false

    override fun onCreate() {
        super.onCreate()
        MoonPrefs.init(this)
        MoonStrings.language = MoonPrefs.language

        ensureNotificationChannels(this)
        if (!startForegroundCompat(buildNotification(0))) {
            // 无法进入前台却继续活着，会被系统按 FGS 契约延迟判 RemoteServiceException / ANR
            MobileLog.write("无法进入前台状态，立即 stopSelf 避免系统超时强杀")
            stopSelf()
            return
        }
        foregroundStarted = true

        store = MediaStoreStore(this)
        try {
            store.cleanupStaging()
            startServerLocked()
        } catch (error: Exception) {
            MobileLog.write("首次启动接收监听失败：$error")
            stopSelf()
            return
        }
        ReceiverRuntime.serviceRunning = true
        ReceiverRuntime.serviceHealthCheck = healthCheckDelegate
        ensureMulticastLock()
        observeNetwork()
        KeepAliveScheduler.ensureScheduled(this)
        lastHealthTickElapsed = SystemClock.elapsedRealtime()
        mainHandler.postDelayed(healthTick, HEALTH_TICK_INTERVAL_MS)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (destroyed) return START_STICKY
        if (!foregroundStarted) {
            // 仅在尚未进入前台时才 promote；已经前台的服务不重复 startForeground（避免再次触发后台启动限制）
            if (!startForegroundCompat(buildNotification(ReceiverRuntime.port))) {
                MobileLog.write("服务尚未进入前台且 promote 失败，立即 stopSelf")
                stopSelf()
                return START_NOT_STICKY
            }
            foregroundStarted = true
        } else {
            updateForegroundNotification(ReceiverRuntime.port)
        }
        ensureMulticastLock()

        when (intent?.action) {
            ACTION_READVERTISE -> {
                server?.deviceName = DeviceIdentity.name(this)
                reregister()
            }
            ACTION_CONFIRM_ACCEPT, ACTION_CONFIRM_REJECT -> {
                val batchID = intent.getStringExtra(EXTRA_BATCH_ID)
                if (!batchID.isNullOrEmpty()) {
                    val applied = server?.resolveConfirmation(
                        batchID, intent.action == ACTION_CONFIRM_ACCEPT
                    ) == true
                    if (!applied) {
                        MobileLog.write("确认指令到达时批次已处理或已失效：$batchID")
                    }
                    // 通知上的按钮不受 setAutoCancel 影响；无论本次是否生效都主动清理 UI 状态并撤通知
                    ReceiverRuntime.removeConfirmation(batchID)
                    syncConfirmationNotification(this)
                    ReceiverRuntime.notifyChanged()
                }
            }
            ACTION_CANCEL_RECEIVE -> {
                server?.cancelActiveReceives()
            }
            ACTION_KEEPALIVE_TICK -> {
                KeepAliveScheduler.ensureScheduled(this)
                runHealthCheckAsync()
            }
            ACTION_RECOVER_SERVER -> {
                MobileLog.write("收到 RECOVER_SERVER 指令，检查并恢复接收链路")
                KeepAliveScheduler.ensureScheduled(this)
                runHealthCheckAsync()
            }
            else -> {
                // Activity 或 START_STICKY 重启带进来的普通启动：确保服务与保活闹钟都在
                KeepAliveScheduler.ensureScheduled(this)
                runHealthCheckAsync()
            }
        }
        return START_STICKY
    }

    private fun startForegroundCompat(notification: Notification): Boolean {
        return try {
            // connectedDevice 前置条件已在 Manifest 声明（CHANGE_WIFI_MULTICAST_STATE）
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            )
            true
        } catch (error: Exception) {
            MobileLog.write("connectedDevice 类型 startForeground 失败：$error")
            false
        }
    }

    private fun updateForegroundNotification(port: Int) {
        try {
            getSystemService(NotificationManager::class.java)
                ?.notify(NOTIFICATION_ID, buildNotification(port))
        } catch (_: Exception) {
        }
    }

    /** 创建或重建 HTTP 接收服务（调用方需持有 serverLock 或通过 mainHandler 串行进入） */
    private fun startServerLocked(): Int = synchronized(serverLock) {
        server?.let { old ->
            try {
                old.stop()
            } catch (_: Exception) {
            }
        }
        server = null
        silentCheckAttempts = 0
        val preferred = if (preferredBindPort > 0) preferredBindPort else PREFERRED_PORT
        val receiver = ReceiverServer(store, DeviceIdentity.name(this), DeviceIdentity.type(this))
        attachCallbacks(receiver)
        val actualPort = try {
            receiver.start(preferred)
        } catch (error: Exception) {
            try {
                receiver.stop()
            } catch (_: Exception) {
            }
            throw error
        }
        server = receiver
        preferredBindPort = actualPort
        ReceiverRuntime.port = actualPort
        ReceiverRuntime.notifyChanged()
        MobileLog.write("接收服务监听 $actualPort（connectedDevice）")
        updateForegroundNotification(actualPort)
        advertise(actualPort)
        actualPort
    }

    private fun attachCallbacks(receiver: ReceiverServer) {
        // 所有回调都校验来源仍是当前实例 server，旧 server 的迟到回调绝不能污染新实例状态
        receiver.isTrusted = isTrusted@{ confirmation ->
            if (destroyed || server !== receiver) return@isTrusted false
            TrustStore.isTrusted(this, confirmation.senderID, confirmation.senderName)
        }
        receiver.onAutoAccepted = autoAccepted@{ confirmation ->
            if (destroyed || server !== receiver) return@autoAccepted
            MobileLog.write("已信任 ${confirmation.senderName}，自动接收")
            ReceiverRuntime.notice = MoonStrings.f("已信任 %s，自动接收中", confirmation.senderName)
            ReceiverRuntime.notifyChanged()
        }
        receiver.onProgress = progressCallback@{ progress ->
            if (destroyed || server !== receiver) return@progressCallback
            synchronized(activeLock) { active[progress.id] = progress }
            publishReceiveState()
        }
        receiver.onFinished = finished@{ id, entry ->
            if (destroyed || server !== receiver) return@finished
            synchronized(activeLock) { active.remove(id) }
            publishReceiveState()
            ReceiverRuntime.lastResult = if (GallerySettings.isInGallery(entry.relativePath)) {
                MoonStrings.f("已接收并存入相册：%s", entry.name)
            } else {
                MoonStrings.f("已接收：%s", entry.name)
            }
            // 事件计数比结果文案更可靠：同名文件连发时界面也能立刻刷新
            ReceiverRuntime.markReceived()
            ReceiverRuntime.notifyChanged()
            // 不在前台时补一条通知：用户能直接看到收完了，点进去就是传输记录
            if (!ReceiverRuntime.appVisible) showReceivedNotification(this, entry.name)
        }
        receiver.onStopped = stoppedCallback@{ stopped ->
            if (destroyed || server !== receiver) return@stoppedCallback
            synchronized(activeLock) { active.remove(stopped.id) }
            publishReceiveState()
            ReceiverRuntime.lastResult = when (stopped.reason) {
                "已取消接收" -> MoonStrings.f("已取消接收：%s", stopped.name)
                "发送方已取消" -> MoonStrings.f("发送方已取消接收：%s", stopped.name)
                else -> MoonStrings.f("%s：%s", MoonStrings.t(stopped.reason), stopped.name)
            }
            ReceiverRuntime.notifyChanged()
        }
        receiver.onConfirm = confirm@{ confirmation ->
            if (destroyed || server !== receiver) return@confirm
            ReceiverRuntime.addConfirmation(confirmation)
            // 前台交给弹框，后台交给通知；状态切换（如弹框期间切后台）统一由 sync 兜底
            syncConfirmationNotification(this)
            ReceiverRuntime.notifyChanged()
        }
        receiver.onConfirmationResolved = resolved@{ batchID ->
            if (destroyed || server !== receiver) return@resolved
            ReceiverRuntime.removeConfirmation(batchID)
            syncConfirmationNotification(this)
            ReceiverRuntime.notifyChanged()
        }
    }

    /** 必须在主线程执行的监听重建（不能在健康检查线程直接改 UI 状态/NSD） */
    private fun rebuildServerOnMain(reason: String) {
        if (destroyed) return
        val now = System.currentTimeMillis()
        if (now - lastServerRestartAt < MIN_SERVER_RESTART_INTERVAL_MS) {
            MobileLog.write("距离上次重建不足 ${MIN_SERVER_RESTART_INTERVAL_MS}ms，暂缓重复重建")
            return
        }
        lastServerRestartAt = now
        MobileLog.write("重建接收服务：$reason")
        synchronized(activeLock) { active.clear() }
        ReceiverRuntime.receiving = false
        publishReceiveState()
        // 旧 server 的 batches 已随 stop 清空，必须同步清掉 Runtime 里的待确认项，否则旧弹框/通知成僵尸
        ReceiverRuntime.clearConfirmations()
        syncConfirmationNotification(this)
        try {
            startServerLocked()
        } catch (error: Exception) {
            MobileLog.write("重建接收服务失败：$error")
        }
        ReceiverRuntime.notifyChanged()
    }

    private val healthTick = object : Runnable {
        override fun run() {
            if (destroyed) return
            val nowElapsed = SystemClock.elapsedRealtime()
            val gap = nowElapsed - lastHealthTickElapsed
            lastHealthTickElapsed = nowElapsed
            // 45 秒一次的心跳若隔了很久才跑，说明进程被冻结/休眠过；前台交互时正常调度不该这么久
            if (gap > HEALTH_TICK_STALL_THRESHOLD_MS && !ReceiverRuntime.appVisible) {
                KeepAliveSettings.noteStallNow(this@ReceiverService)
                MobileLog.write("服务内看门狗间隔 ${gap}ms，检测到后台进程曾被冻结/暂停")
            }
            ensureMulticastLock()
            runHealthCheckAsync()
            mainHandler.postDelayed(this, HEALTH_TICK_INTERVAL_MS)
        }
    }

    private fun runHealthCheckAsync() {
        if (destroyed || !healthRunning.compareAndSet(false, true)) return
        try {
            healthExecutor.execute {
                try {
                    performHealthCheckSync()
                } catch (error: Exception) {
                    MobileLog.write("服务健康检查异常：$error")
                } finally {
                    healthRunning.set(false)
                }
            }
        } catch (error: Exception) {
            healthRunning.set(false)
            if (!destroyed) MobileLog.write("提交健康检查失败：$error")
        }
    }

    /**
     * 完整自检：可在任意后台线程同步调用（调用方需保证进程处于未冻结窗口，如闹钟广播 goAsync 期间）。
     * 端口探测失败时在主线程重建 server 并用 latch 等待完成；若已在主线程调用则直接执行，避免自等死锁。
     */
    private fun performHealthCheckSync(): Boolean {
        if (destroyed) return false
        ensureMulticastLock()

        // 单次预算收紧（connect 600ms + read 800ms），失败再短间隔复测一次确认，避免把调度抖动误判成死监听
        val firstPort = server?.port ?: 0
        val firstRunning = server?.isRunning() == true
        var healthy = firstRunning && firstPort > 0 &&
            ReceiverHealth.probeLoopback(firstPort, 600, 800)
        if (!healthy) {
            try {
                Thread.sleep(200L)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return false
            }
            if (destroyed) return false
            val retryPort = server?.port ?: 0
            val retryRunning = server?.isRunning() == true
            healthy = retryRunning && retryPort > 0 &&
                ReceiverHealth.probeLoopback(retryPort, 600, 800)
        }

        if (!healthy) {
            val port = server?.port ?: 0
            val hasActiveTransfers = synchronized(activeLock) { active.isNotEmpty() }
            if (hasActiveTransfers) {
                // 正在收文件的会话不杀（误杀会删暂存文件并让 Mac 分块 404）；真坏了会由 20s 空闲超时回收后再修
                MobileLog.write("端口探测未通过但当前有活跃接收会话，暂不重建监听（port=$port）")
                return false
            }
            val reason = "loopback 两次探测均无响应（port=$port）"
            if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) {
                rebuildServerOnMain(reason)
            } else {
                val latch = java.util.concurrent.CountDownLatch(1)
                mainHandler.post {
                    try {
                        rebuildServerOnMain(reason)
                    } finally {
                        latch.countDown()
                    }
                }
                val completed = try {
                    latch.await(3, java.util.concurrent.TimeUnit.SECONDS)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    false
                }
                if (!completed) {
                    MobileLog.write("主线程重建监听等待超时（3s），本次返回未恢复")
                    return false
                }
            }
            // 复测新端口确认真的恢复，而不是只看 socket 处于 listen
            val rebuiltPort = server?.port ?: 0
            return !destroyed && rebuiltPort > 0 &&
                server?.isRunning() == true &&
                ReceiverHealth.probeLoopback(rebuiltPort, 500, 700)
        }

        val quietFor = System.currentTimeMillis() - lastAdvertiseAt
        if (!ReceiverRuntime.advertising && quietFor > NSD_STALL_RETRY_AFTER_MS) {
            val task = Runnable {
                if (!destroyed && !ReceiverRuntime.advertising && registrationListener == null) {
                    MobileLog.write("广播长时间未上线，健康检查触发重注册")
                    reregister()
                }
            }
            if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) task.run()
            else mainHandler.post(task)
        }
        return true
    }

    private fun ensureMulticastLock() {
        synchronized(multicastLockLock) {
            if (destroyed || multicastLock?.isHeld == true) return
            try {
                val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val lock = wifi.createMulticastLock("macdrop-receiver-mdns").apply {
                    setReferenceCounted(false)
                }
                lock.acquire()
                if (destroyed) {
                    runCatching { lock.release() }
                    return
                }
                multicastLock = lock
                MobileLog.write("接收服务已持有组播锁（不随 Activity 释放）")
            } catch (error: Exception) {
                MobileLog.write("组播锁获取失败：$error")
            }
        }
    }

    private fun releaseMulticastLock() {
        synchronized(multicastLockLock) {
            try {
                if (multicastLock?.isHeld == true) multicastLock?.release()
            } catch (_: Exception) {
            }
            multicastLock = null
        }
    }

    private fun observeNetwork() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            lastLocalIpsKey = SubnetScan.localIPv4s().sorted().joinToString(",")
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    // 刚启动时已经 advertise 过，避免紧接着重复重注册引起列表抖动
                    if (System.currentTimeMillis() - lastAdvertiseAt < 5_000L) return
                    scheduleNetworkReregister("网络可用")
                }

                override fun onLinkPropertiesChanged(
                    network: Network,
                    linkProperties: android.net.LinkProperties
                ) {
                    val ips = SubnetScan.localIPv4s().sorted().joinToString(",")
                    if (ips != lastLocalIpsKey) {
                        lastLocalIpsKey = ips
                        scheduleNetworkReregister("本机 IP 变化：$ips")
                    }
                }

                override fun onLost(network: Network) {
                    lastLocalIpsKey = SubnetScan.localIPv4s().sorted().joinToString(",")
                }
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                .build()
            cm.registerNetworkCallback(request, callback)
            networkCallback = callback
        } catch (error: Exception) {
            MobileLog.write("注册网络监听失败：$error")
        }
    }

    private fun scheduleNetworkReregister(reason: String) {
        mainHandler.post {
            if (destroyed) return@post
            val now = System.currentTimeMillis()
            if (now - lastNetworkReregisterAt < 2_000L) return@post
            lastNetworkReregisterAt = now
            MobileLog.write("$reason，重新广播接收服务")
            reregister()
        }
    }

    private val transferWakeLockLock = Any()
    private var transferWakeLock: PowerManager.WakeLock? = null
    private var transferWakeLockAcquiredAt = 0L

    /** 只在真正收文件的会话存在时持有 PARTIAL_WAKE_LOCK（防传输途中 CPU 深睡），空闲立即释放；进度回调顺带续期 */
    private fun updateTransferWakeLock(hasActiveTransfers: Boolean) {
        synchronized(transferWakeLockLock) {
            if (!hasActiveTransfers || destroyed) {
                if (transferWakeLock?.isHeld == true) {
                    runCatching { transferWakeLock?.release() }
                }
                transferWakeLock = null
                return
            }
            val now = SystemClock.elapsedRealtime()
            if (transferWakeLock?.isHeld == true &&
                now - transferWakeLockAcquiredAt < TRANSFER_WAKELOCK_RENEW_AFTER_MS
            ) return
            if (transferWakeLock?.isHeld == true) {
                runCatching { transferWakeLock?.release() }
            }
            runCatching {
                val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                transferWakeLock = pm.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK, "MoonDrop:ActiveTransfer"
                ).apply {
                    setReferenceCounted(false)
                    acquire(10 * 60_000L)
                }
                transferWakeLockAcquiredAt = now
            }
        }
    }

    private fun publishReceiveState() {
        val sessions = synchronized(activeLock) { active.values.toList() }
        updateTransferWakeLock(sessions.isNotEmpty())
        val received = sessions.sumOf { it.received }
        val total = sessions.sumOf { it.total }
        val fraction = if (total > 0) received.toDouble() / total else if (sessions.isEmpty()) 1.0 else 0.0
        ReceiverRuntime.receiving = sessions.isNotEmpty()
        ReceiverRuntime.progress = fraction.coerceIn(0.0, 1.0)
        ReceiverRuntime.statusText = if (sessions.isEmpty()) "" else {
            val detail = if (sessions.size == 1) sessions.first().name else MoonStrings.f("%d 个文件", sessions.size)
            MoonStrings.f("接收中 %d%% · %s", (ReceiverRuntime.progress * 100).toInt(), detail)
        }
        ReceiverRuntime.notifyChanged()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 用户划掉最近任务卡片：保留前台服务继续收，同时确保下一次闹钟自检已排上
        KeepAliveScheduler.ensureScheduled(this)
        super.onTaskRemoved(rootIntent)
    }

    /** Android 15+ 前台服务超时回调（connectedDevice 正常不会触发，兜底防 RemoteServiceException 闪退） */
    override fun onTimeout(startId: Int, fgsType: Int) {
        MobileLog.write("收到前台服务超时回调（type=$fgsType），立即停止服务避免系统强杀崩溃")
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        stopSelf()
    }

    override fun onDestroy() {
        destroyed = true
        ReceiverRuntime.serviceRunning = false
        if (ReceiverRuntime.serviceHealthCheck === healthCheckDelegate) {
            ReceiverRuntime.serviceHealthCheck = null
        }
        updateTransferWakeLock(false)
        mainHandler.removeCallbacksAndMessages(null)
        healthExecutor.shutdownNow()
        releaseMulticastLock()

        networkCallback?.let { callback ->
            try {
                (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager)
                    .unregisterNetworkCallback(callback)
            } catch (_: Exception) {
            }
        }
        networkCallback = null

        val listener = registrationListener
        registrationListener = null
        if (listener != null) {
            try {
                nsd?.unregisterService(listener)
            } catch (_: Exception) {
            }
        }

        server?.stop()
        server = null
        ReceiverRuntime.receiving = false
        ReceiverRuntime.statusText = ""
        ReceiverRuntime.port = 0
        ReceiverRuntime.advertising = false
        foregroundStarted = false
        ReceiverRuntime.clearConfirmations()
        getSystemService(NotificationManager::class.java).cancel(CONFIRM_NOTIFICATION_ID)
        ReceiverRuntime.notifyChanged()
        super.onDestroy()
    }

    // MARK: - NSD 广播（带过期回调隔离与自愈重试）

    private fun advertise(port: Int) {
        if (destroyed) return
        val manager = nsd ?: (getSystemService(Context.NSD_SERVICE) as NsdManager).also { nsd = it }
        val desired = DeviceIdentity.name(this)
        // 只有用户真改名才清掉后缀；重连/重试要保留已经避过撞车的那个名字
        if (desired != baseName) {
            baseName = desired
            instanceSuffix = 0
        }
        val instanceName = serviceInstanceName(
            if (instanceSuffix == 0) baseName else "$baseName ($instanceSuffix)"
        )
        val info = NsdServiceInfo().apply {
            serviceName = instanceName
            serviceType = SERVICE_TYPE
            this.port = port
            setAttribute("id", DeviceIdentity.id(this@ReceiverService))
            setAttribute("type", DeviceIdentity.type(this@ReceiverService))
        }
        val generation = ++advertiseGeneration
        lastAdvertiseAt = System.currentTimeMillis()
        // 注意：NsdManager 的回调派发自其内部 HandlerThread，不在主线程！
        // 全部 post 回 mainHandler，并在 posted 块内做身份检查，保证 NSD 状态只在主线程读写。
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                val selfListener = this
                mainHandler.post {
                    if (destroyed || registrationListener !== selfListener) return@post
                    silentCheckRunnable?.let { mainHandler.removeCallbacks(it) }
                    silentCheckRunnable = null
                    advertiseRunnable?.let { mainHandler.removeCallbacks(it) }
                    advertiseRunnable = null
                    registerAttempts = 0
                    silentCheckAttempts = 0
                    sameNameFailures = 0
                    ReceiverRuntime.advertising = true
                    ReceiverRuntime.advertiseError = ""
                    ReceiverRuntime.notifyChanged()
                    MobileLog.write("广播成功：${serviceInfo.serviceName} :$port")
                }
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                val selfListener = this
                mainHandler.post {
                    if (destroyed || registrationListener !== selfListener) return@post
                    MobileLog.write("广播失败：$errorCode")
                    // NSD 失败回调发出前系统侧已移除该 listener，这里只需清本地引用，不要再 unregisterService
                    registrationListener = null
                    ReceiverRuntime.advertising = false
                    ReceiverRuntime.advertiseError = describeFailure(errorCode)
                    ReceiverRuntime.notifyChanged()
                    // 同一个名字连失败两次，几乎一定是网段里已有同名实例（第二台会永远隐身）
                    sameNameFailures++
                    if (sameNameFailures >= 2) {
                        instanceSuffix++
                        sameNameFailures = 0
                        MobileLog.write("广播名「$baseName」被占用，改用「$baseName ($instanceSuffix)」重试")
                    }
                    retryRegister(port)
                }
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                val selfListener = this
                mainHandler.post {
                    if (registrationListener !== selfListener) return@post
                    registrationListener = null
                    ReceiverRuntime.advertising = false
                    ReceiverRuntime.notifyChanged()
                    if (!destroyed) {
                        MobileLog.write("广播被系统注销，自动重新注册")
                        scheduleAdvertise(ReceiverRuntime.port.coerceAtLeast(port), REREGISTER_DELAY_MS)
                    }
                }
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                val selfListener = this
                mainHandler.post {
                    if (registrationListener !== selfListener) return@post
                    MobileLog.write("撤销广播失败：$errorCode，重新发起注册")
                    registrationListener = null
                    ReceiverRuntime.advertising = false
                    if (!destroyed) {
                        scheduleAdvertise(ReceiverRuntime.port.coerceAtLeast(port), REREGISTER_DELAY_MS)
                    }
                }
            }
        }
        registrationListener = listener
        try {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (error: Exception) {
            MobileLog.write("registerService 异常：$error")
            if (registrationListener === listener) {
                registrationListener = null
                ReceiverRuntime.advertising = false
                retryRegister(port)
            }
            return
        }
        // 有些系统（定制 ROM、模拟器）注册成功却不回调，12 秒后自己再注册一次；连续静默最多补 2 次防无限循环
        if (silentCheckAttempts < 2) {
            silentCheckRunnable?.let { mainHandler.removeCallbacks(it) }
            val check = Runnable {
                if (!destroyed &&
                    generation == advertiseGeneration &&
                    registrationListener === listener &&
                    !ReceiverRuntime.advertising
                ) {
                    silentCheckAttempts++
                    MobileLog.write("广播状态未确认，重新注册一次（第 $silentCheckAttempts 次补发）")
                    reregister()
                }
            }
            silentCheckRunnable = check
            mainHandler.postDelayed(check, SILENT_REGISTER_CHECK_MS)
        }
    }

    private fun scheduleAdvertise(port: Int, delayMs: Long) {
        if (destroyed || port <= 0) return
        advertiseRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            advertiseRunnable = null
            if (!destroyed && registrationListener == null) advertise(port)
        }
        advertiseRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs)
    }

    private fun retryRegister(port: Int) {
        if (destroyed) return
        // 达到单次退避上限后保持 60s 一次继续重试，绝不永久放弃（切网恢复后仍能自动上线）
        val nextAttempt = (registerAttempts + 1).coerceAtMost(MAX_REGISTER_ATTEMPTS)
        val delay = REGISTER_BACKOFF_MS[(nextAttempt - 1).coerceIn(0, REGISTER_BACKOFF_MS.lastIndex)]
        registerAttempts = nextAttempt
        MobileLog.write("${delay}ms 后重新广播（第 $nextAttempt 档）")
        scheduleAdvertise(port, delay)
    }

    /** 撤掉旧注册，随后用当前名字与端口重新注册 */
    private fun reregister() {
        if (destroyed) return
        silentCheckRunnable?.let { mainHandler.removeCallbacks(it) }
        silentCheckRunnable = null
        advertiseRunnable?.let { mainHandler.removeCallbacks(it) }
        advertiseRunnable = null
        val listener = registrationListener
        registrationListener = null
        if (listener != null) {
            try {
                nsd?.unregisterService(listener)
            } catch (_: Exception) {
            }
        }
        sameNameFailures = 0
        ReceiverRuntime.advertising = false
        ReceiverRuntime.notifyChanged()
        val port = server?.port ?: ReceiverRuntime.port
        if (port > 0) {
            scheduleAdvertise(port, REREGISTER_DELAY_MS)
        }
    }

    private fun buildNotification(port: Int): Notification {
        val intent = Intent(this, MainActivity::class.java)
        val pending = PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val text = if (port > 0) {
            MoonStrings.f("监听端口 %d · 等待接收文件", port)
        } else {
            MoonStrings.t("等待局域网内的设备发送文件")
        }
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_moondrop)
            .setContentTitle(MoonStrings.t("MoonDrop 正在接收文件"))
            .setContentText(text)
            .setContentIntent(pending)
            .setOngoing(true)
            .build()
    }

    /**
     * mDNS 实例名规范：最长 63 字节（UTF-8），且不能含空格等控制字符。
     * Build.MODEL 常常带空格（"Pixel 8 Pro"），不处理的话 NSD 注册可能直接失败，
     * 那台设备就会在所有别的设备列表里彻底隐身。
     */
    private fun serviceInstanceName(desired: String): String {
        val cleaned = desired.replace(Regex("[\\s\\p{Cntrl}]"), "_")
            .trim('_')
            .ifEmpty { "MoonDrop" }
        var bytes = 0
        val builder = StringBuilder()
        for (ch in cleaned) {
            val size = ch.toString().toByteArray(Charsets.UTF_8).size
            if (bytes + size > 60) break
            bytes += size
            builder.append(ch)
        }
        return builder.toString().ifEmpty { "MoonDrop" }
    }

    /** 把 NsdManager 的失败码翻译成人话，直接显示在「本机」卡片上 */
    private fun describeFailure(errorCode: Int): String = when (errorCode) {
        NsdManager.FAILURE_ALREADY_ACTIVE -> MoonStrings.t("注册失败：服务名已被占用（会自动换个名字重试）")
        NsdManager.FAILURE_BAD_PARAMETERS -> MoonStrings.t("注册失败：参数不合法（服务名可能含不支持的字符）")
        NsdManager.FAILURE_INTERNAL_ERROR -> MoonStrings.t("注册失败：系统内部错误")
        NsdManager.FAILURE_MAX_LIMIT -> MoonStrings.t("注册失败：超过系统上限")
        NsdManager.FAILURE_OPERATION_NOT_RUNNING -> MoonStrings.t("注册失败：操作未在运行")
        else -> MoonStrings.f("注册失败：代码 %d", errorCode)
    }

    companion object {
        private const val CHANNEL_ID = "macdrop_receive"
        private const val CONFIRM_CHANNEL_ID = "macdrop_receive_confirmation_v2"
        private const val DONE_CHANNEL_ID = "macdrop_receive_done_v2"
        private val VIBRATE_PATTERN = longArrayOf(0, 260, 160, 260)
        private const val NOTIFICATION_ID = 1
        private const val CONFIRM_NOTIFICATION_ID = 2
        private const val RECEIVED_NOTIFICATION_ID = 3
        private const val PREFERRED_PORT = 52345
        private const val SERVICE_TYPE = "_macdrop._tcp"
        private const val MAX_REGISTER_ATTEMPTS = 6
        private const val REREGISTER_DELAY_MS = 700L
        private const val SILENT_REGISTER_CHECK_MS = 12_000L
        private const val HEALTH_TICK_INTERVAL_MS = 45_000L
        private const val HEALTH_TICK_STALL_THRESHOLD_MS = 100_000L
        private const val NSD_STALL_RETRY_AFTER_MS = 180_000L
        private const val MIN_SERVER_RESTART_INTERVAL_MS = 15_000L
        private const val TRANSFER_WAKELOCK_RENEW_AFTER_MS = 8 * 60_000L
        private val REGISTER_BACKOFF_MS = longArrayOf(2_000L, 5_000L, 10_000L, 20_000L, 30_000L, 60_000L)

        private fun ensureNotificationChannels(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, MoonStrings.t("文件接收"), NotificationManager.IMPORTANCE_LOW)
            )
            // 确认与完成都要能「浮出来」：通道参数创建后固化，改配置必须换通道 id
            manager.createNotificationChannel(alertChannel(context, CONFIRM_CHANNEL_ID, MoonStrings.t("接收确认")))
            manager.createNotificationChannel(alertChannel(context, DONE_CHANNEL_ID, MoonStrings.t("接收完成")))
            manager.deleteNotificationChannel("macdrop_receive_confirmation")
            manager.deleteNotificationChannel("macdrop_receive_done")
        }

        private fun alertChannel(context: Context, id: String, name: String): NotificationChannel =
            NotificationChannel(id, name, NotificationManager.IMPORTANCE_HIGH).apply {
                description = MoonStrings.t("需要确认或已接收文件时提醒")
                setSound(
                    android.media.RingtoneManager.getDefaultUri(android.media.RingtoneManager.TYPE_NOTIFICATION),
                    android.media.AudioAttributes.Builder()
                        .setUsage(android.media.AudioAttributes.USAGE_NOTIFICATION)
                        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                enableVibration(true)
                vibrationPattern = VIBRATE_PATTERN
                enableLights(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                setShowBadge(true)
            }

        /**
         * 同步「后台确认通知」与当前未确认批次：
         * - 前台可见：撤掉通知，交给界面弹框；
         * - 后台且还有待确认批次：确保第一条批次有通知（覆盖「弹框还没点就被切后台、通知又没发」的黑洞）；
         * - 没有待确认批次：撤掉通知。
         */
        @JvmStatic
        fun syncConfirmationNotification(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (ReceiverRuntime.appVisible) {
                manager.cancel(CONFIRM_NOTIFICATION_ID)
                return
            }
            val next = ReceiverRuntime.pendingConfirmations.firstOrNull()
            if (next == null) {
                manager.cancel(CONFIRM_NOTIFICATION_ID)
                return
            }
            if (!manager.areNotificationsEnabled()) {
                MobileLog.write("通知权限被关闭，后台确认通知无法弹出（可在设置允许通知，或信任发送设备自动接收）")
                return
            }
            val channel = manager.getNotificationChannel(CONFIRM_CHANNEL_ID)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                MobileLog.write("「接收确认」通知通道被禁用，通知可能无法提醒")
            }
            ensureNotificationChannels(context)
            manager.notify(CONFIRM_NOTIFICATION_ID, buildConfirmationNotification(context, next))
        }

        private fun buildConfirmationNotification(
            context: Context,
            confirmation: ReceiveConfirmation
        ): Notification {
            val openIntent = Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            val openPending = PendingIntent.getActivity(
                context, confirmation.batchID.hashCode(), openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            // 用 getForegroundService：用户点通知按钮属于用户主动交互豁免；即使进程刚被系统回收，
            // 也能按前台服务安全拉起，不会抛 BackgroundServiceStartNotAllowedException。
            val accept = PendingIntent.getForegroundService(
                context, confirmation.batchID.hashCode(),
                confirmationIntent(context, ACTION_CONFIRM_ACCEPT, confirmation.batchID),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val reject = PendingIntent.getForegroundService(
                context, confirmation.batchID.hashCode(),
                confirmationIntent(context, ACTION_CONFIRM_REJECT, confirmation.batchID),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val size = android.text.format.Formatter.formatFileSize(context, confirmation.totalBytes)
            return Notification.Builder(context, CONFIRM_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_moondrop)
                .setContentTitle(MoonStrings.f("%s 请求发送文件", confirmation.senderName))
                .setContentText(MoonStrings.f("%d 个文件 · %s", confirmation.fileCount, size))
                .setContentIntent(openPending)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setPriority(Notification.PRIORITY_MAX)
                .setCategory(Notification.CATEGORY_MESSAGE)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setSound(
                    android.media.RingtoneManager.getDefaultUri(android.media.RingtoneManager.TYPE_NOTIFICATION)
                )
                .setVibrate(VIBRATE_PATTERN)
                .addAction(Notification.Action.Builder(null, MoonStrings.t("拒绝"), reject).build())
                .addAction(Notification.Action.Builder(null, MoonStrings.t("接收"), accept).build())
                .build()
        }

        /** 接收完成的通知：点进去直接落到传输记录，不用再自己找 */
        private fun showReceivedNotification(context: Context, name: String) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (!manager.areNotificationsEnabled()) return
            ensureNotificationChannels(context)
            val openIntent = Intent(context, MainActivity::class.java)
                .putExtra(MainActivity.EXTRA_OPEN_HISTORY, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            val pending = PendingIntent.getActivity(
                context, 2, openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val notification = Notification.Builder(context, DONE_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_moondrop)
                .setContentTitle(MoonStrings.t("接收完成"))
                .setContentText(MoonStrings.f("已接收：%s", name))
                .setContentIntent(pending)
                .setAutoCancel(true)
                .setPriority(Notification.PRIORITY_HIGH)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setSound(
                    android.media.RingtoneManager.getDefaultUri(android.media.RingtoneManager.TYPE_NOTIFICATION)
                )
                .setVibrate(VIBRATE_PATTERN)
                .build()
            manager.notify(RECEIVED_NOTIFICATION_ID, notification)
        }

        private fun confirmationIntent(context: Context, action: String, batchID: String): Intent =
            Intent(context, ReceiverService::class.java).setAction(action).putExtra(EXTRA_BATCH_ID, batchID)

        /** 回到前台后弹框接手，通知就没必要再挂着了 */
        fun cancelConfirmNotification(context: Context) {
            context.getSystemService(NotificationManager::class.java)
                ?.cancel(CONFIRM_NOTIFICATION_ID)
        }

        const val ACTION_READVERTISE = "com.macdrop.mobile.action.READVERTISE"
        const val ACTION_CONFIRM_ACCEPT = "com.macdrop.mobile.action.CONFIRM_ACCEPT"
        const val ACTION_CONFIRM_REJECT = "com.macdrop.mobile.action.CONFIRM_REJECT"
        const val ACTION_CANCEL_RECEIVE = "com.macdrop.mobile.action.CANCEL_RECEIVE"
        const val ACTION_KEEPALIVE_TICK = "com.macdrop.mobile.action.KEEPALIVE_TICK"
        const val ACTION_RECOVER_SERVER = "com.macdrop.mobile.action.RECOVER_SERVER"
        const val EXTRA_BATCH_ID = "batch_id"
    }
}
