import AppKit

/// Checks done on a photo's thumbnail, on this Mac, for things the image-text model can't see.
enum ImageChecks {
    /// A white frame or mat around the picture (the way photos were posted with white margins): two opposite edges
    /// of the image are near-white. Calibrated Oct 31 on 146 album suggestions: the same 4 found at 0.85-0.97.
    static func hasWhiteFrame(_ image: NSImage) -> Bool {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0, cg.height > 0 else { return false }
        let w = 96, h = max(8, Int(Double(cg.height) / Double(cg.width) * 96))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        func white(_ x: Int, _ y: Int) -> Bool {
            let i = (y * w + x) * 4
            let r = Double(px[i]), g = Double(px[i + 1]), b = Double(px[i + 2])
            return (r + g + b) / 3 > 225 && (max(r, g, b) - min(r, g, b)) < 25
        }
        let band = max(2, Int(Double(min(w, h)) * 0.03))
        func share(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
            var n = 0, k = 0
            for y in ys { for x in xs { n += 1; if white(x, y) { k += 1 } } }
            return n == 0 ? 0 : Double(k) / Double(n)
        }
        let top = share(0..<w, 0..<band), bottom = share(0..<w, (h - band)..<h)
        let left = share(0..<band, 0..<h), right = share((w - band)..<w, 0..<h)
        return (left >= 0.92 && right >= 0.92) || (top >= 0.92 && bottom >= 0.92)
    }
}
