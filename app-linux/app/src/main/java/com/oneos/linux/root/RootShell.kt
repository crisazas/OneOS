package com.oneos.linux.root

import android.content.Context
import java.io.File
import java.util.concurrent.TimeUnit

data class ShellResult(
    val exitCode: Int,
    val stdout: String,
    val stderr: String,
) {
    val ok: Boolean get() = exitCode == 0
}

class RootShell(private val context: Context) {

    @Synchronized
    private fun ensureHelperScript(): File {
        val dir = File(context.filesDir, "root")
        if (!dir.exists()) dir.mkdirs()
        val dst = File(dir, "oneos_linux_root.sh")
        val assetBytes = context.assets.open("root/oneos_linux_root.sh").use { it.readBytes() }
        if (!dst.isFile || !dst.readBytes().contentEquals(assetBytes)) {
            val tmp = File(dir, "oneos_linux_root.sh.tmp")
            tmp.writeBytes(assetBytes)
            tmp.setReadable(true, false)
            tmp.setExecutable(true, false)
            if (!tmp.renameTo(dst)) {
                dst.writeBytes(assetBytes)
                tmp.delete()
            }
            dst.setReadable(true, false)
            dst.setExecutable(true, false)
        }
        return dst
    }

    fun run(
        vararg args: String,
        stdin: String? = null,
        timeoutSeconds: Long = 30L,
    ): ShellResult {
        val helper = ensureHelperScript()
        val argv = buildList {
            add("su")
            add("-c")
            val escapedArgs = args.joinToString(" ") { shellQuote(it) }
            add("/system/bin/sh ${shellQuote(helper.absolutePath)} $escapedArgs")
        }
        return try {
            val proc = ProcessBuilder(argv).start()
            if (stdin != null) {
                proc.outputStream.bufferedWriter().use { w ->
                    w.write(stdin)
                    w.flush()
                }
            } else {
                proc.outputStream.close()
            }
            var outText = ""
            var errText = ""
            val tOut = Thread { outText = proc.inputStream.bufferedReader().readText() }
            val tErr = Thread { errText = proc.errorStream.bufferedReader().readText() }
            tOut.start()
            tErr.start()
            val finished = proc.waitFor(timeoutSeconds, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                return ShellResult(124, outText, "Timeout (${timeoutSeconds}s) waiting for root command")
            }
            tOut.join(2000)
            tErr.join(2000)
            ShellResult(proc.exitValue(), outText, errText)
        } catch (e: Exception) {
            ShellResult(-1, "", e.message ?: "Failed to execute su")
        }
    }

    companion object {
        fun shellQuote(arg: String): String = "'" + arg.replace("'", "'\\''") + "'"
    }
}
