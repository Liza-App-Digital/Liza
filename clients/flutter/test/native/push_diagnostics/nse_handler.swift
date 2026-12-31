import Foundation
import Intents
import UserNotifications

// ledger:RL-push-native-diagnostics
@main
struct NSEHandlerTest {
    static func main() throws {
        // Подпроцесс для реальной межпроцессной конкуренции PrimaryBadgeSnapshot (LABA-3365).
        if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--badge-room" {
            let stateFile = URL(fileURLWithPath: CommandLine.arguments[2])
            let roomId = CommandLine.arguments[3]
            _ = PrimaryBadgeSnapshot.forAlert(
                owner: "A",
                roomId: roomId,
                eventId: "$ev-\(roomId)",
                counts: ["unread": 10],
                defaults: nil,
                eventReadStatus: .unread,
                stateFile: stateFile
            )
            exit(0)
        }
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
        try laba3365BadgeAndSweep(base)
    }

    static func laba3365BadgeAndSweep(_ base: URL) throws {
        // 1. ReadBannerSweep.eventReadStatus: .read / .unread / .unknown.
        let payload = """
        {"notifications":[
          {"read":true,"event":{"event_id":"$e-read"}},
          {"read":false,"event":{"event_id":"$e-unread"}}
        ]}
        """.data(using: .utf8)!
        assert(ReadBannerSweep.eventReadStatus(from: payload, eventId: "$e-read") == .read)
        assert(ReadBannerSweep.eventReadStatus(from: payload, eventId: "$e-unread") == .unread)
        assert(ReadBannerSweep.eventReadStatus(from: payload, eventId: "$e-absent") == .unknown)
        assert(ReadBannerSweep.eventReadStatus(from: Data("bad".utf8), eventId: "$e-read") == .unknown)
        assert(ReadBannerSweep.eventReadStatus(from: payload, eventId: nil) == .unknown)

        // 2. Два независимых процесса одновременно добавляют две разные комнаты
        // в единый файл primary_badge_state.json без потери записей.
        let stateFile = base.appendingPathComponent("primary_badge_state.json")
        PrimaryBadgeSnapshot.setClients(["A"], defaults: nil, stateFile: stateFile)
        assert(PrimaryBadgeSnapshot.save(
            ["clientName": "A", "count": 0, "rooms": [String](), "excluded": [String](), "seen": [String](), "marked": 0],
            defaults: nil,
            stateFile: stateFile
        ))
        let rooms = ["!roomA:test", "!roomB:test", "!roomC:test", "!roomD:test"]
        let procs = rooms.map { room -> Process in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            p.arguments = ["--badge-room", stateFile.path, room]
            return p
        }
        for p in procs { try p.run() }
        for p in procs { p.waitUntilExit(); assert(p.terminationStatus == 0) }
        // Пятая новая комната видит ВСЕ 4 предыдущие → бейдж ровно 5 (0 потерь!).
        let fifth = PrimaryBadgeSnapshot.forAlert(
            owner: "A",
            roomId: "!roomE:test",
            eventId: "$ev-E",
            counts: ["unread": 10],
            defaults: nil,
            eventReadStatus: .unread,
            stateFile: stateFile
        )
        assert(fifth?.intValue == 5, "expected 5 after 4 concurrent processes + 1, got \(String(describing: fifth))")

        // 3. Смена поколения gen сбрасывает устаревший журнал NSE.
        assert(PrimaryBadgeSnapshot.save(
            ["clientName": "A", "count": 0, "rooms": [String](), "excluded": [String](), "seen": [String](), "marked": 0],
            defaults: nil,
            stateFile: stateFile
        ))
        // 4. Подтверждённый .read через NotificationService возвращает badge == nil
        // и НЕ мутирует журнал (следующая новая комната даёт 1, а не 2!).
        let readService = NotificationService()
        readService.diagnosticJournal = NativePushJournal(directory: base.appendingPathComponent("read-j"))
        readService.badgeStateFile = stateFile
        readService.renderIntent = { content, _ in content }
        readService.readBannerSweepWithStatus = { _, _, _, done in
            DispatchQueue.global().async {
                done(ReadBannerSweep.SweepOutcome(removed: 1, eventStatus: .read))
            }
        }
        let readContent = UNMutableNotificationContent()
        readContent.userInfo = [
            "room_id": "!read-on-mac:test",
            "event_id": "$already-read",
            "client_name": "A",
            "counts": ["unread": 6],
            "type": "m.room.message",
            "sender_display_name": "Коллега",
            "content": ["msgtype": "m.text", "body": "привет"],
        ]
        var deliveredRead: UNNotificationContent?
        let readDone = DispatchSemaphore(value: 0)
        readService.didReceive(UNNotificationRequest(identifier: "r1", content: readContent, trigger: nil)) { c in
            deliveredRead = c
            readDone.signal()
        }
        assert(readDone.wait(timeout: .now() + 5) == .success)
        assert(deliveredRead?.badge == nil, "read event must NOT set badge, got \(String(describing: deliveredRead?.badge))")
        let diagRead = PrimaryBadgeSnapshot.diagnostics(defaults: nil, stateFile: stateFile)
        assert(diagRead["nse_reason"] as? String == "seen")
        assert(diagRead["event_read_status"] as? String == "read")

        // Следующее реально непрочитанное событие в новой комнате → бейдж 1 (не 2).
        let afterRead = PrimaryBadgeSnapshot.forAlert(
            owner: "A",
            roomId: "!truly-new:test",
            eventId: "$new-1",
            counts: ["unread": 6],
            defaults: nil,
            eventReadStatus: .unread,
            stateFile: stateFile
        )
        assert(afterRead?.intValue == 1, "expected 1 after suppressed read, got \(String(describing: afterRead))")

        // 5. Гонка serviceExtensionTimeWillExpire() и позднего callback sweep → ровно 1 вызов!
        let raceService = NotificationService()
        raceService.diagnosticJournal = NativePushJournal(directory: base.appendingPathComponent("race-j"))
        raceService.badgeStateFile = stateFile
        raceService.renderIntent = { content, _ in content }
        var sweepDone: ((ReadBannerSweep.SweepOutcome) -> Void)?
        raceService.readBannerSweepWithStatus = { _, _, _, done in
            sweepDone = done
        }
        let raceContent = UNMutableNotificationContent()
        raceContent.userInfo = [
            "room_id": "!race-room:test",
            "event_id": "$race-ev",
            "client_name": "A",
            "counts": ["unread": 6],
            "type": "m.room.message",
            "sender_display_name": "Коллега",
            "content": ["msgtype": "m.text", "body": "тест"],
        ]
        var raceCalls = 0
        let raceLock = NSLock()
        raceService.didReceive(UNNotificationRequest(identifier: "race", content: raceContent, trigger: nil)) { _ in
            raceLock.lock()
            raceCalls += 1
            raceLock.unlock()
        }
        // Истечение времени приходит раньше sweep; затем приходит sweep.
        raceService.serviceExtensionTimeWillExpire()
        sweepDone?(ReadBannerSweep.SweepOutcome(removed: 0, eventStatus: .read))
        Thread.sleep(forTimeInterval: 0.15)
        assert(raceCalls == 1, "expire+callback race must invoke handler once, got \(raceCalls)")
        let diagUnknown = PrimaryBadgeSnapshot.diagnostics(defaults: nil, stateFile: stateFile)
        assert(diagUnknown["event_read_status"] as? String == "unknown")

        // 5b. sweep уже вернул .read, пока avatar висит, затем приходит expire ->
        // сохранённый .read НЕ теряется, badge остаётся nil и журнал не мутируется!
        assert(PrimaryBadgeSnapshot.save(
            ["clientName": "A", "count": 3, "rooms": ["!r1:t"], "excluded": [String](), "seen": [String](), "marked": 0],
            defaults: nil,
            stateFile: stateFile
        ))
        let avatarHangService = NotificationService()
        avatarHangService.diagnosticJournal = NativePushJournal(directory: base.appendingPathComponent("avhang-j"))
        avatarHangService.badgeStateFile = stateFile
        let sweepApplied = DispatchSemaphore(value: 0)
        avatarHangService.readBannerSweepWithStatus = { _, _, _, done in
            done(ReadBannerSweep.SweepOutcome(removed: 1, eventStatus: .read))
            sweepApplied.signal()
        }
        avatarHangService.avatarFetcherOverride = { _, _, _ in
            // Намеренно не вызываем completion — имитируем зависшую загрузку аватара.
        }
        let avHangContent = UNMutableNotificationContent()
        avHangContent.userInfo = [
            "room_id": "!r2:t",
            "event_id": "$already-read-before-expire",
            "client_name": "A",
            "counts": ["unread": 4],
            "type": "m.room.message",
            "sender_display_name": "Коллега",
            "content": ["msgtype": "m.text", "body": "тест"],
        ]
        var avHangDelivered: UNNotificationContent?
        let avHangDone = DispatchSemaphore(value: 0)
        avatarHangService.didReceive(UNNotificationRequest(identifier: "avhang", content: avHangContent, trigger: nil)) { c in
            avHangDelivered = c
            avHangDone.signal()
        }
        assert(sweepApplied.wait(timeout: .now() + 2) == .success)
        Thread.sleep(forTimeInterval: 0.05)
        avatarHangService.serviceExtensionTimeWillExpire()
        assert(avHangDone.wait(timeout: .now() + 2) == .success)
        assert(avHangDelivered?.badge == nil, "expire after sweep(.read) must keep badge nil, got \(String(describing: avHangDelivered?.badge))")
        let diagAfterAvHang = PrimaryBadgeSnapshot.diagnostics(defaults: nil, stateFile: stateFile)
        assert(diagAfterAvHang["nse_reason"] as? String == "seen", "expected nse_reason=seen, got \(diagAfterAvHang)")
        assert(diagAfterAvHang["event_read_status"] as? String == "read")

        // 6. liza_clear == 2 всегда отдаёт badge == nil (без ошибочного обнуления).
        let clearService = NotificationService()
        clearService.diagnosticJournal = NativePushJournal(directory: base.appendingPathComponent("clear2-j"))
        clearService.badgeStateFile = stateFile
        clearService.readBannerSweep = { _, _, done in done(1) }
        let clearContent = UNMutableNotificationContent()
        clearContent.userInfo = ["liza_clear": 2, "client_name": "A", "counts": ["unread": 0]]
        var clearDelivered: UNNotificationContent?
        let clearDone = DispatchSemaphore(value: 0)
        clearService.didReceive(UNNotificationRequest(identifier: "c2", content: clearContent, trigger: nil)) { c in
            clearDelivered = c
            clearDone.signal()
        }
        assert(clearDone.wait(timeout: .now() + 5) == .success)
        assert(clearDelivered?.badge == nil, "liza_clear=2 must keep badge nil")
        print("LABA-3365: flock multiprocess + read suppression + expire race + clear=nil PASS")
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
