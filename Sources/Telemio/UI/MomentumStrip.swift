import SwiftUI

/// This chart orders observed *transcript* milestones. A point can move down
/// after a blocker. Neither a face nor an audio reading can advance the goal.
struct GoalTrail {
    let marks: [Milestone]
    let now: Double

    init(_ milestones: [Milestone], at time: Double) {
        let limit = time.isFinite ? max(0, time) : 0
        now = limit
        marks = milestones.filter { $0.time.isFinite && (0...limit).contains($0.time) }
            .sorted { $0.time < $1.time }
    }

    func closest(to seconds: Double) -> Milestone? {
        guard seconds.isFinite else { return nil }
        return marks.min { abs($0.time - seconds) < abs($1.time - seconds) }
    }

    var rising: Bool {
        guard let last = marks.last, last.level > 0, last.label != "Seller proposed a step",
              let prior = marks.dropLast().last(where: { $0.time < last.time }) else { return false }
        return last.level > prior.level
    }

    static func openingQuestion(_ goal: String) -> String {
        switch goal {
        case "Start a pilot": "What would you want to learn from a pilot?"
        case "Qualify budget": "What budget range are you working with?"
        case "Reach a decision": "What do you need to make a decision?"
        case "Agree a next step", "": "What would be a useful next step for your team?"
        default: "What would a successful outcome look like for you?"
        }
    }

    static func compact(_ label: String) -> String {
        switch label {
        case "Buyer stated a budget": return "Budget stated"
        case "Pricing question": return "Pricing"
        case "Buyer raised a concern": return "Concern"
        case "Buyer declined or paused": return "Paused"
        case "Buyer need or interest": return "Need or interest"
        case "Buyer stated a need": return "Stated need"
        case "Buyer expressed interest": return "Stated interest"
        case "Action with owner and date": return "Owner + date"
        case "Buyer action · date open": return "Date open"
        default: return label
        }
    }

    static func pending(_ candidate: SalesCommitment?) -> String? {
        guard let candidate else { return nil }
        if candidate.conflictingEvidence == true { return "Conflicting replies" }
        switch candidate.stage {
        case .proposed: return "Awaiting reply"
        case .conditional: return "Check conditions"
        case .declined: return "Revisit terms"
        case .accepted:
            if candidate.owner.isEmpty { return "No owner set" }
            if candidate.deadline.isEmpty { return "No date set" }
            return nil
        case .open: return nil
        }
    }
}

struct MomentumStrip: View {
    let snapshot: CoachSnapshot
    let time: Double
    let goal: String
    let onSeek: (Double) -> Void
    var onSetup: (() -> Void)? = nil

