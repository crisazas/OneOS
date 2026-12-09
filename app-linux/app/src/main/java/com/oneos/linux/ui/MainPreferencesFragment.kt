package com.oneos.linux.ui

import android.content.Context
import android.os.Bundle
import androidx.appcompat.app.AlertDialog
import androidx.preference.ListPreference
import androidx.preference.Preference
import androidx.preference.PreferenceCategory
import androidx.preference.PreferenceFragmentCompat
import androidx.preference.SwitchPreferenceCompat
import com.oneos.linux.R
import com.oneos.linux.model.DesktopMode
import com.oneos.linux.model.GpuMode
import com.oneos.linux.model.LinuxOptions
import com.oneos.linux.model.ShareMode
import com.oneos.linux.model.StageStatus

class MainPreferencesFragment : PreferenceFragmentCompat() {

    interface HostCallbacks {
        fun refreshStatus()
        fun currentStatusSnapshot(): StageStatus?
        fun onOptionsChanged(newOptions: LinuxOptions)
        fun onRequestInstallStage()
        fun onRequestImportImage()
        fun onRequestDownloadImage()
        fun onRequestOpenLogs()
        fun onRequestPersistReset()
        fun onRequestSecurityInfo()
    }

    private var host: HostCallbacks? = null
    private var currentOptions: LinuxOptions = LinuxOptions()

    private lateinit var prefDevice: Preference
    private lateinit var prefStage: Preference
    private lateinit var prefImage: Preference
    private lateinit var prefShare: ListPreference
    private lateinit var prefDe: ListPreference
    private lateinit var prefHz: ListPreference
    private lateinit var prefGpu: ListPreference
    private lateinit var prefThermal: ListPreference
    private lateinit var prefLockscreen: SwitchPreferenceCompat

    override fun onAttach(context: Context) {
        super.onAttach(context)
        host = context as? HostCallbacks
    }

    override fun onDetach() {
        super.onDetach()
        host = null
    }

