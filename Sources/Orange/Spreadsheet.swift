import AppKit
import Compression

/// Таблицы: XLSX, старый XLS и CSV. Только встроенные средства macOS:
/// ZIP распаковывается через Compression, XML — через XMLParser,
/// двоичный XLS разбирается собственным кодом.
enum SpreadsheetError: LocalizedError {
    case empty, encrypted, broken, notExcel

    var errorDescription: String? {
        switch self {
        case .empty: "Таблица пустая"
        case .encrypted: "Файл защищён паролем"
        case .broken: "Не удалось прочитать таблицу"
        case .notExcel: "Это не настоящий Excel-файл"
        }
    }
}

enum Cell {
    case empty
    case text(String)
    case number(Double)
    /// Серийный номер даты Excel в системе 1900.
    case date(Double)
    case bool(Bool)

    var isEmpty: Bool {
        if case .empty = self { return true }
        if case .text(let s) = self { return s.isEmpty }
        return false
    }
}

struct Sheet {
    var name: String
    var rows: [[Cell]]

    var isEmpty: Bool { rows.allSatisfy { $0.allSatisfy(\.isEmpty) } }
    var width: Int { rows.map(\.count).max() ?? 0 }
}

/// Собирает лист из ячеек, пришедших в любом порядке.
private struct SheetBuilder {
    private var cells: [Int: [Int: Cell]] = [:]

    mutating func set(_ row: Int, _ col: Int, _ cell: Cell) {
        guard row >= 0, col >= 0, row < 1_048_576, col < 16_384, !cell.isEmpty else { return }
        cells[row, default: [:]][col] = cell
    }

    func build(name: String) -> Sheet {
        guard let lastRow = cells.keys.max() else { return Sheet(name: name, rows: []) }
        var rows: [[Cell]] = Array(repeating: [], count: lastRow + 1)
        for (r, cols) in cells {
            guard let lastCol = cols.keys.max() else { continue }
            var row = Array(repeating: Cell.empty, count: lastCol + 1)
            for (c, cell) in cols { row[c] = cell }
            rows[r] = row
        }
        return Sheet(name: name, rows: rows)
    }
}

// MARK: - Конвертация

enum Spreadsheet {
    static let extensions: Set<String> = ["xlsx", "xlsm", "xls", "csv", "tsv"]
    /// Больше строк в PDF не влезет в разумное число страниц.
    private static let pdfRowLimit = 2000

    static func convert(_ url: URL, to format: OutputFormat) throws -> ConvertResult {
        let sheets = try read(url).filter { !$0.isEmpty }
        guard !sheets.isEmpty else { throw SpreadsheetError.empty }

        switch format {
        case .csv:
            return ConvertResult(outputs: try writeCSV(sheets, source: url))
        case .xlsx:
            let out = Converter.output(for: url, ext: "xlsx")
            try XLSXWriter.write(sheets, to: out)
            return ConvertResult(outputs: [out])
        case .html:
            let out = Converter.output(for: url, ext: "html")
            try Data(html(sheets, title: url.deletingPathExtension().lastPathComponent, forPrint: false).utf8).write(to: out)
            return ConvertResult(outputs: [out])
        case .pdf:
            let out = Converter.output(for: url, ext: "pdf")
            let capped = sheets.map { Sheet(name: $0.name, rows: Array($0.rows.prefix(pdfRowLimit))) }
            let page = html(capped, title: url.deletingPathExtension().lastPathComponent, forPrint: true)
            let landscape = (sheets.map(\.width).max() ?? 0) > 6
            // HTML разбирается через WebKit, а печать идёт через AppKit — только главный поток.
            try onMain {
                guard let text = try? NSAttributedString(
                    data: Data(page.utf8),
                    options: [.documentType: NSAttributedString.DocumentType.html,
                              .characterEncoding: String.Encoding.utf8.rawValue],
                    documentAttributes: nil)
                else { throw ConvertError.cannotWrite }
                try Converter.textToPDF(text, to: out, landscape: landscape)
            }
            let cut = sheets.contains { $0.rows.count > pdfRowLimit }
            return ConvertResult(outputs: [out], note: cut ? "В PDF — первые \(pdfRowLimit) строк каждого листа" : nil)
        default:
            throw ConvertError.unsupported
        }
    }

