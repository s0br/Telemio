// Reproduce the in-app pulse mark at every macOS icon scale.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let folder = URL(fileURLWithPath: ".build/LieToMe.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for base in [16,32,128,256,512] {
    for scale in 1...2 {
        let n = base * scale
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        ctx.addPath(CGPath(roundedRect: CGRect(x: 92, y: 92, width: 840, height: 840),
                           cornerWidth: 191, cornerHeight: 191, transform: nil))
        ctx.clip()
        let bg = CGGradient(colorSpace: colorSpace, colorComponents: [
            0.015, 0.036, 0.067, 1, 0.06, 0.14, 0.165, 1], locations: [0,1], count: 2)!
        ctx.drawLinearGradient(bg, start: .zero, end: CGPoint(x: 512, y: 1024), options: [.drawsAfterEndLocation])
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(58)
        ctx.setStrokeColor(CGColor(red: 0.08, green: 0.94, blue: 0.84, alpha: 1))
        for x in [CGFloat(241), 783] {
            for y in [CGFloat(241), 783] {
                ctx.move(to: CGPoint(x: x, y: y == 241 ? 367 : 657))
                ctx.addLine(to: CGPoint(x: x, y: y))
                ctx.addLine(to: CGPoint(x: x == 241 ? 367 : 657, y: y))
            }
        }
        ctx.strokePath()
        ctx.move(to: CGPoint(x: 297, y: 502))
        for (x,y) in [(404,502),(461,661),(536,359),(608,555),(649,502),(727,502)] {
            ctx.addLine(to: CGPoint(x: x, y: y))
        }
        ctx.setStrokeColor(CGColor(red: 0.78, green: 1, blue: 0.97, alpha: 1))
        ctx.strokePath()
        let filename = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        let out = CGImageDestinationCreateWithURL(folder.appendingPathComponent(filename) as CFURL,
                                                   UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(out, ctx.makeImage()!, nil)
        guard CGImageDestinationFinalize(out) else { exit(1) }
    }
}

// Each modern icon-family entry contains a PNG, prefixed by its type and total chunk length.
func block(_ id: String, _ payload: Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    return Data(id.utf8) + withUnsafeBytes(of: &length) { Data($0) } + payload
}
var family = Data()
for (id, name) in [("icp4","16x16"), ("ic11","16x16@2x"), ("icp5","32x32"), ("ic12","32x32@2x"),
                   ("ic07","128x128"), ("ic13","128x128@2x"), ("ic08","256x256"),
                   ("ic14","256x256@2x"), ("ic09","512x512"), ("ic10","512x512@2x")] {
    let url = folder.appendingPathComponent("icon_" + name + ".png")
    family.append(block(id, try Data(contentsOf: url)))
}
let target = URL(fileURLWithPath: "Assets/LieToMe.icns")
try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
try block("icns", family).write(to: target)
