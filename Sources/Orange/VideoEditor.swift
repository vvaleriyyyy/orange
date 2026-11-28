import AVFoundation
import AppKit
import SwiftUI

// MARK: - Модель

private enum CropEdge: CaseIterable {
    case left, right, top, bottom

    func point(in r: CGRect) -> CGPoint {
        switch self {
        case .left: CGPoint(x: r.minX, y: r.midY)
        case .right: CGPoint(x: r.maxX, y: r.midY)
        case .top: CGPoint(x: r.midX, y: r.minY)
        case .bottom: CGPoint(x: r.midX, y: r.maxY)
        }
    }

    var isVertical: Bool { self == .left || self == .right }
}

@MainActor
final class VideoEditorModel: ObservableObject {
    static let thumbnailCount = 12

    let duration: Double
    private let durationTime: CMTime
    let hasAudio: Bool
    let player: AVPlayer

    @Published private(set) var orientedSize: CGSize
    @Published private(set) var quarterTurns = 0
    @Published private(set) var flipH = false
    @Published private(set) var flipV = false
    /// Рамка в пикселях ориентированного кадра, начало — левый верхний угол.
    @Published var crop: CGRect
    @Published var ratio: CropRatio = .free
    @Published var start = 0.0
    @Published var end: Double
    @Published var current = 0.0
    @Published private(set) var isPlaying = false
    @Published var maxShortSide: CGFloat?
    @Published var mute = false
    @Published var format: VideoEditSettings.Format = .source
    @Published private(set) var thumbnails: [CGImage?] = Array(repeating: nil, count: thumbnailCount)

    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let natural: CGSize
    private let preferred: CGAffineTransform
    private let frameRate: Int32
    private let item: AVPlayerItem
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var thumbTask: Task<Void, Never>?
    private var generator: AVAssetImageGenerator?
    private var lastLoop = Date.distantPast

    private let minLength = 0.1
    private let minSide: CGFloat = 16

