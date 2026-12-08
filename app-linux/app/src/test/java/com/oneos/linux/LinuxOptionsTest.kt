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
        assertTrue(env.contains("ONEOS_SHARE=ro\n"))
        assertTrue(env.contains("ONEOS_DE=kde\n"))
        assertTrue(env.contains("ONEOS_PLASMA_MOBILE=1\n"))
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
    fun parsesLegacyX400KeysWithCanonicalPrecedence() {
        val legacyOnly = LinuxOptions.fromEnvMap(
            mapOf(
                "X400_SHARE" to "rw",
                "X400_DE" to "omarchy",
                "X400_HZ" to "90",
                "X400_GPU" to "hybris",
                "X400_THERMAL_CAP" to "75",
            ),
        )
        assertEquals(ShareMode.RW, legacyOnly.shareMode)
        assertEquals(DesktopMode.OMARCHY, legacyOnly.desktopMode)
        assertEquals(90, legacyOnly.refreshHz)
        assertEquals(GpuMode.HYBRIS, legacyOnly.gpuMode)
        assertEquals(75, legacyOnly.thermalCapC)

        val mixed = LinuxOptions.fromEnvMap(
            mapOf(
                "X400_SHARE" to "rw",
                "ONEOS_SHARE" to "ro",
                "X400_HZ" to "60",
                "ONEOS_HZ" to "120",
            ),
        )
        assertEquals(ShareMode.RO, mixed.shareMode)
        assertEquals(120, mixed.refreshHz)
    }

    @Test
    fun invalidValuesFallbackSafely() {
        val restored = LinuxOptions.fromEnvMap(
            mapOf(
                "ONEOS_SHARE" to "evil;rm -rf /",
                "ONEOS_HZ" to "999",
                "ONEOS_THERMAL_CAP" to "200",
                "ONEOS_GPU" to "unknown",
            ),
        )
        assertEquals(ShareMode.RO, restored.shareMode)
        assertEquals(120, restored.refreshHz)
        assertEquals(82, restored.thermalCapC)
        assertEquals(GpuMode.AUTO, restored.gpuMode)
    }
}