    /// Формат определяем по содержимому, а не по расширению:
    /// сайты часто выдают XLSX или HTML под видом .xls.
    static func read(_ url: URL) throws -> [Sheet] {
        let ext = url.pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" { return [try CSV.read(url)] }

        guard let data = try? Data(contentsOf: url) else { throw ConvertError.cannotRead }
        let bytes = [UInt8](data)
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return try XLSXReader.read(bytes) }
        if bytes.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) { return try XLSReader.read(bytes) }
        throw SpreadsheetError.notExcel
    }

    private static func onMain(_ work: () throws -> Void) throws {
        if Thread.isMainThread { return try work() }
        var failure: Error?
        DispatchQueue.main.sync {
            do { try work() } catch { failure = error }
        }
        if let failure { throw failure }
    }

    // MARK: CSV

    /// Один лист — один файл рядом. Несколько листов — папка с файлами.
    private static func writeCSV(_ sheets: [Sheet], source: URL) throws -> [URL] {
        let base = source.deletingPathExtension().lastPathComponent
        if sheets.count == 1 {
            let out = Converter.output(for: source, ext: "csv")
            try CSV.write(sheets[0], to: out)
            return [out]
        }
        let dir = Converter.uniqueURL(in: source.deletingLastPathComponent(), name: "\(base) CSV", ext: nil)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        for sheet in sheets {
            let name = sheet.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            try CSV.write(sheet, to: Converter.uniqueURL(in: dir, name: name.isEmpty ? "Лист" : name, ext: "csv"))
        }
        return [dir]
    }

    // MARK: HTML

    static func html(_ sheets: [Sheet], title: String, forPrint: Bool) -> String {
        let decimal = Locale.current.decimalSeparator ?? "."
        var out = """
        <!doctype html><html><head><meta charset="utf-8"><title>\(escape(title))</title><style>
        body { font-family: -apple-system, Helvetica, Arial, sans-serif; font-size: \(forPrint ? "8pt" : "14px"); color: #111; margin: \(forPrint ? "0" : "24px"); }
        h2 { font-size: \(forPrint ? "11pt" : "18px"); margin: 18px 0 8px; }
        table { border-collapse: collapse; }
        td { border: 1px solid #c8c8c8; padding: 3px 6px; vertical-align: top; }
        td.n { text-align: right; white-space: nowrap; }
        tr:first-child td { font-weight: bold; background: #f2f2f2; }
        </style></head><body>
        """
        for sheet in sheets {
            if sheets.count > 1 { out += "<h2>\(escape(sheet.name))</h2>" }
            let width = sheet.width
            // Для печати растягиваем на всю ширину: иначе AppKit сжимает колонки и рвёт даты по символам.
            out += forPrint ? "<table width=\"100%\" border=\"1\" cellspacing=\"0\" cellpadding=\"3\">" : "<table>"
            for row in sheet.rows {
                out += "<tr>"
                for c in 0..<width {
                    let cell = c < row.count ? row[c] : .empty
                    let numeric: Bool
                    switch cell {
                    case .number, .date: numeric = true
                    default: numeric = false
                    }
                    let text = CellFormat.text(cell, decimal: decimal)
                    out += numeric ? "<td class=\"n\" align=\"right\" nowrap>" : "<td>"
                    out += text.isEmpty ? "&nbsp;" : escape(text).replacingOccurrences(of: "\n", with: "<br>")
                    out += "</td>"
                }
                out += "</tr>"
            }
            out += "</table>"
        }
        return out + "</body></html>"
    }

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default:
                // В XML 1.0 запрещены управляющие символы, кроме таба и переводов строки.
                if ch.value < 0x20 && ch != "\t" && ch != "\n" && ch != "\r" { continue }
                out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}

// MARK: - Отображение значений

enum CellFormat {
    static func text(_ cell: Cell, decimal: String) -> String {
        switch cell {
        case .empty: ""
        case .text(let s): s
        case .number(let v): number(v, decimal: decimal)
        case .date(let v): date(v)
        case .bool(let b): b ? "TRUE" : "FALSE"
        }
    }

    static func number(_ v: Double, decimal: String) -> String {
        if v.rounded() == v, abs(v) < 1e15 { return String(Int64(v)) }
        var s = String(format: "%.12g", v)
        if decimal != "." { s = s.replacingOccurrences(of: ".", with: decimal) }
        return s
    }

    private static let base: Date = {
        var c = DateComponents()
        c.year = 1899; c.month = 12; c.day = 30
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c)!
    }()

    private static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = pattern
        return f
    }

    private static let dayFormatter = formatter("dd.MM.yyyy")
    private static let timeFormatter = formatter("HH:mm")
    private static let fullFormatter = formatter("dd.MM.yyyy HH:mm")

    static func date(_ serial: Double) -> String {
        // Округляем до секунды, иначе 0.99999 превращается в 23:59.
        let seconds = (serial * 86400).rounded()
        let d = base.addingTimeInterval(seconds)
        let hasTime = seconds.truncatingRemainder(dividingBy: 86400) != 0
        if serial < 1 { return timeFormatter.string(from: d) }
        return hasTime ? fullFormatter.string(from: d) : dayFormatter.string(from: d)
    }

    /// Встроенные форматы дат Excel и пользовательские коды вида «dd.mm.yyyy».
    static func isDate(formatID id: Int, code: String?) -> Bool {
        if (14...22).contains(id) || (27...36).contains(id) || (45...47).contains(id) || (50...58).contains(id) {
            return true
        }
        guard let code, !code.isEmpty else { return false }
        var cleaned = ""
        var inQuotes = false, inBrackets = false, escaped = false
        for ch in code {
            if escaped { escaped = false; continue }
            switch ch {
            case "\\": escaped = true
            case "\"": inQuotes.toggle()
            case "[" where !inQuotes: inBrackets = true
            case "]" where !inQuotes: inBrackets = false
            default:
                if !inQuotes && !inBrackets { cleaned.append(ch) }
            }
        }
        let lower = cleaned.lowercased()
        if lower == "general" { return false }
        return lower.contains { "dmyhs".contains($0) }
    }
}

// MARK: - CSV

enum CSV {
    /// Русский Excel ждёт «;» и запятую в дробях, английский — «,» и точку.
    static var delimiter: String { Locale.current.decimalSeparator == "," ? ";" : "," }

