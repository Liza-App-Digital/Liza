import Foundation
import UserNotifications

/// Р2 L1/L2 (спека 2026-11-12-push-sync-industry-alignment): снимает баннеры
/// событий, уже прочитанных на другом устройстве, БЕЗ фонового clearing-пуша.
/// Источник правды — сервер: `GET /notifications` отдаёт `read=true` для
/// событий до read-receipt пользователя. Ошибка/таймаут/нет токена → не
/// снимаем НИЧЕГО (fail-open: лишний баннер лучше потерянного).
///
/// Файл живёт в папке NSE (входит в расширение через synchronized group) и
/// явно добавлен в таргет Runner — им же пользуется BGAppRefresh приложения.
enum ReadBannerSweep {
    static let timeout: TimeInterval = 3
    static let limit = 50

    struct Credentials: Equatable {
        let homeserver: String
        let accessToken: String
    }

    /// Токен аккаунта-адресата. Ключи `accessToken.<client_name>` пишет
    /// background_push.dart на каждый аккаунт. Легаси-ключ без суффикса берём
    /// только при одном аккаунте: иначе сняли бы баннеры по чужим прочтениям.
    static func credentials(clientName: String?, defaults: UserDefaults?) -> Credentials? {
        guard let defaults = defaults else { return nil }
        let names = defaults.stringArray(forKey: "client_names") ?? []
        if let cn = clientName, !cn.isEmpty {
            guard names.contains(cn) else { return nil }
            if let hs = defaults.string(forKey: "homeserverUrl.\(cn)"),
               let token = defaults.string(forKey: "accessToken.\(cn)"),
               !hs.isEmpty, !token.isEmpty {
                return Credentials(homeserver: hs, accessToken: token)
            }
            guard names == [cn] else { return nil }
        } else if names.count != 1 {
            return nil
        }
        guard let hs = defaults.string(forKey: "homeserverUrl"),
              let token = defaults.string(forKey: "accessToken"),
              !hs.isEmpty, !token.isEmpty else { return nil }
        return Credentials(homeserver: hs, accessToken: token)
    }

    /// Выход из аккаунта [clientName]: его токен больше не должен лежать в App
    /// Group (NSE ходил бы с ним в сервер до 401). Легаси-ключи снимаем, если в
    /// них тот же токен или аккаунтов не осталось — следующий `setupPush`
    /// текущего аккаунта запишет их заново. `client_names` = оставшиеся.
    static func forgetCredentials(clientName: String, remaining: [String], defaults: UserDefaults?) {
        guard let defaults = defaults, !clientName.isEmpty else { return }
        let token = defaults.string(forKey: "accessToken.\(clientName)")
        defaults.removeObject(forKey: "homeserverUrl.\(clientName)")
        defaults.removeObject(forKey: "accessToken.\(clientName)")
        let legacy = defaults.string(forKey: "accessToken")
        if remaining.isEmpty || (token != nil && legacy == token) {
            defaults.removeObject(forKey: "homeserverUrl")
            defaults.removeObject(forKey: "accessToken")
        }
        defaults.set(remaining.filter { $0 != clientName }, forKey: "client_names")
    }

    /// Результат живой сверки с `/notifications`: число снятых баннеров и
    /// трёхзначный статус прочтения входящего `eventId` (LABA-3365).
    struct SweepOutcome: Equatable {
        let removed: Int
        let eventStatus: PrimaryBadgeSnapshot.EventReadStatus
    }

    /// Трёхзначный статус [eventId] по ответу `/notifications`:
    /// найден с `read == true` → `.read`; найден с `read == false` → `.unread`;
    /// битый JSON, отсутствует в списке или пустой id → `.unknown`.
    static func eventReadStatus(from data: Data, eventId: String?) -> PrimaryBadgeSnapshot.EventReadStatus {
        guard let eventId = eventId, !eventId.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["notifications"] as? [[String: Any]] else { return .unknown }
        for item in items {
            if let event = item["event"] as? [String: Any],
               let id = event["event_id"] as? String, id == eventId {
                if let isRead = item["read"] as? Bool {
                    return isRead ? .read : .unread
                }
                return .unknown
            }
        }
        return .unknown
    }

