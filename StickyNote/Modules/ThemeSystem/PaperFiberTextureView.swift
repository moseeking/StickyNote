import AppKit
import CoreGraphics
import SwiftUI

/// Both appearances use the same uncoated paper grain over their own pigment.
struct PaperFiberTextureView: View {
    private static let tile = buildTile(size: 128)

    var body: some View {
        if let tile = Self.tile {
            Image(nsImage: tile)
                .resizable(resizingMode: .tile)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private static func buildTile(size: Int) -> NSImage? {
        let bytesPerRow = size * 4
        var pixels = [UInt8](repeating: 0, count: size * bytesPerRow)

        var state: UInt64 = 0x571C_4B9A_2E8D_1F35
        func nextByte() -> UInt8 {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let mixed = state &* 0x2545_F491_4F6C_DD1D
            return UInt8((mixed >> 56) & 0xFF)
        }

        for y in 0..<size {
            let subtleFiberRow = (y % 5 == 0)
            for x in 0..<size {
                let sample = Int(nextByte())
                let alpha: UInt8
                let r, g, b: UInt8
                if sample < 56 {
                    alpha = subtleFiberRow ? 10 : 7
                    (r, g, b) = (96, 78, 48)
                } else if sample > 224 {
                    alpha = 8
                    (r, g, b) = (255, 254, 246)
                } else {
                    continue
                }

                let a = Int(alpha)
                let offset = y * bytesPerRow + x * 4
                pixels[offset] = UInt8((Int(r) * a) / 255)
                pixels[offset + 1] = UInt8((Int(g) * a) / 255)
                pixels[offset + 2] = UInt8((Int(b) * a) / 255)
                pixels[offset + 3] = alpha
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
    }
}
