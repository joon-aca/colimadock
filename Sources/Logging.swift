import Foundation
import os

extension Logger {
    /// Cleanup of leftover Colima processes and SSH tunnels. The subsystem follows the
    /// bundle ID so it can't drift from Info.plist.
    static let cleanup = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ColimaDock", category: "cleanup")
}
