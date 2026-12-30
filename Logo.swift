import SwiftUI

/// The Redline mark: a straight line that swings out into a wave. Traced from the logo artwork.
struct Wave: Shape {
    var swing: Double                          // 0 is a flat line, 1 is the logo
    var peaks = Wave.logo                      // heights in the artwork, up is negative
    static let logo: [Double] = [-34, 45, -78, 104, -158, 158, -104, 77, -45, 34], small: [Double] = [-80, 158, -158, 80]
    static let lead = 50.0, tail = 88.0, gap = 57.1, line = 22.0
    static let ratio = 792.0 / 338.0           // width to height, line included
    var animatableData: Double { get { swing } set { swing = newValue } }

    func path(in r: CGRect) -> Path {
        let flat = peaks.count == Wave.logo.count ? Wave.tail : 0, span = 2 * (flat + Wave.lead) + Double(peaks.count - 1) * Wave.gap, s = r.width / span
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: r.minX + x * s, y: r.midY + y * s * swing) }
        var out = Path(), x = flat, y = 0.0
        out.move(to: p(0, 0)); out.addLine(to: p(x, 0))
        for (i, next) in (peaks + [0]).enumerated() {
            let w = i == 0 || i == peaks.count ? Wave.lead : Wave.gap
            out.addCurve(to: p(x + w, next), control1: p(x + w * 0.44, y), control2: p(x + w * 0.56, next)); x += w; y = next
        }
        out.addLine(to: p(x + flat, 0)); return out
    }
}
extension Color { static let redline = Color(red: 1, green: 0.122, blue: 0.165) }

/// Draws the app icon files. Run through `Redline icon <folder>`.
@MainActor func drawIcon(to dir: String) {
    func save<V: View>(_ v: V, _ name: String, _ scale: CGFloat) {
        let r = ImageRenderer(content: v); r.scale = scale
        if let cg = r.cgImage { try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png")) }
    }
    let mark = { (w: CGFloat) in Wave(swing: 1).stroke(Color.redline, style: StrokeStyle(lineWidth: w * 22 / 792, lineJoin: .round)).frame(width: w, height: w * 0.43) }
    save(mark(792).frame(width: 1024, height: 1024).background(.white), "trace", 1)
    for (size, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
        let px = CGFloat(size), body = px * 824 / 1024
        // Small sizes get the simpler, bolder wave, or it would blur into a red smudge.
        let small = px * CGFloat(scale) <= 64
        let wave = small ? AnyView(Wave(swing: 0.6, peaks: Wave.small).stroke(Color.redline, style: StrokeStyle(lineWidth: px * 0.065, lineCap: .round, lineJoin: .round)).frame(width: body * 0.74, height: body * 0.7)) : AnyView(mark(body * 0.86))
        save(wave.frame(width: body, height: body).background(LinearGradient(colors: [.white, Color(white: 0.93)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: body * 0.225, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: px * 0.012, y: px * 0.008).frame(width: px, height: px), "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : ""), CGFloat(scale))
    }
}
