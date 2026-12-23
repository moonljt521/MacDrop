package com.macdrop.mobile

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import com.macdrop.mobile.net.MobileLog
import com.macdrop.mobile.net.ReceiverRuntime
import java.net.HttpURLConnection
import java.net.URL
import kotlin.concurrent.thread

/**
 * 后台保活策略说明（重要，别为了「保活」去踩系统红线）：
 *
 * 1. 不永久持有 PARTIAL_WAKE_LOCK、不播放无声音乐：
 *    小米 PowerKeeper 官方明确把「后台长期持锁 / 后台异常耗电」列为限制对象，会释放锁、冻结甚至 kill 进程。
 *    这里只在闹钟唤醒后的几秒自检窗口里短暂持锁，探测完立刻释放。
 * 2. 常驻通知由 SystemUI 绘制、NSD 由系统守护进程维护、TCP 握手由内核完成——
 *    这三样都在时，App 进程仍可能被 ROM 的 cgroup freezer 冻结（socket 无人 accept/read）。
 *    AlarmManager 的系统闹钟向本 App 派发显式广播时，系统 AMS 必须先把被冻结的进程解冻才能投递，
 *    因此心跳广播相当于给被冻结进程一个周期性的「解冻自检窗口」。
 * 3. 间隔默认 1 分钟：有精确闹钟权限用 setExactAndAllowWhileIdle，否则退回不需要权限的
 *    setAndAllowWhileIdle（非 Doze 下按系统近似窗口触发，Doze 下由系统限频）。
 */
object KeepAliveSettings {
    private const val PREFS = "macdrop_keepalive"
    private const val KEY_ENABLED = "heartbeat_enabled"
    private const val KEY_LAST_BEAT_ELAPSED = "last_beat_elapsed"
    private const val KEY_LAST_STALL_AT = "last_stall_at"

    /** 计划间隔约 1 分钟；非精确闹钟/Doze 本身可能限频到 9 分钟以上，只有超过 12 分钟才归因于异常冻结/长停顿 */
    private const val STALL_GAP_MS = 12 * 60_000L
    private const val STALL_REMIND_WINDOW_MS = 12 * 60 * 60 * 1000L

    fun isEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_ENABLED, true)

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_ENABLED, enabled).apply()
        if (enabled) KeepAliveScheduler.scheduleNext(context)
        else KeepAliveScheduler.cancel(context)
    }

    /**
     * 每次闹钟触发时调用；用开机单调时钟比较（避免改系统时间误判），返回本次检测到的异常停顿间隔。
     */
    fun recordBeatAndDetectStall(context: Context): Long? {
        val now = SystemClock.elapsedRealtime()
        val p = prefs(context)
        val last = p.getLong(KEY_LAST_BEAT_ELAPSED, 0L)
        p.edit().putLong(KEY_LAST_BEAT_ELAPSED, now).apply()
        // last > now 说明手机重启过，不能拿旧开机时钟比较
        if (last <= 0L || last > now) return null
        val gap = now - last
        if (gap <= STALL_GAP_MS) return null
        p.edit().putLong(KEY_LAST_STALL_AT, System.currentTimeMillis()).apply()
        return gap
    }

    /** 服务内部 Handler 心跳发现长时间未被执行（被冻结或深度休眠）时记录一次 */
    fun noteStallNow(context: Context) {
        prefs(context).edit().putLong(KEY_LAST_STALL_AT, System.currentTimeMillis()).apply()
    }

    fun lastStallAt(context: Context): Long =
        prefs(context).getLong(KEY_LAST_STALL_AT, 0L)

    fun clearStall(context: Context) {
        prefs(context).edit().remove(KEY_LAST_STALL_AT).apply()
    }

    fun shouldRemindStall(context: Context): Boolean {
        val at = lastStallAt(context)
        return at > 0L && System.currentTimeMillis() - at < STALL_REMIND_WINDOW_MS
    }

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
}

object KeepAliveScheduler {
    const val ACTION_HEARTBEAT = "com.macdrop.mobile.action.HEARTBEAT"
    const val INTERVAL_MS = 60_000L

