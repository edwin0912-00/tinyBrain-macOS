import Foundation

/// Display state only. Never requests permissions, records audio, or starts models.
public enum ControlPanelState: String, Equatable, Sendable {
    case ready, working, paused, permissionRequired, unavailable

    public var title: String {
        switch self {
        case .ready: return "Доступно"
        case .working: return "Перевіряю…"
        case .paused: return "Вимкнено"
        case .permissionRequired: return "Потрібен дозвіл"
        case .unavailable: return "Недоступно"
        }
    }

    public static func sync(sourceAvailable: Bool, enabled: Bool, importing: Bool) -> Self {
        if importing { return .working }
        guard sourceAvailable else { return .unavailable }
        return enabled ? .ready : .paused
    }

    public static func suggestions(enabled: Bool, accessibilityTrusted: Bool) -> Self {
        guard accessibilityTrusted else { return .permissionRequired }
        return enabled ? .ready : .paused
    }

    public static func model(_ name: String, available: [String], refreshing: Bool) -> Self {
        if refreshing { return .working }
        return !name.isEmpty && available.contains(name) ? .ready : .unavailable
    }
}
