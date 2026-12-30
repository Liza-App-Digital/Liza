import Cocoa
import FlutterMacOS
import UserNotifications

/// App Group приложения, вычисленная из bundle id (зеркало `lizaAppGroup` из
/// iOS `ApnsPushPlugin`). Для расширений (NSE) bundle id несёт лишний последний
/// компонент — отбрасываем. Вычисляем, а не хардкодим: bundle id меняется при
/// смене Apple-аккаунта, рассинхрон с entitlements ломает App Group МОЛЧА.
func lizaAppGroup(for bundle: Bundle = .main) -> String {
    guard let bundleId = bundle.bundleIdentifier else { return "" }
    let isExtension = bundle.bundleURL.pathExtension == "appex"
    let appId = isExtension
        ? bundleId.split(separator: ".").dropLast().joined(separator: ".")
        : bundleId
    return "group.\(appId)"
}

/// Native APNs plugin for macOS — mirrors ApnsPushPlugin.swift from iOS.
/// Provides raw APNs device token (hex) via MethodChannel.
public class MacApnsPushPlugin: NSObject, FlutterPlugin {
    /// Serial queue protecting all mutable static state.
    private static let queue = DispatchQueue(label: "MacApnsPushPlugin")

    private static var channel: FlutterMethodChannel?
    private static var pendingToken: String?
    private static var pendingTokenResult: FlutterResult?
    /// Тап по баннеру до того, как Flutter создал канал (запуск приложения
    /// кликом по уведомлению после Cmd+Q) — зеркало iOS `pendingNotificationTap`.
    private static var pendingNotificationTap: [String: String]?
    static var activeRoomId: String?
    static var activeClientName: String?
    static var activeSingleClient = true

    /// Пуш пришёл в чат, открытый сейчас на экране (зеркало Dart
    /// `pushInActiveRoomFor`): тот же room_id у ДРУГОГО своего аккаунта не глушим;
    /// пуш без client_name (старый pusher) считаем своим только при одном аккаунте.
    static func isActiveRoom(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let room = activeRoomId,
              let pushRoom = userInfo["room_id"] as? String,
              pushRoom == room else { return false }
        if let pushClient = userInfo["client_name"] as? String, !pushClient.isEmpty {
            return pushClient == activeClientName
        }
        return activeSingleClient
    }

    /// Спросить у живого Flutter, не лишний ли этот баннер (событие уже показано
    /// локальным уведомлением ЛИБО уже прочитано — в том числе на другом
    /// устройстве). Состояние держит Dart: у натива нет ни таймлайна, ни
    /// ресиптов, а дублировать их значило бы завести второй источник правды.
    ///
    /// Ответ — имя `NativeBannerGate` из Dart (`apns_push_service.dart`):
    /// `suppress` / `banner` (пуш обогнал sync — баннер рисует натив) / `silent`.
    ///
    /// Fail-open по времени и по ошибке: нет канала / Flutter не ответил →
    /// `.silent`, т.е. не подавлять. Потерянный баннер хуже лишнего (инвариант
    /// LABA-2354). `.banner` на fail-open НЕ даём: неизвестно, обогнал ли пуш sync,
    /// а локальный баннер при этом не закрыт — вышло бы два.
    enum BannerGate: String {
        case suppress, banner, silent
    }

