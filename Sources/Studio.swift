// The bigger editor windows: size & info, adjust, markup, PDF organiser, metadata editing,
// plus 3D model conversion.

import SwiftUI
import AppKit
import AVFoundation
import PDFKit
import Vision
import CoreImage
import ModelIO
import SceneKit
import SceneKit.ModelIO
import UniformTypeIdentifiers
import CryptoKit

// MARK: - Size & Info

struct SizeItem: Identifiable {
    let id = UUID()
    let url: URL
    let isFolder: Bool
    var bytes: Int64 = 0
    var onDisk: Int64 = 0
    var files = 0
    var folders = 0

    /// Walks folders (packages included, as Finder counts them). Runs off the main thread.
    static func measure(_ url: URL) -> SizeItem {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        let values = try? url.resourceValues(forKeys: keys)
        var item = SizeItem(url: url, isFolder: values?.isDirectory == true)
        guard item.isFolder else {
            item.bytes = Int64(values?.fileSize ?? 0)
            item.onDisk = Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            item.files = 1
            return item
        }
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        while let f = walker?.nextObject() as? URL, !Task.isCancelled {   // a newer drag cancels this walk
            guard let v = try? f.resourceValues(forKeys: keys) else { continue }
            if v.isDirectory == true { item.folders += 1; continue }
            item.files += 1
            item.bytes += Int64(v.fileSize ?? 0)
            item.onDisk += Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
        }
        return item
    }
}


enum Checksums {
    private static let crcTable: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    }

    /// MD5, SHA-1, SHA-256, SHA-512 and CRC-32 in one streaming pass over the file.
    static func compute(_ url: URL) -> [(name: String, value: String)] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var md5 = Insecure.MD5(), sha1 = Insecure.SHA1(), sha256 = SHA256(), sha512 = SHA512()
        var crc: UInt32 = 0xFFFF_FFFF
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            md5.update(data: chunk); sha1.update(data: chunk); sha256.update(data: chunk); sha512.update(data: chunk)
            for byte in chunk { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }
        return [("MD5", hex(md5.finalize())), ("SHA-1", hex(sha1.finalize())), ("SHA-256", hex(sha256.finalize())),
                ("SHA-512", hex(sha512.finalize())), ("CRC-32", String(format: "%08x", ~crc))]
    }
}

@MainActor
final class InfoModel: ObservableObject {
    @Published var items: [SizeItem] = []
    @Published var pending: Int

    init(urls: [URL]) {
        pending = urls.count
        for url in urls {
            Task.detached(priority: .userInitiated) {
                let item = SizeItem.measure(url)
                await MainActor.run {
                    self.items.append(item)
                    self.items.sort { $0.bytes > $1.bytes }
                    self.pending -= 1
                }
            }
        }
    }

    @Published var hashes: [UUID: [(name: String, value: String)]] = [:]
    @Published var hashing = false
    @Published var expected = ""

    func computeChecksums() {
        hashing = true
        let files = items.filter { !$0.isFolder }
        Task.detached(priority: .userInitiated) {
            for item in files {
                let result = Checksums.compute(item.url)
                await MainActor.run { self.hashes[item.id] = result }
            }
            await MainActor.run { self.hashing = false }
        }
    }

    /// Which file and algorithm a pasted checksum matches, if any.
    var verification: String? {
        let wanted = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty, !hashes.isEmpty else { return nil }
        for item in items {
            if let match = hashes[item.id]?.first(where: { $0.value == wanted }) {
                return "✓ Matches the \(match.name) of \(item.url.lastPathComponent)"
            }
        }
        return "✗ Doesn't match any checksum here"
    }

    var total: Int64 { items.reduce(0) { $0 + $1.bytes } }
    var totalOnDisk: Int64 { items.reduce(0) { $0 + $1.onDisk } }
    var files: Int { items.reduce(0) { $0 + $1.files } }
    var folders: Int { items.reduce(0) { $0 + $1.folders + ($1.isFolder ? 1 : 0) } }

    var summary: String {
        "\(bytes(total)) (\(bytes(totalOnDisk)) on disk) · \(files.formatted()) files · \(folders.formatted()) folders"
    }
}

struct InfoView: View {
    @ObservedObject var model: InfoModel

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(bytes(model.total)).font(.system(size: 34, weight: .bold)).monospacedDigit()
                    if model.pending > 0 { ProgressView().controlSize(.small).padding(.leading, 6) }
                }
                Text("\(bytes(model.totalOnDisk)) on disk · \(model.files.formatted()) files · \(model.folders.formatted()) folders · \(model.items.count) selected")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Divider()
            List(model.items) { item in
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        GeometryReader { geo in
                            Capsule().fill(accent.opacity(0.8))
                                .frame(width: max(3, geo.size.width * CGFloat(item.bytes) / CGFloat(max(model.total, 1))))
                        }.frame(height: 5)
                        if let hashes = model.hashes[item.id] {
                            ForEach(hashes, id: \.name) { h in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(h.name).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                                    Text(h.value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                                    Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(h.value, forType: .string) }
                                        label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless)
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                            }
                        }
                    }
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(bytes(item.bytes)).monospacedDigit().fontWeight(.semibold)
                        if item.isFolder { Text("\(item.files.formatted()) files").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padding(.vertical, 2)
                .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            Divider()
            HStack {
                if model.hashes.isEmpty {
                    Button(model.hashing ? "Computing…" : "Compute Checksums") { model.computeChecksums() }
                        .disabled(model.hashing || model.pending > 0 || model.items.allSatisfy(\.isFolder))
                } else {
                    TextField("Paste a checksum to verify", text: $model.expected).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    if let v = model.verification { Text(v).font(.callout).foregroundStyle(v.hasPrefix("✓") ? .green : .red).lineLimit(1) }
                }
                Spacer()
                Button("Copy Summary") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.summary, forType: .string)
                }
            }
            .padding(12)
        }
    }
}

// MARK: - Adjust

@MainActor
final class AdjustModel: ObservableObject {
    let url: URL
    private var full: CGImage?
    private var props: [CFString: Any] = [:]
    private var previewBase: CIImage?
    private let context = Converter.ciContext
    weak var window: NSWindow?

    @Published var preview: CGImage?
    @Published var error: String?
    @Published var exposure = 0.0 { didSet { render() } }
    @Published var contrast = 1.0 { didSet { render() } }
    @Published var saturation = 1.0 { didSet { render() } }
    @Published var warmth = 0.0 { didSet { render() } }
    @Published var highlights = 1.0 { didSet { render() } }
    @Published var shadows = 0.0 { didSet { render() } }
    @Published var sharpness = 0.0 { didSet { render() } }
    @Published var vignette = 0.0 { didSet { render() } }
    @Published var turns = 0 { didSet { render() } }
    @Published var mirrored = false { didSet { render() } }

