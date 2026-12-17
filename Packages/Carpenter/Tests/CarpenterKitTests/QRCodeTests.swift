#if os(macOS)
    import CarpenterJoining
    import CoreImage
    import Testing

    @Suite("A QR code reads back as the text it was drawn from", .tags(.membership))
    struct QRCodeTests {
        private let link = "joining://invite?c=" + String(repeating: "A", count: 81)

        @Test("A camera reading the code gets the link back, character for character")
        func readsBack() throws {
            let image = try #require(QRCode.image(of: link))
            let detector = try #require(
                CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
            let found = detector.features(in: CIImage(cgImage: image)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            #expect(found == [link])
        }

        @Test("A hundred characters draw at medium correction, eight pixels to a module, square")
        func mediumCorrectionAtEightPixels() throws {
            #expect(link.utf8.count == 100)
            let image = try #require(QRCode.image(of: link))
            #expect(image.width == image.height)
            #expect(image.width == 8 * 39, "this link draws 35 modules wide at L, 39 at M, 47 at Q and 51 at H")
        }
    }
#endif
