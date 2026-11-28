import AppKit
import SwiftUI

final class ToastModel: ObservableObject {
    @Published var title = ""
    @Published var detail: String?
    @Published var isError = false
    @Published var busy = false
    @Published var visible = false
    var onTap: (() -> Void)?
}

struct ToastView: View {
    @ObservedObject var model: ToastModel

    var body: some View {
        HStack(spacing: 12) {
            if model.busy {
                ProgressView()
                    .controlSize(.small)
                    .tint(Theme.red)
            } else {
                Circle()
                    .fill(model.isError ? Theme.red : Theme.green)
                    .frame(width: 8, height: 8)
                    .shadow(color: (model.isError ? Theme.red : Theme.green).opacity(0.8), radius: 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = model.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: 380, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Theme.surface.opacity(0.97), in: Capsule())
        .overlay(Capsule().stroke(Theme.stroke))
        .shadow(color: .black.opacity(0.5), radius: 16, y: 6)
        .padding(24)
        .opacity(model.visible ? 1 : 0)
        .offset(y: model.visible ? 0 : 12)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: model.visible)
        .onTapGesture { model.onTap?() }
    }
}

/// Плашка внизу экрана с результатом. Клик — показать файл в Finder.
final class Toast {
    static let shared = Toast()

    private let model = ToastModel()
    private lazy var panel: NSPanel = makePanel()
    private var hideWork: DispatchWorkItem?

    /// `busy` — долгая операция: крутится индикатор, плашка висит до следующего сообщения.
    func show(_ title: String, detail: String? = nil, isError: Bool = false, busy: Bool = false, reveal: [URL] = []) {
        model.title = title
        model.detail = detail
        model.isError = isError
        model.busy = busy
        model.onTap = { [weak self] in
            if !reveal.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(reveal) }
            self?.hide()
        }

        let host = panel.contentView!
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let frame = screen?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY + 24,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        DispatchQueue.main.async { self.model.visible = true }

        hideWork?.cancel()
        guard !busy else { return }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 5 : 3.5), execute: work)
    }

    private func hide() {
        model.visible = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.model.visible else { return }
            self.panel.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: ToastView(model: model))
        return panel
    }
}
