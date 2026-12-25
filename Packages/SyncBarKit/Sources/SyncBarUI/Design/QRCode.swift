import CoreImage.CIFilterBuiltins
import SwiftUI

/// A device ID as a QR code, for Syncthing's phone apps. Black on white in both appearances: scanners
/// have trouble with inverted codes.
struct QRCode: View {
    var text: String
    var size: CGFloat = 132

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .interpolation(.none).resizable()
                .frame(width: size, height: size)
                .padding(10)
                .background(.white, in: .rect(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("QR code with the device ID")
        }
    }

    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