    static func shouldSuppressBanner(
        _ userInfo: [AnyHashable: Any],
        timeout: TimeInterval = 1.5,
        completion: @escaping (BannerGate) -> Void
    ) {
        let ch = queue.sync { channel }
        guard let ch = ch else { return completion(.silent) }
        var payload: [String: Any] = [:]
        for key in ["room_id", "event_id", "client_name", "sender"] {
            if let value = userInfo[key] as? String { payload[key] = value }
        }
        guard payload["room_id"] != nil || payload["event_id"] != nil else {
            return completion(.silent)
        }
        var answered = false
        let answer: (BannerGate) -> Void = { gate in
            guard !answered else { return }
            answered = true
            completion(gate)
        }
        DispatchQueue.main.async {
            ch.invokeMethod("shouldSuppressBanner", arguments: payload) { reply in
                answer((reply as? String).flatMap(BannerGate.init(rawValue:)) ?? .silent)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { answer(.silent) }
    }

    /// Снять опоздавший APNs-баннер конкретного события ПОСЛЕ того, как его
    /// показала система. Нужен, когда Liza не активна: `willPresent` там не
    /// вызывается, помешать показу нельзя — можно только убрать показанное.
    /// Dart решает на приходе пуша (`application(_:didReceiveRemoteNotification:)`
    /// приходит за ~0,3 с), система показывает оригинал позже (после NSE или его
    /// таймаута ~2 с) — поэтому опрашиваем `getDeliveredNotifications` до
    /// [deadline]. Матч строго по `userInfo["event_id"]`: локальные уведомления
    /// плагина несут `payload`, а не `event_id`, свежий баннер той же комнаты
    /// по `room_id` снимать нельзя. Возвращает миллисекунды до снятия либо nil.
    static func retractDelivered(
        eventId: String,
        clientName: String, singleAccount: Bool,
        deadline: TimeInterval = 10,
        interval: TimeInterval = 0.25,
        completion: @escaping (Int?) -> Void
    ) {
        let center = UNUserNotificationCenter.current()
        let started = Date()
        func attempt() {
            center.getDeliveredNotifications { delivered in
                let matchedRequests = NativePushJournal.matchingRequests(delivered.map { $0.request }, eventId: eventId)
                let matchedIds = Set(matchedRequests.filter { request in
                    let owner = request.content.userInfo["client_name"] as? String ?? ""
                    return owner == clientName || (owner.isEmpty && singleAccount)
                }.map { $0.identifier })
                let matched = delivered.filter { matchedIds.contains($0.request.identifier) }
                let ids = matched.map { $0.request.identifier }
                for notification in matched.prefix(NativePushJournal.maxMatchedRequests) {
                    observe(notification, stage: .deliveredObserved)
                }
                if !ids.isEmpty || Date().timeIntervalSince(started) >= deadline {
                    NativePushJournal.shared?.enqueue(.removalRequested,
                        context: NativePushJournal.Context(eventId: eventId),
                        outcome: ids.isEmpty ? .skipped : .accepted, matchedRequestIds: ids)
                }
                if !ids.isEmpty {
                    center.removeDeliveredNotifications(withIdentifiers: ids)
                    completion(Int(Date().timeIntervalSince(started) * 1000))
                    return
                }
                if Date().timeIntervalSince(started) >= deadline {
                    completion(nil)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + interval, execute: attempt)
            }
        }
        attempt()
    }

    /// Есть ли в Центре уведомлений уже показанный системой баннер события.
    /// Разовая проверка (без опроса, в отличие от [retractDelivered]): её зовёт
    /// локальный путь из /sync перед показом своего баннера. Матч строго по
    /// `userInfo["event_id"]` — у локальных уведомлений плагина его нет.
    static func isEventDelivered(
        eventId: String, clientName: String?, singleAccount: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let matched = delivered.filter {
                let info = $0.request.content.userInfo
                guard (info["event_id"] as? String) == eventId else { return false }
                // Баннер другого своего аккаунта в общей комнате — не наш.
                guard let clientName = clientName else { return true }
                let owner = info["client_name"] as? String ?? ""
                return owner == clientName || (owner.isEmpty && singleAccount)
            }
            for notification in matched.prefix(NativePushJournal.maxMatchedRequests) { observe(notification, stage: .deliveredObserved) }
            completion(!matched.isEmpty)
        }
    }

    /// Р3: локальный баннер под идентификатором `identifier` (= apns-collapse-id
    /// события). Опоздавший APNs с тем же collapse-id заменяет его, а не
    /// рисует второй. Уже есть баннер события (по id или по event_id) →
    /// `skipped`. userInfo — те же top-level ключи, что у APNs: тап, снятие по
    /// комнате и retract работают без отдельной ветки.
    static func showBanner(
        identifier: String,
        title: String,
        body: String,
        roomId: String,
        eventId: String,
        clientName: String,
        attachmentPath: String?,
        completion: @escaping (String) -> Void
    ) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            if delivered.contains(where: {
                $0.request.identifier == identifier
                    || ($0.request.content.userInfo["event_id"] as? String) == eventId
            }) {
                return completion("skipped")
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = UNNotificationSound(named: UNNotificationSoundName("liza_ding.aiff"))
            content.threadIdentifier = roomId
            content.userInfo = ["event_id": eventId, "room_id": roomId, "client_name": clientName]
            if let path = attachmentPath,
               let attachment = try? UNNotificationAttachment(
                   identifier: "avatar", url: URL(fileURLWithPath: path), options: nil) {
                content.attachments = [attachment]
            }
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            let diagnostic = NativePushJournal.context(content.userInfo, requestId: request.identifier,
                                                         source: .local, render: .dartLocal)
            NativePushJournal.shared?.enqueue(.localSubmission, context: diagnostic)
            center.add(request) { error in
                completion(error == nil ? "shown" : "failed")
                NativePushJournal.shared?.enqueue(.localResult, context: diagnostic,
                                                outcome: error == nil ? .accepted : .failed)
            }
        }
    }

