import CoreGraphics
import XCTest

/// The sRGB pixels of what `draw` puts in a bitmap of this size, row by row from the top. XenonUITests compiles this too.
func pixels(width: Int = 1, height: Int = 1,
            drawing draw: (CGContext) throws -> Void) throws -> [(red: Int, green: Int, blue: Int)] {
    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    try draw(context)
    let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
    return withExtendedLifetime(context) {
        stride(from: 0, to: width * height * 4, by: 4).map { (Int(bytes[$0]), Int(bytes[$0 + 1]), Int(bytes[$0 + 2])) }
    }
}
