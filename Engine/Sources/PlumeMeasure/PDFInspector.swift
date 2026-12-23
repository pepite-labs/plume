import CoreGraphics
import Foundation
import PDFKit

/// A page rendered into an 8-bit RGBA bitmap (alpha always opaque: the page is drawn on white).
public struct RenderedPage: Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// `width × height × 4` bytes, rows without padding, RGBA.
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

/// How close page 1 of a compressed file is to the original, both rendered at the same resolution.
public struct PageFidelity: Equatable, Sendable {
    /// Mean SSIM of the luma (1 = identical).
    public var ssim: Double
    /// PSNR over R, G and B in dB (`.infinity` = identical).
    public var psnr: Double

    public init(ssim: Double, psnr: Double) {
        self.ssim = ssim
        self.psnr = psnr
    }
}

/// Measurements used by the corpus tests and the benchmark: page count, text per page, a page render, PSNR and SSIM.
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

    // MARK: SSIM at print resolution

    /// SSIM and PSNR of page `index` of `output` against the same page of `original`, both rendered by `render` at
    /// `dpi` (300 by default), without the box filter. At 300 dpi every preset's images are drawn at or above their
    /// own resolution, so the comparison no longer depends on a non-integer resampling to 72 dpi (the M0 anomaly:
    /// design/engine-comparison.md).
    public static func fidelity(original: URL, output: URL, pageIndex index: Int = 0,
                                dpi: Double = 300) -> PageFidelity? {
        guard let a = render(original, pageIndex: index, dpi: dpi),
              let b = render(output, pageIndex: index, dpi: dpi),
              let similarity = ssim(a, b), let peak = psnr(a, b) else { return nil }
        return PageFidelity(ssim: similarity, psnr: peak)
    }

    /// The SSIM window side and the step between windows, in pixels.
    public static let ssimWindow = 8
    public static let ssimStride = 4

    /// Mean structural similarity (Wang, Bovik, Sheikh and Simoncelli, IEEE Trans. Image Processing 13(4), 2004) of
    /// the luma (ITU-R BT.601: 0.299 R + 0.587 G + 0.114 B) over `ssimWindow` × `ssimWindow` windows every
    /// `ssimStride` pixels, with uniform weights and the usual constants C1 = (0.01 × 255)², C2 = (0.03 × 255)². 1 for
    /// identical pages; nil when the sizes differ or the page is smaller than one window.
    public static func ssim(_ a: RenderedPage, _ b: RenderedPage) -> Double? {
        guard a.width == b.width, a.height == b.height, a.pixels.count == b.pixels.count,
              a.pixels.count >= a.width * a.height * 4,
              a.width >= ssimWindow, a.height >= ssimWindow else { return nil }
        let x = luma(a)
        let y = luma(b)
        let width = a.width
        let window = ssimWindow
        let count = Double(window * window)
        let c1 = (0.01 * 255) * (0.01 * 255)
        let c2 = (0.03 * 255) * (0.03 * 255)
        var total = 0.0
        var windows = 0
        x.withUnsafeBufferPointer { px in
            y.withUnsafeBufferPointer { py in
                var top = 0
                while top + window <= a.height {
                    var left = 0
                    while left + window <= width {
                        var sumX = 0.0, sumY = 0.0, sumXX = 0.0, sumYY = 0.0, sumXY = 0.0
                        for row in top..<(top + window) {
                            let start = row * width + left
                            for index in start..<(start + window) {
                                let vx = Double(px[index])
                                let vy = Double(py[index])
                                sumX += vx
                                sumY += vy
                                sumXX += vx * vx
                                sumYY += vy * vy
                                sumXY += vx * vy
                            }
                        }
                        let meanX = sumX / count
                        let meanY = sumY / count
                        // Not clamped at 0: with identical windows, 2 × covariance and varX + varY are then the
                        // same number, so SSIM is exactly 1 (C2 > 0 keeps the denominator positive).
                        let varX = sumXX / count - meanX * meanX
                        let varY = sumYY / count - meanY * meanY
                        let covariance = sumXY / count - meanX * meanY
                        let numerator = (2 * meanX * meanY + c1) * (2 * covariance + c2)
                        let denominator = (meanX * meanX + meanY * meanY + c1) * (varX + varY + c2)
                        total += numerator / denominator
                        windows += 1
                        left += ssimStride
                    }
                    top += ssimStride
                }
            }
        }
        guard windows > 0 else { return nil }
        return total / Double(windows)
    }

    /// The BT.601 luma of each pixel, from 0 to 255.
    static func luma(_ page: RenderedPage) -> [Float] {
        let count = page.width * page.height
        var result = [Float](repeating: 0, count: count)
        page.pixels.withUnsafeBufferPointer { source in
            result.withUnsafeMutableBufferPointer { target in
                for index in 0..<count {
                    let base = index * 4
                    target[index] = 0.299 * Float(source[base]) + 0.587 * Float(source[base + 1])
                        + 0.114 * Float(source[base + 2])
                }
            }
        }
        return result
    }
}