    /// Факт API presence/decision, не доказательство видимости или звука ОС.
    static func observe(_ notification: UNNotification, stage: NativePushJournal.Stage,
                        outcome: NativePushJournal.Outcome? = nil, presentationOptions: UInt? = nil) {
        let remote = notification.request.trigger is UNPushNotificationTrigger
        let render: NativePushJournal.RenderSource = remote ? .apnsOriginal
            : (notification.request.identifier.hasSuffix(".formatted") ? .nativeFormatted : .dartLocal)
        let context = NativePushJournal.context(notification.request.content.userInfo,
            requestId: notification.request.identifier, source: remote ? .remote : .local, render: render)
        NativePushJournal.shared?.enqueue(stage, context: context, outcome: outcome, presentationOptions: presentationOptions,
                                         observedDate: stage == .deliveredObserved ? notification.date : nil)
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let ch = FlutterMethodChannel(
            name: "com.prodamus.laba.liza/apns",
            binaryMessenger: registrar.messenger
        )
        let instance = MacApnsPushPlugin()
        registrar.addMethodCallDelegate(instance, channel: ch)

        queue.sync {
            channel = ch
            // If token arrived before Flutter was ready
            if let token = pendingToken {
                DispatchQueue.main.async {
                    ch.invokeMethod("onToken", arguments: token)
                }
            }
        }
        observeScreenLock()
        observeSleep()
        observeBadgeBeforeDart()
    }