    static func write(_ sheet: Sheet, to url: URL) throws {
        let decimal = Locale.current.decimalSeparator ?? "."
        let sep = delimiter
        let width = sheet.width
        var out = "\u{FEFF}" // BOM: без него Excel покажет кириллицу кракозябрами
        for row in sheet.rows {
            let fields = (0..<width).map { c -> String in
                let text = CellFormat.text(c < row.count ? row[c] : .empty, decimal: decimal)
                guard text.contains(sep) || text.contains("\"") || text.contains("\n") || text.contains("\r") else { return text }
                return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            out += fields.joined(separator: sep) + "\r\n"
        }
        do {
            try Data(out.utf8).write(to: url)
        } catch {
            throw ConvertError.cannotWrite
        }
    }

    static func read(_ url: URL) throws -> Sheet {
        guard let data = try? Data(contentsOf: url) else { throw ConvertError.cannotRead }
        // Русские CSV из старых программ часто в Windows-1251.
        var text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1251)
            ?? String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }

        let sep: Unicode.Scalar = url.pathExtension.lowercased() == "tsv" ? "\t" : detectDelimiter(text)
        let rows = parse(text, separator: sep)
        let commaDecimal = sep != ","
        let sheetRows = rows.map { $0.map { cell(from: $0, commaDecimal: commaDecimal) } }
        return Sheet(name: url.deletingPathExtension().lastPathComponent, rows: sheetRows)
    }

    private static func detectDelimiter(_ text: String) -> Unicode.Scalar {
        let firstLine = text.prefix { $0 != "\n" && $0 != "\r\n" && $0 != "\r" }
        var counts: [Unicode.Scalar: Int] = [",": 0, ";": 0, "\t": 0]
        var inQuotes = false
        for ch in firstLine.unicodeScalars {
            if ch == "\"" { inQuotes.toggle() }
            if !inQuotes, counts[ch] != nil { counts[ch]! += 1 }
        }
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key == ";") }.map(\.key) ?? ","
    }

    private static func parse(_ text: String, separator: Unicode.Scalar) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        var afterCR = false
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let ch = scalars[i]
            defer { i += 1 }
            if afterCR {
                afterCR = false
                if ch == "\n" { continue }
            }
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < scalars.count && scalars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(ch)
                }
                continue
            }
            switch ch {
            case "\"": inQuotes = true
            case separator:
                row.append(String(field))
                field = String.UnicodeScalarView()
            case "\n", "\r":
                row.append(String(field))
                field = String.UnicodeScalarView()
                rows.append(row)
                row = []
                afterCR = ch == "\r"
            default:
                field.append(ch)
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(String(field))
            rows.append(row)
        }
        return rows
    }

    /// Числа делаем числами, но телефоны, коды с ведущими нулями и т. п. оставляем текстом.
    private static func cell(from field: String, commaDecimal: Bool) -> Cell {
        let s = field.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return .empty }
        if s.hasPrefix("+") || (s.count > 1 && s.hasPrefix("0") && !s.hasPrefix("0.") && !s.hasPrefix("0,")) {
            return .text(field)
        }
        var candidate = s
        if commaDecimal, !s.contains("."), s.filter({ $0 == "," }).count == 1 {
            candidate = s.replacingOccurrences(of: ",", with: ".")
        }
        if candidate.count < 16, let v = Double(candidate), v.isFinite,
           candidate.allSatisfy({ "0123456789.-eE".contains($0) }) {
            return .number(v)
        }
        return .text(field)
    }
}

// MARK: - ZIP

private enum Bytes {
    static func u16(_ b: [UInt8], _ i: Int) -> Int {
        guard i >= 0, i + 1 < b.count else { return 0 }
        return Int(b[i]) | Int(b[i + 1]) << 8
    }

    static func u32(_ b: [UInt8], _ i: Int) -> Int {
        guard i >= 0, i + 3 < b.count else { return 0 }
        return Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
    }

    static func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
        guard i >= 0, i + 7 < b.count else { return 0 }
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(b[i + k]) << (8 * UInt64(k)) }
        return v
    }

    static func slice(_ b: [UInt8], _ start: Int, _ length: Int) -> [UInt8] {
        let lo = max(0, min(start, b.count)), hi = max(lo, min(start + length, b.count))
        return Array(b[lo..<hi])
    }
}

private struct ZipReader {
    private struct Entry {
        let method: Int
        let compressedSize: Int
        let size: Int
        let offset: Int
    }

    private let bytes: [UInt8]
    private var entries: [String: Entry] = [:]
    var names: [String] { Array(entries.keys) }

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        // Конец центрального каталога ищем с конца файла.
        var eocd: Int?
        var i = bytes.count - 22
        let lower = max(0, bytes.count - 65_557)
        while i >= lower {
            if Bytes.u32(bytes, i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw SpreadsheetError.broken }
        let count = Bytes.u16(bytes, eocd + 10)
        var p = Bytes.u32(bytes, eocd + 16)
        for _ in 0..<count {
            guard Bytes.u32(bytes, p) == 0x0201_4B50 else { throw SpreadsheetError.broken }
            let nameLength = Bytes.u16(bytes, p + 28)
            let nameBytes = Bytes.slice(bytes, p + 46, nameLength)
            let name = String(bytes: nameBytes, encoding: .utf8) ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            entries[name] = Entry(method: Bytes.u16(bytes, p + 10),
                                  compressedSize: Bytes.u32(bytes, p + 20),
                                  size: Bytes.u32(bytes, p + 24),
                                  offset: Bytes.u32(bytes, p + 42))
            p += 46 + nameLength + Bytes.u16(bytes, p + 30) + Bytes.u16(bytes, p + 32)
        }
    }

