import AppKit
import ImageIO
import SwiftUI

struct ImagePreviewMetadata: Equatable, Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let fileSizeBytes: Int64?
    let formatLabel: String

    var dimensionsText: String {
        "\(pixelWidth.formatted()) × \(pixelHeight.formatted()) px"
    }

    var summaryText: String {
        var parts = [dimensionsText]
        if let fileSizeBytes, fileSizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file))
        }
        if !formatLabel.isEmpty {
            parts.append(formatLabel)
        }
        return parts.joined(separator: " · ")
    }
}

enum ImagePreviewSupport {
    static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "gif", "tiff", "tif", "bmp"
    ]

    static func isImageExtension(_ fileExtension: String) -> Bool {
        supportedExtensions.contains(fileExtension.lowercased())
    }

    static func loadThumbnailAndMetadata(atPath path: String, maxPixelSize: Int = 1200) -> (NSImage, ImagePreviewMetadata)? {
        if let (cgImage, meta) = loadCGThumbnailAndMetadata(atPath: path, maxPixelSize: maxPixelSize) {
            return (NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), meta)
        }
        let url = URL(fileURLWithPath: path)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        guard let fallback = NSImage(contentsOfFile: path) else { return nil }
        let meta = ImagePreviewMetadata(
            pixelWidth: Int(fallback.size.width.rounded()),
            pixelHeight: Int(fallback.size.height.rounded()),
            fileSizeBytes: fileSize,
            formatLabel: url.pathExtension.uppercased()
        )
        return (fallback, meta)
    }

    static func loadCGThumbnailAndMetadata(atPath path: String, maxPixelSize: Int = 1200) -> (CGImage, ImagePreviewMetadata)? {
        let url = URL(fileURLWithPath: path)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        let ext = url.pathExtension.uppercased()

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           (5...8).contains(orientation) {
            swap(&width, &height)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)

        guard let cgImage else { return nil }
        if width == 0 { width = cgImage.width }
        if height == 0 { height = cgImage.height }

        let metadata = ImagePreviewMetadata(
            pixelWidth: width,
            pixelHeight: height,
            fileSizeBytes: fileSize,
            formatLabel: ext
        )
        return (cgImage, metadata)
    }
}

struct InlineImagePreview: View {
    let path: String
    let onQuickLook: () -> Void

    @State private var image: NSImage?
    @State private var metadata: ImagePreviewMetadata?
    @State private var loadFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionEyebrow(text: "Image preview")
                Spacer()
                Button(action: onQuickLook) {
                    Label("Quick Look", systemImage: "eye")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                .help("Open in Quick Look (Space)")
            }

            Group {
                if let image {
                    Button(action: onQuickLook) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .help("Click to open in Quick Look")
                    .accessibilityLabel("Preview image")
                } else if loadFailed {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                        Text("Preview could not be rendered.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding(10)
            .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(Palette.line.opacity(0.8), lineWidth: 1)
            )

            if let metadata {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(metadata.summaryText)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: path) {
            image = nil
            metadata = nil
            loadFailed = false
            let targetPath = path
            let loaded = await Task.detached(priority: .userInitiated) {
                ImagePreviewSupport.loadCGThumbnailAndMetadata(atPath: targetPath)
            }.value
            guard !Task.isCancelled else { return }
            if let (cgImage, meta) = loaded {
                image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                metadata = meta
            } else if let (fallback, meta) = ImagePreviewSupport.loadThumbnailAndMetadata(atPath: targetPath) {
                image = fallback
                metadata = meta
            } else {
                loadFailed = true
            }
        }
    }
}