    /// Число в Dock ДО первой записи Dart (запуск и каждая активация):
    /// `willBecomeActive` приходит раньше `resumed` у Flutter. Это то, что
    /// увидел человек, — датчик `unread_badge` (LABA-3009).
    private static var badgeObserver: NSObjectProtocol?
    private static func observeBadgeBeforeDart() {
        let capture = {
            PrimaryBadgeSnapshot.capturePreShown(Int(NSApp.dockTile.badgeLabel ?? "") ?? 0,
                                                 defaults: UserDefaults(suiteName: lizaAppGroup()))
        }
        capture()
        guard badgeObserver == nil else { return }
        badgeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willBecomeActiveNotification, object: nil, queue: .main
        ) { _ in capture() }
    }

    // MARK: - Диагностика для push-report

    /// Бандл старой Liza (до Apple-миграции). Две установленные копии — два
    /// набора баннеров, два бейджа и две строки в «Уведомлениях» (runbook
    /// `pushesMonitoring.md` Шаг 4: дубли в LaunchServices гасят баннеры).
    static let legacyBundleId = "com.prodamus.laba.liza"

    /// Копии приложения в LaunchServices. Наружу — только числа и КЛАСС пути:
    /// полный путь содержит имя пользователя.
    static func appCopies() -> [String: Any] {
        let ws = NSWorkspace.shared
        let ownId = Bundle.main.bundleIdentifier ?? ""
        let own = ws.urlsForApplications(withBundleIdentifier: ownId)
        let legacy = ownId == legacyBundleId
            ? []
            : ws.urlsForApplications(withBundleIdentifier: legacyBundleId)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: ownId).count
            + (ownId == legacyBundleId
                ? 0
                : NSRunningApplication.runningApplications(withBundleIdentifier: legacyBundleId).count)
        return [
            "copies": own.count,
            "legacyCopies": legacy.count,
            "running": running,
            "location": locationClass(Bundle.main.bundlePath),
        ]
    }

    static func locationClass(_ path: String) -> String {
        if path.contains("/AppTranslocation/") { return "translocated" }
        if path.hasPrefix("/Applications/") { return "applications" }
        if path.hasPrefix("/Volumes/") { return "volumes" }
        if path.contains("/Downloads/") { return "downloads" }
        if path.contains("/Applications/") { return "user_applications" }
        if path.contains("/DerivedData/") || path.contains("/build/") { return "dev_build" }
        return "other"
    }

    /// Запись в журнал пушей Dart (`PushJournal.recordNative`). Время берём
    /// ЗДЕСЬ: событие сна Dart обработает уже после пробуждения. Вызывать
    /// только ПОСЛЕ ответа системе (completionHandler) — журнал не должен
    /// задерживать показ (RL-macos-push-active-one-banner).
    static func journal(stage: String, reason: String? = nil, eventId: String? = nil) {
        var args: [String: Any] = [
            "stage": stage,
            "timeMs": Int(Date().timeIntervalSince1970 * 1000),
        ]
        if let reason = reason { args["reason"] = reason }
        if let eventId = eventId { args["eventId"] = eventId }
        DispatchQueue.main.async {
            queue.sync { channel }?.invokeMethod("onJournal", arguments: args)
        }
    }

    private static var sleepObserved = false

    /// Сон/пробуждение Мака и дисплея. Без этого «APNs пришёл через 40 минут»
    /// неотличимо от «Мак спал 40 минут» (разбор 2026-10-16: iMac засыпал
    /// циклами по ~15 мин, пуши доходили до процесса только после пробуждения).
    private static func observeSleep() {
        queue.sync {
            guard !sleepObserved else { return }
            sleepObserved = true
        }
        // Именно NSWorkspace.notificationCenter — в NotificationCenter.default
        // эти события не приходят.
        let center = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, String, String)] = [
            (NSWorkspace.willSleepNotification, "sleep", "system"),
            (NSWorkspace.didWakeNotification, "wake", "system"),
            (NSWorkspace.screensDidSleepNotification, "sleep", "screens"),
            (NSWorkspace.screensDidWakeNotification, "wake", "screens"),
        ]
        for (name, stage, reason) in pairs {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                journal(stage: stage, reason: reason)
                if stage == "sleep" {
                    queue.sync { channel }?.invokeMethod("onSystemSleep", arguments: reason)
                } else if stage == "wake" {
                    queue.sync { channel }?.invokeMethod("onSystemWake", arguments: reason)
                }
            }
        }
    }

    // MARK: - Блокировка экрана

    /// Заблокирован ли сеанс (lock screen / заставка с паролем). Открытый чат
    /// на залоченном Маке иначе шлёт квитанции «прочитано» (окно видимо, Flutter
    /// даёт лишь `inactive`), а серверная read-grace по такой квитанции глушит
    /// пуш на телефон — сообщение осталось бы без единого сигнала.
    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    private static var screenLockObserved = false

    /// `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` приходят через
    /// DistributedNotificationCenter в момент смены — Dart держит зеркало.
    private static func observeScreenLock() {
        queue.sync {
            guard !screenLockObserved else { return }
            screenLockObserved = true
        }
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil, queue: .main
        ) { _ in
            queue.sync { channel }?.invokeMethod("onScreenLock", arguments: true)
        }
        center.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main
        ) { _ in
            queue.sync { channel }?.invokeMethod("onScreenLock", arguments: false)
        }
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "requestPermission":
            // Ответ системы отдаём целиком, а не только `granted`: без статуса
            // «до», ошибки и активности приложения нельзя отличить «запрет уже
            // был» от «система отказала сама на запросе» (8 Мак-установок с
            // `denied` при включённом допуске, reliability-plan.md §1a).
            let center = UNUserNotificationCenter.current()
            let active = NSApp.isActive
            let hasWindow = NSApp.windows.contains { $0.isVisible }
            center.getNotificationSettings { before in
                center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
                    // Регистрация — как раньше, сразу по ответу; повторное
                    // чтение статуса её не задерживает.
                    if granted {
                        DispatchQueue.main.async { NSApplication.shared.registerForRemoteNotifications() }
                    }
                    center.getNotificationSettings { after in
                        DispatchQueue.main.async {
                            var out: [String: Any] = [
                                "granted": granted,
                                "before": before.authorizationStatus.rawValue,
                                "after": after.authorizationStatus.rawValue,
                                "active": active,
                                "hasWindow": hasWindow,
                            ]
                            if let ns = error as NSError? {
                                out["errorDomain"] = ns.domain
                                out["errorCode"] = ns.code
                            }
                            result(out)
                        }
                    }
                }
            }
        case "getToken":
            MacApnsPushPlugin.queue.sync {
                if let token = MacApnsPushPlugin.pendingToken {
                    result(token)
                } else {
                    NSApplication.shared.registerForRemoteNotifications()
                    MacApnsPushPlugin.pendingTokenResult = result
                    // Timeout after 15 seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                        MacApnsPushPlugin.queue.sync {
                            if let pending = MacApnsPushPlugin.pendingTokenResult {
                                pending(FlutterError(
                                    code: "TIMEOUT",
                                    message: "APNs token not received within timeout",
                                    details: nil
                                ))
                                MacApnsPushPlugin.pendingTokenResult = nil
                            }
                        }
                    }
                }
            }
        case "getInitialNotificationTap":
            // Клик по баннеру при незапущенной Лизе: система запускает
            // приложение и отдаёт `didReceive` до того, как Dart поставил
            // слушателей — тап ждёт здесь, как на iOS.
            MacApnsPushPlugin.queue.sync {
                let tap = MacApnsPushPlugin.pendingNotificationTap
                MacApnsPushPlugin.pendingNotificationTap = nil
                result(tap)
            }
        case "saveCredentials":
            // macOS теперь имеет NSE (общий файл с iOS) — он читает эти ключи из
            // App Group для загрузки аватара, поэтому реально пишем (раньше был
            // no-op с устаревшим комментарием «No NSE on macOS»).
            let credArgs = call.arguments as? [String: String]
            let credDefaults = UserDefaults(suiteName: lizaAppGroup())
            // Р2: токен по client_name — NSE/фоновая чистка ходят в /notifications
            // от имени аккаунта-адресата пуша, а не «текущего».
            if let cn = credArgs?["clientName"], !cn.isEmpty {
                credDefaults?.set(credArgs?["homeserverUrl"], forKey: "homeserverUrl.\(cn)")
                credDefaults?.set(credArgs?["accessToken"], forKey: "accessToken.\(cn)")
            }
            if credArgs?["legacy"] != "false" {
                credDefaults?.set(credArgs?["homeserverUrl"], forKey: "homeserverUrl")
                credDefaults?.set(credArgs?["accessToken"], forKey: "accessToken")
            }
            result(true)
        case "saveMirrorRouting":
            let args = call.arguments as? [String: Any]
            let defaults = UserDefaults(suiteName: lizaAppGroup())
            defaults?.set((args?["active"] as? Bool) ?? false, forKey: "liza.mirror.active")
            if let map = args?["mirrorMap"] as? [String: String] {
                defaults?.set(map, forKey: "liza.mirror.map")
            }
            result(true)
        case "setActiveRoom":
            // Открытый на экране чат (Dart шлёт null при уходе с чата или в фон).
            // Живёт только в памяти процесса: в App Group значение пережило бы
            // kill и глушило бы уведомления уже закрытого чата.
            let args = call.arguments as? [String: Any]
            MacApnsPushPlugin.activeRoomId = args?["roomId"] as? String
            MacApnsPushPlugin.activeClientName = args?["clientName"] as? String
            MacApnsPushPlugin.activeSingleClient = args?["singleClient"] as? Bool ?? true
            result(true)
        case "badgeDiagnostics":
            result(PrimaryBadgeSnapshot.diagnostics(defaults: UserDefaults(suiteName: lizaAppGroup())))
        case "saveBadgeCount":
            // Клиент-авторитетное число видимых непрочитанных → App Group, откуда
            // его читают NSE (закрытое приложение) и AppDelegate.willPresent
            // (foreground-banner) вместо сырого серверного counts.unread.
            result(PrimaryBadgeSnapshot.save(call.arguments as? [String: Any],
                                             defaults: UserDefaults(suiteName: lizaAppGroup())))
        case "saveClientNames":
            let args = call.arguments as? [String: Any]
            PrimaryBadgeSnapshot.setClients(args?["names"] as? [String] ?? [],
                                            defaults: UserDefaults(suiteName: lizaAppGroup()))
            result(true)
        case "refreshDockBadge":
            // K-A: при активном (frontmost) окне macOS Dock не всегда
            // перерисовывает бейдж сразу после присвоения dockTile.badgeLabel
            // (его ставит flutter_new_badger). Форсим перерисовку иконки —
            // иначе клиент насчитал N, badgeLabel="N", а в доке визуально пусто
            // до переключения приложения. Диагностика 2026-08-31.
            DispatchQueue.main.async {
                NSApplication.shared.dockTile.display()
                result(true)
            }
        case "clearingDone":
            // Парная к iOS: там ответ отпускает фоновое окно clearing-пуша. macOS
            // не будит приложение ради тихого пуша — держать нечего.
            result(true)
        case "listDeliveredBanners":
            DeliveredBanner.list { rows in DispatchQueue.main.async { result(rows) } }
        case "removeReadBanners":
            guard let args = call.arguments as? [String: Any],
                  let reads = args["reads"] as? [[String: String]],
                  let single = args["singleAccount"] as? Bool else { return result(nil) }
            DeliveredBanner.remove(reads, singleAccount: single) { absent in
                DispatchQueue.main.async { result(absent) }
            }
        case "isEventDelivered":
            let args = call.arguments as? [String: Any]
            guard let eventId = args?["eventId"] as? String, !eventId.isEmpty else {
                return result(false)
            }
            MacApnsPushPlugin.isEventDelivered(
                eventId: eventId,
                clientName: args?["clientName"] as? String,
                singleAccount: args?["singleAccount"] as? Bool ?? true
            ) { found in
                DispatchQueue.main.async { result(found) }
            }
        case "isAppActive":
            result(NSApp.isActive)
        case "showBanner":
            let args = call.arguments as? [String: Any]
            guard let identifier = args?["identifier"] as? String, !identifier.isEmpty,
                  let eventId = args?["eventId"] as? String, !eventId.isEmpty,
                  let roomId = args?["roomId"] as? String, !roomId.isEmpty else {
                return result("failed")
            }
            MacApnsPushPlugin.showBanner(
                identifier: identifier,
                title: args?["title"] as? String ?? "",
                body: args?["body"] as? String ?? "",
                roomId: roomId,
                eventId: eventId,
                clientName: args?["clientName"] as? String ?? "",
                attachmentPath: args?["attachmentPath"] as? String
            ) { outcome in
                DispatchQueue.main.async { result(outcome) }
            }
        case "retractDelivered":
            let args = call.arguments as? [String: Any]
            guard let eventId = args?["eventId"] as? String, !eventId.isEmpty,
                  let clientName = args?["clientName"] as? String, !clientName.isEmpty,
                  let single = args?["singleAccount"] as? Bool else {
                return result(nil)
            }
            MacApnsPushPlugin.retractDelivered(eventId: eventId, clientName: clientName, singleAccount: single) { ms in
                DispatchQueue.main.async { result(ms) }
            }
        case "getAppCopies":
            result(MacApnsPushPlugin.appCopies())
        case "getScreenLocked":
            result(MacApnsPushPlugin.isScreenLocked())
        case "recordLocalDiagnostic":
            guard let args = call.arguments as? [String: Any],
                  let requestId = args["requestId"] as? String,
                  let stage = (args["stage"] as? String).flatMap(NativePushJournal.Stage.init(rawValue:)),
                  stage == .localSubmission || stage == .localResult else { return result(false) }
            var context = NativePushJournal.context([
                "event_id": args["eventId"] as? String ?? "",
                "client_name": args["clientName"] as? String ?? ""
            ], requestId: requestId, source: .local, render: .dartLocal)
            context.media = (args["media"] as? String).flatMap(NativePushJournal.Media.init(rawValue:)) ?? .unknown
            context.voice = args["voice"] as? Bool
            let outcome = (args["outcome"] as? String).flatMap(NativePushJournal.Outcome.init(rawValue:))
            result(NativePushJournal.shared?.enqueue(stage, context: context, outcome: outcome) ?? false)
        case "readDiagnosticJournal":
            DispatchQueue.global(qos: .utility).async {
                let entries = NativePushJournal.shared?.read()
                DispatchQueue.main.async { result(entries) }
            }
        case "openNotificationSettings":
            let specific = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
            let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!
            result(NSWorkspace.shared.open(specific) || NSWorkspace.shared.open(fallback))
        case "getNotificationSettings":
            // Единственный способ отличить «ОС подавила рендер» от «мы не
            // записали». Read-back бейджа на macOS ТАВТОЛОГИЧЕН: в
            // flutter_new_badger `setBadge` пишет dockTile.badgeLabel и всегда
            // возвращает успех (PERMISSION_DENIED там невозможен), а `getBadge`
            // читает ТУ ЖЕ in-process переменную — совпадение гарантировано
            // архитектурно, даже когда система бейдж не рисует. Поэтому
            // спрашиваем САМУ ОС (диагностика 2026-09-09).
            UNUserNotificationCenter.current().getNotificationSettings { s in
                var settings: [String: Any] = [
                    "authorization": s.authorizationStatus.rawValue,
                    "alert": s.alertSetting.rawValue,
                    "badge": s.badgeSetting.rawValue,
                    "sound": s.soundSetting.rawValue,
                    "alertStyle": s.alertStyle.rawValue,
                    "notificationCenter": s.notificationCenterSetting.rawValue,
                    "lockScreen": s.lockScreenSetting.rawValue,
                    "timeSensitive": -1, "scheduledDelivery": -1,
                ]
                if #available(iOS 15.0, macOS 12.0, *) {
                    settings["timeSensitive"] = s.timeSensitiveSetting.rawValue
                    settings["scheduledDelivery"] = s.scheduledDeliverySetting.rawValue
                }
                DispatchQueue.main.async { result(settings) }
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Called from AppDelegate

    public static func didRegisterForRemoteNotifications(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        NativePushJournal.shared?.enqueueToken(token)

        queue.sync {
            pendingToken = token
            DispatchQueue.main.async {
                channel?.invokeMethod("onToken", arguments: token)
            }
            if let pending = pendingTokenResult {
                pending(token)
                pendingTokenResult = nil
            }
        }
    }

    public static func didFailToRegisterForRemoteNotifications(error: Error) {
        NativePushJournal.shared?.enqueue(.token, reason: .registration_failed)
        queue.sync {
            if let pending = pendingTokenResult {
                pending(FlutterError(
                    code: "REGISTRATION_FAILED",
                    message: error.localizedDescription,
                    details: nil
                ))
                pendingTokenResult = nil
            }
        }
    }

    public static func didReceiveRemoteNotification(userInfo: [String: Any]) {
        NativePushJournal.shared?.enqueue(.received, context: NativePushJournal.context(userInfo))
        DispatchQueue.main.async {
            queue.sync {
                channel?.invokeMethod("onMessage", arguments: userInfo)
            }
        }
    }

    /// Тап по уведомлению (зеркало iOS `ApnsPushPlugin.didReceiveNotificationTap`).
    /// Работает и для баннеров, нарисованных нативно из APNs, и для локальных:
    /// делегатом центра уведомлений остаётся AppDelegate, поэтому обработчик
    /// плагина flutter_local_notifications на macOS не вызывается вовсе.
    public static func didReceiveNotificationTap(userInfo: [AnyHashable: Any]) {
        var payload: [String: String] = [
            "room_id": userInfo["room_id"] as? String ?? "",
            "event_id": userInfo["event_id"] as? String ?? "",
            "client_name": userInfo["client_name"] as? String ?? "",
        ]
        // Локальное уведомление (Dart через flutter_local_notifications) несёт
        // не top-level ключи APNs, а строку `LizaPushPayload` вида
        // `clientName|roomId|eventId` в userInfo["payload"].
        if payload["room_id"]!.isEmpty,
           let raw = userInfo["payload"] as? String {
            let parts = raw.components(separatedBy: "|")
            if parts.count == 3 {
                payload["client_name"] = parts[0] == "null" ? "" : parts[0]
                payload["room_id"] = parts[1]
                payload["event_id"] = parts[2] == "null" ? "" : parts[2]
            }
        }
        guard !payload["room_id"]!.isEmpty else { return }
        DispatchQueue.main.async {
            queue.sync {
                if let ch = channel {
                    ch.invokeMethod("onNotificationTap", arguments: payload)
                } else {
                    // Flutter ещё не зарегистрировал плагин — отдадим через
                    // getInitialNotificationTap.
                    pendingNotificationTap = payload
                }
            }
        }
    }
}
