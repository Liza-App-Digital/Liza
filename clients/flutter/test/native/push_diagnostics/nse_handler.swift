import Foundation
import Intents
import UserNotifications

// ledger:RL-push-native-diagnostics
@main
struct NSEHandlerTest {
    static func main() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nse-handler-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let unavailable = base.appendingPathComponent("not-a-directory")
        try Data().write(to: unavailable)
        // AC:RL-push-native-diagnostics/5 — реальный NSE path с недоступным
        // spool сохраняет единственный callback и исходный результат ветки.
        for directory in [base.appendingPathComponent("journal"), unavailable] {
            let service = NotificationService()
            service.diagnosticJournal = NativePushJournal(directory: directory)
            let content = UNMutableNotificationContent()
            content.title = "sentinel"
            let request = UNNotificationRequest(identifier: "test", content: content, trigger: nil)
            var calls = 0
            service.didReceive(request) { result in
                calls += 1
                // Существующая ветка missing event/room возвращает empty content.
                assert(result.title.isEmpty && result.body.isEmpty)
            }
            assert(calls == 1)
            if let entries = service.diagnosticJournal?.read() {
                // AC:RL-push-native-diagnostics/10 — request сохраняется у всех стадий.
                assert(entries.count == 3)
                assert(entries.allSatisfy { $0["request_hash"] as? String == NativePushJournal.hash("test") })
                let completed = entries.first { $0["s"] as? String == "nseCompleted" }!
                assert(completed["render_recipe"] as? String == "empty")
            }
        }
        print("NotificationService: callback with healthy/failed diagnostic storage PASS")

        // AC:RL-push-clearing-alert-v2/6 — пуш снятия v2 (liza_clear=2, без
        // room_id/event_id): один callback с ПУСТЫМ содержимым (с filtering
        // entitlement iOS его подавит), стадия nseSuppressed, а не nseError.
        let clearDir = base.appendingPathComponent("clear")
        let journal = NativePushJournal(directory: clearDir)
        let service = NotificationService()
        service.diagnosticJournal = journal
        var sweptFor: String?
        service.readBannerSweep = { clientName, _, completion in
            sweptFor = clientName
            DispatchQueue.global().async { completion(2) }
        }
        let content = UNMutableNotificationContent()
        content.body = "Новые сообщения прочитаны"
        content.userInfo = ["liza_clear": 2, "client_name": "nse-test"]
        let request = UNNotificationRequest(identifier: "clear", content: content, trigger: nil)
        let done = DispatchSemaphore(value: 0)
        var calls = 0
        service.didReceive(request) { result in
            calls += 1
            assert(result.title.isEmpty && result.body.isEmpty, "clear push must deliver empty content")
            done.signal()
        }
        assert(done.wait(timeout: .now() + 6) == .success, "clear push: no callback")
        Thread.sleep(forTimeInterval: 0.2)
        assert(calls == 1, "clear push: callbacks=\(calls)")
        let stages = (journal.read() ?? []).compactMap { $0["s"] as? String }
        assert(stages.contains("nseSuppressed"), "stages=\(stages)")
        assert(!stages.contains("nseError"), "stages=\(stages)")
        assert(sweptFor == "nse-test", "sweep must use client_name token, got \(String(describing: sweptFor))")
        // Истечение времени после ответа не должно показать запасной текст.
        service.serviceExtensionTimeWillExpire()
        assert(calls == 1, "expire after clear: callbacks=\(calls)")
        print("NotificationService: alert-clearing v2 suppressed PASS")

        try groupTitle(base)
    }

    /// Прогоняет пуш через настоящий didReceive. macOS не перерисовывает title
    /// по интенту, поэтому заголовок, который нарисует iOS, — `INPerson.displayName`.
    static func render(_ base: URL, _ info: [String: Any]) -> (UNNotificationContent, INSendMessageIntent) {
        let service = NotificationService()
        service.diagnosticJournal = NativePushJournal(directory: base.appendingPathComponent("title"))
        service.readBannerSweep = { _, _, completion in completion(0) }
        var intent: INSendMessageIntent?
        service.renderIntent = { content, value in
            intent = value
            return content
        }
        let content = UNMutableNotificationContent()
        content.userInfo = ["room_id": "!room:test", "event_id": "$e", "type": "m.room.message"]
            .merging(info) { $1 }
        var shown: UNNotificationContent?
        let done = DispatchSemaphore(value: 0)
        service.didReceive(UNNotificationRequest(identifier: "t", content: content, trigger: nil)) {
            shown = $0
            done.signal()
        }
        assert(done.wait(timeout: .now() + 6) == .success, "no callback")
        return (shown!, intent!)
    }

    static func groupTitle(_ base: URL) throws {
        let nadya: [String: Any] = ["sender": "@nadya:test", "sender_display_name": "Надя"]
        let team: [String: Any] = ["room_name": "Команда"]
        func content(_ value: [String: Any]) -> [String: Any] { ["content": value] }

        // AC:RL-push-group-chat-title/1, /2 — группа: заголовок = чат, автор один раз.
        let cases: [(String, [String: Any])] = [
            ("текст", content(["msgtype": "m.text", "body": "привет"])),
            ("многострочный", content(["msgtype": "m.text", "body": "ДЕНИС\n\nНавыки: в работе"])),
            ("подпись", content(["msgtype": "m.image", "body": "подпись"])),
            ("фото", content(["msgtype": "m.image"])),
            ("видео", content(["msgtype": "m.video"])),
            ("файл", content(["msgtype": "m.file"])),
            ("стикер", ["type": "m.sticker"]),
            ("аудио", content(["msgtype": "m.audio"])),
            ("голосовое", content(["msgtype": "m.audio", "voice": true])),
            ("зашифрованное", ["type": "m.room.encrypted"]),
            ("без content", [:]),
        ]
        for (name, extra) in cases {
            let (shown, intent) = render(base, nadya.merging(team) { $1 }.merging(extra) { $1 })
            assert(intent.sender?.displayName == "Команда", "\(name): \(intent.sender?.displayName ?? "")")
            assert(shown.title == "Команда", name)
            assert(intent.sender?.customIdentifier == "!room:test", name)
            assert(intent.sender?.personHandle?.value == "!room:test", name)
            assert(intent.speakableGroupName == nil, name)
            assert(shown.body.components(separatedBy: "Надя").count == 2, "\(name): \(shown.body)")
            assert(shown.threadIdentifier == "!room:test" && intent.conversationIdentifier == "!room:test", name)
        }

        // AC:RL-push-group-chat-title/3 — личный чат как раньше.
        let hello = content(["msgtype": "m.text", "body": "привет"])
        let (direct, directIntent) = render(base, nadya.merging(hello) { $1 })
        assert(directIntent.sender?.displayName == "Надя" && directIntent.sender?.customIdentifier == "@nadya:test")
        assert(direct.body == "привет", direct.body)

        // AC:RL-push-group-chat-title/4 — чат назван именем автора: имя один раз.
        let (same, sameIntent) = render(base, nadya.merging(["room_name": "Надя"]) { $1 }.merging(hello) { $1 })
        assert(sameIntent.sender?.displayName == "Надя" && same.body == "привет", same.body)

        // AC:RL-push-group-chat-title/5 — автора в пуше нет: чат, а не «Unknown».
        let (_, anonymous) = render(base, team.merging(hello) { $1 })
        assert(anonymous.sender?.displayName == "Команда")
        print("NotificationService: group title PASS")
    }
}
