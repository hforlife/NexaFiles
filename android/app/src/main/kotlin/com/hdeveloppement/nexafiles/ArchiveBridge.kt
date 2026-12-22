package com.hdeveloppement.nexafiles

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import com.github.junrar.Archive
import com.github.junrar.rarfile.FileHeader
import me.zhanghai.android.libarchive.Archive as LibArchive
import me.zhanghai.android.libarchive.ArchiveEntry
import me.zhanghai.android.libarchive.ArchiveException
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.apache.commons.compress.archivers.sevenz.SevenZArchiveEntry
import org.apache.commons.compress.archivers.sevenz.SevenZFile
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * RAR/7Z read-only bridge. An archive is opened and indexed once per session
 * ("open"), entries are then read by name ("readEntry") until "close".
 */
class ArchiveBridge(private val context: Context, messenger: BinaryMessenger) {
    private val io = Executors.newFixedThreadPool(2)
    private val main = Handler(Looper.getMainLooper())
    private val sessions = ConcurrentHashMap<Long, Session>()
    private val nextId = AtomicLong(1)

    private interface Session : Closeable {
        val entries: List<Map<String, Any?>>
        fun read(name: String): ByteArray
        /** Streams one entry to [output] without holding it in memory. */
        fun extractTo(name: String, output: File)
    }

    /** Entries above this size are never read into a byte array (Java heap). */
    private val maxInMemoryEntry = 32L * 1024 * 1024

    class PasswordRequired : Exception("Mot de passe requis")
    class WrongPassword : Exception("Mot de passe incorrect")

    private inner class RarSession(file: File, private val password: String?) : Session {
        private val archive = try {
            if (password == null) Archive(file) else Archive(file, password)
        } catch (e: com.github.junrar.exception.NotRarArchiveException) {
            throw e
        } catch (e: com.github.junrar.exception.UnsupportedRarEncryptedException) {
            throw e
        } catch (e: com.github.junrar.exception.RarException) {
            // Header-encrypted archives cannot even be indexed without the key.
            val headerLocked = e is com.github.junrar.exception.CorruptHeaderException ||
                e is com.github.junrar.exception.MainHeaderNullException
            when {
                password != null -> throw WrongPassword()
                headerLocked -> throw PasswordRequired()
                else -> throw e
            }
        }
        private val headers: Map<String, FileHeader> = archive.fileHeaders.associateBy { it.fileName }
        override val entries = archive.fileHeaders.map { h ->
            mapOf("name" to h.fileName, "size" to h.fullUnpackSize, "compressedSize" to h.fullPackSize,
                "directory" to h.isDirectory, "encrypted" to h.isEncrypted)
        }
        override fun read(name: String): ByteArray {
            val header = headers[name] ?: error("Entrée absente")
            if (header.isEncrypted && password == null) throw PasswordRequired()
            require(header.fullUnpackSize in 0..maxInMemoryEntry) { "Entrée trop volumineuse pour être lue en mémoire" }
            return try {
                ByteArrayOutputStream().use { out -> archive.extractFile(header, out); out.toByteArray() }
            } catch (e: Exception) {
                if (header.isEncrypted) throw WrongPassword() else throw e
            }
        }
        override fun extractTo(name: String, output: File) {
            val header = headers[name] ?: error("Entrée absente")
            if (header.isEncrypted && password == null) throw PasswordRequired()
            try {
                output.outputStream().buffered().use { out -> archive.extractFile(header, out) }
            } catch (e: Exception) {
                if (header.isEncrypted) throw WrongPassword() else throw e
            }
        }
        override fun close() = archive.close()
    }

