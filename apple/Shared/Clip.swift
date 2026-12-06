import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Text clipboard access for the server, which runs on background queues.
enum Clip {
    private static func onMain<T>(_ f: () -> T) -> T {
        Thread.isMainThread ? f() : DispatchQueue.main.sync(execute: f)
    }

    static func read() -> String? {
        onMain {
            #if os(macOS)
            return NSPasteboard.general.string(forType: .string) ?? ""
            #else
            guard UIApplication.shared.applicationState == .active else { return nil }
            return UIPasteboard.general.string ?? ""
            #endif
        }
    }

    /// The last text another device put on this clipboard (main thread only), so it isn't sent straight back.
    nonisolated(unsafe) static var lastFromRemote: String?

    static func write(_ text: String) -> Bool {
        onMain {
            lastFromRemote = text
            #if os(macOS)
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
            #else
            guard UIApplication.shared.applicationState == .active else { return false }
            UIPasteboard.general.string = text
            return true
            #endif
        }
    }

    /// This device's clipboard text, read on the main thread by the UI.
    @MainActor static var local: String? {
        get {
            #if os(macOS)
            return NSPasteboard.general.string(forType: .string)
            #else
            return UIPasteboard.general.string
            #endif
        }
        set {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
            #else
            UIPasteboard.general.string = newValue
            #endif
        }
    }
}
