import Foundation

/// Число на иконке при закрытом приложении (LABA-3009). Общий файл для Runner и
/// NSE на iOS и macOS.
///
/// Ключи App Group и их писатели (каждый ключ пишет РОВНО один процесс):
/// - `primary_badge_snapshot` — Dart через `saveBadgeCount` (Runner): число,
///   его комнаты (`rooms`), комнаты, которые иконка законно не считает
///   (`excluded`), уже полученные события прочих комнат (`seen`), ручные пометки
///   «непрочитано» (`marked`), поколение `gen` (+1 на каждую запись) и время.
/// - `nse_badge_journal` — NSE: новые комнаты, за которые он уже прибавил
///   единицу при этом поколении снимка. Другое поколение → журнал пуст.
/// - `nse_badge_last` — NSE: последнее решение (для датчика `unread_badge`).
/// - `badge_pre_shown` — Runner при активации: что было на иконке ДО первой
///   записи Dart.
///
/// Раньше NSE ставил `max(1, count)` (пуш по прочитанной комнате поднимал «0» до
/// «1»), потом `count + 1` за комнату вне снимка (две новые комнаты всё равно
/// давали +1, пуш Stories — +1, запоздалый пуш прочитанного — +1).
enum PrimaryBadgeSnapshot {
    private static let key = "primary_badge_snapshot"
    static let journalKey = "nse_badge_journal"
    static let lastKey = "nse_badge_last"
    static let preShownKey = "badge_pre_shown"

    struct Decision: Equatable {
        let badge: Int?
        let reason: String?
        let capped: Bool
    }

    static func setClients(_ names: [String], defaults: UserDefaults?) {
        let previous = defaults?.stringArray(forKey: "client_names")
        if previous?.first != names.first {
            defaults?.removeObject(forKey: key)
            defaults?.removeObject(forKey: journalKey)
            defaults?.removeObject(forKey: lastKey)
        }
        defaults?.set(names, forKey: "client_names")
    }

    static func save(_ args: [String: Any]?, defaults: UserDefaults?, now: Date = Date()) -> Bool {
        guard let defaults = defaults, let owner = args?["clientName"] as? String, !owner.isEmpty,
              let count = args?["count"] as? Int, count >= 0,
              defaults.stringArray(forKey: "client_names")?.first == owner else { return false }
        let previous = defaults.dictionary(forKey: key)
        let gen = (previous?["gen"] as? Int ?? 0) + 1
        var snapshot: [String: Any] = ["clientName": owner, "count": count, "gen": gen,
                                       "at": now.timeIntervalSince1970]
        // Старый Dart (без `rooms`) — снимок без множества, NSE вернётся к полу.
        if let rooms = args?["rooms"] as? [String] {
            snapshot["rooms"] = rooms
            snapshot["excluded"] = args?["excluded"] as? [String] ?? []
            snapshot["seen"] = args?["seen"] as? [String] ?? []
            snapshot["marked"] = max(0, args?["marked"] as? Int ?? 0)
        }
        defaults.set(snapshot, forKey: key)
        return true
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

    /// Решение без побочных эффектов. Порядок для основного аккаунта:
    /// 1. снимка нет → 1 (`no_snapshot`); снимок без `gen` (Dart до v2) →
    ///    правило 11.12 (`legacy`);
    /// 2. комната в `excluded` (скрытая, Stories, компания, канал чужой роли) →
    ///    число как есть;
    /// 3. событие уже получено клиентом (`seen`) → как есть: запоздалый пуш;
    /// 4. комната уже в числе → как есть;
    /// 5. иначе число + |журнал ∪ {комната}| — две новые комнаты дают +2, два
    ///    пуша в одну новую — +1; без `room_id` — число + журнал, но не меньше 1;
    /// 6. потолок `counts.unread + marked`, если сервер прислал `counts`.
    static func decide(owner: String?, roomId: String?, eventId: String?, serverUnread: Int?,
                       defaults: UserDefaults?) -> Decision {
        let none = Decision(badge: nil, reason: nil, capped: false)
        guard let names = defaults?.stringArray(forKey: "client_names"),
              let primary = names.first, !primary.isEmpty else { return none }
        let recipient = owner?.isEmpty == false ? owner : (names.count == 1 ? primary : nil)
        guard let recipient = recipient, names.contains(recipient) else { return none }

        let stored = defaults?.dictionary(forKey: key)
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
            var journal = Set(journalRooms(gen: gen, defaults: defaults))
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

    private static func journalRooms(gen: Int, defaults: UserDefaults?) -> [String] {
        guard let journal = defaults?.dictionary(forKey: journalKey),
              journal["gen"] as? Int == gen else { return [] }
        return journal["rooms"] as? [String] ?? []
    }

    /// Число для alert при закрытом приложении + запись журнала новых комнат и
    /// последнего решения (только NSE-ключи; снимок Dart не трогается).
    static func forAlert(owner: String?, roomId: String? = nil, eventId: String? = nil,
                         counts: Any? = nil, defaults: UserDefaults?, now: Date = Date()) -> NSNumber? {
        let server = serverUnread(counts)
        let decision = decide(owner: owner, roomId: roomId, eventId: eventId, serverUnread: server,
                              defaults: defaults)
        guard let defaults = defaults, let reason = decision.reason, let badge = decision.badge else {
            return decision.badge.map { NSNumber(value: $0) }
        }
        if reason == "new_room", let room = roomId,
           let gen = defaults.dictionary(forKey: key)?["gen"] as? Int {
            var rooms = journalRooms(gen: gen, defaults: defaults)
            if !rooms.contains(room) { rooms.append(room) }
            defaults.set(["gen": gen, "rooms": Array(rooms.suffix(200))], forKey: journalKey)
        }
        var last: [String: Any] = ["reason": reason, "at": now.timeIntervalSince1970,
                                   "capped": decision.capped, "badge": badge]
        if let server = server { last["server_unread"] = server }
        defaults.set(last, forKey: lastKey)
        return NSNumber(value: badge)
    }

    /// Runner при активации приложения, ДО первой записи Dart: что видел
    /// человек на иконке и кто её писал последним.
    static func capturePreShown(_ shown: Int, defaults: UserDefaults?, now: Date = Date()) {
        guard let defaults = defaults else { return }
        let snapshotAt = defaults.dictionary(forKey: key)?["at"] as? Double ?? 0
        let nseAt = defaults.dictionary(forKey: lastKey)?["at"] as? Double ?? 0
        defaults.set(["value": max(0, shown), "at": now.timeIntervalSince1970,
                      "last_writer": nseAt > snapshotAt ? "nse" : "dart"], forKey: preShownKey)
    }

    /// Ответ канала `badgeDiagnostics` для датчика `unread_badge`.
    static func diagnostics(defaults: UserDefaults?) -> [String: Any] {
        var out: [String: Any] = [:]
        if let pre = defaults?.dictionary(forKey: preShownKey) {
            out["pre_shown"] = pre["value"]
            out["pre_at"] = pre["at"]
            out["last_writer"] = pre["last_writer"]
        }
        if let last = defaults?.dictionary(forKey: lastKey) {
            out["nse_reason"] = last["reason"]
            out["nse_at"] = last["at"]
            out["nse_capped"] = last["capped"]
            out["server_unread"] = last["server_unread"]
        }
        return out
    }
}