    func read(_ name: String) throws -> Data? {
        guard let e = entries[name] else { return nil }
        guard Bytes.u32(bytes, e.offset) == 0x0403_4B50 else { throw SpreadsheetError.broken }
        let start = e.offset + 30 + Bytes.u16(bytes, e.offset + 26) + Bytes.u16(bytes, e.offset + 28)
        let raw = Bytes.slice(bytes, start, e.compressedSize)
        switch e.method {
        case 0: return Data(raw)
        case 8: return try inflate(raw, size: e.size)
        default: throw SpreadsheetError.broken
        }
    }

    /// COMPRESSION_ZLIB в Compression — это «сырой» DEFLATE, ровно как в ZIP.
    private func inflate(_ src: [UInt8], size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        guard !src.isEmpty else { throw SpreadsheetError.broken }
        var dst = [UInt8](repeating: 0, count: size)
        let written = dst.withUnsafeMutableBufferPointer { d in
            src.withUnsafeBufferPointer { s in
                compression_decode_buffer(d.baseAddress!, size, s.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw SpreadsheetError.broken }
        return Data(dst)
    }
}

/// ZIP без сжатия: XLSX от этого чуть крупнее, зато никаких сторонних библиотек.
private struct ZipWriter {
    private var body = Data()
    private var directory = Data()
    private var count = 0

    mutating func add(_ name: String, _ content: Data) {
        let nameData = Data(name.utf8)
        let crc = CRC32.checksum(content)
        let offset = body.count

        body.append(le32: 0x0403_4B50)
        body.append(le16: 20)          // версия
        body.append(le16: 0x0800)      // имена в UTF-8
        body.append(le16: 0)           // без сжатия
        body.append(le16: 0)           // время
        body.append(le16: 0x21)        // дата: 1 января 1980
        body.append(le32: crc)
        body.append(le32: UInt32(content.count))
        body.append(le32: UInt32(content.count))
        body.append(le16: UInt16(nameData.count))
        body.append(le16: 0)
        body.append(nameData)
        body.append(content)

        directory.append(le32: 0x0201_4B50)
        directory.append(le16: 20)
        directory.append(le16: 20)
        directory.append(le16: 0x0800)
        directory.append(le16: 0)
        directory.append(le16: 0)
        directory.append(le16: 0x21)
        directory.append(le32: crc)
        directory.append(le32: UInt32(content.count))
        directory.append(le32: UInt32(content.count))
        directory.append(le16: UInt16(nameData.count))
        directory.append(le16: 0)
        directory.append(le16: 0)
        directory.append(le16: 0)
        directory.append(le16: 0)
        directory.append(le32: 0)
        directory.append(le32: UInt32(offset))
        directory.append(nameData)
        count += 1
    }

    func finish() -> Data {
        var out = body
        out.append(directory)
        out.append(le32: 0x0605_4B50)
        out.append(le16: 0)
        out.append(le16: 0)
        out.append(le16: UInt16(count))
        out.append(le16: UInt16(count))
        out.append(le32: UInt32(directory.count))
        out.append(le32: UInt32(body.count))
        out.append(le16: 0)
        return out
    }
}

private extension Data {
    mutating func append(le16 v: UInt16) { append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8)]) }
    mutating func append(le32 v: UInt32) {
        append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24)])
    }
}

private enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - XLSX: чтение

/// Потоковый разбор XML: листы бывают огромными, дерево целиком не строим.
private final class SAX: NSObject, XMLParserDelegate {
    var onStart: (String, [String: String]) -> Void = { _, _ in }
    var onEnd: (String) -> Void = { _ in }
    var onText: (String) -> Void = { _ in }

    static func parse(_ data: Data, _ configure: (SAX) -> Void) throws {
        let handler = SAX()
        configure(handler)
        let parser = XMLParser(data: data)
        parser.delegate = handler
        guard parser.parse() else { throw SpreadsheetError.broken }
    }

    /// Убираем префикс пространства имён: «x:row» → «row».
    private func local(_ name: String) -> String {
        name.firstIndex(of: ":").map { String(name[name.index(after: $0)...]) } ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        onStart(local(elementName), attributeDict)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        onEnd(local(elementName))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { onText(string) }
}

private enum XLSXReader {
    static func read(_ bytes: [UInt8]) throws -> [Sheet] {
        let zip = try ZipReader(bytes)

        // Список листов и их файлы
        guard let workbook = try zip.read("xl/workbook.xml") else { throw SpreadsheetError.notExcel }
        var sheetRefs: [(name: String, rid: String)] = []
        var date1904 = false
        try SAX.parse(workbook) { sax in
            sax.onStart = { name, attrs in
                if name == "sheet" {
                    let rid = attrs.first { $0.key == "r:id" || $0.key.hasSuffix(":id") }?.value ?? ""
                    sheetRefs.append((attrs["name"] ?? "Лист", rid))
                } else if name == "workbookPr", let v = attrs["date1904"] {
                    date1904 = v == "1" || v == "true"
                }
            }
        }

        var targets: [String: String] = [:]
        if let rels = try zip.read("xl/_rels/workbook.xml.rels") {
            try SAX.parse(rels) { sax in
                sax.onStart = { name, attrs in
                    guard name == "Relationship", let id = attrs["Id"], let target = attrs["Target"] else { return }
                    targets[id] = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
                }
            }
        }

        let shared = try sharedStrings(zip)
        let dateStyles = try dateStyleIndexes(zip)
        let dateShift = date1904 ? 1462.0 : 0

        return try sheetRefs.enumerated().compactMap { index, ref in
            let path = targets[ref.rid] ?? "xl/worksheets/sheet\(index + 1).xml"
            guard let data = try zip.read(path) else { return nil }
            return try sheet(data, name: ref.name, shared: shared, dateStyles: dateStyles, dateShift: dateShift)
        }
    }

