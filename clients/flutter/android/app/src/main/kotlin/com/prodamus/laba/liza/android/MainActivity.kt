package com.prodamus.laba.liza.android

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.view.WindowManager
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    /** Канал защиты экрана: Flutter просит включить/снять FLAG_SECURE. */
    private var secureScreenChannel: MethodChannel? = null

    /** Канал буфера обмена: материализация `content://`-URI в байты. */
    private var clipboardChannel: MethodChannel? = null
    private var pushHealthChannel: MethodChannel? = null

    /** Тап по системному FCM-баннеру (его рисует система, не Dart). */
    private var pushTapChannel: MethodChannel? = null
    private var pendingPushTap: Map<String, String>? = null

    /** Канал «Сохранить как»: принимает ПУТЬ, а не байты (LABA-3011). */
    private var fileSaveChannel: MethodChannel? = null

    /** Канал свободного места на диске для потокового E2EE fallback (P1-7 / AC-28). */
    private var storageChannel: MethodChannel? = null

    private class PendingSave(val result: MethodChannel.Result, val path: String, val name: String)

    /** Чтение содержимого URI — блокирующий I/O, уводим с главного потока. */
    private val clipboardExecutor = Executors.newSingleThreadExecutor()

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
    }


    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        return provideEngine(this)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // Движок настроен в provideEngine, но канал защиты экрана привязан к
        // ОКНУ конкретной Activity, а не к движку: регистрируем его здесь и
        // снимаем в onDestroy, иначе переживший Activity движок будет держать
        // ссылку на убитое окно.
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SECURE_SCREEN_CHANNEL,
        )
        channel.setMethodCallHandler { call, result ->
            if (call.method != "setSecure") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val enabled = call.argument<Boolean>("enabled") ?: false
            // Работа с окном допустима только из главного потока.
            runOnUiThread {
                if (enabled) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                }
            }
            result.success(null)
        }
        secureScreenChannel = channel

        // Канал буфера обмена. Материализация читает `contentResolver`, который
        // берём из applicationContext (переживает kill/restore Activity —
        // движок синглтон), а не из Activity-контекста. I/O — в фоновом
        // executor'е, результат отдаём на главном потоке (контракт MethodChannel).
        val clipboard = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CLIPBOARD_CHANNEL,
        )
        clipboard.setMethodCallHandler { call, result ->
            if (call.method != "resolveContentUris") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val uris = call.argument<List<String>>("uris") ?: emptyList()
            val resolver = applicationContext.contentResolver
            clipboardExecutor.execute {
                val out = ArrayList<Map<String, Any?>>()
                for (uriStr in uris) {
                    try {
                        val uri = Uri.parse(uriStr)
                        val mime = resolver.getType(uri) ?: continue
                        // Материализуем только изображения — вставка альбома
                        // касается картинок; прочие типы вставки идут своим
                        // путём (файл-документ через реальный path на desktop).
                        if (!mime.startsWith("image")) continue
                        val bytes = resolver.openInputStream(uri)?.use { it.readBytes() }
                            ?: continue
                        out.add(
                            mapOf(
                                "name" to displayName(resolver, uri),
                                "mime" to mime,
                                "bytes" to bytes,
                            ),
                        )
                    } catch (_: Exception) {
                        // Битый/недоступный URI пропускаем — остальные доедут.
                    }
                }
                runOnUiThread { result.success(out) }
            }
        }
        clipboardChannel = clipboard
        fileSaveChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILE_SAVE_CHANNEL)
            .also { channel ->
                channel.setMethodCallHandler { call, result ->
                    if (call.method != "saveFromPath") {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                    startSave(call.argument("path"), call.argument("name"), call.argument("mime"), result)
                }
            }
        pendingPushTap = pushTap(intent)
        pushTapChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PUSH_TAP_CHANNEL)
            .also { tap ->
                tap.setMethodCallHandler { call, result ->
                    if (call.method != "takeNotificationTap") {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                    result.success(pendingPushTap)
                    pendingPushTap = null
                }
            }
        pushHealthChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "com.prodamus.laba.liza/push_health").also { health ->
            health.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getNotificationSettings" -> {
                        try { result.success(NativePushDiagnostics.settings(applicationContext)) }
                        catch (_: Exception) { result.error("settings_unavailable", null, null) }
                    }
                    "readDiagnosticJournal" -> clipboardExecutor.execute {
                        val entries = NativePushDiagnostics.read(applicationContext)
                        runOnUiThread { result.success(entries) }
                    }
                    "openNotificationSettings" -> {
                        try {
                            startActivity(NativePushDiagnostics.settingsIntent(this))
                            result.success(true)
                        } catch (_: Exception) { result.success(false) }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        storageChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, STORAGE_CHANNEL)
            .also { storage ->
                storage.setMethodCallHandler { call, result ->
                    if (call.method != "getFreeDiskBytes") {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                    val reqPath = call.argument<String>("path")
                    clipboardExecutor.execute {
                        val bytes: Long? = try {
                            val candidate = if (!reqPath.isNullOrEmpty() && File(reqPath).exists()) {
                                reqPath
                            } else {
                                applicationContext.cacheDir.absolutePath
                            }
                            StatFs(candidate).availableBytes
                        } catch (_: Exception) {
                            null
                        }
                        runOnUiThread { result.success(bytes) }
                    }
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        pushTap(intent)?.let { pushTapChannel?.invokeMethod("notificationTap", it) }
    }

    /**
     * Extras intent от тапа по системному FCM-баннеру: ключи `data` плюс
     * `google.message_id`. Запуск из «недавних» повторяет старый intent —
     * его не открываем; разобранный помечаем, снимая признак FCM.
     */
    private fun pushTap(intent: Intent?): Map<String, String>? {
        if (intent == null ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) {
            return null
        }
        if (!intent.hasExtra("google.message_id")) return null
        val roomId = intent.getStringExtra("room_id") ?: return null
        intent.removeExtra("google.message_id")
        return listOf("event_id", "client_name").fold(mapOf("room_id" to roomId)) { tap, key ->
            intent.getStringExtra(key)?.let { tap + (key to it) } ?: tap
        }
    }

    private fun startSave(path: String?, name: String?, mime: String?, result: MethodChannel.Result) {
        if (path == null || name == null) {
            result.error("bad_args", null, null)
            return
        }
        if (pendingSave != null) {
            result.error("busy", null, null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType(mime ?: "application/octet-stream")
            .putExtra(Intent.EXTRA_TITLE, name)
        pendingSave = PendingSave(result, path, name)
        try {
            startActivityForResult(intent, REQUEST_SAVE)
        } catch (e: Exception) {
            pendingSave = null
            result.error("no_picker", e.javaClass.simpleName, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST_SAVE) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val save = pendingSave ?: return
        pendingSave = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            save.result.success(null)
            return
        }
        val resolver = applicationContext.contentResolver
        clipboardExecutor.execute {
            try {
                // Потоком, буфером 64 КБ: размер файла не ограничен кучей.
                resolver.openOutputStream(uri, "w")!!.use { out ->
                    FileInputStream(save.path).use { it.copyTo(out, 64 * 1024) }
                }
                val shown = displayName(resolver, uri) ?: save.name
                runOnUiThread { save.result.success(shown) }
            } catch (e: Exception) {
                // Недописанный документ не должен выглядеть как сохранённый файл.
                try {
                    DocumentsContract.deleteDocument(resolver, uri)
                } catch (_: Exception) {
                }
                runOnUiThread { save.result.error("write_failed", e.javaClass.simpleName, null) }
            }
        }
    }

    /** Имя файла из `OpenableColumns.DISPLAY_NAME`; null → Dart-fallback. */
    private fun displayName(
        resolver: android.content.ContentResolver,
        uri: Uri,
    ): String? {
        return try {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst() && cursor.columnCount > 0) {
                        cursor.getString(0)
                    } else {
                        null
                    }
                }
        } catch (_: Exception) {
            null
        }
    }

    override fun onDestroy() {
        secureScreenChannel?.setMethodCallHandler(null)
        secureScreenChannel = null
        clipboardChannel?.setMethodCallHandler(null)
        clipboardChannel = null
        fileSaveChannel?.setMethodCallHandler(null)
        fileSaveChannel = null
        pushTapChannel?.setMethodCallHandler(null)
        pushTapChannel = null
        pushHealthChannel?.setMethodCallHandler(null)
        pushHealthChannel = null
        storageChannel?.setMethodCallHandler(null)
        storageChannel = null
        // Страховка от «залипшего» флага: android:configChanges в манифесте
        // покрывает поворот/смену темы/плотности — ЭТА Activity из-за них не
        // пересоздаётся. Но она умирает при возврате из фона после kill
        // процесса системой (или в системном "Force stop"), а движок —
        // синглтон в companion object и переживает смерть Activity. Новая
        // Activity получит чистое окно без FLAG_SECURE, а Dart-состояние
        // (счётчик стражей) само повторный setSecure(true) не пришлёт до
        // ближайшего resumed. Снимаем явно, чтобы окно умирающей Activity не
        // осталось с флагом «в наследство» при повторном использовании
        // движка.
        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        super.onDestroy()
    }

    companion object {
        /** Совпадает с `MethodChannel` в `lib/utils/secure_screen.dart`. */
        const val SECURE_SCREEN_CHANNEL = "ru.liza/secure_screen"

        /** Совпадает с `MethodChannel('liza/clipboard')` в `lib/utils/clipboard_paste.dart`. */
        const val CLIPBOARD_CHANNEL = "liza/clipboard"

        /** Совпадает с `androidFileSaveChannel` в `lib/utils/android_file_save.dart`. */
        const val FILE_SAVE_CHANNEL = "liza/file_save"
        /** Совпадает с `BackgroundPush.androidPushTapChannel`. */
        const val PUSH_TAP_CHANNEL = "liza/push_tap"
        /** Совпадает с `E2eeStreamingFallback.storageChannelName`. */
        const val STORAGE_CHANNEL = "liza/storage"
        private const val REQUEST_SAVE = 0x4C53

        /** Не поле Activity: система убивает её под открытым диалогом, а движок
         *  (и ждущий Dart-future) живёт дальше. */
        private var pendingSave: PendingSave? = null

        var engine: FlutterEngine? = null
        fun provideEngine(context: Context): FlutterEngine {
            val eng = engine ?: FlutterEngine(context, emptyArray(), true, false)
            engine = eng
            return eng
        }
    }
}
