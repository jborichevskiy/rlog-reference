import CoreLocation

/// Location for a capture: the best fix within a few seconds of the button press.
/// Shared by the phone and the Mac.
enum LocationService {
    #if os(macOS)
    private static let asker = CLLocationManager()
    #endif

    static func bestFix(within timeout: Duration = .seconds(5), goodEnough: CLLocationAccuracy = 15) async -> CLLocation? {
        #if os(iOS)
        let session = CLServiceSession(authorization: .whenInUse)
        defer { session.invalidate() }
        #else
        // No service sessions on the Mac: ask the old way, the first time.
        if asker.authorizationStatus == .notDetermined { asker.requestWhenInUseAuthorization() }
        #endif

        return await withTaskGroup(of: CLLocation?.self) { group in
            var best: CLLocation?
            group.addTask {
                var best: CLLocation?
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        if update.authorizationDenied || update.authorizationDeniedGlobally { break }
                        guard let loc = update.location, loc.horizontalAccuracy >= 0 else { continue }
                        if best == nil || loc.horizontalAccuracy < best!.horizontalAccuracy { best = loc }
                        if loc.horizontalAccuracy <= goodEnough { break }
                    }
                } catch {}
                return best
            }
            // The timeout task returns nil; whichever finishes first ends the race
            // for the fast path, but we prefer a real fix if one has arrived.
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            if let first = await group.next() { best = first }
            group.cancelAll()
            // Cancellation ends liveUpdates; collect its partial best.
            for await result in group where result != nil {
                if best == nil || result!.horizontalAccuracy < best!.horizontalAccuracy { best = result }
            }
            return best
        }
    }
}
