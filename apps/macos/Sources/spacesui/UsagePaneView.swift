import AppKit
import spacesdevicecore
import spacesterminalcore

/// The Usage pane's views: header, subtitle, one card per supported coding agent, and the footnote. Each
/// card lists a line per account with its meter. The set of lines is small and
/// changes only when a reading does, so `update` rebuilds the card contents instead of diffing them.
@MainActor final class UsagePaneView: NSObject {
    let stack = PaneLayout.makeStack()
    var onOpenCodingAgentSettings: (() -> Void)?

    private let claudeCard = UsageCardView(title: "Claude Code", caption: "updated after each reply")
    private let codexCard = UsageCardView(title: "Codex", caption: "live")

    override init() {
        super.init()
        let header = PaneHeaderView(title: "Usage")
        let subtitle = NSTextField(wrappingLabelWithString: "How much of each coding agent's weekly limit is left.")
        subtitle.font = Typography.metadata
        subtitle.textColor = Theme.muted
        subtitle.preferredMaxLayoutWidth = 520
        let footnote = NSTextField(
            wrappingLabelWithString:
                "Claude Code reports its limit only after a reply, so an account you haven't used lately shows its last reading. Other agents are not supported yet."
        )
        footnote.font = Typography.caption
        footnote.textColor = Theme.muted
        footnote.preferredMaxLayoutWidth = 560

        for view in [header, subtitle, claudeCard, codexCard, footnote] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(8, after: header)
        for view in [header, claudeCard, codexCard, footnote] { constrainFormFieldToFillWidth(view, in: stack) }
    }

    /// While no device has a Claude Code reading the card links to Settings: the statusline that records
    /// the reading is installed with the hooks, and hooks installed by an earlier Spaces lack it.
    func update(entries: [AgentUsageEntry]) {
        claudeCard.update(
            entries: entries.filter { $0.agent == .claudeCode },
            emptyText: "No reading yet. Update Claude Code's hooks in Settings, then send a message in Claude Code.",
            action: ("Open Coding Agents settings", { [weak self] in self?.onOpenCodingAgentSettings?() }))
        codexCard.update(
            entries: entries.filter { $0.agent == .codex }, emptyText: "No reading. Codex reports once it is installed and signed in with ChatGPT.",
            action: nil)
    }
}

/// One agent's card: its name with a caption beside it, then a line per entry.
@MainActor final class UsageCardView: NSView {
    private let linesStack = NSStackView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButtonHost = NSStackView()
    private var actionHandler: (() -> Void)?

