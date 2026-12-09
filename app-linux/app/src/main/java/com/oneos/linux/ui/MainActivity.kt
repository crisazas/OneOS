package com.oneos.linux.ui

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.text.InputType
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import com.oneos.linux.R
import com.oneos.linux.model.ImageCatalog
import com.oneos.linux.model.LinuxOptions
import com.oneos.linux.model.RemoteImageEntry
import com.oneos.linux.model.RemoteStageEntry
import com.oneos.linux.model.ShareMode
import com.oneos.linux.model.StageStatus
import com.oneos.linux.net.ImageDownloader
import com.oneos.linux.root.LinuxStageManager
import dev.oneuiproject.oneui.layout.ToolbarLayout
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.ceil

class MainActivity : AppCompatActivity(), MainPreferencesFragment.HostCallbacks {

    private lateinit var toolbarLayout: ToolbarLayout
    private lateinit var launchButton: Button
    private lateinit var progressBar: ProgressBar
    private lateinit var operationStatus: TextView
    private lateinit var stageManager: LinuxStageManager

    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var currentStatus: StageStatus = StageStatus()
    private var currentOptions: LinuxOptions = LinuxOptions()
    private var pendingImportDistro: String = "plasma-mobile"
    private var busy: Boolean = false

    private val openDocumentLauncher = registerForActivityResult(
        ActivityResultContracts.OpenDocument(),
    ) { uri: Uri? ->
        if (uri != null) {
            startImportFromUri(uri, pendingImportDistro)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        stageManager = LinuxStageManager(this)
        toolbarLayout = findViewById(R.id.toolbar_layout)
        launchButton = findViewById(R.id.btn_launch_linux)
        progressBar = findViewById(R.id.operation_progress)
        operationStatus = findViewById(R.id.operation_status)

        toolbarLayout.setTitle(getString(R.string.app_name))
        toolbarLayout.setNavigationButtonVisible(false)
        toolbarLayout.setExpandedSubtitle(getString(R.string.subtitle_checking))

        if (savedInstanceState == null) {
            supportFragmentManager.beginTransaction()
                .replace(R.id.fragment_container, MainPreferencesFragment())
                .commitNow()
        }

        launchButton.setOnClickListener { confirmAndLaunch() }
        refreshStatus()
    }

    private var statusLoaded: Boolean = false

    override fun currentStatusSnapshot(): StageStatus? = if (statusLoaded) currentStatus else null

    override fun onResume() {
        super.onResume()
        if (!busy) refreshStatus()
    }

    override fun onDestroy() {
        super.onDestroy()
        ioExecutor.shutdownNow()
    }

    private fun currentFragment(): MainPreferencesFragment? =
        supportFragmentManager.findFragmentById(R.id.fragment_container) as? MainPreferencesFragment

    override fun refreshStatus() {
        if (busy) return
        toolbarLayout.setExpandedSubtitle(getString(R.string.subtitle_checking))
        ioExecutor.execute {
            val st = stageManager.readStatus()
            runOnUiThread {
                statusLoaded = true
                currentStatus = st
                currentOptions = st.options
                updateHeaderAndButton()
                currentFragment()?.renderStatus(st)
            }
        }
    }

    override fun onOptionsChanged(newOptions: LinuxOptions) {
        currentOptions = newOptions
        ioExecutor.execute {
            val res = stageManager.saveOptions(newOptions)
            runOnUiThread {
                if (!res.ok) {
                    Toast.makeText(
                        this,
                        getString(R.string.toast_save_options_error, res.stderr.ifBlank { "exit ${res.exitCode}" }),
                        Toast.LENGTH_LONG,
                    ).show()
                    refreshStatus()
                } else {
                    currentStatus = currentStatus.copy(options = newOptions)
                    updateHeaderAndButton()
                    currentFragment()?.renderStatus(currentStatus)
                }
            }
        }
    }

    override fun onRequestInstallStage() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog(getString(R.string.dialog_active_session_title), getString(R.string.dialog_active_session_stage))
            return
        }
        setBusy(true, getString(R.string.status_fetching_stage), indeterminate = true)
        ioExecutor.execute {
            val catalogResult = runCatching { ImageDownloader.fetchReleaseCatalog() }
            runOnUiThread {
                setBusy(false)
                catalogResult.onSuccess { catalog ->
                    val stages = catalog.stages
                    if (stages.isEmpty()) {
                        showSimpleDialog(
                            getString(R.string.dialog_no_stages_title),
                            getString(R.string.dialog_no_stages_message, ImageCatalog.DEFAULT_RELEASES_API),
                        )
                    } else {
                        val labels = stages.map { st ->
                            val dev = st.deviceId.ifBlank { getString(R.string.label_generic_device) }
                            "${st.name} ($dev · ${st.tag} · ${StageStatus.formatBytes(st.sizeBytes)})"
                        }.toTypedArray()
                        AlertDialog.Builder(this)
                            .setTitle(R.string.dialog_pick_stage_title)
                            .setItems(labels) { _, which -> startDownloadAndInstallStage(stages[which]) }
                            .setNegativeButton(R.string.dialog_cancel, null)
                            .show()
                    }
                }.onFailure { err ->
                    showSimpleDialog(getString(R.string.dialog_releases_error_title), err.message ?: getString(R.string.error_network))
                }
            }
        }
    }

    override fun onRequestResizeImage() {
        if (busy) return
        if (!currentStatus.rootGranted) {
            showSimpleDialog(getString(R.string.dialog_resize_unavailable_title), getString(R.string.subtitle_need_root))
            return
        }
        if (currentStatus.mounted) {
            showSimpleDialog(getString(R.string.dialog_active_session_title), getString(R.string.dialog_active_session_resize))
            return
        }
        if (!currentStatus.imageExists) {
            showSimpleDialog(getString(R.string.dialog_resize_unavailable_title), getString(R.string.dialog_resize_no_image_message))
            return
        }
        val targetBytesCurrent = when {
            currentStatus.imageFstype == "ext4" -> currentStatus.imageBytes
            currentStatus.imageFstype == "erofs" && currentStatus.persistExists -> currentStatus.persistBytes
            else -> {
                showSimpleDialog(getString(R.string.dialog_resize_unavailable_title), getString(R.string.dialog_resize_erofs_message))
                return
            }
        }
        val currentGbCeil = ceil(targetBytesCurrent.toDouble() / BYTES_PER_GIB).toInt().coerceAtLeast(1)
        val freeBytes = currentStatus.freeKb * 1024L
        val usableAddBytes = (freeBytes - HEADROOM_BYTES).coerceAtLeast(0L)
        val maxTargetGb = ((targetBytesCurrent + usableAddBytes) / BYTES_PER_GIB).toInt().coerceAtMost(512)
        val minTargetGb = currentGbCeil + 1

        if (maxTargetGb < minTargetGb) {
            showSimpleDialog(
                getString(R.string.dialog_resize_unavailable_title),
                getString(R.string.dialog_resize_no_space_message, StageStatus.formatBytes(freeBytes)),
            )
            return
        }

        val presets = listOf(16, 24, 32, 48, 64, 96, 128, 192, 256)
            .filter { it in minTargetGb..maxTargetGb }
        val labels = presets.map { gb ->
            val addBytes = (gb.toLong() * BYTES_PER_GIB) - targetBytesCurrent
            getString(R.string.dialog_resize_preset_item, gb, StageStatus.formatBytes(addBytes))
        } + getString(R.string.dialog_resize_custom_option)

        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_resize_title)
            .setItems(labels.toTypedArray()) { _, which ->
                if (which < presets.size) {
                    confirmAndResizeImage(presets[which], targetBytesCurrent, freeBytes)
                } else {
                    showCustomResizeDialog(minTargetGb, maxTargetGb, targetBytesCurrent, freeBytes)
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun showCustomResizeDialog(minGb: Int, maxGb: Int, currentBytes: Long, freeBytes: Long) {
        val input = EditText(this).apply {
            hint = getString(R.string.dialog_resize_custom_hint)
            inputType = InputType.TYPE_CLASS_NUMBER
        }
        val pad = (20 * resources.displayMetrics.density).toInt()
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad / 2, pad, 0)
            addView(input)
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_resize_custom_title)
            .setView(box)
            .setPositiveButton(R.string.dialog_confirm) { _, _ ->
                val gb = input.text.toString().trim().toIntOrNull()
                if (gb == null || gb !in minGb..maxGb) {
                    showSimpleDialog(
                        getString(R.string.dialog_resize_unavailable_title),
                        getString(R.string.dialog_resize_custom_invalid, minGb, maxGb),
                    )
                } else {
                    confirmAndResizeImage(gb, currentBytes, freeBytes)
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun confirmAndResizeImage(targetGb: Int, currentBytes: Long, freeBytes: Long) {
        AlertDialog.Builder(this)
            .setTitle(getString(R.string.dialog_resize_confirm_title, targetGb))
            .setMessage(
                getString(
                    R.string.dialog_resize_confirm_message,
                    StageStatus.formatBytes(currentBytes),
                    targetGb,
                    StageStatus.formatBytes(freeBytes),
                ),
            )
            .setPositiveButton(R.string.dialog_resize_confirm_btn) { _, _ ->
                setBusy(true, getString(R.string.status_resizing, targetGb), indeterminate = true)
                ioExecutor.execute {
                    val res = stageManager.resizeImage(targetGb)
                    runOnUiThread {
                        setBusy(false)
                        if (res.ok) {
                            Toast.makeText(this, getString(R.string.toast_resize_ok, targetGb), Toast.LENGTH_LONG).show()
                            refreshStatus()
                        } else {
                            showSimpleDialog(
                                getString(R.string.dialog_resize_error_title),
                                res.stderr.ifBlank { res.stdout.ifBlank { "exit ${res.exitCode}" } },
                            )
                        }
                    }
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    override fun onRequestImportImage() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog(getString(R.string.dialog_active_session_title), getString(R.string.dialog_active_session_image))
            return
        }
        val distros = ImageCatalog.SUPPORTED_DISTROS.toTypedArray()
        var chosen = distros.indexOf(currentStatus.distro).takeIf { it >= 0 } ?: 0
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_import_type_title)
            .setSingleChoiceItems(distros, chosen) { _, which -> chosen = which }
            .setPositiveButton(R.string.dialog_choose_file) { _, _ ->
                pendingImportDistro = distros[chosen]
                openDocumentLauncher.launch(arrayOf("*/*"))
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    override fun onRequestDownloadImage() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog(getString(R.string.dialog_active_session_title), getString(R.string.dialog_active_session_download))
            return
        }
        val choices = arrayOf(
            getString(R.string.choice_github_releases),
            getString(R.string.choice_direct_url),
        )
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_download_title)
            .setItems(choices) { _, which ->
                when (which) {
                    0 -> fetchAndPickGitHubRelease()
                    1 -> showDirectUrlDialog()
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    override fun onRequestOpenLogs() {
        startActivity(Intent(this, LogViewerActivity::class.java))
    }

    override fun onRequestPersistReset() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog(getString(R.string.dialog_active_session_title), getString(R.string.dialog_active_session_persist))
            return
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_persist_title)
            .setMessage(R.string.dialog_persist_message)
            .setPositiveButton(R.string.dialog_confirm) { _, _ ->
                setBusy(true, getString(R.string.status_persist_resetting), indeterminate = true)
                ioExecutor.execute {
                    val res = stageManager.resetPersistence()
                    runOnUiThread {
                        setBusy(false)
                        if (res.ok) {
                            Toast.makeText(this, R.string.toast_persist_reset_ok, Toast.LENGTH_SHORT).show()
                        } else {
                            showSimpleDialog(
                                getString(R.string.error_generic_title),
                                res.stderr.ifBlank { getString(R.string.error_persist_reset) },
                            )
                        }
                        refreshStatus()
                    }
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    override fun onRequestSecurityInfo() {
        showSimpleDialog(
            getString(R.string.pref_security_title),
            getString(R.string.dialog_security_message),
        )
    }

    private fun confirmAndLaunch() {
        if (busy || !currentStatus.readyToLaunch) return
        val shareInfo = if (currentOptions.shareMode == ShareMode.RW) {
            getString(R.string.dialog_launch_rw_warn)
        } else {
            getString(R.string.dialog_launch_share_info, getString(currentOptions.shareMode.labelRes))
        }
        val msg = getString(
            R.string.dialog_launch_message,
            currentStatus.distro.ifBlank { "Linux" },
            getString(currentOptions.desktopMode.labelRes),
            currentOptions.refreshHz,
            shareInfo,
        )
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_launch_title)
            .setMessage(msg)
            .setPositiveButton(R.string.dialog_launch_confirm) { _, _ ->
                setBusy(true, getString(R.string.btn_launching), indeterminate = true)
                ioExecutor.execute {
                    val res = stageManager.launchLinux(currentOptions)
                    runOnUiThread {
                        if (!res.ok) {
                            setBusy(false)
                            showSimpleDialog(
                                getString(R.string.dialog_launch_error_title),
                                res.stderr.ifBlank { res.stdout.ifBlank { "exit ${res.exitCode}" } },
                            )
                        } else {
                            operationStatus.text = getString(R.string.status_launch_started)
                            launchButton.postDelayed({
                                ioExecutor.execute {
                                    val logRes = stageManager.readLog("takeover")
                                    val logTail = logRes.stdout.lines().takeLast(12).joinToString("\n")
                                    val refused = logTail.contains("PREFLIGHT REFUSED") || logTail.contains("ERROR:")
                                    runOnUiThread {
                                        setBusy(false)
                                        if (refused) {
                                            showSimpleDialog(getString(R.string.dialog_launch_preflight_title), logTail)
                                        }
                                        refreshStatus()
                                    }
                                }
                            }, 3500L)
                        }
                    }
                }
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun startImportFromUri(uri: Uri, distro: String) {
        setBusy(true, getString(R.string.status_import_preparing, distro), indeterminate = true)
        ioExecutor.execute {
            val res = stageManager.importFromUri(contentResolver, uri, distro) { copied, total, phase ->
                runOnUiThread {
                    if (total > 0) {
                        val pct = ((copied * 100L) / total).toInt().coerceIn(0, 100)
                        progressBar.isIndeterminate = false
                        progressBar.progress = pct
                        operationStatus.text = "$phase ($pct% — ${StageStatus.formatBytes(copied)})"
                    } else {
                        progressBar.isIndeterminate = true
                        operationStatus.text = "$phase (${StageStatus.formatBytes(copied)})"
                    }
                }
            }
            runOnUiThread {
                setBusy(false)
                if (res.ok) {
                    Toast.makeText(this, R.string.toast_import_ok, Toast.LENGTH_LONG).show()
                    refreshStatus()
                } else {
                    showSimpleDialog(getString(R.string.dialog_import_error_title), res.stderr.ifBlank { res.stdout })
                }
            }
        }
    }

    private fun fetchAndPickGitHubRelease() {
        setBusy(true, getString(R.string.status_fetching_releases), indeterminate = true)
        ioExecutor.execute {
            val catalogResult = runCatching { ImageDownloader.fetchReleaseCatalog() }
            runOnUiThread {
                setBusy(false)
                catalogResult.onSuccess { catalog ->
                    val entries = catalog.images
                    if (entries.isEmpty()) {
                        showSimpleDialog(
                            getString(R.string.dialog_no_images_title),
                            getString(R.string.dialog_no_images_message, ImageCatalog.DEFAULT_RELEASES_API),
                        )
                    } else {
                        val labels = entries.map { e ->
                            val stageNote = if (e.stageBundle != null) getString(R.string.label_with_stage_note) else ""
                            "${e.name} (${e.tag}, ${StageStatus.formatBytes(e.sizeBytes)}$stageNote)"
                        }.toTypedArray()
                        AlertDialog.Builder(this)
                            .setTitle(R.string.dialog_pick_release_title)
                            .setItems(labels) { _, which -> startDownloadAndInstall(entries[which]) }
                            .setNegativeButton(R.string.dialog_cancel, null)
                            .show()
                    }
                }.onFailure { err ->
                    showSimpleDialog(getString(R.string.dialog_releases_error_title), err.message ?: getString(R.string.error_network))
                }
            }
        }
    }

    private fun showDirectUrlDialog() {
        val urlInput = EditText(this).apply {
            hint = getString(R.string.hint_url)
            inputType = InputType.TYPE_TEXT_VARIATION_URI
        }
        val shaInput = EditText(this).apply {
            hint = getString(R.string.hint_sha256)
        }
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val pad = (20 * resources.displayMetrics.density).toInt()
            setPadding(pad, pad / 2, pad, 0)
            addView(urlInput)
            addView(shaInput)
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_url_title)
            .setView(container)
            .setPositiveButton(R.string.dialog_download) { _, _ ->
                val url = urlInput.text.toString().trim()
                val sha = shaInput.text.toString().trim().ifBlank { null }
                if (!ImageCatalog.isValidHttpsUrl(url)) {
                    showSimpleDialog(getString(R.string.dialog_invalid_url_title), getString(R.string.dialog_invalid_url_message))
                    return@setPositiveButton
                }
                val fileName = url.substringAfterLast('/').substringBefore('?').ifBlank { "linux.ext4" }
                val entry = RemoteImageEntry(
                    name = fileName,
                    tag = "direct",
                    distro = ImageCatalog.inferDistro(fileName),
                    downloadUrl = url,
                    sizeBytes = 0L,
                    expectedSha256 = sha,
                )
                startDownloadAndInstall(entry)
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun downloadAndInstallStageSync(stage: RemoteStageEntry) {
        val stageTmp = File(cacheDir, "images/stage_download.tar.gz")
        try {
            runOnUiThread {
                progressBar.isIndeterminate = false
                progressBar.progress = 0
                operationStatus.text = getString(R.string.status_downloading_stage, stage.name)
            }
            val stageOut = ImageDownloader.downloadImage(
                url = stage.downloadUrl,
                destFile = stageTmp,
                gunzip = false,
            ) { downloaded, total ->
                runOnUiThread {
                    if (total > 0) {
                        val pct = ((downloaded * 100L) / total).toInt().coerceIn(0, 100)
                        progressBar.isIndeterminate = false
                        progressBar.progress = pct
                        operationStatus.text = getString(
                            R.string.status_downloading_stage_pct,
                            pct,
                            StageStatus.formatBytes(downloaded),
                        )
                    } else {
                        progressBar.isIndeterminate = true
                        operationStatus.text = getString(
                            R.string.status_downloading_stage_bytes,
                            StageStatus.formatBytes(downloaded),
                        )
                    }
                }
            }
            val expected = stage.expectedSha256?.lowercase()
            if (!expected.isNullOrBlank() && !stageOut.sha256.equals(expected, ignoreCase = true)) {
                throw java.io.IOException(getString(R.string.error_stage_sha, expected, stageOut.sha256))
            }
            runOnUiThread {
                progressBar.isIndeterminate = true
                operationStatus.text = getString(R.string.status_installing_stage)
            }
            val res = stageManager.installStageFile(stageOut.file, stageOut.sha256)
            if (!res.ok) {
                throw java.io.IOException(res.stderr.ifBlank { res.stdout.ifBlank { "exit ${res.exitCode}" } })
            }
        } finally {
            stageTmp.delete()
        }
    }

    private fun startDownloadAndInstallStage(stage: RemoteStageEntry) {
        setBusy(true, getString(R.string.status_downloading_stage, stage.name), indeterminate = true)
        ioExecutor.execute {
            try {
                downloadAndInstallStageSync(stage)
                runOnUiThread {
                    setBusy(false)
                    Toast.makeText(this, getString(R.string.toast_stage_ok, stage.tag), Toast.LENGTH_LONG).show()
                    refreshStatus()
                }
            } catch (e: Exception) {
                runOnUiThread {
                    setBusy(false)
                    showSimpleDialog(
                        getString(R.string.dialog_stage_error_title),
                        e.message ?: getString(R.string.error_network_storage),
                    )
                }
            }
        }
    }

    private fun startDownloadAndInstall(entry: RemoteImageEntry) {
        setBusy(true, getString(R.string.status_preparing_download, entry.name), indeterminate = true)
        ioExecutor.execute {
            val tmpFile = File(cacheDir, "images/download_staging.raw")
            try {
                val stageBundle = entry.stageBundle
                if (stageBundle != null) {
                    downloadAndInstallStageSync(stageBundle)
                }
                runOnUiThread {
                    progressBar.isIndeterminate = true
                    operationStatus.text = getString(R.string.status_downloading_image, entry.name)
                }
                val out = ImageDownloader.downloadImage(
                    url = entry.downloadUrl,
                    destFile = tmpFile,
                    gunzip = entry.isGzipped,
                ) { downloaded, total ->
                    runOnUiThread {
                        if (total > 0) {
                            val pct = ((downloaded * 100L) / total).toInt().coerceIn(0, 100)
                            progressBar.isIndeterminate = false
                            progressBar.progress = pct
                            operationStatus.text = getString(
                                R.string.status_downloading_image_pct,
                                entry.name,
                                pct,
                                StageStatus.formatBytes(downloaded),
                            )
                        } else {
                            progressBar.isIndeterminate = true
                            operationStatus.text = getString(
                                R.string.status_downloading_image_bytes,
                                entry.name,
                                StageStatus.formatBytes(downloaded),
                            )
                        }
                    }
                }
                runOnUiThread {
                    progressBar.isIndeterminate = true
                    operationStatus.text = getString(R.string.status_verifying_installing)
                }
                val expected = entry.expectedSha256?.lowercase()
                if (!expected.isNullOrBlank()) {
                    val matchesRaw = out.sha256.equals(expected, ignoreCase = true)
                    val matchesGz = out.compressedSha256?.equals(expected, ignoreCase = true) == true
                    if (!matchesRaw && !matchesGz) {
                        throw java.io.IOException(
                            getString(R.string.error_image_sha, expected, out.compressedSha256 ?: "n/a", out.sha256),
                        )
                    }
                }
                val res = stageManager.installImageFile(out.file, entry.distro, out.sha256)
                runOnUiThread {
                    setBusy(false)
                    if (res.ok) {
                        val doneMsg = if (stageBundle != null) {
                            getString(R.string.toast_install_both_ok, entry.distro)
                        } else {
                            getString(R.string.toast_install_image_ok, entry.distro)
                        }
                        Toast.makeText(this, doneMsg, Toast.LENGTH_LONG).show()
                        refreshStatus()
                    } else {
                        showSimpleDialog(getString(R.string.dialog_install_error_title), res.stderr.ifBlank { res.stdout })
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    setBusy(false)
                    showSimpleDialog(
                        getString(R.string.dialog_download_error_title),
                        e.message ?: getString(R.string.error_network_storage),
                    )
                }
            } finally {
                tmpFile.delete()
            }
        }
    }

    private fun setBusy(isBusy: Boolean, statusText: String = "", indeterminate: Boolean = true) {
        busy = isBusy
        progressBar.visibility = if (isBusy) View.VISIBLE else View.GONE
        progressBar.isIndeterminate = indeterminate
        operationStatus.visibility = if (isBusy && statusText.isNotBlank()) View.VISIBLE else View.GONE
        operationStatus.text = statusText
        updateHeaderAndButton()
    }

    private fun updateHeaderAndButton() {
        val st = currentStatus
        launchButton.isEnabled = !busy && st.readyToLaunch
        toolbarLayout.setExpandedSubtitle(
            when {
                !st.rootGranted -> getString(R.string.subtitle_need_root)
                st.mounted -> getString(R.string.subtitle_mounted)
                !st.scriptsReady -> getString(R.string.subtitle_no_scripts)
                !st.imageExists -> getString(R.string.subtitle_no_image)
                else -> getString(
                    R.string.subtitle_ready,
                    st.distro.ifBlank { "Linux" },
                    st.imageFstype,
                    st.options.shareMode.envValue,
                )
            },
        )
    }

    private fun showSimpleDialog(title: String, message: String) {
        AlertDialog.Builder(this)
            .setTitle(title)
            .setMessage(message)
            .setPositiveButton(android.R.string.ok, null)
            .show()
    }

    companion object {
        private const val BYTES_PER_GIB = 1024L * 1024L * 1024L
        private const val HEADROOM_BYTES = 4L * BYTES_PER_GIB
    }
}
