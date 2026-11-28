import AppKit
import SwiftUI

enum RingGeometry {
    static let size: CGFloat = 400
    static let inner: CGFloat = 80
    static let outer: CGFloat = 172
    static let centerRadius: CGFloat = 68
    /// Насколько за внешним краем ещё считаем, что курсор над сектором.
    static let slack: CGFloat = 40

    static func step(_ count: Int) -> Double { 360 / Double(max(count, 1)) }

    /// Индекс сектора под точкой (координаты с осью Y вниз, от левого верхнего угла).
    static func index(at point: CGPoint, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let dx = point.x - size / 2, dy = point.y - size / 2
        let dist = hypot(dx, dy)
        guard dist >= inner, dist <= outer + slack else { return nil }
        var angle = atan2(dy, dx) * 180 / .pi + 90
        if angle < 0 { angle += 360 }
        return min(Int(angle / step(count)), count - 1)
    }
}

final class RingModel: ObservableObject {
    @Published var urls: [URL] = []
    @Published var options: [RingOption] = []
    @Published var hovered: Int?
    @Published var visible = false
    var onSelect: ((RingOption, [URL]) -> Void)?
}

// MARK: - Окно

final class RingPanel: NSPanel {
    init(model: RingModel) {
        let frame = NSRect(x: 0, y: 0, width: RingGeometry.size, height: RingGeometry.size)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let container = NSView(frame: frame)
        let hosting = NSHostingView(rootView: RingView(model: model))
        hosting.frame = frame
        hosting.autoresizingMask = [.width, .height]
        let drop = RingDropView(model: model)
        drop.frame = frame
        drop.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        container.addSubview(drop)
        contentView = container
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Прозрачный слой поверх кольца: принимает брошенные файлы и подсвечивает сектор.
final class RingDropView: NSView {
    private let model: RingModel

    init(model: RingModel) {
        self.model = model
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func sector(for info: NSDraggingInfo) -> Int? {
        RingGeometry.index(at: convert(info.draggingLocation, from: nil), count: model.options.count)
    }

    private func track(_ info: NSDraggingInfo) -> NSDragOperation {
        let index = sector(for: info)
        if index != model.hovered {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) { model.hovered = index }
            if index != nil {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
        // С зажатым Command Finder разрешает не «копирование», а «общую» операцию.
        // Перемещение берём только в крайнем случае — файл мы в любом случае не трогаем.
        let mask = info.draggingSourceOperationMask
        for op: NSDragOperation in [.copy, .generic, .link, .move] where mask.contains(op) { return op }
        return .copy
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        withAnimation { model.hovered = nil }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let index = sector(for: sender), model.options.indices.contains(index) else { return false }
        let option = model.options[index]
        let urls = model.urls
        // Даём Finder закончить перетаскивание, потом работаем.
        DispatchQueue.main.async { [model] in model.onSelect?(option, urls) }
        return true
    }
}

// MARK: - Отрисовка

struct SectorShape: Shape {
    var start: Angle
    var end: Angle
    var inner: CGFloat
    var outer: CGFloat

    var animatableData: CGFloat {
        get { outer }
        set { outer = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        p.addArc(center: c, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        p.closeSubpath()
        return p
    }
}

struct RingView: View {
    @ObservedObject var model: RingModel

    private typealias G = RingGeometry

    var body: some View {
        ZStack {
            // Красное свечение за кольцом
            Circle()
                .fill(RadialGradient(colors: [Theme.red.opacity(0.32), .clear],
                                     center: .center, startRadius: G.inner, endRadius: G.size / 2))
                .blur(radius: 14)

            Circle()
                .fill(Theme.bg.opacity(0.9))
                .frame(width: G.outer * 2 + 10, height: G.outer * 2 + 10)
                .overlay(Circle().stroke(Theme.stroke))
                .shadow(color: .black.opacity(0.6), radius: 24, y: 10)

            ForEach(Array(model.options.enumerated()), id: \.offset) { index, option in
                sector(index, option)
            }

            center
        }
        .frame(width: G.size, height: G.size)
        .scaleEffect(model.visible ? 1 : 0.65)
        .opacity(model.visible ? 1 : 0)
        .animation(.spring(response: 0.3, dampingFraction: 0.72), value: model.visible)
    }

    @ViewBuilder
    private func sector(_ index: Int, _ option: RingOption) -> some View {
        let step = G.step(model.options.count)
        let start = -90 + step * Double(index)
        let mid = (start + step / 2) * .pi / 180
        let isHovered = model.hovered == index
        let outer = isHovered ? G.outer + 8 : G.outer
        let labelRadius = (G.inner + G.outer) / 2
        let shape = SectorShape(start: .degrees(start), end: .degrees(start + step), inner: G.inner, outer: outer)

        ZStack {
            shape.fill(isHovered
                       ? AnyShapeStyle(LinearGradient(colors: [Theme.red, Theme.redDeep], startPoint: .top, endPoint: .bottom))
                       : AnyShapeStyle(option.isConversion ? Theme.surface : Theme.surfaceRaised))
                .shadow(color: isHovered ? Theme.red.opacity(0.7) : .clear, radius: 16)
            shape.stroke(Theme.bg, lineWidth: 3)

            VStack(spacing: 5) {
                if let symbol = option.symbol {
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                }
                Text(option.title)
                    .font(.system(size: option.symbol == nil ? 13 : 10, weight: .bold))
                    .tracking(0.8)
            }
            .foregroundStyle(isHovered ? Color.white : (option.isConversion ? Theme.text : Theme.red.opacity(0.95)))
            .position(x: G.size / 2 + labelRadius * cos(mid), y: G.size / 2 + labelRadius * sin(mid))
        }
        .frame(width: G.size, height: G.size)
    }

    private var center: some View {
        ZStack {
            Circle()
                .fill(Theme.surface)
                .overlay(Circle().stroke(model.hovered == nil ? Theme.stroke : Theme.red.opacity(0.6), lineWidth: 1))

            if let index = model.hovered, model.options.indices.contains(index) {
                let option = model.options[index]
                VStack(spacing: 4) {
                    Text(option.title)
                        .font(.system(size: 17, weight: .heavy))
                        .foregroundStyle(Theme.red)
                    Text(option.hint)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                        .frame(width: 104)
                }
                .transition(.opacity)
            } else if let first = model.urls.first {
                VStack(spacing: 3) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: first.path))
                        .resizable()
                        .frame(width: 40, height: 40)
                    Text(model.urls.count == 1 ? first.lastPathComponent : Plural.files(model.urls.count))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 104)
                    Text(sizeText)
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.muted)
                }
                .transition(.opacity)
            }
        }
        .frame(width: G.centerRadius * 2, height: G.centerRadius * 2)
    }

    private var sizeText: String {
        let total = model.urls.reduce(Int64(0)) { $0 + Converter.fileSize($1) }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
}

enum Plural {
    static func files(_ n: Int) -> String {
        let mod10 = n % 10, mod100 = n % 100
        let word: String
        if mod10 == 1 && mod100 != 11 { word = "файл" }
        else if (2...4).contains(mod10) && !(12...14).contains(mod100) { word = "файла" }
        else { word = "файлов" }
        return "\(n) \(word)"
    }
}