    private static func sharedStrings(_ zip: ZipReader) throws -> [String] {
        guard let data = try zip.read("xl/sharedStrings.xml") else { return [] }
        var strings: [String] = []
        var current = ""
        var inT = false, inPhonetic = false
        try SAX.parse(data) { sax in
            sax.onStart = { name, _ in
                switch name {
                case "si": current = ""
                case "t": inT = true
                case "rPh": inPhonetic = true
                default: break
                }
            }
            sax.onEnd = { name in
                switch name {
                case "si": strings.append(current)
                case "t": inT = false
                case "rPh": inPhonetic = false
                default: break
                }
            }
            sax.onText = { text in if inT && !inPhonetic { current += text } }
        }
        return strings
    }

    /// Индексы стилей ячеек, у которых формат — дата.
    private static func dateStyleIndexes(_ zip: ZipReader) throws -> Set<Int> {
        guard let data = try zip.read("xl/styles.xml") else { return [] }
        var customFormats: [Int: String] = [:]
        var xfFormats: [Int] = []
        var inCellXfs = false
        try SAX.parse(data) { sax in
            sax.onStart = { name, attrs in
                switch name {
                case "numFmt":
                    if let id = attrs["numFmtId"].flatMap(Int.init) { customFormats[id] = attrs["formatCode"] }
                case "cellXfs": inCellXfs = true
                case "xf" where inCellXfs: xfFormats.append(attrs["numFmtId"].flatMap(Int.init) ?? 0)
                default: break
                }
            }
            sax.onEnd = { name in if name == "cellXfs" { inCellXfs = false } }
        }
        return Set(xfFormats.indices.filter { CellFormat.isDate(formatID: xfFormats[$0], code: customFormats[xfFormats[$0]]) })
    }

    private static func sheet(_ data: Data, name: String, shared: [String], dateStyles: Set<Int>, dateShift: Double) throws -> Sheet {
        var builder = SheetBuilder()
        var row = -1, col = -1
        var type = "", style = 0
        var value = "", inline = ""
        var inV = false, inIs = false, inT = false

        try SAX.parse(data) { sax in
            sax.onStart = { tag, attrs in
                switch tag {
                case "row":
                    row = attrs["r"].flatMap(Int.init).map { $0 - 1 } ?? row + 1
                    col = -1
                case "c":
                    if let ref = attrs["r"], let parsed = reference(ref) {
                        row = parsed.row
                        col = parsed.col
                    } else {
                        col += 1
                    }
                    type = attrs["t"] ?? ""
                    style = attrs["s"].flatMap(Int.init) ?? 0
                    value = ""
                    inline = ""
                case "v": inV = true
                case "is": inIs = true
                case "t": inT = true
                default: break
                }
            }
            sax.onEnd = { tag in
                switch tag {
                case "v": inV = false
                case "is": inIs = false
                case "t": inT = false
                case "c":
                    let cell: Cell
                    switch type {
                    case "s": cell = Int(value).flatMap { shared.indices.contains($0) ? .text(shared[$0]) : nil } ?? .empty
                    case "inlineStr": cell = .text(inline)
                    case "str", "e", "d": cell = .text(value)
                    case "b": cell = .bool(value == "1")
                    default:
                        if let v = Double(value) {
                            cell = dateStyles.contains(style) ? .date(v + dateShift) : .number(v)
                        } else {
                            cell = value.isEmpty ? .empty : .text(value)
                        }
                    }
                    builder.set(row, col, cell)
                default: break
                }
            }
            sax.onText = { text in
                if inV { value += text } else if inIs && inT { inline += text }
            }
        }
        return builder.build(name: name)
    }

    /// «AB12» → строка 11, столбец 27 (с нуля).
    static func reference(_ ref: String) -> (row: Int, col: Int)? {
        var col = 0, row = 0, sawLetter = false, sawDigit = false
        for ch in ref.unicodeScalars {
            switch ch.value {
            case 65...90:
                guard !sawDigit else { return nil }
                col = col * 26 + Int(ch.value - 64)
                sawLetter = true
            case 97...122:
                guard !sawDigit else { return nil }
                col = col * 26 + Int(ch.value - 96)
                sawLetter = true
            case 48...57:
                row = row * 10 + Int(ch.value - 48)
                sawDigit = true
            case 36: continue // «$»
            default: return nil
            }
        }
        guard sawLetter, sawDigit, row > 0 else { return nil }
        return (row - 1, col - 1)
    }
}

// MARK: - XLSX: запись

private enum XLSXWriter {
    static func write(_ sheets: [Sheet], to url: URL) throws {
        var zip = ZipWriter()
        let names = sheetNames(sheets)

        var types = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
        """
        for i in sheets.indices {
            types += "<Override PartName=\"/xl/worksheets/sheet\(i + 1).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        }
        types += "</Types>"
        zip.add("[Content_Types].xml", Data(types.utf8))

        zip.add("_rels/.rels", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\
        </Relationships>
        """.utf8))