    init(title: String, caption: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Theme.cardCornerRadius
        layer?.borderWidth = 1
        bindAppearanceReactiveLayer(self) { view in
            view.layer?.backgroundColor = Theme.surface.cgColor
            view.layer?.borderColor = Theme.border.cgColor
        }

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = Typography.cardTitle
        titleLabel.textColor = Theme.text
        let captionLabel = NSTextField(labelWithString: caption)
        captionLabel.font = Typography.caption
        captionLabel.textColor = Theme.muted
        let heading = NSStackView(views: [titleLabel, captionLabel])
        heading.orientation = .horizontal
        heading.alignment = .firstBaseline
        heading.spacing = 8

        linesStack.orientation = .vertical
        linesStack.alignment = .leading
        linesStack.spacing = 12
        emptyLabel.font = Typography.metadata
        emptyLabel.textColor = Theme.muted
        emptyLabel.isHidden = true
        actionButtonHost.orientation = .horizontal

        let content = NSStackView(views: [heading, linesStack, emptyLabel, actionButtonHost])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = Theme.cardContentInsets
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let inset = Theme.cardContentInsets.left + Theme.cardContentInsets.right
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            linesStack.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -inset),
            emptyLabel.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -inset),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) not available") }

    func update(entries: [AgentUsageEntry], emptyText: String?, action: (title: String, handler: () -> Void)?) {
        for view in linesStack.arrangedSubviews {
            linesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for entry in entries {
            let line = UsageLineView(entry: entry)
            linesStack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: linesStack.widthAnchor).isActive = true
        }
        for view in actionButtonHost.arrangedSubviews {
            actionButtonHost.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        actionHandler = action?.handler
        if let action, entries.isEmpty {
            actionButtonHost.addArrangedSubview(QuietButton(title: action.title, target: self, action: #selector(actionTapped)))
        }
        let text = entries.isEmpty ? emptyText : nil
        emptyLabel.stringValue = text ?? ""
        emptyLabel.isHidden = text == nil
    }

    @objc private func actionTapped() { actionHandler?() }
}

/// One entry: its account email with the plan beneath it, the meter, the percent left, and when the
/// window resets.
@MainActor final class UsageLineView: NSView {
    private static let nameWidth: CGFloat = 210
    /// How far a long email truncates before the detail column starts wrapping.
    private static let nameMinimumWidth: CGFloat = 150
    private static let percentWidth: CGFloat = 76
    /// Fixed, not hugging its text, so every row's bar and percent line up across both cards.
    private static let detailWidth: CGFloat = 240
    private static let barHeight: CGFloat = 6
    private static let paceTickWidth: CGFloat = 2
    private static let paceTickOverhang: CGFloat = 5
    private static let trackMinimumWidth: CGFloat = 48

    init(entry: AgentUsageEntry) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let isLow = AgentUsageSummary.isLow(percentLeft: entry.percentLeft)

        let nameLabel = NSTextField(labelWithString: entry.accountEmail)
        nameLabel.font = Typography.controlLabel
        nameLabel.textColor = Theme.text
        nameLabel.lineBreakMode = .byTruncatingTail
        var nameViews: [NSView] = [nameLabel]
        if let planTitle = entry.planTitle {
            let plan = NSTextField(labelWithString: planTitle)
            plan.font = Typography.caption
            plan.textColor = Theme.muted
            plan.lineBreakMode = .byTruncatingTail
            nameViews.append(plan)
        }
        let names = NSStackView(views: nameViews)
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = 1

        let track = ColoredBackgroundView()
        track.fillColor = Theme.border
        track.cornerRadius = Self.barHeight / 2
        track.translatesAutoresizingMaskIntoConstraints = false
        let fill = ColoredBackgroundView()
        fill.fillColor = isLow ? Theme.orange : Theme.accent
        fill.cornerRadius = Self.barHeight / 2
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(fill)
        NSLayoutConstraint.activate([
            track.heightAnchor.constraint(equalToConstant: Self.barHeight), fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.topAnchor.constraint(equalTo: track.topAnchor), fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(CGFloat(entry.percentLeft) / 100, 0.01)),
        ])

        // The even-pace tick is added after the fill so it draws on top. It overhangs the track vertically,
        // which relies on no ancestor clipping its layer. The guide spans the track up to the pace position
        // (a multiplier cannot be zero, hence the floor); the tick is centered on the guide's end, and the
        // required inequalities pin it inside the track at 0% and 100%.
        let tick = ColoredBackgroundView()
        tick.fillColor = Theme.text
        tick.cornerRadius = Self.paceTickWidth / 2
        tick.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(tick)
        let paceGuide = NSLayoutGuide()
        track.addLayoutGuide(paceGuide)
        let paceCenter = tick.centerXAnchor.constraint(equalTo: paceGuide.trailingAnchor)
        paceCenter.priority = NSLayoutConstraint.Priority(750)
        NSLayoutConstraint.activate([
            paceGuide.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            paceGuide.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(CGFloat(entry.evenPacePercentLeft) / 100, 0.001)),
            paceCenter,
            tick.leadingAnchor.constraint(greaterThanOrEqualTo: track.leadingAnchor),
            tick.trailingAnchor.constraint(lessThanOrEqualTo: track.trailingAnchor),
            tick.widthAnchor.constraint(equalToConstant: Self.paceTickWidth),
            tick.topAnchor.constraint(equalTo: track.topAnchor, constant: -Self.paceTickOverhang),
            tick.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: Self.paceTickOverhang),
        ])
        track.toolTip = AgentUsageSummary.evenPaceText(for: entry)

        let percent = NSTextField(labelWithString: "\(entry.percentLeft)% left")
        percent.font = Typography.tabularDigits(Typography.controlLabel)
        percent.textColor = isLow ? Theme.orange : Theme.text
        percent.alignment = .right
        // The run-out estimate sits on its own line above the reset, so the fixed-width column (and with it
        // the bars) stays aligned across rows whether or not a row has an estimate.
        // Detail lines wrap by word, two lines at most, so a narrowed column keeps the times readable.
        // `preferredMaxLayoutWidth` stays at its automatic 0 so the wrap follows the column's width.
        func detailLabel(_ text: String) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = Typography.metadata
            label.textColor = Theme.muted
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.cell?.usesSingleLineMode = false
            label.maximumNumberOfLines = 2
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return label
        }
        var detailLines = [detailLabel(AgentUsageSummary.detailText(for: entry, includesRunsOut: false))]
        if let runsOut = AgentUsageSummary.runsOutText(for: entry) { detailLines.insert(detailLabel(runsOut), at: 0) }
        let detail = NSStackView(views: detailLines)
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 1
        for line in detailLines { line.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true }
        for label in nameViews.compactMap({ $0 as? NSTextField }) { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        let row = NSStackView(views: [names, track, percent, detail])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        track.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        // In a wide pane every column keeps its width and the bar takes the rest. In a narrow one the names
        // truncate first, down to `nameMinimumWidth`, then the detail wraps, then the names shrink further,
        // down to the bar's minimum: the wrapped times matter more than a long email, and the same
        // constraints on every row keep the columns aligned.
        let detailWidth = detail.widthAnchor.constraint(equalToConstant: Self.detailWidth)
        detailWidth.priority = NSLayoutConstraint.Priority(749)
        let namesWidth = names.widthAnchor.constraint(equalToConstant: Self.nameWidth)
        namesWidth.priority = NSLayoutConstraint.Priority(748)
        let namesMinimumWidth = names.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.nameMinimumWidth)
        namesMinimumWidth.priority = NSLayoutConstraint.Priority(750)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            track.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.trackMinimumWidth),
            percent.widthAnchor.constraint(equalToConstant: Self.percentWidth),
            names.widthAnchor.constraint(lessThanOrEqualToConstant: Self.nameWidth), namesWidth, namesMinimumWidth,
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: Self.detailWidth), detailWidth,
        ])
        setAccessibilityElement(true)
        let accessibilityParts = [entry.accountEmail, entry.planTitle, "\(entry.percentLeft)% left", AgentUsageSummary.detailText(for: entry), AgentUsageSummary.evenPaceText(for: entry)]
        setAccessibilityLabel(accessibilityParts.compactMap { $0 }.joined(separator: ", "))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) not available") }
}
