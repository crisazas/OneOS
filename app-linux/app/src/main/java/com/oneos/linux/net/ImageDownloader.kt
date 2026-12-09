package com.oneos.linux.net

import com.oneos.linux.model.ImageCatalog
import com.oneos.linux.model.ReleaseCatalog
import com.oneos.linux.model.RemoteImageEntry
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

import java.io.FilterInputStream
import java.io.InputStream

data class DownloadOutcome(
    val file: File,
    val bytesWritten: Long,
    val sha256: String,
    val compressedSha256: String? = null,
)

private class DigestInputStream(
    input: InputStream,
    private val digest: MessageDigest,
) : FilterInputStream(input) {
    override fun read(): Int {
        val b = super.read()
        if (b >= 0) digest.update(b.toByte())
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        val n = super.read(b, off, len)
        if (n > 0) digest.update(b, off, n)
        return n
    }
}

object ImageDownloader {

    fun fetchReleases(apiUrl: String = ImageCatalog.DEFAULT_RELEASES_API): List<RemoteImageEntry> =
        fetchReleaseCatalog(apiUrl).images

    fun fetchReleaseCatalog(apiUrl: String = ImageCatalog.DEFAULT_RELEASES_API): ReleaseCatalog {
        require(ImageCatalog.isValidHttpsUrl(apiUrl)) { "Only HTTPS URLs are allowed" }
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
                throw IOException("HTTP $code while querying Releases")
            }
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            return ImageCatalog.parseGitHubReleasesCatalog(body)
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
        require(ImageCatalog.isValidHttpsUrl(url)) { "Only HTTPS URLs are allowed" }
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 20_000
            readTimeout = 60_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "OneOS-Linux-App/0.1")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IOException("HTTP $code while downloading file")
            }
            val total = conn.contentLengthLong
            destFile.parentFile?.mkdirs()
            val outMd = MessageDigest.getInstance("SHA-256")
            val gzMd = if (gunzip) MessageDigest.getInstance("SHA-256") else null
            var written = 0L
            conn.inputStream.use { rawIn ->
                val countedRaw = if (gzMd != null) DigestInputStream(rawIn, gzMd) else rawIn
                val input = if (gunzip) GZIPInputStream(countedRaw, 1 shl 16) else countedRaw
                FileOutputStream(destFile).use { out ->
                    val buf = ByteArray(1 shl 17)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        outMd.update(buf, 0, n)
                        written += n
                        onProgress(written, if (gunzip) -1L else total)
                    }
                }
            }
            val sha = outMd.digest().joinToString("") { "%02x".format(it) }
            val gzSha = gzMd?.digest()?.joinToString("") { "%02x".format(it) }
            return DownloadOutcome(destFile, written, sha, gzSha)
        } finally {
            conn.disconnect()
        }
    }
}
