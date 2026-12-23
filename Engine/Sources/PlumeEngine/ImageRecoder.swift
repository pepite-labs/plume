import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Decodes, downsamples and re-encodes one image as JPEG with Core Graphics and ImageIO (product decision P4).
/// No colour conversion: the pixels are written in the colour space they were read in (Device Gray or Device RGB,
/// which also stand for an ICCBased space with 1 or 3 components, whose PDF /ColorSpace entry is kept). vImage is a
/// later optimisation; Core Graphics' high-quality interpolation is enough for M0.
enum ImageRecoder {
    struct Result: Equatable, Sendable {
        var data: Data
        var width: Int
        var height: Int
    }

    /// The pixel size after downsampling `width` × `height` so that its longest side is `targetLongSide`
    /// (never larger than the original, never below 1 pixel).
    static func downsampledSize(width: Int, height: Int, targetLongSide: Int) -> (width: Int, height: Int) {
        let longSide = max(width, height)
        guard longSide > targetLongSide, targetLongSide > 0 else { return (width, height) }
        let scale = Double(targetLongSide) / Double(longSide)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// A JPEG stream (raw /DCTDecode data): decoded and downsampled in one step by ImageIO's thumbnail path (low
    /// memory), then re-encoded. EXIF orientation is ignored, as PDF viewers do.
    static func recodeJPEG(_ jpeg: Data, targetLongSide: Int, components: Int, quality: Double) -> Result? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetLongSide,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image: CGImage
        if decoded.colorSpace?.numberOfComponents == components {
            image = decoded
        } else {
            // The JPEG does not have the component count of the PDF colour space: redraw it so that the new stream
            // matches /ColorSpace.
            guard let redrawn = draw(decoded, width: decoded.width, height: decoded.height, components: components)
            else { return nil }
            image = redrawn
        }
        return encode(image, quality: quality)
    }

    /// Decoded samples (8 bits per component, `components` = 1 or 3, rows without padding), downsampled to
    /// `targetLongSide` when given, then encoded as JPEG.
    static func recodeRaw(_ samples: Data, width: Int, height: Int, components: Int, targetLongSide: Int?,
                          quality: Double) -> Result? {
        guard width > 0, height > 0, components == 1 || components == 3 else { return nil }
        let bytesPerRow = width * components
        guard samples.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: samples as CFData) else { return nil }
        guard let source = CGImage(width: width, height: height, bitsPerComponent: 8,
                                   bitsPerPixel: 8 * components, bytesPerRow: bytesPerRow,
                                   space: colorSpace(components: components),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false,
                                   intent: .defaultIntent) else { return nil }
        var image = source
        if let targetLongSide {
            let size = downsampledSize(width: width, height: height, targetLongSide: targetLongSide)
            if size.width != width || size.height != height {
                guard let scaled = draw(source, width: size.width, height: size.height, components: components)
                else { return nil }
                image = scaled
            }
        }
        return encode(image, quality: quality)
    }

    static func colorSpace(components: Int) -> CGColorSpace {
        components == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
    }

    /// Draws `image` into a new 8-bit bitmap (gray, or RGB with an unused fourth byte) of the given size.
    static func draw(_ image: CGImage, width: Int, height: Int, components: Int) -> CGImage? {
        let alpha = components == 1 ? CGImageAlphaInfo.none : CGImageAlphaInfo.noneSkipLast
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace(components: components),
                                      bitmapInfo: alpha.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Baseline JPEG at `quality` (0…1) through ImageIO, without any ICC profile ImageIO may embed
    /// (`JPEGMarkers.strippingICC`: the PDF /ColorSpace governs, a profile only adds bytes).
    static func encode(_ image: CGImage, quality: Double) -> Result? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData,
                                                                 UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        let jpeg = JPEGMarkers.strippingICC(Data(referencing: output))
        return Result(data: jpeg, width: image.width, height: image.height)
    }

    /// 8-bit gray samples (`width` × `height`, rows without padding) resampled to `newWidth` × `newHeight` with Core
    /// Graphics' high-quality interpolation; the result has rows without padding too. For soft masks: no colour
    /// management happens, as source and destination are both Device Gray.
    static func resizeGray(_ samples: Data, width: Int, height: Int, newWidth: Int, newHeight: Int) -> Data? {
        guard width > 0, height > 0, newWidth > 0, newHeight > 0, samples.count >= width * height,
              let provider = CGDataProvider(data: samples as CFData),
              let source = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                   bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false,
                                   intent: .defaultIntent),
              let context = CGContext(data: nil, width: newWidth, height: newHeight, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        guard let base = context.data else { return nil }
        // The context may pad its rows: copy them out one by one.
        let rowBytes = context.bytesPerRow
        var result = Data(count: newWidth * newHeight)
        result.withUnsafeMutableBytes { target in
            guard let destination = target.baseAddress else { return }
            for row in 0..<newHeight {
                (destination + row * newWidth).copyMemory(from: base + row * rowBytes, byteCount: newWidth)
            }
        }
        return result
    }
}
