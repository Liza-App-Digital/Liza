import Foundation
import Darwin

/// Число на иконке при закрытом приложении (LABA-3009, усилено в LABA-3365).
/// Общий файл для Runner и NSE на iOS и macOS.
///
/// Единый межпроцессный источник состояния — JSON-файл `primary_badge_state.json`
/// в контейнере App Group, защищённый POSIX `flock` с ограниченным таймаутом
/// (250 мс) и атомарной заменой (`Data.write(.atomic)`):
/// - конкурентные процессы NSE для двух разных комнат не теряют записи журнала;
/// - смена поколения `gen` приложением (Dart) видна NSE атомарно без кэша
///   `cfprefsd`/`UserDefaults`;
/// - при недоступности контейнера (или в legacy unit-тестах с `stateFile == nil`)
///   используется совместимый fallback на `UserDefaults`.
enum PrimaryBadgeSnapshot {
    private static let key = "primary_badge_snapshot"
    static let journalKey = "nse_badge_journal"
    static let lastKey = "nse_badge_last"
    static let preShownKey = "badge_pre_shown"
    private static let clientNamesKey = "client_names"

    /// Ограничение ожидания межпроцессной блокировки: NSE не имеет права зависать
    /// на `flock` до истечения `serviceExtensionTimeWillExpire`.
    static let lockTimeout: TimeInterval = 0.25

    /// Трёхзначный статус прочтения события по живому `GET /notifications`
    /// (LABA-3365): отсутствие `event_id`, таймаут или ошибка → строго `unknown`.
    enum EventReadStatus: String {
        case read
        case unread
        case unknown
    }

    struct Decision: Equatable {
        let badge: Int?
        let reason: String?
        let capped: Bool
    }