    init(url: URL) {
        self.url = url
        do {
            (full, props) = try Ops.loadUpright(url)
            previewBase = CIImage(cgImage: Converter.resized(full!, maxSide: 1600))
            render()
        } catch { self.error = error.localizedDescription }
    }

    func reset() {
        (exposure, contrast, saturation, warmth, highlights, shadows, sharpness, vignette) = (0, 1, 1, 0, 1, 0, 0, 0)
        (turns, mirrored) = (0, false)
    }

    func apply(_ input: CIImage) -> CIImage {
        var img = input
        if mirrored { img = img.oriented(.upMirrored) }
        for _ in 0..<(turns % 4) { img = img.oriented(.right) }
        let extent = img.extent
        img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        img = img.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: contrast, kCIInputSaturationKey: saturation])
        if warmth != 0 {
            // Telling Core Image the picture was shot under cooler light warms it, and vice versa.
            img = img.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 6500 + warmth * 2500, y: 0)])
        }
        if highlights != 1 || shadows != 0 {
            img = img.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": highlights, "inputShadowAmount": shadows])
        }
        if sharpness > 0 { img = img.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: sharpness]) }
        if vignette > 0 { img = img.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: vignette * 2, kCIInputRadiusKey: 1.5]) }
        return img.cropped(to: extent)
    }

    func render() {
        guard let previewBase else { return }
        let out = apply(previewBase)
        preview = context.createCGImage(out, from: out.extent)
    }

    func save() {
        guard let full else { return }
        let out = apply(CIImage(cgImage: full))
        guard let cg = context.createCGImage(out, from: out.extent) else { return }
        do {
            let target = Ops.editedURL(url, "adjusted")
            try Ops.save(cg, to: target, props: Ops.keptMetadata(props))
            Ops.delivered([target], closing: window)
        } catch { self.error = error.localizedDescription }
    }
}

struct AdjustView: View {
    @ObservedObject var model: AdjustModel

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.opacity(0.85)
                if let preview = model.preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit().padding(20)
                } else {
                    Text(model.error ?? "Loading…").foregroundStyle(.white)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                slider("Exposure", $model.exposure, -2...2)
                slider("Contrast", $model.contrast, 0.5...1.5)
                slider("Saturation", $model.saturation, 0...2)
                slider("Warmth", $model.warmth, -1...1)
                slider("Highlights", $model.highlights, 0...1)
                slider("Shadows", $model.shadows, 0...1)
                slider("Sharpness", $model.sharpness, 0...2)
                slider("Vignette", $model.vignette, 0...1)
                HStack {
                    Button { model.turns -= 1; if model.turns < 0 { model.turns += 4 } } label: { Image(systemName: "rotate.left") }
                    Button { model.turns += 1 } label: { Image(systemName: "rotate.right") }
                    Button { model.mirrored.toggle() } label: { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                    Button("B&W") { model.saturation = 0 }
                    Spacer()
                    Button("Reset") { model.reset() }
                }
                Spacer()
                if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
                HStack {
                    Button("Cancel") { model.window?.close() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Save Copy") { model.save() }.buttonStyle(.borderedProminent).tint(accent).keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(width: 270)
        }
    }

    func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
            }.font(.callout)
            Slider(value: value, in: range).tint(accent)
        }
    }
}

// MARK: - Markup (draw, arrows, boxes, text, blur, redact)

enum MarkTool: String, CaseIterable, Identifiable {
    case pen, arrow, box, text, blur, redact
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .pen: "scribble"
        case .arrow: "arrow.up.right"
        case .box: "rectangle"
        case .text: "textformat"
        case .blur: "aqi.medium"
        case .redact: "rectangle.fill"
        }
    }
    var help: String {
        switch self {
        case .pen: "Draw"
        case .arrow: "Arrow"
        case .box: "Box"
        case .text: "Text (type it below, then click the picture)"
        case .blur: "Pixelate an area"
        case .redact: "Black out an area"
        }
    }
}

struct Mark: Identifiable {
    let id = UUID()
    var tool: MarkTool
    var points: [CGPoint]   // normalised to the image, top-left origin
    var color: Color
    var width: CGFloat      // fraction of the image's width
    var text = ""
}

@MainActor
final class MarkupModel: ObservableObject {
    let url: URL
    @Published var image: CGImage?
    @Published var marks: [Mark] = []
    @Published var tool: MarkTool = .arrow
    @Published var color: Color = .red
    @Published var thickness: CGFloat = 0.006
    @Published var text = "Text"
    @Published var error: String?
    weak var window: NSWindow?

    init(url: URL) {
        self.url = url
        do { image = try Ops.loadUpright(url).0 } catch { self.error = error.localizedDescription }
    }

    var aspect: CGFloat { image.map { CGFloat($0.width) / CGFloat($0.height) } ?? 1 }

    /// Adds black boxes over every face, line of text and barcode Vision finds.
    func autoRedact() {
        guard let image else { return }
        let boxes = (try? Ops.sensitiveAreas(in: image)) ?? []
        if boxes.isEmpty { error = "Found no text, faces or codes."; return }
        for b in boxes {
            let pad = b.height * 0.15
            marks.append(Mark(tool: .redact, points: [CGPoint(x: b.minX - pad, y: 1 - b.maxY - pad), CGPoint(x: b.maxX + pad, y: 1 - b.minY + pad)],
                              color: .black, width: 0))
        }
    }

