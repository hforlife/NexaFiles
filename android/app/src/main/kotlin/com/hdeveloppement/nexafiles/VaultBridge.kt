package com.hdeveloppement.nexafiles

import android.app.KeyguardManager
import android.content.Intent
import android.media.MediaScannerConnection
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.KeyStore
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Error shown as is to the user. */
class VaultException(val code: String, message: String) : Exception(message)

/**
 * The vault ("nexa_file/vault"): files encrypted with AES-256-GCM in the
 * app's private storage, out of reach of other apps, the gallery and a
 * computer plugged over USB.
 *
 * One random master key encrypts everything. It is stored twice, wrapped:
 *  - by a key derived from the vault code: PBKDF2, then an HMAC by a
 *    non-exportable Keystore key. Guessing codes therefore needs this very
 *    phone (where wrong codes are slowed down): a copy of the files cannot
 *    be attacked on a computer, even with a 4-digit PIN;
 *  - by a non-exportable Keystore key: used after a fingerprint or face
 *    check, and by the reset, which first requires the phone's own screen
 *    lock. The vault is never weaker than the phone lock, which is what the
 *    user chose for forgotten codes.
 *
 * The price: uninstalling the app or clearing its data erases the vault.
 *
 * The master key stays in this process (never sent to Dart) while the vault
 * is open; lock() forgets it and removes the decrypted copies.
 */