    /**
     * RAR5, which junrar cannot read, through libarchive. Its reader only goes
     * forward: the index is built once, then each read walks the headers again
     * to the entry (skipping an entry is a seek in the file, not a decode).
     */
    private inner class LibArchiveSession(private val file: File, private val password: String?) : Session {
        private val encryptedNames = mutableSetOf<String>()
        override val entries: List<Map<String, Any?>>

        init {
            val found = mutableListOf<Triple<String, Long, Boolean>>()
            pass { archive ->
                while (true) {
                    val entry = LibArchive.readNextHeader(archive)
                    if (entry == 0L) break
                    val name = nameOf(entry)
                    val encrypted = ArchiveEntry.isEncrypted(entry)
                    if (encrypted) encryptedNames += name
                    found += Triple(name, if (ArchiveEntry.sizeIsSet(entry)) ArchiveEntry.size(entry) else -1L,
                        ArchiveEntry.filetype(entry) == ArchiveEntry.AE_IFDIR)
                }
            }
            // No packed size per entry: each one gets its share of the
            // archive, as for 7z, for the compression-ratio check.
            val total = found.sumOf { maxOf(it.second, 0L) }
            val bytes = file.length()
            entries = found.map { (name, size, directory) ->
                val share = if (total > 0 && size > 0) maxOf(1L, (bytes.toDouble() * size / total).toLong()) else 0L
                mapOf("name" to name, "size" to size, "compressedSize" to share,
                    "directory" to directory, "encrypted" to (name in encryptedNames))
            }
        }

        private fun nameOf(entry: Long): String =
            ArchiveEntry.pathnameUtf8(entry) ?: String(ArchiveEntry.pathname(entry) ?: ByteArray(0), Charsets.UTF_8)

        /** Opens the archive for one walk through its headers. */
        private fun <T> pass(block: (Long) -> T): T {
            val archive = LibArchive.readNew()
            try {
                LibArchive.readSupportFilterAll(archive)
                LibArchive.readSupportFormatAll(archive)
                password?.let { LibArchive.readAddPassphrase(archive, it.toByteArray()) }
                LibArchive.readOpenFileName(archive, file.path.toByteArray(), 64 * 1024)
                return block(archive)
            } catch (e: ArchiveException) {
                throw java.io.IOException(e.message ?: "Archive illisible", e)
            } finally {
                LibArchive.readFree(archive)
            }
        }

        private fun copy(name: String, out: OutputStream, limit: Long) = pass { archive ->
            var entry = LibArchive.readNextHeader(archive)
            while (entry != 0L && nameOf(entry) != name) entry = LibArchive.readNextHeader(archive)
            if (entry == 0L) error("Entrée absente")
            val buffer = ByteBuffer.allocateDirect(256 * 1024)
            val chunk = ByteArray(buffer.capacity())
            var written = 0L
            try {
                while (true) {
                    buffer.clear()
                    LibArchive.readData(archive, buffer)
                    buffer.flip()
                    val n = buffer.remaining()
                    if (n == 0) break
                    written += n
                    require(written <= limit) { "Entrée trop volumineuse pour être lue en mémoire" }
                    buffer.get(chunk, 0, n)
                    out.write(chunk, 0, n)
                }
            } catch (e: ArchiveException) {
                // libarchive cannot decrypt RAR5 at all.
                if (name in encryptedNames) error("Archive RAR5 chiffrée : non prise en charge")
                throw e
            }
        }

        override fun read(name: String): ByteArray =
            ByteArrayOutputStream().use { out -> copy(name, out, maxInMemoryEntry); out.toByteArray() }

        override fun extractTo(name: String, output: File) {
            output.outputStream().buffered().use { out -> copy(name, out, Long.MAX_VALUE) }
        }

        override fun close() {}
    }

