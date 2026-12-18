package com.example.dairy

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.IOException

class MainActivity : FlutterActivity() {
    private var directoryPickerResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(
            messenger,
            "dairy/diary_export",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        ).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "pickDirectory" -> runOnUiThread { pickDirectory(result) }
                    "createFolder" -> {
                        val tree = Uri.parse(requireNotNull(call.argument<String>("tree")))
                        val name = requireNotNull(call.argument<String>("name"))
                        result.success(createFolder(tree, name))
                    }
                    "writeFile" -> {
                        val folder = Uri.parse(requireNotNull(call.argument<String>("folder")))
                        val name = requireNotNull(call.argument<String>("name"))
                        val bytes = requireNotNull(call.argument<ByteArray>("bytes"))
                        writeFile(folder, name, bytes)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("export_io", error.message, null)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun pickDirectory(result: MethodChannel.Result) {
        if (directoryPickerResult != null) {
            result.error("picker_busy", "The directory picker is already open", null)
            return
        }
        directoryPickerResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        )
        try {
            startActivityForResult(intent, EXPORT_DIRECTORY_REQUEST)
        } catch (error: Exception) {
            directoryPickerResult = null
            result.error("picker_unavailable", error.message, null)
        }
    }

    @Deprecated("Receives the result of the system directory picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == EXPORT_DIRECTORY_REQUEST) {
            val result = directoryPickerResult
            directoryPickerResult = null
            if (resultCode == Activity.RESULT_OK) {
                val tree = data?.data
                if (tree != null) {
                    result?.success(tree.toString())
                } else {
                    result?.error("picker_missing_directory", "No directory was returned", null)
                }
            } else {
                result?.success(null)
            }
        }
    }

    private fun createFolder(tree: Uri, name: String): Map<String, String> {
        val parent = DocumentsContract.buildDocumentUriUsingTree(
            tree, DocumentsContract.getTreeDocumentId(tree)
        )
        val folder = DocumentsContract.createDocument(
            contentResolver, parent, DocumentsContract.Document.MIME_TYPE_DIR, name
        ) ?: throw IOException("Could not create the export folder")
        val folderName = displayName(folder) ?: name
        val parentName = displayName(parent)
        val location = if (parentName == null) folderName else "$parentName / $folderName"
        return mapOf("uri" to folder.toString(), "location" to location)
    }

    private fun displayName(document: Uri): String? = runCatching {
        contentResolver.query(
            document, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null
        )?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull()

    private fun writeFile(folder: Uri, name: String, bytes: ByteArray) {
        val file = DocumentsContract.createDocument(contentResolver, folder, "text/plain", name)
            ?: throw IOException("Could not create the TXT file")
        try {
            val stream = contentResolver.openOutputStream(file)
                ?: throw IOException("Could not open the TXT file for writing")
            stream.use { it.write(bytes) }
        } catch (error: Exception) {
            // Best effort cleanup of the document just created by this export.
            runCatching { DocumentsContract.deleteDocument(contentResolver, file) }
            throw error
        }
    }

    private companion object {
        const val EXPORT_DIRECTORY_REQUEST = 6204
    }
}
