import Foundation
import os

// The subsystem follows the bundle ID so it can't drift from Info.plist.
private let subsystem = Bundle.main.bundleIdentifier ?? "ColimaDock"

extension Logger {
    /// Cleanup of leftover Colima processes and SSH tunnels.
    static let cleanup = Logger(subsystem: subsystem, category: "cleanup")
    /// Open at Login registration with SMAppService.
    static let loginItem = Logger(subsystem: subsystem, category: "login-item")
}