    fun canScheduleExact(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 31) return true
        return try {
            context.getSystemService(AlarmManager::class.java)?.canScheduleExactAlarms() == true
        } catch (_: Exception) {
            false
        }
    }

    fun ensureScheduled(context: Context) {
        if (KeepAliveSettings.isEnabled(context)) scheduleNext(context)
        else cancel(context)
    }

    fun scheduleNext(context: Context) {
        if (!KeepAliveSettings.isEnabled(context)) return
        val am = context.getSystemService(AlarmManager::class.java) ?: return
        val pi = pendingIntent(context)
        val triggerAt = SystemClock.elapsedRealtime() + INTERVAL_MS
        try {
            if (canScheduleExact(context)) {
                am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
            } else {
                am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
            }
        } catch (error: Exception) {
            // 某些 ROM 会在权限被撤销的瞬间抛 SecurityException，退回非精确闹钟兜底
            try {
                am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi)
                MobileLog.write("精确闹钟不可用，已退回非精确唤醒：${error.message}")
            } catch (e2: Exception) {
                MobileLog.write("保活闹钟调度失败：$e2")
            }
        }
    }

    fun cancel(context: Context) {
        try {
            val am = context.getSystemService(AlarmManager::class.java)
            val pi = pendingIntent(context)
            am?.cancel(pi)
            pi.cancel()
        } catch (error: Exception) {
            MobileLog.write("取消保活闹钟失败：$error")
        }
    }

    private fun pendingIntent(context: Context): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            0x4B41504C, // "KAPL"
            Intent(context, KeepAliveReceiver::class.java).setAction(ACTION_HEARTBEAT),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
}

/**
 * 小米 / 红米（澎湃OS / MIUI）Millet & Greezer 冻结名单适配。
 *
 * 真机实测（Redmi K70 vermeer, HyperOS）：
 * - 只要不在 Settings.System 的 MILLET_NO_RESTRICT_APP 名单里，Greezer 会把后台 FGS 进程
 *   所在 UID 的 cgroup.freeze 直接写成 1，附带 NET_SOCKET/NET_CHAIN 资源控制，后台冻结率 100%，
 *   且 AOSP 的 isFrozen / isIgnoringBatteryOptimizations 都看不出它；
 * - 加入该名单后，在开着省电模式、灭屏锁屏（Dozing）下 cgroup.freeze 也保持 0，HTTP 全部毫秒级 200。
 */
object MiuiPowerWhitelist {
    const val KEY_MIUI_NO_RESTRICT_APP = "MILLET_NO_RESTRICT_APP"

    fun isMiuiDevice(): Boolean =
        Build.MANUFACTURER.equals("xiaomi", ignoreCase = true) ||
            Build.BRAND.equals("xiaomi", ignoreCase = true) ||
            Build.BRAND.equals("redmi", ignoreCase = true)

    fun isListed(context: Context): Boolean {
        if (!isMiuiDevice()) return true
        val raw = readRaw(context) ?: return false
        return parsePackages(raw).contains(context.packageName)
    }

    fun canWrite(context: Context): Boolean =
        try {
            Settings.System.canWrite(context)
        } catch (_: Exception) {
            false
        }

    /** 把本应用包名并入现有名单（保留微信/QQ 等原条目，格式沿用 ", " 分隔），写入后回读确认 */
    fun addSelf(context: Context): Boolean {
        if (!canWrite(context)) return false
        return try {
            val current = parsePackages(readRaw(context).orEmpty())
            val next = LinkedHashSet(current).apply { add(context.packageName) }
            val value = next.joinToString(", ")
            Settings.System.putString(context.contentResolver, KEY_MIUI_NO_RESTRICT_APP, value)
            val ok = isListed(context)
            MobileLog.write("小米无限制名单写入结果=$ok，当前值=$value")
            ok
        } catch (error: Exception) {
            MobileLog.write("写入小米无限制名单失败：$error")
            false
        }
    }

    private fun readRaw(context: Context): String? =
        try {
            Settings.System.getString(context.contentResolver, KEY_MIUI_NO_RESTRICT_APP)
        } catch (error: Exception) {
            MobileLog.write("读取 $KEY_MIUI_NO_RESTRICT_APP 失败：$error")
            null
        }

    internal fun parsePackages(raw: String): List<String> =
        raw.split(',').map { it.trim() }.filter { it.isNotEmpty() }.distinct()
}

