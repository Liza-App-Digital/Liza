import Flutter
import ObjectiveC.runtime
import UIKit

/// Чтение НЕСКОЛЬКИХ растровых изображений из системного буфера и нативная
/// вставка изображений на iOS 16+ через системную кнопку «Вставить» (`paste:`).
///
/// 1. Пакет `pasteboard` отдаёт только `UIPasteboard.general.image` (одно).
///    Метод `images` возвращает ВСЕ растры как PNG для альбома в `SendFileDialog`.
/// 2. На iOS 16+ программное чтение `UIPasteboard.general` из кастомной кнопки
///    меню каждый раз вызывает системный алерт «Разрешить вставку». Чтобы
///    избежать алерта, перехватываем `canPerformAction(_:withSender:)` и
///    `paste(_:)` у `FlutterTextInputView`: пока открыт редактируемый чат
///    (`nativeImagePasteEnabled == true`), нечитающая проверка
///    `UIPasteboard.general.hasImages` включает системный пункт «Вставить», а
///    внутри авторизованного UIKit вызова `paste(_:)` растры считываются без
///    системного алерта и передаются в Dart событием `nativeImagesPasted`.
///
/// ВАЖНО: `channel` ОБЯЗАН быть сильной ссылкой (НЕ `weak`): в Flutter engine
/// (`FlutterChannels.mm:setMethodCallHandler`) обработчик бинарного мессенджера
/// намеренно НЕ удерживает `FlutterMethodChannel`. Со слабой ссылкой `channel`
/// освобождался ARC сразу после `register(with:)`, и `paste(_:)` читал буфер
/// (показывая системный баннер «Liza: вставлено из …»), но молча терял
/// картинку из-за `Self.channel == nil`.
///
/// Совпадает с `MethodChannel('liza/clipboard')` в
/// `lib/utils/clipboard_paste.dart`.
public class ClipboardImagesPlugin: NSObject, FlutterPlugin {
    private static let channelName = "liza/clipboard"

    private static var channel: FlutterMethodChannel?
    private static var nativeImagePasteEnabled = false
    private static var pasteSessionGeneration: UInt64 = 0
    private static var swizzleInstalled = false

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        self.channel = channel
        installFlutterTextInputPasteSwizzle()
        registrar.addMethodCallDelegate(ClipboardImagesPlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "images":
            // Кодирование PNG/JPEG выполняется в фоне (LABA-3370): синхронное
            // `pngData()` нескольких растров блокирует UIKit main thread.
            let uiImages = Self.readClipboardUIImages()
            guard !uiImages.isEmpty else {
                result([FlutterStandardTypedData]())
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let encoded = Self.encodeImages(uiImages)
                DispatchQueue.main.async {
                    result(encoded)
                }
            }
        case "setNativeImagePasteEnabled":
            Self.nativeImagePasteEnabled = (call.arguments as? Bool) ?? false
            Self.pasteSessionGeneration &+= 1
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// Читает растры из `UIPasteboard.general` синхронно (внутри авторизованного
    /// UIKit вызова `paste(_:)`). Если `images` пуст (некоторые источники iOS
    /// заполняют только одиночный `image`), подхватывает `UIPasteboard.general.image`.
    private static func readClipboardUIImages() -> [UIImage] {
        if let multiple = UIPasteboard.general.images, !multiple.isEmpty {
            return multiple
        }
        if let single = UIPasteboard.general.image {
            return [single]
        }
        return []
    }

    private static func encodeImages(_ images: [UIImage]) -> [FlutterStandardTypedData] {
        images.compactMap { image in
            guard let data = image.pngData() ?? image.jpegData(compressionQuality: 0.92) else {
                return nil
            }
            return FlutterStandardTypedData(bytes: data)
        }
    }

    /// Safari на iOS кладёт превью-картинку рядом с URL. HTTP/HTTPS-ссылку
    /// нужно вставлять текстом через стандартный `paste:`, не как картинку.
    private static func clipboardTextIsHttpUrl() -> Bool {
        guard UIPasteboard.general.hasStrings,
              let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased()
        else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private static func installFlutterTextInputPasteSwizzle() {
        guard !swizzleInstalled else { return }
        guard let inputViewClass: AnyClass = NSClassFromString("FlutterTextInputView") else {
            return
        }

        let canPerformSel = #selector(UIResponder.canPerformAction(_:withSender:))
        let pasteSel = #selector(UIResponderStandardEditActions.paste(_:))

        guard let canPerformMethod = class_getInstanceMethod(inputViewClass, canPerformSel),
              let pasteMethod = class_getInstanceMethod(inputViewClass, pasteSel)
        else {
            return
        }

        swizzleInstalled = true

        // 1. canPerformAction(_:withSender:) — разрешаем системный «Вставить»
        //    в открытом редактируемом чате БЕЗ синхронного XPC-запроса
        //    `UIPasteboard.general.hasImages` на главном потоке (LABA-3370:
        //    при Universal Clipboard / Handoff обращение к `pasted` в горячем
        //    UIKit callback блокирует main thread на 5+ секунд). Фактическая
        //    проверка и чтение происходят только при явном нажатии «Вставить»
        //    внутри авторизованного `paste(_:)`.
        typealias CanPerformIMP = @convention(c) (AnyObject, Selector, Selector, AnyObject?) -> ObjCBool
        let origCanPerform = unsafeBitCast(
            method_getImplementation(canPerformMethod),
            to: CanPerformIMP.self
        )
        let newCanPerformBlock: @convention(block) (AnyObject, Selector, AnyObject?) -> ObjCBool = {
            target, action, sender in
            if origCanPerform(target, canPerformSel, action, sender).boolValue {
                return ObjCBool(true)
            }
            if action == pasteSel, Self.nativeImagePasteEnabled {
                return ObjCBool(true)
            }
            return ObjCBool(false)
        }
        method_setImplementation(canPerformMethod, imp_implementationWithBlock(newCanPerformBlock))

        // 2. paste(_:) — выполняется UIKit после нажатия системного «Вставить»
        //    с выданным доступом к буферу (без модального запроса разрешения).
        typealias PasteIMP = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let origPaste = unsafeBitCast(
            method_getImplementation(pasteMethod),
            to: PasteIMP.self
        )
        let newPasteBlock: @convention(block) (AnyObject, AnyObject?) -> Void = { target, sender in
            if Self.nativeImagePasteEnabled,
               UIPasteboard.general.hasImages,
               !Self.clipboardTextIsHttpUrl() {
                let uiImages = Self.readClipboardUIImages()
                let capturedGen = Self.pasteSessionGeneration
                if !uiImages.isEmpty, let channel = Self.channel {
                    DispatchQueue.global(qos: .userInitiated).async {
                        let encoded = Self.encodeImages(uiImages)
                        guard !encoded.isEmpty else { return }
                        DispatchQueue.main.async {
                            // Если за время фонового кодирования пользователь
                            // закрыл или сменил чат, не вставляем картинку в чужой чат.
                            guard Self.nativeImagePasteEnabled,
                                  Self.pasteSessionGeneration == capturedGen else {
                                return
                            }
                            channel.invokeMethod("nativeImagesPasted", arguments: encoded)
                        }
                    }
                    return
                }
            }
            origPaste(target, pasteSel, sender)
        }
        method_setImplementation(pasteMethod, imp_implementationWithBlock(newPasteBlock))
    }
}
