import Cocoa
import FlutterMacOS

/// Чтение НЕСКОЛЬКИХ растровых изображений из системного буфера (macOS).
///
/// Пакет `pasteboard` делает `NSPasteboard.readObjects([NSImage]).first` —
/// читает ВСЕ картинки, но отдаёт лишь первую. Когда в буфере несколько растров
/// (отдельные `NSPasteboardItem` с `public.tiff`/`public.png`), пользователь мог
/// вставить их только по одной. Плагин возвращает ВСЕ как PNG, клиент кладёт их
/// одним альбомом в `SendFileDialog`.
///
/// Совпадает с `MethodChannel('liza/clipboard')` в
/// `lib/utils/clipboard_paste.dart` (метод `images`).
public class ClipboardImagesPlugin: NSObject, FlutterPlugin {
    private static let channelName = "liza/clipboard"

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger
        )
        registrar.addMethodCallDelegate(ClipboardImagesPlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard call.method == "images" else {
            result(FlutterMethodNotImplemented)
            return
        }
        // Забираем независимые сырые байты изображений на main thread, а
        // тяжёлую конвертацию TIFF/растра → PNG выполняем в фоне, чтобы не
        // блокировать AppKit main thread на больших альбомах (LABA-3370).
        let items = NSPasteboard.general.pasteboardItems ?? []
        var payloads: [(isPng: Bool, data: Data)] = []
        var unhandledItems = false
        for item in items {
            if let png = item.data(forType: .png), !png.isEmpty {
                payloads.append((true, png))
            } else if let tiff = item.data(forType: .tiff), !tiff.isEmpty {
                payloads.append((false, tiff))
            } else if let imageData = Self.rawImageData(from: item), !imageData.isEmpty {
                payloads.append((false, imageData))
            } else {
                unhandledItems = true
            }
        }
        if payloads.isEmpty && unhandledItems {
            let objects = NSPasteboard.general.readObjects(
                forClasses: [NSImage.self],
                options: nil
            ) as? [NSImage] ?? []
            for image in objects {
                if let tiff = image.tiffRepresentation, !tiff.isEmpty {
                    payloads.append((false, tiff))
                }
            }
        }
        guard !payloads.isEmpty else {
            result([FlutterStandardTypedData]())
            return
        }
        let snapshot = payloads
        DispatchQueue.global(qos: .userInitiated).async {
            let pngs: [FlutterStandardTypedData] = snapshot.compactMap { entry in
                if entry.isPng {
                    return FlutterStandardTypedData(bytes: entry.data)
                }
                guard let rep = NSBitmapImageRep(data: entry.data),
                      let png = rep.representation(using: .png, properties: [:])
                else { return nil }
                return FlutterStandardTypedData(bytes: png)
            }
            DispatchQueue.main.async {
                result(pngs)
            }
        }
    }

    /// Читает сырые байты иных растровых форматов (`public.jpeg`, `public.heic`,
    /// `com.compuserve.gif`, `public.webp`, `com.microsoft.bmp`) без вызова
    /// `NSImage.tiffRepresentation` на main thread — `NSBitmapImageRep(data:)`
    /// декодирует их в фоне и перекодирует в PNG.
    private static func rawImageData(from item: NSPasteboardItem) -> Data? {
        let rasterTypes: [NSPasteboard.PasteboardType] = [
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
            NSPasteboard.PasteboardType("com.compuserve.gif"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            NSPasteboard.PasteboardType("com.microsoft.bmp"),
        ]
        for type in rasterTypes {
            if let data = item.data(forType: type), !data.isEmpty {
                return data
            }
        }
        return nil
    }
}
