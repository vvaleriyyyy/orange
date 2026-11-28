import AppKit

/// Следит, не тащит ли пользователь файлы с зажатым сочетанием из настроек.
///
/// Работает без особых разрешений: опрашивает состояние кнопки мыши и модификаторов,
/// а начало перетаскивания узнаёт по счётчику изменений системного drag-буфера.
/// Пока кнопка мыши отпущена, буфер не читается вообще.
final class DragWatcher {
    var onShow: (([URL], NSPoint) -> Void)?
    var onEnd: (() -> Void)?

    private var timer: Timer?
    private let dragPasteboard = NSPasteboard(name: .drag)
    private var wasPressed = false
    private var startChangeCount = 0
    private var dragURLs: [URL]?
    private var shown = false

    func start() {
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let pressed = NSEvent.pressedMouseButtons & 1 != 0

        if pressed && !wasPressed {
            startChangeCount = dragPasteboard.changeCount
            dragURLs = nil
        }
        if !pressed && wasPressed {
            dragURLs = nil
            if shown {
                shown = false
                onEnd?()
            }
        }
        wasPressed = pressed

        guard pressed, !shown,
              Settings.shared.trigger.isHeld(CGEventSource.flagsState(.combinedSessionState)) else { return }

        if dragURLs == nil {
            guard dragPasteboard.changeCount != startChangeCount else { return }
            dragURLs = dragPasteboard.readObjects(forClasses: [NSURL.self],
                                                  options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }
        guard let urls = dragURLs, !urls.isEmpty else { return }
        shown = true
        onShow?(urls, NSEvent.mouseLocation)
    }
}
