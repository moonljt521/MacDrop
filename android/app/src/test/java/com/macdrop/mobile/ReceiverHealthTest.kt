package com.macdrop.mobile

import com.macdrop.mobile.net.HttpServer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.BufferedInputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger

/**
 * 纯 JVM 测试：验证后台自检依赖的「端口能 listen 不代表应用层活着，loopback HTTP 探测能识别真活/假活，
 * 且重建后能立刻重新绑定同一端口」这一核心机制。
 */
class ReceiverHealthTest {

    private fun freePort(): Int =
        ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")).use { it.localPort }

    @Test
    fun `probeLoopback fails on closed port and passes on live HttpServer`() {
        val port = freePort()
        assertFalse("无人监听时探测必须失败", ReceiverHealth.probeLoopback(port, timeoutMs = 500))

        val server = HttpServer(port) { req ->
            if (req.path == "/macdrop/ping") HttpServer.Response.json("""{"ok":true}""")
            else HttpServer.Response.text("not found", 404)
        }
        try {
            val bound = server.start()
            assertTrue(server.isRunning())
            assertTrue("HTTP 服务起来后探测应通过", ReceiverHealth.probeLoopback(bound, timeoutMs = 1500))
        } finally {
            server.stop()
        }
        assertFalse(server.isRunning())
        Thread.sleep(150)
        assertFalse("服务停止后探测必须立刻失败", ReceiverHealth.probeLoopback(port, timeoutMs = 500))
    }

    @Test
    fun `server can immediately rebind same port after stop`() {
        val port = freePort()
        val first = HttpServer(port) { HttpServer.Response.json("""{"gen":1}""") }
        assertTrue(first.start() == port)
        assertTrue(ReceiverHealth.probeLoopback(port))
        first.stop()

        // 旧实例刚 stop 立刻重绑（reuseAddress 已在 bind 前设置，不应因 TIME_WAIT 退到随机端口）
        val second = HttpServer(port) { HttpServer.Response.json("""{"gen":2}""") }
        try {
            val bound = second.start()
            assertTrue("应在原端口恢复监听，而不是退回随机端口", bound == port)
            assertTrue(ReceiverHealth.probeLoopback(bound))
            assertTrue(rawGet(bound, "/macdrop/ping").contains("gen"))
        } finally {
            second.stop()
        }
    }

    @Test
    fun `probeLoopback fails when socket accepts but app never answers`() {
        // 模拟「TCP 握手由内核完成、但应用层不回 HTTP 响应」的假活状态（正是后台进程被冻结时的现象）
        val port = freePort()
        val socket = ServerSocket(port, 50, InetAddress.getByName("127.0.0.1"))
        val started = System.currentTimeMillis()
        try {
            assertFalse(
                "只 listen 不回 HTTP 的假端口必须被判为不健康",
                ReceiverHealth.probeLoopback(port, timeoutMs = 400)
            )
            val elapsed = System.currentTimeMillis() - started
            assertTrue("探测应在超时时间内返回，不能无限阻塞（实际 ${elapsed}ms）", elapsed < 3_000)
        } finally {
            socket.close()
        }
    }

    @Test
    fun `stop closes existing keep-alive sockets so old router never handles new requests`() {
        val port = freePort()
        val calls = AtomicInteger(0)
        val server = HttpServer(port) {
            val n = calls.incrementAndGet()
            HttpServer.Response.json("""{"n":$n}""")
        }
        assertEquals(port, server.start())
        val socket = Socket("127.0.0.1", port)
        socket.soTimeout = 2_000
        val input = BufferedInputStream(socket.getInputStream())
        try {
            assertTrue(socket.isConnected)
            // 等 listen 线程 accept
            val first = sendKeepAliveAndRead(socket, input, "/macdrop/ping")
            assertTrue("第一次请求应有响应：$first", first.contains("200"))
            Thread.sleep(50)
            assertTrue(server.isRunning())
            val second = sendKeepAliveAndRead(socket, input, "/macdrop/ping")
            assertTrue("同一条 keep-alive 连接复用第二个请求应成功：$second", second.contains("200"))
            assertEquals(2, calls.get())

            server.stop()
            // stop 后旧 socket 必须立刻 EOF 或断开，且绝不能继续触发 router
            try {
                socket.getOutputStream().write("GET /macdrop/ping HTTP/1.1\r\nHost: x\r\n\r\n".toByteArray())
                socket.getOutputStream().flush()
            } catch (_: Exception) {
            }
            val afterStop = try {
                input.read()
            } catch (_: Exception) {
                -1
            }
            assertEquals("stop 后旧连接应立即 EOF/关闭（read=-1），实际读到 $afterStop", -1, afterStop)
            assertEquals("stop 后旧 router 不应再处理任何请求", 2, calls.get())
        } finally {
            try {
                socket.close()
            } catch (_: Exception) {
            }
            server.stop()
        }
    }

    private fun sendKeepAliveAndRead(socket: Socket, input: BufferedInputStream, path: String): String {
        socket.getOutputStream().write(
            "GET $path HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n".toByteArray()
        )
        socket.getOutputStream().flush()
        val header = StringBuilder()
        while (true) {
            val b = input.read()
            if (b < 0) throw AssertionError("连接提前 EOF，已读：$header")
            header.append(b.toChar())
            if (header.endsWith("\r\n\r\n")) break
        }
        var contentLength = 0
        for (line in header.toString().split("\r\n")) {
            if (line.lowercase().startsWith("content-length:")) {
                contentLength = line.substringAfter(':').trim().toInt()
            }
        }
        val body = ByteArray(contentLength)
        var read = 0
        while (read < contentLength) {
            val n = input.read(body, read, contentLength - read)
            if (n < 0) break
            read += n
        }
        return header.toString() + String(body, 0, read, Charsets.UTF_8)
    }

    private fun rawGet(port: Int, path: String): String {
        Socket("127.0.0.1", port).use { socket ->
            socket.soTimeout = 2_000
            socket.getOutputStream().write(
                "GET $path HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".toByteArray()
            )
            val buffer = ByteArrayOutputStream()
            val tmp = ByteArray(1024)
            while (true) {
                val n = socket.getInputStream().read(tmp)
                if (n < 0) break
                buffer.write(tmp, 0, n)
            }
            return buffer.toString(Charsets.UTF_8.name())
        }
    }
}
