// Расширение «Поделиться» для iOS (Liza Share).
//
// Работает без стандартного SLComposeServiceViewController («Опубликовать»):
// собирает любые переданные вложения (фото, видео, аудио, документы, архивы,
// текст и ссылки) в изолированную папку App Group и сразу открывает Лизу на
// экране выбора чата-получателя.
//
// If you get no such module 'receive_sharing_intent' error, go to Build Phases
// of your Runner target and move `Embed Foundation Extension` above `Thin Binary`.

import AVFoundation
import UniformTypeIdentifiers
import UIKit
import receive_sharing_intent

final class ShareViewController: UIViewController {
    private static let maxAttachments = 30
    private static let staleBatchTTL: TimeInterval = 24 * 60 * 60
    private static let incomingRootFolder = "SharedIncoming"

    private var hostAppBundleIdentifier = ""
    private var appGroupId = ""
    private var preparedMedia: [SharedMediaFile] = []
    private var hasStartedProcessing = false
    private var isCancelled = false

    private let cardView = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let selectChatButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)

    private var isRussianLocale: Bool {
        (Locale.preferredLanguages.first ?? "").lowercased().hasPrefix("ru")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loadIds()
        configureUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStartedProcessing else { return }
        hasStartedProcessing = true
        processAttachments()
    }

    // MARK: - Minimal loading / fallback UI (никогда не показывает «Опубликовать»)

    private func configureUI() {
        view.backgroundColor = UIColor.black.withAlphaComponent(0.28)

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.backgroundColor = .secondarySystemBackground
        cardView.layer.cornerRadius = 18
        cardView.layer.masksToBounds = true
        view.addSubview(cardView)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        titleLabel.text = isRussianLocale ? "Открываем Лизу…" : "Opening Liza…"

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 2
        subtitleLabel.text = isRussianLocale
            ? "Чат-получатель выбирается в приложении"
            : "Choose a recipient chat in Liza"

        selectChatButton.translatesAutoresizingMaskIntoConstraints = false
        selectChatButton.setTitle(
            isRussianLocale ? "Выбрать чат" : "Select chat",
            for: .normal
        )
        selectChatButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        selectChatButton.backgroundColor = .systemBlue
        selectChatButton.setTitleColor(.white, for: .normal)
        selectChatButton.layer.cornerRadius = 12
        selectChatButton.contentEdgeInsets = UIEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        selectChatButton.isHidden = true
        selectChatButton.addTarget(self, action: #selector(onSelectChatTapped), for: .touchUpInside)

        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.setTitle(
            isRussianLocale ? "Отменить" : "Cancel",
            for: .normal
        )
        cancelButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        cancelButton.addTarget(self, action: #selector(onCancelTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            spinner,
            titleLabel,
            subtitleLabel,
            selectChatButton,
            cancelButton,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        cardView.addSubview(stack)

        NSLayoutConstraint.activate([
            cardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cardView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            cardView.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            cardView.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            cardView.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -20),
            selectChatButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
    }

    @objc private func onSelectChatTapped() {
        guard !preparedMedia.isEmpty else {
            onCancelTapped()
            return
        }
        saveAndRedirect()
    }

    @objc private func onCancelTapped() {
        isCancelled = true
        extensionContext?.cancelRequest(
            withError: NSError(
                domain: "ru.prodamus.liza.share",
                code: NSUserCancelledError,
                userInfo: nil
            )
        )
    }

    // MARK: - App Group / Bundle IDs

    private func loadIds() {
        guard let extensionBundleId = Bundle.main.bundleIdentifier,
              let lastDot = extensionBundleId.lastIndex(of: ".")
        else { return }
        hostAppBundleIdentifier = String(extensionBundleId[..<lastDot])
        let customGroupId = Bundle.main.object(forInfoDictionaryKey: kAppGroupIdKey) as? String
        appGroupId = customGroupId ?? "group.\(hostAppBundleIdentifier)"
    }

    private func makeBatchDirectory() -> URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupId
        ) else { return nil }
        let root = container.appendingPathComponent(Self.incomingRootFolder, isDirectory: true)
        cleanupStaleBatches(in: root)
        let batchDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: batchDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
            return batchDir
        } catch {
            return nil
        }
    }

    private func cleanupStaleBatches(in root: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-Self.staleBatchTTL)
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }

    // MARK: - Deterministic attachment loading

    private func processAttachments() {
        let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        var providers: [NSItemProvider] = []
        for item in inputItems {
            if let attachments = item.attachments {
                providers.append(contentsOf: attachments)
            }
        }
        if providers.count > Self.maxAttachments {
            providers = Array(providers.prefix(Self.maxAttachments))
        }
        guard !providers.isEmpty else {
            finishWithError()
            return
        }
        guard let batchDir = makeBatchDirectory() else {
            finishWithError()
            return
        }

        let group = DispatchGroup()
        let syncQueue = DispatchQueue(label: "ru.prodamus.liza.share.sync")
        var slots = Array<SharedMediaFile?>(repeating: nil, count: providers.count)
        var usedNames = Set<String>()

        for (index, provider) in providers.enumerated() {
            group.enter()
            loadProvider(
                provider,
                index: index,
                batchDir: batchDir,
                syncQueue: syncQueue,
                allocateUniqueName: { preferredName in
                    Self.allocateUniqueFilename(preferredName, used: &usedNames)
                }
            ) { media in
                syncQueue.async {
                    slots[index] = media
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self, !self.isCancelled else { return }
            let collected = slots.compactMap { $0 }
            guard !collected.isEmpty else {
                self.finishWithError()
                return
            }
            self.preparedMedia = collected
            self.saveAndRedirect()
        }
    }

    private func loadProvider(
        _ provider: NSItemProvider,
        index: Int,
        batchDir: URL,
        syncQueue: DispatchQueue,
        allocateUniqueName: @escaping (String) -> String,
        completion: @escaping (SharedMediaFile?) -> Void
    ) {
        let candidates: [(utType: UTType, mediaType: SharedMediaType, preferFileRep: Bool)] = [
            (.movie, .video, true),
            (.video, .video, true),
            (.image, .image, true),
            (.fileURL, .file, false),
            (.audio, .file, true),
            (.url, .url, false),
            (.plainText, .text, false),
            (.text, .text, false),
            (.data, .file, true),
            (.item, .file, true),
        ]

        guard let match = candidates.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.utType.identifier)
        }) else {
            completion(nil)
            return
        }

        if match.preferFileRep {
            provider.loadFileRepresentation(forTypeIdentifier: match.utType.identifier) { [weak self] url, _ in
                guard let self = self else {
                    completion(nil)
                    return
                }
                if let sourceURL = url {
                    let media = self.copyFileToBatch(
                        sourceURL: sourceURL,
                        suggestedName: provider.suggestedName,
                        fallbackType: match.mediaType,
                        batchDir: batchDir,
                        syncQueue: syncQueue,
                        allocateUniqueName: allocateUniqueName
                    )
                    completion(media)
                    return
                }
                // Фолбэк для in-memory объектов (например, UIImage со скриншота iOS).
                self.loadViaLoadItem(
                    provider: provider,
                    typeIdentifier: match.utType.identifier,
                    fallbackType: match.mediaType,
                    index: index,
                    batchDir: batchDir,
                    syncQueue: syncQueue,
                    allocateUniqueName: allocateUniqueName,
                    completion: completion
                )
            }
        } else {
            loadViaLoadItem(
                provider: provider,
                typeIdentifier: match.utType.identifier,
                fallbackType: match.mediaType,
                index: index,
                batchDir: batchDir,
                syncQueue: syncQueue,
                allocateUniqueName: allocateUniqueName,
                completion: completion
            )
        }
    }

    private func loadViaLoadItem(
        provider: NSItemProvider,
        typeIdentifier: String,
        fallbackType: SharedMediaType,
        index: Int,
        batchDir: URL,
        syncQueue: DispatchQueue,
        allocateUniqueName: @escaping (String) -> String,
        completion: @escaping (SharedMediaFile?) -> Void
    ) {
        provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { [weak self] data, _ in
            guard let self = self else {
                completion(nil)
                return
            }
            if let url = data as? URL {
                if url.isFileURL {
                    let media = self.copyFileToBatch(
                        sourceURL: url,
                        suggestedName: provider.suggestedName,
                        fallbackType: fallbackType,
                        batchDir: batchDir,
                        syncQueue: syncQueue,
                        allocateUniqueName: allocateUniqueName
                    )
                    completion(media)
                    return
                }
                completion(
                    SharedMediaFile(
                        path: url.absoluteString,
                        mimeType: "text/plain",
                        type: .url
                    )
                )
                return
            }
            if let text = data as? String {
                completion(
                    SharedMediaFile(
                        path: text,
                        mimeType: "text/plain",
                        type: fallbackType == .url ? .url : .text
                    )
                )
                return
            }
            if let image = data as? UIImage {
                let media = self.writeImageToBatch(
                    image: image,
                    suggestedName: provider.suggestedName,
                    index: index,
                    batchDir: batchDir,
                    syncQueue: syncQueue,
                    allocateUniqueName: allocateUniqueName
                )
                completion(media)
                return
            }
            if let raw = data as? Data {
                let media = self.writeDataToBatch(
                    data: raw,
                    suggestedName: provider.suggestedName,
                    utType: UTType(typeIdentifier),
                    fallbackType: fallbackType,
                    index: index,
                    batchDir: batchDir,
                    syncQueue: syncQueue,
                    allocateUniqueName: allocateUniqueName
                )
                completion(media)
                return
            }
            completion(nil)
        }
    }

    // MARK: - Persistence in App Group

    private func copyFileToBatch(
        sourceURL: URL,
        suggestedName: String?,
        fallbackType: SharedMediaType,
        batchDir: URL,
        syncQueue: DispatchQueue,
        allocateUniqueName: @escaping (String) -> String
    ) -> SharedMediaFile? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let resolvedType = Self.inferMediaType(for: sourceURL, fallback: fallbackType)
        let preferredName = Self.resolveFilename(
            from: sourceURL,
            suggestedName: suggestedName,
            type: resolvedType
        )
        let uniqueName = syncQueue.sync { allocateUniqueName(preferredName) }
        let dstURL = batchDir.appendingPathComponent(uniqueName)

        do {
            if FileManager.default.fileExists(atPath: dstURL.path) {
                try FileManager.default.removeItem(at: dstURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: dstURL)
        } catch {
            return nil
        }

        let mime = Self.resolveMimeType(for: dstURL, fallbackType: resolvedType)
        // Плагин receive_sharing_intent (SwiftReceiveSharingIntentPlugin.getAbsolutePath)
        // проверяет префикс "file://" — без него путь трактуется как PHAsset ID и файл теряется.
        let fileUri = "file://\(dstURL.path)"

        if resolvedType == .video {
            let videoMeta = extractVideoMetadata(from: dstURL, batchDir: batchDir)
            return SharedMediaFile(
                path: fileUri,
                mimeType: mime,
                thumbnail: videoMeta.thumbnailUri,
                duration: videoMeta.durationMs,
                type: .video
            )
        }

        return SharedMediaFile(
            path: fileUri,
            mimeType: mime,
            type: resolvedType
        )
    }

    private func writeImageToBatch(
        image: UIImage,
        suggestedName: String?,
        index: Int,
        batchDir: URL,
        syncQueue: DispatchQueue,
        allocateUniqueName: @escaping (String) -> String
    ) -> SharedMediaFile? {
        guard let pngData = image.pngData() else { return nil }
        let base = Self.sanitizeName(suggestedName) ?? "image_\(index + 1)"
        let preferred = base.lowercased().hasSuffix(".png") ? base : "\(base).png"
        let uniqueName = syncQueue.sync { allocateUniqueName(preferred) }
        let dstURL = batchDir.appendingPathComponent(uniqueName)
        do {
            try pngData.write(to: dstURL)
            return SharedMediaFile(
                path: "file://\(dstURL.path)",
                mimeType: "image/png",
                type: .image
            )
        } catch {
            return nil
        }
    }

    private func writeDataToBatch(
        data: Data,
        suggestedName: String?,
        utType: UTType?,
        fallbackType: SharedMediaType,
        index: Int,
        batchDir: URL,
        syncQueue: DispatchQueue,
        allocateUniqueName: @escaping (String) -> String
    ) -> SharedMediaFile? {
        let ext = utType?.preferredFilenameExtension ?? (fallbackType == .image ? "png" : "bin")
        let base = Self.sanitizeName(suggestedName) ?? "file_\(index + 1)"
        let preferred = base.contains(".") ? base : "\(base).\(ext)"
        let uniqueName = syncQueue.sync { allocateUniqueName(preferred) }
        let dstURL = batchDir.appendingPathComponent(uniqueName)
        do {
            try data.write(to: dstURL)
            let mime = utType?.preferredMIMEType ?? Self.resolveMimeType(for: dstURL, fallbackType: fallbackType)
            return SharedMediaFile(
                path: "file://\(dstURL.path)",
                mimeType: mime,
                type: fallbackType
            )
        } catch {
            return nil
        }
    }

    private func extractVideoMetadata(
        from url: URL,
        batchDir: URL
    ) -> (thumbnailUri: String?, durationMs: Double?) {
        let asset = AVURLAsset(url: url)
        let seconds = CMTimeGetSeconds(asset.duration)
        let durationMs = (seconds.isFinite && seconds > 0) ? (seconds * 1000).rounded() : nil

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        // Берём кадр у начала ролика: старый RSIShareViewController запрашивал 600 с и падал.
        let time = CMTime(seconds: 0, preferredTimescale: 600)
        if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil),
           let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.78)
        {
            let thumbURL = batchDir.appendingPathComponent("thumb_\(UUID().uuidString).jpg")
            if (try? jpeg.write(to: thumbURL)) != nil {
                return (thumbnailUri: "file://\(thumbURL.path)", durationMs: durationMs)
            }
        }
        // Видео не теряем, даже если постер не извлёкся.
        return (thumbnailUri: nil, durationMs: durationMs)
    }

    // MARK: - Redirect to Liza host app

    private func saveAndRedirect() {
        loadIds()
        guard let encoded = try? JSONEncoder().encode(preparedMedia),
              let userDefaults = UserDefaults(suiteName: appGroupId)
        else {
            finishWithError()
            return
        }
        userDefaults.set(encoded, forKey: kUserDefaultsKey)
        userDefaults.removeObject(forKey: kUserDefaultsMessageKey)
        userDefaults.synchronize()

        let opened = openHostApp()
        if opened {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        } else {
            // Запасной вариант: если iOS не открыла приложение автоматически,
            // показываем явную кнопку «Выбрать чат» вместо «Опубликовать».
            spinner.stopAnimating()
            spinner.isHidden = true
            titleLabel.text = isRussianLocale
                ? "Выберите чат в Лизе"
                : "Choose a chat in Liza"
            selectChatButton.isHidden = false
        }
    }

    @discardableResult
    private func openHostApp() -> Bool {
        guard !hostAppBundleIdentifier.isEmpty,
              let url = URL(string: "\(kSchemePrefix)-\(hostAppBundleIdentifier):share")
        else { return false }

        var responder: UIResponder? = self
        if #available(iOS 18.0, *) {
            while let current = responder {
                if let application = current as? UIApplication {
                    application.open(url, options: [:], completionHandler: nil)
                    return true
                }
                responder = current.next
            }
            return false
        } else {
            let selector = sel_registerName("openURL:")
            while let current = responder {
                if current.responds(to: selector) {
                    _ = current.perform(selector, with: url)
                    return true
                }
                responder = current.next
            }
            return false
        }
    }

    private func finishWithError() {
        spinner.stopAnimating()
        spinner.isHidden = true
        titleLabel.text = isRussianLocale
            ? "Не удалось подготовить файлы"
            : "Could not prepare files"
        subtitleLabel.text = isRussianLocale
            ? "Попробуйте выбрать файлы заново"
            : "Try sharing the files again"
        selectChatButton.isHidden = true
    }

    // MARK: - Helpers

    private static func inferMediaType(for url: URL, fallback: SharedMediaType) -> SharedMediaType {
        let ext = url.pathExtension
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
            if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                return .video
            }
            if utType.conforms(to: .image) {
                return .image
            }
            return .file
        }
        return fallback
    }

    private static func resolveMimeType(for url: URL, fallbackType: SharedMediaType) -> String {
        let ext = url.pathExtension
        if !ext.isEmpty, let mime = UTType(filenameExtension: ext)?.preferredMIMEType {
            return mime
        }
        switch fallbackType {
        case .image: return "image/jpeg"
        case .video: return "video/mp4"
        case .text, .url: return "text/plain"
        case .file: return "application/octet-stream"
        }
    }

    private static func resolveFilename(
        from url: URL,
        suggestedName: String?,
        type: SharedMediaType
    ) -> String {
        let raw = url.lastPathComponent
        if !raw.isEmpty && raw != "/" {
            return sanitizeName(raw) ?? raw
        }
        if let cleanSuggested = sanitizeName(suggestedName) {
            return cleanSuggested
        }
        switch type {
        case .image: return "\(UUID().uuidString).jpg"
        case .video: return "\(UUID().uuidString).mp4"
        case .text, .url: return "\(UUID().uuidString).txt"
        case .file: return "\(UUID().uuidString).bin"
        }
    }

    private static func sanitizeName(_ name: String?) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private static func allocateUniqueFilename(_ preferred: String, used: inout Set<String>) -> String {
        if used.insert(preferred).inserted {
            return preferred
        }
        let ns = preferred as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? preferred : ns.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            if used.insert(candidate).inserted {
                return candidate
            }
            counter += 1
        }
    }
}