    override fun onCreatePreferences(savedInstanceState: Bundle?, rootKey: String?) {
        val ctx = preferenceManager.context
        val screen = preferenceManager.createPreferenceScreen(ctx)

        // 1. System status category
        val catStatus = PreferenceCategory(ctx).apply {
            key = "cat_status"
            title = getString(R.string.cat_status)
        }
        screen.addPreference(catStatus)

        prefDevice = Preference(ctx).apply {
            key = "pref_device"
            isPersistent = false
            title = getString(R.string.pref_device_title)
            summary = "Consultando…"
            setOnPreferenceClickListener { host?.refreshStatus(); true }
        }
        prefStage = Preference(ctx).apply {
            key = "pref_stage"
            isPersistent = false
            title = getString(R.string.pref_stage_title)
            summary = "Consultando…"
            setOnPreferenceClickListener { host?.refreshStatus(); true }
        }
        val prefInstallStage = Preference(ctx).apply {
            key = "pref_install_stage"
            isPersistent = false
            title = getString(R.string.pref_install_stage_title)
            summary = getString(R.string.pref_install_stage_summary)
            setOnPreferenceClickListener { host?.onRequestInstallStage(); true }
        }
        catStatus.addPreference(prefDevice)
        catStatus.addPreference(prefStage)
        catStatus.addPreference(prefInstallStage)

        // 2. Linux image category
        val catImage = PreferenceCategory(ctx).apply {
            key = "cat_image"
            title = getString(R.string.cat_image)
        }
        screen.addPreference(catImage)

        prefImage = Preference(ctx).apply {
            key = "pref_image"
            isPersistent = false
            title = getString(R.string.pref_image_title)
            summary = "Consultando…"
        }
        val prefImport = Preference(ctx).apply {
            key = "pref_import_image"
            isPersistent = false
            title = getString(R.string.pref_import_image_title)
            summary = getString(R.string.pref_import_image_summary)
            setOnPreferenceClickListener { host?.onRequestImportImage(); true }
        }
        val prefDownload = Preference(ctx).apply {
            key = "pref_download_image"
            isPersistent = false
            title = getString(R.string.pref_download_image_title)
            summary = getString(R.string.pref_download_image_summary)
            setOnPreferenceClickListener { host?.onRequestDownloadImage(); true }
        }
        catImage.addPreference(prefImage)
        catImage.addPreference(prefImport)
        catImage.addPreference(prefDownload)

        // 3. Session options (user.env) category
        val catSession = PreferenceCategory(ctx).apply {
            key = "cat_session"
            title = getString(R.string.cat_session)
        }
        screen.addPreference(catSession)

        prefShare = ListPreference(ctx).apply {
            key = "pref_share"
            isPersistent = false
            title = getString(R.string.pref_share_title)
            dialogTitle = getString(R.string.pref_share_title)
            entries = ShareMode.entries.map { it.label }.toTypedArray()
            entryValues = ShareMode.entries.map { it.envValue }.toTypedArray()
            value = ShareMode.RO.envValue
            summary = ShareMode.RO.label
            setOnPreferenceChangeListener { _, newVal ->
                val mode = ShareMode.fromEnv(newVal as? String)
                if (mode == ShareMode.RW && currentOptions.shareMode != ShareMode.RW) {
                    confirmReadWriteMode()
                    false
                } else {
                    applyOptions(currentOptions.copy(shareMode = mode))
                    true
                }
            }
        }
        prefDe = ListPreference(ctx).apply {
            key = "pref_de"
            isPersistent = false
            title = getString(R.string.pref_de_title)
            dialogTitle = getString(R.string.pref_de_title)
            entries = DesktopMode.entries.map { it.label }.toTypedArray()
            entryValues = DesktopMode.entries.map { it.id }.toTypedArray()
            value = DesktopMode.PLASMA_MOBILE.id
            summary = DesktopMode.PLASMA_MOBILE.label
            setOnPreferenceChangeListener { _, newVal ->
                val mode = DesktopMode.fromId(newVal as? String)
                applyOptions(currentOptions.copy(desktopMode = mode))
                true
            }
        }
        prefHz = ListPreference(ctx).apply {
            key = "pref_hz"
            isPersistent = false
            title = getString(R.string.pref_hz_title)
            dialogTitle = getString(R.string.pref_hz_title)
            entries = arrayOf("120 Hz", "90 Hz", "60 Hz")
            entryValues = arrayOf("120", "90", "60")
            value = "120"
            summary = "120 Hz"
            setOnPreferenceChangeListener { _, newVal ->
                val hz = (newVal as? String)?.toIntOrNull() ?: 120
                applyOptions(currentOptions.copy(refreshHz = hz))
                true
            }
        }
        prefGpu = ListPreference(ctx).apply {
            key = "pref_gpu"
            isPersistent = false
            title = getString(R.string.pref_gpu_title)
            dialogTitle = getString(R.string.pref_gpu_title)
            entries = GpuMode.entries.map { it.label }.toTypedArray()
            entryValues = GpuMode.entries.map { it.envValue }.toTypedArray()
            value = GpuMode.AUTO.envValue
            summary = GpuMode.AUTO.label
            setOnPreferenceChangeListener { _, newVal ->
                val gpu = GpuMode.fromEnv(newVal as? String)
                applyOptions(currentOptions.copy(gpuMode = gpu))
                true
            }
        }
        prefThermal = ListPreference(ctx).apply {
            key = "pref_thermal"
            isPersistent = false
            title = getString(R.string.pref_thermal_title)
            dialogTitle = getString(R.string.pref_thermal_title)
            entries = arrayOf("70 °C (frío)", "75 °C (conservador)", "78 °C (equilibrado)", "82 °C (S25 default)", "85 °C (rendimiento)", "Desactivado (0)")
            entryValues = arrayOf("70", "75", "78", "82", "85", "0")
            value = "82"
            summary = "82 °C"
            setOnPreferenceChangeListener { _, newVal ->
                val cap = (newVal as? String)?.toIntOrNull() ?: 82
                applyOptions(currentOptions.copy(thermalCapC = cap))
                true
            }
        }
        prefLockscreen = SwitchPreferenceCompat(ctx).apply {
            key = "pref_lockscreen"
            isPersistent = false
            title = getString(R.string.pref_lockscreen_title)
            summary = getString(R.string.pref_lockscreen_summary)
            isChecked = true
            setOnPreferenceChangeListener { _, newVal ->
                applyOptions(currentOptions.copy(lockscreenEnabled = newVal as? Boolean ?: true))
                true
            }
        }
        catSession.addPreference(prefShare)
        catSession.addPreference(prefDe)
        catSession.addPreference(prefHz)
        catSession.addPreference(prefGpu)
        catSession.addPreference(prefThermal)
        catSession.addPreference(prefLockscreen)

        // 4. Diagnostics & maintenance category
        val catTools = PreferenceCategory(ctx).apply {
            key = "cat_tools"
            title = getString(R.string.cat_tools)
        }
        screen.addPreference(catTools)

        catTools.addPreference(
            Preference(ctx).apply {
                key = "pref_logs"
                isPersistent = false
                title = getString(R.string.pref_logs_title)
                summary = getString(R.string.pref_logs_summary)
                setOnPreferenceClickListener { host?.onRequestOpenLogs(); true }
            },
        )
        catTools.addPreference(
            Preference(ctx).apply {
                key = "pref_persist_reset"
                isPersistent = false
                title = getString(R.string.pref_persist_reset_title)
                summary = getString(R.string.pref_persist_reset_summary)
                setOnPreferenceClickListener { host?.onRequestPersistReset(); true }
            },
        )
        catTools.addPreference(
            Preference(ctx).apply {
                key = "pref_security"
                isPersistent = false
                title = getString(R.string.pref_security_title)
                summary = getString(R.string.pref_security_summary)
                setOnPreferenceClickListener { host?.onRequestSecurityInfo(); true }
            },
        )

        preferenceScreen = screen
        host?.currentStatusSnapshot()?.let { renderStatus(it) }
    }

