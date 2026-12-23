package com.macdrop.mobile

import org.junit.Assert.assertEquals
import org.junit.Test

class MiuiPowerWhitelistTest {

    @Test
    fun `parsePackages handles comma spaces duplicates and blanks`() {
        val raw = " com.tencent.mm, com.tencent.mobileqq ,com.example.app, com.tencent.mm, , "
        assertEquals(
            listOf("com.tencent.mm", "com.tencent.mobileqq", "com.example.app"),
            MiuiPowerWhitelist.parsePackages(raw)
        )
        assertEquals(emptyList<String>(), MiuiPowerWhitelist.parsePackages(""))
        val joined = (MiuiPowerWhitelist.parsePackages(raw) + "com.macdrop.mobile")
            .distinct().joinToString(", ")
        assertEquals("com.tencent.mm, com.tencent.mobileqq, com.example.app, com.macdrop.mobile", joined)
    }
}
