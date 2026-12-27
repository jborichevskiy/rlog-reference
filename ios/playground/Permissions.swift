import AVFoundation
import Contacts
import CoreLocation
import CoreMotion
import EventKit
import Photos
import Speech
import UserNotifications

/// Asks for everything up front, one prompt after another, so nothing built later has to stop
/// and ask. iOS shows each prompt once; on later launches this does nothing.
/// Location is asked for by `Shell`, which owns the location manager.
nonisolated enum Permissions {
    static func requestAll() async {
        _ = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        let events = EKEventStore()
        _ = try? await events.requestFullAccessToEvents()
        _ = try? await events.requestFullAccessToReminders()
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable _ in done.resume() }
        }
        // Motion has no "ask" call; the first query brings up the prompt.
        if CMPedometer.isStepCountingAvailable() {
            let pedometer = CMPedometer()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                pedometer.queryPedometerData(from: Date(timeIntervalSinceNow: -60), to: Date()) { @Sendable _, _ in done.resume() }
            }
        }
    }
}
