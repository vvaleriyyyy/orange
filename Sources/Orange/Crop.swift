import AppKit
import SwiftUI

enum CropRatio: CaseIterable, Identifiable {
    case free, square, wide, tall, classic, portrait

    var id: Self { self }

    var title: String {
        switch self {
        case .free: "Свободно"
        case .square: "1:1"
        case .wide: "16:9"
        case .tall: "9:16"
        case .classic: "4:3"
        case .portrait: "3:4"
        }
    }

    var value: CGFloat? {
        switch self {
        case .free: nil
        case .square: 1
        case .wide: 16.0 / 9
        case .tall: 9.0 / 16
        case .classic: 4.0 / 3
        case .portrait: 3.0 / 4
        }
    }
}

private enum Corner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight

    func point(in r: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: r.minX, y: r.minY)
        case .topRight: CGPoint(x: r.maxX, y: r.minY)
        case .bottomLeft: CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    var opposite: Corner {
        switch self {
        case .topLeft: .bottomRight
        case .topRight: .bottomLeft
        case .bottomLeft: .topRight
        case .bottomRight: .topLeft
        }
    }
}

struct CropView: View {
    let image: CGImage
    let fileName: String
    let onApply: (CGRect) -> Void
    let onCancel: () -> Void

    /// Рамка в пикселях исходной картинки, начало координат — левый верхний угол.
    @State private var rect: CGRect
    @State private var ratio: CropRatio = .free
    @State private var dragStart: CGRect?

    private let minSide: CGFloat = 16

