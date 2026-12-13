import SwiftUI

struct MomentumStrip: View {
    let snapshot: CoachSnapshot
    let time: Double
    let goal: String
    let onSeek: (Double) -> Void

    private var last: Milestone? { snapshot.milestones.last }
    private var color: Color {
        guard let level = last?.level else { return HUDStyle.secondary }
        return level == 0 ? HUDStyle.gold : level >= 3 ? HUDStyle.mint : HUDStyle.aqua
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let inset: CGFloat = width < 900 ? 10 : 17
            HStack(spacing: inset) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(goal, systemImage: "scope")
                        .foregroundStyle(HUDStyle.secondary)
                        .font(.system(size: 11, weight: .semibold))
                    Text(snapshot.status)
                        .font(.system(size: width < 1000 ? 16 : 19, weight: .bold))
                        .foregroundStyle(color)
                        .lineLimit(1).minimumScaleFactor(0.74)
                    HStack(spacing: 8) {
                        GeometryReader { bar in
                            Capsule().fill(.white.opacity(0.16))
                            if let share = snapshot.talkShare {
                                Capsule().fill(HUDStyle.aqua)
                                    .frame(width: max(0, min(1, share)) * bar.size.width)
                            }
                        }.frame(height: 7)
                        Text("Talk time " + (snapshot.talkShare.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "—"))
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .fixedSize()
                    }
                }.frame(width: width * 0.27, alignment: .leading)
                Rectangle().fill(.white.opacity(0.22)).frame(width: 1)
                graph.frame(width: width * 0.26)
                Rectangle().fill(.white.opacity(0.22)).frame(width: 1)
                guidance.frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, inset).padding(.vertical, 10)
            .frame(width: width, height: geo.size.height)
        }
        .foregroundStyle(.white)
        .background {
            RoundedRectangle(cornerRadius: 15)
                .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.13, blue: 0.14), HUDStyle.panel],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .strokeBorder(HUDStyle.aqua.opacity(0.55), lineWidth: 1)
        }
    }

    private var graph: some View {
        VStack(spacing: 4) {
            HStack {
                Text("BUYER SIGNALS").tracking(1)
                Spacer()
                Text("\(snapshot.milestones.count)").monospacedDigit()
            }.font(.system(size: 9, weight: .bold)).foregroundStyle(HUDStyle.secondary)
            GeometryReader { geo in
                Canvas { ctx, size in
                    for i in 0...4 {
                        let x = CGFloat(i) * size.width / 4
                        ctx.hudLine(CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height), .white.opacity(0.12))
                    }
                    guard time > 0 else { return }
                    var points: [CGPoint] = []
                    for mark in snapshot.milestones {
                        let x = size.width * mark.time / time
                        let y = 5 + max(0, size.height - 10) * (1 - Double(mark.level) / 4)
                        points.append(CGPoint(x: x, y: y))
                    }
                    guard let first = points.first else { return }
                    var trace = Path()
                    trace.move(to: first)
                    var previous = first
                    for p in points.dropFirst() {
                        trace.addLine(to: CGPoint(x: p.x, y: previous.y))
                        trace.addLine(to: p)
                        previous = p
                    }
                    trace.addLine(to: CGPoint(x: size.width, y: previous.y))
                    var fill = trace
                    fill.addLine(to: CGPoint(x: size.width, y: size.height))
                    fill.addLine(to: CGPoint(x: first.x, y: size.height))
                    fill.closeSubpath()
                    ctx.fill(fill, with: .linearGradient(Gradient(colors: [HUDStyle.aqua.opacity(0.38), .clear]),
                              startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    ctx.stroke(trace, with: .color(HUDStyle.aqua), lineWidth: 1.65)
                    for (p, mark) in zip(points, snapshot.milestones) {
                        let dot = mark.level == 0 ? HUDStyle.gold : HUDStyle.mint
                        ctx.hudDot(p, 5, dot.opacity(0.2))
                        ctx.hudDot(p, 2.8, dot)
                    }
                }
                .overlay {
                    if last == nil {
                        Text("No milestones yet").font(.caption).foregroundStyle(HUDStyle.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { tap in
                    let target = HUDTime.seconds(x: tap.x, width: geo.size.width, duration: time)
                    if let mark = snapshot.milestones.min(by: { abs($0.time - target) < abs($1.time - target) }) {
                        onSeek(mark.time)
                    }
                }
                .help("Select a transcript milestone. Levels run from a blocker to an action with an owner and date.")
            }
            HStack {
                Text("Start")
                Spacer()
                Text(HUDTime.clock(time))
            }.font(.system(size: 10)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
        }
    }

    private var guidance: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let mark = last {
                Button { onSeek(mark.time) } label: {
                    Label(mark.label + "  ·  " + HUDTime.clock(mark.time),
                          systemImage: mark.level == 4 ? "checkmark.circle.fill" : "flag.fill")
                        .lineLimit(1).minimumScaleFactor(0.8)
                }.buttonStyle(.plain).foregroundStyle(color).help(mark.evidence)
            } else {
                Label("Sales coach", systemImage: "bubble.left.and.bubble.right").foregroundStyle(.white)
            }
            Rectangle().fill(.white.opacity(0.17)).frame(height: 1)
            Text(snapshot.prompt.isEmpty ? "TRANSCRIPT" : "SUGGESTED QUESTION")
                .tracking(0.8).font(.system(size: 9, weight: .bold)).foregroundStyle(HUDStyle.aqua)
            Text(snapshot.prompt.isEmpty ? placeholder : snapshot.prompt)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2).minimumScaleFactor(0.82)
        }
        .font(.system(size: 12, weight: .semibold))
        .help(snapshot.flags.joined(separator: " "))
    }

    private var placeholder: String {
        if let flag = snapshot.flags.first { return flag }
        return snapshot.status == "Awaiting transcript"
            ? "Attach captions or play to the first spoken line."
            : "Waiting for a labelled buyer turn."
    }
}
