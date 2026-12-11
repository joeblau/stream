import AppKit
import CoreImage
import Metal
import SwiftUI
import StreamCore
import UniformTypeIdentifiers

struct ColorTransformControlsView: View {
    @Binding var effects: SourceEffects
    @EnvironmentObject private var dispatcher: StudioCommandDispatcher
    @State private var importError: String?
    @State private var importing = false
    @State private var showMask = false

    var body: some View {
        DisclosureGroup("Chroma Key") {
            Toggle("Enable Chroma Key", isOn: $effects.chromaKey.isEnabled)
            if effects.chromaKey.isEnabled {
                HStack {
                    ColorPicker("Key Color", selection: keyColor, supportsOpacity: false)
                    Button("Sample", systemImage: "eyedropper") {
                        NSColorSampler().show { color in
                            guard let color else { return }
                            effects.chromaKey.keyColorHex = hex(color)
                        }
                    }.help("Sample a key color from the desktop")
                }
                HStack {
                    Button("Green") { effects.chromaKey.keyColorHex = "#00FF00" }
                    Button("Blue") { effects.chromaKey.keyColorHex = "#0000FF" }
                }
                ChromaKeyPreviewStrip(settings: effects.chromaKey)
                Slider(value: $effects.chromaKey.tolerance, in: 0...1) { Text("Tolerance") }
                    .accessibilityValue(percent(effects.chromaKey.tolerance))
                Slider(value: $effects.chromaKey.softness, in: 0.001...1) { Text("Edge Softness") }
                    .accessibilityValue(percent(effects.chromaKey.softness))
                Slider(value: $effects.chromaKey.spill, in: 0...1) { Text("Spill Suppression") }
                    .accessibilityValue(percent(effects.chromaKey.spill))
                Toggle("Before / Bypass Key", isOn: $effects.chromaKey.isBypassed)
                Text("Toggle the bypass to compare before and after. Changes reach Program immediately.")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
                DisclosureGroup("Garbage Mask", isExpanded: $showMask) {
                    // Keep a positive source-space rectangle while dragging.
                    Slider(value: $effects.chromaKey.left, in: 0...max(0,0.99-effects.chromaKey.right)) { Text("Left") }
                        .accessibilityLabel("Garbage mask left crop")
                        .accessibilityValue(percent(effects.chromaKey.left))
                    Slider(value: $effects.chromaKey.right, in: 0...max(0,0.99-effects.chromaKey.left)) { Text("Right") }
                        .accessibilityLabel("Garbage mask right crop")
                        .accessibilityValue(percent(effects.chromaKey.right))
                    Slider(value: $effects.chromaKey.top, in: 0...max(0,0.99-effects.chromaKey.bottom)) { Text("Top") }
                        .accessibilityLabel("Garbage mask top crop")
                        .accessibilityValue(percent(effects.chromaKey.top))
                    Slider(value: $effects.chromaKey.bottom, in: 0...max(0,0.99-effects.chromaKey.top)) { Text("Bottom") }
                        .accessibilityLabel("Garbage mask bottom crop")
                        .accessibilityValue(percent(effects.chromaKey.bottom))
                    Slider(value: $effects.chromaKey.maskFeather, in: 0...32) { Text("Mask Feather") }
                        .accessibilityValue(String(format: "%.1f pixels", effects.chromaKey.maskFeather))
                }
                Text("Keying preserves transparency for the image/video/background layers below this source.")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
        }
        DisclosureGroup("Color LUT") {
            LUTStatusView(runtime: dispatcher.lutLibrary, id: effects.lut.assetID)
            Picker("LUT Asset", selection: $effects.lut.assetID) {
                Text("None").tag(nil as AssetID?)
                ForEach(dispatcher.assetLibrary.assets.filter { $0.fileName.lowercased().hasSuffix(".cube") }) { asset in
                    Text(asset.name).tag(Optional(asset.id))
                }
            }
            Button(importing ? "Importing…" : "Import .cube LUT…") { importLUT() }.disabled(importing)
            if let importError {
                Text(importError)
                    .studioTextStyle(.caption)
                    .foregroundStyle(.red)
            }
            if effects.lut.assetID != nil {
                LUTPreviewStrip(runtime: dispatcher.lutLibrary, settings: effects.lut)
                Slider(value: $effects.lut.intensity, in: 0...1) { Text("LUT Intensity") }
                    .accessibilityValue(percent(effects.lut.intensity))
                Picker("LUT Color Space", selection: $effects.lut.colorSpace) {
                    Text("sRGB").tag(LUTColorSpace.sRGB)
                    Text("Linear sRGB").tag(LUTColorSpace.linearSRGB)
                }
                Toggle("Before / Bypass LUT", isOn: $effects.lut.isBypassed)
                Text("Applied after picture adjustments. Imported LUTs are copied into project Assets; missing files can be restored there. Supported: SDR 3D .cube, size 2–64, domain 0–1.")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
        }
    }

    private func percent(_ value: Double) -> String { String(format: "%.1f percent", value * 100) }

    private var keyColor: Binding<Color> {
        Binding(get: { Color(nsColor: NSColor(srgbRed: effects.chromaKey.color.x,
            green: effects.chromaKey.color.y, blue: effects.chromaKey.color.z, alpha: 1)) },
                set: { effects.chromaKey.keyColorHex = hex(NSColor($0)) })
    }
    private func hex(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? .green
        return String(format: "#%02X%02X%02X", Int((rgb.redComponent*255).rounded()),
                      Int((rgb.greenComponent*255).rounded()), Int((rgb.blueComponent*255).rounded()))
    }
    private func importLUT() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .plainText]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = true; importError = nil
        Task { @MainActor in
            defer { importing = false }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    let granted = url.startAccessingSecurityScopedResource()
                    defer { if granted { url.stopAccessingSecurityScopedResource() } }
                    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
                    return try CubeLUT.parse(file.read(upToCount: CubeLUT.maxFileBytes+1) ?? Data())
                }.value
                guard let asset = await dispatcher.assetLibrary.importFile(at: url, mode: .copy) else {
                    importError = "The LUT could not be copied into project Assets."; return
                }
                effects.lut.assetID = asset.id
            } catch { importError = String(describing: error) }
        }
    }
}

