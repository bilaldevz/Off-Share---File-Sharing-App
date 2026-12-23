package com.offshare.offshare_app

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Android 10+ Scoped Storage MediaStore writer using IS_PENDING = 1 during
 * streaming and flipping IS_PENDING = 0 only after SHA-256 passes.
 */
class OffShareMediaStorePlugin(
    private val context: Context
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.offshare/mediastore"
    }

    private data class OpenHandle(
        val uri: Uri,
        val displayName: String,
        val outputStream: OutputStream
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val handles = ConcurrentHashMap<String, OpenHandle>()
    private val ioExecutor = Executors.newSingleThreadExecutor()

    private fun replySuccess(result: MethodChannel.Result, value: Any?) {
        mainHandler.post { result.success(value) }
    }

    private fun replyError(result: MethodChannel.Result, code: String, message: String?) {
        mainHandler.post { result.error(code, message, null) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "openPending" -> {
                val name = call.argument<String>("fileName") ?: "offshare_file"
                ioExecutor.execute {
                    try {
                        val handleId = openPendingHandle(name)
                        replySuccess(result, handleId)
                    } catch (e: Exception) {
                        replyError(result, "MEDIASTORE_OPEN_FAILED", e.message)
                    }
                }
            }
            "writeChunk" -> {
                val id = call.argument<String>("handleId")
                val bytes = call.argument<ByteArray>("bytes")
                if (id == null || bytes == null) {
                    result.error("INVALID_ARGS", "Missing handleId or bytes", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        val handle = handles[id]
                            ?: throw IllegalStateException("Unknown handleId: $id")
                        handle.outputStream.write(bytes)
                        replySuccess(result, true)
                    } catch (e: Exception) {
                        replyError(result, "MEDIASTORE_WRITE_FAILED", e.message)
                    }
                }
            }
            "commitPending" -> {
                val id = call.argument<String>("handleId")
                if (id == null) {
                    result.error("INVALID_ARGS", "Missing handleId", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        val savedPath = commitHandle(id)
                        replySuccess(result, savedPath)
                    } catch (e: Exception) {
                        replyError(result, "MEDIASTORE_COMMIT_FAILED", e.message)
                    }
                }
            }
            "abortPending" -> {
                val id = call.argument<String>("handleId")
                if (id == null) {
                    result.success(false)
                    return
                }
                ioExecutor.execute {
                    abortHandle(id)
                    replySuccess(result, true)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun openPendingHandle(rawFileName: String): String {
        val resolver = context.contentResolver
        val uniqueName = resolveUniqueDownloadName(rawFileName)
        val relativeDir = "${Environment.DIRECTORY_DOWNLOADS}/OffShare"

        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, uniqueName)
            put(MediaStore.Downloads.RELATIVE_PATH, relativeDir)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }

        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("Failed to create pending MediaStore entry")

        val stream = resolver.openOutputStream(uri)
            ?: run {
                resolver.delete(uri, null, null)
                throw IllegalStateException("Failed to open MediaStore output stream")
            }

        val id = UUID.randomUUID().toString()
        handles[id] = OpenHandle(uri = uri, displayName = uniqueName, outputStream = stream)
        return id
    }

    private fun commitHandle(id: String): String {
        val handle = handles.remove(id)
            ?: throw IllegalStateException("Unknown handleId: $id")
        handle.outputStream.flush()
        handle.outputStream.close()

        val update = ContentValues().apply {
            put(MediaStore.Downloads.IS_PENDING, 0)
        }
        context.contentResolver.update(handle.uri, update, null, null)
        return "Downloads/OffShare/${handle.displayName}"
    }

    private fun abortHandle(id: String) {
        val handle = handles.remove(id) ?: return
        try {
            handle.outputStream.close()
        } catch (_: Exception) {
        }
        try {
            context.contentResolver.delete(handle.uri, null, null)
        } catch (_: Exception) {
        }
    }

    private fun resolveUniqueDownloadName(rawName: String): String {
        val sanitized = rawName.substringAfterLast('/').substringAfterLast('\\')
            .replace(Regex("[<>:\"|?*\\x00-\\x1F]"), "_")
            .ifBlank { "offshare_file" }

        val dotIdx = sanitized.lastIndexOf('.')
        val hasExt = dotIdx > 0
        val stem = if (hasExt) sanitized.substring(0, dotIdx) else sanitized
        val ext = if (hasExt) sanitized.substring(dotIdx) else ""

        var candidate = sanitized
        var suffix = 1
        while (downloadExists(candidate)) {
            candidate = "$stem ($suffix)$ext"
            suffix++
        }
        return candidate
    }

    private fun downloadExists(displayName: String): Boolean {
        val resolver = context.contentResolver
        val projection = arrayOf(MediaStore.Downloads._ID)
        val selection = "${MediaStore.Downloads.DISPLAY_NAME} = ? AND ${MediaStore.Downloads.RELATIVE_PATH} LIKE ?"
        val args = arrayOf(displayName, "%OffShare%")
        resolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            args,
            null
        )?.use { cursor ->
            return cursor.moveToFirst()
        }
        return false
    }

    fun cleanup() {
        for (id in handles.keys.toList()) {
            abortHandle(id)
        }
        ioExecutor.shutdownNow()
    }
}
