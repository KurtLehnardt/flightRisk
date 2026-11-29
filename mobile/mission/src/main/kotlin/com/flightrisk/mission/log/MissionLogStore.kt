package com.flightrisk.mission.log

import java.io.File
import java.io.FileOutputStream

/** A log file as retention sees it: its name and the `t` of its first line. */
data class LogFileInfo(val name: String, val firstT: Long)

/** The retention rule of spec section 7 (`L-RETENTION`). */
object MissionLogRetention {
    /** The number of mission logs kept. */
    const val KEEP = 20

    /**
     * The names to delete, sorted: every file beyond the newest [keep], where files are ordered
     * by the `t` of their first line, then by name.
     */
    fun toDelete(files: List<LogFileInfo>, keep: Int = KEEP): List<String> {
        val oldestFirst = files.sortedWith(compareBy<LogFileInfo>({ it.firstT }, { it.name }))
        val excess = oldestFirst.size - keep
        if (excess <= 0) return emptyList()
        return oldestFirst.take(excess).map { it.name }.sorted()
    }
}

/**
 * The mission logs in app-private storage: one JSON Lines file per mission at
 * `<root>/missions/<uuid>.jsonl` (spec section 7). [root] is the app's private files directory.
 *
 * When a mission's file is created, which happens with its first line, every file beyond the
 * newest [keep] is deleted. Export (the system share sheet) and the "delete local data" paths are
 * app code; they use [files] and [eraseAll].
 */
class MissionLogStore(
    root: File,
    private val keep: Int = MissionLogRetention.KEEP,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    /** The directory holding the mission logs. */
    val dir: File = File(root, DIR_NAME)

    /**
     * The log of [mission], which must be a UUID (it becomes the file name). Opening a mission
     * that already has a file continues it: the next line's `seq` follows the lines already there.
     */
    fun open(mission: String): MissionLog {
        require(UUID_PATTERN.matches(mission)) { "A mission id must be a UUID." }
        val file = File(dir, mission + SUFFIX)
        val written = if (file.isFile) file.useLines { lines -> lines.count { it.isNotEmpty() }.toLong() } else 0L
        return MissionLog(this, file, MissionLogWriter(mission, written))
    }

    /** Every mission log file, newest first (by the `t` of the first line, then by name). */
    fun files(): List<File> = logFiles().sortedWith(
        compareByDescending<Pair<File, Long>> { it.second }.thenByDescending { it.first.name },
    ).map { it.first }

    /** Deletes every mission log. Returns the number of files deleted. */
    @Synchronized
    fun eraseAll(): Int = logFiles().count { (file, _) -> file.delete() }

    @Synchronized
    internal fun write(log: MissionLog, line: String) {
        val created = !log.file.isFile
        if (created) dir.mkdirs()
        FileOutputStream(log.file, true).use { it.write(line.toByteArray(Charsets.UTF_8)) }
        if (created) applyRetention()
    }

    internal fun now(): Long = clock()

    private fun applyRetention() {
        val files = logFiles()
        val byName = files.associate { it.first.name to it.first }
        val doomed = MissionLogRetention.toDelete(files.map { LogFileInfo(it.first.name, it.second) }, keep)
        for (name in doomed) byName[name]?.delete()
    }

    private fun logFiles(): List<Pair<File, Long>> {
        val listed = dir.listFiles { file -> file.isFile && file.name.endsWith(SUFFIX) } ?: return emptyList()
        return listed.map { it to firstT(it) }
    }

    /**
     * The `t` of the file's first line. A file whose first line cannot be read counts as the
     * oldest, so a damaged file is the first one retention deletes.
     */
    private fun firstT(file: File): Long {
        val first = runCatching { file.bufferedReader(Charsets.UTF_8).use { it.readLine() } }.getOrNull()
            ?: return Long.MIN_VALUE
        return FIRST_T.find(first)?.groupValues?.get(1)?.toLongOrNull() ?: Long.MIN_VALUE
    }

    companion object {
        const val DIR_NAME = "missions"
        const val SUFFIX = ".jsonl"
        private val UUID_PATTERN =
            Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
        private val FIRST_T = Regex("^\\{\"v\":1,\"t\":(-?\\d+),")
    }
}

/** One mission's log. Each append stamps the line with the store's wall clock. */
class MissionLog internal constructor(
    private val store: MissionLogStore,
    val file: File,
    private val writer: MissionLogWriter,
) {
    val mission: String get() = writer.mission

    /** Appends one entry. Returns false when the kind is unknown and nothing was written. */
    fun append(kind: String, drone: String?, data: Map<String, Any?>): Boolean = synchronized(this) {
        val line = writer.line(store.now(), kind, drone, data) ?: return false
        store.write(this, line)
        true
    }

    fun append(entry: LogEntry): Boolean = append(entry.kind, entry.drone, entry.data)
}