private struct LUTStatusView: View {
    @ObservedObject var runtime: LUTLibraryController
    let id: AssetID?
    var body: some View {
        if let id {
            switch runtime.statuses[id] {
            case .loading:
                Text("Loading LUT…")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            case .ready(let size):
                Text("\(size)³ LUT ready — compare Before / After below")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            case .failed(let message):
                Text(message)
                    .studioTextStyle(.caption)
                    .foregroundStyle(.red)
            case nil:
                Text("Waiting for LUT…")
                    .studioTextStyle(.caption)
                    .foregroundStyle(.studioSecondary)
            }
        }
    }
}

private struct ChromaKeyPreviewStrip: View {
    let settings: ChromaKeySettings
    @State private var beforeImage: CGImage?
    @State private var afterImage: CGImage?

    var body: some View {
        BeforeAfterPreviewTiles(
            before: beforeImage,
            after: afterImage,
            afterLabel: settings.isBypassed ? "After (Bypassed)" : "After",
            showCheckerboardOnAfter: true,
            accessibilityTitle: "Chroma Key Before and After preview"
        )
        .task(id: settings) {
            if afterImage != nil {
                try? await Task.sleep(for: .milliseconds(35))
            }
            guard !Task.isCancelled else { return }
            let rendered = await ColorTransformPreviewRenderer.shared.renderChroma(settings)
            guard !Task.isCancelled else { return }
            if let before = rendered.before { beforeImage = before }
            if let after = rendered.after { afterImage = after }
        }
    }
}

private struct LUTPreviewStrip: View {
    @ObservedObject var runtime: LUTLibraryController
    let settings: LUTSettings
    @State private var beforeImage: CGImage?
    @State private var afterImage: CGImage?

    private struct RenderKey: Equatable {
        let settings: LUTSettings
        let status: LUTLibraryController.Status?
        let generation: UUID?
    }

    private var renderKey: RenderKey {
        let id = settings.assetID
        return RenderKey(
            settings: settings,
            status: id.flatMap { runtime.statuses[$0] },
            generation: id.flatMap { runtime.loadedGenerations[$0] }
        )
    }

    var body: some View {
        BeforeAfterPreviewTiles(
            before: beforeImage,
            after: afterImage,
            afterLabel: settings.isBypassed ? "After (Bypassed)" : "After",
            showCheckerboardOnAfter: false,
            accessibilityTitle: "Color LUT Before and After preview"
        )
        .task(id: renderKey) {
            if afterImage != nil {
                try? await Task.sleep(for: .milliseconds(35))
            }
            guard !Task.isCancelled else { return }
            let rendered = await ColorTransformPreviewRenderer.shared.renderLUT(settings)
            guard !Task.isCancelled else { return }
            if let before = rendered.before { beforeImage = before }
            if let after = rendered.after { afterImage = after }
        }
    }
}

