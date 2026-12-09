package com.oneos.linux.model

import org.json.JSONArray
import org.json.JSONObject

data class RemoteStageEntry(
    val name: String,
    val tag: String,
    val deviceId: String,
    val downloadUrl: String,
    val sizeBytes: Long,
    val expectedSha256: String? = null,
)

data class RemoteImageEntry(
    val name: String,
    val tag: String,
    val distro: String,
    val downloadUrl: String,
    val sizeBytes: Long,
    val expectedSha256: String? = null,
    val deviceId: String = "",
    val stageBundle: RemoteStageEntry? = null,
) {
    val isGzipped: Boolean
        get() = name.endsWith(".gz", ignoreCase = true) || downloadUrl.endsWith(".gz", ignoreCase = true)
}

data class ReleaseCatalog(
    val images: List<RemoteImageEntry>,
    val stages: List<RemoteStageEntry>,
)

object ImageCatalog {
    const val DEFAULT_RELEASES_API = "https://api.github.com/repos/crisazas/OneOS/releases"

    val SUPPORTED_DISTROS = listOf("plasma-mobile", "omarchy", "arch", "debian", "ubuntu")

    fun inferDistro(filename: String): String {
        val lower = filename.lowercase()
        return when {
            lower.contains("plasma-mobile") || lower.contains("pmos") -> "plasma-mobile"
            lower.contains("omarchy") -> "omarchy"
            lower.contains("debian") -> "debian"
            lower.contains("ubuntu") -> "ubuntu"
            lower.contains("arch") -> "arch"
            else -> "plasma-mobile"
        }
    }

    fun inferDeviceId(filename: String): String {
        val lower = filename.lowercase()
        return when {
            lower.contains("s25") -> "s25"
            lower.contains("x400") -> "x400"
            else -> ""
        }
    }

    fun isSupportedImageName(name: String): Boolean {
        val lower = name.lowercase()
        return lower.endsWith(".ext4") ||
            lower.endsWith(".erofs") ||
            lower.endsWith(".raw") ||
            lower.endsWith(".img") ||
            lower.endsWith(".ext4.gz") ||
            lower.endsWith(".erofs.gz") ||
            lower.endsWith(".raw.gz")
    }

    fun isSupportedStageName(name: String): Boolean {
        val lower = name.lowercase()
        return lower.contains("stage") && (lower.endsWith(".tar.gz") || lower.endsWith(".tgz"))
    }

    fun isValidHttpsUrl(url: String): Boolean {
        val trimmed = url.trim()
        return trimmed.startsWith("https://") && trimmed.length > 12 && !trimmed.any { it.isWhitespace() }
    }

    fun parseGitHubReleases(jsonText: String): List<RemoteImageEntry> =
        parseGitHubReleasesCatalog(jsonText).images

    fun parseGitHubReleasesCatalog(jsonText: String): ReleaseCatalog {
        val trimmed = jsonText.trim()
        if (trimmed.isEmpty()) return ReleaseCatalog(emptyList(), emptyList())
        val releases: JSONArray = if (trimmed.startsWith("[")) {
            JSONArray(trimmed)
        } else {
            JSONArray().put(JSONObject(trimmed))
        }
        val allImages = mutableListOf<RemoteImageEntry>()
        val allStages = mutableListOf<RemoteStageEntry>()
        for (i in 0 until releases.length()) {
            val rel = releases.optJSONObject(i) ?: continue
            val tag = rel.optString("tag_name", "release")
            val assets = rel.optJSONArray("assets") ?: continue
            val relImages = mutableListOf<RemoteImageEntry>()
            val relStages = mutableListOf<RemoteStageEntry>()
            for (j in 0 until assets.length()) {
                val a = assets.optJSONObject(j) ?: continue
                val name = a.optString("name", "")
                val url = a.optString("browser_download_url", "")
                val size = a.optLong("size", 0L)
                if (name.isBlank() || !isValidHttpsUrl(url)) continue
                val digest = a.optString("digest", "")
                    .removePrefix("sha256:")
                    .takeIf { it.matches(Regex("^[0-9a-fA-F]{64}$")) }
                    ?.lowercase()
                when {
                    isSupportedStageName(name) -> {
                        relStages.add(
                            RemoteStageEntry(
                                name = name,
                                tag = tag,
                                deviceId = inferDeviceId(name),
                                downloadUrl = url,
                                sizeBytes = size,
                                expectedSha256 = digest,
                            ),
                        )
                    }
                    isSupportedImageName(name) -> {
                        relImages.add(
                            RemoteImageEntry(
                                name = name,
                                tag = tag,
                                distro = inferDistro(name),
                                downloadUrl = url,
                                sizeBytes = size,
                                expectedSha256 = digest,
                                deviceId = inferDeviceId(name),
                            ),
                        )
                    }
                }
            }
            allStages.addAll(relStages)
            for (img in relImages) {
                val matchedStage = relStages.firstOrNull { st ->
                    img.deviceId.isNotBlank() && st.deviceId == img.deviceId
                } ?: relStages.singleOrNull()
                allImages.add(img.copy(stageBundle = matchedStage))
            }
        }
        return ReleaseCatalog(allImages, allStages)
    }
}
