package com.oneos.linux.net

import com.oneos.linux.model.ImageCatalog
import com.oneos.linux.model.RemoteImageEntry
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

data class DownloadOutcome(
    val file: File,
    val bytesWritten: Long,
    val sha256: String,
)

object ImageDownloader {

    fun fetchReleases(apiUrl: String = ImageCatalog.DEFAULT_RELEASES_API): List<RemoteImageEntry> {
        require(ImageCatalog.isValidHttpsUrl(apiUrl)) { "Solo se permiten URLs HTTPS" }
        val conn = (URL(apiUrl).openConnection() as HttpURLConnection).apply {
            connectTimeout = 15_000
            readTimeout = 20_000
            requestMethod = "GET"
            setRequestProperty("Accept", "application/vnd.github+json")
            setRequestProperty("User-Agent", "OneOS-Linux-App/0.1")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("HTTP $code al consultar Releases")
            }
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            return ImageCatalog.parseGitHubReleases(body)
        } finally {
            conn.disconnect()
        }
    }

    fun downloadImage(
        url: String,
        destFile: File,
        gunzip: Boolean,
        onProgress: (downloadedBytes: Long, totalBytes: Long) -> Unit,
    ): DownloadOutcome {
        require(ImageCatalog.isValidHttpsUrl(url)) { "Solo se permiten URLs HTTPS" }
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 20_000
            readTimeout = 60_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "OneOS-Linux-App/0.1")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("HTTP $code al descargar imagen")
            }
            val total = conn.contentLengthLong
            destFile.parentFile?.mkdirs()
            val md = MessageDigest.getInstance("SHA-256")
            var written = 0L
            conn.inputStream.use { rawIn ->
                val input = if (gunzip) GZIPInputStream(rawIn, 1 shl 16) else rawIn
                FileOutputStream(destFile).use { out ->
                    val buf = ByteArray(1 shl 17)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        md.update(buf, 0, n)
                        written += n
                        onProgress(written, if (gunzip) -1L else total)
                    }
                }
            }
            val sha = md.digest().joinToString("") { "%02x".format(it) }
            return DownloadOutcome(destFile, written, sha)
        } finally {
            conn.disconnect()
        }
    }
}