        var workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>
        """
        var rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        """
        for i in sheets.indices {
            workbook += "<sheet name=\"\(Spreadsheet.escape(names[i]))\" sheetId=\"\(i + 1)\" r:id=\"rId\(i + 1)\"/>"
            rels += "<Relationship Id=\"rId\(i + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(i + 1).xml\"/>"
        }
        workbook += "</sheets></workbook>"
        rels += "<Relationship Id=\"rId\(sheets.count + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>"
        zip.add("xl/workbook.xml", Data(workbook.utf8))
        zip.add("xl/_rels/workbook.xml.rels", Data(rels.utf8))

        // Стили: 0 — обычный, 1 — дата, 2 — дата и время.
        zip.add("xl/styles.xml", Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
        <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>\
        <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>\
        <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
        <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
        <cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>\
        <xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>\
        <xf numFmtId="22" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>\
        <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>\
        </styleSheet>
        """.utf8))

        for (i, sheet) in sheets.enumerated() {
            zip.add("xl/worksheets/sheet\(i + 1).xml", Data(sheetXML(sheet).utf8))
        }

        do {
            try zip.finish().write(to: url)
        } catch {
            throw ConvertError.cannotWrite
        }
    }

    private static func sheetXML(_ sheet: Sheet) -> String {
        var out = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
        """
        for (r, row) in sheet.rows.enumerated() where !row.allSatisfy(\.isEmpty) {
            out += "<row r=\"\(r + 1)\">"
            for (c, cell) in row.enumerated() {
                let ref = column(c) + String(r + 1)
                switch cell {
                case .empty:
                    continue
                case .text(let s):
                    guard !s.isEmpty else { continue }
                    out += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(Spreadsheet.escape(s))</t></is></c>"
                case .number(let v):
                    out += "<c r=\"\(ref)\"><v>\(v)</v></c>"
                case .date(let v):
                    let style = v.rounded() == v ? 1 : 2
                    out += "<c r=\"\(ref)\" s=\"\(style)\"><v>\(v)</v></c>"
                case .bool(let b):
                    out += "<c r=\"\(ref)\" t=\"b\"><v>\(b ? 1 : 0)</v></c>"
                }
            }
            out += "</row>"
        }
        return out + "</sheetData></worksheet>"
    }

    /// 0 → A, 25 → Z, 26 → AA.
    static func column(_ index: Int) -> String {
        var n = index + 1
        var s = ""
        while n > 0 {
            let rem = (n - 1) % 26
            s = String(UnicodeScalar(UInt8(65 + rem))) + s
            n = (n - 1) / 26
        }
        return s
    }

    /// Excel требует уникальные имена листов до 31 символа без []:*?/\.
    private static func sheetNames(_ sheets: [Sheet]) -> [String] {
        var used = Set<String>()
        return sheets.enumerated().map { index, sheet in
            var base = String(sheet.name.map { "[]:*?/\\".contains($0) ? " " : $0 })
                .trimmingCharacters(in: .whitespaces)
            if base.isEmpty { base = "Лист\(index + 1)" }
            base = String(base.prefix(31))
            var name = base
            var n = 2
            while used.contains(name.lowercased()) {
                let suffix = " \(n)"
                name = String(base.prefix(31 - suffix.count)) + suffix
                n += 1
            }
            used.insert(name.lowercased())
            return name
        }
    }
}

// MARK: - XLS (Excel 97–2003)

/// Контейнер Compound File: внутри XLS лежит «файловая система» с потоком Workbook.
private struct CompoundFile {
    private let b: [UInt8]
    private let sectorSize: Int
    private let miniSectorSize: Int
    private let miniCutoff: Int
    private var fat: [Int] = []
    private var miniFat: [Int] = []
    private var entries: [(name: String, type: UInt8, start: Int, size: Int)] = []

    private static let endOfChain = 0xFFFF_FFFE
    private static let free = 0xFFFF_FFFF

    init(_ bytes: [UInt8]) throws {
        b = bytes
        guard bytes.count >= 512 else { throw SpreadsheetError.broken }
        sectorSize = 1 << Bytes.u16(bytes, 0x1E)
        miniSectorSize = 1 << Bytes.u16(bytes, 0x20)
        miniCutoff = Bytes.u32(bytes, 0x38)
        guard sectorSize == 512 || sectorSize == 4096 else { throw SpreadsheetError.broken }

        let fatCount = Bytes.u32(bytes, 0x2C)
        var fatSectors: [Int] = []
        for i in 0..<109 {
            let s = Bytes.u32(bytes, 0x4C + i * 4)
            if s != Self.free { fatSectors.append(s) }
        }
        var difat = Bytes.u32(bytes, 0x44)
        var hops = 0
        while difat < 0xFFFF_FFFA && hops < Bytes.u32(bytes, 0x48) && fatSectors.count < fatCount {
            let off = (difat + 1) * sectorSize
            for i in 0..<(sectorSize / 4 - 1) {
                let s = Bytes.u32(bytes, off + i * 4)
                if s != Self.free { fatSectors.append(s) }
            }
            difat = Bytes.u32(bytes, off + sectorSize - 4)
            hops += 1
        }
        for s in fatSectors.prefix(fatCount) {
            let off = (s + 1) * sectorSize
            for i in 0..<(sectorSize / 4) { fat.append(Bytes.u32(bytes, off + i * 4)) }
        }

        let miniFatBytes = readChain(Bytes.u32(bytes, 0x3C))
        miniFat = stride(from: 0, to: miniFatBytes.count - 3, by: 4).map { Bytes.u32(miniFatBytes, $0) }

        let dir = readChain(Bytes.u32(bytes, 0x30))
        for e in stride(from: 0, to: dir.count - 127, by: 128) {
            let nameLength = min(Bytes.u16(dir, e + 0x40), 64)
            let units = stride(from: 0, to: max(nameLength - 2, 0), by: 2).map { UInt16(Bytes.u16(dir, e + $0)) }
            entries.append((String(decoding: units, as: UTF16.self), dir[e + 0x42],
                            Bytes.u32(dir, e + 0x74), Bytes.u32(dir, e + 0x78)))
        }
    }