    var body: some View {
        let trail = GoalTrail(snapshot.milestones, at: time)
        GeometryReader { geo in
            let width = geo.size.width
            let inset: CGFloat = min(22, max(9, width * 0.014))
            let scale = max(0.76, min(1.22, width / 1100, geo.size.height / 96))
            HStack(spacing: inset) {
                Group {
                    if let onSetup {
                        Button(action: onSetup) { goalPanel(trail, scale) }
                            .buttonStyle(.plain)
                            .help("Set your meeting goal and speaker roles")
                    } else {
                        goalPanel(trail, scale)
                    }
                }
                .frame(width: width * (width < 675 ? 0.36 : 0.255), alignment: .leading)
                divider
                if width >= 675 {
                    GoalChart(trail: trail, scale: scale, onSeek: onSeek)
                        .frame(width: width * (width < 900 ? 0.24 : 0.29))
                    divider
                }
                guidance(trail, scale).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, inset * 1.2).padding(.vertical, max(7, geo.size.height * 0.115))
            .frame(width: width, height: geo.size.height)
        }
        .foregroundStyle(.white)
        .background {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            shape.fill(LinearGradient(colors: [Color(red: 0.04, green: 0.14, blue: 0.15),
                                               Color(red: 0.065, green: 0.095, blue: 0.11),
                                               Color(red: 0.04, green: 0.105, blue: 0.12)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(HUDStyle.aqua.opacity(0.035), lineWidth: 7)
            shape.strokeBorder(HUDStyle.aqua.opacity(0.84), lineWidth: 1.1)
        }
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.37)).frame(width: 1)
    }

    private func goalPanel(_ trail: GoalTrail, _ scale: CGFloat) -> some View {
        let positive = snapshot.commitment?.stage == .accepted && snapshot.commitment?.conflictingEvidence != true
        let blocker = trail.marks.last?.level == 0 || snapshot.commitment?.stage == .declined || snapshot.commitment?.conflictingEvidence == true
        let rising = trail.rising && !blocker && snapshot.commitment?.stage != .conditional
            && snapshot.commitment?.stage != .proposed
        let color = blocker ? HUDStyle.gold : positive || rising ? HUDStyle.mint : HUDStyle.aqua
        let headline = snapshot.commitment?.conflictingEvidence == true ? "Review replies" : snapshot.status
        let icon = blocker ? "exclamationmark.circle" : rising ? "arrow.up.forward" : positive ? "checkmark.circle" : "scope"
        let share = snapshot.talkShare.flatMap { (0...1).contains($0) ? $0 : nil }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                PulseGlyph().frame(width: 18 * scale, height: 18 * scale)
                Text(goal.isEmpty ? "Meeting goal" : goal).font(.system(size: 14 * scale, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.78)
                if onSetup != nil {
                    Image(systemName: "chevron.down").font(.system(size: 10 * scale, weight: .semibold))
                        .foregroundStyle(HUDStyle.secondary)
                }
            }
            Spacer(minLength: 2)
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 18 * scale, weight: .bold))
                Text(headline).font(.system(size: 21 * scale, weight: .bold))
                    .tracking(-0.36).lineLimit(1).minimumScaleFactor(0.64)
            }
            .foregroundStyle(color)
            .help("Progress follows the latest words about your goal. It does not predict a sale.")
            Spacer(minLength: 2)
            HStack(spacing: 10) {
                GeometryReader { bar in
                    Capsule().fill(.white.opacity(0.22))
                    if let share {
                        Capsule().fill(HUDStyle.aqua).frame(width: bar.size.width * share)
                    }
                }.frame(height: 8 * scale)
                Text("Talk time " + (share.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"))
                    .font(.system(size: 12 * scale, weight: .medium)).monospacedDigit().fixedSize()
            }.help("Your share of labelled caption time. Unavailable when speaker timing is unknown.")
        }.contentShape(Rectangle())
    }

    private func guidance(_ trail: GoalTrail, _ scale: CGFloat) -> some View {
        let mark = trail.marks.last
        let opening = mark == nil && snapshot.status == "Awaiting transcript" && snapshot.prompt.isEmpty
        let need = GoalTrail.pending(snapshot.commitment)
        let label = mark.map { GoalTrail.compact($0.label) }
        let title = label ?? (opening ? "Add captions or log a quote" : "Meeting goals")
        let detail = need ?? (mark != nil && title != snapshot.status ? snapshot.status : nil)
        let highlight = mark?.level == 0 ? HUDStyle.gold : mark == nil ? HUDStyle.aqua : HUDStyle.mint
        let prompt = opening ? GoalTrail.openingQuestion(goal) : snapshot.prompt.isEmpty ? setup : snapshot.prompt
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: mark == nil ? "scope" : mark?.level == 0 ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .foregroundStyle(highlight)
                if let mark {
                    Button { onSeek(mark.turn?.start ?? mark.time) } label: { Text(title) }
                        .buttonStyle(.plain)
                        .help(HUDTime.clock(mark.turn?.start ?? mark.time) + "  " + mark.evidence)
                } else {
                    Text(title)
                }
                if let detail, detail != title {
                    Text("│").foregroundStyle(.white.opacity(0.46)).fontWeight(.light)
                    Image(systemName: need == nil && snapshot.commitment?.stage == .accepted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(need == nil && snapshot.commitment?.stage == .accepted ? HUDStyle.mint : HUDStyle.gold)
                    Text(detail).fontWeight(.medium)
                }
            }
            .font(.system(size: 15 * scale, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.7)
            .help(snapshot.flags.joined(separator: " "))
            Spacer(minLength: 3)
            Rectangle().fill(.white.opacity(0.36)).frame(height: 1)
            Spacer(minLength: 3)
            HStack(spacing: 9) {
                Image(systemName: "bubble.left").font(.system(size: 20 * scale, weight: .medium))
                    .foregroundStyle(HUDStyle.aqua)
                VStack(alignment: .leading, spacing: 2) {
                    Text(opening ? "OPENING QUESTION" : snapshot.prompt.isEmpty ? "NEXT STEP" : "SUGGESTED QUESTION")
                        .tracking(0.7).font(.system(size: 9 * scale, weight: .bold)).foregroundStyle(HUDStyle.aqua)
                    Text(prompt).font(.system(size: 14 * scale, weight: .semibold))
                        .lineLimit(2).minimumScaleFactor(0.77)
                }
            }.help(prompt)
        }
    }

    private var setup: String {
        switch snapshot.status {
        case "Awaiting transcript": "Add captions, transcribe or log a quote to follow your goal."
        case "Choose the buyer side", "Choose the seller side": "Open Goal and assign your team and the buyer."
        case "Awaiting buyer speech": "Play to a buyer’s reply or check speaker roles."
        default: snapshot.flags.first ?? "Review speaker roles and the next completed turn."
        }
    }
}

