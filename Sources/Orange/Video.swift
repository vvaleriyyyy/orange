import AVFoundation
import AVKit
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum VideoError: LocalizedError {
    case noAudio, noVideo, failed(String?)

    var errorDescription: String? {
        switch self {
        case .noAudio: "В видео нет звука"
        case .noVideo: "В файле нет видеодорожки"
        case .failed(let reason): reason ?? "Не удалось обработать видео"
        }
    }
}

/// Видео — только встроенный движок macOS (AVFoundation), без сторонних программ.
enum Video {
    /// Форматы, которые AVFoundation читает сам.
    static let extensions: Set<String> = ["mov", "mp4", "m4v", "3gp", "3g2"]

    static func run(_ action: RingAction, url: URL) throws -> ConvertResult {
        try blocking { try await process(action, url: url) }
    }

    static func trim(_ url: URL, range: CMTimeRange) throws -> URL {
        try blocking {
            let (ext, type) = container(for: url)
            let out = Converter.output(for: url, suffix: " Trimmed", ext: ext)
            try await export(AVURLAsset(url: url), preset: AVAssetExportPresetPassthrough, to: out, type: type, timeRange: range)
            return out
        }
    }

    // MARK: - Действия

    private static func process(_ action: RingAction, url: URL) async throws -> ConvertResult {
        let asset = AVURLAsset(url: url)
        switch action {
        case .convert(.mp4), .convert(.mov):
            guard case .convert(let format) = action else { throw ConvertError.unsupported }
            return ConvertResult(outputs: [try await changeContainer(asset, url: url, to: format)])
        case .convert(.gif):
            return try await gif(asset, url: url)
        case .compress:
            return try await compress(asset, url: url)
        case .extractAudio:
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw VideoError.noAudio }
            let out = Converter.output(for: url, ext: "m4a")
            try await export(asset, preset: AVAssetExportPresetAppleM4A, to: out, type: .m4a)
            return ConvertResult(outputs: [out])
        case .frame:
            return ConvertResult(outputs: [try await frame(asset, url: url)])
        case .mute:
            return ConvertResult(outputs: [try await mute(asset, url: url)])
        default:
            throw ConvertError.unsupported
        }
    }

    /// MOV ↔ MP4. Сначала пробуем без перекодирования (быстро и без потерь).
    /// Для MP4 важна совместимость, поэтому всё, что не H.264, перекодируем.
    private static func changeContainer(_ asset: AVURLAsset, url: URL, to format: OutputFormat) async throws -> URL {
        let type: AVFileType = format == .mp4 ? .mp4 : .mov
        let out = Converter.output(for: url, ext: format.rawValue)
        let codecs = try await videoCodecs(asset)
        if format == .mov || codecs.allSatisfy({ $0 == kCMVideoCodecType_H264 }) {
            if (try? await export(asset, preset: AVAssetExportPresetPassthrough, to: out, type: type)) != nil {
                return out
            }
        }
        try await export(asset, preset: AVAssetExportPresetHighestQuality, to: out, type: type)
        return out
    }

    private static func compress(_ asset: AVURLAsset, url: URL) async throws -> ConvertResult {
        let out = Converter.output(for: url, suffix: " Compressed", ext: "mp4")
        // HEVC не больше 1080p: заметно легче, качество почти то же.
        try await export(asset, preset: AVAssetExportPresetHEVC1920x1080, to: out, type: .mp4)
        let before = Converter.fileSize(url), after = Converter.fileSize(out)
        guard after < before else {
            try? FileManager.default.removeItem(at: out)
            throw ConvertError.notSmaller
        }
        let fmt = ByteCountFormatter()
        return ConvertResult(outputs: [out], note: "\(fmt.string(fromByteCount: before)) → \(fmt.string(fromByteCount: after))")
    }

    /// GIF: 12 кадров в секунду, до 480 px, не длиннее 15 секунд.
    private static func gif(_ asset: AVURLAsset, url: URL) async throws -> ConvertResult {
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw VideoError.noVideo }
        let duration = try await asset.load(.duration).seconds
        let fps = 12.0, maxLength = 15.0
        let count = max(Int(min(duration, maxLength) * fps), 1)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let tolerance = CMTime(seconds: 0.5 / fps, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let out = Converter.output(for: url, ext: "gif")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw ConvertError.cannotWrite
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: 1 / fps,
            kCGImagePropertyGIFUnclampedDelayTime: 1 / fps,
        ]] as CFDictionary

        for i in 0..<count {
            let (image, _) = try await generator.image(at: CMTime(seconds: Double(i) / fps, preferredTimescale: 600))
            CGImageDestinationAddImage(dest, image, frameProps)
        }
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: out)
            throw ConvertError.cannotWrite
        }
        return ConvertResult(outputs: [out], note: duration > maxLength ? "Взяты первые 15 секунд" : nil)
    }

    private static func frame(_ asset: AVURLAsset, url: URL) async throws -> URL {
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw VideoError.noVideo }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: .zero)
        let out = Converter.output(for: url, suffix: " Frame", ext: "jpg")
        try Converter.writeImage(image, properties: [:], format: .jpg, to: out, quality: 0.92)
        return out
    }

    /// Копирует только видеодорожки, без перекодирования.
    private static func mute(_ asset: AVURLAsset, url: URL) async throws -> URL {
        let composition = AVMutableComposition()
        let duration = try await asset.load(.duration)
        for track in try await asset.loadTracks(withMediaType: .video) {
            guard let copy = composition.addMutableTrack(withMediaType: .video,
                                                         preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try copy.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
            copy.preferredTransform = try await track.load(.preferredTransform)
        }
        guard !composition.tracks.isEmpty else { throw VideoError.noVideo }

        let (ext, type) = container(for: url)
        let out = Converter.output(for: url, suffix: " Muted", ext: ext)
        try await export(composition, preset: AVAssetExportPresetPassthrough, to: out, type: type)
        return out
    }

    // MARK: - Общее

    private static func container(for url: URL) -> (String, AVFileType) {
        url.pathExtension.lowercased() == "mov" ? ("mov", .mov) : ("mp4", .mp4)
    }

    private static func videoCodecs(_ asset: AVAsset) async throws -> [FourCharCode] {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { throw VideoError.noVideo }
        var codecs: [FourCharCode] = []
        for track in tracks {
            for description in try await track.load(.formatDescriptions) {
                codecs.append(CMFormatDescriptionGetMediaSubType(description))
            }
        }
        return codecs
    }

    private static func export(_ asset: AVAsset, preset: String, to url: URL, type: AVFileType,
                               timeRange: CMTimeRange? = nil) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VideoError.failed(nil)
        }
        session.outputURL = url
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        if let timeRange { session.timeRange = timeRange }
        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw VideoError.failed(session.error?.localizedDescription)
        }
    }

    /// Converter синхронный и работает в фоновой очереди — ждём async-код здесь.
    private static func blocking<T>(_ operation: @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<T, Error>!
        Task.detached {
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return try result.get()
    }
}

