import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum ConvertError: LocalizedError {
    case cannotRead, cannotWrite, noText, notSmaller, unsupported

    var errorDescription: String? {
        switch self {
        case .cannotRead: "Не удалось открыть файл"
        case .cannotWrite: "Не удалось сохранить результат"
        case .noText: "В PDF нет текста — похоже, это скан"
        case .notSmaller: "Файл уже сжат, меньше не получится"
        case .unsupported: "Этот формат пока не поддерживается"
        }
    }
}

struct ConvertResult {
    var outputs: [URL]
    var note: String?
}

struct LoadedImage {
    let image: CGImage
    /// Метаданные исходника; ориентация сброшена, потому что картинка уже повёрнута.
    let properties: [CFString: Any]
}

/// Вся обработка файлов. Оригинал никогда не перезаписывается:
/// результат всегда кладётся рядом под новым именем.
enum Converter {
    static func run(_ action: RingAction, url: URL) throws -> ConvertResult {
        switch (action, FileKind(url: url)) {
        case (_, .video): return try Video.run(action, url: url)
        case (.convert(let f), .spreadsheet): return try Spreadsheet.convert(url, to: f)
        case (.convert(let f), .image): return ConvertResult(outputs: [try convertImage(url, to: f)])
        case (.convert(let f), .pdf): return ConvertResult(outputs: try convertPDF(url, to: f))
        case (.convert(let f), .text): return ConvertResult(outputs: [try convertText(url, to: f)])
        case (.compress, .image): return try compress(url)
        case (.stripMetadata, .image): return ConvertResult(outputs: [try stripMetadata(url)])
        default: throw ConvertError.unsupported
        }
    }

    // MARK: - Имена файлов

    static func output(for source: URL, suffix: String = "", ext: String) -> URL {
        uniqueURL(in: source.deletingLastPathComponent(),
                  name: source.deletingPathExtension().lastPathComponent + suffix,
                  ext: ext)
    }

    static func uniqueURL(in dir: URL, name: String, ext: String?) -> URL {
        func make(_ n: String) -> URL {
            let u = dir.appendingPathComponent(n)
            return ext.map { u.appendingPathExtension($0) } ?? u
        }
        var url = make(name)
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = make("\(name) \(i)")
            i += 1
        }
        return url
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Картинки

