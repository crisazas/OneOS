package com.oneos.linux.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.oneos.linux.R
import com.oneos.linux.root.LinuxStageManager
import dev.oneuiproject.oneui.layout.ToolbarLayout
import java.util.concurrent.Executors

class LogViewerActivity : AppCompatActivity() {

    private lateinit var stageManager: LinuxStageManager
    private lateinit var logContent: TextView
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var activeKey: String = "takeover"

    private val logEntries = listOf(
        "takeover" to "takeover.log",
        "session-inner" to "session-inner",
        "kwin" to "kwin.log",
        "dex" to "DeX",
        "gpu-choice" to "GPU",
        "fsck" to "fsck",
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_log_viewer)

        stageManager = LinuxStageManager(this)
        val toolbar = findViewById<ToolbarLayout>(R.id.log_toolbar_layout)
        val tabs = findViewById<LinearLayout>(R.id.log_tabs)
        logContent = findViewById(R.id.log_content)
        val copyBtn = findViewById<Button>(R.id.btn_copy_log)

        toolbar.setTitle(getString(R.string.logs_title))
        toolbar.setNavigationButtonAsBack()
        toolbar.setNavigationButtonOnClickListener { onBackPressedDispatcher.onBackPressed() }

        ViewCompat.setOnApplyWindowInsetsListener(toolbar) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            view.setPadding(view.paddingLeft, bars.top, view.paddingRight, bars.bottom)
            insets
        }

        val gap = (8 * resources.displayMetrics.density).toInt()
        for ((key, label) in logEntries) {
            val btn = Button(this).apply {
                text = label
                setOnClickListener { loadLog(key) }
            }
            val lp = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = gap }
            tabs.addView(btn, lp)
        }

        copyBtn.setOnClickListener {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("OneOS Linux $activeKey", logContent.text))
            Toast.makeText(this, R.string.logs_copied, Toast.LENGTH_SHORT).show()
        }

        loadLog(activeKey)
    }

    override fun onDestroy() {
        super.onDestroy()
        ioExecutor.shutdownNow()
    }

    private fun loadLog(key: String) {
        activeKey = key
        logContent.text = "Cargando $key…"
        ioExecutor.execute {
            val res = stageManager.readLog(key)
            val text = if (res.ok) {
                res.stdout.ifBlank { "(Log vacío)" }
            } else {
                "Error leyendo $key:\n${res.stderr}"
            }
            runOnUiThread { logContent.text = text }
        }
    }
}
