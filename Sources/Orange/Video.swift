import AVFoundation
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

    static func edit(_ url: URL, settings s: VideoEditSettings) throws -> URL {
        try blocking {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.noVideo }
            let (natural, preferred, nominalFPS) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let duration = try await asset.load(.duration)
            let range = s.timeRange.intersection(CMTimeRange(start: .zero, duration: duration))
            guard range.duration.seconds > 0 else { throw VideoError.failed("Пустой диапазон обрезки") }

            let (srcExt, srcType) = container(for: url)
            var ext = srcExt, type = srcType
            switch s.format {
            case .source: break
            case .mp4: (ext, type) = ("mp4", .mp4)
            case .mov: (ext, type) = ("mov", .mov)
            }
            let out = Converter.output(for: url, suffix: " Edited", ext: ext)

            let composition = AVMutableComposition()
            guard let videoTrack = composition.addMutableTrack(withMediaType: .video,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw VideoError.failed(nil)
            }
            try videoTrack.insertTimeRange(range, of: track, at: .zero)
            if !s.mute {
                for source in try await asset.loadTracks(withMediaType: .audio) {
                    guard let copy = composition.addMutableTrack(withMediaType: .audio,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                    try? copy.insertTimeRange(range, of: source, at: .zero)
                }
            }

            let oriented = VideoGeometry.oriented(natural: natural, preferred: preferred, quarterTurns: s.quarterTurns,
                                                  flipH: s.flipH, flipV: s.flipV)
            let frame = CGRect(origin: .zero, size: oriented.size)
            var crop = CGRect(x: s.crop.minX.rounded(), y: s.crop.minY.rounded(),
                              width: s.crop.width.rounded(), height: s.crop.height.rounded()).intersection(frame)
            if crop.isNull || crop.width < 2 || crop.height < 2 { crop = frame }
            let scale = VideoGeometry.scale(for: crop.size, maxShortSide: s.maxShortSide)

            if crop == frame, !s.hasOrientationChange, scale >= 0.9999 {
                videoTrack.preferredTransform = preferred
                // MP4 с не-H.264 переупаковывать без перекодирования нельзя.
                let h264 = try await videoCodecs(asset).allSatisfy { $0 == kCMVideoCodecType_H264 }
                var presets = [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
                if type == .mp4, !h264 { presets.removeFirst() }
                var failure: Error = VideoError.failed(nil)
                for preset in presets {
                    do {
                        try await export(composition, preset: preset, to: out, type: type)
                        return out
                    } catch {
                        failure = error
                    }
                }
                throw failure
            }

            let render = VideoGeometry.renderSize(for: crop.size, scale: scale)
            let transform = oriented.transform
                .concatenating(CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .concatenating(CGAffineTransform(scaleX: render.width / crop.width, y: render.height / crop.height))

            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layer.setTransform(transform, at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
            instruction.layerInstructions = [layer]
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = render
            videoComposition.frameDuration = CMTime(value: 1, timescale: nominalFPS > 0 ? Int32(nominalFPS.rounded()) : 30)
            videoComposition.instructions = [instruction]

            try await export(composition, preset: AVAssetExportPresetHighestQuality, to: out, type: type,
                             videoComposition: videoComposition)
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
                               timeRange: CMTimeRange? = nil, videoComposition: AVVideoComposition? = nil) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VideoError.failed(nil)
        }
        session.outputURL = url
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        if let timeRange { session.timeRange = timeRange }
        if let videoComposition { session.videoComposition = videoComposition }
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

// MARK: - Правки видео

struct VideoEditSettings {
    enum Format { case source, mp4, mov }

    var timeRange: CMTimeRange
    /// Рамка в пикселях ориентированного кадра, начало — левый верхний угол.
    var crop: CGRect
    var quarterTurns = 0
    var flipH = false
    var flipV = false
    var maxShortSide: CGFloat?
    var mute = false
    var format: Format = .source

    var hasOrientationChange: Bool { quarterTurns % 4 != 0 || flipH || flipV }
}

/// Геометрия кадра — одна на превью и экспорт.
enum VideoGeometry {
    /// natural → preferredTransform → поворот и отражение, каждый раз с возвратом в (0,0).
    static func oriented(natural: CGSize, preferred: CGAffineTransform, quarterTurns: Int,
                         flipH: Bool, flipV: Bool) -> (transform: CGAffineTransform, size: CGSize) {
        var t = normalized(preferred, size: natural)
        let turns = ((quarterTurns % 4) + 4) % 4
        if turns != 0 { t = t.concatenating(CGAffineTransform(rotationAngle: CGFloat(turns) * .pi / 2)) }
        if flipH { t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
        if flipV { t = t.concatenating(CGAffineTransform(scaleX: 1, y: -1)) }
        t = normalized(t, size: natural)
        let size = CGRect(origin: .zero, size: natural).applying(t).size
        return (t, CGSize(width: size.width.rounded(), height: size.height.rounded()))
    }

    private static func normalized(_ t: CGAffineTransform, size: CGSize) -> CGAffineTransform {
        let rect = CGRect(origin: .zero, size: size).applying(t)
        return t.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    /// Масштаб по короткой стороне; только уменьшение.
    static func scale(for size: CGSize, maxShortSide: CGFloat?) -> CGFloat {
        guard let maxShortSide, size.width > 0, size.height > 0 else { return 1 }
        return min(1, maxShortSide / min(size.width, size.height))
    }

    /// Размер кадра на выходе: чётные числа, как требуют кодеки.
    static func renderSize(for size: CGSize, scale: CGFloat) -> CGSize {
        func even(_ v: CGFloat) -> CGFloat { max(2, (v * scale / 2).rounded() * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }
}