    /** RAR4 with junrar (passwords), RAR5 and anything junrar refuses with libarchive. */
    private fun openRar(file: File, password: String?): Session {
        val head = ByteArray(8).also { buf -> file.inputStream().use { it.read(buf) } }
        val rar5 = head.contentEquals(byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00))
        if (rar5) return LibArchiveSession(file, password)
        return try {
            RarSession(file, password)
        } catch (e: com.github.junrar.exception.RarException) {
            try { LibArchiveSession(file, password) } catch (_: Exception) { throw e }
        }
    }

    private inner class SevenZipSession(file: File, password: String?) : Session {
        private val seven = try {
            SevenZFile.builder().setFile(file).apply { if (password != null) setPassword(password.toCharArray()) }.get()
        } catch (_: org.apache.commons.compress.PasswordRequiredException) {
            throw PasswordRequired()
        } catch (e: java.io.IOException) {
            // Encrypted headers with a wrong key fail while reading the index.
            if (password != null) throw WrongPassword() else throw e
        }
        private val byName: Map<String, SevenZArchiveEntry> = seven.entries.associateBy { it.name }
        private fun encrypted(e: SevenZArchiveEntry) = runCatching {
            e.contentMethods.any { it.method == org.apache.commons.compress.archivers.sevenz.SevenZMethod.AES256SHA256 }
        }.getOrDefault(false)
        private val locked = password == null
        // 7z compresses entries together (solid blocks): there is no packed
        // size per entry. Each one gets its share of the archive, so the
        // compression-ratio check (zip bombs) applies to the archive as a whole.
        private val archiveBytes = file.length()
        private val unpackedBytes = seven.entries.sumOf { maxOf(it.size, 0L) }
        override val entries = seven.entries.map { e ->
            val share = if (unpackedBytes > 0 && e.size > 0) maxOf(1L, (archiveBytes.toDouble() * e.size / unpackedBytes).toLong()) else 0L
            mapOf("name" to e.name, "size" to e.size, "compressedSize" to share,
                "directory" to e.isDirectory, "encrypted" to encrypted(e))
        }
        override fun read(name: String): ByteArray {
            val entry = byName[name] ?: error("Entrée absente")
            require(entry.size in 0..maxInMemoryEntry) { "Entrée trop volumineuse pour être lue en mémoire" }
            return guarded(entry) { seven.getInputStream(entry).use { it.readBytes() } }
        }
        override fun extractTo(name: String, output: File) {
            val entry = byName[name] ?: error("Entrée absente")
            guarded(entry) { seven.getInputStream(entry).use { input -> output.outputStream().use { input.copyTo(it, 64 * 1024) } } }
        }
        private fun <T> guarded(entry: SevenZArchiveEntry, block: () -> T): T = try {
            block()
        } catch (_: org.apache.commons.compress.PasswordRequiredException) {
            throw PasswordRequired()
        } catch (e: java.io.IOException) {
            if (encrypted(entry)) { if (locked) throw PasswordRequired() else throw WrongPassword() } else throw e
        }
        override fun close() = seven.close()
    }

    private val channel = MethodChannel(messenger, "nexa_file/archives")
    private val cancelled = java.util.Collections.newSetFromMap(ConcurrentHashMap<String, Boolean>())

    init {
        channel.setMethodCallHandler { call, result ->
            io.execute {
                try {
                    val value = handle(call)
                    main.post { result.success(value) }
                } catch (e: PasswordRequired) {
                    main.post { result.error("PASSWORD_REQUIRED", e.message, null) }
                } catch (e: WrongPassword) {
                    main.post { result.error("WRONG_PASSWORD", e.message, null) }
                } catch (e: Exception) {
                    main.post { result.error("ARCHIVE", e.message ?: "Archive illisible", e.javaClass.name) }
                } catch (e: OutOfMemoryError) {
                    // An Error, not an Exception: uncaught it would kill the app.
                    main.post { result.error("ARCHIVE", "Mémoire insuffisante pour lire cette entrée", e.javaClass.name) }
                }
            }
        }
    }

    private fun handle(call: MethodCall): Any? = when (call.method) {
        "open" -> {
            val file = materialize(Uri.parse(call.argument<String>("uri")!!))
            val password = call.argument<String>("password")
            val session = when (call.argument<String>("format")) {
                "rar" -> openRar(file, password)
                "sevenZip" -> SevenZipSession(file, password)
                else -> error("Format natif non pris en charge")
            }
            val id = nextId.getAndIncrement()
            sessions[id] = session
            mapOf("session" to id, "entries" to session.entries)
        }
        "readEntry" -> {
            val session = sessions[call.argument<Number>("session")!!.toLong()] ?: error("Archive fermée")
            // Archive readers are not thread-safe; one read at a time per session.
            synchronized(session) { session.read(call.argument<String>("name")!!) }
        }
        "extractEntry" -> {
            val session = sessions[call.argument<Number>("session")!!.toLong()] ?: error("Archive fermée")
            val output = File(call.argument<String>("output")!!)
            output.parentFile?.mkdirs()
            try {
                synchronized(session) { session.extractTo(call.argument<String>("name")!!, output) }
            } catch (e: Throwable) {
                output.delete()
                throw e
            }
            output.length()
        }
        "close" -> {
            sessions.remove(call.argument<Number>("session")!!.toLong())?.let { synchronized(it) { it.close() } }
            null
        }
        "create7z" -> {
            create7z(
                call.argument<String>("job")!!,
                call.argument<List<String>>("sources")!!.map(::File),
                File(call.argument<String>("output")!!),
            )
            null
        }
        "cancel" -> { cancelled.add(call.argument<String>("job")!!); null }
        else -> error("Méthode archive inconnue")
    }

    /** Writes a 7z of [sources] (folders recursively), reporting each entry. */
    private fun create7z(job: String, sources: List<File>, output: File) {
        cancelled.remove(job)
        val items = mutableListOf<Pair<File, String>>()
        fun walk(file: File, name: String) {
            items += file to name
            if (file.isDirectory) file.listFiles()?.sortedBy { it.name }?.forEach { walk(it, "$name/${it.name}") }
        }
        sources.forEach { walk(it, it.name) }
        val total = items.size
        try {
            org.apache.commons.compress.archivers.sevenz.SevenZOutputFile(output).use { out ->
                val buffer = ByteArray(64 * 1024)
                items.forEachIndexed { index, (file, name) ->
                    if (job in cancelled) throw java.util.concurrent.CancellationException()
                    out.putArchiveEntry(out.createArchiveEntry(file, name))
                    if (file.isFile) file.inputStream().use { input ->
                        while (true) {
                            if (job in cancelled) throw java.util.concurrent.CancellationException()
                            val read = input.read(buffer)
                            if (read < 0) break
                            out.write(buffer, 0, read)
                        }
                    }
                    out.closeArchiveEntry()
                    main.post {
                        channel.invokeMethod("progress", mapOf("job" to job, "done" to index + 1, "total" to total, "current" to name))
                    }
                }
            }
        } catch (e: Exception) {
            output.delete()
            throw e
        } finally {
            cancelled.remove(job)
        }
    }

    /** Local files are used in place; only content:// sources are copied to the cache. */
    @Synchronized private fun materialize(uri: Uri): File {
        if (uri.scheme == "file") return File(requireNotNull(uri.path)).also { require(it.isFile && it.length() > 0L) { "Fichier introuvable ou vide" } }
        val dir = File(context.cacheDir, "archive_sources").apply { mkdirs() }
        val file = File(dir, "${uri.toString().hashCode().toUInt()}.source")
        if (!file.exists() || file.length() == 0L) {
            context.contentResolver.openInputStream(uri).use { input -> requireNotNull(input) { "Source inaccessible" }; file.outputStream().use { input.copyTo(it) } }
        }
        require(file.length() > 0L) { "Le fichier source est vide" }
        return file
    }
}