    static func load(url: URL) async throws -> VideoEditorModel {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.noVideo }
        let (natural, preferred, fps) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let durationTime = try await asset.load(.duration)
        let duration = durationTime.seconds
        let hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        guard duration.isFinite, duration > 0, natural.width > 0, natural.height > 0 else {
            throw VideoError.failed("Не удалось прочитать видео")
        }
        return VideoEditorModel(asset: asset, track: track, natural: natural, preferred: preferred,
                                fps: fps, duration: duration, durationTime: durationTime, hasAudio: hasAudio)
    }

    private init(asset: AVURLAsset, track: AVAssetTrack, natural: CGSize, preferred: CGAffineTransform,
                 fps: Float, duration: Double, durationTime: CMTime, hasAudio: Bool) {
        self.asset = asset
        self.track = track
        self.natural = natural
        self.preferred = preferred
        self.frameRate = fps > 0 ? Int32(fps.rounded()) : 30
        self.duration = duration
        self.durationTime = durationTime
        self.hasAudio = hasAudio
        self.end = duration
        let size = VideoGeometry.oriented(natural: natural, preferred: preferred, quarterTurns: 0,
                                          flipH: false, flipV: false).size
        self.orientedSize = size
        self.crop = CGRect(origin: .zero, size: size)
        self.item = AVPlayerItem(asset: asset)
        self.player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        applyPreviewComposition()

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.loop() }
        }
        loadThumbnails()
    }

    func teardown() {
        player.pause()
        isPlaying = false
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        thumbTask?.cancel()
        generator?.cancelAllCGImageGeneration()
    }

    // MARK: Воспроизведение

    func togglePlay() {
        if isPlaying {
            pause()
        } else {
            if current < start || current >= end - 0.05 { seek(start) }
            player.play()
            isPlaying = true
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(_ time: Double) {
        let t = min(max(time, 0), duration)
        current = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func tick(_ seconds: Double) {
        guard isPlaying, seconds.isFinite else { return }
        if seconds >= end - 0.02 {
            loop()
        } else {
            current = seconds
        }
    }

    /// Дошли до конца диапазона — возвращаемся к началу, не прерывая воспроизведения.
    private func loop() {
        guard Date().timeIntervalSince(lastLoop) > 0.15 else { return }
        lastLoop = Date()
        seek(start)
        if isPlaying { player.play() }
    }

    // MARK: Диапазон

    func setStart(_ time: Double) {
        start = min(max(time, 0), max(end - min(minLength, duration), 0))
        if current < start { seek(start) }
    }

    func setEnd(_ time: Double) {
        end = max(min(time, duration), min(start + minLength, duration))
        if current > end { seek(end) }
    }

    // MARK: Ориентация

    func rotate(clockwise: Bool) {
        var step = clockwise ? 1 : -1
        // Отражение применяется после поворота, поэтому на зеркальной картинке направление обратное.
        if flipH != flipV { step = -step }
        quarterTurns = ((quarterTurns + step) % 4 + 4) % 4
        orientationChanged()
        ratio = .free
        crop = CGRect(origin: .zero, size: orientedSize)
    }

    func flip(horizontal: Bool) {
        if horizontal {
            flipH.toggle()
            crop.origin.x = orientedSize.width - crop.maxX
        } else {
            flipV.toggle()
            crop.origin.y = orientedSize.height - crop.maxY
        }
        orientationChanged()
    }

    private func orientationChanged() {
        orientedSize = geometry.size
        applyPreviewComposition()
    }

    private var geometry: (transform: CGAffineTransform, size: CGSize) {
        VideoGeometry.oriented(natural: natural, preferred: preferred, quarterTurns: quarterTurns,
                               flipH: flipH, flipV: flipV)
    }

    /// В превью только поворот/отражение, без кропа.
    private func applyPreviewComposition() {
        let g = geometry
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(g.transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = g.size
        composition.frameDuration = CMTime(value: 1, timescale: frameRate)
        composition.instructions = [instruction]
        item.videoComposition = composition
    }

    // MARK: Кроп

    private var bounds: CGRect { CGRect(origin: .zero, size: orientedSize) }
    private var side: CGFloat { min(minSide, orientedSize.width, orientedSize.height) }

    func resetCrop() {
        ratio = .free
        crop = bounds
    }

    /// Самая большая рамка нужных пропорций по центру кадра.
    func applyRatio(_ r: CropRatio) {
        ratio = r
        guard let v = r.value else { return }
        var w = bounds.width, h = w / v
        if h > bounds.height {
            h = bounds.height
            w = h * v
        }
        crop = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    func setX(_ v: CGFloat) { crop.origin.x = min(max(v, 0), bounds.width - crop.width) }
    func setY(_ v: CGFloat) { crop.origin.y = min(max(v, 0), bounds.height - crop.height) }

    func setWidth(_ v: CGFloat) {
        var w = min(max(v, side), bounds.width - crop.minX)
        var h = crop.height
        if let r = ratio.value {
            h = w / r
            if crop.minY + h > bounds.height {
                h = bounds.height - crop.minY
                w = h * r
            }
        }
        crop.size = CGSize(width: w, height: h)
    }

    func setHeight(_ v: CGFloat) {
        var h = min(max(v, side), bounds.height - crop.minY)
        var w = crop.width
        if let r = ratio.value {
            w = h * r
            if crop.minX + w > bounds.width {
                w = bounds.width - crop.minX
                h = w / r
            }
        }
        crop.size = CGSize(width: w, height: h)
    }

    func moveCrop(from start: CGRect, by d: CGSize) {
        var r = start
        r.origin.x = min(max(start.minX + d.width, 0), bounds.width - r.width)
        r.origin.y = min(max(start.minY + d.height, 0), bounds.height - r.height)
        crop = r
    }

    func dragCorner(_ corner: Corner, from start: CGRect, by d: CGSize) {
        let anchor = corner.opposite.point(in: start)
        var p = corner.point(in: start)
        p.x = min(max(p.x + d.width, 0), bounds.width)
        p.y = min(max(p.y + d.height, 0), bounds.height)

        var w = abs(p.x - anchor.x), h = abs(p.y - anchor.y)
        if let r = ratio.value {
            if w / max(h, 1) > r { w = h * r } else { h = w / r }
        }
        w = max(w, side)
        h = max(h, side)
        let x = p.x < anchor.x ? anchor.x - w : anchor.x
        let y = p.y < anchor.y ? anchor.y - h : anchor.y
        crop = CGRect(x: x, y: y, width: w, height: h).intersection(bounds)
    }

    fileprivate func dragEdge(_ edge: CropEdge, from start: CGRect, by d: CGSize) {
        var r = start
        switch edge {
        case .left:
            let x = min(max(start.minX + d.width, 0), start.maxX - side)
            r.origin.x = x
            r.size.width = start.maxX - x
        case .right:
            r.size.width = min(max(start.maxX + d.width, start.minX + side), bounds.width) - start.minX
        case .top:
            let y = min(max(start.minY + d.height, 0), start.maxY - side)
            r.origin.y = y
            r.size.height = start.maxY - y
        case .bottom:
            r.size.height = min(max(start.maxY + d.height, start.minY + side), bounds.height) - start.minY
        }
        if let ratio = ratio.value {
            if edge.isVertical {
                var h = min(max(r.width / ratio, side), bounds.height)
                var w = h * ratio
                if w > r.width { w = r.width; h = w / ratio }
                if edge == .left { r.origin.x = r.maxX - w }
                r.size = CGSize(width: w, height: h)
                r.origin.y = min(max(start.midY - h / 2, 0), bounds.height - h)
            } else {
                var w = min(max(r.height * ratio, side), bounds.width)
                var h = w / ratio
                if h > r.height { h = r.height; w = h * ratio }
                if edge == .top { r.origin.y = r.maxY - h }
                r.size = CGSize(width: w, height: h)
                r.origin.x = min(max(start.midX - w / 2, 0), bounds.width - w)
            }
        }
        crop = r.intersection(bounds)
    }

    // MARK: Результат

    var settings: VideoEditSettings {
        let timescale: CMTimeScale = 600
        let from = CMTime(seconds: start, preferredTimescale: timescale)
        let to = end >= duration - 0.001 ? durationTime : CMTime(seconds: end, preferredTimescale: timescale)
        return VideoEditSettings(timeRange: CMTimeRange(start: from, end: to), crop: crop, quarterTurns: quarterTurns,
                                 flipH: flipH, flipV: flipV, maxShortSide: maxShortSide, mute: hasAudio && mute, format: format)
    }

    /// Размер кадра на выходе — по тем же правилам, что и при экспорте.
    var outputSize: CGSize {
        let c = CGRect(x: crop.minX.rounded(), y: crop.minY.rounded(),
                       width: max(crop.width.rounded(), 2), height: max(crop.height.rounded(), 2))
        let scale = VideoGeometry.scale(for: c.size, maxShortSide: maxShortSide)
        let full = c.width >= orientedSize.width && c.height >= orientedSize.height
        if full, quarterTurns == 0, !flipH, !flipV, scale >= 0.9999 { return c.size }
        return VideoGeometry.renderSize(for: c.size, scale: scale)
    }

    // MARK: Миниатюры

    private func loadThumbnails() {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        self.generator = generator

        let count = Self.thumbnailCount
        let times = (0..<count).map {
            CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600)
        }
        thumbTask = Task { [weak self] in
            for await result in generator.images(for: times) {
                guard let self, !Task.isCancelled else { return }
                if let image = try? result.image, let i = times.firstIndex(of: result.requestedTime) {
                    self.thumbnails[i] = image
                }
            }
        }
    }
}

// MARK: - Превью

private final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        layer = playerLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

private struct VideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? PlayerLayerView, view.playerLayer.player !== player else { return }
        view.playerLayer.player = player
    }
}

// MARK: - Оверлей кропа

private struct CropOverlay: View {
    @ObservedObject var model: VideoEditorModel
    @State private var dragStart: CGRect?

    var body: some View {
        GeometryReader { geo in
            let size = model.orientedSize
            let s = min(geo.size.width / max(size.width, 1), geo.size.height / max(size.height, 1))
            let disp = CGSize(width: size.width * s, height: size.height * s)
            let o = CGPoint(x: (geo.size.width - disp.width) / 2, y: (geo.size.height - disp.height) / 2)
            let c = model.crop
            let vr = CGRect(x: o.x + c.minX * s, y: o.y + c.minY * s, width: c.width * s, height: c.height * s)

            ZStack {
                Path { p in
                    p.addRect(CGRect(origin: o, size: disp))
                    p.addRect(vr)
                }
                .fill(Color.black.opacity(0.62), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Path { p in
                    for i in 1...2 {
                        let x = vr.minX + vr.width * CGFloat(i) / 3
                        let y = vr.minY + vr.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: vr.minY)); p.addLine(to: CGPoint(x: x, y: vr.maxY))
                        p.move(to: CGPoint(x: vr.minX, y: y)); p.addLine(to: CGPoint(x: vr.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.22), lineWidth: 0.5)
                .allowsHitTesting(false)

                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: vr.width, height: vr.height)
                    .position(x: vr.midX, y: vr.midY)
                    .gesture(drag(scale: s) { model.moveCrop(from: $0, by: $1) })

                Rectangle()
                    .stroke(Theme.red, lineWidth: 1.5)
                    .frame(width: vr.width, height: vr.height)
                    .position(x: vr.midX, y: vr.midY)
                    .shadow(color: Theme.red.opacity(0.6), radius: 6)
                    .allowsHitTesting(false)

                ForEach(CropEdge.allCases, id: \.self) { edge in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.red)
                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.white, lineWidth: 1))
                        .frame(width: edge.isVertical ? 6 : 20, height: edge.isVertical ? 20 : 6)
                        .padding(8)
                        .contentShape(Rectangle())
                        .position(edge.point(in: vr))
                        .gesture(drag(scale: s) { model.dragEdge(edge, from: $0, by: $1) })
                }

                ForEach(Corner.allCases, id: \.self) { corner in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.red)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white, lineWidth: 1.5))
                        .frame(width: 14, height: 14)
                        .padding(8)
                        .contentShape(Rectangle())
                        .position(corner.point(in: vr))
                        .gesture(drag(scale: s) { model.dragCorner(corner, from: $0, by: $1) })
                }
            }
        }
    }

    /// Жест, который передаёт исходную рамку и смещение в пикселях кадра.
    private func drag(scale s: CGFloat, _ apply: @escaping (CGRect, CGSize) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? model.crop
                if dragStart == nil { dragStart = start }
                apply(start, CGSize(width: v.translation.width / s, height: v.translation.height / s))
            }
            .onEnded { _ in dragStart = nil }
    }
}

