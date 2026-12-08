package com.oneos.linux

import com.oneos.linux.model.DesktopMode
import com.oneos.linux.model.GpuMode
import com.oneos.linux.model.LinuxOptions
import com.oneos.linux.model.ShareMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LinuxOptionsTest {

    @Test
    fun defaultsUseReadOnlyOneUiStorage() {
        val opts = LinuxOptions()
        assertEquals(ShareMode.RO, opts.shareMode)
        assertEquals(DesktopMode.PLASMA_MOBILE, opts.desktopMode)
        val env = opts.toUserEnv()
        assertTrue(env.contains("X400_SHARE=ro\n"))
        assertTrue(env.contains("X400_DE=kde\n"))
        assertTrue(env.contains("X400_PLASMA_MOBILE=1\n"))
    }

    @Test
    fun roundTripUserEnvPreservesValues() {
        val original = LinuxOptions(
            shareMode = ShareMode.OFF,
            desktopMode = DesktopMode.OMARCHY,
            refreshHz = 90,
            gpuMode = GpuMode.TURNIP,
            thermalCapC = 78,
            lockscreenEnabled = false,
        )
        val parsedMap = original.toUserEnv().lineSequence()
            .filter { !it.startsWith("#") && it.contains("=") }
            .associate { line ->
                val idx = line.indexOf('=')
                line.substring(0, idx) to line.substring(idx + 1)
            }
        val restored = LinuxOptions.fromEnvMap(parsedMap)
        assertEquals(original, restored)
    }

    @Test
    fun invalidValuesFallbackSafely() {
        val restored = LinuxOptions.fromEnvMap(
            mapOf(
                "X400_SHARE" to "evil;rm -rf /",
                "X400_HZ" to "999",
                "X400_THERMAL_CAP" to "200",
                "X400_GPU" to "unknown",
            ),
        )
        assertEquals(ShareMode.RO, restored.shareMode)
        assertEquals(120, restored.refreshHz)
        assertEquals(82, restored.thermalCapC)
        assertEquals(GpuMode.AUTO, restored.gpuMode)
    }
}
