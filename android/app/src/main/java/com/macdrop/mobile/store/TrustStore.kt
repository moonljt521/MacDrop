package com.macdrop.mobile.store

import android.content.Context

/**
 * 信任的设备名单：被信任的设备发文件过来不再弹「接收 / 拒绝」，直接接收。
 *
 * 键优先用对方自报的设备 ID（begin 请求里的 fromid 参数），旧版本不发 ID 时退回按设备名记，
 * 这样对端没升级也能先按名字信任。名字改了会失去信任，方向是安全的。
 */
object TrustStore {

    private const val PREFS = "macdrop"
    private const val KEY = "trusted_devices"
    private const val SEPARATOR = '\u0000'

    data class Entry(val key: String, val name: String)

    fun keyOf(deviceID: String?, senderName: String): String {
        val id = deviceID?.trim().orEmpty()
        if (id.isNotEmpty()) return "id:$id"
        return "name:" + senderName.trim().lowercase()
    }

    fun isTrusted(context: Context, deviceID: String?, senderName: String): Boolean {
        val key = keyOf(deviceID, senderName)
        return raw(context).any { it.substringBefore(SEPARATOR) == key }
    }

    fun trust(context: Context, deviceID: String?, senderName: String) {
        val key = keyOf(deviceID, senderName)
        val name = senderName.trim().ifEmpty { "局域网设备" }
        val next = raw(context).filterNot { it.substringBefore(SEPARATOR) == key } +
            "$key$SEPARATOR$name"
        write(context, next)
    }

    fun revoke(context: Context, key: String) {
        write(context, raw(context).filterNot { it.substringBefore(SEPARATOR) == key })
    }

    fun list(context: Context): List<Entry> = raw(context).mapNotNull { item ->
        val index = item.indexOf(SEPARATOR)
        if (index <= 0) null else Entry(item.substring(0, index), item.substring(index + 1))
    }.sortedBy { it.name.lowercase() }

    private fun prefs(context: Context) = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    // getStringSet 返回的是内部引用，必须复制一份再用
    private fun raw(context: Context): List<String> =
        (prefs(context).getStringSet(KEY, null) ?: emptySet()).toList()

    private fun write(context: Context, values: List<String>) {
        prefs(context).edit().putStringSet(KEY, values.toSet()).apply()
    }
}