// MARK: - Таймлайн

private enum TimeText {
    static func format(_ t: Double) -> String {
        let ms = Int((max(t, 0) * 1000).rounded())
        return String(format: "%d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000)
    }

    /// Понимает "м:сс.мс", "м:сс" и просто секунды.
    static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        switch parts.count {
        case 1: return Double(parts[0])
        case 2:
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        default: return nil
        }
    }
}

private struct TrimTimeline: View {
    @ObservedObject var model: VideoEditorModel

    private let stripHeight: CGFloat = 56
    private let handleWidth: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let xs = position(model.start, in: w), xe = position(model.end, in: w), xc = position(model.current, in: w)
            let count = model.thumbnails.count

            ZStack {
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { i in
                        Group {
                            if let image = model.thumbnails[i] {
                                Image(decorative: image, scale: 1).resizable().scaledToFill()
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: w / CGFloat(count), height: stripHeight)
                        .clipped()
                    }
                }
                .frame(width: w, height: stripHeight)
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .position(x: w / 2, y: stripHeight / 2)

                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: w, height: stripHeight)
                    .position(x: w / 2, y: stripHeight / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                        .onChanged { model.seek(time(at: $0.location.x, in: w)) })

                Group {
                    Rectangle().fill(Color.black.opacity(0.62))
                        .frame(width: xs, height: stripHeight)
                        .position(x: xs / 2, y: stripHeight / 2)
                    Rectangle().fill(Color.black.opacity(0.62))
                        .frame(width: max(w - xe, 0), height: stripHeight)
                        .position(x: xe + max(w - xe, 0) / 2, y: stripHeight / 2)
                    Rectangle().stroke(Theme.red, lineWidth: 2)
                        .frame(width: max(xe - xs, 0), height: stripHeight)
                        .position(x: (xs + xe) / 2, y: stripHeight / 2)
                }
                .allowsHitTesting(false)

