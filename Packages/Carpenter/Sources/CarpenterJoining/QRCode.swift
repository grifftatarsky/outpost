#if os(iOS) || os(macOS)
    import CoreGraphics
    import CoreImage
    import CoreImage.CIFilterBuiltins
    import Foundation

    public enum QRCode {
        public static func image(of text: String) -> CGImage? {
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(text.utf8)
            filter.correctionLevel = "M"

            guard let output = filter.outputImage else { return nil }
            let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
            return CIContext().createCGImage(scaled, from: scaled.extent)
        }
    }
#endif
