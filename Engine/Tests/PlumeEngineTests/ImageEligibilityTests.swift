import Testing
@testable import PlumeEngine

@Suite struct ImageEligibilityTests {
    let rgb = ImageProperties(width: 3000, height: 2000, bitsPerComponent: 8, colorSpace: .deviceRGB,
                              filters: ["DCTDecode"])

    func classify(_ image: ImageProperties) -> ImageDecision {
        ImageEligibility.classify(image, settings: Preset.screen.settings)
    }

    @Test func plainImagesAreEligible() {
        #expect(classify(rgb) == .eligible)
        var gray = rgb
        gray.colorSpace = .deviceGray
        gray.filters = ["FlateDecode"]
        #expect(classify(gray) == .eligible)
        var icc = rgb
        icc.colorSpace = .iccBased(components: 3)
        icc.filters = []
        #expect(classify(icc) == .eligible)
        var softMask = rgb
        softMask.mask = .stream
        #expect(classify(softMask) == .eligible)
    }

    /// A stencil mask has one bit per component: it must be reported as an image mask, not as a 1-bit image.
    @Test func imageMaskIsTestedBeforeOneBit() {
        let mask = ImageProperties(width: 2000, height: 2000, bitsPerComponent: 1, isImageMask: true,
                                   colorSpace: .missing, filters: ["FlateDecode"])
        #expect(classify(mask) == .skip(.imageMask))
        var withoutBits = mask
        withoutBits.bitsPerComponent = nil
        #expect(classify(withoutBits) == .skip(.imageMask))
        var oneBitGray = mask
        oneBitGray.isImageMask = false
        oneBitGray.colorSpace = .deviceGray
        #expect(classify(oneBitGray) == .skip(.bitsPerComponent1))
    }

    @Test func corpusSkipReasons() {
        var image = rgb
        image.colorSpace = .indexed
        #expect(classify(image) == .skip(.indexed))
        image.colorSpace = .deviceCMYK
        #expect(classify(image) == .skip(.cmyk))
        image.colorSpace = .iccBased(components: 4)
        #expect(classify(image) == .skip(.cmyk))

        image = rgb
        image.bitsPerComponent = 16
        #expect(classify(image) == .skip(.bitsPerComponent16))
        image = rgb
        image.hasDecode = true
        #expect(classify(image) == .skip(.decode))
        image = rgb
        image.mask = .colorKeyArray
        #expect(classify(image) == .skip(.colorKeyMask))
        image = rgb
        image.width = 63
        image.height = 40
        #expect(classify(image) == .skip(.small))
    }

    @Test func filters() {
        var image = rgb
        image.filters = ["JBIG2Decode"]
        #expect(classify(image) == .skip(.jbig2))
        image.filters = ["CCITTFaxDecode"]
        #expect(classify(image) == .skip(.ccitt))
        image.filters = ["JPXDecode"]
        #expect(classify(image) == .skip(.jpx))
        image.filters = ["ASCII85Decode", "DCTDecode"]
        #expect(classify(image) == .skip(.filterChain))
        image.filters = ["RunLengthDecode"]
        #expect(classify(image) == .skip(.unsupportedFilter))
        image.filters = ["LZWDecode"]
        #expect(classify(image) == .eligible)
    }

    @Test func otherColourSpacesAndDepths() {
        var image = rgb
        image.colorSpace = .separation
        #expect(classify(image) == .skip(.separation))
        image.colorSpace = .deviceN
        #expect(classify(image) == .skip(.deviceN))
        image.colorSpace = .lab
        #expect(classify(image) == .skip(.lab))
        image.colorSpace = .other("CalRGB")
        #expect(classify(image) == .skip(.otherColorSpace))
        image.colorSpace = .iccBased(components: 2)
        #expect(classify(image) == .skip(.otherColorSpace))
        image = rgb
        image.bitsPerComponent = 4
        #expect(classify(image) == .skip(.lowBitDepth))
        image.bitsPerComponent = nil
        #expect(classify(image) == .skip(.invalid))
    }

    /// The corpus manifest uses these names (tools/corpus/make_corpus.py, SKIP_REASONS).
    @Test func corpusReasonNames() {
        for name in ["indexed", "cmyk", "imageMask", "bitsPerComponent16", "decode", "colorKeyMask", "small"] {
            #expect(SkipReason(rawValue: name) != nil, "\(name)")
        }
    }
}
