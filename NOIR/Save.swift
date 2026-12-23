import Foundation
import UIKit
import Photos

/// Port of save.dart. Save a completed download to the phone: Photos
/// gallery (add-only permission), or the system share sheet
/// (Files/AirDrop/etc.). Both report honestly — Dart showed a toast;
/// here `toPhotos` returns the outcome for the caller to surface.
enum SaveToPhone {
    /// True only when the video actually landed in Photos. Requests
    /// add-only authorization when not yet determined, exactly like
    /// gal's hasAccess/requestAccess(toAlbum: false).
    @MainActor
    static func toPhotos(file: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
            }
            return true
        } catch {
            return false
        }
    }

    /// Present the share sheet from the key window's topmost controller.
    @MainActor
    static func share(items: [Any]) {
        guard !items.isEmpty, let presenter = topViewController() else { return }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        present(sheet, from: presenter)
    }

    /// Dart `share(context, file, title)`: file + subject, no-op when
    /// the file is missing.
    @MainActor
    static func share(file: URL, title: String) {
        guard FileManager.default.fileExists(atPath: file.path),
              let presenter = topViewController() else { return }
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.setValue(title, forKey: "subject")
        present(sheet, from: presenter)
    }

    @MainActor
    private static func present(_ sheet: UIActivityViewController, from presenter: UIViewController) {
        // iPad popover anchor: center of the presenter's view (Dart used
        // the tapped widget's rect as sharePositionOrigin).
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                    y: presenter.view.bounds.midY,
                                    width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
