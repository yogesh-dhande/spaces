import AppKit
import spacesdevicecore
import spacesterminalcore

/// The Ports pane's views: the forwards open on this Mac, then every listening port on every connected
/// device. The pane is rebuilt only when its content changed, so a poll that finds the same ports
/// leaves the rows (and any hover or scroll position) untouched.
@MainActor final class PortsPaneView: NSObject {
    let stack = PaneLayout.makeStack()
    var onOpenForward: ((SpacesPortForwardKey) -> Void)?
    var onChangePort: ((SpacesPortForwardKey) -> Void)?
    var onStopForward: ((SpacesPortForwardKey) -> Void)?
    var onListingAction: ((PortsPaneContent.ListingRow) -> Void)?

    private enum Columns {
        static let device: CGFloat = 110
        static let port: CGFloat = 56
        static let process: CGFloat = 150
        static let action: CGFloat = 72
    }

    private var shownContent: PortsPaneContent?
    private var forwardsByButton: [NSButton: SpacesPortForwardKey] = [:]
    private var listingByButton: [NSButton: PortsPaneContent.ListingRow] = [:]

    override init() {
        super.init()
        stack.setAccessibilityIdentifier("ports.pane")
    }

    func update(_ content: PortsPaneContent) {
        guard content != shownContent else { return }
        shownContent = content
        forwardsByButton = [:]
        listingByButton = [:]
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let header = PaneHeaderView(title: "Ports")
        stack.addArrangedSubview(header)
        constrainFormFieldToFillWidth(header, in: stack)

        addSection(title: "FORWARDED TO THIS MAC", note: "open until you stop them or the device disconnects")
        if content.forwards.isEmpty {
            addMuted("Nothing is forwarded. Click a localhost link in a remote terminal, or forward a port below.")
        } else {
            for forward in content.forwards { addFill(forwardRow(forward)) }
        }

        addSection(title: "LISTENING ON DEVICES", note: nil)
        if !content.listing.isEmpty {
            addFill(tableHeader())
            for row in content.listing { addFill(listingRow(row)) }
        } else if content.pendingDeviceNames.isEmpty {
            addMuted("No device has a listening port.")
        }
        if !content.pendingDeviceNames.isEmpty { addMuted("Checking \(content.pendingDeviceNames.joined(separator: ", "))…") }

        let footnote = NSTextField(wrappingLabelWithString: "Forwarded ports are listed only above. Updated every 5 seconds while this pane is open.")
        footnote.font = Typography.caption
        footnote.textColor = Theme.muted
        stack.addArrangedSubview(footnote)
        constrainFormFieldToFillWidth(footnote, in: stack)
    }

    // MARK: - Building

    private func addFill(_ view: NSView) {
        stack.addArrangedSubview(view)
        constrainFormFieldToFillWidth(view, in: stack)
    }

