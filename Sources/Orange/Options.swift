import Foundation
import UniformTypeIdentifiers

enum FileKind {
    case image, pdf, text, video, spreadsheet, other

    private static let documentExtensions: Set<String> = ["doc", "docx", "odt", "rtfd", "webarchive", "wordml"]

    init(url: URL) {
        let ext = url.pathExtension.lowercased()
        guard let type = UTType(filenameExtension: ext) else { self = .other; return }
        if Video.extensions.contains(ext) {
            self = .video
        } else if Spreadsheet.extensions.contains(ext) {
            self = .spreadsheet
        } else if type.conforms(to: .pdf) {
            self = .pdf
        } else if type.conforms(to: .image), !type.conforms(to: .svg) {
            self = .image
        } else if type.conforms(to: .text) || Self.documentExtensions.contains(ext) {
            self = .text
        } else {
            self = .other
        }
    }

    static let configurable: [FileKind] = [.image, .pdf, .text, .spreadsheet, .video]

    var id: String { "\(self)" }

    var title: String {
        switch self {
        case .image: "Картинки"
        case .pdf: "PDF"
        case .text: "Документы"
        case .video: "Видео"
        case .spreadsheet: "Таблицы"
        case .other: "Другое"
        }
    }
}

enum OutputFormat: String, CaseIterable {
    case jpg, png, heic, tiff, bmp, gif, pdf, txt, rtf, docx, html, odt, mp4, mov, xlsx, csv

    init?(ext: String) {
        switch ext.lowercased() {
        case "jpg", "jpeg": self = .jpg
        case "tif", "tiff": self = .tiff
        case "heic", "heif": self = .heic
        case "htm", "html": self = .html
        default: self.init(rawValue: ext.lowercased())
        }
    }

    var title: String { rawValue.uppercased() }

    var utType: UTType {
        switch self {
        case .jpg: .jpeg
        case .png: .png
        case .heic: .heic
        case .tiff: .tiff
        case .bmp: .bmp
        case .gif: .gif
        case .pdf: .pdf
        case .txt: .plainText
        case .rtf: .rtf
        case .docx: UTType("org.openxmlformats.wordprocessingml.document") ?? .data
        case .html: .html
        case .odt: UTType("org.oasis-open.opendocument.text") ?? .data
        case .mp4: .mpeg4Movie
        case .mov: .quickTimeMovie
        case .xlsx: UTType("org.openxmlformats.spreadsheetml.sheet") ?? .data
        case .csv: .commaSeparatedText
        }
    }

    var isWritableImage: Bool { [.jpg, .png, .heic, .tiff, .bmp, .gif].contains(self) }
    var supportsAlpha: Bool { [.png, .heic, .tiff, .gif].contains(self) }
    var isLossy: Bool { self == .jpg || self == .heic }
}

enum RingAction: Hashable {
    case convert(OutputFormat)
    case compress
    case crop
    case stripMetadata
    case trim
    case frame
    case extractAudio
    case mute

    /// Стабильный ключ для настроек.
    var key: String {
        switch self {
        case .convert(let f): "convert.\(f.rawValue)"
        case .compress: "compress"
        case .crop: "crop"
        case .stripMetadata: "stripMetadata"
        case .trim: "trim"
        case .frame: "frame"
        case .extractAudio: "extractAudio"
        case .mute: "mute"
        }
    }
}

struct RingOption: Hashable {
    let action: RingAction

    var title: String {
        switch action {
        case .convert(let f): f.title
        case .compress: "Сжать"
        case .crop: "Обрезать"
        case .stripMetadata: "Без EXIF"
        case .trim: "Обрезать"
        case .frame: "Кадр"
        case .extractAudio: "Аудио"
        case .mute: "Без звука"
        }
    }

    /// SF Symbol для действий; у форматов — только текст.
    var symbol: String? {
        switch action {
        case .convert: nil
        case .compress: "arrow.down.right.and.arrow.up.left"
        case .crop: "crop"
        case .stripMetadata: "eye.slash"
        case .trim: "scissors"
        case .frame: "photo"
        case .extractAudio: "waveform"
        case .mute: "speaker.slash"
        }
    }

    var hint: String {
        switch action {
        case .convert(let f): "Конвертировать в \(f.title)"
        case .compress: "Уменьшить вес"
        case .crop: "Открыть обрезку"
        case .stripMetadata: "Убрать метаданные и геолокацию"
        case .trim: "Обрезать время и кадр"
        case .frame: "Первый кадр в JPG"
        case .extractAudio: "Вытащить звук в M4A"
        case .mute: "Убрать звуковую дорожку"
        }
    }

    var isConversion: Bool {
        switch action {
        case .convert: true
        default: false
        }
    }

    /// Полный список пунктов для типа файла — в этом порядке они идут по кольцу.
    static func all(for kind: FileKind) -> [RingOption] {
        let actions: [RingAction]
        switch kind {
        case .image:
            actions = [.convert(.jpg), .convert(.png), .convert(.heic), .convert(.tiff), .convert(.pdf),
                       .crop, .compress, .stripMetadata]
        case .pdf:
            actions = [.convert(.jpg), .convert(.png), .convert(.tiff), .convert(.txt), .convert(.docx), .convert(.rtf)]
        case .text:
            actions = [.convert(.pdf), .convert(.docx), .convert(.txt), .convert(.rtf), .convert(.html), .convert(.odt)]
        case .spreadsheet:
            actions = [.convert(.xlsx), .convert(.csv), .convert(.pdf), .convert(.html)]
        case .video:
            actions = [.convert(.mp4), .convert(.mov), .convert(.gif), .trim, .compress, .frame, .extractAudio, .mute]
        case .other:
            actions = []
        }
        return actions.map(RingOption.init)
    }

    /// Какие пункты показать в кольце для перетаскиваемых файлов.
    /// Берём тип первого файла и работаем только с файлами того же типа.
    static func make(for urls: [URL]) -> (urls: [URL], options: [RingOption]) {
        guard let first = urls.first else { return ([], []) }
        let kind = FileKind(url: first)
        let same = urls.filter { FileKind(url: $0) == kind }
        let sourceFormats = Set(same.map { OutputFormat(ext: $0.pathExtension) })

        let options = all(for: kind).filter { option in
            if case .convert(let f) = option.action, sourceFormats.count == 1, sourceFormats.first == f { return false }
            if option.action == .crop || option.action == .trim, same.count != 1 { return false }
            return Settings.shared.isEnabled(option.action, for: kind)
        }
        return (same, options)
    }
}
