import AppKit
// Draws the 1024px icon in the same blue and white as Sift, Tell, Tuck, Sill and Upkeep: a white lookout tower on pale legs
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
func rgb(_ h: Int, _ a: Double = 1) -> NSColor { NSColor(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }
func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r) }
func shape(_ p: [(Double, Double)]) -> NSBezierPath { let b = NSBezierPath(); b.move(to: NSPoint(x: p[0].0, y: p[0].1)); p.dropFirst().forEach { b.line(to: NSPoint(x: $0.0, y: $0.1)) }; b.close(); return b }
let tile = box(100, 100, 824, 824, 186)
NSGradient(starting: rgb(0x56B9FF), ending: rgb(0x1560DC))!.draw(in: tile, angle: -90)
tile.addClip()
let white = rgb(0xFAFCFF), pale = rgb(0xCDE5FF), blue = rgb(0x1F7AEC)
func line(_ p: [(Double, Double)], _ w: Double) { let b = NSBezierPath(); b.move(to: NSPoint(x: p[0].0, y: p[0].1)); p.dropFirst().forEach { b.line(to: NSPoint(x: $0.0, y: $0.1)) }; b.lineWidth = w; b.lineCapStyle = .round; b.lineJoinStyle = .round; b.stroke() }
pale.set()
line([(416, 450), (352, 236)], 52); line([(608, 450), (672, 236)], 52)   // legs
line([(396, 384), (650, 268)], 34); line([(628, 384), (374, 268)], 34)   // braces
white.set()
box(356, 470, 312, 200, 36).fill()                                       // cabin
box(300, 436, 424, 68, 34).fill()                                        // platform
let roof = shape([(326, 706), (698, 706), (512, 800)]); roof.lineWidth = 44; roof.lineJoinStyle = .round; roof.fill(); roof.stroke()
blue.set(); box(408, 548, 208, 80, 26).fill()                            // window
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