    private func chain(_ start: Int, in table: [Int]) -> [Int] {
        var out: [Int] = []
        var s = start
        while s < 0xFFFF_FFFA, s < table.count, out.count <= table.count {
            out.append(s)
            s = table[s]
        }
        return out
    }

    private func readChain(_ start: Int) -> [UInt8] {
        var out: [UInt8] = []
        for s in chain(start, in: fat) { out += Bytes.slice(b, (s + 1) * sectorSize, sectorSize) }
        return out
    }

    func stream(named names: Set<String>) throws -> [UInt8] {
        guard let entry = entries.first(where: { $0.type == 2 && names.contains($0.name) }) else {
            throw SpreadsheetError.notExcel
        }
        if entry.size >= miniCutoff {
            return Array(readChain(entry.start).prefix(entry.size))
        }
        guard let root = entries.first(where: { $0.type == 5 }) else { throw SpreadsheetError.broken }
        let mini = readChain(root.start)
        var out: [UInt8] = []
        for s in chain(entry.start, in: miniFat) { out += Bytes.slice(mini, s * miniSectorSize, miniSectorSize) }
        return Array(out.prefix(entry.size))
    }
}

/// Читает данные, разбитые на записи CONTINUE: длинные строки в XLS режутся между записями.
private struct SegmentReader {
    private let segments: [[UInt8]]
    private var index = 0
    private var pos = 0

    init(_ segments: [[UInt8]]) { self.segments = segments }

    var isAtEnd: Bool { index >= segments.count || (index == segments.count - 1 && pos >= segments[index].count) }

    /// Строка продолжается в следующей записи — там снова байт с флагами.
    mutating func crossesSegment() -> Bool {
        guard index < segments.count, pos >= segments[index].count, index + 1 < segments.count else { return false }
        index += 1
        pos = 0
        return true
    }

    mutating func byte() -> UInt8 {
        while index < segments.count && pos >= segments[index].count {
            index += 1
            pos = 0
        }
        guard index < segments.count else { return 0 }
        defer { pos += 1 }
        return segments[index][pos]
    }

    mutating func u16() -> Int { Int(byte()) | Int(byte()) << 8 }
    mutating func u32() -> Int { u16() | u16() << 16 }
    mutating func skip(_ n: Int) { for _ in 0..<max(n, 0) { _ = byte() } }
}

private enum XLSReader {
    private struct Record {
        let type: Int
        let data: ArraySlice<UInt8>
    }

    static func read(_ bytes: [UInt8]) throws -> [Sheet] {
        let stream = try CompoundFile(bytes).stream(named: ["Workbook", "Book"])
        let records = parseRecords(stream)

        // Глобальная часть книги: строки, стили, список листов.
        var shared: [String] = []
        var xfFormats: [Int] = []
        var formats: [Int: String] = [:]
        var sheets: [(name: String, offset: Int)] = []
        var dateShift = 0.0

        var i = 0
        globals: while i < records.count {
            let record = records[i].1
            let d = Array(record.data)
            switch record.type {
            case 0x002F:
                throw SpreadsheetError.encrypted
            case 0x00FC:
                var segments = [d]
                while i + 1 < records.count && records[i + 1].1.type == 0x003C {
                    i += 1
                    segments.append(Array(records[i].1.data))
                }
                shared = sst(segments)
            case 0x00E0:
                xfFormats.append(Bytes.u16(d, 2))
            case 0x041E:
                var reader = SegmentReader([Array(d.dropFirst(2))])
                formats[Bytes.u16(d, 0)] = unicodeString(&reader, lengthBytes: 2)
            case 0x0085:
                if d.count > 7 && d[5] == 0 {
                    var reader = SegmentReader([Array(d.dropFirst(6))])
                    sheets.append((unicodeString(&reader, lengthBytes: 1), Bytes.u32(d, 0)))
                }
            case 0x0022:
                if Bytes.u16(d, 0) == 1 { dateShift = 1462 }
            case 0x000A:
                break globals
            default:
                break
            }
            i += 1
        }

        let dateXFs = Set(xfFormats.indices.filter { CellFormat.isDate(formatID: xfFormats[$0], code: formats[xfFormats[$0]]) })
        let byOffset = Dictionary(records.enumerated().map { ($0.element.0, $0.offset) }, uniquingKeysWith: { a, _ in a })

        return sheets.compactMap { sheet in
            guard let start = byOffset[sheet.offset] else { return nil }
            return parseSheet(records, from: start, name: sheet.name, shared: shared, dateXFs: dateXFs, dateShift: dateShift)
        }
    }

    private static func parseRecords(_ s: [UInt8]) -> [(Int, Record)] {
        var out: [(Int, Record)] = []
        var p = 0
        while p + 4 <= s.count {
            let type = Bytes.u16(s, p), length = Bytes.u16(s, p + 2)
            let end = min(p + 4 + length, s.count)
            out.append((p, Record(type: type, data: s[(p + 4)..<end])))
            p = end
        }
        return out
    }

