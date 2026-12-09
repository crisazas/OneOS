package com.oneos.linux.ui

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.view.View
import android.widget.Button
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
                        "Error al guardar user.env: ${res.stderr.ifBlank { "exit ${res.exitCode}" }}",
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
            showSimpleDialog("Sesión activa", "Regresa a One UI antes de actualizar el runtime Linux.")
            return
        }
        setBusy(true, "Buscando runtime en GitHub Releases…", indeterminate = true)
        ioExecutor.execute {
            val catalogResult = runCatching { ImageDownloader.fetchReleaseCatalog() }
            runOnUiThread {
                setBusy(false)
                catalogResult.onSuccess { catalog ->
                    val stages = catalog.stages
                    if (stages.isEmpty()) {
                        showSimpleDialog(
                            "Sin paquetes de runtime",
                            "No se encontró ningún archivo oneos-*-stage-*.tar.gz en ${ImageCatalog.DEFAULT_RELEASES_API}.",
                        )
                    } else {
                        val labels = stages.map { st ->
                            val dev = st.deviceId.ifBlank { "genérico" }
                            "${st.name} ($dev · ${st.tag} · ${StageStatus.formatBytes(st.sizeBytes)})"
                        }.toTypedArray()
                        AlertDialog.Builder(this)
                            .setTitle("Instalar / actualizar runtime (stage)")
                            .setItems(labels) { _, which -> startDownloadAndInstallStage(stages[which]) }
                            .setNegativeButton(R.string.dialog_cancel, null)
                            .show()
                    }
                }.onFailure { err ->
                    showSimpleDialog("Error al consultar Releases", err.message ?: "Error de red")
                }
            }
        }
    }

    override fun onRequestImportImage() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog("Sesión activa", "Regresa a One UI antes de reemplazar la imagen Linux.")
            return
        }
        val distros = ImageCatalog.SUPPORTED_DISTROS.toTypedArray()
        var chosen = distros.indexOf(currentStatus.distro).takeIf { it >= 0 } ?: 0
        AlertDialog.Builder(this)
            .setTitle("Tipo de imagen a importar")
            .setSingleChoiceItems(distros, chosen) { _, which -> chosen = which }
            .setPositiveButton("Elegir archivo") { _, _ ->
                pendingImportDistro = distros[chosen]
                openDocumentLauncher.launch(arrayOf("*/*"))
            }
            .setNegativeButton(R.string.dialog_cancel, null)
            .show()
    }

    override fun onRequestDownloadImage() {
        if (busy) return
        if (currentStatus.mounted) {
            showSimpleDialog("Sesión activa", "Regresa a One UI antes de descargar e instalar una imagen Linux.")
            return
        }
        val choices = arrayOf(
            "Buscar en GitHub Releases (crisazas/OneOS)",
            "Ingresar URL HTTPS directa (.ext4 / .erofs / .gz)",
        )
        AlertDialog.Builder(this)
            .setTitle("Descargar imagen Linux")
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
            showSimpleDialog("Sesión activa", "No se puede reiniciar persistencia mientras Linux está montado.")
            return
        }
        AlertDialog.Builder(this)
            .setTitle(R.string.dialog_persist_title)
            .setMessage(R.string.dialog_persist_message)
            .setPositiveButton(R.string.dialog_confirm) { _, _ ->
                setBusy(true, "Reiniciando capa persistente…", indeterminate = true)
                ioExecutor.execute {
                    val res = stageManager.resetPersistence()
                    runOnUiThread {
                        setBusy(false)
                        if (res.ok) {
                            Toast.makeText(this, "Capa persistente reiniciada", Toast.LENGTH_SHORT).show()
                        } else {
                            showSimpleDialog("Error", res.stderr.ifBlank { "No se pudo reiniciar persist.img" })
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
            "• El contenedor Linux corre bajo el dominio KernelSU u:r:ksu:s0 sin user/PID namespaces en kernels GKI stock.\n\n" +
                "• Por defecto /mnt/oneui se monta en SOLO LECTURA (ONEOS_SHARE=ro) para proteger tus fotos y archivos de One UI.\n\n" +
                "• Los binarios SUID/SGID del rootfs se desactivan automáticamente para evitar reinicios KDP (WPON) en Samsung.\n\n" +
                "• Ejecuta únicamente software de confianza dentro del escritorio Linux.",
        )
    }

    private fun confirmAndLaunch() {
        if (busy || !currentStatus.readyToLaunch) return
        val shareWarning = if (currentOptions.shareMode == ShareMode.RW) {
            "\n\n⚠ ATENCIÓN: /mnt/oneui está en LECTURA Y ESCRITURA (rw)."
        } else {
            "\n\nAlmacenamiento One UI: ${currentOptions.shareMode.label}"
        }
        val msg = "Se cambiará a ${currentStatus.distro.ifBlank { "Linux" }} (${currentOptions.desktopMode.label}) a ${currentOptions.refreshHz} Hz.\n" +
            "Para volver a One UI mantén Volumen Arriba + Volumen Abajo 3 s o usa «Volver a One UI» dentro de Linux.$shareWarning"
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
                                "No se pudo iniciar Linux",
                                res.stderr.ifBlank { res.stdout.ifBlank { "exit ${res.exitCode}" } },
                            )
                        } else {
                            operationStatus.text = "Cambio iniciado — espera la pantalla de Linux…"
                            launchButton.postDelayed({
                                ioExecutor.execute {
                                    val logRes = stageManager.readLog("takeover")
                                    val logTail = logRes.stdout.lines().takeLast(12).joinToString("\n")
                                    val refused = logTail.contains("PREFLIGHT REFUSED") || logTail.contains("ERROR:")
                                    runOnUiThread {
                                        setBusy(false)
                                        if (refused) {
                                            showSimpleDialog("Inicio rechazado por preflight", logTail)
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
        setBusy(true, "Preparando importación ($distro)…", indeterminate = true)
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
                    Toast.makeText(this, "Imagen Linux instalada correctamente", Toast.LENGTH_LONG).show()
                    refreshStatus()
                } else {
                    showSimpleDialog("Error al importar imagen", res.stderr.ifBlank { res.stdout })
                }
            }
        }
    }

    private fun fetchAndPickGitHubRelease() {
        setBusy(true, "Consultando GitHub Releases…", indeterminate = true)
        ioExecutor.execute {
            val catalogResult = runCatching { ImageDownloader.fetchReleaseCatalog() }
            runOnUiThread {
                setBusy(false)
                catalogResult.onSuccess { catalog ->
                    val entries = catalog.images
                    if (entries.isEmpty()) {
                        showSimpleDialog(
                            "Sin imágenes en Releases",
                            "No se encontraron archivos .ext4/.erofs/.gz en ${ImageCatalog.DEFAULT_RELEASES_API}.\n\nPuedes usar la opción de URL HTTPS directa o importar un archivo local.",
                        )
                    } else {
                        val labels = entries.map { e ->
                            val stageNote = if (e.stageBundle != null) " + runtime sin PC" else ""
                            "${e.name} (${e.tag}, ${StageStatus.formatBytes(e.sizeBytes)}$stageNote)"
                        }.toTypedArray()
                        AlertDialog.Builder(this)
                            .setTitle("Elige una imagen de Releases")
                            .setItems(labels) { _, which -> startDownloadAndInstall(entries[which]) }
                            .setNegativeButton(R.string.dialog_cancel, null)
                            .show()
                    }
                }.onFailure { err ->
                    showSimpleDialog("Error al consultar Releases", err.message ?: "Error de red")
                }
            }
        }
    }

    private fun showDirectUrlDialog() {
        val urlInput = android.widget.EditText(this).apply {
            hint = "https://.../plasma-mobile-rootfs.ext4.gz"
            inputType = android.text.InputType.TYPE_TEXT_VARIATION_URI
        }
        val shaInput = android.widget.EditText(this).apply {
            hint = "SHA-256 esperado (opcional, 64 hex)"
        }
        val container = android.widget.LinearLayout(this).apply {
            orientation = android.widget.LinearLayout.VERTICAL
            val pad = (20 * resources.displayMetrics.density).toInt()
            setPadding(pad, pad / 2, pad, 0)
            addView(urlInput)
            addView(shaInput)
        }
        AlertDialog.Builder(this)
            .setTitle("URL HTTPS de la imagen")
            .setView(container)
            .setPositiveButton("Descargar") { _, _ ->
                val url = urlInput.text.toString().trim()
                val sha = shaInput.text.toString().trim().ifBlank { null }
                if (!ImageCatalog.isValidHttpsUrl(url)) {
                    showSimpleDialog("URL inválida", "Ingresa una URL que empiece por https://")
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
                operationStatus.text = "Descargando runtime ${stage.name}…"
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
                        operationStatus.text = "Descargando runtime… $pct% (${StageStatus.formatBytes(downloaded)})"
                    } else {
                        progressBar.isIndeterminate = true
                        operationStatus.text = "Descargando runtime… ${StageStatus.formatBytes(downloaded)}"
                    }
                }
            }
            val expected = stage.expectedSha256?.lowercase()
            if (!expected.isNullOrBlank() && !stageOut.sha256.equals(expected, ignoreCase = true)) {
                throw java.io.IOException(
                    "SHA-256 de runtime no coincide.\nEsperado: $expected\nDescargado: ${stageOut.sha256}",
                )
            }
            runOnUiThread {
                progressBar.isIndeterminate = true
                operationStatus.text = "Instalando runtime en /data/local/tmp/oneos…"
            }
            val res = stageManager.installStageFile(stageOut.file, stageOut.sha256)
            if (!res.ok) {
                throw java.io.IOException(res.stderr.ifBlank { res.stdout.ifBlank { "Error al instalar runtime (exit ${res.exitCode})" } })
            }
        } finally {
            stageTmp.delete()
        }
    }

    private fun startDownloadAndInstallStage(stage: RemoteStageEntry) {
        setBusy(true, "Descargando ${stage.name}…", indeterminate = true)
        ioExecutor.execute {
            try {
                downloadAndInstallStageSync(stage)
                runOnUiThread {
                    setBusy(false)
                    Toast.makeText(this, "Runtime instalado (${stage.tag}) sin PC", Toast.LENGTH_LONG).show()
                    refreshStatus()
                }
            } catch (e: Exception) {
                runOnUiThread {
                    setBusy(false)
                    showSimpleDialog("Error al instalar runtime", e.message ?: "Error de red/almacenamiento")
                }
            }
        }
    }

    private fun startDownloadAndInstall(entry: RemoteImageEntry) {
        setBusy(true, "Preparando descarga de ${entry.name}…", indeterminate = true)
        ioExecutor.execute {
            val tmpFile = File(cacheDir, "images/download_staging.raw")
            try {
                val stageBundle = entry.stageBundle
                if (stageBundle != null) {
                    downloadAndInstallStageSync(stageBundle)
                }
                runOnUiThread {
                    progressBar.isIndeterminate = true
                    operationStatus.text = "Descargando ${entry.name}…"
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
                            operationStatus.text = "Descargando ${entry.name}… $pct% (${StageStatus.formatBytes(downloaded)})"
                        } else {
                            progressBar.isIndeterminate = true
                            operationStatus.text = "Descargando ${entry.name}… ${StageStatus.formatBytes(downloaded)}"
                        }
                    }
                }
                runOnUiThread {
                    progressBar.isIndeterminate = true
                    operationStatus.text = "Verificando e instalando en system.raw…"
                }
                val expected = entry.expectedSha256?.lowercase()
                if (!expected.isNullOrBlank()) {
                    val matchesRaw = out.sha256.equals(expected, ignoreCase = true)
                    val matchesGz = out.compressedSha256?.equals(expected, ignoreCase = true) == true
                    if (!matchesRaw && !matchesGz) {
                        throw java.io.IOException(
                            "SHA-256 no coincide.\nEsperado: $expected\nDescargado (.gz): ${out.compressedSha256 ?: "n/a"}\nImagen final: ${out.sha256}",
                        )
                    }
                }
                val res = stageManager.installImageFile(out.file, entry.distro, out.sha256)
                runOnUiThread {
                    setBusy(false)
                    if (res.ok) {
                        val doneMsg = if (stageBundle != null) {
                            "Runtime e imagen instalados (${entry.distro}) — listo para iniciar"
                        } else {
                            "Imagen descargada e instalada (${entry.distro})"
                        }
                        Toast.makeText(this, doneMsg, Toast.LENGTH_LONG).show()
                        refreshStatus()
                    } else {
                        showSimpleDialog("Error al instalar imagen", res.stderr.ifBlank { res.stdout })
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    setBusy(false)
                    showSimpleDialog("Error en descarga", e.message ?: "Error de red/almacenamiento")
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
                !st.rootGranted -> "Se requiere acceso root (KernelSU / Magisk / APatch)"
                st.mounted -> "Sesión Linux activa actualmente"
                !st.scriptsReady -> "Sin runtime — toca «Descargar imagen» o «Instalar runtime»"
                !st.imageExists -> "Sin imagen Linux — importa o descarga una imagen"
                else -> "${st.distro.ifBlank { "Linux" }} · ${st.imageFstype} · /mnt/oneui: ${st.options.shareMode.envValue}"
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
}
