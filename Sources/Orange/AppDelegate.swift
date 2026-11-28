import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = RingModel()
    private lazy var panel = RingPanel(model: model)
    private let watcher = DragWatcher()
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        model.onSelect = { [weak self] option, urls in self?.perform(option, on: urls) }
        watcher.onShow = { [weak self] urls, point in self?.showRing(for: urls, at: point) }
        watcher.onEnd = { [weak self] in self?.hideRing() }
        watcher.start()
    }

    /// Повторный запуск из «Программ» или Spotlight открывает настройки.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.show()
        return false
    }

    // MARK: - Кольцо

    private func showRing(for urls: [URL], at point: NSPoint) {
        let (files, options) = RingOption.make(for: urls)
        guard !options.isEmpty else { return }
        model.urls = files
        model.options = options
        model.hovered = nil

        let size = RingGeometry.size
        var origin = NSPoint(x: point.x - size / 2, y: point.y - size / 2)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            let f = screen.frame
            origin.x = min(max(origin.x, f.minX), f.maxX - size)
            origin.y = min(max(origin.y, f.minY), f.maxY - size)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        DispatchQueue.main.async { self.model.visible = true }
    }

    private func hideRing() {
        model.visible = false
        // Небольшая задержка: брошенный файл успевает долететь до кольца.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.model.visible else { return }
            self.panel.orderOut(nil)
            self.model.hovered = nil
        }
    }

    // MARK: - Действия

    private func perform(_ option: RingOption, on urls: [URL]) {
        if option.action == .crop, let url = urls.first {
            CropWindowController.show(url: url)
            return
        }
        if option.action == .trim, let url = urls.first {
            TrimWindowController.show(url: url)
            return
        }
        if urls.contains(where: { FileKind(url: $0) == .video }) {
            let name = urls.count == 1 ? urls[0].lastPathComponent : Plural.files(urls.count)
            Toast.shared.show("Обрабатываю видео…", detail: name, busy: true)
        }

        let work = { urls.map { url in Result { try Converter.run(option.action, url: url) } } }
        // Текстовые документы читаются через WebKit — только на главном потоке.
        if urls.contains(where: { FileKind(url: $0) == .text }) {
            report(work())
        } else {
            DispatchQueue.global(qos: .userInitiated).async {
                let results = work()
                DispatchQueue.main.async { self.report(results) }
            }
        }
    }

    private func report(_ results: [Result<ConvertResult, Error>]) {
        var done: [ConvertResult] = []
        var errors: [Error] = []
        for result in results {
            switch result {
            case .success(let r): done.append(r)
            case .failure(let e): errors.append(e)
            }
        }

        guard !done.isEmpty else {
            Toast.shared.show("Не получилось", detail: errors.first?.localizedDescription, isError: true)
            return
        }

        let outputs = done.flatMap(\.outputs)
        let title = outputs.count == 1 ? "Готово: \(outputs[0].lastPathComponent)" : "Готово: \(Plural.files(outputs.count))"
        let detail: String
        if !errors.isEmpty {
            detail = "С ошибкой: \(Plural.files(errors.count))"
        } else if done.count == 1, let note = done[0].note {
            detail = note
        } else {
            detail = "Нажми, чтобы показать в Finder"
        }
        Toast.shared.show(title, detail: detail, reveal: outputs)
    }

    // MARK: - Строка меню

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "circle.circle", accessibilityDescription: "Orange")
        image?.isTemplate = true
        statusItem.button?.image = image

        let menu = NSMenu()
        let header = NSMenuItem(title: "Orange работает", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(withTitle: "Настройки…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Как пользоваться…", action: #selector(showHelp), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc private func showSettings() {
        SettingsWindowController.show()
    }

    @objc private func showHelp() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Как пользоваться Orange"
        alert.informativeText = """
        1. Начни тащить файл в Finder или на рабочем столе.
        2. Не отпуская его, зажми \(Settings.shared.trigger.title) — под курсором появится кольцо.
        3. Брось файл на нужный сектор. Результат появится рядом с оригиналом.

        Картинки: JPG, PNG, HEIC, TIFF, PDF, обрезка, сжатие, удаление EXIF.
        PDF: в картинки, TXT, DOCX, RTF.
        Документы (DOCX, RTF, TXT, HTML, ODT): друг в друга и в PDF.
        Таблицы (XLSX, XLS, CSV): в XLSX, CSV, PDF, HTML.
        Видео (MOV, MP4, M4V): MP4, MOV, GIF, редактор (обрезка по времени и краям кадра, поворот, отражение, размер), сжатие, кадр, звук отдельно, без звука.

        Оригинал никогда не перезаписывается. Брось в центр кольца — отмена.
        Сочетание клавиш и пункты кольца меняются в настройках.
        """
        alert.runModal()
    }
}