    func save() {
        guard let image else { return }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Pixelated areas: draw a mosaic copy of the picture clipped to each box (bottom-left coordinates here).
        let blurs = marks.filter { $0.tool == .blur }
        if !blurs.isEmpty {
            let ci = CIImage(cgImage: image).clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: max(8, w / 60)]).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            if let mosaic = Converter.ciContext.createCGImage(ci, from: ci.extent) {
                for m in blurs {
                    let r = rect(m, w, h)
                    ctx.saveGState()
                    ctx.clip(to: CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height))
                    ctx.draw(mosaic, in: CGRect(x: 0, y: 0, width: w, height: h))
                    ctx.restoreGState()
                }
            }
        }

        // Everything else is drawn top-left-origin to match the normalised points.
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        for m in marks where m.tool != .blur {
            let color = NSColor(m.color).cgColor
            let lw = m.width * w
            ctx.setStrokeColor(color)
            ctx.setFillColor(color)
            ctx.setLineWidth(lw)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let pts = m.points.map { CGPoint(x: $0.x * w, y: $0.y * h) }
            switch m.tool {
            case .pen:
                guard let first = pts.first else { continue }
                ctx.move(to: first)
                pts.dropFirst().forEach { ctx.addLine(to: $0) }
                ctx.strokePath()
            case .arrow:
                guard pts.count == 2 else { continue }
                ctx.addPath(MarkupView.arrowPath(from: pts[0], to: pts[1], width: lw))
                ctx.strokePath()
            case .box:
                ctx.stroke(rect(m, w, h))
            case .redact:
                ctx.setFillColor(.black)
                ctx.fill(rect(m, w, h))
            case .text:
                guard let p = pts.first else { continue }
                NSAttributedString(string: m.text, attributes: [.font: NSFont.boldSystemFont(ofSize: w * 0.04),
                                                               .foregroundColor: NSColor(m.color)]).draw(at: p)
            case .blur: break
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let result = ctx.makeImage() else { return }
        do {
            let out = Ops.editedURL(url, "markup")
            try Ops.save(result, to: out)
            Ops.delivered([out], closing: window)
        } catch { self.error = error.localizedDescription }
    }

    private func rect(_ m: Mark, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        let a = m.points.first ?? .zero, b = m.points.last ?? .zero
        return CGRect(x: min(a.x, b.x) * w, y: min(a.y, b.y) * h, width: abs(b.x - a.x) * w, height: abs(b.y - a.y) * h)
    }
}

struct MarkupView: View {
    @ObservedObject var model: MarkupModel
    @StateObject private var drawing = MarkDraft()

    final class MarkDraft: ObservableObject { @Published var mark: Mark? }

    static func arrowPath(from a: CGPoint, to b: CGPoint, width: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: a)
        path.addLine(to: b)
        let angle = atan2(b.y - a.y, b.x - a.x)
        let head = max(width * 4, 12)
        for side in [-1.0, 1.0] {
            let t = angle + .pi + side * 0.45
            path.move(to: b)
            path.addLine(to: CGPoint(x: b.x + head * cos(t), y: b.y + head * sin(t)))
        }
        return path
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GeometryReader { geo in
                if let image = model.image { canvas(image, size: geo.size) }
                else { Text(model.error ?? "Loading…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Color.black.opacity(0.85))
            Divider()
            HStack {
                Button("Auto-Redact Text & Faces") { model.autoRedact() }
                Button("Undo") { _ = model.marks.popLast() }.keyboardShortcut("z").disabled(model.marks.isEmpty)
                Button("Clear") { model.marks.removeAll() }.disabled(model.marks.isEmpty)
                if let error = model.error { Text(error).foregroundStyle(.red).lineLimit(1) }
                Spacer()
                Button("Cancel") { model.window?.close() }.keyboardShortcut(.cancelAction)
                Button("Save Copy") { model.save() }.buttonStyle(.borderedProminent).tint(accent).keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
    }

    var toolbar: some View {
        HStack(spacing: 6) {
            ForEach(MarkTool.allCases) { tool in
                Button { model.tool = tool } label: { Image(systemName: tool.symbol).frame(width: 22) }
                    .buttonStyle(.bordered)
                    .tint(model.tool == tool ? accent : nil)
                    .help(tool.help)
            }
            Divider().frame(height: 20)
            ForEach([Color.red, .orange, .yellow, .green, .blue, .white, .black], id: \.self) { c in
                Circle().fill(c).frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(model.color == c ? Color.primary : .gray.opacity(0.4), lineWidth: model.color == c ? 2 : 1))
                    .onTapGesture { model.color = c }
            }
            Divider().frame(height: 20)
            Slider(value: $model.thickness, in: 0.002...0.02).frame(width: 90).help("Line thickness")
            if model.tool == .text {
                TextField("Text", text: $model.text).textFieldStyle(.roundedBorder).frame(width: 180)
            }
            Spacer()
        }
        .padding(10)
    }

    func canvas(_ image: CGImage, size: CGSize) -> some View {
        let fit = CGRect.fitting(image, in: size)
        let norm = fit.normalised
        let all = model.marks + (drawing.mark.map { [$0] } ?? [])
        return ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1).resizable().frame(width: fit.width, height: fit.height).position(x: fit.midX, y: fit.midY)
            Canvas { ctx, _ in
                for m in all {
                    let pts = m.points.map { CGPoint(x: fit.minX + $0.x * fit.width, y: fit.minY + $0.y * fit.height) }
                    let lw = m.width * fit.width
                    let box: CGRect = {
                        guard let a = pts.first, let b = pts.last else { return .zero }
                        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                    }()
                    switch m.tool {
                    case .pen:
                        var p = Path()
                        p.addLines(pts)
                        ctx.stroke(p, with: .color(m.color), style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                    case .arrow where pts.count == 2:
                        ctx.stroke(Path(MarkupView.arrowPath(from: pts[0], to: pts[1], width: lw)), with: .color(m.color),
                                   style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                    case .box:
                        ctx.stroke(Path(box), with: .color(m.color), lineWidth: lw)
                    case .redact:
                        ctx.fill(Path(box), with: .color(.black))
                    case .blur:
                        // The real mosaic is applied when saving; preview it as a frosted patch.
                        ctx.fill(Path(box), with: .color(.gray.opacity(0.75)))
                        ctx.draw(Text("Pixelated").font(.caption.bold()).foregroundColor(.white), at: CGPoint(x: box.midX, y: box.midY))
                    case .text:
                        if let p = pts.first {
                            ctx.draw(Text(m.text).font(.system(size: fit.width * 0.04, weight: .bold)).foregroundColor(m.color),
                                     at: p, anchor: .topLeading)
                        }
                    default: break
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let p = norm(v.location)
                if drawing.mark == nil {
                    drawing.mark = Mark(tool: model.tool, points: [norm(v.startLocation)], color: model.color,
                                        width: model.thickness, text: model.text)
                }
                switch model.tool {
                case .pen: drawing.mark?.points.append(p)
                case .text: drawing.mark?.points = [p]
                default: drawing.mark?.points = [norm(v.startLocation), p]
                }
            }.onEnded { _ in
                if var m = drawing.mark {
                    if m.points.count == 1 && m.tool != .text { m.points.append(m.points[0]) }
                    if m.tool != .text || !m.text.isEmpty { model.marks.append(m) }
                }
                drawing.mark = nil
            })
        }
    }
}

// MARK: - PDF organiser

@MainActor
final class OrganizeModel: ObservableObject {
    struct Page: Identifiable {
        let id = UUID()
        let page: PDFPage
        var thumb: NSImage
    }

    let url: URL
    @Published var pages: [Page] = []
    @Published var error: String?
    weak var window: NSWindow?

    init(url: URL) {
        self.url = url
        guard let doc = PDFDocument(url: url) else { error = "Couldn't open the PDF."; return }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i)?.copy() as? PDFPage else { continue }
            pages.append(Page(page: page, thumb: Self.thumb(page)))
        }
    }

    static func thumb(_ page: PDFPage) -> NSImage { page.thumbnail(of: NSSize(width: 240, height: 320), for: .mediaBox) }

    func move(_ id: UUID, by offset: Int) {
        guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
        let j = min(max(i + offset, 0), pages.count - 1)
        pages.move(fromOffsets: [i], toOffset: j > i ? j + 1 : j)
    }

    func move(_ id: UUID, before target: UUID) {
        guard id != target, let i = pages.firstIndex(where: { $0.id == id }),
              let j = pages.firstIndex(where: { $0.id == target }) else { return }
        pages.move(fromOffsets: [i], toOffset: j > i ? j + 1 : j)
    }

    func rotate(_ id: UUID) {
        guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
        pages[i].page.rotation += 90
        pages[i].thumb = Self.thumb(pages[i].page)
    }

    func delete(_ id: UUID) { pages.removeAll { $0.id == id } }

    func save() {
        let doc = PDFDocument()
        for p in pages { doc.insert(p.page, at: doc.pageCount) }
        let out = Ops.sibling(url, "organized")
        guard doc.write(to: out) else { error = "Couldn't write the PDF."; return }
        Ops.delivered([out], closing: window)
    }
}

struct OrganizeView: View {
    @ObservedObject var model: OrganizeModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                    ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                        VStack(spacing: 6) {
                            Image(nsImage: page.thumb).resizable().scaledToFit().frame(height: 180)
                                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.secondary)
                            HStack(spacing: 4) {
                                Button { model.move(page.id, by: -1) } label: { Image(systemName: "chevron.left") }.disabled(index == 0)
                                Button { model.rotate(page.id) } label: { Image(systemName: "rotate.right") }
                                Button { model.delete(page.id) } label: { Image(systemName: "trash") }
                                Button { model.move(page.id, by: 1) } label: { Image(systemName: "chevron.right") }.disabled(index == model.pages.count - 1)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
                        .onDrag { NSItemProvider(object: page.id.uuidString as NSString) }
                        .onDrop(of: [.text], isTargeted: nil) { providers in
                            _ = providers.first?.loadObject(ofClass: NSString.self) { s, _ in
                                guard let s = s as? String, let id = UUID(uuidString: s) else { return }
                                DispatchQueue.main.async { model.move(id, before: page.id) }
                            }
                            return true
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Text("Drag pages to reorder · \(model.pages.count) pages").foregroundStyle(.secondary)
                if let error = model.error { Text(error).foregroundStyle(.red) }
                Spacer()
                Button("Cancel") { model.window?.close() }.keyboardShortcut(.cancelAction)
                Button("Save Copy") { model.save() }.buttonStyle(.borderedProminent).tint(accent)
                    .keyboardShortcut(.defaultAction).disabled(model.pages.isEmpty)
            }
            .padding(12)
        }
    }
}

