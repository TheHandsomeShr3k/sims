import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let brand = URL(fileURLWithPath: CommandLine.arguments[2])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}
func png(size: Int) throws -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }
    let transform = AffineTransform(scale: CGFloat(size) / 1024)
    (transform as NSAffineTransform).concat()
    let tile = NSBezierPath(roundedRect: NSRect(x: 24, y: 24, width: 976, height: 976), xRadius: 222, yRadius: 222)
    color(0xE8F1DD).setFill(); tile.fill(); tile.addClip()
    color(0xCBE7F3).setFill()
    NSBezierPath(ovalIn: NSRect(x: -80, y: 290, width: 1190, height: 420)).fill()
    if let wordmark = NSImage(contentsOf: brand.appendingPathComponent("sims-wordmark-light@3x.png")) {
        wordmark.draw(in: NSRect(x: 105, y: 370, width: 814, height: 326))
    }
    color(0xABD8CE).setFill()
    NSBezierPath(ovalIn: NSRect(x: -140, y: -280, width: 1500, height: 560)).fill()
    color(0xD1EAA6).setFill()
    NSBezierPath(ovalIn: NSRect(x: -80, y: -320, width: 1200, height: 560)).fill()
    return rep.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        try png(size: size * scale).write(to: destination.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
func bigEndianBytes(_ value: UInt32) -> Data {
    var value = value.bigEndian
    return withUnsafeBytes(of: &value) { Data($0) }
}
var representations = Data()
for (type, size) in [("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024)] {
    let data = try png(size: size)
    representations.append(Data(type.utf8))
    representations.append(bigEndianBytes(UInt32(data.count + 8)))
    representations.append(data)
}
var icon = Data("icns".utf8)
icon.append(bigEndianBytes(UInt32(representations.count + 8)))
icon.append(representations)
let iconURL = destination.deletingLastPathComponent().appendingPathComponent("AppIcon.icns")
try icon.write(to: iconURL)
guard NSImage(contentsOf: iconURL) != nil else { fatalError("App icon could not be decoded") }
