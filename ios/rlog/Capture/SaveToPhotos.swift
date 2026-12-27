import GRDB
import os
import Photos
import UIKit

/// Copies photos taken with rlog's camera to the camera roll (add-only access), so they're
/// with the rest of your photos too. On unless turned off in Settings.
/// Nonisolated: Photos runs the change block on its own queue, and a main-actor closure
/// there traps at runtime under Swift 6.
nonisolated enum SaveToPhotos {
    private static let key = "saveCameraPhotos"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func save(_ image: UIImage) {
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { return }
            do {
                let saved = OSAllocatedUnfairLock<String?>(initialState: nil)
                try await PHPhotoLibrary.shared().performChanges {
                    let id = PHAssetChangeRequest.creationRequestForAsset(from: image).placeholderForCreatedAsset?.localIdentifier
                    saved.withLock { $0 = id }
                }
                // rlog already has this photo: tell the library importer it's done, so it
                // doesn't come back in as a second copy.
                if let id = saved.withLock({ $0 }) {
                    try? await AppDatabase.shared.writer.write { db in
                        try db.execute(sql: "INSERT OR REPLACE INTO photo_imports (asset_id, state, at) VALUES (?, 'done', ?)",
                                       arguments: [id, Date()])
                    }
                }
            } catch {
                await MainActor.run { AppModel.shared.show(error, "Couldn't save to Photos") }
            }
        }
    }
}
