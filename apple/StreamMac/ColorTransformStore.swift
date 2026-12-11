import Combine
import CoreImage
import Foundation
import StreamCore
import os.lock

/// Immutable prepared tables shared by preview/program. All file parsing and
/// cube generation happens off the render tick, with bounded pending work and
/// a 64 MiB LRU cache. Missing/loading/invalid tables render the original.
final class ColorCubeCache: @unchecked Sendable {
    static let shared = ColorCubeCache()
    struct Table: Sendable { var dimension: Int; var data: Data }
    private enum Key: Hashable, Sendable { case chroma(ChromaKeySettings); case lut(UUID, Double, LUTColorSpace) }
    private var lock = os_unfair_lock_s()
    private var tables: [Key: Table] = [:]
    private var order: [Key] = []
    private var pending = Set<Key>()
    private var bytes = 0
    private let worker = DispatchQueue(label: "stream.color-cubes", qos: .userInitiated)

    func chroma(_ input: ChromaKeySettings) -> Table? {
        var settings = input
        settings.left = 0; settings.right = 0; settings.top = 0; settings.bottom = 0; settings.maskFeather = 0
        let configuration = settings
        let key = Key.chroma(configuration)
        return table(key) { ChromaKeyTransform.cubeData(settings: configuration).map { Table(dimension: 64, data: $0) } }
    }
    func lut(_ entry: LUTTableStore.Entry, intensity: Double, colorSpace: LUTColorSpace = .sRGB) -> Table? {
        table(.lut(entry.generation, intensity, colorSpace)) {
            if colorSpace == .linearSRGB {
                return entry.cube.highPrecisionRGBAData(intensity: intensity).map { Table(dimension: $0.dimension, data: $0.data) }
            }
            return entry.cube.rgbaData(intensity: intensity).map { Table(dimension: entry.cube.dimension, data: $0) }
        }
    }
    private func table(_ key: Key, prepare: @escaping @Sendable () -> Table?) -> Table? {
        os_unfair_lock_lock(&lock)
        if let cached = tables[key] {
            order.removeAll { $0 == key }; order.append(key)
            os_unfair_lock_unlock(&lock)
            return cached
        }
        guard !pending.contains(key), pending.count < 4 else { os_unfair_lock_unlock(&lock); return nil }
        pending.insert(key)
        os_unfair_lock_unlock(&lock)
        worker.async { [self] in
            let generated = prepare()
            os_unfair_lock_lock(&lock)
            defer { os_unfair_lock_unlock(&lock) }
            pending.remove(key)
            guard let generated else { return }
            while (bytes + generated.data.count > 64*1024*1024 || tables.count >= 32), let first = order.first {
                order.removeFirst(); bytes -= tables.removeValue(forKey: first)?.data.count ?? 0
            }
            tables[key] = generated; order.append(key); bytes += generated.data.count
        }
        return nil
    }
}

final class LUTTableStore: @unchecked Sendable {
    static let shared = LUTTableStore()
    struct Entry: Sendable { let generation: UUID; let cube: CubeLUT }
    private var lock = os_unfair_lock_s()
    private var entries: [AssetID: Entry] = [:]
    func entry(_ id: AssetID) -> Entry? {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return entries[id]
    }
    func set(_ entry: Entry?, for id: AssetID) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; entries[id] = entry
    }
}

@MainActor final class LUTLibraryController: ObservableObject {
    enum Status: Equatable { case loading, ready(Int), failed(String) }
    private struct Signature: Equatable {
        let asset: LibraryAsset
        let contentRevision: UInt64
    }
    @Published private(set) var statuses: [AssetID: Status] = [:]
    @Published private(set) var loadedGenerations: [AssetID: UUID] = [:]
    private var signatures: [AssetID: Signature] = [:]
    private var generations: [AssetID: UUID] = [:]
    private var latestIDs = Set<AssetID>()
    private var pendingLoads = 0

    private func setStatus(_ status: Status?, for id: AssetID) {
        if statuses[id] != status { statuses[id] = status }
    }

    private func setLoadedGeneration(_ generation: UUID?, for id: AssetID) {
        if loadedGenerations[id] != generation { loadedGenerations[id] = generation }
    }

