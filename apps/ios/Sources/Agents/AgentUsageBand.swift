import SwiftUI
import spacesdevicecore
import spacesterminalcore

/// The weekly limit left for each coding agent, as a header band and one meter row per Claude Code device
/// or Codex account, atop the Agents tab's list. Nothing renders until an agent reports.
struct AgentUsageBand: View {
    let entries: [AgentUsageEntry]

    var body: some View {
        if !entries.isEmpty {
            HeaderBand {
                Text("Weekly limit left").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
            }.accessibilityIdentifier("agents.band.usage").bandListHeaderRow()
            ForEach(entries) { entry in AgentUsageRow(entry: entry).bandListRow() }
        }
    }
}

private struct AgentUsageRow: View {
    let entry: AgentUsageEntry

    private static let tickWidth: CGFloat = 2

    private var isLow: Bool { AgentUsageSummary.isLow(percentLeft: entry.percentLeft) }
    private var agentName: String { entry.agent == .claudeCode ? "Claude Code" : "Codex" }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(agentName) · \(entry.title)").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(entry.percentLeft)%").font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(
                    isLow ? Theme.orange : Theme.text)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.border)
                    Capsule().fill(isLow ? Theme.orange : Theme.accent).frame(width: max(5, proxy.size.width * CGFloat(entry.percentLeft) / 100))
                    // The even-pace tick, kept inside the track at 0% and 100%.
                    Capsule().fill(Theme.text).frame(width: Self.tickWidth, height: 13).offset(
                        x: min(max(proxy.size.width * CGFloat(entry.evenPacePercentLeft) / 100 - Self.tickWidth / 2, 0), proxy.size.width - Self.tickWidth))
                }
            }.frame(height: 5)
            // Wraps instead of truncating: the row has no action that could reveal a cut-off reset or as-of time.
            Text(AgentUsageSummary.detailTextWithDevices(for: entry)).font(.system(size: 11, design: .monospaced)).foregroundStyle(
                Theme.mutedSecondary
            ).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 9).padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
            .accessibilityValue(AgentUsageSummary.evenPaceText(for: entry)).accessibilityIdentifier("agents.usage.\(entry.id)")
    }
}
