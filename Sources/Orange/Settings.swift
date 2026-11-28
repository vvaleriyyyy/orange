import AppKit
import ServiceManagement

// MARK: - Сочетание для вызова кольца

enum Modifier: String, Codable, CaseIterable {
    case control, option, shift, command

    var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }

    var name: String {
        switch self {
        case .control: "Control"
        case .option: "Option"
        case .shift: "Shift"
        case .command: "Command"
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .control: .maskControl
        case .option: .maskAlternate
        case .shift: .maskShift
        case .command: .maskCommand
        }
    }

    // Аппаратные биты левой и правой клавиши (NX_DEVICE*KEYMASK из IOLLEvent.h).
    var leftBit: UInt64 {
        switch self {
        case .control: 0x01
        case .shift: 0x02
        case .command: 0x08
        case .option: 0x20
        }
    }

    var rightBit: UInt64 {
        switch self {
        case .control: 0x2000
        case .shift: 0x04
        case .command: 0x10
        case .option: 0x40
        }
    }
}

enum KeySide: String, Codable {
    case any, left, right

    var next: KeySide {
        switch self {
        case .any: .left
        case .left: .right
        case .right: .any
        }
    }

    var title: String {
        switch self {
        case .any: "любой"
        case .left: "левый"
        case .right: "правый"
        }
    }
}

struct TriggerKey: Codable, Hashable {
    var modifier: Modifier
    var side: KeySide
}

struct Trigger: Codable, Equatable {
    var keys: [TriggerKey]

    static let standard = Trigger(keys: [
        TriggerKey(modifier: .shift, side: .any),
        TriggerKey(modifier: .command, side: .left),
    ])

    var title: String {
        keys.map { key in
            key.side == .any ? "\(key.modifier.symbol) \(key.modifier.name)"
                             : "\(key.side.title) \(key.modifier.symbol) \(key.modifier.name)"
        }.joined(separator: " + ")
    }

    func isHeld(_ flags: CGEventFlags) -> Bool {
        guard !keys.isEmpty else { return false }
        let raw = flags.rawValue
        return keys.allSatisfy { key in
            guard flags.contains(key.modifier.flag) else { return false }
            let left = raw & key.modifier.leftBit != 0
            let right = raw & key.modifier.rightBit != 0
            // Если клавиатура не сообщает сторону, принимаем любую.
            if !left && !right { return true }
            switch key.side {
            case .any: return true
            case .left: return left
            case .right: return right
            }
        }
    }

    /// Какие клавиши зажаты прямо сейчас — для записи нового сочетания.
    static func keys(in flags: NSEvent.ModifierFlags) -> [TriggerKey] {
        let raw = UInt64(flags.rawValue)
        return Modifier.allCases.compactMap { modifier in
            guard CGEventFlags(rawValue: raw).contains(modifier.flag) else { return nil }
            let left = raw & modifier.leftBit != 0
            let right = raw & modifier.rightBit != 0
            let side: KeySide = left && !right ? .left : (right && !left ? .right : .any)
            return TriggerKey(modifier: modifier, side: side)
        }
    }
}

// MARK: - Хранилище

final class Settings: ObservableObject {
    static let shared = Settings()

    private let defaults = UserDefaults.standard
    private enum Key {
        static let trigger = "trigger"
        static let disabled = "disabledActions"
    }

    @Published var trigger: Trigger {
        didSet {
            if let data = try? JSONEncoder().encode(trigger) { defaults.set(data, forKey: Key.trigger) }
        }
    }

    /// Скрытые пункты кольца в виде «тип.действие», например «image.convert.heic».
    @Published private(set) var disabled: Set<String> {
        didSet { defaults.set(Array(disabled).sorted(), forKey: Key.disabled) }
    }

    private init() {
        if let data = defaults.data(forKey: Key.trigger),
           let saved = try? JSONDecoder().decode(Trigger.self, from: data), !saved.keys.isEmpty {
            trigger = saved
        } else {
            trigger = .standard
        }
        disabled = Set(defaults.stringArray(forKey: Key.disabled) ?? [])
    }

    private func id(_ action: RingAction, _ kind: FileKind) -> String { "\(kind.id).\(action.key)" }

    func isEnabled(_ action: RingAction, for kind: FileKind) -> Bool {
        !disabled.contains(id(action, kind))
    }

    func setEnabled(_ enabled: Bool, _ action: RingAction, for kind: FileKind) {
        if enabled { disabled.remove(id(action, kind)) } else { disabled.insert(id(action, kind)) }
    }

    func enableAll(for kind: FileKind) {
        disabled = disabled.filter { !$0.hasPrefix("\(kind.id).") }
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Возвращает false, если macOS не дала включить (например, приложение не в «Программах»).
    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return true
        } catch {
            return false
        }
    }
}
