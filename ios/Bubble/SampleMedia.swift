import AVFoundation
import BubbleCore
import UIKit

/// Draws the pictures, the video and the file that the sample conversations point at.
@MainActor
enum SampleMedia {
    static let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sample-media", isDirectory: true)

    static func prepare() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, name) in SampleData.photoNames.enumerated() {
            write(name) { picture(index).jpegData(compressionQuality: 0.8) }
        }
        write(SampleData.documentName) {
            UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
                context.beginPage()
                ("Weekend budget\n\nCabin 240\nFuel 60\nFood 110" as NSString).draw(
                    in: CGRect(x: 72, y: 72, width: 468, height: 648),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 20)])
            }
        }
        let video = directory.appendingPathComponent(SampleData.videoName)
        if !FileManager.default.fileExists(atPath: video.path) {
            Task.detached { await writeVideo(to: video) }
        }
    }

    private static func write(_ name: String, _ data: () -> Data?) {
        let file = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: file.path) { try? data()?.write(to: file) }
    }

    /// A simple landscape: sky, sun, two ridges.
    private static func picture(_ index: Int) -> UIImage {
        let size = CGSize(width: 900, height: 1200)
        let hue = [0.04, 0.55, 0.12, 0.34][index % 4]
        return UIGraphicsImageRenderer(size: size).image { context in
            func colour(_ brightness: CGFloat, _ saturation: CGFloat) -> UIColor {
                UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
            }
            colour(0.97, 0.3).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            colour(1, 0.7).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 520, y: 220, width: 220, height: 220))
            for (top, brightness) in [(620.0, 0.6), (820.0, 0.35)] {
                let ridge = UIBezierPath()
                ridge.move(to: CGPoint(x: 0, y: top + 120))
                ridge.addLine(to: CGPoint(x: 330, y: top - 60 - Double(index * 20)))
                ridge.addLine(to: CGPoint(x: 620, y: top + 90))
                ridge.addLine(to: CGPoint(x: 900, y: top))
                ridge.addLine(to: CGPoint(x: 900, y: 1200))
                ridge.addLine(to: CGPoint(x: 0, y: 1200))
                ridge.close()
                colour(brightness, 0.6).setFill()
                ridge.fill()
            }
        }
    }

    /// Three seconds of a sun crossing the sky.
    nonisolated private static func writeVideo(to file: URL) async {
        let width = 360, height = 480
        let partial = file.deletingLastPathComponent().appendingPathComponent("partial.mp4")
        try? FileManager.default.removeItem(at: partial)
        guard let writer = try? AVAssetWriter(outputURL: partial, fileType: .mp4) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData, writer.status == .writing {
                try? await Task.sleep(for: .milliseconds(10))
            }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                context.setFillColor(red: 0.2, green: 0.45, blue: 0.8, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(red: 1, green: 0.8, blue: 0.2, alpha: 1)
                context.fillEllipse(in: CGRect(x: frame * 9, y: 250, width: 90, height: 90))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .completed { try? FileManager.default.moveItem(at: partial, to: file) }
    }
}
