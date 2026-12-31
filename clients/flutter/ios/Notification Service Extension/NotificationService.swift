//
//  NotificationService.swift
//  Notification Extension
//
//  Created by Christian Pauly on 26.08.25.
//

import UserNotifications
import Intents
import os

class NotificationService: UNNotificationServiceExtension {

    var contentHandler: ((UNNotificationContent) -> Void)?
    var bestAttemptContent: UNMutableNotificationContent?
    private var diagnosticContext: NativePushJournal.Context?
    var diagnosticJournal: NativePushJournal? = NativePushJournal.shared
    /// Для host-тестов: вне бандла UNUserNotificationCenter.current() падает.
    var readBannerSweep: (String?, UserDefaults?, @escaping (Int) -> Void) -> Void = {
        ReadBannerSweep.run(clientName: $0, defaults: $1, completion: $2)
    } {
        didSet { _legacySweepOverridden = true }
    }
    private var _legacySweepOverridden = false
    /// Расширенный sweep с трёхзначным статусом события (LABA-3365).
    var readBannerSweepWithStatus: ((String?, String?, UserDefaults?, @escaping (ReadBannerSweep.SweepOutcome) -> Void) -> Void)?
    /// Координированный файл состояния бейджа (переопределяется в host-тестах).
    var badgeStateFile: URL?
    /// Defaults контейнера App Group (переопределяется в host-тестах).
    var badgeDefaultsOverride: UserDefaults?
    /// Для host-тестов: macOS не меняет title по интенту, проверяем сам интент.
    var renderIntent: (UNNotificationContent, INSendMessageIntent) throws -> UNNotificationContent = {
        try $0.updating(from: $1)
    }

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let journal = diagnosticJournal
        let receivedContext = NativePushJournal.context(request.content.userInfo, requestId: request.identifier)
        var outputContext = receivedContext
        diagnosticContext = receivedContext
        journal?.enqueue(.nseReceived, context: receivedContext)
        // Обёртка наблюдает прежние вызовы, не меняет payload/число callback.
        let originalHandler = contentHandler
        let contentHandler: (UNNotificationContent) -> Void = { content in
            originalHandler(content)
            var completed = outputContext
            if content.title.isEmpty && content.body.isEmpty { completed.recipe = .empty }
            journal?.enqueue(.nseCompleted, context: completed)
        }
        self.contentHandler = contentHandler
        bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent)

        // Этап 3 (alert-clearing v2): Sygnal шлёт видимый пуш с запасным
        // текстом «Новые сообщения прочитаны» только pusher'ам с liza_clear_v=2
        // (сборка с filtering entitlement). Снимаем прочитанное и отдаём пустое
        // содержимое — с entitlement iOS такой пуш подавит; без него человек
        // увидит запасной текст, а не пустой баннер.
        if (request.content.userInfo["liza_clear"] as? Int) == 2 {
            isClearing = true
            let defaults = UserDefaults(suiteName: appGroup())
            let clientName = request.content.userInfo["client_name"] as? String
            readBannerSweep(clientName, defaults) { [weak self] removed in
                journal?.enqueue(.nseSuppressed, value: removed, context: receivedContext)
                self?.finishClearing()
            }
            return
        }

        if let bestAttemptContent = bestAttemptContent {
            os_log("[LizaPushHelper] New message received")

            guard let roomId = bestAttemptContent.userInfo["room_id"] as? String,
                  let eventId = bestAttemptContent.userInfo["event_id"] as? String else {
                os_log("[LizaPushHelper] Room ID or Event ID is missing!")
                journal?.enqueue(.nseError, context: receivedContext)
                let emptyContent = UNMutableNotificationContent()
                contentHandler(emptyContent)
                return
            }
            bestAttemptContent.threadIdentifier = roomId

            // Extract sender, room name, and content from the push payload.
            // Sygnal puts these into userInfo fields and/or aps.alert.loc-args.
            let senderName = bestAttemptContent.userInfo["sender_display_name"] as? String
            let roomName = bestAttemptContent.userInfo["room_name"] as? String
            let eventType = bestAttemptContent.userInfo["type"] as? String
            let senderId = bestAttemptContent.userInfo["sender"] as? String

            // Try to get message content from the nested "content" dict.
            // LABA-2238: у медиа сервер шлёт `body` ТОЛЬКО если это реальная
            // подпись; для медиа-фолбэка (body == имя файла) body отсутствует, а
            // тип берём из `msgtype` (+ `voice`-флаг).
            var messageBody: String? = nil
            var msgtype: String? = nil
            var isVoice = false
            if let contentDict = bestAttemptContent.userInfo["content"] as? [String: Any] {
                messageBody = contentDict["body"] as? String
                msgtype = contentDict["msgtype"] as? String
                isVoice = (contentDict["voice"] as? Bool) ?? false
            }
            // If content is a JSON string, try parsing it
            if msgtype == nil, let contentString = bestAttemptContent.userInfo["content"] as? String,
               let contentData = contentString.data(using: .utf8),
               let contentDict = try? JSONSerialization.jsonObject(with: contentData) as? [String: Any] {
                messageBody = contentDict["body"] as? String
                msgtype = contentDict["msgtype"] as? String
                isVoice = (contentDict["voice"] as? Bool) ?? false
            }

            // Determine if this is an encrypted message
            let isEncrypted = eventType == "m.room.encrypted"

            // LABA-2238: медиа без подписи → строка-по-типу вместо имени файла.
            if !isEncrypted, messageBody == nil,
               let label = Self.mediaTypeLabel(msgtype, isVoice: isVoice) {
                messageBody = label
            }

            let fallbackBody = String(
                localized: "New message - open app to read",
                comment: "Default notification body"
            )

            // Determine if this is a group chat (has room_name → group, otherwise DM).
            // Чат назван именем автора → вид личного, иначе имя стояло бы дважды.
            let isGroupChat = roomName != nil && !roomName!.isEmpty && roomName != senderName

            // Build title and body
            if let sender = senderName {
                if isGroupChat {
                    // Group chat: title = room name
                    bestAttemptContent.title = roomName!
                    if let body = messageBody, !isEncrypted {
                        bestAttemptContent.body = "\(sender): \(body)"
                    } else {
                        bestAttemptContent.body = String(
                            localized: "\(sender) sent a message",
                            comment: "Encrypted message notification body. Variable is the sender name."
                        )
                    }
                } else {
                    // Direct chat: title = sender name
                    bestAttemptContent.title = sender
                    if let body = messageBody, !isEncrypted {
                        bestAttemptContent.body = body
                    } else {
                        bestAttemptContent.body = String(
                            localized: "\(sender) sent a message",
                            comment: "Encrypted message notification body. Variable is the sender name."
                        )
                    }
                }
            } else {
                // Fallback: no sender info available
                bestAttemptContent.title = roomName ?? fallbackBody
                bestAttemptContent.body = fallbackBody
            }

            outputContext = NativePushJournal.context(request.content.userInfo, requestId: request.identifier,
                                                       render: .nseFormatted)
            diagnosticContext = outputContext
            // Set sound and interruption level.
            // UNNotificationSound(named:) looks for the file in the app/extension bundle.
            bestAttemptContent.sound = UNNotificationSound(named: UNNotificationSoundName("liza_ding.aiff"))
            if #available(iOSApplicationExtension 15.0, macOSApplicationExtension 12.0, *) {
                bestAttemptContent.interruptionLevel = .timeSensitive
            }

            let group = appGroup()
            let badgeDefaults = badgeDefaultsOverride ?? UserDefaults(suiteName: group)
            let stateFile = badgeStateFile ?? PrimaryBadgeSnapshot.defaultStateFile(appGroup: group)
            let clientName = bestAttemptContent.userInfo["client_name"] as? String
            let counts = bestAttemptContent.userInfo["counts"]

            // LABA-3365: вычисление бейджа перенесено в единый однократный
            // финализатор ПОСЛЕ ReadBannerSweep, чтобы уже прочитанное на другом
            // устройстве событие не прибавляло единицу и не мутировало журнал.
            clearingLock.lock()
            self.resolvedEventReadStatus = .unknown
            self.pendingAlertMeta = AlertMeta(
                owner: clientName,
                roomId: roomId,
                eventId: eventId,
                counts: counts,
                defaults: badgeDefaults,
                stateFile: stateFile,
                senderName: senderName,
                senderId: senderId,
                groupRoom: isGroupChat ? (id: roomId, name: roomName!) : nil
            )
            clearingLock.unlock()

            // Р2 L1: параллельно с аватаром снимаем баннеры событий, прочитанных
            // на другом устройстве. contentHandler — только после обоих: иначе
            // iOS может заморозить расширение до removeDelivered. Таймаут 3 с,
            // ошибка → ничего не снимаем.
            let pending = DispatchGroup()
            var readStatus: PrimaryBadgeSnapshot.EventReadStatus = .unknown
            pending.enter()
            if let sweepWithStatus = readBannerSweepWithStatus {
                sweepWithStatus(clientName, eventId, badgeDefaults) { [weak self] outcome in
                    readStatus = outcome.eventStatus
                    if let self = self {
                        self.clearingLock.lock()
                        self.resolvedEventReadStatus = outcome.eventStatus
                        self.clearingLock.unlock()
                    }
                    if outcome.removed > 0 {
                        journal?.enqueue(.nseSwept, value: outcome.removed, context: receivedContext)
                    }
                    pending.leave()
                }
            } else if _legacySweepOverridden {
                readBannerSweep(clientName, badgeDefaults) { removed in
                    if removed > 0 {
                        journal?.enqueue(.nseSwept, value: removed, context: receivedContext)
                    }
                    pending.leave()
                }
            } else {
                ReadBannerSweep.runWithStatus(
                    clientName: clientName,
                    eventId: eventId,
                    defaults: badgeDefaults
                ) { [weak self] outcome in
                    readStatus = outcome.eventStatus
                    if let self = self {
                        self.clearingLock.lock()
                        self.resolvedEventReadStatus = outcome.eventStatus
                        self.clearingLock.unlock()
                    }
                    if outcome.removed > 0 {
                        journal?.enqueue(.nseSwept, value: outcome.removed, context: receivedContext)
                    }
                    pending.leave()
                }
            }
            var avatarUrl: URL?
            pending.enter()
            if let customAvatar = avatarFetcherOverride {
                customAvatar(senderId, clientName) { url in
                    avatarUrl = url
                    pending.leave()
                }
            } else {
                fetchAvatar(
                    senderId: senderId,
                    clientName: clientName
                ) { url in
                    avatarUrl = url
                    pending.leave()
                }
            }

            pending.notify(queue: .global()) { [weak self] in
                self?.finishAlert(eventReadStatus: readStatus, avatarUrl: avatarUrl, expiring: false)
            }
        }
    }

    /// Подмена в host-тестах для проверки сценария `sweep(.read) -> зависший avatar -> expire`.
    var avatarFetcherOverride: ((String?, String?, @escaping (URL?) -> Void) -> Void)?

    /// Проверенный статус прочтения события из ReadBannerSweep: хранится под
    /// `clearingLock`, чтобы `serviceExtensionTimeWillExpire` не терял уже
    /// полученный `.read`, пока продолжается загрузка аватара (LABA-3365).
    private var resolvedEventReadStatus: PrimaryBadgeSnapshot.EventReadStatus = .unknown

    private struct AlertMeta {
        let owner: String?
        let roomId: String
        let eventId: String
        let counts: Any?
        let defaults: UserDefaults?
        let stateFile: URL?
        let senderName: String?
        let senderId: String?
        let groupRoom: (id: String, name: String)?
    }

    private var pendingAlertMeta: AlertMeta?

    /// Единый однократный финализатор alert-пуша (общий для `pending.notify` и
    /// `serviceExtensionTimeWillExpire`). Гарантирует ровно один вызов
    /// `PrimaryBadgeSnapshot.forAlert` и ровно один вызов `contentHandler`.
    private func finishAlert(
        eventReadStatus: PrimaryBadgeSnapshot.EventReadStatus,
        avatarUrl: URL?,
        expiring: Bool
    ) {
        clearingLock.lock()
        let handler = contentHandler
        let content = bestAttemptContent
        let meta = pendingAlertMeta
        let effectiveReadStatus = eventReadStatus != .unknown ? eventReadStatus : resolvedEventReadStatus
        contentHandler = nil
        pendingAlertMeta = nil
        clearingLock.unlock()

        guard let handler = handler, let bestAttemptContent = content else { return }

        if let meta = meta {
            bestAttemptContent.badge = PrimaryBadgeSnapshot.forAlert(
                owner: meta.owner,
                roomId: meta.roomId,
                eventId: meta.eventId,
                counts: meta.counts,
                defaults: meta.defaults,
                eventReadStatus: effectiveReadStatus,
                stateFile: meta.stateFile,
                lockTimeout: expiring ? 0.05 : PrimaryBadgeSnapshot.lockTimeout
            )
            if !expiring {
                if #available(iOSApplicationExtension 15.0, macOSApplicationExtension 12.0, *) {
                    let finalContent = self.applyCommunicationNotification(
                        content: bestAttemptContent,
                        senderName: meta.senderName,
                        senderId: meta.senderId,
                        groupRoom: meta.groupRoom,
                        avatarUrl: avatarUrl
                    )
                    handler(finalContent)
                    return
                } else if let url = avatarUrl {
                    do {
                        let attachment = try UNNotificationAttachment(
                            identifier: "avatar",
                            url: url,
                            options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false]
                        )
                        bestAttemptContent.attachments = [attachment]
                    } catch {
                        os_log("[LizaPushHelper] Failed to create avatar attachment: %{public}@", error.localizedDescription)
                    }
                }
            }
        }
        handler(bestAttemptContent)
    }

    /// LABA-2238: локализованная строка-по-типу для медиа-сообщения без подписи.
    /// Сервер (Sygnal) НЕ шлёт `body`, если это имя файла — иначе в баннере
    /// светился бы `recording…ogg` вместо «🎤 Голосовое сообщение».
    static func mediaTypeLabel(_ msgtype: String?, isVoice: Bool) -> String? {
        switch msgtype {
        case "m.image":
            return String(localized: "🖼 Фото", comment: "Push banner: image message")
        case "m.video":
            return String(localized: "🎬 Видео", comment: "Push banner: video message")
        case "m.file":
            return String(localized: "📎 Файл", comment: "Push banner: file message")
        case "m.sticker":
            return String(localized: "Стикер", comment: "Push banner: sticker message")
        case "m.audio":
            return isVoice
                ? String(localized: "🎤 Голосовое сообщение", comment: "Push banner: voice message")
                : String(localized: "🎤 Аудио", comment: "Push banner: audio message")
        default:
            return nil
        }
    }

    private var isClearing = false
    private let clearingLock = NSLock()

    /// Ровно один ответ на пуш снятия: из обработчика чистки или по истечении
    /// времени — кто первый.
    private func finishClearing() {
        clearingLock.lock()
        let handler = contentHandler
        contentHandler = nil
        clearingLock.unlock()
        handler?(UNMutableNotificationContent())
    }

    override func serviceExtensionTimeWillExpire() {
        diagnosticJournal?.enqueue(.nseExpired, context: diagnosticContext)
        if isClearing {
            finishClearing()
            return
        }
        // Используем уже полученный статус прочтения (если sweep успел до
        // истечения времени во время загрузки аватара) и короткий лимит lock.
        clearingLock.lock()
        let status = resolvedEventReadStatus
        clearingLock.unlock()
        finishAlert(eventReadStatus: status, avatarUrl: nil, expiring: true)
    }

    // MARK: - Communication Notification (iOS 15+)

    /// Wraps the notification content with INSendMessageIntent so the avatar
    /// appears on the LEFT side (like Liza), not just as a right-side attachment.
    ///
    /// ⚠️ iOS рисует заголовок такого уведомления из `INPerson.displayName`
    /// отправителя, а не из `content.title`. Поэтому в группе «отправитель» —
    /// сам чат (имя и id комнаты) с фото автора; автор назван в body (LABA-3272).
    /// id комнаты, а не автора: иначе iOS запомнит человека под именем чата.
    @available(iOSApplicationExtension 15.0, macOSApplicationExtension 12.0, *)
    private func applyCommunicationNotification(
        content: UNMutableNotificationContent,
        senderName: String?,
        senderId: String?,
        groupRoom: (id: String, name: String)?,
        avatarUrl: URL?
    ) -> UNNotificationContent {
        let personId = groupRoom?.id ?? senderId
        let senderHandle = INPersonHandle(
            value: personId ?? "unknown",
            type: .unknown
        )

        // Load avatar image for the person
        var avatarImage: INImage? = nil
        if let url = avatarUrl, let data = try? Data(contentsOf: url) {
            avatarImage = INImage(imageData: data)
        }

        let sender = INPerson(
            personHandle: senderHandle,
            nameComponents: nil,
            displayName: groupRoom?.name ?? senderName ?? "Unknown",
            image: avatarImage,
            contactIdentifier: nil,
            customIdentifier: personId
        )

        let intent = INSendMessageIntent(
            recipients: nil,
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: nil,
            conversationIdentifier: content.threadIdentifier,
            serviceName: nil,
            sender: sender,
            attachments: nil
        )

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate { error in
            if let error = error {
                os_log("[LizaPushHelper] INInteraction donate failed: %{public}@", error.localizedDescription)
            }
        }

        do {
            let updatedContent = try renderIntent(content, intent)
            // content.updating(from:) returns a new UNNotificationContent that may
            // discard the custom sound we set earlier. Re-apply sound and
            // interruptionLevel on the mutable copy so the notification plays audio.
            if let mutable = updatedContent.mutableCopy() as? UNMutableNotificationContent {
                mutable.sound = content.sound ?? UNNotificationSound(named: UNNotificationSoundName("liza_ding.aiff"))
                if #available(iOSApplicationExtension 15.0, macOSApplicationExtension 12.0, *) {
                    mutable.interruptionLevel = content.interruptionLevel
                }
                return mutable
            }
            return updatedContent
        } catch {
            os_log("[LizaPushHelper] Failed to apply communication notification: %{public}@", error.localizedDescription)
            return content
        }
    }

    // MARK: - Avatar fetching

    /// App Group, вычисленная из bundle id расширения.
    ///
    /// Дублирует lizaAppGroup() из ApnsPushPlugin.swift намеренно: тот файл
    /// не входит в таргет расширения, а тащить общий файл в два таргета ради
    /// четырёх строк — избыточно. При правке синхронизировать оба места.
    private func appGroup() -> String {
        guard let bundleId = Bundle.main.bundleIdentifier else { return "" }
        let appId = bundleId.split(separator: ".").dropLast().joined(separator: ".")
        return "group.\(appId)"
    }

    /// Downloads the sender's avatar from the Matrix homeserver via the shared
    /// App Group credentials. Two HTTP requests: profile lookup + thumbnail download.
    /// Returns a local file URL for the avatar image, or nil on failure.
    private func fetchAvatar(senderId: String?, clientName: String?, completion: @escaping (URL?) -> Void) {
        // Токен аккаунта-адресата пуша (`accessToken.<client_name>`), как у
        // ReadBannerSweep; легаси-ключ — только при одном аккаунте.
        let defaults = UserDefaults(suiteName: appGroup())
        guard let creds = ReadBannerSweep.credentials(
                clientName: clientName,
                defaults: defaults
              ),
              let sender = senderId,
              !sender.isEmpty else {
            completion(nil)
            return
        }
        let candidates = ReadBannerSweep.candidateBaseUrls(for: creds.homeserver, defaults: defaults)
        let accessToken = creds.accessToken
        let encodedSender = sender.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sender

        func downloadThumb(base: String, mxcUrl: String) {
            let mxcParts = String(mxcUrl.dropFirst(6)) // remove "mxc://"
            let parts = mxcParts.split(separator: "/", maxSplits: 1)
            guard parts.count == 2 else {
                completion(nil)
                return
            }
            let server = String(parts[0])
            let mediaId = String(parts[1])

            guard let thumbnailUrl = URL(string: "\(base)/_matrix/client/v1/media/thumbnail/\(server)/\(mediaId)?width=64&height=64&method=crop") else {
                completion(nil)
                return
            }

            var thumbRequest = URLRequest(url: thumbnailUrl)
            thumbRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            thumbRequest.timeoutInterval = 3

            URLSession.shared.dataTask(with: thumbRequest) { imgData, _, error in
                guard let imgData = imgData, error == nil, !imgData.isEmpty else {
                    os_log("[LizaPushHelper] Avatar thumbnail download failed")
                    completion(nil)
                    return
                }

                let tmpUrl = FileManager.default.temporaryDirectory
                    .appendingPathComponent("avatar_\(mediaId).jpg")
                do {
                    try imgData.write(to: tmpUrl)
                    completion(tmpUrl)
                } catch {
                    os_log("[LizaPushHelper] Failed to write avatar to temp file: %{public}@", error.localizedDescription)
                    completion(nil)
                }
            }.resume()
        }

        // Step 1: GET /_matrix/client/v3/profile/{userId}/avatar_url (с fallback на зеркало)
        func tryProfile(_ idx: Int) {
            guard idx < candidates.count,
                  let profileUrl = URL(string: "\(candidates[idx])/_matrix/client/v3/profile/\(encodedSender)/avatar_url") else {
                completion(nil)
                return
            }
            var profileRequest = URLRequest(url: profileUrl)
            profileRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            profileRequest.timeoutInterval = 3

            URLSession.shared.dataTask(with: profileRequest) { data, _, error in
                if error != nil && idx + 1 < candidates.count {
                    tryProfile(idx + 1)
                    return
                }
                guard let data = data, error == nil,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let mxcUrl = json["avatar_url"] as? String,
                      mxcUrl.hasPrefix("mxc://") else {
                    os_log("[LizaPushHelper] Avatar profile lookup failed or no avatar")
                    completion(nil)
                    return
                }
                downloadThumb(base: candidates[idx], mxcUrl: mxcUrl)
            }.resume()
        }
        tryProfile(0)
    }
}
