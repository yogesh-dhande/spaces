import AppKit
import Testing
import spacesdevicecore
import spacesterminalcore

@testable import spacesui

/// The Usage pane at the widths a real window gives it: its rows must keep the bar, keep every label
/// inside its row, line up across rows, and wrap the times rather than cut them off.
@MainActor @Suite struct UsagePaneViewLayoutTests {
    /// A Friday reset at local noon with the reading taken half a week earlier (local midnight), so both
    /// estimates land before it and the detail text is as wide as a time can be ("12:00 PM", "12:00 AM")
    /// in any time zone.
    private nonisolated static let resets = Calendar.current.date(
        bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_799_971_200 + 12 * 3_600))!
    private nonisolated static let asOf = resets.addingTimeInterval(-3.5 * 86_400)

    static var entries: [AgentUsageEntry] {
        func reading(_ device: String, _ agent: CodingAgent, percent: Int, account: String, email: String) -> DeviceAgentUsageReading {
            DeviceAgentUsageReading(
                deviceID: device, deviceName: device,
                reading: AgentUsageReading(
                    agent: agent, percentLeft: percent, resetsAt: resets, asOf: asOf, accountKey: account, accountEmail: email, planType: "pro"))
        }
        return AgentUsageSummary.entries(from: [
            reading("MacBook Pro", .claudeCode, percent: 25, account: "claude-acct", email: "someone.with.a.long.address@example.com"),
            reading("devbox", .codex, percent: 40, account: "acct", email: "dev@example.com"),
            reading("MacBook Pro", .codex, percent: 40, account: "acct", email: "dev@example.com"),
        ])
    }

    /// The pane as `UsageController` installs it, in a dark-appearance window of `width`.
    static func layOut(width: CGFloat) -> NSView {
        let pane = UsagePaneView()
        pane.update(entries: entries)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 460))
        showScrollableDetailStack(pane.stack, in: container)
        // The container is a plain subview rather than the window's content view: a content view's
        // constraints would grow the window to fit, hiding exactly the overflow this measures.
        let host = NSView(frame: container.frame)
        host.addSubview(container)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setContentSize(container.frame.size)
        container.layoutSubtreeIfNeeded()
        return container
    }

    private static func descendants<T: NSView>(of view: NSView, as _: T.Type) -> [T] {
        view.subviews.flatMap { child -> [T] in
            let own: [T] = (child as? T).map { [$0] } ?? []
            return own + descendants(of: child, as: T.self)
        }
    }

    private static func tracks(in line: NSView) -> [NSView] {
        descendants(of: line, as: ColoredBackgroundView.self).filter { $0.frame.height == 6 && !$0.subviews.isEmpty }
    }

    private static func textWidth(_ label: NSTextField) -> CGFloat {
        (label.stringValue as NSString).size(withAttributes: [.font: label.font as Any]).width
    }

    /// 470 pt of row area is what a 900 pt window leaves after the default 360 pt sidebar and the pane and
    /// card padding (500 pt pane stack, 28 pt of card insets).
    @Test(arguments: [542.0, 900.0]) func rowsKeepTheirBarAndStayInsideTheirCard(width: CGFloat) throws {
        let container = Self.layOut(width: width)
        let lines = Self.descendants(of: container, as: UsageLineView.self)
        #expect(lines.count == 2)

        var trackLeadingXs: [CGFloat] = []
        for line in lines {
            let track = try #require(Self.tracks(in: line).first)
            #expect(track.frame.width >= 48)
            trackLeadingXs.append(track.convert(track.bounds.origin, to: container).x)
            for label in Self.descendants(of: line, as: NSTextField.self) {
                let frame = label.convert(label.bounds, to: line)
                // A text field's frame carries 2 pt of cell padding on each side of its text.
                #expect(frame.minX >= -2.5 && frame.maxX <= line.bounds.width + 2.5, "\(label.stringValue) overflows its row")
            }
            let card = try #require(line.superview?.superview?.superview)
            for label in Self.descendants(of: line, as: NSTextField.self) {
                let frame = label.convert(label.bounds, to: card)
                #expect(frame.maxX <= card.bounds.width + 0.5, "\(label.stringValue) overflows its card")
            }
        }
        #expect(Set(trackLeadingXs).count == 1, "bars start at \(trackLeadingXs)")
    }

    @Test func theEvenPaceTickSitsAtItsFractionOfTheTrack() throws {
        let container = Self.layOut(width: 900)
        let line = try #require(Self.descendants(of: container, as: UsageLineView.self).first)
        let track = try #require(Self.tracks(in: line).first)
        let tick = try #require(track.subviews.last as? ColoredBackgroundView)
        // The reading is taken half a week into the window.
        #expect(abs(tick.frame.midX - track.bounds.width * 0.5) < 0.5)
        #expect(tick.frame.width == 2)
        #expect(tick.frame.minY < 0 && tick.frame.maxY > track.bounds.height, "the tick overhangs the bar")
        #expect(track.toolTip == "Even pace: 50% left")
    }

    @Test func narrowRowsWrapTheirDetailLinesInsteadOfCuttingThemOff() {
        let container = Self.layOut(width: 542)
        let details = Self.descendants(of: container, as: NSTextField.self).filter {
            $0.stringValue.hasPrefix("runs out") || $0.stringValue.hasPrefix("resets")
        }
        #expect(details.count == 4)
        var wrapped = 0
        for label in details {
            // The cell wraps inside its frame minus the text field's own 2 pt padding per side.
            let needed = (label.stringValue as NSString).boundingRect(
                with: NSSize(width: label.frame.width - 4, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: label.font as Any]
            ).height
            #expect(needed <= label.frame.height + 0.5, "\(label.stringValue) is clipped: needs \(needed) pt, has \(label.frame.height)")
            if Self.textWidth(label) > label.frame.width { wrapped += 1 }
        }
        #expect(wrapped > 0, "nothing was narrow enough to wrap")
    }
}