    /// event_id с `read=true` из ответа `/notifications`. Битый JSON → nil
    /// (вызывающий ничего не снимает), а не пустое множество.
    static func readEventIds(from data: Data) -> Set<String>? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["notifications"] as? [[String: Any]] else { return nil }
        var ids = Set<String>()
        for item in items where (item["read"] as? Bool) == true {
            if let event = item["event"] as? [String: Any],
               let id = event["event_id"] as? String, !id.isEmpty {
                ids.insert(id)
            }
        }
        return ids
    }

    /// Минимум, нужный для решения: id запроса + его userInfo.
    struct Delivered {
        let identifier: String
        let userInfo: [AnyHashable: Any]
    }

    /// Какие доставленные баннеры снять: событие прочитано И баннер принадлежит
    /// этому аккаунту. Баннер без client_name (старый pusher) — свой только
    /// при одном аккаунте (тот же фильтр, что clearDeliveredIfAllRead).
    static func identifiersToRemove(
        delivered: [Delivered],
        readEventIds: Set<String>,
        clientName: String?,
        clientCount: Int
    ) -> [String] {
        let me = clientName ?? ""
        return delivered.compactMap { d in
            guard !me.isEmpty, let address = DeliveredBanner.metadata(d.userInfo),
                  readEventIds.contains(address.event) else { return nil }
            if address.owner.isEmpty { return clientCount == 1 ? d.identifier : nil }
            return address.owner == me ? d.identifier : nil
        }
    }

    static func candidateBaseUrls(for canonicalBase: String, defaults: UserDefaults?) -> [String] {
        let trimmed = canonicalBase.hasSuffix("/") ? String(canonicalBase.dropLast()) : canonicalBase
        guard let url = URL(string: trimmed),
              let host = url.host?.lowercased(),
              let map = defaults?.dictionary(forKey: "liza.mirror.map") as? [String: String],
              let mirrorHost = map[host], !mirrorHost.isEmpty else {
            return [trimmed]
        }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.host = mirrorHost
        guard let mirrorBase = comps?.string, mirrorBase != trimmed else {
            return [trimmed]
        }
        let mirrorActive = defaults?.bool(forKey: "liza.mirror.active") ?? false
        return mirrorActive ? [mirrorBase, trimmed] : [trimmed, mirrorBase]
    }

    static func notificationsRequest(_ creds: Credentials, baseUrlOverride: String? = nil) -> URLRequest? {
        let rawBase = baseUrlOverride ?? creds.homeserver
        let base = rawBase.hasSuffix("/") ? String(rawBase.dropLast()) : rawBase
        guard let url = URL(string: "\(base)/_matrix/client/v3/notifications?limit=\(limit)") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        return request
    }

    /// Сам проход. completion(число снятых) вызывается РОВНО один раз и не
    /// позже `timeout` + время getDelivered — даже если сеть висит.
    static func run(
        clientName: String?,
        defaults: UserDefaults?,
        listRequests: @escaping DeliveredBanner.ListRequests = DeliveredBanner.listRequests,
        removeRequests: @escaping ([String]) -> Void = {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
        },
        session: URLSession = .shared,
        completion: @escaping (Int) -> Void
    ) {
        runWithStatus(
            clientName: clientName,
            eventId: nil,
            defaults: defaults,
            listRequests: listRequests,
            removeRequests: removeRequests,
            session: session
        ) { outcome in
            completion(outcome.removed)
        }
    }

    /// Расширенный проход (LABA-3365): одновременно снимает прочитанные баннеры
    /// и возвращает трёхзначный статус прочтения входящего [eventId].
    static func runWithStatus(
        clientName: String?,
        eventId: String?,
        defaults: UserDefaults?,
        listRequests: @escaping DeliveredBanner.ListRequests = DeliveredBanner.listRequests,
        removeRequests: @escaping ([String]) -> Void = {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
        },
        session: URLSession = .shared,
        completion: @escaping (SweepOutcome) -> Void
    ) {
        let names = defaults?.stringArray(forKey: "client_names") ?? []
        let owner = clientName?.isEmpty == false ? clientName : (names.count == 1 ? names.first : nil)
        guard let owner = owner, let creds = credentials(clientName: owner, defaults: defaults) else {
            completion(SweepOutcome(removed: 0, eventStatus: .unknown))
            return
        }
        let candidates = candidateBaseUrls(for: creds.homeserver, defaults: defaults)
        guard !candidates.isEmpty else {
            completion(SweepOutcome(removed: 0, eventStatus: .unknown))
            return
        }
        let once = OutcomeOnce(completion)
        let taskLock = NSLock()
        var activeTask: URLSessionDataTask?
        var knownStatus: PrimaryBadgeSnapshot.EventReadStatus = .unknown
        func tryIndex(_ idx: Int) {
            guard once.pending,
                  idx < candidates.count,
                  let request = notificationsRequest(creds, baseUrlOverride: candidates[idx]) else {
                once.call(SweepOutcome(removed: 0, eventStatus: .unknown))
                return
            }
            let task = session.dataTask(with: request) { data, response, error in
                if error != nil && idx + 1 < candidates.count {
                    tryIndex(idx + 1)
                    return
                }
                guard error == nil,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let data = data,
                      let read = readEventIds(from: data) else {
                    once.call(SweepOutcome(removed: 0, eventStatus: .unknown))
                    return
                }
                let status = eventReadStatus(from: data, eventId: eventId)
                taskLock.lock()
                knownStatus = status
                taskLock.unlock()
                guard !read.isEmpty else {
                    once.call(SweepOutcome(removed: 0, eventStatus: status))
                    return
                }
                listRequests { notes in
                    let currentNames = defaults?.stringArray(forKey: "client_names")
                    guard currentNames == names else {
                        return once.call(SweepOutcome(removed: 0, eventStatus: status))
                    }
                    let ids = identifiersToRemove(
                        delivered: notes.map { Delivered(identifier: $0.identifier,
                                                         userInfo: $0.content.userInfo) },
                        readEventIds: read,
                        clientName: owner,
                        clientCount: names.count
                    )
                    let readIds = Set(ids)
                    let reads = notes.compactMap { note -> [String: String]? in
                        guard readIds.contains(note.identifier),
                              var descriptor = DeliveredBanner.descriptor(note) else { return nil }
                        descriptor["readBy"] = owner
                        return descriptor
                    }
                    guard !reads.isEmpty else {
                        return once.call(SweepOutcome(removed: 0, eventStatus: status))
                    }
                    DeliveredBanner.remove(reads, singleAccount: names.count == 1,
                        scopeIsCurrent: { once.pending && defaults?.stringArray(forKey: "client_names") == names &&
                            credentials(clientName: owner, defaults: defaults) == creds },
                        listRequests: listRequests, removeRequests: removeRequests
                    ) { absent in
                        once.call(SweepOutcome(removed: absent.count, eventStatus: status))
                    }
                }
            }
            taskLock.lock()
            activeTask = task
            taskLock.unlock()
            task.resume()
        }
        tryIndex(0)
        let totalBudget = timeout * TimeInterval(candidates.count) + 0.5
        DispatchQueue.global().asyncAfter(deadline: .now() + totalBudget) {
            taskLock.lock()
            let t = activeTask
            let savedStatus = knownStatus
            taskLock.unlock()
            t?.cancel()
            once.call(SweepOutcome(removed: 0, eventStatus: savedStatus))
        }
    }

    final class OutcomeOnce {
        private let lock = NSLock()
        private var fn: ((SweepOutcome) -> Void)?
        init(_ fn: @escaping (SweepOutcome) -> Void) { self.fn = fn }
        var pending: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fn != nil
        }
        func call(_ value: SweepOutcome) {
            lock.lock()
            let f = fn
            fn = nil
            lock.unlock()
            f?(value)
        }
    }

    final class Once {
        private let lock = NSLock()
        private var fn: ((Int) -> Void)?
        init(_ fn: @escaping (Int) -> Void) { self.fn = fn }
        var pending: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fn != nil
        }
        func call(_ value: Int) {
            lock.lock()
            let f = fn
            fn = nil
            lock.unlock()
            f?(value)
        }
    }
}