private struct GoalChart: View {
    let trail: GoalTrail
    let scale: CGFloat
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                draw(context, size: size)
            }
            .contentShape(Rectangle())
            .onTapGesture { tap in
                let seconds = HUDTime.seconds(x: tap.x - 7, width: geo.size.width - 14, duration: trail.now)
                if let nearest = trail.closest(to: seconds) { onSeek(nearest.turn?.start ?? nearest.time) }
            }
            .help("Click a point to replay it. The line connects transcript milestones from blockers to dated actions.")
            .accessibilityLabel("Meeting progress")
            .accessibilityValue(trail.marks.last.map { $0.label + " at " + HUDTime.clock($0.time) } ?? "No milestones yet")
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize) {
        let chart = CGRect(x: 7, y: 16 * scale, width: size.width - 14, height: size.height - 34 * scale)
        guard chart.width > 0, chart.height > 0 else { return }
        for i in 0...4 {
            let x = chart.minX + chart.width * CGFloat(i) / 4
            var line = Path()
            line.move(to: CGPoint(x: x, y: chart.minY - 4))
            line.addLine(to: CGPoint(x: x, y: chart.maxY))
            context.stroke(line, with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 0.65, dash: [3, 3]))
        }
        context.hudLine(CGPoint(x: chart.minX, y: chart.maxY), CGPoint(x: chart.maxX, y: chart.maxY),
                        HUDStyle.aqua.opacity(0.53))
        let font = Font.system(size: 10.5 * scale, weight: .medium)
        context.draw(Text("Start").font(font).foregroundColor(HUDStyle.secondary),
                     at: CGPoint(x: chart.minX, y: size.height), anchor: .bottomLeading)
        context.draw(Text("Now  " + HUDTime.clock(trail.now)).font(font).monospacedDigit().foregroundColor(HUDStyle.secondary),
                     at: CGPoint(x: chart.maxX, y: size.height), anchor: .bottomTrailing)
        guard !trail.marks.isEmpty else {
            context.draw(Text("Meeting progress").font(.system(size: 12.5 * scale, weight: .semibold)).foregroundColor(.white),
                         at: CGPoint(x: chart.midX, y: chart.midY - 10 * scale))
            context.draw(Text("No milestones yet").font(font).foregroundColor(HUDStyle.secondary),
                         at: CGPoint(x: chart.midX, y: chart.midY + 5 * scale))
            return
        }

        let points = trail.marks.map { mark in
            let x = chart.minX + chart.width * (trail.now == 0 ? 1 : mark.time / trail.now)
            let y = chart.maxY - 4 - max(0, chart.height - 8) * CGFloat(min(4, max(0, mark.level))) / 4
            return CGPoint(x: x, y: y)
        }
        guard let first = points.first, let last = points.last else { return }
        var path = Path()
        path.move(to: first)
        var previous = first
        for point in points.dropFirst() {
            let mid = (point.x + previous.x) / 2
            path.addCurve(to: point, control1: CGPoint(x: mid, y: previous.y), control2: CGPoint(x: mid, y: point.y))
            previous = point
        }
        path.addLine(to: CGPoint(x: chart.maxX, y: last.y))
        let gradient = Gradient(colors: [HUDStyle.aqua, HUDStyle.aqua, HUDStyle.mint])
        var area = path
        area.addLine(to: CGPoint(x: chart.maxX, y: chart.maxY))
        area.addLine(to: CGPoint(x: first.x, y: chart.maxY))
        area.closeSubpath()
        context.fill(area, with: .linearGradient(Gradient(colors: [HUDStyle.aqua.opacity(0.54), HUDStyle.aqua.opacity(0.035)]),
                     startPoint: chart.origin, endPoint: CGPoint(x: chart.minX, y: chart.maxY)))
        context.stroke(path, with: .color(HUDStyle.aqua.opacity(0.08)), lineWidth: 8)
        context.stroke(path, with: .color(HUDStyle.aqua.opacity(0.15)), lineWidth: 4.5)
        context.stroke(path, with: .linearGradient(gradient, startPoint: chart.origin,
                       endPoint: CGPoint(x: chart.maxX, y: chart.minY)), lineWidth: 2.3)
        var labels: [CGRect] = []
        for i in points.indices.reversed() {
            let point = points[i], mark = trail.marks[i]
            let newest = i == points.count - 1
            let color = mark.level == 0 || mark.level == 1 ? HUDStyle.gold : HUDStyle.mint
            let radius = newest ? 4.6 * scale : 3.2 * scale
            context.hudDot(point, radius + 4, color.opacity(0.17))
            context.hudDot(point, radius, color)
            guard labels.count < 2 else { continue }
            let label = Text(GoalTrail.compact(mark.label)).font(.system(size: 11.5 * scale, weight: .semibold)).foregroundColor(color)
            let extent = context.resolve(label).measure(in: size)
            guard extent.height < 17 * scale, extent.width < size.width - 4 else { continue }
            let x = min(max(2, point.x - extent.width / 2), size.width - extent.width - 2)
            let rect = CGRect(x: x, y: max(0, point.y - radius - extent.height - 2),
                              width: extent.width, height: extent.height)
            guard !labels.contains(where: { $0.insetBy(dx: -6, dy: -3).intersects(rect) }) else { continue }
            labels.append(rect)
            context.draw(label, at: rect.origin, anchor: .topLeading)
        }
    }
}
