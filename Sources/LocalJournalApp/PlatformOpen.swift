import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS)
import Photos
import PhotosUI
import UIKit
#endif

enum PlatformOpen {
    @MainActor
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }

    @MainActor
    static func reveal(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }

    @MainActor
    static func copyText(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    @MainActor
    static func openPhotoSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
        #elseif os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    /// Whether this platform can show the system sheet that lets a person
    /// add or remove photos from LocalJournal's Limited Photos access.
    static var canManageLimitedPhotoSelection: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    #if os(iOS)
    /// Presents the system Limited Library picker from the front-most view
    /// controller. Returns once the person closes it; PhotoKit's change
    /// observer also fires for any selection change.
    @MainActor
    static func presentLimitedPhotoLibraryPicker() async {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        guard var presenter = (windows.first(where: \.isKeyWindow) ?? windows.first)?
            .rootViewController
        else { return }
        while let presented = presenter.presentedViewController,
              !presented.isBeingDismissed {
            presenter = presented
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter) { _ in
                continuation.resume()
            }
        }
    }
    #endif

    #if os(macOS)
    @MainActor
    static func chooseFolder(title: String, message: String? = nil, defaultURL: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = defaultURL
        return panel.runModal() == .OK ? panel.url : nil
    }
    #endif
}
