import Foundation
import SyncKit
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension SyncText {
    /// What to pass to SyncKit as this device's kind: `iphone`, `ipad` or
    /// `mac`.
    @MainActor public static var deviceKind: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        "mac"
        #endif
    }
}

/// Face ID, Touch ID or the passcode, before a change to who can read the
/// library. The app needs `NSFaceIDUsageDescription` for Face ID.
enum DeviceOwner {
    @MainActor static func confirm(_ reason: String) async -> Bool {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // Without a passcode there is nothing to check against.
            return (error as? LAError)?.code == .passcodeNotSet
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        #else
        return true
        #endif
    }
}

enum SystemSettings {
    /// Opens the page on which the person can get more room.
    @MainActor static func openStorage(_ kind: ServiceKind) {
        let page: String? = switch kind {
        case .googleDrive: "https://one.google.com/storage"
        case .oneDrive: "https://onedrive.live.com/?v=managestorage"
        case .nextcloud: nil
        }
        guard let url = page.flatMap(URL.init(string:)) else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }

    /// Opens the Settings app: at iCloud on a Mac, and at this app elsewhere,
    /// which is the only page that an app may open.
    @MainActor static func openCloud() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings") { NSWorkspace.shared.open(url) }
        #endif
    }
}
