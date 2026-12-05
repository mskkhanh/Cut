import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let sky = CGColor(red: 0.38, green: 0.51, blue: 1, alpha: 1)
let ink = CGColor(red: 0.15, green: 0.22, blue: 0.76, alpha: 1)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let gradient = CGGradient(colorsSpace: colorSpace, colors: [ink, sky] as CFArray, locations: [0, 1])!
var entries = Data()
func bigEndian(_ value: Int) -> Data {
    var integer = UInt32(value).bigEndian
    return Data(bytes: &integer, count: 4)
}
let representations = [(16, "icp4"), (32, "icp5"), (64, "icp6"), (128, "ic07"),
                       (256, "ic08"), (512, "ic09"), (1024, "ic10"),
                       (32, "ic11"), (64, "ic12"), (256, "ic13"), (512, "ic14")]
for (dimension, type) in representations {
        let canvas = CGContext(data: nil, width: dimension, height: dimension, bitsPerComponent: 8,
                               bytesPerRow: 0, space: colorSpace,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let scale = CGFloat(dimension) / 1024
        canvas.scaleBy(x: scale, y: scale)
        let tile = CGRect(x: 99, y: 99, width: 826, height: 826)
        canvas.addPath(CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil))
        canvas.clip()
        canvas.drawLinearGradient(gradient, start: CGPoint(x: 242, y: 133), end: CGPoint(x: 765, y: 906),
                                  options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        canvas.setStrokeColor(CGColor(gray: 1, alpha: 1))
        canvas.setLineWidth(42)
        canvas.setLineCap(.round)
        canvas.strokeEllipse(in: CGRect(x: 289, y: 299, width: 144, height: 144))
        canvas.strokeEllipse(in: CGRect(x: 542, y: 299, width: 144, height: 144))
        canvas.move(to: CGPoint(x: 418, y: 416))
        canvas.addLine(to: CGPoint(x: 692, y: 687))
        canvas.move(to: CGPoint(x: 555, y: 417))
        canvas.addLine(to: CGPoint(x: 311, y: 687))
        canvas.strokePath()
        let bytes = NSMutableData()
        let writer = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, canvas.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        entries.append(contentsOf: type.utf8)
        entries.append(bigEndian(bytes.length + 8))
        entries.append(bytes as Data)
}
var icon = Data("icns".utf8)
icon.append(bigEndian(entries.count + 8))
icon.append(entries)
try icon.write(to: destination)