    func sync(ids: Set<AssetID>, library: AssetLibraryStore) {
        latestIDs = ids
        let allowed = Set(ids.sorted(by: { $0.description < $1.description }).prefix(32))
        for id in Array(signatures.keys) where !allowed.contains(id) {
            signatures[id] = nil; generations[id] = nil
            setLoadedGeneration(nil, for: id); setStatus(nil, for: id)
            LUTTableStore.shared.set(nil, for: id)
        }
        // Bound source-table memory too; a show may store many unused presets.
        for id in allowed {
            guard let asset = library.asset(withID: id) else {
                setStatus(.failed("LUT asset is missing. Restore it in Assets."), for: id)
                signatures[id] = nil; generations[id] = nil
                setLoadedGeneration(nil, for: id)
                LUTTableStore.shared.set(nil, for: id)
                continue
            }
            if case .missing(let reason) = library.availability(of: id) {
                setStatus(.failed("LUT is unavailable: \(reason). Restore it in Assets."), for: id)
                signatures[id] = nil; generations[id] = nil
                setLoadedGeneration(nil, for: id)
                LUTTableStore.shared.set(nil, for: id)
                continue
            }
            let signature = Signature(asset: asset, contentRevision: library.contentRevisions[id] ?? 0)
            guard signatures[id] != signature else { continue }
            guard pendingLoads < 4 else { continue }
            guard let access = library.access(for: id), access.isAccessible else {
                signatures[id] = nil; generations[id] = nil
                setLoadedGeneration(nil, for: id)
                setStatus(.failed("LUT could not be opened. Relink it in Assets."), for: id)
                LUTTableStore.shared.set(nil, for: id)
                continue
            }
            signatures[id] = signature
            let generation = UUID(); generations[id] = generation
            setLoadedGeneration(nil, for: id)
            setStatus(.loading, for: id)
            LUTTableStore.shared.set(nil, for: id)
            pendingLoads += 1
            Task { [weak self] in
                let result: Result<CubeLUT, Error> = await Task.detached(priority: .userInitiated) {
                    Result {
                        let file = try FileHandle(forReadingFrom: access.url)
                        defer { try? file.close(); withExtendedLifetime(access) {} }
                        return try CubeLUT.parse(file.read(upToCount: CubeLUT.maxFileBytes+1) ?? Data())
                    }
                }.value
                guard let self else { return }
                self.pendingLoads -= 1
                guard self.generations[id] == generation else {
                    self.sync(ids: self.latestIDs, library: library); return
                }
                switch result {
                case .success(let cube):
                    LUTTableStore.shared.set(.init(generation: generation, cube: cube), for: id)
                    self.setLoadedGeneration(generation, for: id)
                    self.setStatus(.ready(cube.dimension), for: id)
                case .failure(let error):
                    self.setLoadedGeneration(nil, for: id)
                    self.setStatus(.failed(String(describing: error)), for: id)
                }
                self.sync(ids: self.latestIDs, library: library)
            }
        }
        for id in ids where !allowed.contains(id) {
            setStatus(.failed("A show can load up to 32 LUT assets at once."), for: id)
        }
        for id in Array(statuses.keys) where !ids.contains(id) { setStatus(nil, for: id) }
        for id in Array(loadedGenerations.keys) where !ids.contains(id) { setLoadedGeneration(nil, for: id) }
    }
}

/// Effects run in source coordinates before framing. The LUT follows the
/// existing picture adjustments, in explicitly selected sRGB/linear-sRGB.
enum ColorTransformRenderer {
    static func key(_ settings: ChromaKeySettings, image: CIImage) -> CIImage {
        guard settings.isEnabled, !settings.isBypassed, settings.validationError == nil,
              let table = ColorCubeCache.shared.chroma(settings) else { return image }
        var output = cube(table, colorSpace: .sRGB, image: image)
        let e = image.extent
        let rect = CGRect(x: e.minX+e.width*settings.left, y: e.minY+e.height*settings.bottom,
                          width: e.width*(1-settings.left-settings.right), height: e.height*(1-settings.top-settings.bottom))
        if rect != e {
            var mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
                "inputExtent": CIVector(cgRect: rect), "inputRadius": 0,
                "inputColor": CIColor.white])?.outputImage ?? CIImage(color: .white).cropped(to: rect)
            if settings.maskFeather > 0 { mask = mask.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": settings.maskFeather]) }
            mask = mask.cropped(to: e)
            output = output.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: e), kCIInputMaskImageKey: mask])
        }
        return output.cropped(to: e)
    }
    static func lut(_ settings: LUTSettings, image: CIImage) -> CIImage {
        guard settings.isEnabled, let id = settings.assetID, let entry = LUTTableStore.shared.entry(id),
              let table = ColorCubeCache.shared.lut(entry, intensity: settings.intensity, colorSpace: settings.colorSpace) else { return image }
        return cube(table, colorSpace: settings.colorSpace, image: image).cropped(to: image.extent)
    }
    private static func cube(_ table: ColorCubeCache.Table, colorSpace: LUTColorSpace, image: CIImage) -> CIImage {
        // SceneRenderer deliberately disables implicit CI working-space
        // conversion. CIColorCubeWithColorSpace's inputColorSpace is ignored
        // in that context, so merely tagging a linear LUT silently evaluates
        // it on encoded samples. Convert explicitly around the raw cube;
        // these tone-curve filters unpremultiply/re-premultiply and retain
        // the keyed alpha. Small linear cubes are upsampled on an aligned
        // grid off-thread, avoiding finite cube-interpolation precision that
        // would crush near-black values after the transfer round trip.
        // Intensity is already blended in the LUT's declared space.
        let input = colorSpace == .linearSRGB ? image.applyingFilter("CISRGBToneCurveToLinear") : image
        let output = input.applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": table.dimension, "inputCubeData": table.data])
        return colorSpace == .linearSRGB ? output.applyingFilter("CILinearToSRGBToneCurve") : output
    }
}
