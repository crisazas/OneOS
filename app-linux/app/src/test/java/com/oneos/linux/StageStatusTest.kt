package com.oneos.linux

import com.oneos.linux.model.ImageCatalog
import com.oneos.linux.model.ShareMode
import com.oneos.linux.model.StageStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StageStatusTest {

    @Test
    fun parsesHealthyS25StatusOutput() {
        val raw = """
            root_ok=1
            model=SM-S931B
            device_id=s25
            device_name=Samsung Galaxy S25 (SM-S931B)
            display_backend=drm
            gpu_backend=turnip
            distro=plasma-mobile
            img_exists=1
            img_bytes=8589934592
            img_fstype=ext4
            img_sha=abcdef0123456789
            mounted=0
            scripts_ok=1
            stamp_rev=7b1f86c
            free_kb=4194304
            direct_rw=1
            uenv_X400_SHARE=ro
            uenv_X400_HZ=120
        """.trimIndent()

        val st = StageStatus.parse(raw)
        assertTrue(st.readyToLaunch)
        assertEquals("s25", st.deviceId)
        assertEquals("plasma-mobile", st.distro)
        assertEquals("ext4", st.imageFstype)
        assertEquals(ShareMode.RO, st.options.shareMode)
        assertEquals("8.00 GB", StageStatus.formatBytes(st.imageBytes))
    }

    @Test
    fun mountedSessionBlocksLaunch() {
        val st = StageStatus.parse("root_ok=1\nscripts_ok=1\nimg_exists=1\nmounted=1\n")
        assertFalse(st.readyToLaunch)
    }

    @Test
    fun parsesGitHubReleaseImageAssets() {
        val json = """
            [
              {
                "tag_name": "v0.1.0-linux",
                "assets": [
                  {
                    "name": "plasma-mobile-rootfs.ext4.gz",
                    "browser_download_url": "https://github.com/crisazas/OneOS/releases/download/v0.1.0-linux/plasma-mobile-rootfs.ext4.gz",
                    "size": 1800000000
                  },
                  {
                    "name": "notes.txt",
                    "browser_download_url": "https://github.com/crisazas/OneOS/releases/download/v0.1.0-linux/notes.txt",
                    "size": 100
                  }
                ]
              }
            ]
        """.trimIndent()
        val entries = ImageCatalog.parseGitHubReleases(json)
        assertEquals(1, entries.size)
        assertEquals("plasma-mobile", entries[0].distro)
        assertTrue(entries[0].isGzipped)
    }
}
