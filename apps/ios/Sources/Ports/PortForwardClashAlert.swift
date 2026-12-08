import SwiftUI

/// The alert a tapped loopback link raises when its port is already taken on this iPhone.
private struct PortForwardClashAlert: ViewModifier {
    @Bindable var model: TerminalViewerModel

    func body(content: Content) -> some View {
        content.alert(
            model.portForwardClash?.title ?? "",
            isPresented: Binding(get: { model.portForwardClash != nil }, set: { if !$0 { model.dismissPortForwardClash() } }),
            presenting: model.portForwardClash
        ) { prompt in
            if let suggested = prompt.clash.suggestedLocalPort {
                Button("Use \(suggested)") { Task { await model.usePortForwardClashSuggestion(prompt) } }
            }
            Button("Show Ports") { model.showPortsFromClash() }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
    }
}

extension View { func portForwardClashAlert(model: TerminalViewerModel) -> some View { modifier(PortForwardClashAlert(model: model)) } }
