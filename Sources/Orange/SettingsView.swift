import AppKit
import SwiftUI

enum SettingsTab: CaseIterable {
    case general, actions

    var title: String {
        switch self {
        case .general: "Основное"
        case .actions: "Действия"
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = Settings.shared
    @State private var tab: SettingsTab

    init(tab: SettingsTab = .general) {
        _tab = State(initialValue: tab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Настройки")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(Theme.text)
                    Text("Orange \(Bundle.main.shortVersion)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.muted)
                }
                Spacer()
                HStack(spacing: 4) {
                    ForEach(SettingsTab.allCases, id: \.self) { t in
                        PillButton(title: t.title, selected: tab == t) { tab = t }
                    }
                }
                .padding(3)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.stroke))
            }
            .padding(.horizontal, 24)
            .padding(.top, 38)
            .padding(.bottom, 18)

            Rectangle().fill(Theme.stroke).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch tab {
                    case .general: GeneralTab()
                    case .actions: ActionsTab()
                    }
                }
                .padding(24)
            }
        }
        .frame(minWidth: 600, minHeight: 520)
        .background(
            ZStack {
                Theme.bg
                RadialGradient(colors: [Theme.red.opacity(0.10), .clear], center: .topTrailing, startRadius: 0, endRadius: 420)
            }
        )
    }
}

// MARK: - Карточка

private struct Card<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle().fill(Theme.red).frame(width: 6, height: 6)
                    Text(title.uppercased())
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1.1)
                        .foregroundStyle(Theme.text.opacity(0.75))
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Theme.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }
}

// MARK: - Основное

private struct GeneralTab: View {
    @ObservedObject private var settings = Settings.shared
    @StateObject private var recorder = TriggerRecorder()
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var loginError = false

    var body: some View {
        Card(title: "Сочетание для вызова",
             subtitle: "Зажми эти клавиши, пока тащишь файл, — появится кольцо.") {
            HStack(spacing: 8) {
                if recorder.isRecording {
                    recordingField
                } else {
                    ForEach(Array(settings.trigger.keys.enumerated()), id: \.offset) { index, key in
                        if index > 0 {
                            Text("+").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted)
                        }
                        KeyChip(key: key) {
                            settings.trigger.keys[index].side = key.side.next
                        }
                    }
                }
                Spacer(minLength: 12)
                if recorder.isRecording {
                    Button("Отмена") { recorder.stop() }
                        .buttonStyle(SecondaryButtonStyle())
                } else {
                    if settings.trigger != .standard {
                        Button("По умолчанию") { settings.trigger = .standard }
                            .buttonStyle(SecondaryButtonStyle())
                    }
                    Button("Изменить") { recorder.start() }
                        .buttonStyle(PrimaryButtonStyle())
                }
            }
            Text(recorder.isRecording
                 ? "Зажми нужные клавиши-модификаторы (⇧ ⌃ ⌥ ⌘) и отпусти. Esc — отмена."
                 : "Нажми на клавишу, чтобы выбрать, какая подходит: любая, левая или правая.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.muted)
        }

        Card(title: "Запуск") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Запускать при входе в систему")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text)
                    Text(loginError ? "Не получилось: Orange должен лежать в «Программах»"
                                    : "Orange будет работать сразу после включения Mac")
                        .font(.system(size: 11))
                        .foregroundStyle(loginError ? Theme.red : Theme.muted)
                }
                Spacer()
                Toggle("", isOn: $launchAtLogin)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Theme.red)
            }
            .onChange(of: launchAtLogin) { _, value in
                loginError = !LoginItem.set(value)
                if loginError { launchAtLogin = LoginItem.isEnabled }
            }
        }

        Card(title: "О программе") {
            VStack(alignment: .leading, spacing: 6) {
                Label("Все файлы обрабатываются на этом Mac, без интернета", systemImage: "lock.shield")
                Label("Оригиналы никогда не перезаписываются", systemImage: "doc.on.doc")
                Label("Брось файл в центр кольца, чтобы отменить", systemImage: "circle.dashed")
            }
            .font(.system(size: 12))
            .foregroundStyle(Theme.text.opacity(0.8))
        }
    }

    private var recordingField: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Theme.red)
                .frame(width: 8, height: 8)
                .shadow(color: Theme.red, radius: 4)
            Text(recorder.preview.isEmpty ? "Жду клавиши…" : Trigger(keys: recorder.preview).title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(recorder.preview.isEmpty ? Theme.muted : Theme.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.red.opacity(0.7)))
    }
}