// MARK: - Окно обрезки видео

/// Встроенный в macOS интерфейс обрезки — тот же, что в QuickTime.
final class TrimWindowController: NSWindowController, NSWindowDelegate {
    private static var live: [TrimWindowController] = []

    private let url: URL
    private let playerView = AVPlayerView()
    private var attempts = 0

    static func show(url: URL) {
        let controller = TrimWindowController(url: url)
        live.append(controller)
        controller.window?.center()
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.beginTrimming()
    }

    private init(url: URL) {
        self.url = url
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Обрезка — \(url.lastPathComponent)"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.bg)
        window.minSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        playerView.player = AVPlayer(url: url)
        playerView.controlsStyle = .inline
        window.contentView = playerView
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Плееру нужно мгновение, чтобы загрузить видео, — ждём готовности.
    private func beginTrimming() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.window?.isVisible == true else { return }
            guard self.playerView.canBeginTrimming else {
                self.attempts += 1
                if self.attempts < 20 {
                    self.beginTrimming()
                } else {
                    Toast.shared.show("Не получилось", detail: "Это видео нельзя обрезать", isError: true)
                    self.close()
                }
                return
            }
            self.playerView.beginTrimming { [weak self] result in
                guard let self else { return }
                if result == .okButton { self.export() } else { self.close() }
            }
        }
    }

    private func export() {
        guard let item = playerView.player?.currentItem else { return close() }
        let start = item.reversePlaybackEndTime.isValid ? item.reversePlaybackEndTime : .zero
        let end = item.forwardPlaybackEndTime.isValid ? item.forwardPlaybackEndTime : item.duration
        let range = CMTimeRange(start: start, end: end)
        let url = self.url
        playerView.player?.pause()
        close()

        Toast.shared.show("Обрезаю видео…", detail: url.lastPathComponent, busy: true)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Video.trim(url, range: range) }
            DispatchQueue.main.async {
                switch result {
                case .success(let out):
                    Toast.shared.show("Готово: \(out.lastPathComponent)", detail: "Нажми, чтобы показать в Finder", reveal: [out])
                case .failure(let error):
                    Toast.shared.show("Не получилось", detail: error.localizedDescription, isError: true)
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        playerView.player?.pause()
        Self.live.removeAll { $0 === self }
    }
}