// MARK: - Editable metadata

struct EditableMeta: Equatable {
    var title = "", author = "", copyright = "", description = "", keywords = ""
}

extension Ops {
    static func readEditable(_ url: URL) async -> EditableMeta {
        var m = EditableMeta()
        switch Kind.of(url) {
        case .image, .raw:
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { break }
            let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let iptc = p[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
            m.title = iptc[kCGImagePropertyIPTCObjectName] as? String ?? ""
            m.author = tiff[kCGImagePropertyTIFFArtist] as? String ?? (iptc[kCGImagePropertyIPTCByline] as? [String])?.first ?? ""
            m.copyright = tiff[kCGImagePropertyTIFFCopyright] as? String ?? iptc[kCGImagePropertyIPTCCopyrightNotice] as? String ?? ""
            m.description = tiff[kCGImagePropertyTIFFImageDescription] as? String ?? iptc[kCGImagePropertyIPTCCaptionAbstract] as? String ?? ""
            m.keywords = (iptc[kCGImagePropertyIPTCKeywords] as? [String])?.joined(separator: ", ") ?? ""
        case .video, .audio:
            let items = (try? await AVURLAsset(url: url).load(.commonMetadata)) ?? []
            func value(_ ids: [AVMetadataIdentifier]) async -> String {
                for item in ids.flatMap({ AVMetadataItem.metadataItems(from: items, filteredByIdentifier: $0) }) {
                    if let s = try? await item.load(.stringValue) { return s }
                }
                return ""
            }
            m.title = await value([.commonIdentifierTitle])
            m.author = await value([.commonIdentifierArtist, .commonIdentifierCreator, .commonIdentifierAuthor])
            m.copyright = await value([.commonIdentifierCopyrights])
            m.description = await value([.commonIdentifierDescription])
        case .pdf:
            let a = PDFDocument(url: url)?.documentAttributes ?? [:]
            m.title = a[PDFDocumentAttribute.titleAttribute] as? String ?? ""
            m.author = a[PDFDocumentAttribute.authorAttribute] as? String ?? ""
            m.description = a[PDFDocumentAttribute.subjectAttribute] as? String ?? ""
            m.keywords = (a[PDFDocumentAttribute.keywordsAttribute] as? [String])?.joined(separator: ", ") ?? a[PDFDocumentAttribute.keywordsAttribute] as? String ?? ""
        default: break
        }
        return m
    }

    /// Writes the fields into the file itself (images without re-encoding), via a temp copy that replaces it.
    static func writeEditable(_ url: URL, _ m: EditableMeta) async throws {
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".elconvo-\(UUID().uuidString).\(url.pathExtension)")
        defer { try? fm.removeItem(at: tmp) }
        let keywords = m.keywords.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        switch Kind.of(url) {
        case .image:
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(src),
                  let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { throw ConvertError("Couldn't read the image.") }
            let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil).flatMap { CGImageMetadataCreateMutableCopy($0) } ?? CGImageMetadataCreateMutable()
            func set(_ dict: CFString, _ key: CFString, _ value: Any) {
                CGImageMetadataSetValueMatchingImageProperty(meta, dict, key, value as CFTypeRef)
            }
            set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCObjectName, m.title)
            set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFArtist, m.author)
            set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCByline, [m.author])
            set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFCopyright, m.copyright)
            set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCopyrightNotice, m.copyright)
            set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription, m.description)
            set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract, m.description)
            set(kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCKeywords, keywords)
            let options: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: true]
            guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, nil) else {
                throw ConvertError("This image format can't take new metadata without re-encoding.")
            }
        case .video, .audio:
            guard Ops.taggableExtensions.contains(url.pathExtension.lowercased()) else {
                throw ConvertError("Convert to MP4/MOV/M4A first to edit its tags.")
            }
            let asset = AVURLAsset(url: url)
            let edited: [AVMetadataIdentifier: String] = [.commonIdentifierTitle: m.title, .commonIdentifierArtist: m.author,
                                                          .commonIdentifierCopyrights: m.copyright, .commonIdentifierDescription: m.description]
            var items = ((try? await asset.load(.metadata)) ?? []).filter { item in
                guard let id = item.identifier else { return true }
                return !edited.keys.contains(id) && item.commonKey.map { ![.commonKeyTitle, .commonKeyArtist, .commonKeyCopyrights, .commonKeyDescription].contains($0) } ?? true
            }
            for (id, value) in edited where !value.isEmpty {
                let item = AVMutableMetadataItem()
                item.identifier = id
                item.value = value as NSString
                items.append(item)
            }
            try await export(asset, preset: AVAssetExportPresetPassthrough, to: tmp, metadata: items)
        case .pdf:
            guard let doc = PDFDocument(url: url) else { throw ConvertError("Couldn't open the PDF.") }
            var attrs = doc.documentAttributes ?? [:]
            attrs[PDFDocumentAttribute.titleAttribute] = m.title
            attrs[PDFDocumentAttribute.authorAttribute] = m.author
            attrs[PDFDocumentAttribute.subjectAttribute] = m.description
            attrs[PDFDocumentAttribute.keywordsAttribute] = keywords
            doc.documentAttributes = attrs
            guard doc.write(to: tmp) else { throw ConvertError("Couldn't write the PDF.") }
        default:
            throw ConvertError("RAW and other files can't be edited in place; convert them first.")
        }
        _ = try fm.replaceItemAt(url, withItemAt: tmp)
    }
}