    static func loadImage(_ url: URL, maxPixel: Int? = nil) throws -> LoadedImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
            throw ConvertError.cannotRead
        }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let side = min(max(w, h), maxPixel ?? .max)

        let image: CGImage?
        if side > 0 {
            // Thumbnail с transform сразу учитывает EXIF-ориентацию.
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let image else { throw ConvertError.cannotRead }

        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImagePropertyPixelWidth] = nil
        props[kCGImagePropertyPixelHeight] = nil
        return LoadedImage(image: image, properties: props)
    }

    static func writeImage(_ image: CGImage, properties: [CFString: Any], format: OutputFormat,
                           to url: URL, quality: Double? = nil) throws {
        if format == .pdf {
            try writeImagePDF(image, properties: properties, to: url)
            return
        }
        guard format.isWritableImage,
              let dest = CGImageDestinationCreateWithURL(url as CFURL, format.utType.identifier as CFString, 1, nil)
        else { throw ConvertError.cannotWrite }

        var props = properties
        if format.isLossy { props[kCGImageDestinationLossyCompressionQuality] = quality ?? 0.9 }
        CGImageDestinationAddImage(dest, format.supportsAlpha ? image : flattened(image), props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: url)
            throw ConvertError.cannotWrite
        }
    }

    private static func writeImagePDF(_ image: CGImage, properties: [CFString: Any], to url: URL) throws {
        let dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
        let k = 72 / max(dpi, 1)
        var box = CGRect(x: 0, y: 0, width: Double(image.width) * k, height: Double(image.height) * k)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw ConvertError.cannotWrite }
        ctx.beginPDFPage(nil)
        ctx.draw(image, in: box)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// Кладёт прозрачную картинку на белый фон — для JPG и BMP.
    static func flattened(_ image: CGImage) -> CGImage {
        guard hasAlpha(image) else { return image }
        let space = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }

    static func convertImage(_ url: URL, to format: OutputFormat) throws -> URL {
        let loaded = try loadImage(url)
        let out = output(for: url, ext: format.rawValue)
        try writeImage(loaded.image, properties: loaded.properties, format: format, to: out)
        return out
    }

    static func compress(_ url: URL) throws -> ConvertResult {
        // Заодно ужимаем гигантские фото до 4K по длинной стороне.
        let loaded = try loadImage(url, maxPixel: 3840)
        let source = OutputFormat(ext: url.pathExtension)
        let target: OutputFormat
        if let source, source.isLossy {
            target = source
        } else {
            target = hasAlpha(loaded.image) ? .heic : .jpg
        }
        let out = output(for: url, suffix: " Compressed", ext: target.rawValue)
        try writeImage(loaded.image, properties: loaded.properties, format: target, to: out, quality: 0.6)

        let before = fileSize(url), after = fileSize(out)
        guard after < before else {
            try? FileManager.default.removeItem(at: out)
            throw ConvertError.notSmaller
        }
        let fmt = ByteCountFormatter()
        return ConvertResult(outputs: [out], note: "\(fmt.string(fromByteCount: before)) → \(fmt.string(fromByteCount: after))")
    }

    static func stripMetadata(_ url: URL) throws -> URL {
        let loaded = try loadImage(url)
        let source = OutputFormat(ext: url.pathExtension)
        let format = (source?.isWritableImage ?? false) ? source! : .png
        let out = output(for: url, suffix: " Clean", ext: format.rawValue)
        // Пишем пиксели без словаря свойств: EXIF, GPS, TIFF и XMP не попадают в файл.
        // Цветовой профиль живёт в самой картинке и сохраняется.
        try writeImage(loaded.image, properties: [:], format: format, to: out, quality: 0.95)
        return out
    }

    static func saveCropped(_ url: URL, loaded: LoadedImage, rect: CGRect) throws -> URL {
        guard let cropped = loaded.image.cropping(to: rect.integral) else { throw ConvertError.cannotWrite }
        let source = OutputFormat(ext: url.pathExtension)
        let format = (source?.isWritableImage ?? false) ? source! : .png
        let out = output(for: url, suffix: " Cropped", ext: format.rawValue)
        try writeImage(cropped, properties: loaded.properties, format: format, to: out, quality: 0.95)
        return out
    }

    // MARK: - PDF

    static func convertPDF(_ url: URL, to format: OutputFormat) throws -> [URL] {
        if format.isWritableImage { return try pdfToImages(url, format: format) }

        guard let doc = PDFDocument(url: url) else { throw ConvertError.cannotRead }
        let out = output(for: url, ext: format.rawValue)
        if format == .txt {
            let text = doc.string ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConvertError.noText }
            try Data(text.utf8).write(to: out)
        } else {
            let all = NSMutableAttributedString()
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i)?.attributedString else { continue }
                all.append(page)
                all.append(NSAttributedString(string: "\n\n"))
            }
            guard !all.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConvertError.noText }
            try writeAttributed(all, format: format, to: out)
        }
        return [out]
    }

    /// Одна страница — один файл рядом. Много страниц — папка с файлами.
    private static func pdfToImages(_ url: URL, format: OutputFormat) throws -> [URL] {
        guard let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 0 else { throw ConvertError.cannotRead }
        let base = url.deletingPathExtension().lastPathComponent
        let count = doc.numberOfPages
        var dir = url.deletingLastPathComponent()
        if count > 1 {
            dir = uniqueURL(in: dir, name: "\(base) \(format.title)", ext: nil)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }

        var outputs: [URL] = []
        for i in 1...count {
            guard let page = doc.page(at: i), let image = render(page) else { throw ConvertError.cannotRead }
            let out = uniqueURL(in: dir, name: count > 1 ? "\(base) \(i)" : base, ext: format.rawValue)
            try writeImage(image, properties: [:], format: format, to: out)
            outputs.append(out)
        }
        return count > 1 ? [dir] : outputs
    }

    private static func render(_ page: CGPDFPage, dpi: CGFloat = 200) -> CGImage? {
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        // Не больше 8000 px по длинной стороне, чтобы не съесть всю память.
        let scale = min(dpi / 72, 8000 / max(size.width, size.height, 1))
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                 rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }

    // MARK: - Текстовые документы

    /// Чтение HTML идёт через WebKit, поэтому вызывать на главном потоке.
    static func convertText(_ url: URL, to format: OutputFormat) throws -> URL {
        let text = try readAttributed(url)
        let out = output(for: url, ext: format.rawValue)
        if format == .pdf {
            try textToPDF(text, to: out)
        } else {
            try writeAttributed(text, format: format, to: out)
        }
        return out
    }

    private static func readAttributed(_ url: URL) throws -> NSAttributedString {
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
        let ext = url.pathExtension.lowercased()
        if ext == "md" || UTType(filenameExtension: ext)?.conforms(to: .plainText) == true {
            options[.documentType] = NSAttributedString.DocumentType.plain
            options[.characterEncoding] = String.Encoding.utf8.rawValue
        }
        do {
            return try NSAttributedString(url: url, options: options, documentAttributes: nil)
        } catch {
            throw ConvertError.cannotRead
        }
    }

    static func writeAttributed(_ text: NSAttributedString, format: OutputFormat, to url: URL) throws {
        let type: NSAttributedString.DocumentType
        switch format {
        case .txt: type = .plain
        case .rtf: type = .rtf
        case .docx: type = .officeOpenXML
        case .html: type = .html
        case .odt: type = .openDocument
        default: throw ConvertError.unsupported
        }
        var attrs: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type]
        if format == .txt || format == .html { attrs[.characterEncoding] = String.Encoding.utf8.rawValue }
        do {
            let data = try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: attrs)
            try data.write(to: url)
        } catch {
            throw ConvertError.cannotWrite
        }
    }

    /// Вёрстка A4 через стандартную печать macOS в файл.
    static func textToPDF(_ text: NSAttributedString, to url: URL, landscape: Bool = false) throws {
        let paper = landscape ? NSSize(width: 842, height: 595) : NSSize(width: 595, height: 842)
        let info = NSPrintInfo()
        info.paperSize = paper
        info.orientation = landscape ? .landscape : .portrait
        info.topMargin = 56
        info.bottomMargin = 56
        info.leftMargin = 56
        info.rightMargin = 56
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL.rawValue] = url

        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: paper.width - 112, height: paper.height - 112))
        view.appearance = NSAppearance(named: .aqua)
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.textStorage?.setAttributedString(text)
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        view.sizeToFit()

        let op = NSPrintOperation(view: view, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        guard op.run(), FileManager.default.fileExists(atPath: url.path) else { throw ConvertError.cannotWrite }
    }
}
