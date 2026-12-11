import Combine
import Foundation
import CoreImage
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import StreamCore

@main struct ColorTransformHarness {
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var settings = ChromaKeySettings(); settings.isEnabled = true
        let started = Date()
        guard let table = ChromaKeyTransform.cubeData(settings: settings) else { fatalError("Cube failed") }
        precondition(table.count == 64*64*64*4*4)
        print("Chroma cube: \(table.count) bytes, \(Date().timeIntervalSince(started)) seconds (CPU prepare, off render thread)")
        // The shipping worker/cache must prepare the same table, never on the render tick.
        for _ in 0..<300 {
            if let cached = ColorCubeCache.shared.chroma(settings) {
                precondition(cached.data == table); break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(ColorCubeCache.shared.chroma(settings) != nil)
        try cpuFixture(settings: settings, directory: directory)
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal device required for GPU qualification") }
        let context = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let rect = CGRect(x: 0,y: 0,width: 2,height: 2)
        let control = bytes(CIImage(color: .red).cropped(to: rect), context: context, rect: rect)
        precondition(control.contains(where: { $0 != 0 }), "Metal solid-red control failed; GPU qualification cannot pass")
        let green = ColorTransformRenderer.key(settings, image: CIImage(color: CIColor(red:0,green:1,blue:0)).cropped(to:rect))
        precondition(bytes(green,context:context,rect:rect).allSatisfy { $0 == 0 }, "Keyed green must be transparent")
        let red = CIImage(color: CIColor(red:1,green:0,blue:0,alpha:0.4)).cropped(to:rect)
        let keyed = bytes(ColorTransformRenderer.key(settings,image:red),context:context,rect:rect)
        precondition(abs(Int(keyed[3])-102) <= 1, "Existing alpha must survive keying")
        var lut = LUTSettings(); lut.assetID = AssetID(); lut.intensity = 1
        let rows = (0..<8).map { "\($0/4) \(($0/2)%2) \($0%2)" }
        let cube = try CubeLUT.parse(Data((["LUT_3D_SIZE 2"]+rows).joined(separator:"\n").utf8))
        let entry = LUTTableStore.Entry(generation: UUID(),cube:cube)
        LUTTableStore.shared.set(entry,for:lut.assetID!)
        for _ in 0..<300 {
            if ColorCubeCache.shared.lut(entry,intensity:1) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let swapped = bytes(ColorTransformRenderer.lut(lut,image:red),context:context,rect:rect)
        precondition(swapped[2] > 98 && swapped[0] < 2 && abs(Int(swapped[3])-102) <= 1,
                     "LUT should map red to blue and preserve alpha")
        lut.isBypassed = true
        precondition(bytes(ColorTransformRenderer.lut(lut,image:red),context:context,rect:rect) == bytes(red,context:context,rect:rect))
        print("PASS: Metal CI key/alpha, LUT channel ordering and bypass")
        try await lutRelinkAndReplaceRegression(directory: directory, context: context)
        try await ColorGPUQualification.run(directory: directory, context: context, device: device)
    }

    static func lutRelinkAndReplaceRegression(directory: URL, context: CIContext) async throws {
        let fm = FileManager.default
        let tempRoot = directory.appendingPathComponent("lut-relink-regression", isDirectory: true)
        try? fm.removeItem(at: tempRoot)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let projectDir = tempRoot.appendingPathComponent("project", isDirectory: true)
        let sourceDir = tempRoot.appendingPathComponent("sources", isDirectory: true)
        try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)

        // Two distinct 2³ .cube LUTs: red->blue swap and red->green swap.
        let swapRBRows = (0..<8).map { "\($0 / 4) \(($0 / 2) % 2) \($0 % 2)" }
        let swapRGRows = (0..<8).map { "\(($0 / 2) % 2) \($0 % 2) \($0 / 4)" }
        let rbURL = sourceDir.appendingPathComponent("swap-rb.cube")
        let rgURL = sourceDir.appendingPathComponent("swap-rg.cube")
        try Data((["TITLE \"Swap RB\"", "LUT_3D_SIZE 2"] + swapRBRows).joined(separator: "\n").utf8).write(to: rbURL)
        try Data((["TITLE \"Swap RG\"", "LUT_3D_SIZE 2"] + swapRGRows).joined(separator: "\n").utf8).write(to: rgURL)

        let rect = CGRect(x: 0, y: 0, width: 2, height: 2)
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.4)).cropped(to: rect)
        let rawRed = bytes(red, context: context, rect: rect)

