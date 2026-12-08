package com.oneos.linux.model

import java.util.Locale

data class StageStatus(
    val rootGranted: Boolean = false,
    val model: String = "",
    val deviceId: String = "",
    val deviceName: String = "",
    val displayBackend: String = "",
    val gpuBackend: String = "",
    val distro: String = "",
    val imageExists: Boolean = false,
    val imageBytes: Long = 0L,
    val imageFstype: String = "none",
    val imageSha: String = "",
    val mounted: Boolean = false,
    val scriptsReady: Boolean = false,
    val stampRev: String = "",
    val stampUtc: String = "",
    val freeKb: Long = 0L,
    val persistExists: Boolean = false,
    val persistBytes: Long = 0L,
    val directRw: Boolean = false,
    val options: LinuxOptions = LinuxOptions(),
    val errorMessage: String? = null,
) {
    val readyToLaunch: Boolean
        get() = rootGranted && scriptsReady && imageExists && !mounted

    val knownProfileHint: String
        get() = when {
            deviceId.isNotBlank() -> "$deviceId (${deviceName.ifBlank { model }})"
            model.startsWith("SM-S931") -> "s25 ($model — sin perfil device.env desplegado)"
            model.startsWith("SM-X400") -> "x400 ($model — sin perfil device.env desplegado)"
            model.isNotBlank() -> "$model (perfil no desplegado)"
            else -> "Desconocido"
        }

    companion object {
        fun parse(stdout: String): StageStatus {
            val map = linkedMapOf<String, String>()
            val uenv = linkedMapOf<String, String>()
            for (raw in stdout.lineSequence()) {
                val line = raw.trim()
                val eq = line.indexOf('=')
                if (eq <= 0) continue
                val key = line.substring(0, eq)
                val value = line.substring(eq + 1)
                if (key.startsWith("uenv_")) {
                    uenv[key.removePrefix("uenv_")] = value
                } else {
                    map[key] = value
                }
            }
            val devId = map["device_id"].orEmpty()
            val defHz = if (devId == "x400") 90 else 120
            val defThermal = if (devId == "x400") 78 else 82
            return StageStatus(
                rootGranted = map["root_ok"] == "1",
                model = map["model"].orEmpty(),
                deviceId = devId,
                deviceName = map["device_name"].orEmpty(),
                displayBackend = map["display_backend"].orEmpty(),
                gpuBackend = map["gpu_backend"].orEmpty(),
                distro = map["distro"].orEmpty(),
                imageExists = map["img_exists"] == "1",
                imageBytes = map["img_bytes"]?.toLongOrNull() ?: 0L,
                imageFstype = map["img_fstype"].orEmpty().ifBlank { "none" },
                imageSha = map["img_sha"].orEmpty(),
                mounted = map["mounted"] == "1",
                scriptsReady = map["scripts_ok"] == "1",
                stampRev = map["stamp_rev"].orEmpty(),
                stampUtc = map["stamp_utc"].orEmpty(),
                freeKb = map["free_kb"]?.toLongOrNull() ?: 0L,
                persistExists = map["persist_exists"] == "1",
                persistBytes = map["persist_bytes"]?.toLongOrNull() ?: 0L,
                directRw = map["direct_rw"] == "1",
                options = LinuxOptions.fromEnvMap(uenv, defaultHz = defHz, defaultThermal = defThermal),
            )
        }

        fun formatBytes(bytes: Long): String {
            if (bytes <= 0L) return "0 B"
            val gb = bytes / (1024.0 * 1024.0 * 1024.0)
            if (gb >= 1.0) return String.format(Locale.US, "%.2f GB", gb)
            val mb = bytes / (1024.0 * 1024.0)
            if (mb >= 1.0) return String.format(Locale.US, "%.1f MB", mb)
            val kb = bytes / 1024.0
            return String.format(Locale.US, "%.0f KB", kb)
        }
    }
}
