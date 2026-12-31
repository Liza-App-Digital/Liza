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
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    /** Канал защиты экрана: Flutter просит включить/снять FLAG_SECURE. */
    private var secureScreenChannel: MethodChannel? = null

    /** Канал буфера обмена: материализация `content://`-URI в байты. */
    private var clipboardChannel: MethodChannel? = null
    private var pushHealthChannel: MethodChannel? = null

    /** Тап по системному FCM-баннеру (его рисует система, не Dart).
     *  Очередь живёт в `companion object` вместе с singleton `FlutterEngine`,
     *  чтобы пересоздание Activity до ACK не теряло нажатия (LABA-3363 P2-1). */
    private var pushTapChannel: MethodChannel? = null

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
        val coldTap = capturePushTap(intent, launchMode = "cold")
        pushTapChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PUSH_TAP_CHANNEL)
            .also { tap ->
                tap.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "takeNotificationTaps" -> {
                            result.success(pendingPushTaps.toList())
                        }
                        "ackNotificationTap" -> {
                            val tapId = call.argument<String>("tap_id")
                            if (!tapId.isNullOrEmpty()) {
                                val iter = pendingPushTaps.iterator()
                                while (iter.hasNext()) {
                                    if (iter.next()["tap_id"] == tapId) iter.remove()
                                }
                            }
                            result.success(null)
                        }
                        "takeNotificationTap" -> {
                            result.success(pendingPushTaps.pollFirst())
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        // Если Activity пересоздана на уже живом singleton FlutterEngine,
        // Dart уже слушает `notificationTap` и не вызовет `takeNotificationTaps`
        // повторно; на настоящем холодном старте событие останется в
        // `pendingPushTaps` до `ackNotificationTap` и дедуплицируется по `tap_id`.
        if (coldTap != null) {
            pushTapChannel?.invokeMethod("notificationTap", coldTap)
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
        capturePushTap(intent, launchMode = "warm")?.let { entry ->
            // Остаётся в pendingPushTaps до явного ackNotificationTap от Dart:
            // если слушатель ещё не поднят, Dart заберёт его через takeNotificationTaps.
            pushTapChannel?.invokeMethod("notificationTap", entry)
        }
    }

    /**
     * Extras intent от тапа по системному FCM-баннеру: ключи `data` плюс
     * `google.message_id`. Запуск из «недавних» повторяет старый intent —
     * его не открываем; разобранный помечаем, снимая признак FCM.
     *
     * LABA-3363 / LABA-3233: фиксируем КАЖДОЕ нажатие ДО проверки `room_id`
     * (и на холодном, и на тёплом запуске), чтобы потерянные нажатия попадали
     * в диагностику.
     */
    private fun capturePushTap(intent: Intent?, launchMode: String): Map<String, Any>? {
        if (intent == null ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) {
            return null
        }
        if (!intent.hasExtra("google.message_id")) return null
        intent.removeExtra("google.message_id")
        val roomId = intent.getStringExtra("room_id")?.trim() ?: ""
        val hasRoomId = roomId.isNotEmpty()
        NativePushDiagnostics.pushTap(applicationContext, launchMode, hasRoomId)
        val entry = linkedMapOf<String, Any>(
            "tap_id" to UUID.randomUUID().toString(),
            "launch_mode" to launchMode,
            "has_room_id" to hasRoomId,
            "room_id" to roomId,
        )
        for (key in listOf("event_id", "client_name")) {
            intent.getStringExtra(key)?.takeIf { it.isNotEmpty() }?.let { entry[key] = it }
        }
        if (pendingPushTaps.size >= MAX_PENDING_PUSH_TAPS) {
            pendingPushTaps.pollFirst()
            NativePushDiagnostics.pushTapOverflow(applicationContext)
        }
        pendingPushTaps.addLast(entry)
        return entry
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
        private const val MAX_PENDING_PUSH_TAPS = 16

        /** Очередь нажатий на системный FCM-баннер с временем жизни singleton
         *  `FlutterEngine` (переживает пересоздание Activity до ACK от Dart). */
        private val pendingPushTaps: ArrayDeque<Map<String, Any>> = ArrayDeque()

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
