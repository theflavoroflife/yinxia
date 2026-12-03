package com.yinxia.yinxia

// design.md §19.4：密钥由 Android Keystore 保存，密文不进系统备份。
import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class CredentialBridge(context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "yinxia/credentials")
    private val directory = File(context.noBackupFilesDir, "source-credentials")
    private val alias = "yinxia.source-credentials"
    private val idPattern = Regex("[a-fA-F0-9-]{36}")

    init {
        channel.setMethodCallHandler { call, result ->
            val id = call.argument<String>("id")
            if (id == null || !idPattern.matches(id)) {
                result.error("invalid_arg", "账号 ID 无效", null)
                return@setMethodCallHandler
            }
            val file = AtomicFile(File(directory, id))
            try {
                when (call.method) {
                    "read" -> result.success(if (file.baseFile.exists()) decrypt(file.readFully(), id) else null)
                    "write" -> {
                        val encrypted = encrypt(requireNotNull(call.argument<String>("value")), id)
                        val out = file.startWrite()
                        try {
                            out.write(encrypted)
                            file.finishWrite(out)
                        } catch (error: Exception) {
                            file.failWrite(out)
                            throw error
                        }
                        result.success(null)
                    }
                    "delete" -> {
                        file.delete()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("credential_error", "Android 无法访问安全凭证", null)
            }
        }
    }

    fun dispose() = channel.setMethodCallHandler(null)

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            generateKey()
        }
    }

    private fun encrypt(value: String, id: String): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()) }
        check(cipher.iv.size == 12)
        cipher.updateAAD(id.toByteArray())
        return cipher.iv + cipher.doFinal(value.toByteArray())
    }

    private fun decrypt(value: ByteArray, id: String): String {
        check(value.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, value, 0, 12))
        cipher.updateAAD(id.toByteArray())
        return cipher.doFinal(value, 12, value.size - 12).toString(Charsets.UTF_8)
    }
}
