import SwiftUI
import UIKit

/// Share sheet → rlog: what's being saved, an editable note, CANCEL and SAVE at the bottom
/// (SAVE bottom-right, where DONE sits in the app).
struct ShareView: View {
    @Bindable var model: ShareModel
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("RLOG").label()
                Spacer()
                Text(model.createdAt.clock).label()
            }
            if model.loading || !model.items.isEmpty { mediaStrip }
            VStack(alignment: .leading, spacing: 6) {
                Text("NOTE").label()
                TextField("Add a note…", text: $model.text, axis: .vertical)
                    .font(Theme.font(14))
                    .lineLimit(3...8)
                    .padding(12)
                    .frame(minHeight: 76, alignment: .topLeading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg.opacity(0.3), lineWidth: 1.5))
            }
            Spacer(minLength: 0)
            if let error = model.error {
                Text(error).font(Theme.font(12)).foregroundStyle(Theme.pink)
            }
            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text("CANCEL")
                        .font(Theme.font(16, .bold))
                        .tracking(1.6)
                        .frame(maxWidth: .infinity, minHeight: 68)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OutlineButtonStyle(radius: 14))
                Button(model.saving ? "SAVING" : "SAVE") {
                    Task { if await model.save() { onSave() } }
                }
                .buttonStyle(ChunkyButtonStyle())
                .disabled(!model.canSave)
                .opacity(model.canSave || model.saving ? 1 : 0.4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .foregroundStyle(Theme.fg)
        .background(Theme.bg.ignoresSafeArea())
    }

    private var mediaStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.items) { item in
                    Group {
                        if item.kind == .audio {
                            VStack(spacing: 6) {
                                PixelIcon.waveform.frame(width: 20)
                                Text("AUDIO").font(Theme.font(10)).tracking(1)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.fg, lineWidth: 1.5))
                        } else if let thumb = item.thumbnail {
                            Image(uiImage: thumb).resizable().scaledToFill()
                        } else {
                            Theme.surface
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if model.loading {
                    ProgressView().frame(width: 64, height: 64)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .frame(height: 64)
    }
}

/// Principal class of the extension (NSExtensionPrincipalClass in project.yml).
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let model = ShareModel(providers: providers)
        let root = ShareView(
            model: model,
            onCancel: { [weak self] in
                model.discard()
                self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
            },
            onSave: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) })

        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
    }
}