    fun renderStatus(status: StageStatus) {
        if (!isAdded) return
        currentOptions = status.options

        prefDevice.summary = if (!status.rootGranted) {
            status.errorMessage ?: "Sin permisos root"
        } else {
            val backends = listOfNotNull(
                status.displayBackend.takeIf { it.isNotBlank() },
                status.gpuBackend.takeIf { it.isNotBlank() },
            ).joinToString(" · ")
            if (backends.isNotBlank()) "${status.knownProfileHint}\n$backends" else status.knownProfileHint
        }

        val freeStr = StageStatus.formatBytes(status.freeKb * 1024L)
        val stampStr = if (status.stampRev.isNotBlank()) " · stamp ${status.stampRev}" else ""
        prefStage.summary = when {
            !status.rootGranted -> "No verificable sin root"
            status.scriptsReady -> "Scripts listos$stampStr · Espacio libre: $freeStr"
            else -> "Faltan scripts en /data/local/tmp/oneos · Espacio libre: $freeStr"
        }

        prefImage.summary = if (status.imageExists) {
            val shortSha = status.imageSha.take(12).ifBlank { "sin hash" }
            val modeStr = if (status.directRw) "direct-rw" else if (status.persistExists) "overlay (${StageStatus.formatBytes(status.persistBytes)})" else "overlay"
            "${status.distro.ifBlank { "desconocida" }} · ${status.imageFstype} · ${StageStatus.formatBytes(status.imageBytes)}\n$modeStr · sha256: $shortSha"
        } else {
            "No hay system.raw instalado — importa o descarga una imagen"
        }

        val opts = status.options
        prefShare.value = opts.shareMode.envValue
        prefShare.summary = opts.shareMode.label
        prefDe.value = opts.desktopMode.id
        prefDe.summary = opts.desktopMode.label
        prefHz.value = opts.refreshHz.toString()
        prefHz.summary = "${opts.refreshHz} Hz"
        prefGpu.value = opts.gpuMode.envValue
        prefGpu.summary = opts.gpuMode.label
        prefThermal.value = opts.thermalCapC.toString()
        prefThermal.summary = if (opts.thermalCapC == 0) "Desactivado" else "${opts.thermalCapC} °C"
        prefLockscreen.isChecked = opts.lockscreenEnabled
    }

    private fun confirmReadWriteMode() {
        val ctx = context ?: return
        AlertDialog.Builder(ctx)
            .setTitle(R.string.dialog_rw_title)
            .setMessage(R.string.dialog_rw_message)
            .setPositiveButton(R.string.dialog_rw_confirm) { _, _ ->
                prefShare.value = ShareMode.RW.envValue
                prefShare.summary = ShareMode.RW.label
                applyOptions(currentOptions.copy(shareMode = ShareMode.RW))
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    private fun applyOptions(next: LinuxOptions) {
        currentOptions = next
        host?.onOptionsChanged(next)
    }
}
