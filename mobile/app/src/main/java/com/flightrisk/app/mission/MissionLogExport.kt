package com.flightrisk.app.mission

import android.content.Context
import android.content.Intent
import androidx.core.content.FileProvider
import com.flightrisk.mission.log.MissionLogStore
import java.io.File

/** Shares the newest mission log. A fake stands in for it in tests. */
fun interface LogExporter {
    /** Opens the system share sheet for the newest log. Returns false when there is no log. */
    fun export(): Boolean
}

/**
 * Copies the newest log into the cache folder the FileProvider already serves, and opens the share sheet for the
 * copy. The copy is replaced by the next export and is cleared with the cache.
 */
class ShareLogExporter(private val context: Context, private val store: MissionLogStore) : LogExporter {
    override fun export(): Boolean {
        val newest = store.files().firstOrNull() ?: return false
        val dir = File(context.cacheDir, EXPORT_DIR).apply { mkdirs() }
        dir.listFiles()?.forEach { it.delete() }
        val copy = File(dir, newest.name)
        newest.copyTo(copy, overwrite = true)
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", copy)
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        return true
    }

    companion object {
        const val EXPORT_DIR = "mission-logs"
    }
}