    init(image: CGImage, fileName: String, onApply: @escaping (CGRect) -> Void, onCancel: @escaping () -> Void) {
        self.image = image
        self.fileName = fileName
        self.onApply = onApply
        self.onCancel = onCancel
        _rect = State(initialValue: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    private var bounds: CGRect { CGRect(x: 0, y: 0, width: image.width, height: image.height) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Обрезка")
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

            canvas
                .padding(18)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
                .padding(.horizontal, 22)

            controls
                .padding(22)
        }
        .background(Theme.bg)
    }

    // MARK: Холст

    private var canvas: some View {
        GeometryReader { geo in
            let s = min(geo.size.width / bounds.width, geo.size.height / bounds.height)
            let disp = CGSize(width: bounds.width * s, height: bounds.height * s)
            let o = CGPoint(x: (geo.size.width - disp.width) / 2, y: (geo.size.height - disp.height) / 2)
            let vr = CGRect(x: o.x + rect.minX * s, y: o.y + rect.minY * s, width: rect.width * s, height: rect.height * s)

            ZStack {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: disp.width, height: disp.height)
                    .position(x: o.x + disp.width / 2, y: o.y + disp.height / 2)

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
                    .gesture(moveGesture(scale: s))

                Rectangle()
                    .stroke(Theme.red, lineWidth: 1.5)
                    .frame(width: vr.width, height: vr.height)
                    .position(x: vr.midX, y: vr.midY)
                    .shadow(color: Theme.red.opacity(0.6), radius: 6)
                    .allowsHitTesting(false)

                ForEach(Corner.allCases, id: \.self) { corner in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Theme.red)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white, lineWidth: 1.5))
                        .frame(width: 14, height: 14)
                        .padding(8)
                        .contentShape(Rectangle())
                        .position(corner.point(in: vr))
                        .gesture(cornerGesture(corner, scale: s))
                }
            }
        }
    }

    private func moveGesture(scale s: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? rect
                if dragStart == nil { dragStart = rect }
                var r = start
                r.origin.x = min(max(start.minX + v.translation.width / s, 0), bounds.width - r.width)
                r.origin.y = min(max(start.minY + v.translation.height / s, 0), bounds.height - r.height)
                rect = r
            }
            .onEnded { _ in dragStart = nil }
    }

    private func cornerGesture(_ corner: Corner, scale s: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? rect
                if dragStart == nil { dragStart = rect }
                let anchor = corner.opposite.point(in: start)
                var p = corner.point(in: start)
                p.x = min(max(p.x + v.translation.width / s, 0), bounds.width)
                p.y = min(max(p.y + v.translation.height / s, 0), bounds.height)

                var w = abs(p.x - anchor.x), h = abs(p.y - anchor.y)
                if let r = ratio.value {
                    if w / max(h, 1) > r { w = h * r } else { h = w / r }
                }
                w = max(w, minSide)
                h = max(h, minSide)
                let x = p.x < anchor.x ? anchor.x - w : anchor.x
                let y = p.y < anchor.y ? anchor.y - h : anchor.y
                rect = CGRect(x: x, y: y, width: w, height: h).intersection(bounds)
            }
            .onEnded { _ in dragStart = nil }
    }

    // MARK: Управление

    private var controls: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                Text("ПРОПОРЦИИ")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(Theme.muted)
                    .padding(.trailing, 8)
                ForEach(CropRatio.allCases) { r in
                    PillButton(title: r.title, selected: ratio == r) { applyRatio(r) }
                }
            }

            HStack(spacing: 8) {
                sizeField("Ш", value: Binding(get: { Int(rect.width.rounded()) },
                                              set: { resize(width: CGFloat($0), height: nil) }))
                sizeField("В", value: Binding(get: { Int(rect.height.rounded()) },
                                              set: { resize(width: nil, height: CGFloat($0)) }))
                Text("px")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
                Spacer()
                Button("Сбросить") {
                    ratio = .free
                    rect = bounds
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("Применить") { onApply(rect) }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func sizeField(_ label: String, value: Binding<Int>) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.muted)
            TextField("", value: value, format: .number.grouping(.never))
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
                .frame(width: 58)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.stroke))
    }

    /// Самая большая рамка нужных пропорций по центру картинки.
    private func applyRatio(_ r: CropRatio) {
        ratio = r
        guard let v = r.value else { return }
        var w = bounds.width, h = w / v
        if h > bounds.height {
            h = bounds.height
            w = h * v
        }
        rect = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func resize(width: CGFloat?, height: CGFloat?) {
        var w = width ?? rect.width, h = height ?? rect.height
        if let r = ratio.value {
            if width != nil { h = w / r } else { w = h * r }
        }
        w = min(max(w, minSide), bounds.width)
        h = min(max(h, minSide), bounds.height)
        var r = CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        r.origin.x = min(max(r.minX, 0), bounds.width - w)
        r.origin.y = min(max(r.minY, 0), bounds.height - h)
        rect = r
    }
}

final class CropWindowController: NSWindowController, NSWindowDelegate {
    private static var live: [CropWindowController] = []

    private let url: URL
    private let loaded: LoadedImage

    static func show(url: URL) {
        let loaded: LoadedImage
        do {
            loaded = try Converter.loadImage(url)
        } catch {
            Toast.shared.show("Не получилось", detail: error.localizedDescription, isError: true)
            return
        }
        let controller = CropWindowController(url: url, loaded: loaded)
        live.append(controller)
        controller.window?.center()
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init(url: URL, loaded: LoadedImage) {
        self.url = url
        self.loaded = loaded
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.bg)
        window.minSize = NSSize(width: 640, height: 520)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: CropView(
            image: loaded.image,
            fileName: url.lastPathComponent,
            onApply: { [weak self] rect in self?.apply(rect) },
            onCancel: { [weak self] in self?.close() }
        ))
    }

    required init?(coder: NSCoder) { fatalError() }

    private func apply(_ rect: CGRect) {
        do {
            let out = try Converter.saveCropped(url, loaded: loaded, rect: rect)
            Toast.shared.show("Готово: \(out.lastPathComponent)", detail: "Нажми, чтобы показать в Finder", reveal: [out])
        } catch {
            Toast.shared.show("Не получилось", detail: error.localizedDescription, isError: true)
        }
        close()
    }

    func windowWillClose(_ notification: Notification) {
        Self.live.removeAll { $0 === self }
    }
}