                handle
                    .position(x: xs - handleWidth / 2, y: stripHeight / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                        .onChanged { model.setStart(time(at: $0.location.x + handleWidth / 2, in: w)) })
                handle
                    .position(x: xe + handleWidth / 2, y: stripHeight / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                        .onChanged { model.setEnd(time(at: $0.location.x - handleWidth / 2, in: w)) })

                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: stripHeight + 10)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .position(x: xc, y: stripHeight / 2)
                    .allowsHitTesting(false)
            }
            .frame(width: w, height: stripHeight)
            .coordinateSpace(name: "timeline")
        }
        .frame(height: stripHeight)
        .padding(.horizontal, handleWidth)
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Theme.red)
            .overlay(Capsule().fill(Color.white.opacity(0.85)).frame(width: 2, height: 18))
            .frame(width: handleWidth, height: stripHeight + 6)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
    }

    private func position(_ t: Double, in width: CGFloat) -> CGFloat {
        model.duration > 0 ? CGFloat(min(max(t / model.duration, 0), 1)) * width : 0
    }

    private func time(at x: CGFloat, in width: CGFloat) -> Double {
        width > 0 ? Double(min(max(x / width, 0), 1)) * model.duration : 0
    }
}

private struct TimeField: View {
    let label: String
    let value: Double
    let onCommit: (Double) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.muted)
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
                .frame(width: 76)
                .focused($focused)
                .onSubmit(commit)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Theme.red : Theme.stroke))
        .onAppear { text = TimeText.format(value) }
        .onChange(of: value) { _, new in text = TimeText.format(new) }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
    }

    private func commit() {
        if let t = TimeText.parse(text) { onCommit(t) }
        text = TimeText.format(value)
    }
}