// MARK: - 3D models

extension Kind {
    static let modelExtensions: Set<String> = ["obj", "stl", "ply", "3mf", "glb", "gltf", "stp", "step", "usdz", "usd", "usda", "usdc", "abc"]
}

enum Models3D {
    struct Triangle { var a, b, c: SIMD3<Float> }

    static let outputs: [Format] = [
        .init(id: "stl", ext: "stl", label: "STL"),
        .init(id: "3mf", ext: "3mf", label: "3MF"),
        .init(id: "obj", ext: "obj", label: "OBJ"),
        .init(id: "ply", ext: "ply", label: "PLY"),
        .init(id: "usdz", ext: "usdz", label: "USDZ"),
        .init(id: "usda", ext: "usda", label: "USDA"),
    ]

    /// `quality` only matters for STEP: how closely the triangles follow the CAD file's curved surfaces.
    static func convert(_ input: URL, to out: URL, formatID: String, quality: Quality = .high) throws {
        var tris = try load(input, quality: quality)
        guard !tris.isEmpty else { throw ConvertError("No triangles found in this model.") }
        // glTF is Y-up; printing formats are Z-up, so stand the model on the bed the way it was authored.
        if ["glb", "gltf"].contains(input.pathExtension.lowercased()), ["stl", "3mf"].contains(formatID) {
            func up(_ v: SIMD3<Float>) -> SIMD3<Float> { SIMD3(v.x, -v.z, v.y) }
            tris = tris.map { Triangle(a: up($0.a), b: up($0.b), c: up($0.c)) }
        }
        switch formatID {
        case "stl": try writeSTL(tris, to: out)
        case "obj": try writeOBJ(tris, to: out)
        case "ply": try writePLY(tris, to: out)
        case "3mf": try write3MF(tris, to: out)
        default: try writeModelIO(tris, to: out)
        }
    }

    // MARK: Reading

    static func load(_ url: URL, quality: Quality = .high) throws -> [Triangle] {
        if url.pathExtension.lowercased() == "3mf" { return try read3MF(url) }
        if ["stp", "step"].contains(url.pathExtension.lowercased()) { return try readSTEP(url, quality: quality) }
        if ["glb", "gltf"].contains(url.pathExtension.lowercased()) { return try GLTF.triangles(url) }
        guard MDLAsset.canImportFileExtension(url.pathExtension.lowercased()) else {
            throw ConvertError("macOS can't read .\(url.pathExtension) models.")
        }
        let asset = MDLAsset(url: url)
        var tris: [Triangle] = []
        func walk(_ object: MDLObject, _ parent: simd_float4x4) {
            let local = object.transform?.matrix ?? matrix_identity_float4x4
            let world = parent * local
            if let mesh = object as? MDLMesh { tris += triangles(of: mesh, world) }
            for child in object.children.objects { walk(child, world) }
        }
        for i in 0..<asset.count { walk(asset.object(at: i), matrix_identity_float4x4) }
        return tris
    }

    static func triangles(of mesh: MDLMesh, _ transform: simd_float4x4) -> [Triangle] {
        guard let positions = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { return [] }
        let base = positions.dataStart
        func vertex(_ i: Int) -> SIMD3<Float> {
            let p = base.advanced(by: i * positions.stride).assumingMemoryBound(to: Float.self)
            let v = transform * SIMD4<Float>(p[0], p[1], p[2], 1)
            return SIMD3(v.x, v.y, v.z)
        }
        var tris: [Triangle] = []
        for case let sub as MDLSubmesh in mesh.submeshes ?? [] where sub.geometryType == .triangles {
            let map = sub.indexBuffer.map()
            let count = sub.indexCount
            func index(_ i: Int) -> Int {
                switch sub.indexType {
                case .uInt8: return Int(map.bytes.assumingMemoryBound(to: UInt8.self)[i])
                case .uInt16: return Int(map.bytes.assumingMemoryBound(to: UInt16.self)[i])
                default: return Int(map.bytes.assumingMemoryBound(to: UInt32.self)[i])
                }
            }
            for t in stride(from: 0, to: count - 2, by: 3) {
                tris.append(Triangle(a: vertex(index(t)), b: vertex(index(t + 1)), c: vertex(index(t + 2))))
            }
        }
        return tris
    }

