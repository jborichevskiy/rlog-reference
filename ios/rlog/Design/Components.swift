import CoreLocation
import SwiftUI
import UIKit

// MARK: - Header (Home + Capture)

/// On Home, tapping the coordinates starts a track (enhanced location). While one records
/// a pink badge with its distance slides out beside them; tapping the badge asks to end it.
struct StatusHeader: View {
    @Environment(AppModel.self) private var model
    var openSettings: (() -> Void)?
    @State private var confirmEnd = false

    var body: some View {
        let tracking = model.tracker.activeTrackID != nil
        let onHome = openSettings != nil
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(coordinates(short: tracking))
                .font(Theme.font(12))
                .monospacedDigit()
                .foregroundStyle(Theme.fg.opacity(0.55))
                .lineLimit(1)
                // A 44 pt target without moving the label.
                .padding(.vertical, 14).padding(.trailing, 8)
                .contentShape(Rectangle())
                .onTapGesture { if onHome && !tracking { model.startTrack() } }
                .padding(.vertical, -14).padding(.trailing, -8)
                .accessibilityAddTraits(onHome && !tracking ? .isButton : [])
                .accessibilityHint(onHome && !tracking ? "Starts a track" : "")
            if tracking {
                trackBadge(interactive: onHome)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            Spacer()
            SyncButton(sync: model.sync, status: model.syncStatus)
                .padding(.vertical, -12)
            if let openSettings {
                Button(action: openSettings) {
                    Image(systemName: "gearshape").frame(width: 40, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Settings").padding(.vertical, -12)
            }
        }
        .animation(.snappy(duration: 0.3), value: tracking)
        .sensoryFeedback(.impact, trigger: tracking)
    }

    /// "● 2.41 MI" on pink. On Home, tapping it asks whether to end the track.
    @ViewBuilder private func trackBadge(interactive: Bool) -> some View {
        let label = Text("● " + Track.miles(model.tracker.trackMeters))
            .font(Theme.font(9, .bold))
            .tracking(1.1)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Theme.pink, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityLabel("Recording a track, \(Track.miles(model.tracker.trackMeters))")
        if interactive {
            Button { confirmEnd = true } label: {
                // A 44 pt target without moving the badge.
                label.padding(.vertical, 12).padding(.horizontal, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -12).padding(.horizontal, -8)
            .accessibilityHint("Ends the track")
            .confirmationDialog("End this track?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("End track") { model.stopTrack() }
                Button("Keep recording", role: .cancel) {}
            }
        } else {
            label
        }
    }

    /// While a track records, the accuracy makes way for the badge.
    private func coordinates(short: Bool) -> String {
        guard let loc = model.tracker.lastKept else { return "no fix yet" }
        let c = loc.coordinate
        if short { return String(format: "%.4f, %.4f", c.latitude, c.longitude) }
        return String(format: "%.4f, %.4f · ±%.0f m", c.latitude, c.longitude, loc.horizontalAccuracy)
    }
}

// MARK: - Navigation

/// Top-left back link for pushed screens (swipe-back still works).
/// The tap area extends past the label; negative padding keeps it visually in place.
struct BackLink: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button { dismiss() } label: {
            Text("← BACK").font(Theme.font(12, .medium)).tracking(1.4).foregroundStyle(Theme.fg)
                .frame(minHeight: 44)
                .padding(.vertical, 8)
                .padding(.leading, 20)
                .padding(.trailing, 32)
                .contentShape(Rectangle())
        }
        .padding(.vertical, -8)
        .padding(.leading, -20)
    }
}

/// Every screen hides the navigation bar, which makes UIKit disable the edge
/// swipe-back gesture. Re-enable it whenever there's something to pop to.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