    private static func parseSheet(_ records: [(Int, Record)], from start: Int, name: String, shared: [String],
                                   dateXFs: Set<Int>, dateShift: Double) -> Sheet {
        var builder = SheetBuilder()
        var pendingString: (row: Int, col: Int)?

        func number(_ r: Int, _ c: Int, _ xf: Int, _ v: Double) {
            builder.set(r, c, dateXFs.contains(xf) ? .date(v + dateShift) : .number(v))
        }

        for (_, record) in records[(start + 1)...] {
            let d = Array(record.data)
            switch record.type {
            case 0x000A:
                return builder.build(name: name)
            case 0x00FD: // LABELSST
                let idx = Bytes.u32(d, 6)
                if shared.indices.contains(idx) { builder.set(Bytes.u16(d, 0), Bytes.u16(d, 2), .text(shared[idx])) }
            case 0x0204: // LABEL
                var reader = SegmentReader([Array(d.dropFirst(6))])
                builder.set(Bytes.u16(d, 0), Bytes.u16(d, 2), .text(unicodeString(&reader, lengthBytes: 2)))
            case 0x0203: // NUMBER
                number(Bytes.u16(d, 0), Bytes.u16(d, 2), Bytes.u16(d, 4), Double(bitPattern: Bytes.u64(d, 6)))
            case 0x027E: // RK
                number(Bytes.u16(d, 0), Bytes.u16(d, 2), Bytes.u16(d, 4), rk(Bytes.u32(d, 6)))
            case 0x00BD: // MULRK
                let row = Bytes.u16(d, 0), first = Bytes.u16(d, 2)
                for k in 0..<max((d.count - 6) / 6, 0) {
                    number(row, first + k, Bytes.u16(d, 4 + k * 6), rk(Bytes.u32(d, 6 + k * 6)))
                }
            case 0x0006: // FORMULA — берём последнее посчитанное значение
                let row = Bytes.u16(d, 0), col = Bytes.u16(d, 2)
                if d.count >= 14 && Bytes.u16(d, 12) == 0xFFFF {
                    switch d[6] {
                    case 0: pendingString = (row, col)
                    case 1: builder.set(row, col, .bool(d[8] != 0))
                    case 2: builder.set(row, col, .text(errorText(d[8])))
                    default: break
                    }
                } else {
                    number(row, col, Bytes.u16(d, 4), Double(bitPattern: Bytes.u64(d, 6)))
                }
            case 0x0207: // STRING — текстовый результат формулы
                if let target = pendingString {
                    var reader = SegmentReader([d])
                    builder.set(target.row, target.col, .text(unicodeString(&reader, lengthBytes: 2)))
                    pendingString = nil
                }
            case 0x0205: // BOOLERR
                let row = Bytes.u16(d, 0), col = Bytes.u16(d, 2)
                if d.count >= 8 { builder.set(row, col, d[7] == 0 ? .bool(d[6] != 0) : .text(errorText(d[6]))) }
            default:
                break
            }
        }
        return builder.build(name: name)
    }

    private static func rk(_ v: Int) -> Double {
        let raw = UInt32(truncatingIfNeeded: v)
        var d: Double
        if raw & 2 != 0 {
            d = Double(Int32(bitPattern: raw) >> 2)
        } else {
            d = Double(bitPattern: UInt64(raw & 0xFFFF_FFFC) << 32)
        }
        if raw & 1 != 0 { d /= 100 }
        return d
    }

    private static func errorText(_ code: UInt8) -> String {
        switch code {
        case 0x00: "#NULL!"
        case 0x07: "#DIV/0!"
        case 0x0F: "#VALUE!"
        case 0x17: "#REF!"
        case 0x1D: "#NAME?"
        case 0x24: "#NUM!"
        case 0x2A: "#N/A"
        default: "#ERROR"
        }
    }

    /// Таблица общих строк (SST); строки могут переходить в записи CONTINUE.
    private static func sst(_ segments: [[UInt8]]) -> [String] {
        var reader = SegmentReader(segments)
        reader.skip(4)
        let unique = reader.u32()
        var out: [String] = []
        out.reserveCapacity(min(unique, 1_000_000))
        for _ in 0..<unique {
            if reader.isAtEnd { break }
            out.append(richString(&reader))
        }
        return out
    }

    private static func richString(_ reader: inout SegmentReader) -> String {
        let count = reader.u16()
        let flags = reader.byte()
        let runs = flags & 0x08 != 0 ? reader.u16() : 0
        let ext = flags & 0x04 != 0 ? reader.u32() : 0
        let text = characters(&reader, count: count, wide: flags & 0x01 != 0)
        reader.skip(runs * 4)
        reader.skip(ext)
        return text
    }

    private static func unicodeString(_ reader: inout SegmentReader, lengthBytes: Int) -> String {
        let count = lengthBytes == 1 ? Int(reader.byte()) : reader.u16()
        let flags = reader.byte()
        return characters(&reader, count: count, wide: flags & 0x01 != 0)
    }

    private static func characters(_ reader: inout SegmentReader, count: Int, wide: Bool) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(count)
        var wide = wide
        for _ in 0..<count {
            if reader.crossesSegment() { wide = reader.byte() & 0x01 != 0 }
            units.append(wide ? UInt16(reader.u16()) : UInt16(reader.byte()))
        }
        return String(decoding: units, as: UTF16.self)
    }
}
