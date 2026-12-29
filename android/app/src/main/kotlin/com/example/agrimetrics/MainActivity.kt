package com.example.agrimetrics

import android.app.Activity
import android.app.KeyguardManager
import android.content.ContentValues
import android.content.Intent
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.provider.MediaStore
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties

class MainActivity : FlutterActivity() {
    private val channelName = "agrimetrics/native"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "storagePath" -> result.success(filesDir.absolutePath)
                    "readLocal" -> result.success(readLocal())
                    "writeLocal" -> {
                        val payload = call.argument<String>("payload")
                        if (payload == null) result.error("invalid_payload", "Local payload is missing", null)
                        else { writeLocal(payload); result.success(null) }
                    }
                    "authenticate" -> authenticate(result)
                    "sharePdf" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val name = call.argument<String>("name") ?: "bilan-agrimetrics.pdf"
                        if (bytes == null) {
                            result.error("invalid_pdf", "PDF bytes are missing", null)
                        } else {
                            sharePdf(bytes, name, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun storageFile() = File(filesDir, "agrimetrics-vault.bin")
    private fun localKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val alias = "agrimetrics-local-v1"
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .build()
        )
        return generator.generateKey()
    }

    private fun readLocal(): String? {
        val file = storageFile()
        if (!file.exists()) return null
        val packed = file.readBytes()
        if (packed.size <= 12) throw IllegalStateException("Encrypted local data is invalid")
        val iv = packed.copyOfRange(0, 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, localKey(), GCMParameterSpec(128, iv))
        return String(cipher.doFinal(packed.copyOfRange(12, packed.size)), Charsets.UTF_8)
    }

    private fun writeLocal(payload: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, localKey())
        val encrypted = cipher.doFinal(payload.toByteArray(Charsets.UTF_8))
        val packed = cipher.iv + encrypted
        val temporary = File(filesDir, "agrimetrics-vault.tmp")
        temporary.writeBytes(packed)
        if (!temporary.renameTo(storageFile())) {
            storageFile().writeBytes(packed)
            temporary.delete()
        }
    }

    private fun authenticate(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            authenticateWithSystemPrompt(result)
        } else {
            val keyguard = getSystemService(KEYGUARD_SERVICE) as KeyguardManager
            if (!keyguard.isDeviceSecure) {
                result.success(false)
                return
            }
            val intent = keyguard.createConfirmDeviceCredentialIntent(
                "Vérifier votre identité", "Déverrouillez l’appareil pour ouvrir AgriMetrics"
            )
            if (intent == null) result.success(false)
            else startActivityForResult(intent, 751)
            pendingAuthResult = result
        }
    }

    private var pendingAuthResult: MethodChannel.Result? = null

    @Deprecated("System credential activity result")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 751) {
            pendingAuthResult?.success(resultCode == Activity.RESULT_OK)
            pendingAuthResult = null
        }
    }

    @RequiresApi(Build.VERSION_CODES.P)
    private fun authenticateWithSystemPrompt(result: MethodChannel.Result) {
        val executor = Executor { command -> runOnUiThread(command) }
        val builder = BiometricPrompt.Builder(this)
            .setTitle("Connexion AgriMetrics")
            .setSubtitle("Confirmez votre identité")
            .setDescription("Utilisez la biométrie ou le code de déverrouillage de cet appareil.")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setDeviceCredentialAllowed(true)
        val prompt = builder.build()
        prompt.authenticate(CancellationSignal(), executor, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(resultData: BiometricPrompt.AuthenticationResult?) {
                result.success(true)
            }
            override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                if (Build.VERSION.SDK_INT == Build.VERSION_CODES.P) {
                    val keyguard = getSystemService(KEYGUARD_SERVICE) as KeyguardManager
                    val intent = keyguard.createConfirmDeviceCredentialIntent(
                        "Vérifier votre identité", "Déverrouillez l’appareil pour ouvrir AgriMetrics"
                    )
                    if (intent != null) {
                        pendingAuthResult = result
                        startActivityForResult(intent, 751)
                        return
                    }
                }
                result.success(false)
            }
        })
    }

    private fun sharePdf(bytes: ByteArray, name: String, result: MethodChannel.Result) {
        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                result.error("unsupported_android", "PDF sharing requires Android 10 or later", null)
                return
            }
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, "application/pdf")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("Cannot create a PDF in Downloads")
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: throw IllegalStateException("Cannot write the PDF")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            }
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "application/pdf"
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(intent, "Partager le bilan AgriMetrics"))
            result.success(uri.toString())
        } catch (e: Exception) {
            result.error("pdf_export_failed", e.message, null)
        }
    }
}
