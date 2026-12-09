package com.oneos.linux.root

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.oneos.linux.R
import com.oneos.linux.model.LinuxOptions
import com.oneos.linux.model.StageStatus
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

class LinuxStageManager(private val context: Context) {
    private val shell = RootShell(context)

    fun readStatus(): StageStatus {
        val res = shell.run("status", timeoutSeconds = 15L)
        if (!res.ok) {
            return StageStatus(
                rootGranted = false,
                errorMessage = res.stderr.ifBlank { context.getString(R.string.status_root_error, res.exitCode) },
            )
        }
        return StageStatus.parse(res.stdout)
    }

    fun saveOptions(options: LinuxOptions): ShellResult =
        shell.run("write-user-env", stdin = options.toUserEnv(), timeoutSeconds = 15L)

    fun launchLinux(options: LinuxOptions): ShellResult {
        val saved = saveOptions(options)
        if (!saved.ok) return saved
        return shell.run("launch", timeoutSeconds = 20L)
    }

    fun readLog(logKey: String): ShellResult =
        shell.run("read-log", logKey, timeoutSeconds = 15L)

    fun resetPersistence(): ShellResult =
        shell.run("persist-reset", timeoutSeconds = 30L)

    fun resizeImage(targetGb: Int): ShellResult =
        shell.run("resize-image", targetGb.toString(), timeoutSeconds = 600L)

    fun installImageFile(
        sourceFile: File,
        distro: String,
        expectedSha256: String? = null,
    ): ShellResult {
        val args = mutableListOf("install-image", sourceFile.absolutePath, distro)
        if (!expectedSha256.isNullOrBlank()) args.add(expectedSha256.lowercase())
        return shell.run(*args.toTypedArray(), timeoutSeconds = 600L)
    }

    fun installStageFile(
        sourceFile: File,
        expectedSha256: String? = null,
    ): ShellResult {
        val args = mutableListOf("install-stage", sourceFile.absolutePath)
        if (!expectedSha256.isNullOrBlank()) args.add(expectedSha256.lowercase())
        return shell.run(*args.toTypedArray(), timeoutSeconds = 180L)
    }

    fun importFromUri(
        resolver: ContentResolver,
        uri: Uri,
        distro: String,
        onProgress: (copiedBytes: Long, totalBytes: Long, phase: String) -> Unit,
    ): ShellResult {
        var displayName = "imported.ext4"
        var totalBytes = -1L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                val nIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sIdx = c.getColumnIndex(OpenableColumns.SIZE)
                if (nIdx >= 0 && !c.isNull(nIdx)) displayName = c.getString(nIdx)
                if (sIdx >= 0 && !c.isNull(sIdx)) totalBytes = c.getLong(sIdx)
            }
        }
        val isGz = displayName.endsWith(".gz", ignoreCase = true)
        val tmpDir = File(context.cacheDir, "images").apply { mkdirs() }
        val tmpOut = File(tmpDir, "import_staging.raw")
        try {
            val md = MessageDigest.getInstance("SHA-256")
            var written = 0L
            val phaseLabel = if (isGz) {
                context.getString(R.string.phase_decompressing)
            } else {
                context.getString(R.string.phase_copying)
            }
            resolver.openInputStream(uri)?.use { rawIn ->
                val input = if (isGz) GZIPInputStream(rawIn, 1 shl 16) else rawIn
                FileOutputStream(tmpOut).use { out ->
                    val buf = ByteArray(1 shl 17)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        md.update(buf, 0, n)
                        written += n
                        onProgress(written, if (isGz) -1L else totalBytes, phaseLabel)
                    }
                }
            } ?: return ShellResult(1, "", context.getString(R.string.error_open_uri))

            val sha = md.digest().joinToString("") { "%02x".format(it) }
            onProgress(written, written, context.getString(R.string.phase_installing_raw))
            return installImageFile(tmpOut, distro, sha)
        } finally {
            tmpOut.delete()
        }
    }
}
