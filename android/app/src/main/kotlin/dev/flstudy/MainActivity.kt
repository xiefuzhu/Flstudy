package dev.flstudy

import android.app.Activity
import android.content.Intent
import android.graphics.Typeface
import android.graphics.text.TextRunShaper
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.text.TextPaint
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private data class LibraryRequest(
        val code: Int,
        val reply: MethodChannel.Result,
        val onSelect: (Uri) -> Any,
    )

    private var libraryRequest: LibraryRequest? = null
    private var mermaidBridge: MermaidBridge? = null
    private var credentialBridge: CredentialKeystoreBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val credentials = credentialBridge ?: CredentialKeystoreBridge(this).also { credentialBridge = it }
        val mermaid = mermaidBridge ?: MermaidBridge(this).also { mermaidBridge = it }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.flstudy/credentials")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "readAll" -> {
                        thread(name = "flstudy-cred-read") {
                            val entries = runCatching { credentials.readAll() }.getOrElse { emptyMap() }
                            runOnUiThread { result.success(entries) }
                        }
                    }
                    "write" -> {
                        val target = call.argument<String>("target")
                        val secret = call.argument<String>("secret")
                        if (target.isNullOrBlank() || secret == null) {
                            result.error("INVALID_ARGS", "凭据参数无效", null)
                        } else {
                            thread(name = "flstudy-cred-write") {
                                runCatching { credentials.write(target, secret) }
                                runOnUiThread { result.success(null) }
                            }
                        }
                    }
                    "delete" -> {
                        val target = call.argument<String>("target")
                        if (target.isNullOrBlank()) {
                            result.success(null)
                        } else {
                            thread(name = "flstudy-cred-delete") {
                                runCatching { credentials.delete(target) }
                                runOnUiThread { result.success(null) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.flstudy/mermaid")
            .setMethodCallHandler { call, result ->
                mermaid.handle(call, result)
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.flstudy/libraries")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "importFolder" -> {
                        val key = call.argument<String>("spaceKey")
                        if (key != null && !Regex("(?:offline|[a-f0-9]{64})").matches(key)) {
                            result.error("INVALID_ACCOUNT", "无效账号空间", null)
                        } else {
                            pickLibraryDocument(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), IMPORT_FOLDER, result) { uri ->
                                importFolder(uri, key)
                            }
                        }
                    }
                    "savePackage" -> {
                        val path = call.argument<String>("path")
                        val name = call.argument<String>("name")
                        if (path == null || name == null) {
                            result.error("INVALID_PACKAGE", "无法读取资料包", null)
                        } else {
                            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = "application/zip"
                                putExtra(Intent.EXTRA_TITLE, name)
                            }
                            pickLibraryDocument(intent, SAVE_PACKAGE, result) { uri ->
                                val output = contentResolver.openOutputStream(uri)
                                    ?: throw IOException("无法写入所选位置")
                                output.use { stream -> File(path).inputStream().use { it.copyTo(stream) } }
                                true
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.flstudy/system_font")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "resolveTabletSystemFonts" -> {
                        if (resources.configuration.smallestScreenWidthDp < 600) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        thread(name = "flstudy-tablet-font") {
                            val resolved = runCatching { resolveTabletSystemFonts() }.getOrNull()
                            runOnUiThread { result.success(resolved) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        mermaidBridge?.dispose()
        mermaidBridge = null
        super.onDestroy()
    }

    private fun pickLibraryDocument(
        intent: Intent,
        code: Int,
        reply: MethodChannel.Result,
        onSelect: (Uri) -> Any,
    ) {
        if (libraryRequest != null) {
            reply.error("BUSY", "正在处理文档库", null)
            return
        }
        libraryRequest = LibraryRequest(code, reply, onSelect)
        try {
            startActivityForResult(intent, code)
        } catch (error: Exception) {
            libraryRequest = null
            reply.error("PICK_FAILED", error.message, null)
        }
    }

    @Deprecated("Uses FlutterActivity's activity result bridge for the document picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        val request = libraryRequest ?: return
        if (requestCode != request.code) return
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            libraryRequest = null
            request.reply.success(null)
            return
        }
        thread(name = "flstudy-library-transfer") {
            val transferred = runCatching { request.onSelect(uri) }
            runOnUiThread {
                libraryRequest = null
                transferred.fold(
                    onSuccess = { request.reply.success(it) },
                    onFailure = { request.reply.error("TRANSFER_FAILED", it.message, null) },
                )
            }
        }
    }

    private fun importFolder(tree: Uri, spaceKey: String?): String {
        val root = if (spaceKey == null) {
            File(filesDir, "imported_libraries")
        } else {
            val spaces = File(filesDir, "account_spaces").canonicalFile
            val account = File(spaces, spaceKey).canonicalFile
            if (account.parentFile != spaces || !account.isDirectory) throw IOException("账号资料目录不可用")
            File(account, "imported_folders").canonicalFile.also {
                if (it.parentFile != account) throw IOException("无效资料目录")
            }
        }
        val importId = UUID.randomUUID().toString()
        val staging = File(root, ".import-$importId")
        if (!staging.mkdirs()) throw IOException("无法创建文档库目录")
        try {
            val id = DocumentsContract.getTreeDocumentId(tree)
            val source = DocumentsContract.buildDocumentUriUsingTree(tree, id)
            val sourceName = contentResolver.query(source, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
                ?.let(::safeName) ?: "文档库"
            val name = if (sourceName.startsWith('.')) "_$sourceName" else sourceName
            val library = File(staging, name)
            if (!library.mkdir()) throw IOException("无法创建文档库目录")
            if (!copyFolder(tree, id, library)) throw IOException("文件夹内没有 Markdown 文档")
            val destination = File(root, importId)
            if (!staging.renameTo(destination)) throw IOException("无法保存文档库")
            return destination.absolutePath
        } finally {
            if (staging.exists()) staging.deleteRecursively()
        }
    }

    private fun copyFolder(tree: Uri, id: String, destination: File): Boolean {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
        val fields = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE)
        var hasMarkdown = false
        val cursor = contentResolver.query(children, fields, null, null, null)
            ?: throw IOException("无法读取文件夹")
        cursor.use {
            while (it.moveToNext()) {
                val childId = it.getString(0)
                val name = safeName(it.getString(1))
                val child = File(destination, name)
                if (child.exists()) throw IOException("文件夹内有重名文件：$name")
                if (it.getString(2) == Document.MIME_TYPE_DIR) {
                    if (!child.mkdir()) throw IOException("无法创建文件夹：$name")
                    val childHasMarkdown = copyFolder(tree, childId, child)
                    hasMarkdown = hasMarkdown || childHasMarkdown
                } else {
                    val uri = DocumentsContract.buildDocumentUriUsingTree(tree, childId)
                    val input = contentResolver.openInputStream(uri)
                        ?: throw IOException("无法读取文件：$name")
                    input.use { stream -> child.outputStream().use { output -> stream.copyTo(output) } }
                    hasMarkdown = hasMarkdown || name.endsWith(".md", ignoreCase = true)
                }
            }
        }
        return hasMarkdown
    }

    private fun safeName(value: String): String {
        if (value.isBlank() || value == "." || value == ".." || '/' in value || '\\' in value) {
            throw IOException("无效文件名")
        }
        return value
    }

    private fun resolveTabletSystemFonts(): Map<String, Any> {
        val latin = LinkedHashMap<String, File>()
        val cjk = LinkedHashMap<String, File>()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val weights = intArrayOf(400, 500, 600, 700)
            for (weight in weights) {
                val tf = runCatching { Typeface.create(Typeface.DEFAULT, weight, false) }
                    .getOrElse { if (weight >= 600) Typeface.DEFAULT_BOLD else Typeface.DEFAULT }
                collectShapedFontFiles("Ag01", tf, latin)
                collectShapedFontFiles("中文字体", tf, cjk)
            }
        }

        // 若 OEM 主题字体引擎将用户自定义字体放在主题目录，且 TextRunShaper 仅命中默认 Roboto 或无结果时兜底探测
        val onlyStockRoboto = latin.isEmpty() ||
            latin.values.all { f ->
                val p = f.absolutePath.lowercase()
                p.startsWith("/system/fonts/roboto") || p.startsWith("/system/fonts/droidsans")
            }
        if (onlyStockRoboto) {
            val themeFiles = findOemThemeFontFiles()
            if (themeFiles.isNotEmpty()) {
                latin.clear()
                cjk.clear()
                for (f in themeFiles) {
                    latin[canonicalKey(f)] = f
                }
            }
        }

        // Android 10/11 平板回退解析系统 fonts.xml 中 sans-serif 首选字体
        if (latin.isEmpty() && cjk.isEmpty()) {
            for (f in parseFontsXmlDefaultSans()) {
                latin[canonicalKey(f)] = f
            }
        }

        // 去重：若拉丁与中文命中同一字体文件（如 MiSans / HarmonyOS Sans / 完整中英主题字体），仅加载一次
        for (key in latin.keys) {
            cjk.remove(key)
        }

        val latinFiles = trimToBudget(latin.values.toList(), MAX_TABLET_FONT_TOTAL_BYTES)
        val usedBytes = latinFiles.sumOf { it.length() }
        val cjkFiles = trimToBudget(
            cjk.values.toList(),
            (MAX_TABLET_FONT_TOTAL_BYTES - usedBytes).coerceAtLeast(0L),
        )
        val allFiles = latinFiles + cjkFiles
        val signature = allFiles.joinToString("|") { "${canonicalKey(it)}:${it.lastModified()}:${it.length()}" }
        return mapOf(
            "latin" to latinFiles.map { it.absolutePath },
            "cjk" to cjkFiles.map { it.absolutePath },
            "signature" to signature,
        )
    }

    private fun collectShapedFontFiles(sample: String, typeface: Typeface, out: LinkedHashMap<String, File>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val paint = TextPaint().apply {
            this.typeface = typeface
            textSize = 40f
        }
        val glyphs = runCatching {
            TextRunShaper.shapeTextRun(sample, 0, sample.length, 0, sample.length, 0f, 0f, false, paint)
        }.getOrNull() ?: return
        for (i in 0 until glyphs.glyphCount()) {
            val file = runCatching { glyphs.getFont(i).file }.getOrNull() ?: continue
            if (isLoadableFontFile(file)) {
                out.putIfAbsent(canonicalKey(file), file)
            }
        }
    }

    private fun findOemThemeFontFiles(): List<File> {
        val dirs = listOf(
            "/data/system/theme/fonts",
            "/data/skin/fonts",
            "/data/vfonts",
            "/data/oplus/os/theme/fonts",
            "/data/oppo/coloros/theme/fonts",
            "/data/theme/applying/fonts",
        )
        val found = LinkedHashMap<String, File>()
        for (path in dirs) {
            val dir = File(path)
            if (!dir.isDirectory || !dir.canRead()) continue
            val candidates = dir.listFiles()
                ?.filter { isLoadableFontFile(it) && !isIgnoredAuxiliaryFont(it.name) }
                ?.sortedBy { themeFontPriority(it.name) }
                ?: continue
            for (file in candidates) {
                found.putIfAbsent(canonicalKey(file), file)
                if (found.size >= 4) break
            }
            if (found.isNotEmpty()) break
        }
        return found.values.toList()
    }

    private fun parseFontsXmlDefaultSans(): List<File> {
        val xmlFiles = listOf(
            File("/product/etc/fonts_customization.xml"),
            File("/system/etc/fonts.xml"),
        )
        val sansBlockRegex = Regex(
            """<family[^>]*name=["']sans-serif["'][^>]*>([\s\S]*?)</family>""",
            RegexOption.IGNORE_CASE,
        )
        val fontTagRegex = Regex(
            """<font[^>]*style=["']normal["'][^>]*>([^<]+)</font>|<font[^>]*>([^<]+)</font>""",
            RegexOption.IGNORE_CASE,
        )
        val searchDirs = listOf("/product/fonts", "/system_ext/fonts", "/system/fonts")
        val out = LinkedHashMap<String, File>()
        for (xml in xmlFiles) {
            if (!xml.isFile || !xml.canRead()) continue
            val text = runCatching { xml.readText() }.getOrNull() ?: continue
            val block = sansBlockRegex.find(text)?.groupValues?.getOrNull(1) ?: continue
            for (m in fontTagRegex.findAll(block)) {
                val fileName = (m.groupValues[1].ifBlank { m.groupValues[2] }).trim()
                if (fileName.isEmpty() || fileName.contains("italic", ignoreCase = true)) continue
                for (dir in searchDirs) {
                    val f = File(dir, fileName)
                    if (isLoadableFontFile(f)) {
                        out.putIfAbsent(canonicalKey(f), f)
                        break
                    }
                }
                if (out.size >= 4) break
            }
            if (out.isNotEmpty()) break
        }
        return out.values.toList()
    }

    private fun isLoadableFontFile(file: File): Boolean {
        if (!file.isFile || !file.canRead()) return false
        val ext = file.extension.lowercase()
        if (ext != "ttf" && ext != "otf") return false
        val len = file.length()
        return len in 1L..MAX_TABLET_FONT_FILE_BYTES
    }

    private fun isIgnoredAuxiliaryFont(name: String): Boolean {
        val lower = name.lowercase()
        return lower.contains("emoji") ||
            lower.contains("symbol") ||
            lower.contains("italic") ||
            lower.contains("clock") ||
            lower.contains("mono")
    }

    private fun themeFontPriority(name: String): Int {
        val lower = name.lowercase()
        return when {
            lower.contains("regular") -> 0
            lower.contains("medium") -> 1
            lower.contains("semibold") || lower.contains("demibold") -> 2
            lower.contains("bold") -> 3
            else -> 4
        }
    }

    private fun canonicalKey(file: File): String =
        runCatching { file.canonicalPath }.getOrElse { file.absolutePath }

    private fun trimToBudget(files: List<File>, budget: Long): List<File> {
        val result = ArrayList<File>(files.size)
        var used = 0L
        for (file in files) {
            val len = file.length()
            if (len <= 0L || used + len > budget) continue
            result.add(file)
            used += len
        }
        return result
    }

    private companion object {
        const val IMPORT_FOLDER = 4201
        const val SAVE_PACKAGE = 4202
        const val MAX_TABLET_FONT_FILE_BYTES = 35L * 1024L * 1024L
        const val MAX_TABLET_FONT_TOTAL_BYTES = 48L * 1024L * 1024L
    }
}
