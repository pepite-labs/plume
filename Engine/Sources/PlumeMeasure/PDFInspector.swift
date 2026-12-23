import CoreGraphics
import Foundation
import PDFKit

/// A page rendered into an 8-bit RGBA bitmap (alpha always opaque: the page is drawn on white).
public struct RenderedPage: Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// `width × height × 4` bytes, rows without padding, RGBA.
    public var pixels: [UInt8]
}

/// Measurements used by the corpus tests and the benchmark: page count, text per page, a page render and PSNR.
/// Documents are opened and released inside each call; none is shared.
public enum PDFInspector {
    /// The number of pages Core Graphics sees, or nil when it cannot open the file.
    public static func pageCount(_ url: URL) -> Int? {
        CGPDFDocument(url as CFURL)?.numberOfPages
    }

    /// The text of each page as PDFKit extracts it, with runs of white space collapsed to one space and trimmed; nil
    /// when PDFKit cannot open the file. On the main actor: PDFKit's thread safety is not documented.
    @MainActor
    public static func pageTexts(_ url: URL) -> [String]? {
        guard let document = PDFDocument(url: url) else { return nil }
        return (0..<document.pageCount).map { index in
            normalise(document.page(at: index)?.string ?? "")
        }
    }

    public static func normalise(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Page `index` (0-based) rendered at `dpi` with Core Graphics, on white, from its CropBox; nil when the file
    /// or the page cannot be read. /Rotate is ignored (the original and the output have the same).
    public static func render(_ url: URL, pageIndex index: Int = 0, dpi: Double = 72) -> RenderedPage? {
        guard let document = CGPDFDocument(url as CFURL), let page = document.page(at: index + 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let scale = dpi / 72
        let width = Int((box.width * scale).rounded(.up))
        let height = Int((box.height * scale).rounded(.up))
        guard width > 0, height > 0, width <= 20_000, height <= 20_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.minX, y: -box.minY)
            context.drawPDFPage(page)
            return true
        }
        return drawn ? RenderedPage(width: width, height: height, pixels: pixels) : nil
    }

    /// Peak signal-to-noise ratio in dB over the R, G and B channels; `.infinity` for identical pages, nil when
    /// the sizes differ.
    public static func psnr(_ a: RenderedPage, _ b: RenderedPage) -> Double? {
        guard a.width == b.width, a.height == b.height, a.pixels.count == b.pixels.count, !a.pixels.isEmpty else {
            return nil
        }
        var sum = 0.0
        var count = 0
        var index = 0
        while index + 3 < a.pixels.count {
            for channel in 0..<3 {
                let difference = Double(a.pixels[index + channel]) - Double(b.pixels[index + channel])
                sum += difference * difference
            }
            count += 3
            index += 4
        }
        guard count > 0 else { return nil }
        let mse = sum / Double(count)
        if mse == 0 { return .infinity }
        return 10 * log10(255 * 255 / mse)
    }

    /// The average of each `factor` × `factor` block (a box filter), so `width / factor` × `height / factor`
    /// (rounded down); nil when the page is smaller than one block.
    public static func boxDownsample(_ page: RenderedPage, factor: Int) -> RenderedPage? {
        guard factor >= 1 else { return nil }
        let width = page.width / factor
        let height = page.height / factor
        guard width > 0, height > 0 else { return nil }
        if factor == 1 { return page }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let area = factor * factor
        let sourceWidth = page.width
        page.pixels.withUnsafeBufferPointer { source in
            pixels.withUnsafeMutableBufferPointer { target in
                for y in 0..<height {
                    for x in 0..<width {
                        for channel in 0..<4 {
                            var sum = 0
                            for dy in 0..<factor {
                                let row = (y * factor + dy) * sourceWidth
                                for dx in 0..<factor {
                                    sum += Int(source[(row + x * factor + dx) * 4 + channel])
                                }
                            }
                            target[(y * width + x) * 4 + channel] = UInt8((sum + area / 2) / area)
                        }
                    }
                }
            }
        }
        return RenderedPage(width: width, height: height, pixels: pixels)
    }

    /// Page `index` as compared by the tests and the benchmark: rendered at 2 × `dpi`, then box-averaged 2 × 2 down
    /// to `dpi`. The supersampling removes the aliasing of images drawn without interpolation (/Interpolate false),
    /// which would otherwise make a downsampled image look worse than it is.
    public static func comparisonRender(_ url: URL, pageIndex index: Int = 0, dpi: Double = 72) -> RenderedPage? {
        guard let page = render(url, pageIndex: index, dpi: dpi * 2) else { return nil }
        return boxDownsample(page, factor: 2)
    }

    /// PSNR of page `index` of `output` against the same page of `original`, both from `comparisonRender`.
    public static func psnr(original: URL, output: URL, pageIndex index: Int = 0, dpi: Double = 72) -> Double? {
        guard let a = comparisonRender(original, pageIndex: index, dpi: dpi),
              let b = comparisonRender(output, pageIndex: index, dpi: dpi) else { return nil }
        return psnr(a, b)
    }
}