class VaultBridge(
    private val activity: FragmentActivity,
    messenger: BinaryMessenger,
    private val storage: StorageBridge,
) {
    private val channel = MethodChannel(messenger, "nexa_file/vault")
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val random = SecureRandom()

    private val root get() = File(activity.filesDir, "vault")
    private val configFile get() = File(root, "vault.json")
    private val indexFile get() = File(root, "index.bin")
    private val objects get() = File(root, "objects")
    private val thumbs get() = File(root, "thumbs")

    /** Decrypted copies opened in the readers; private to the app. */
    private val openDir get() = File(activity.cacheDir, "vault_open")

    @Volatile private var key: SecretKey? = null

    /** When the phone lock was last confirmed for a reset. */
    @Volatile private var resetAllowedAt = 0L

    init {
        channel.setMethodCallHandler(::handle)
        // Decrypted copies left by a crash or a killed process.
        worker.execute { runCatching { openDir.deleteRecursively() } }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> background(result) { status() }
            "authenticate" -> authenticate(call.argument<String>("purpose") ?: "unlock", result)
            "secure" -> {
                if (call.arguments == true) activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                else activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                result.success(null)
            }
            "lockSettings" -> {
                runCatching { activity.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS)) }
                result.success(null)
            }
            "create" -> background(result) {
                create(call.argument("secret")!!, call.argument("kind")!!,
                    call.argument("biometric") ?: false, call.argument("exportDir")!!)
            }
            "unlock" -> background(result) { unlock(call.argument("secret")!!) }
            "lock" -> background(result) { lock(); null }
            "list" -> background(result) { requireKey(); loadIndex().toMaps() }
            "thumb" -> background(result) { thumb(call.argument("id")!!) }
            "add" -> background(result) { add(call.argument("path")!!, call.argument("delete") ?: true) }
            "open" -> background(result) { open(call.argument("id")!!) }
            "export" -> background(result) { export(call.argument("id")!!, call.argument("dir")!!) }
            "remove" -> background(result) { remove(call.argument("id")!!); null }
            "rename" -> background(result) { rename(call.argument("id")!!, call.argument("name")!!); null }
            "changeSecret" -> background(result) {
                changeSecret(call.argument("old")!!, call.argument("secret")!!, call.argument("kind")!!)
            }
            "setBiometric" -> background(result) { update { it.put("biometric", call.arguments == true) }; null }
            "setExportDir" -> background(result) { update { it.put("exportDir", call.arguments as String) }; null }
            "reset" -> background(result) { reset(call.argument("dir")!!) }
            else -> result.notImplemented()
        }
    }

    private fun background(result: MethodChannel.Result, block: () -> Any?) {
        worker.execute {
            try {
                val value = block()
                main.post { result.success(value) }
            } catch (e: VaultException) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: Exception) {
                main.post { result.error("VAULT", e.message ?: e.toString(), null) }
            }
        }
    }

    // ---- State ------------------------------------------------------------

    private fun readConfig(): JSONObject? =
        runCatching { JSONObject(configFile.readText()) }.getOrNull()

    private fun config(): JSONObject =
        readConfig() ?: throw VaultException("NO_VAULT", "Aucun coffre n’a été créé.")

    private fun writeConfig(cfg: JSONObject) = atomicWrite(configFile, cfg.toString().toByteArray())

    private fun update(change: (JSONObject) -> Unit) {
        requireKey()
        writeConfig(config().also(change))
    }

    private fun requireKey(): SecretKey =
        key ?: throw VaultException("LOCKED", "Le coffre est verrouillé.")

    private fun status(): Map<String, Any?> {
        val cfg = readConfig()
        val keyguard = activity.getSystemService(KeyguardManager::class.java)
        val biometric = when (BiometricManager.from(activity).canAuthenticate(BIOMETRIC_WEAK)) {
            BiometricManager.BIOMETRIC_SUCCESS -> "available"
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "notEnrolled"
            else -> "none"
        }
        return mapOf(
            "exists" to (cfg != null),
            "unlocked" to (key != null && cfg != null),
            "kind" to cfg?.optString("kind"),
            "biometric" to (cfg?.optBoolean("biometric") ?: false),
            "exportDir" to cfg?.optString("exportDir"),
            "deviceSecure" to (keyguard?.isDeviceSecure ?: false),
            "biometricState" to biometric,
        )
    }

    // ---- Keys -------------------------------------------------------------

    /**
     * PBKDF2-HMAC-SHA256 (one 32-byte block) on the platform's native HMAC:
     * the Java SecretKeyFactory took more than 30 s here; this takes well
     * under one. Then bound to this phone by the Keystore HMAC key.
     */
    private fun derive(secret: String, salt: ByteArray, iterations: Int): SecretKey {
        if (secret.isEmpty()) throw VaultException("CODE", "Code vide.")
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        mac.update(salt)
        var u = mac.doFinal(byteArrayOf(0, 0, 0, 1))
        val t = u.copyOf()
        repeat(iterations - 1) {
            u = mac.doFinal(u)
            for (i in t.indices) t[i] = (t[i].toInt() xor u[i].toInt()).toByte()
        }
        val pepper = pepperKey(false) ?: throw VaultException(
            "NO_DEVICE_KEY", "La clé de ce téléphone a disparu : le coffre ne peut plus être ouvert.",
        )
        val bound = Mac.getInstance("HmacSHA256").apply { init(pepper) }.doFinal(t)
        t.fill(0)
        return SecretKeySpec(bound, "AES")
    }

    /**
     * Iterations that take about [TARGET_NS] on this phone: a guess costs
     * the same everywhere, without an unlock lasting seconds on a slow one.
     */
    private fun calibrate(): Int {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(ByteArray(16).also(random::nextBytes), "HmacSHA256"))
        var u = ByteArray(32)
        val t = ByteArray(32)
        fun run(n: Int) = repeat(n) {
            u = mac.doFinal(u)
            for (i in t.indices) t[i] = (t[i].toInt() xor u[i].toInt()).toByte()
        }
        run(1_000) // warm-up
        val n = 5_000
        val start = SystemClock.elapsedRealtimeNanos()
        run(n)
        val perIteration = ((SystemClock.elapsedRealtimeNanos() - start) / n).coerceAtLeast(1)
        return (TARGET_NS / perIteration).coerceIn(MIN_ITERATIONS.toLong(), MAX_ITERATIONS.toLong()).toInt()
    }

    /** Never leaves the secure hardware: binds the vault code to this phone. */
    private fun pepperKey(create: Boolean): SecretKey? {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(PEPPER, null) as? SecretKey)?.let { return it }
        if (!create) return null
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore")
        generator.init(KeyGenParameterSpec.Builder(PEPPER, KeyProperties.PURPOSE_SIGN).build())
        return generator.generateKey()
    }

    private fun seal(k: SecretKey, plain: ByteArray): ByteArray {
        val nonce = ByteArray(12).also(random::nextBytes)
        val cipher = Cipher.getInstance(GCM)
        cipher.init(Cipher.ENCRYPT_MODE, k, GCMParameterSpec(128, nonce))
        return nonce + cipher.doFinal(plain)
    }

    private fun unseal(k: SecretKey, blob: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(GCM)
        cipher.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(128, blob, 0, 12))
        return cipher.doFinal(blob, 12, blob.size - 12)
    }

    private fun deviceKey(create: Boolean): SecretKey? {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        if (!create) return null
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private fun deleteDeviceKey() = runCatching {
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(ALIAS)
    }

    private fun deletePepper() = runCatching {
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(PEPPER)
    }

    /** The Keystore chooses the nonce itself. */
    private fun sealWithDevice(k: SecretKey, plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(GCM)
        cipher.init(Cipher.ENCRYPT_MODE, k)
        return cipher.iv + cipher.doFinal(plain)
    }

    private fun masterFromDevice(cfg: JSONObject): SecretKey {
        val device = deviceKey(false)
        val wrapped = cfg.optString("wrapD")
        if (device == null || wrapped.isEmpty()) throw VaultException(
            "NO_DEVICE_KEY",
            "Ce téléphone ne peut plus ouvrir le coffre sans son code (application réinstallée ?). " +
                "Ouvrez-le une fois avec le code pour réactiver l’empreinte et la réinitialisation.",
        )
        return try {
            SecretKeySpec(unseal(device, b64(wrapped)), "AES")
        } catch (e: Exception) {
            throw VaultException("NO_DEVICE_KEY", "La clé de ce téléphone ne correspond plus au coffre. Ouvrez-le avec le code.")
        }
    }

    private fun wrapForSecret(cfg: JSONObject, secret: String, kind: String, master: SecretKey) {
        val salt = ByteArray(16).also(random::nextBytes)
        val iterations = calibrate()
        val wrapping = derive(secret, salt, iterations)
        cfg.put("kind", kind)
            .put("kdf", "pbkdf2-sha256+keystore")
            .put("iterations", iterations)
            .put("salt", b64(salt))
            .put("wrapP", b64(seal(wrapping, master.encoded)))
    }

    // ---- Opening and closing ----------------------------------------------

    private fun create(secret: String, kind: String, biometric: Boolean, exportDir: String): Map<String, Any?> {
        if (readConfig() != null) throw VaultException("EXISTS", "Un coffre existe déjà.")
        // Only the reset needs this, but without a screen lock anyone could reset.
        if (activity.getSystemService(KeyguardManager::class.java)?.isDeviceSecure != true) {
            throw VaultException("NO_SCREEN_LOCK", "Activez d’abord le verrouillage de l’écran du téléphone.")
        }
        root.deleteRecursively() // leftovers of an incomplete vault
        objects.mkdirs(); thumbs.mkdirs()
        val master = SecretKeySpec(ByteArray(32).also(random::nextBytes), "AES")
        deleteDeviceKey()
        deletePepper()
        pepperKey(true)
        val cfg = JSONObject()
            .put("version", 1)
            .put("biometric", biometric)
            .put("exportDir", exportDir)
            .put("created", System.currentTimeMillis())
            .put("wrapD", b64(sealWithDevice(deviceKey(true)!!, master.encoded)))
        wrapForSecret(cfg, secret, kind, master)
        key = master
        saveIndex(JSONArray())
        writeConfig(cfg)
        return status()
    }

    /** False for a wrong code. */
    private fun unlock(secret: String): Boolean {
        val cfg = config()
        val wrapping = derive(secret, b64(cfg.getString("salt")), cfg.getInt("iterations"))
        val master = try {
            SecretKeySpec(unseal(wrapping, b64(cfg.getString("wrapP"))), "AES")
        } catch (_: AEADBadTagException) {
            return false
        }
        key = master
        // After a reinstall the Keystore key is gone: make a new one so that
        // the fingerprint and the reset work again.
        val deviceOk = runCatching { masterFromDevice(cfg) }.getOrNull()?.encoded?.contentEquals(master.encoded) == true
        if (!deviceOk) {
            deleteDeviceKey()
            cfg.put("wrapD", b64(sealWithDevice(deviceKey(true)!!, master.encoded)))
            writeConfig(cfg)
        }
        return true
    }

    private fun lock() {
        key = null
        openDir.deleteRecursively()
    }

    private fun changeSecret(old: String, secret: String, kind: String): Boolean {
        val cfg = config()
        val wrapping = derive(old, b64(cfg.getString("salt")), cfg.getInt("iterations"))
        val master = try {
            SecretKeySpec(unseal(wrapping, b64(cfg.getString("wrapP"))), "AES")
        } catch (_: AEADBadTagException) {
            return false
        }
        wrapForSecret(cfg, secret, kind, master)
        writeConfig(cfg)
        return true
    }

    /**
     * System prompt: fingerprint or face to open the vault ("unlock"), or the
     * phone's own lock (PIN, pattern, password or biometrics) for "reset".
     */
    private fun authenticate(purpose: String, result: MethodChannel.Result) {
        val cfg = readConfig() ?: return result.error("NO_VAULT", "Aucun coffre n’a été créé.", null)
        val reset = purpose == "reset"
        if (!reset && !cfg.optBoolean("biometric")) {
            return result.error("NO_BIOMETRIC", "L’empreinte et le visage ne sont pas activés pour ce coffre.", null)
        }
        var answered = false
        fun reply(value: Any?) { if (!answered) { answered = true; result.success(value) } }
        fun fail(code: String, message: String) { if (!answered) { answered = true; result.error(code, message, null) } }

        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(if (reset) "Réinitialiser le coffre" else "Ouvrir le coffre")
            .setSubtitle(if (reset) "Confirmez avec le verrouillage du téléphone" else "Empreinte ou visage")
            .setConfirmationRequired(false)
            .apply {
                if (reset) {
                    setAllowedAuthenticators(BIOMETRIC_WEAK or DEVICE_CREDENTIAL)
                } else {
                    setAllowedAuthenticators(BIOMETRIC_WEAK)
                    setNegativeButtonText("Utiliser le code")
                }
            }
            .build()
        val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(auth: BiometricPrompt.AuthenticationResult) {
                    if (reset) {
                        resetAllowedAt = SystemClock.elapsedRealtime()
                        reply(true)
                        return
                    }
                    worker.execute {
                        try {
                            key = masterFromDevice(cfg)
                            main.post { reply(true) }
                        } catch (e: VaultException) {
                            main.post { fail(e.code, e.message ?: "") }
                        }
                    }
                }

                override fun onAuthenticationError(code: Int, message: CharSequence) {
                    when (code) {
                        BiometricPrompt.ERROR_USER_CANCELED, BiometricPrompt.ERROR_NEGATIVE_BUTTON,
                        BiometricPrompt.ERROR_CANCELED -> reply(false)
                        else -> fail("AUTH", message.toString())
                    }
                }
            })
        try {
            prompt.authenticate(info)
        } catch (e: Exception) {
            fail("AUTH", e.message ?: "Authentification impossible")
        }
    }

    // ---- Index ------------------------------------------------------------

    private fun loadIndex(): JSONArray {
        val k = requireKey()
        if (!indexFile.exists()) return JSONArray()
        return JSONArray(String(unseal(k, indexFile.readBytes()), Charsets.UTF_8))
    }

    private fun saveIndex(items: JSONArray) =
        atomicWrite(indexFile, seal(requireKey(), items.toString().toByteArray(Charsets.UTF_8)))

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }

    private fun JSONArray.toMaps(): List<Map<String, Any?>> = objects().map(::toMap)

    private fun toMap(o: JSONObject): Map<String, Any?> = mapOf(
        "id" to o.getString("id"), "name" to o.getString("name"), "size" to o.getLong("size"),
        "mime" to o.optString("mime").ifEmpty { null }, "origin" to o.optString("origin"),
        "added" to o.getLong("added"), "thumb" to o.optBoolean("thumb"),
    )

    private fun item(id: String): JSONObject =
        loadIndex().objects().firstOrNull { it.getString("id") == id }
            ?: throw VaultException("MISSING", "Ce fichier n’est plus dans le coffre.")

    private fun editIndex(change: (MutableList<JSONObject>) -> Unit) {
        val items = loadIndex().objects().toMutableList()
        change(items)
        saveIndex(JSONArray(items))
    }

    // ---- Files ------------------------------------------------------------

    /** Encrypts [path] into the vault, then deletes the original if asked. */
    private fun add(path: String, delete: Boolean): Map<String, Any?> {
        val k = requireKey()
        val source = File(path)
        if (!source.isFile) throw VaultException("MISSING", "Fichier introuvable : ${source.name}")
        if (root.usableSpace < source.length() + 32L * 1024 * 1024) {
            throw VaultException("SPACE", "Espace insuffisant pour mettre « ${source.name} » au coffre.")
        }
        val id = hex(ByteArray(16).also(random::nextBytes))
        val target = File(objects, id)
        try {
            FileInputStream(source).use { input -> target.outputStream().buffered(1 shl 16).use { encrypt(k, input, it) } }
            if (target.length() != encryptedSize(source.length())) throw VaultException("WRITE", "Copie chiffrée incomplète.")
        } catch (e: Exception) {
            target.delete()
            throw e
        }
        val preview = runCatching { storage.thumbnail(source) }.getOrNull()
        if (preview != null) atomicWrite(File(thumbs, id), seal(k, preview))
        val entry = JSONObject()
            .put("id", id).put("name", source.name).put("size", source.length())
            .put("mime", mimeOf(source.name)).put("origin", source.parent ?: "")
            .put("added", System.currentTimeMillis()).put("thumb", preview != null)
        editIndex { it.add(entry) }
        var kept = false
        if (delete) {
            kept = !source.delete()
            if (!kept) MediaScannerConnection.scanFile(activity, arrayOf(source.absolutePath), null, null)
        }
        return toMap(entry) + ("kept" to kept)
    }

    private fun thumb(id: String): ByteArray? {
        val k = requireKey()
        val file = File(thumbs, id)
        return if (file.exists()) runCatching { unseal(k, file.readBytes()) }.getOrNull() else null
    }

    /** Decrypted copy for the readers; reused while the vault stays open. */
    private fun open(id: String): String {
        val entry = item(id)
        val ext = entry.getString("name").substringAfterLast('.', "").lowercase()
        // Named by id: nothing of the real name reaches the reading history.
        val target = File(openDir, if (ext.isEmpty()) id else "$id.$ext")
        if (target.exists() && target.length() == entry.getLong("size")) return target.absolutePath
        openDir.mkdirs()
        val temp = File(openDir, "$id.part")
        temp.outputStream().buffered(1 shl 16).use { decrypt(id, it) }
        temp.renameTo(target)
        return target.absolutePath
    }

    /** Writes the original file into [dir] (name made unique); returns its path. */
    private fun export(id: String, dir: String): String {
        val entry = item(id)
        val folder = File(dir).apply { mkdirs() }
        if (!folder.isDirectory) throw VaultException("DEST", "Dossier inaccessible : $dir")
        if (folder.usableSpace < entry.getLong("size") + 8L * 1024 * 1024) {
            throw VaultException("SPACE", "Espace insuffisant dans $dir.")
        }
        val target = unique(folder, entry.getString("name"))
        val temp = File(folder, ".${target.name}.nexa-part")
        try {
            temp.outputStream().buffered(1 shl 16).use { decrypt(id, it) }
            if (!temp.renameTo(target)) throw VaultException("WRITE", "Écriture impossible dans $dir.")
        } catch (e: Exception) {
            temp.delete()
            throw e
        }
        target.setLastModified(entry.getLong("added"))
        MediaScannerConnection.scanFile(activity, arrayOf(target.absolutePath), null, null)
        return target.absolutePath
    }

    private fun remove(id: String) {
        requireKey()
        editIndex { items -> items.removeAll { it.getString("id") == id } }
        File(objects, id).delete()
        File(thumbs, id).delete()
        openDir.listFiles()?.filter { it.name.startsWith(id) }?.forEach { it.delete() }
    }

    private fun rename(id: String, name: String) {
        val clean = name.trim()
        if (clean.isEmpty() || clean.contains('/')) throw VaultException("NAME", "Nom invalide.")
        editIndex { items -> items.first { it.getString("id") == id }.put("name", clean).put("mime", mimeOf(clean)) }
    }

    /**
     * Forgotten code: after the phone lock was confirmed, writes every file
     * into a plain zip in [dir], then deletes the vault.
     */
    private fun reset(dir: String): String {
        if (SystemClock.elapsedRealtime() - resetAllowedAt > 120_000 || resetAllowedAt == 0L) {
            throw VaultException("AUTH", "Confirmez d’abord avec le verrouillage du téléphone.")
        }
        resetAllowedAt = 0L
        val cfg = config()
        key = key ?: masterFromDevice(cfg)
        val items = loadIndex().objects()
        val folder = File(dir).apply { mkdirs() }
        if (!folder.isDirectory) throw VaultException("DEST", "Dossier inaccessible : $dir")
        val total = items.sumOf { it.getLong("size") }
        if (folder.usableSpace < total + 16L * 1024 * 1024) {
            throw VaultException("SPACE", "Espace insuffisant dans $dir pour le zip (${total / (1024 * 1024)} Mo).")
        }
        val stamp = SimpleDateFormat("yyyy-MM-dd HH'h'mm", Locale.FRANCE).format(Date())
        val zipFile = unique(folder, "Coffre NexaFiles $stamp.zip")
        val temp = File(folder, ".${zipFile.name}.nexa-part")
        try {
            ZipOutputStream(temp.outputStream().buffered(1 shl 16)).use { zip ->
                val names = mutableSetOf<String>()
                items.forEachIndexed { i, entry ->
                    progress(i, items.size)
                    val mime = entry.optString("mime")
                    // Photos and videos are already compressed.
                    zip.setLevel(if (mime.startsWith("image/") || mime.startsWith("video/") || mime.startsWith("audio/"))
                        Deflater.NO_COMPRESSION else Deflater.DEFAULT_COMPRESSION)
                    zip.putNextEntry(ZipEntry(uniqueName(names, entry.getString("name"))).apply { time = entry.getLong("added") })
                    decrypt(entry.getString("id"), zip)
                    zip.closeEntry()
                }
                progress(items.size, items.size)
            }
            if (!temp.renameTo(zipFile)) throw VaultException("WRITE", "Écriture impossible dans $dir.")
        } catch (e: Exception) {
            temp.delete()
            throw e
        }
        MediaScannerConnection.scanFile(activity, arrayOf(zipFile.absolutePath), null, null)
        // Only once the zip is complete.
        lock()
        root.deleteRecursively()
        deleteDeviceKey()
        deletePepper()
        return zipFile.absolutePath
    }

    private fun progress(done: Int, total: Int) =
        main.post { channel.invokeMethod("progress", mapOf("done" to done, "total" to total)) }

    // ---- Encrypted file format ----------------------------------------------
    // "NXV1", 8-byte random prefix, then chunks of 256 KiB, each sealed with
    // AES-GCM: nonce = prefix + chunk number, associated data = 1 on the last
    // chunk. Chunks cannot be reordered, and a cut file is detected.

    private fun encrypt(k: SecretKey, input: InputStream, out: OutputStream) {
        val prefix = ByteArray(8).also(random::nextBytes)
        out.write(MAGIC); out.write(prefix)
        val cipher = Cipher.getInstance(GCM)
        var current = ByteArray(CHUNK)
        var next = ByteArray(CHUNK)
        var length = readFully(input, current)
        var index = 0
        while (true) {
            val following = if (length == CHUNK) readFully(input, next) else 0
            val last = following == 0
            cipher.init(Cipher.ENCRYPT_MODE, k, GCMParameterSpec(128, nonce(prefix, index)))
            cipher.updateAAD(byteArrayOf(if (last) 1 else 0))
            out.write(cipher.doFinal(current, 0, length))
            if (last) return
            current = next.also { next = current }
            length = following
            index++
        }
    }

    private fun decrypt(id: String, out: OutputStream) {
        val k = requireKey()
        FileInputStream(File(objects, id)).use { input ->
            val header = ByteArray(12)
            if (readFully(input, header) != 12 || !header.copyOfRange(0, 4).contentEquals(MAGIC)) {
                throw VaultException("CORRUPT", "Fichier du coffre illisible.")
            }
            val prefix = header.copyOfRange(4, 12)
            val cipher = Cipher.getInstance(GCM)
            var current = ByteArray(CHUNK + 16)
            var next = ByteArray(CHUNK + 16)
            var length = readFully(input, current)
            var index = 0
            while (true) {
                if (length < 16) throw VaultException("CORRUPT", "Fichier du coffre tronqué.")
                val following = if (length == CHUNK + 16) readFully(input, next) else 0
                val last = following == 0
                cipher.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(128, nonce(prefix, index)))
                cipher.updateAAD(byteArrayOf(if (last) 1 else 0))
                try {
                    out.write(cipher.doFinal(current, 0, length))
                } catch (_: AEADBadTagException) {
                    throw VaultException("CORRUPT", "Fichier du coffre endommagé.")
                }
                if (last) return
                current = next.also { next = current }
                length = following
                index++
            }
        }
    }

    private fun encryptedSize(plain: Long): Long {
        val chunks = if (plain == 0L) 1 else (plain + CHUNK - 1) / CHUNK
        return 12 + plain + chunks * 16
    }

    // ---- Helpers ------------------------------------------------------------

    private fun nonce(prefix: ByteArray, index: Int) = prefix + byteArrayOf(
        (index ushr 24).toByte(), (index ushr 16).toByte(), (index ushr 8).toByte(), index.toByte(),
    )

    private fun readFully(input: InputStream, buffer: ByteArray): Int {
        var total = 0
        while (total < buffer.size) {
            val n = input.read(buffer, total, buffer.size - total)
            if (n < 0) break
            total += n
        }
        return total
    }

    private fun atomicWrite(file: File, bytes: ByteArray) {
        file.parentFile?.mkdirs()
        val temp = File(file.parentFile, "${file.name}.tmp")
        temp.outputStream().use { it.write(bytes); it.fd.sync() }
        if (!temp.renameTo(file)) throw VaultException("WRITE", "Écriture impossible dans le coffre.")
    }

    private fun unique(folder: File, name: String): File {
        var candidate = File(folder, name)
        val base = name.substringBeforeLast('.', name)
        val ext = if (name.contains('.')) "." + name.substringAfterLast('.') else ""
        var n = 2
        while (candidate.exists()) candidate = File(folder, "$base ($n)$ext").also { n++ }
        return candidate
    }

    private fun uniqueName(taken: MutableSet<String>, name: String): String {
        val base = name.substringBeforeLast('.', name)
        val ext = if (name.contains('.')) "." + name.substringAfterLast('.') else ""
        var candidate = name
        var n = 2
        while (!taken.add(candidate.lowercase())) candidate = "$base ($n)$ext".also { n++ }
        return candidate
    }

    private fun mimeOf(name: String): String? =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())

    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
    private fun b64(text: String) = Base64.decode(text, Base64.NO_WRAP)
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }

    companion object {
        private const val GCM = "AES/GCM/NoPadding"
        private const val ALIAS = "nexa_vault_device"
        private const val PEPPER = "nexa_vault_pepper"
        private const val CHUNK = 256 * 1024

        // Offline guessing is ruled out by the Keystore HMAC; the iterations
        // slow a guess on the phone itself to about 0.6 s.
        private const val TARGET_NS = 600_000_000L
        private const val MIN_ITERATIONS = 20_000
        private const val MAX_ITERATIONS = 600_000
        private val MAGIC = "NXV1".toByteArray()
    }
}