private struct KeyChip: View {
    let key: TriggerKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(key.modifier.symbol).font(.system(size: 14, weight: .semibold))
                VStack(alignment: .leading, spacing: 0) {
                    Text(key.modifier.name).font(.system(size: 12, weight: .semibold))
                    Text(key.side.title)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(key.side == .any ? Theme.muted : Theme.red)
                }
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.4), radius: 0, y: 2)
        }
        .buttonStyle(.plain)
        .help("Нажми, чтобы сменить: любой / левый / правый")
    }
}

/// Записывает сочетание: запоминает самый полный набор зажатых модификаторов
/// и сохраняет его, когда все клавиши отпущены.
final class TriggerRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var preview: [TriggerKey] = []
    private var monitor: Any?

    func start() {
        preview = []
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.stop() } // Esc
                return nil
            }
            let current = Trigger.keys(in: event.modifierFlags)
            if current.count >= self.preview.count && !current.isEmpty {
                self.preview = current
            } else if current.isEmpty && !self.preview.isEmpty {
                Settings.shared.trigger = Trigger(keys: self.preview)
                self.stop()
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        preview = []
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

// MARK: - Действия

private struct ActionsTab: View {
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        Text("Выключенные пункты не показываются в кольце. Чем меньше пунктов, тем крупнее сектора.")
            .font(.system(size: 12))
            .foregroundStyle(Theme.muted)

        ForEach(FileKind.configurable, id: \.id) { kind in
            let options = RingOption.all(for: kind)
            let enabledCount = options.filter { settings.isEnabled($0.action, for: kind) }.count
            Card(title: kind.title, subtitle: "Включено \(enabledCount) из \(options.count)") {
                FlowLayout(spacing: 8) {
                    ForEach(options, id: \.self) { option in
                        ActionChip(option: option, enabled: settings.isEnabled(option.action, for: kind)) {
                            settings.setEnabled(!settings.isEnabled(option.action, for: kind), option.action, for: kind)
                        }
                    }
                }
                if enabledCount < options.count {
                    Button("Включить всё") { settings.enableAll(for: kind) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.red)
                }
            }
        }
    }
}

private struct ActionChip: View {
    let option: RingOption
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: enabled ? "checkmark" : "minus")
                    .font(.system(size: 10, weight: .heavy))
                if let symbol = option.symbol {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                }
                Text(option.title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(enabled ? Color.white : Theme.muted)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                enabled
                    ? AnyShapeStyle(LinearGradient(colors: [Theme.red, Theme.redDeep], startPoint: .top, endPoint: .bottom))
                    : AnyShapeStyle(Theme.bg),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(enabled ? Color.clear : Theme.stroke))
        }
        .buttonStyle(.plain)
        .help(option.hint)
    }
}

/// Раскладка «в строку с переносом» для чипов.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            for (index, x) in zip(row.indices, row.xs) {
                subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + row.y), proposal: .unspecified)
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var xs: [CGFloat] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if !row.indices.isEmpty && row.width + spacing + size.width > width {
                rows.append(row)
                row = Row(y: row.y + row.height + spacing)
            }
            row.xs.append(row.indices.isEmpty ? 0 : row.width + spacing)
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.indices.append(index)
            row.height = max(row.height, size.height)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

extension Bundle {
    var shortVersion: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
}

// MARK: - Окно

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?

    static func show() {
        let controller = shared ?? SettingsWindowController()
        shared = controller
        if controller.window?.isVisible != true { controller.window?.center() }
        NSApp.activate()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 600),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Theme.bg)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView())
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }
}