    private func addMuted(_ text: String) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = Typography.rowDetail
        label.textColor = Theme.muted
        addFill(label)
    }

    private func addSection(title: String, note: String?) {
        let caption = Self.label(title, font: Typography.metadataTitle, color: Theme.mutedSecondary)
        var views: [NSView] = [caption]
        if let note {
            let noteLabel = Self.label(note, font: Typography.caption, color: Theme.muted)
            noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views += [NSView(), noteLabel]
        }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        addFill(row)
        if let previous = stack.arrangedSubviews.dropLast().last { stack.setCustomSpacing(24, after: previous) }
        stack.setCustomSpacing(8, after: row)
    }

    private func forwardRow(_ forward: PortsPaneContent.ForwardRow) -> NSView {
        let title = Self.label(forward.localhost, font: Typography.monoRowLabel, color: Theme.text)
        var detailText = forward.detail
        if let moved = forward.movedNote { detailText += " · \(moved)" }
        let detail = Self.label(detailText, font: Typography.rowDetail, color: Theme.muted)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let connections = Self.label(forward.connections, font: Typography.rowDetail, color: Theme.muted)
        connections.setContentHuggingPriority(.required, for: .horizontal)
        let open = actionButton("Open", #selector(openForwardTapped(_:)), id: "ports.forward.open.\(forward.key.remotePort)")
        let change = actionButton("Change port", #selector(changePortTapped(_:)), id: "ports.forward.change.\(forward.key.remotePort)")
        let stop = actionButton("Stop", #selector(stopForwardTapped(_:)), id: "ports.forward.stop.\(forward.key.remotePort)")
        for button in [open, change, stop] { forwardsByButton[button] = forward.key }

        let line = NSStackView(views: [text, NSView(), connections, open, change, stop])
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 8
        line.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        return Self.card(line, id: "ports.forward.\(forward.key.deviceID).\(forward.key.remotePort)")
    }

    private func tableHeader() -> NSView {
        let columns: [NSView] = [
            Self.fixed(Self.label("Device", font: Typography.metadataTitle, color: Theme.mutedSecondary), Columns.device),
            Self.fixed(Self.label("Port", font: Typography.metadataTitle, color: Theme.mutedSecondary), Columns.port),
            Self.fixed(Self.label("Process", font: Typography.metadataTitle, color: Theme.mutedSecondary), Columns.process),
            Self.label("Workspace", font: Typography.metadataTitle, color: Theme.mutedSecondary), Self.fixed(NSView(), Columns.action),
        ]
        return Self.line(columns)
    }

    private func listingRow(_ row: PortsPaneContent.ListingRow) -> NSView {
        let workspace = Self.label(
            row.workspace, font: Typography.rowDetail, color: row.workspace == PortsPaneContent.notInWorkspace ? Theme.muted : Theme.text)
        workspace.lineBreakMode = .byTruncatingTail
        workspace.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var workspaceViews: [NSView] = [workspace]
        if row.isConfigured { workspaceViews.append(Self.tag("configured")) }
        workspaceViews.append(NSView())
        let workspaceStack = NSStackView(views: workspaceViews)
        workspaceStack.orientation = .horizontal
        workspaceStack.alignment = .centerY
        workspaceStack.spacing = 6

        let button = actionButton(row.action == .open ? "Open" : "Forward", #selector(listingActionTapped(_:)), id: "ports.listing.action.\(row.id)")
        listingByButton[button] = row
        let columns: [NSView] = [
            Self.fixed(Self.label(row.deviceName, font: Typography.rowDetail, color: Theme.muted), Columns.device),
            Self.fixed(Self.label("\(row.port)", font: Typography.tabularDigits(Typography.rowLabel), color: Theme.text), Columns.port),
            Self.fixed(Self.label(row.process, font: Typography.rowDetail, color: Theme.text), Columns.process), workspaceStack,
            Self.fixed(button, Columns.action),
        ]
        let line = Self.line(columns)
        line.setAccessibilityIdentifier("ports.listing.\(row.id)")
        return line
    }

    private func actionButton(_ title: String, _ action: Selector, id: String) -> QuietButton {
        let button = QuietButton(title: title, target: self, action: action)
        button.attributedTitle = NSAttributedString(string: title, attributes: [.font: Typography.controlLabel, .foregroundColor: Theme.text])
        button.setAccessibilityIdentifier(id)
        return button
    }

    // MARK: - Actions

    @objc private func openForwardTapped(_ sender: NSButton) { if let key = forwardsByButton[sender] { onOpenForward?(key) } }
    @objc private func changePortTapped(_ sender: NSButton) { if let key = forwardsByButton[sender] { onChangePort?(key) } }
    @objc private func stopForwardTapped(_ sender: NSButton) { if let key = forwardsByButton[sender] { onStopForward?(key) } }
    @objc private func listingActionTapped(_ sender: NSButton) { if let row = listingByButton[sender] { onListingAction?(row) } }

    // MARK: - Pieces

    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private static func fixed(_ view: NSView, _ width: CGFloat) -> NSView {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        return view
    }

    private static func line(_ columns: [NSView]) -> NSStackView {
        let line = NSStackView(views: columns)
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = TableGrid.spacing
        line.edgeInsets = NSEdgeInsets(top: 4, left: TableGrid.horizontalInset, bottom: 4, right: TableGrid.horizontalInset)
        return line
    }

    private static func tag(_ text: String) -> NSView {
        let label = Self.label(text, font: Typography.caption, color: Theme.muted)
        let container = ColoredBackgroundView()
        container.fillColor = Theme.chipBg
        container.cornerRadius = 4
        container.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -1),
        ])
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)
        return container
    }

    private static func card(_ content: NSView, id: String) -> NSView {
        let card = ColoredBackgroundView()
        card.fillColor = Theme.surface
        card.cornerRadius = Theme.cardCornerRadius
        bindAppearanceReactiveLayer(card) { view in
            view.layer?.borderWidth = 1
            view.layer?.borderColor = Theme.border.cgColor
        }
        card.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor), content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            content.topAnchor.constraint(equalTo: card.topAnchor), content.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.setAccessibilityIdentifier(id)
        return card
    }
}
