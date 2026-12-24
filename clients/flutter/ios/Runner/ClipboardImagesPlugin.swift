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
/// Совпадает с `MethodChannel('liza/clipboard')` в
/// `lib/utils/clipboard_paste.dart`.
public class ClipboardImagesPlugin: NSObject, FlutterPlugin {
    private static let channelName = "liza/clipboard"

    private static weak var channel: FlutterMethodChannel?
    private static var nativeImagePasteEnabled = false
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
            result(Self.readClipboardPngs())
        case "setNativeImagePasteEnabled":
            Self.nativeImagePasteEnabled = (call.arguments as? Bool) ?? false
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private static func readClipboardPngs() -> [FlutterStandardTypedData] {
        // `UIPasteboard.general.images` — все растры буфера. Нормализуем в PNG,
        // чтобы клиент не гадал формат (mimeType image/png).
        let images = UIPasteboard.general.images ?? []
        return images.compactMap { image in
            guard let data = image.pngData() else { return nil }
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
        //    при наличии картинки в буфере (hasImages не вызывает алерт iOS 16+).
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
            if action == pasteSel,
               Self.nativeImagePasteEnabled,
               UIPasteboard.general.hasImages {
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
                let pngs = Self.readClipboardPngs()
                if !pngs.isEmpty, let channel = Self.channel {
                    DispatchQueue.main.async {
                        channel.invokeMethod("nativeImagesPasted", arguments: pngs)
                    }
                    return
                }
            }
            origPaste(target, pasteSel, sender)
        }
        method_setImplementation(pasteMethod, imp_implementationWithBlock(newPasteBlock))
    }
}