        func waitForCube(id: AssetID, expectedGeneration: UUID? = nil) async throws -> UUID {
            for _ in 0..<300 {
                if let entry = LUTTableStore.shared.entry(id),
                   expectedGeneration == nil || entry.generation != expectedGeneration,
                   ColorCubeCache.shared.lut(entry, intensity: 1, colorSpace: .sRGB) != nil {
                    return entry.generation
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            fatalError("Timed out waiting for LUT cube preparation for \(id)")
        }

        let (library, controller) = await MainActor.run {
            (AssetLibraryStore(directory: projectDir), LUTLibraryController())
        }

        guard let imported = await library.importFile(at: rbURL, mode: .copy),
              let copiedRelativePath = imported.relativePath else {
            fatalError("Failed to import regression LUT into temporary AssetLibraryStore")
        }
        let id = imported.id
        defer { LUTTableStore.shared.set(nil, for: id) }

        // 1. Initial load -> .ready(2) and red -> blue on Metal GPU.
        await MainActor.run { controller.sync(ids: [id], library: library) }
        for _ in 0..<200 {
            let status = await MainActor.run { controller.statuses[id] }
            if status == .ready(2) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let initialStatus = await MainActor.run { controller.statuses[id] }
        precondition(initialStatus == .ready(2), "Expected initial LUT status .ready(2), got \(String(describing: initialStatus))")
        let gen1 = try await waitForCube(id: id)
        var settings = LUTSettings(); settings.assetID = id; settings.intensity = 1
        let initialPixels = bytes(ColorTransformRenderer.lut(settings, image: red), context: context, rect: rect)
        precondition(initialPixels[2] > 98 && initialPixels[0] < 2 && abs(Int(initialPixels[3]) - 102) <= 1,
                     "Initial imported LUT did not swap red to blue")

        // Verify steady-state sync emits zero spurious objectWillChange notifications.
        let spuriousChanges = await MainActor.run { () -> Int in
            var count = 0
            let token = controller.objectWillChange.sink { count += 1 }
            controller.sync(ids: [id], library: library)
            controller.sync(ids: [id], library: library)
            withExtendedLifetime(token) {}
            return count
        }
        precondition(spuriousChanges == 0, "Steady-state LUT sync emitted \(spuriousChanges) spurious objectWillChange events")

        // 2. Delete project copy -> probe missing -> sync marks .failed and clears live LUTTableStore.
        let copiedFileURL = projectDir.appendingPathComponent(copiedRelativePath)
        try fm.removeItem(at: copiedFileURL)
        await MainActor.run { library.refreshAvailability(of: id) }
        for _ in 0..<200 {
            let isMissing = await MainActor.run {
                if case .missing = library.availability(of: id) { return true }
                return false
            }
            if isMissing { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        await MainActor.run { controller.sync(ids: [id], library: library) }
        let missingStatus = await MainActor.run { controller.statuses[id] }
        guard case .failed = missingStatus else {
            fatalError("Expected .failed status when LUT file is missing, got \(String(describing: missingStatus))")
        }
        precondition(LUTTableStore.shared.entry(id) == nil, "Missing LUT must be cleared from LUTTableStore")
        precondition(bytes(ColorTransformRenderer.lut(settings, image: red), context: context, rect: rect) == rawRed,
                     "Missing LUT must fall back to original pixels")

        // Verify failed steady-state sync also emits zero spurious notifications.
        let failedSpurious = await MainActor.run { () -> Int in
            var count = 0
            let token = controller.objectWillChange.sink { count += 1 }
            controller.sync(ids: [id], library: library)
            withExtendedLifetime(token) {}
            return count
        }
        precondition(failedSpurious == 0, "Missing-LUT steady-state sync emitted \(failedSpurious) spurious notifications")

        // 3. Same-ID byte-identical relink -> immediate recovery to .ready(2) + live GPU red -> blue.
        let relinked = await library.relink(id, to: rbURL)
        precondition(relinked, "Same-ID relink failed")
        let revAfterRelink = await MainActor.run { library.contentRevisions[id] ?? 0 }
        precondition(revAfterRelink == 1, "Relink must bump contentRevisions for \(id)")
        await MainActor.run { controller.sync(ids: [id], library: library) }
        for _ in 0..<200 {
            let status = await MainActor.run { controller.statuses[id] }
            if status == .ready(2) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let relinkedStatus = await MainActor.run { controller.statuses[id] }
        precondition(relinkedStatus == .ready(2), "Expected .ready(2) after same-ID relink, got \(String(describing: relinkedStatus))")
        let gen2 = try await waitForCube(id: id, expectedGeneration: gen1)
        let relinkedPixels = bytes(ColorTransformRenderer.lut(settings, image: red), context: context, rect: rect)
        precondition(relinkedPixels[2] > 98 && relinkedPixels[0] < 2 && abs(Int(relinkedPixels[3]) - 102) <= 1,
                     "Relinked LUT did not restore red->blue GPU transform")

        // 4. Same-ID replace with different 2³ LUT (red -> green) while already .ready(2).
        let replaced = await library.replace(id, with: rgURL)
        precondition(replaced, "Same-ID replace failed")
        let revAfterReplace = await MainActor.run { library.contentRevisions[id] ?? 0 }
        precondition(revAfterReplace == 2, "Replace must bump contentRevisions for \(id)")
        await MainActor.run { controller.sync(ids: [id], library: library) }
        for _ in 0..<200 {
            let loadedGen = await MainActor.run { controller.loadedGenerations[id] }
            let status = await MainActor.run { controller.statuses[id] }
            if status == .ready(2), loadedGen != nil, loadedGen != gen2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let gen3 = try await waitForCube(id: id, expectedGeneration: gen2)
        precondition(gen3 != gen2, "Same-ID replace must install a fresh LUT generation")
        let replacedPixels = bytes(ColorTransformRenderer.lut(settings, image: red), context: context, rect: rect)
        precondition(replacedPixels[1] > 98 && replacedPixels[0] < 2 && replacedPixels[2] < 2 && abs(Int(replacedPixels[3]) - 102) <= 1,
                     "Replaced LUT did not swap red to green on GPU")

        // 5. Direct access failure before availability probe catches up must not poison signatures.
        let currentRelPath = await MainActor.run { library.asset(withID: id)?.relativePath }!
        try fm.removeItem(at: projectDir.appendingPathComponent(currentRelPath))
        let freshController = await MainActor.run { LUTLibraryController() }
        await MainActor.run { freshController.sync(ids: [id], library: library) }
        let accessFailStatus = await MainActor.run { freshController.statuses[id] }
        guard case .failed = accessFailStatus else {
            fatalError("Expected .failed when access fails before probe, got \(String(describing: accessFailStatus))")
        }
        precondition(LUTTableStore.shared.entry(id) == nil, "Access failure must clear LUTTableStore")
        let recovered = await library.relink(id, to: rbURL)
        precondition(recovered, "Second same-ID relink failed")
        await MainActor.run { freshController.sync(ids: [id], library: library) }
        for _ in 0..<200 {
            let status = await MainActor.run { freshController.statuses[id] }
            if status == .ready(2) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let recoveredStatus = await MainActor.run { freshController.statuses[id] }
        precondition(recoveredStatus == .ready(2), "Expected .ready(2) after access-fail relink recovery")
        _ = try await waitForCube(id: id, expectedGeneration: gen3)
        let recoveredPixels = bytes(ColorTransformRenderer.lut(settings, image: red), context: context, rect: rect)
        precondition(recoveredPixels[2] > 98 && recoveredPixels[0] < 2,
                     "Access-fail relink recovery did not restore red->blue GPU transform")

        await MainActor.run { library.flushPendingWrites() }
        print("PASS: missing-LUT same-ID relink/replace recovery, access-failure recovery, and zero-churn steady-state sync")
    }

    static func bytes(_ image: CIImage, context: CIContext, rect: CGRect) -> [UInt8] {
        var pixels = [UInt8](repeating:0,count:Int(rect.width*rect.height)*4)
        context.render(image,toBitmap:&pixels,rowBytes:Int(rect.width)*4,bounds:rect,format:.RGBA8,
                       colorSpace:CGColorSpace(name:CGColorSpace.sRGB))
        return pixels
    }
    static func cpuFixture(settings: ChromaKeySettings, directory: URL) throws {
        let width = 640, height = 360
        var before = [UInt8](), after = [UInt8](), composite = [UInt8]()
        var fractional = 0
        for y in 0..<height { for x in 0..<width {
            let dx = (Double(x)-320)/100, dy = (Double(y)-180)/135
            let radial = sqrt(dx*dx+dy*dy)
            let edge = min(1,max(0,(1.02-radial)/0.08))
            let foreground = SIMD3<Double>(0.63,0.35,0.22)
            let screen = SIMD3<Double>(0.02,0.65+0.3*Double(x)/Double(width),0.01)
            let color = foreground*edge+screen*(1-edge)
            let transformed = ChromaKeyTransform.rgba(color,settings:settings)
            if transformed.w > 0 && transformed.w < 1 { fractional += 1 }
            let bg = SIMD3<Double>(0.1,0.2,0.7)
            let blended = SIMD3(transformed.x,transformed.y,transformed.z)+bg*(1-transformed.w)
            before += rgba(SIMD4(color.x,color.y,color.z,1))
            after += rgba(transformed)
            composite += rgba(SIMD4(blended.x,blended.y,blended.z,1))
        } }
        precondition(fractional > 100, "Soft edges must retain useful fractional alpha")
        try save(before,width:width,height:height,to:directory.appendingPathComponent("before.png"))
        try save(after,width:width,height:height,to:directory.appendingPathComponent("keyed.png"))
        try save(composite,width:width,height:height,to:directory.appendingPathComponent("composite.png"))
        print("PASS: CPU reference fixture, \(fractional) fractional-alpha edge pixels, premultiplied background composition")
    }
    static func rgba(_ c: SIMD4<Double>) -> [UInt8] {
        [c.x,c.y,c.z,c.w].map { UInt8(min(255,max(0,($0*255).rounded()))) }
    }
    static func save(_ bytes:[UInt8],width:Int,height:Int,to url:URL) throws {
        let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,
                            space:CGColorSpace(name:CGColorSpace.sRGB)!,
                            bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
        let target = CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(target,image,nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
    }
}