private struct BeforeAfterPreviewTiles: View {
    let before: CGImage?
    let after: CGImage?
    let afterLabel: String
    let showCheckerboardOnAfter: Bool
    let accessibilityTitle: String

    var body: some View {
        HStack(spacing: 8) {
            tile(image: before, label: "Before", checkerboard: false)
            tile(image: after, label: afterLabel, checkerboard: showCheckerboardOnAfter)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityTitle)
    }

    private func tile(image: CGImage?, label: String, checkerboard: Bool) -> some View {
        VStack(spacing: 3) {
            ZStack {
                if checkerboard {
                    CheckerboardBackdrop()
                } else {
                    Color.black.opacity(0.18)
                }
                if let image {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxHeight: 74)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 1)
            )
            Text(label)
                .studioTextStyle(.caption2)
                .foregroundStyle(.studioSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct CheckerboardBackdrop: View {
    var body: some View {
        SwiftUI.Canvas { context, size in
            let tile: CGFloat = 6
            let light = Color(white: 0.78)
            let dark = Color(white: 0.56)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))
            let rows = Int(ceil(size.height / tile))
            let cols = Int(ceil(size.width / tile))
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    let rect = CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                    context.fill(Path(rect), with: .color(dark))
                }
            }
        }
    }
}

/// Off-main lightweight Core Image renderer for the inspector's compact 160×90
/// Before / After previews. Disables implicit CI working-space conversion so
/// chroma keying and sRGB/linear-sRGB LUT evaluation match `SceneRenderer`.
private actor ColorTransformPreviewRenderer {
    static let shared = ColorTransformPreviewRenderer()
    private static let width = 160
    private static let height = 90

    private let context: CIContext
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private var greenPlate: (ci: CIImage, cg: CGImage)?
    private var bluePlate: (ci: CIImage, cg: CGImage)?
    private var lutPlate: (ci: CIImage, cg: CGImage)?

    private init() {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: NSNull(),
            .cacheIntermediates: false
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: options)
        } else {
            context = CIContext(options: options)
        }
    }

    func renderChroma(_ settings: ChromaKeySettings) async -> (before: CGImage?, after: CGImage?) {
        let key = settings.color
        let useBlue = key.z > key.y && key.z > key.x
        let plate = chromaPlate(blue: useBlue)
        if settings.isEnabled, !settings.isBypassed, settings.validationError == nil {
            for _ in 0..<120 {
                if Task.isCancelled { return (nil, nil) }
                if ColorCubeCache.shared.chroma(settings) != nil { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        guard !Task.isCancelled else { return (nil, nil) }
        let rect = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        let output = ColorTransformRenderer.key(settings, image: plate.ci)
        let after = context.createCGImage(output, from: rect, format: .RGBA8, colorSpace: srgb)
        return (plate.cg, after)
    }

    func renderLUT(_ settings: LUTSettings) async -> (before: CGImage?, after: CGImage?) {
        let plate = swatchPlate()
        if settings.isEnabled, let id = settings.assetID, let entry = LUTTableStore.shared.entry(id) {
            for _ in 0..<120 {
                if Task.isCancelled { return (nil, nil) }
                if ColorCubeCache.shared.lut(entry, intensity: settings.intensity, colorSpace: settings.colorSpace) != nil { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        guard !Task.isCancelled else { return (nil, nil) }
        let rect = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        let output = ColorTransformRenderer.lut(settings, image: plate.ci)
        let after = context.createCGImage(output, from: rect, format: .RGBA8, colorSpace: srgb)
        return (plate.cg, after)
    }

    private func chromaPlate(blue: Bool) -> (ci: CIImage, cg: CGImage) {
        if blue, let cached = bluePlate { return cached }
        if !blue, let cached = greenPlate { return cached }
        let w = Self.width, h = Self.height
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let ny = Double(y) / Double(h - 1)
            for x in 0..<w {
                let nx = Double(x) / Double(w - 1)
                // Unevenly lit studio screen gradient to exercise tolerance & softness.
                let shade = 0.72 + 0.24 * (1 - abs(nx - 0.5) * 1.1) - 0.12 * ny
                let screen: SIMD3<Double> = blue
                    ? SIMD3(0.05 * shade, 0.16 * shade, min(1, 0.94 * shade))
                    : SIMD3(0.05 * shade, min(1, 0.92 * shade), 0.08 * shade)

                // Soft-edged portrait subject (head + shoulders) with subtle edge spill.
                let hx = (nx - 0.5) / 0.16, hy = (ny - 0.36) / 0.25
                let headDist = sqrt(hx * hx + hy * hy)
                let sx = (nx - 0.5) / 0.34, sy = (ny - 0.92) / 0.36
                let shoulderDist = sqrt(sx * sx + sy * sy)
                let headMask = min(1, max(0, (1.06 - headDist) / 0.14))
                let shoulderMask = min(1, max(0, (1.05 - shoulderDist) / 0.12))
                let subjectMask = max(headMask, shoulderMask)

                let subject: SIMD3<Double>
                if headMask >= shoulderMask {
                    // Hair cap at top of head, warm skin below.
                    let isHair = ny < 0.29 + 0.03 * sin(nx * 18)
                    subject = isHair ? SIMD3(0.18, 0.13, 0.11) : SIMD3(0.76, 0.54, 0.42)
                } else {
                    // Neutral collar center + warm slate jacket.
                    let isCollar = abs(nx - 0.5) < 0.09 && ny < 0.74
                    subject = isCollar ? SIMD3(0.86, 0.86, 0.87) : SIMD3(0.24, 0.31, 0.44)
                }

                // Add subtle screen bounce spill near subject boundary.
                let edgeHalo = subjectMask * (1 - subjectMask) * 0.9
                var color = subject * subjectMask + screen * (1 - subjectMask)
                color = color * (1 - edgeHalo * 0.35) + screen * (edgeHalo * 0.35)

                let offset = (y * w + x) * 4
                pixels[offset] = Self.byte(color.x)
                pixels[offset + 1] = Self.byte(color.y)
                pixels[offset + 2] = Self.byte(color.z)
                pixels[offset + 3] = 255
            }
        }
        let built = makePlate(pixels: pixels)
        if blue { bluePlate = built } else { greenPlate = built }
        return built
    }

    private func swatchPlate() -> (ci: CIImage, cg: CGImage) {
        if let cached = lutPlate { return cached }
        let w = Self.width, h = Self.height
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let portraits: [SIMD3<Double>] = [
            SIMD3(0.89, 0.73, 0.62), // light skin
            SIMD3(0.75, 0.53, 0.39), // medium skin
            SIMD3(0.45, 0.28, 0.19), // deep skin
            SIMD3(0.28, 0.54, 0.84), // sky blue
            SIMD3(0.24, 0.56, 0.30), // foliage green
            SIMD3(0.91, 0.59, 0.29)  // warm highlight
        ]
        let chart: [SIMD3<Double>] = [
            SIMD3(0.84, 0.19, 0.18), // red
            SIMD3(0.92, 0.76, 0.18), // yellow
            SIMD3(0.20, 0.69, 0.30), // green
            SIMD3(0.16, 0.70, 0.78), // cyan
            SIMD3(0.21, 0.37, 0.85), // blue
            SIMD3(0.75, 0.25, 0.68)  // magenta
        ]
        for y in 0..<h {
            let ny = Double(y) / Double(h - 1)
            for x in 0..<w {
                let nx = Double(x) / Double(w - 1)
                let color: SIMD3<Double>
                if ny < 0.26 {
                    // Shadow-to-highlight grayscale ramp (sensitive to linear vs sRGB LUTs).
                    let luma = nx * nx * 0.25 + nx * 0.75
                    color = SIMD3(repeating: luma)
                } else if ny < 0.66 {
                    let index = min(portraits.count - 1, Int(nx * Double(portraits.count)))
                    let shade = 0.88 + 0.18 * (0.66 - ny) / 0.40
                    color = SIMD3(
                        min(1, portraits[index].x * shade),
                        min(1, portraits[index].y * shade),
                        min(1, portraits[index].z * shade)
                    )
                } else {
                    let index = min(chart.count - 1, Int(nx * Double(chart.count)))
                    color = chart[index]
                }
                let offset = (y * w + x) * 4
                pixels[offset] = Self.byte(color.x)
                pixels[offset + 1] = Self.byte(color.y)
                pixels[offset + 2] = Self.byte(color.z)
                pixels[offset + 3] = 255
            }
        }
        let built = makePlate(pixels: pixels)
        lutPlate = built
        return built
    }

    private func makePlate(pixels: [UInt8]) -> (ci: CIImage, cg: CGImage) {
        let w = Self.width, h = Self.height
        let data = Data(pixels)
        let cg = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: data as CFData)!,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
        let ci = CIImage(cgImage: cg)
        return (ci, cg)
    }

    private static func byte(_ value: Double) -> UInt8 {
        UInt8(min(255, max(0, (value * 255).rounded())))
    }
}
