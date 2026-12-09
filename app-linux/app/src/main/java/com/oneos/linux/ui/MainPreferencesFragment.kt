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
        fun onRequestResizeImage()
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
    private lateinit var prefResize: Preference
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
            summary = getString(R.string.status_querying)
            setOnPreferenceClickListener { host?.refreshStatus(); true }
        }
        prefStage = Preference(ctx).apply {
            key = "pref_stage"
            isPersistent = false
            title = getString(R.string.pref_stage_title)
            summary = getString(R.string.status_querying)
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

        // 2. Linux image & storage category
        val catImage = PreferenceCategory(ctx).apply {
            key = "cat_image"
            title = getString(R.string.cat_image)
        }
        screen.addPreference(catImage)

        prefImage = Preference(ctx).apply {
            key = "pref_image"
            isPersistent = false
            title = getString(R.string.pref_image_title)
            summary = getString(R.string.status_querying)
        }
        prefResize = Preference(ctx).apply {
            key = "pref_resize_image"
            isPersistent = false
            title = getString(R.string.pref_resize_image_title)
            summary = getString(R.string.pref_resize_image_summary)
            setOnPreferenceClickListener { host?.onRequestResizeImage(); true }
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
        catImage.addPreference(prefResize)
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
            entries = ShareMode.entries.map { getString(it.labelRes) }.toTypedArray()
            entryValues = ShareMode.entries.map { it.envValue }.toTypedArray()
            value = ShareMode.RO.envValue
            summary = getString(ShareMode.RO.labelRes)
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
            entries = DesktopMode.entries.map { getString(it.labelRes) }.toTypedArray()
            entryValues = DesktopMode.entries.map { it.id }.toTypedArray()
            value = DesktopMode.PLASMA_MOBILE.id
            summary = getString(DesktopMode.PLASMA_MOBILE.labelRes)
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
            entries = arrayOf(
                getString(R.string.hz_format, 120),
                getString(R.string.hz_format, 90),
                getString(R.string.hz_format, 60),
            )
            entryValues = arrayOf("120", "90", "60")
            value = "120"
            summary = getString(R.string.hz_format, 120)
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
            entries = GpuMode.entries.map { getString(it.labelRes) }.toTypedArray()
            entryValues = GpuMode.entries.map { it.envValue }.toTypedArray()
            value = GpuMode.AUTO.envValue
            summary = getString(GpuMode.AUTO.labelRes)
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
            entries = arrayOf(
                getString(R.string.thermal_70),
                getString(R.string.thermal_75),
                getString(R.string.thermal_78),
                getString(R.string.thermal_82),
                getString(R.string.thermal_85),
                getString(R.string.thermal_off),
            )
            entryValues = arrayOf("70", "75", "78", "82", "85", "0")
            value = "82"
            summary = getString(R.string.thermal_summary_c, 82)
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

    private fun localizedProfileHint(status: StageStatus): String = when {
        status.deviceId.isNotBlank() -> "${status.deviceId} (${status.deviceName.ifBlank { status.model }})"
        status.model.startsWith("SM-S931") -> getString(R.string.status_profile_missing, "s25", status.model)
        status.model.startsWith("SM-X400") -> getString(R.string.status_profile_missing, "x400", status.model)
        status.model.isNotBlank() -> getString(R.string.status_profile_undeployed, status.model)
        else -> getString(R.string.status_unknown)
    }

    fun renderStatus(status: StageStatus) {
        if (!isAdded) return
        currentOptions = status.options

        prefDevice.summary = if (!status.rootGranted) {
            status.errorMessage ?: getString(R.string.status_no_root)
        } else {
            val profile = localizedProfileHint(status)
            val backends = listOfNotNull(
                status.displayBackend.takeIf { it.isNotBlank() },
                status.gpuBackend.takeIf { it.isNotBlank() },
            ).joinToString(" · ")
            if (backends.isNotBlank()) "$profile\n$backends" else profile
        }

        val freeStr = StageStatus.formatBytes(status.freeKb * 1024L)
        val stampStr = if (status.stampRev.isNotBlank()) getString(R.string.status_stamp_suffix, status.stampRev) else ""
        prefStage.summary = when {
            !status.rootGranted -> getString(R.string.status_no_root_verify)
            status.scriptsReady -> getString(R.string.status_scripts_ready, stampStr, freeStr)
            else -> getString(R.string.status_scripts_missing, freeStr)
        }

        prefImage.summary = if (status.imageExists) {
            val shortSha = status.imageSha.take(12).ifBlank { getString(R.string.status_no_hash) }
            val modeStr = when {
                status.directRw -> getString(R.string.status_mode_direct_rw)
                status.persistExists -> getString(R.string.status_mode_overlay_size, StageStatus.formatBytes(status.persistBytes))
                else -> getString(R.string.status_mode_overlay)
            }
            getString(
                R.string.status_image_summary,
                status.distro.ifBlank { getString(R.string.status_unknown) },
                status.imageFstype,
                StageStatus.formatBytes(status.imageBytes),
                modeStr,
                shortSha,
            )
        } else {
            getString(R.string.status_image_missing)
        }

        prefResize.summary = when {
            !status.rootGranted -> getString(R.string.status_no_root_verify)
            !status.imageExists -> getString(R.string.status_resize_no_image)
            status.imageFstype == "ext4" -> getString(
                R.string.status_resize_ready,
                StageStatus.formatBytes(status.imageBytes),
                "ext4",
                freeStr,
            )
            status.imageFstype == "erofs" && status.persistExists -> getString(
                R.string.status_resize_erofs,
                StageStatus.formatBytes(status.persistBytes),
            )
            else -> getString(R.string.status_resize_no_image)
        }

        val opts = status.options
        prefShare.value = opts.shareMode.envValue
        prefShare.summary = getString(opts.shareMode.labelRes)
        prefDe.value = opts.desktopMode.id
        prefDe.summary = getString(opts.desktopMode.labelRes)
        prefHz.value = opts.refreshHz.toString()
        prefHz.summary = getString(R.string.hz_format, opts.refreshHz)
        prefGpu.value = opts.gpuMode.envValue
        prefGpu.summary = getString(opts.gpuMode.labelRes)
        prefThermal.value = opts.thermalCapC.toString()
        prefThermal.summary = if (opts.thermalCapC == 0) {
            getString(R.string.thermal_summary_off)
        } else {
            getString(R.string.thermal_summary_c, opts.thermalCapC)
        }
        prefLockscreen.isChecked = opts.lockscreenEnabled
    }

    private fun confirmReadWriteMode() {
        val ctx = context ?: return
        AlertDialog.Builder(ctx)
            .setTitle(R.string.dialog_rw_title)
            .setMessage(R.string.dialog_rw_message)
            .setPositiveButton(R.string.dialog_rw_confirm) { _, _ ->
                prefShare.value = ShareMode.RW.envValue
                prefShare.summary = getString(ShareMode.RW.labelRes)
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
