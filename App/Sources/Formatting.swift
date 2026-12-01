import HopTraceCore
import SwiftUI

enum Fmt {
    static func ms(_ v: Double?) -> String {
        guard let v else { return "–" }
        if v < 10 { return String(format: "%.2f", v) }
        if v < 100 { return String(format: "%.1f", v) }
        return String(format: "%.0f", v)
    }

    static func pct(_ v: Double) -> String {
        if v == 0 { return "0" }
        if v < 10 { return String(format: "%.1f", v) }
        return String(format: "%.0f", v)
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static let dateTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func interval(_ s: Double) -> String {
        s < 1 ? String(format: "%.0f ms", s * 1000) : (s == s.rounded() ? String(format: "%.0f s", s) : String(format: "%.1f s", s))
    }
}

extension TargetStatus {
    var color: Color {
        switch self {
        case .unknown: return .gray
        case .ok: return .green
        case .warning: return .orange
        case .down: return .red
        }
    }

    var label: String {
        switch self {
        case .unknown: return "No data"
        case .ok: return "OK"
        case .warning(let why): return "Warning: \(why)"
        case .down: return "Down"
        }
    }

    var symbol: String {
        switch self {
        case .unknown: return "circle.dashed"
        case .ok: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .down: return "xmark.octagon"
        }
    }
}

func lossColor(_ pct: Double) -> Color {
    if pct <= 0 { return .primary }
    if pct < 2 { return .yellow }
    return .red
}

/// Small line chart of the newest destination RTTs. Red ticks mark losses.
struct Sparkline: View {
    let values: [Double?]
    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1 else { return }
            let maxV = max(values.compactMap { $0 }.max() ?? 1, 1)
            let step = size.width / CGFloat(max(values.count - 1, 1))
            var path = Path()
            var started = false
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) * step
                guard let v else {
                    started = false
                    ctx.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.red.opacity(0.8)))
                    continue
                }
                let y = size.height - CGFloat(v / maxV) * (size.height - 2) - 1
                if started { path.addLine(to: CGPoint(x: x, y: y)) } else { path.move(to: CGPoint(x: x, y: y)); started = true }
            }
            ctx.stroke(path, with: .color(.accentColor), lineWidth: 1)
        }
    }
}