// MARK: - Вёрстка

private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (frames, CGSize(width: maxX, height: y + rowHeight))
    }
}

private struct ToolButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.stroke))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Редактор

struct VideoEditorView: View {
    @ObservedObject var model: VideoEditorModel
    let fileName: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Редактор видео")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.text)
                Text(fileName)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 14)

            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    VideoPlayerView(player: model.player)
                    CropOverlay(model: model)
                }
                .padding(14)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))

                panel
            }
            .padding(.horizontal, 22)

            VStack(spacing: 12) {
                TrimTimeline(model: model)
                transport
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)

            HStack(spacing: 10) {
                Spacer()
                Button("Отмена", action: onCancel)
                    .buttonStyle(SecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить", action: onSave)
                    .buttonStyle(PrimaryButtonStyle())
                    // Не Enter: им подтверждают ввод в полях, а не сохраняют всё видео.
                    .keyboardShortcut("s", modifiers: .command)
                    .help("Сохранить (⌘S)")
            }
            .padding(22)
        }
        .background(Theme.bg)
    }

    // MARK: Панель

    private var panel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                cropSection
                rotateSection
                sizeSection
                audioSection
                formatSection
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 296)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .tracking(1)
            .foregroundStyle(Theme.muted)
    }

    private var cropSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption("КРОП")
            FlowLayout {
                ForEach(CropRatio.allCases) { r in
                    PillButton(title: r.title, selected: model.ratio == r) { model.applyRatio(r) }
                }
            }
            HStack(spacing: 8) {
                numberField("X", Binding(get: { Int(model.crop.minX.rounded()) }, set: { model.setX(CGFloat($0)) }))
                numberField("Y", Binding(get: { Int(model.crop.minY.rounded()) }, set: { model.setY(CGFloat($0)) }))
            }
            HStack(spacing: 8) {
                numberField("Ш", Binding(get: { Int(model.crop.width.rounded()) }, set: { model.setWidth(CGFloat($0)) }))
                numberField("В", Binding(get: { Int(model.crop.height.rounded()) }, set: { model.setHeight(CGFloat($0)) }))
            }
            Button("Сбросить кроп") { model.resetCrop() }
                .buttonStyle(ToolButtonStyle())
        }
    }

    private func numberField(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.muted)
            TextField("", value: value, format: .number.grouping(.never))
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.stroke))
    }

    private var rotateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption("ПОВОРОТ")
            HStack(spacing: 8) {
                Button { model.rotate(clockwise: false) } label: { Label("90°", systemImage: "rotate.left") }
                    .buttonStyle(ToolButtonStyle())
                Button { model.rotate(clockwise: true) } label: { Label("90°", systemImage: "rotate.right") }
                    .buttonStyle(ToolButtonStyle())
            }
            HStack(spacing: 8) {
                Button { model.flip(horizontal: true) } label: {
                    Label("Отразить", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .buttonStyle(ToolButtonStyle())
                Button { model.flip(horizontal: false) } label: {
                    Label("Отразить", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                }
                .buttonStyle(ToolButtonStyle())
            }
        }
    }

    private var sizeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption("РАЗМЕР НА ВЫХОДЕ")
            FlowLayout {
                PillButton(title: "Оригинал", selected: model.maxShortSide == nil) { model.maxShortSide = nil }
                ForEach([1080, 720, 480], id: \.self) { side in
                    PillButton(title: "\(side)p", selected: model.maxShortSide == CGFloat(side)) {
                        model.maxShortSide = CGFloat(side)
                    }
                }
            }
            let out = model.outputSize
            Text("\(Int(out.width))×\(Int(out.height))")
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
        }
    }

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption("ЗВУК")
            if model.hasAudio {
                PillButton(title: "Без звука", selected: model.mute) { model.mute.toggle() }
            } else {
                Text("В видео нет звука")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption("ФОРМАТ")
            FlowLayout {
                PillButton(title: "Как исходник", selected: model.format == .source) { model.format = .source }
                PillButton(title: "MP4", selected: model.format == .mp4) { model.format = .mp4 }
                PillButton(title: "MOV", selected: model.format == .mov) { model.format = .mov }
            }
        }
    }

    // MARK: Управление временем

    private var transport: some View {
        HStack(spacing: 10) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Theme.red, in: Circle())
            }
            .buttonStyle(.plain)

            Text(TimeText.format(model.current))
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
                .frame(width: 70, alignment: .leading)

            Spacer(minLength: 8)

            TimeField(label: "Начало", value: model.start) { model.setStart($0) }
            Button("[ с текущего") { model.setStart(model.current) }
                .buttonStyle(ToolButtonStyle())
                .fixedSize()
            Button("] по текущий") { model.setEnd(model.current) }
                .buttonStyle(ToolButtonStyle())
                .fixedSize()
            TimeField(label: "Конец", value: model.end) { model.setEnd($0) }

            Text(TimeText.format(model.end - model.start))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.muted)
                .help("Длительность выделения")
        }
    }
}