    /// The bundled helper (OpenCASCADE + Draco), for the two 3D formats Swift can't decode alone.
    static func meshHelper() throws -> String {
        guard let path = Tools.bundled("elconvo-mesh") else { throw ConvertError("This copy of Elconvo is missing its 3D helper. Download it again from ai.itzkin.com/elconvo.") }
        return path
    }

    /// Runs the helper; its errors are already plain sentences, so they're passed on without its name.
    static func runHelper(_ args: [String]) throws {
        do { try Converter.runSync(try meshHelper(), args) } catch let e as ConvertError {
            throw ConvertError(e.message.replacingOccurrences(of: "elconvo-mesh: ", with: ""))
        }
    }

    /// STEP is exact CAD geometry; the helper cuts it into triangles (in millimetres) and hands back an STL.
    static func readSTEP(_ url: URL, quality: Quality) throws -> [Triangle] {
        let detail = [.small: "draft", .balanced: "normal", .high: "normal", .maximum: "fine"][quality] ?? "normal"
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("elconvo-step-\(UUID().uuidString).stl")
        defer { try? FileManager.default.removeItem(at: temp) }
        try runHelper(["step", url.path, temp.path, detail])
        return try readBinarySTL(temp)
    }

    static func readBinarySTL(_ url: URL) throws -> [Triangle] {
        let d = try Data(contentsOf: url)
        guard d.count >= 84 else { throw ConvertError("The converted model came back empty.") }
        return d.withUnsafeBytes { p in
            let n = min(Int(p.loadUnaligned(fromByteOffset: 80, as: UInt32.self)), (d.count - 84) / 50)
            func v(_ o: Int) -> SIMD3<Float> {
                SIMD3(p.loadUnaligned(fromByteOffset: o, as: Float.self), p.loadUnaligned(fromByteOffset: o + 4, as: Float.self),
                      p.loadUnaligned(fromByteOffset: o + 8, as: Float.self))
            }
            return (0..<n).map { i in let o = 84 + i * 50 + 12; return Triangle(a: v(o), b: v(o + 12), c: v(o + 24)) }
        }
    }

    /// 3MF is a zip of XML; this reads every mesh in every model part (geometry only, no colours).
    static func read3MF(_ url: URL) throws -> [Triangle] {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("elconvo-3mf-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        try Converter.runSync("/usr/bin/tar", ["-x", "-f", url.path, "-C", temp.path])
        var tris: [Triangle] = []
        let walker = fm.enumerator(at: temp, includingPropertiesForKeys: nil)
        while let f = walker?.nextObject() as? URL {
            guard f.pathExtension.lowercased() == "model" else { continue }
            let reader = ThreeMFReader()
            let parser = XMLParser(contentsOf: f)!
            parser.delegate = reader
            parser.parse()
            tris += reader.triangles
        }
        return tris
    }

    final class ThreeMFReader: NSObject, XMLParserDelegate {
        var vertices: [SIMD3<Float>] = []
        var triangles: [Triangle] = []
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
            switch name.split(separator: ":").last {
            case "mesh": vertices = []
            case "vertex":
                vertices.append(SIMD3(Float(a["x"] ?? "") ?? 0, Float(a["y"] ?? "") ?? 0, Float(a["z"] ?? "") ?? 0))
            case "triangle":
                guard let i = Int(a["v1"] ?? ""), let j = Int(a["v2"] ?? ""), let k = Int(a["v3"] ?? ""),
                      max(i, j, k) < vertices.count else { return }
                triangles.append(Triangle(a: vertices[i], b: vertices[j], c: vertices[k]))
            default: break
            }
        }
    }

    /// glTF 2.0 (.glb, or .gltf with embedded or neighbouring buffers): every triangle mesh in the
    /// default scene, with node transforms applied. Geometry only; materials and textures are dropped.
    enum GLTF {
        static func triangles(_ url: URL) throws -> [Triangle] {
            let raw = try Data(contentsOf: url)
            var jsonData = raw
            var glbBin: Data?
            if raw.count >= 12, raw.prefix(4) == Data("glTF".utf8) {
                jsonData = Data(); var at = 12
                while at + 8 <= raw.count {
                    let length = Int(u32(raw, at)), type = u32(raw, at + 4)
                    let start = at + 8, end = min(start + length, raw.count)
                    if type == 0x4E4F_534A { jsonData = raw.subdata(in: start..<end) }
                    else if type == 0x004E_4942 { glbBin = raw.subdata(in: start..<end) }
                    at = start + length
                }
            }
            guard let doc = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                throw ConvertError("This isn't a readable glTF file.")
            }
            let required = doc["extensionsRequired"] as? [String] ?? []
            if let squeezed = required.first(where: { $0.contains("meshopt") }) {
                throw ConvertError("This model is compressed with \(squeezed), which Elconvo can't unpack yet. Export it again without mesh compression.")
            }
            let buffers: [Data] = try (doc["buffers"] as? [[String: Any]] ?? []).map { b in
                guard let uri = b["uri"] as? String else { return glbBin ?? Data() }
                if uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") {
                    return Data(base64Encoded: String(uri[uri.index(after: comma)...])) ?? Data()
                }
                let file = url.deletingLastPathComponent().appendingPathComponent(uri.removingPercentEncoding ?? uri)
                guard let d = try? Data(contentsOf: file) else {
                    throw ConvertError("This .gltf keeps its geometry in \(uri), which Elconvo couldn't open. Convert the .glb version, or put \(uri) next to it.")
                }
                return d
            }
            let views = doc["bufferViews"] as? [[String: Any]] ?? []
            let accessors = doc["accessors"] as? [[String: Any]] ?? []
            let meshes = doc["meshes"] as? [[String: Any]] ?? []
            let nodes = doc["nodes"] as? [[String: Any]] ?? []