object ReceiverLauncher {
    /**
     * 后台拉起 / 唤醒接收服务时，Android 12+ 后台 FGS 限制会抛
     * ForegroundServiceStartNotAllowedException / IllegalStateException，
     * 这里统一捕获并记日志，绝不让 MainActivity 或 Receiver 直接闪退。
     * 返回是否成功把启动请求交给系统（注意非精确闹钟广播没有 FGS 冷启动豁免，电池优化未关闭时可能失败）。
     */
    fun start(context: Context, action: String? = null, preferForeground: Boolean = true): Boolean {
        val intent = Intent(context.applicationContext, ReceiverService::class.java)
        if (!action.isNullOrEmpty()) intent.action = action
        val app = context.applicationContext
        try {
            if (preferForeground) app.startForegroundService(intent)
            else app.startService(intent)
            return true
        } catch (error: Exception) {
            MobileLog.write("启动接收服务受限（fg=$preferForeground, action=$action）：$error")
            if (preferForeground) {
                try {
                    app.startService(intent)
                    return true
                } catch (fallbackError: Exception) {
                    MobileLog.write("普通 startService 兜底也失败：$fallbackError")
                }
            }
            return false
        }
    }
}

object ReceiverHealth {
    /**
     * 用 loopback 探测应用层 HTTP 是否真的能回包（不依赖 Wi-Fi，专测进程与监听 socket 是否活着）。
     * connect / read 超时分开控制，避免单次自检总预算失控。
     */
    fun probeLoopback(port: Int, timeoutMs: Int = 1_000, readTimeoutMs: Int = timeoutMs): Boolean {
        if (port <= 0) return false
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL("http://127.0.0.1:$port/macdrop/ping").openConnection()
                as HttpURLConnection).apply {
                connectTimeout = timeoutMs
                readTimeout = readTimeoutMs
                requestMethod = "GET"
                useCaches = false
            }
            connection.responseCode == 200
        } catch (_: Exception) {
            false
        } finally {
            connection?.disconnect()
        }
    }
}

class KeepAliveReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != KeepAliveScheduler.ACTION_HEARTBEAT) return
        val app = context.applicationContext
        if (!KeepAliveSettings.isEnabled(app)) {
            KeepAliveScheduler.cancel(app)
            return
        }

        val stallGap = KeepAliveSettings.recordBeatAndDetectStall(app)
        if (stallGap != null) {
            MobileLog.write("保活心跳间隔 ${stallGap}ms 才触发，进程此前很可能处于后台冻结/休眠状态")
        }
        // 先把下一次闹钟排上，确保自检过程中出现异常也不会断链
        KeepAliveScheduler.scheduleNext(app)

        val pendingResult = goAsync()
        val wakeLock = try {
            (app.getSystemService(Context.POWER_SERVICE) as PowerManager)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MoonDrop:KeepAliveProbe")
                .apply {
                    setReferenceCounted(false)
                    acquire(12_000L)
                }
        } catch (error: Exception) {
            MobileLog.write("自检短暂 WakeLock 获取失败：$error")
            null
        }

        try {
            thread(name = "macdrop-keepalive-probe") {
                try {
                    val check = ReceiverRuntime.serviceHealthCheck
                    if (check != null) {
                        // 关键：在本广播 goAsync 尚未 finish、进程保持解冻且 WakeLock 持有的窗口内，
                        // 同步完成 loopback 探测与必要的端口/广播重建，避免服务还没修完进程又被冻结。
                        runCatching { check() }.onFailure {
                            MobileLog.write("闹钟自检执行异常：$it")
                        }
                    } else {
                        // 本进程里服务实例不存在（如进程刚被闹钟冷启动）：拉起前台服务
                        MobileLog.write("闹钟自检：服务实例未运行，尝试拉起前台接收服务")
                        val started = ReceiverLauncher.start(
                            app, ReceiverService.ACTION_RECOVER_SERVER, preferForeground = true
                        )
                        if (!started) {
                            MobileLog.write("后台冷启动拉服务被系统限制（关闭电池优化或授予精确闹钟权限可豁免）")
                        }
                    }
                } catch (error: Exception) {
                    MobileLog.write("闹钟自检执行异常：$error")
                } finally {
                    if (wakeLock?.isHeld == true) {
                        try {
                            wakeLock.release()
                        } catch (_: Exception) {
                        }
                    }
                    pendingResult.finish()
                }
            }
        } catch (error: Exception) {
            MobileLog.write("自检线程创建失败：$error")
            if (wakeLock?.isHeld == true) {
                try {
                    wakeLock.release()
                } catch (_: Exception) {
                }
            }
            pendingResult.finish()
        }
    }
}