// MARK: - Окно

final class TrimWindowController: NSWindowController, NSWindowDelegate {
    private static var live: [TrimWindowController] = []

    private let url: URL
    private let model: VideoEditorModel
    private var keyMonitor: Any?

    static func show(url: URL) {
        Task { @MainActor in
            do {
                let model = try await VideoEditorModel.load(url: url)
                let controller = TrimWindowController(url: url, model: model)
                live.append(controller)
                controller.window?.center()
                NSApp.activate()
                controller.showWindow(nil)
                controller.window?.makeKeyAndOrderFront(nil)
            } catch {
                Toast.shared.show("Не получилось", detail: error.localizedDescription, isError: true)
            }
        }
    }

    private init(url: URL, model: VideoEditorModel) {
        self.url = url
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.bg)
        window.minSize = NSSize(width: 760, height: 600)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: VideoEditorView(
            model: model,
            fileName: url.lastPathComponent,
            onSave: { [weak self] in self?.save() },
            onCancel: { [weak self] in self?.close() }
        ))
        installSpaceShortcut()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Пробел — пауза/воспроизведение, если пользователь не печатает в поле.
    private func installSpaceShortcut() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isSpace = event.keyCode == 49 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
            let window = event.window
            let handled = MainActor.assumeIsolated {
                guard isSpace, let self, let own = self.window, window === own,
                      !(own.firstResponder is NSText) else { return false }
                self.model.togglePlay()
                return true
            }
            return handled ? nil : event
        }
    }

    private func save() {
        let settings = model.settings
        let url = self.url
        model.pause()
        close()

        Toast.shared.show("Обрабатываю видео…", detail: url.lastPathComponent, busy: true)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Video.edit(url, settings: settings) }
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
        model.teardown()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        Self.live.removeAll { $0 === self }
    }
}