            /// Reads accessor `i` as rows of `width` floats (integers as plain numbers, normalised ones scaled to 0…1 / -1…1).
            func read(_ i: Int, width: Int) -> [[Float]] {
                guard i < accessors.count else { return [] }
                let a = accessors[i]
                guard let vi = a["bufferView"] as? Int, vi < views.count else { return [] }
                let v = views[vi]
                guard let bi = v["buffer"] as? Int, bi < buffers.count else { return [] }
                let buf = buffers[bi]
                let comp = a["componentType"] as? Int ?? 5126, count = a["count"] as? Int ?? 0
                let normalized = a["normalized"] as? Bool ?? false
                let size = [5120: 1, 5121: 1, 5122: 2, 5123: 2, 5125: 4, 5126: 4][comp] ?? 4
                let stride = (v["byteStride"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? size * width
                let base = (v["byteOffset"] as? Int ?? 0) + (a["byteOffset"] as? Int ?? 0)
                guard count > 0, base + stride * (count - 1) + size * width <= buf.count else { return [] }
                return buf.withUnsafeBytes { p in
                    (0..<count).map { row in
                        (0..<width).map { col -> Float in
                            let o = base + row * stride + col * size
                            switch comp {
                            case 5120: let x = Float(p.load(fromByteOffset: o, as: Int8.self)); return normalized ? max(x / 127, -1) : x
                            case 5121: let x = Float(p.load(fromByteOffset: o, as: UInt8.self)); return normalized ? x / 255 : x
                            case 5122: let x = Float(p.loadUnaligned(fromByteOffset: o, as: Int16.self)); return normalized ? max(x / 32767, -1) : x
                            case 5123: let x = Float(p.loadUnaligned(fromByteOffset: o, as: UInt16.self)); return normalized ? x / 65535 : x
                            case 5125: return Float(p.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                            default: return p.loadUnaligned(fromByteOffset: o, as: Float.self)
                            }
                        }
                    }
                }
            }
            func indices(_ i: Int) -> [Int] {
                guard i < accessors.count, let vi = accessors[i]["bufferView"] as? Int, vi < views.count else { return [] }
                return read(i, width: 1).map { Int($0[0]) }   // UInt32 indices above 2^24 are beyond any mesh we'd load
            }

            /// A Draco-compressed primitive: its bytes go to the helper, which hands back points and triangles.
            func decodeDraco(_ ext: [String: Any]) throws -> ([SIMD3<Float>], [Int])? {
                guard let vi = ext["bufferView"] as? Int, vi < views.count,
                      let bi = views[vi]["buffer"] as? Int, bi < buffers.count else { return nil }
                let start = views[vi]["byteOffset"] as? Int ?? 0, length = views[vi]["byteLength"] as? Int ?? 0
                guard start + length <= buffers[bi].count else { return nil }
                let positionID = (ext["attributes"] as? [String: Any])?["POSITION"] as? Int ?? -1
                let fm = FileManager.default, id = UUID().uuidString
                let input = fm.temporaryDirectory.appendingPathComponent("elconvo-\(id).drc")
                let output = fm.temporaryDirectory.appendingPathComponent("elconvo-\(id).bin")
                defer { try? fm.removeItem(at: input); try? fm.removeItem(at: output) }
                try buffers[bi].subdata(in: start..<start + length).write(to: input)
                try runHelper(["draco", input.path, output.path, String(positionID)])
                let d = try Data(contentsOf: output)
                return d.withUnsafeBytes { p in
                    guard d.count >= 8 else { return nil }
                    let nv = Int(p.loadUnaligned(as: UInt32.self))
                    guard d.count >= 4 + nv * 12 + 4 else { return nil }
                    let pts = (0..<nv).map { i -> SIMD3<Float> in
                        let o = 4 + i * 12
                        return SIMD3(p.loadUnaligned(fromByteOffset: o, as: Float.self), p.loadUnaligned(fromByteOffset: o + 4, as: Float.self),
                                     p.loadUnaligned(fromByteOffset: o + 8, as: Float.self))
                    }
                    let base = 4 + nv * 12, nf = Int(p.loadUnaligned(fromByteOffset: base, as: UInt32.self))
                    guard d.count >= base + 4 + nf * 12 else { return nil }
                    let idx = (0..<nf * 3).map { Int(p.loadUnaligned(fromByteOffset: base + 4 + $0 * 4, as: UInt32.self)) }
                    return (pts, idx)
                }
            }

            var tris: [Triangle] = []
            func add(mesh m: Int, _ world: simd_float4x4) throws {
                guard m < meshes.count else { return }
                for prim in meshes[m]["primitives"] as? [[String: Any]] ?? [] {
                    let mode = prim["mode"] as? Int ?? 4
                    if let draco = (prim["extensions"] as? [String: Any])?["KHR_draco_mesh_compression"] as? [String: Any] {
                        if let (pts, idx) = try decodeDraco(draco) {
                            for t in stride(from: 0, to: idx.count - 2, by: 3) where max(idx[t], idx[t + 1], idx[t + 2]) < pts.count {
                                func w(_ p: SIMD3<Float>) -> SIMD3<Float> { let v = world * SIMD4<Float>(p, 1); return SIMD3(v.x, v.y, v.z) }
                                tris.append(Triangle(a: w(pts[idx[t]]), b: w(pts[idx[t + 1]]), c: w(pts[idx[t + 2]])))
                            }
                        }
                        continue
                    }
                    guard [4, 5, 6].contains(mode),
                          let pos = (prim["attributes"] as? [String: Any])?["POSITION"] as? Int else { continue }
                    let pts = read(pos, width: 3).map { r -> SIMD3<Float> in
                        let w = world * SIMD4<Float>(r[0], r[1], r[2], 1); return SIMD3(w.x, w.y, w.z)
                    }
                    let idx = (prim["indices"] as? Int).map(indices) ?? Array(pts.indices)
                    func tri(_ i: Int, _ j: Int, _ k: Int) {
                        guard max(idx[i], idx[j], idx[k]) < pts.count else { return }
                        tris.append(Triangle(a: pts[idx[i]], b: pts[idx[j]], c: pts[idx[k]]))
                    }
                    switch mode {
                    case 5: for t in 0..<max(idx.count - 2, 0) { t % 2 == 0 ? tri(t, t + 1, t + 2) : tri(t + 1, t, t + 2) }
                    case 6: for t in 1..<max(idx.count - 1, 1) { tri(0, t, t + 1) }
                    default: for t in stride(from: 0, to: idx.count - 2, by: 3) { tri(t, t + 1, t + 2) }
                    }
                }
            }
            func local(_ n: [String: Any]) -> simd_float4x4 {
                if let m = n["matrix"] as? [Double], m.count == 16 {
                    let f = m.map(Float.init)
                    return simd_float4x4(columns: (SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                                                   SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15])))
                }
                let t = (n["translation"] as? [Double] ?? [0, 0, 0]).map(Float.init)
                let r = (n["rotation"] as? [Double] ?? [0, 0, 0, 1]).map(Float.init)
                let s = (n["scale"] as? [Double] ?? [1, 1, 1]).map(Float.init)
                var m = simd_float4x4(simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3]))
                m.columns.0 *= s[0]; m.columns.1 *= s[1]; m.columns.2 *= s[2]
                m.columns.3 = SIMD4(t[0], t[1], t[2], 1)
                return m
            }
            func walk(_ i: Int, _ parent: simd_float4x4, depth: Int) throws {
                guard i < nodes.count, depth < 64 else { return }
                let world = parent * local(nodes[i])
                if let m = nodes[i]["mesh"] as? Int { try add(mesh: m, world) }
                for c in nodes[i]["children"] as? [Int] ?? [] { try walk(c, world, depth: depth + 1) }
            }
            let scenes = doc["scenes"] as? [[String: Any]] ?? []
            let roots = scenes.isEmpty ? nil : scenes[min(doc["scene"] as? Int ?? 0, scenes.count - 1)]["nodes"] as? [Int]
            if let roots {
                for r in roots { try walk(r, matrix_identity_float4x4, depth: 0) }
            } else {
                for m in meshes.indices { try add(mesh: m, matrix_identity_float4x4) }
            }
            return tris
        }

        static func u32(_ d: Data, _ at: Int) -> UInt32 {
            d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }
        }
    }

    // MARK: Writing

    /// Shared vertices and index triples, for the formats that want them.
    static func indexed(_ tris: [Triangle]) -> (vertices: [SIMD3<Float>], faces: [(Int, Int, Int)]) {
        var lookup: [SIMD3<Float>: Int] = [:]
        var vertices: [SIMD3<Float>] = []
        func id(_ v: SIMD3<Float>) -> Int {
            if let i = lookup[v] { return i }
            lookup[v] = vertices.count
            vertices.append(v)
            return vertices.count - 1
        }
        let faces = tris.map { (id($0.a), id($0.b), id($0.c)) }
        return (vertices, faces)
    }

    static func writeSTL(_ tris: [Triangle], to out: URL) throws {
        var data = Data(count: 80)   // header
        var count = UInt32(tris.count)
        data.append(Data(bytes: &count, count: 4))
        for t in tris {
            var floats = [simd_normalize(simd_cross(t.b - t.a, t.c - t.a))]
            floats += [t.a, t.b, t.c]
            for v in floats {
                var xyz = [v.x.isNaN ? 0 : v.x, v.y.isNaN ? 0 : v.y, v.z.isNaN ? 0 : v.z]
                data.append(Data(bytes: &xyz, count: 12))
            }
            data.append(contentsOf: [0, 0])   // attribute byte count
        }
        try data.write(to: out)
    }

    static func writeOBJ(_ tris: [Triangle], to out: URL) throws {
        let (vertices, faces) = indexed(tris)
        var s = "# Exported by Elconvo\n"
        s.reserveCapacity(vertices.count * 32 + faces.count * 24)
        for v in vertices { s += "v \(v.x) \(v.y) \(v.z)\n" }
        for f in faces { s += "f \(f.0 + 1) \(f.1 + 1) \(f.2 + 1)\n" }
        try s.write(to: out, atomically: true, encoding: .utf8)
    }

    static func writePLY(_ tris: [Triangle], to out: URL) throws {
        let (vertices, faces) = indexed(tris)
        var s = "ply\nformat ascii 1.0\ncomment Exported by Elconvo\nelement vertex \(vertices.count)\nproperty float x\nproperty float y\nproperty float z\nelement face \(faces.count)\nproperty list uchar int vertex_indices\nend_header\n"
        s.reserveCapacity(vertices.count * 32 + faces.count * 24)
        for v in vertices { s += "\(v.x) \(v.y) \(v.z)\n" }
        for f in faces { s += "3 \(f.0) \(f.1) \(f.2)\n" }
        try s.write(to: out, atomically: true, encoding: .utf8)
    }

    static func write3MF(_ tris: [Triangle], to out: URL) throws {
        let (vertices, faces) = indexed(tris)
        var model = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<model unit=\"millimeter\" xml:lang=\"en-US\" xmlns=\"http://schemas.microsoft.com/3dmanufacturing/core/2015/02\">\n<resources><object id=\"1\" type=\"model\"><mesh><vertices>\n"
        model.reserveCapacity(vertices.count * 48 + faces.count * 40)
        for v in vertices { model += "<vertex x=\"\(v.x)\" y=\"\(v.y)\" z=\"\(v.z)\"/>\n" }
        model += "</vertices><triangles>\n"
        for f in faces { model += "<triangle v1=\"\(f.0)\" v2=\"\(f.1)\" v3=\"\(f.2)\"/>\n" }
        model += "</triangles></mesh></object></resources>\n<build><item objectid=\"1\"/></build>\n</model>\n"
        try Converter.writeZip([
            "[Content_Types].xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>
            """,
            "_rels/.rels": """
            <?xml version="1.0" encoding="UTF-8"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>
            """,
            "3D/3dmodel.model": model,
        ], to: out)
    }

    /// USDA through Model I/O; USDZ through SceneKit, since Model I/O can't package it.
    static func writeModelIO(_ tris: [Triangle], to out: URL) throws {
        let (vertices, faces) = indexed(tris)
        var flat = vertices.flatMap { [$0.x, $0.y, $0.z] }
        var indices = faces.flatMap { [UInt32($0.0), UInt32($0.1), UInt32($0.2)] }
        let allocator = MDLMeshBufferDataAllocator()
        let vertexBuffer = allocator.newBuffer(with: Data(bytes: &flat, count: flat.count * 4), type: .vertex)
        let indexBuffer = allocator.newBuffer(with: Data(bytes: &indices, count: indices.count * 4), type: .index)
        let submesh = MDLSubmesh(indexBuffer: indexBuffer, indexCount: indices.count, indexType: .uInt32,
                                 geometryType: .triangles, material: MDLMaterial(name: "Default", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction()))
        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 12)
        let mesh = MDLMesh(vertexBuffer: vertexBuffer, vertexCount: vertices.count, descriptor: descriptor, submeshes: [submesh])
        mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
        let asset = MDLAsset()
        asset.add(mesh)
        if out.pathExtension.lowercased() == "usdz" {
            let scene = SCNScene(mdlAsset: asset)
            guard scene.write(to: out, options: nil, delegate: nil, progressHandler: nil) else {
                throw ConvertError("Couldn't write the USDZ.")
            }
        } else {
            guard MDLAsset.canExportFileExtension(out.pathExtension.lowercased()) else {
                throw ConvertError("This Mac can't write .\(out.pathExtension).")
            }
            try asset.export(to: out)
        }
    }
}