    /// Путь к единому файлу состояния в контейнере App Group; `nil`, если
    /// контейнер недоступен (вне iOS/macOS app group или без entitlements).
    static func defaultStateFile(appGroup: String) -> URL? {
        guard !appGroup.isEmpty,
              let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroup
              ) else { return nil }
        return container.appendingPathComponent("primary_badge_state.json")
    }

    // MARK: - Межпроцессное координированное хранилище (flock + atomic write)

    private static func lockFileURL(for stateFile: URL) -> URL {
        stateFile.deletingPathExtension().appendingPathExtension("lock")
    }

    /// Захват эксклюзивного `flock` в пределах [timeout]. При занятом замке
    /// после истечения таймаута возвращает `nil` (без бесконечного ожидания).
    private static func acquireLock(for stateFile: URL, timeout: TimeInterval = lockTimeout) -> Int32? {
        let dir = stateFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = lockFileURL(for: stateFile).path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return fd
            }
            if Date() >= deadline {
                close(fd)
                return nil
            }
            usleep(5_000) // 5 мс между попытками
        }
    }

    private static func releaseLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private static func readStateDict(stateFile: URL?, defaults: UserDefaults?) -> [String: Any] {
        if let file = stateFile,
           let data = try? Data(contentsOf: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        // Fallback / первичная миграция из UserDefaults.
        var dict: [String: Any] = [:]
        if let names = defaults?.stringArray(forKey: clientNamesKey) {
            dict[clientNamesKey] = names
        }
        if let snap = defaults?.dictionary(forKey: key) {
            dict[key] = snap
        }
        if let j = defaults?.dictionary(forKey: journalKey) {
            dict[journalKey] = j
        }
        if let last = defaults?.dictionary(forKey: lastKey) {
            dict[lastKey] = last
        }
        if let pre = defaults?.dictionary(forKey: preShownKey) {
            dict[preShownKey] = pre
        }
        return dict
    }

    private static func writeStateDict(_ dict: [String: Any], stateFile: URL?, defaults: UserDefaults?) {
        if let file = stateFile {
            let dir = file.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: dict) {
                try? data.write(to: file, options: .atomic)
            }
        }
        guard let defaults = defaults else { return }
        if let names = dict[clientNamesKey] as? [String] {
            defaults.set(names, forKey: clientNamesKey)
        }
        if let snap = dict[key] as? [String: Any] {
            defaults.set(snap, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        if let j = dict[journalKey] as? [String: Any] {
            defaults.set(j, forKey: journalKey)
        } else {
            defaults.removeObject(forKey: journalKey)
        }
        if let last = dict[lastKey] as? [String: Any] {
            defaults.set(last, forKey: lastKey)
        } else {
            defaults.removeObject(forKey: lastKey)
        }
        if let pre = dict[preShownKey] as? [String: Any] {
            defaults.set(pre, forKey: preShownKey)
        }
    }

    @discardableResult
    private static func mutateState<T>(
        stateFile: URL?,
        defaults: UserDefaults?,
        lockTimeout: TimeInterval = lockTimeout,
        body: (inout [String: Any], _ locked: Bool) -> T
    ) -> T {
        if let file = stateFile {
            if let fd = acquireLock(for: file, timeout: lockTimeout) {
                defer { releaseLock(fd) }
                var dict = readStateDict(stateFile: file, defaults: defaults)
                let result = body(&dict, true)
                writeStateDict(dict, stateFile: file, defaults: defaults)
                return result
            }
            // Таймаут блокировки: строго read-only без мутации файла/журнала.
            var dict = readStateDict(stateFile: file, defaults: defaults)
            return body(&dict, false)
        }
        var dict = readStateDict(stateFile: nil, defaults: defaults)
        let result = body(&dict, defaults != nil)
        if defaults != nil {
            writeStateDict(dict, stateFile: nil, defaults: defaults)
        }
        return result
    }

    // MARK: - Публичный контракт

    static func setClients(_ names: [String], defaults: UserDefaults?, stateFile: URL? = nil) {
        mutateState(stateFile: stateFile, defaults: defaults) { dict, locked in
            guard locked else { return }
            let previous = dict[clientNamesKey] as? [String]
            if previous?.first != names.first {
                dict.removeValue(forKey: key)
                dict.removeValue(forKey: journalKey)
                dict.removeValue(forKey: lastKey)
            }
            dict[clientNamesKey] = names
        }
    }

    static func save(
        _ args: [String: Any]?,
        defaults: UserDefaults?,
        now: Date = Date(),
        stateFile: URL? = nil
    ) -> Bool {
        guard let owner = args?["clientName"] as? String, !owner.isEmpty,
              let count = args?["count"] as? Int, count >= 0 else { return false }
        return mutateState(stateFile: stateFile, defaults: defaults) { dict, locked in
            guard locked else { return false }
            guard (dict[clientNamesKey] as? [String])?.first == owner else { return false }
            let previous = dict[key] as? [String: Any]
            let gen = (previous?["gen"] as? Int ?? 0) + 1
            var snapshot: [String: Any] = [
                "clientName": owner,
                "count": count,
                "gen": gen,
                "at": now.timeIntervalSince1970,
            ]
            // Старый Dart (без `rooms`) — снимок без множества, NSE вернётся к полу.
            if let rooms = args?["rooms"] as? [String] {
                snapshot["rooms"] = rooms
                snapshot["excluded"] = args?["excluded"] as? [String] ?? []
                snapshot["seen"] = args?["seen"] as? [String] ?? []
                snapshot["marked"] = max(0, args?["marked"] as? Int ?? 0)
            }
            dict[key] = snapshot
            return true
        }
    }

    /// Серверный `counts.unread` из payload: Sygnal кладёт JSON-строку
    /// `{"unread":N}`, ветки очистки — словарь. Нет или не разобрался → nil.
    static func serverUnread(_ counts: Any?) -> Int? {
        var dict = counts as? [String: Any]
        if dict == nil, let text = counts as? String, let data = text.data(using: .utf8) {
            dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let value = dict?["unread"] as? Int, value >= 0 else { return nil }
        return value
    }

    /// Решение без побочных эффектов (совместимая сигнатура + перегрузка по dict).
    static func decide(
        owner: String?,
        roomId: String?,
        eventId: String?,
        serverUnread: Int?,
        defaults: UserDefaults?,
        stateFile: URL? = nil
    ) -> Decision {
        let dict = readStateDict(stateFile: stateFile, defaults: defaults)
        return decide(owner: owner, roomId: roomId, eventId: eventId, serverUnread: serverUnread, state: dict)
    }

    private static func decide(
        owner: String?,
        roomId: String?,
        eventId: String?,
        serverUnread: Int?,
        state: [String: Any]
    ) -> Decision {
        let none = Decision(badge: nil, reason: nil, capped: false)
        guard let names = state[clientNamesKey] as? [String],
              let primary = names.first, !primary.isEmpty else { return none }
        let recipient = owner?.isEmpty == false ? owner : (names.count == 1 ? primary : nil)
        guard let recipient = recipient, names.contains(recipient) else { return none }

        let stored = state[key] as? [String: Any]
        let ownSnapshot = stored?["clientName"] as? String == primary
        let count = ownSnapshot ? stored?["count"] as? Int : nil
        // Входящее событие вторичного аккаунта не меняет число первичного.
        guard recipient == primary else { return Decision(badge: count, reason: nil, capped: false) }
        guard let count = count, let snapshot = stored else {
            return Decision(badge: 1, reason: "no_snapshot", capped: false)
        }
        let room = roomId?.isEmpty == false ? roomId : nil
        let rooms = snapshot["rooms"] as? [String]
        guard let gen = snapshot["gen"] as? Int, let counted = rooms else {
            if let rooms = rooms, let room = room {
                return Decision(badge: rooms.contains(room) ? count : count + 1, reason: "legacy",
                                capped: false)
            }
            return Decision(badge: max(1, count), reason: "legacy", capped: false)
        }
        var badge: Int
        let reason: String
        if let room = room, (snapshot["excluded"] as? [String] ?? []).contains(room) {
            badge = count; reason = "excluded"
        } else if let event = eventId, !event.isEmpty,
                  (snapshot["seen"] as? [String] ?? []).contains(event) {
            badge = count; reason = "seen"
        } else if let room = room, counted.contains(room) {
            badge = count; reason = "in_rooms"
        } else {
            var journal = Set(journalRooms(gen: gen, state: state))
            if let room = room {
                journal.insert(room)
                badge = count + journal.count; reason = "new_room"
            } else {
                badge = max(1, count + journal.count); reason = "floor"
            }
        }
        var capped = false
        if let server = serverUnread {
            let limit = server + (snapshot["marked"] as? Int ?? 0)
            if badge > limit { badge = limit; capped = true }
        }
        return Decision(badge: badge, reason: reason, capped: capped)
    }

    private static func journalRooms(gen: Int, state: [String: Any]) -> [String] {
        guard let journal = state[journalKey] as? [String: Any],
              journal["gen"] as? Int == gen else { return [] }
        return journal["rooms"] as? [String] ?? []
    }

    /// Число для alert при закрытом приложении + атомарная запись журнала новых
    /// комнат и последнего решения (LABA-3365).
    ///
    /// - [eventReadStatus] == `.read`: сервер подтвердил прочтение этого события
    ///   на другом устройстве → возвращаем `nil` (иконка ОС не меняется, журнал
    ///   не мутируется, в `last` фиксируем `reason="seen"` и `event_read_status="read"`).
    /// - [eventReadStatus] == `.unread` / `.unknown`: вычисляем решение по
    ///   СВЕЖЕМУ координированному состоянию (не перезаписывая журнал другого
    ///   поколения или параллельного процесса NSE).
    static func forAlert(
        owner: String?,
        roomId: String? = nil,
        eventId: String? = nil,
        counts: Any? = nil,
        defaults: UserDefaults?,
        now: Date = Date(),
        eventReadStatus: EventReadStatus = .unknown,
        stateFile: URL? = nil,
        lockTimeout: TimeInterval = lockTimeout
    ) -> NSNumber? {
        let server = serverUnread(counts)
        return mutateState(stateFile: stateFile, defaults: defaults, lockTimeout: lockTimeout) { dict, locked in
            // Сервер подтвердил, что событие уже прочитано (например, на Mac/Web):
            // не прибавляем единицу, не трогаем журнал и не перебиваем иконку
            // потенциально устаревшим snapshot.count (возвращаем nil).
            if eventReadStatus == .read {
                if locked {
                    var last: [String: Any] = [
                        "reason": "seen",
                        "event_read_status": EventReadStatus.read.rawValue,
                        "at": now.timeIntervalSince1970,
                        "capped": false,
                    ]
                    if let server = server { last["server_unread"] = server }
                    dict[lastKey] = last
                }
                return nil
            }

            let decision = decide(
                owner: owner,
                roomId: roomId,
                eventId: eventId,
                serverUnread: server,
                state: dict
            )
            guard let reason = decision.reason, let badge = decision.badge else {
                return decision.badge.map { NSNumber(value: $0) }
            }
            if locked {
                if reason == "new_room", let room = roomId,
                   let gen = (dict[key] as? [String: Any])?["gen"] as? Int {
                    var rooms = journalRooms(gen: gen, state: dict)
                    if !rooms.contains(room) { rooms.append(room) }
                    dict[journalKey] = ["gen": gen, "rooms": Array(rooms.suffix(200))]
                }
                var last: [String: Any] = [
                    "reason": reason,
                    "event_read_status": eventReadStatus.rawValue,
                    "at": now.timeIntervalSince1970,
                    "capped": decision.capped,
                    "badge": badge,
                ]
                if let server = server { last["server_unread"] = server }
                dict[lastKey] = last
            }
            return NSNumber(value: badge)
        }
    }

    /// Runner при активации приложения, ДО первой записи Dart: что видел
    /// человек на иконке и кто её писал последним.
    static func capturePreShown(
        _ shown: Int,
        defaults: UserDefaults?,
        now: Date = Date(),
        stateFile: URL? = nil
    ) {
        mutateState(stateFile: stateFile, defaults: defaults) { dict, locked in
            guard locked else { return }
            let snapshotAt = (dict[key] as? [String: Any])?["at"] as? Double ?? 0
            let nseAt = (dict[lastKey] as? [String: Any])?["at"] as? Double ?? 0
            dict[preShownKey] = [
                "value": max(0, shown),
                "at": now.timeIntervalSince1970,
                "last_writer": nseAt > snapshotAt ? "nse" : "dart",
            ]
        }
    }

    /// Ответ канала `badgeDiagnostics` для датчика `unread_badge`.
    static func diagnostics(defaults: UserDefaults?, stateFile: URL? = nil) -> [String: Any] {
        let dict = readStateDict(stateFile: stateFile, defaults: defaults)
        var out: [String: Any] = [:]
        if let pre = dict[preShownKey] as? [String: Any] {
            out["pre_shown"] = pre["value"]
            out["pre_at"] = pre["at"]
            out["last_writer"] = pre["last_writer"]
        }
        if let last = dict[lastKey] as? [String: Any] {
            out["nse_reason"] = last["reason"]
            out["nse_at"] = last["at"]
            out["nse_capped"] = last["capped"]
            out["server_unread"] = last["server_unread"]
            if let readStatus = last["event_read_status"] {
                out["event_read_status"] = readStatus
            }
        }
        return out
    }
}
