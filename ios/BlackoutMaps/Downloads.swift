import CryptoKit
import Foundation

enum Store {
    static func directory(_ package: String) -> URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("blackout-maps", isDirectory: true)
            .appendingPathComponent(package, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func file(_ package: String, _ name: String) -> URL { directory(package).appendingPathComponent(name) }
}

struct RemotePart: Codable, Hashable {
    var url: URL
    var bytes: Int
    var sha256: String
}

struct RemotePack: Codable, Hashable {
    var key: String
    var url: URL?
    var file: String
    var gzip: Bool
    var bytes: Int?
    var label: String
    var sha256: String?
    var parts: [RemotePart] = []

    var downloadParts: [RemotePart] {
        if !parts.isEmpty { return parts }
        guard let url else { return [] }
        return [RemotePart(url: url, bytes: bytes ?? 0, sha256: sha256 ?? "")]
    }
}

struct MapPackage: Identifiable, Hashable {
    var id: String
    var name: String
    var flag: String
    var autoload: Bool?
    var files: [RemotePack]
    var country: String?
    var view: [Double]?
}

extension MapPackage: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, flag, autoload, files, assets, country, view
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        flag = try container.decode(String.self, forKey: .flag)
        autoload = try container.decodeIfPresent(Bool.self, forKey: .autoload)
        // Current catalogs put every layer in `assets`; `files` is the 1.0 single-URL list.
        files = try container.decodeIfPresent([RemotePack].self, forKey: .assets)
            ?? container.decodeIfPresent([RemotePack].self, forKey: .files)
            ?? []
        country = try container.decodeIfPresent(String.self, forKey: .country)
        view = try container.decodeIfPresent([Double].self, forKey: .view)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(flag, forKey: .flag)
        try container.encodeIfPresent(autoload, forKey: .autoload)
        try container.encode(files, forKey: .assets)
        try container.encodeIfPresent(country, forKey: .country)
        try container.encodeIfPresent(view, forKey: .view)
    }
}

enum BaseFiles {
    static func prepare() throws -> (map: URL, roads: URL, buildings: URL) {
        guard let map = Bundle.main.url(forResource: "portugal", withExtension: "pmtiles"),
              let roadsGz = Bundle.main.url(forResource: "roads.bin", withExtension: "gz"),
              let buildingsGz = Bundle.main.url(forResource: "buildings.bin", withExtension: "gz") else {
            throw EngineError("base")
        }
        let roads = Store.file("base", "roads.bin")
        let buildings = Store.file("base", "buildings.bin")
        try inflate(roadsGz, to: roads, bytes: 170_238_576)
        try inflate(buildingsGz, to: buildings, bytes: 79_915_812)
        return (map, roads, buildings)
    }

    private static func inflate(_ source: URL, to dest: URL, bytes: Int) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
        if size == bytes { return }
        try? FileManager.default.removeItem(at: dest)
        if PTGunzip(source, dest) != 0 { throw EngineError("gzip") }
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
        if finalSize != bytes { throw EngineError("short") }
    }
}

enum Catalog {
    private struct Entry: Decodable {
        var name: String
        var type: String
        var downloadURL: URL?
        enum CodingKeys: String, CodingKey {
            case name, type
            case downloadURL = "download_url"
        }
    }

    static func load() -> [MapPackage] {
        var byID: [String: MapPackage] = [:]
        for package in read(bundle()) + read(saved()) {
            byID[package.id] = package
        }
        return byID.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    static func remember(_ package: MapPackage) {
        let url = manifests().appendingPathComponent("\(package.id).json")
        try? FileManager.default.createDirectory(at: manifests(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(package).write(to: url)
    }

    // The packages live in bug-catcher90/blackout-maps-data. index.json lists them
    // all; the contents API is the fallback when the index cannot be read.
    private static let indexURL = URL(string: "https://raw.githubusercontent.com/bug-catcher90/blackout-maps-data/main/catalog/index.json")!
    private static let indexFormat = 1

    private static func indexed() async -> [MapPackage]? {
        var request = URLRequest(url: indexURL)
        request.cachePolicy = .reloadRevalidatingCacheData
        guard let result = try? await URLSession.shared.data(for: request),
              (result.1 as? HTTPURLResponse)?.statusCode == 200,
              let index = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
              (index["format"] as? Int) == indexFormat,
              let entries = index["packages"] as? [[String: Any]] else { return nil }
        let decoder = JSONDecoder()
        return entries.compactMap { entry -> MapPackage? in
            guard let body = try? JSONSerialization.data(withJSONObject: entry),
                  let package = try? decoder.decode(MapPackage.self, from: body),
                  listed(package) else { return nil }
            return package
        }.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    static func remote() async throws -> [MapPackage] {
        if let packages = await indexed() { return packages }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/bug-catcher90/blackout-maps-data/contents/catalog")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError("catalog") }
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var packages: [MapPackage] = []
        for entry in entries where entry.type == "file" && entry.name.hasSuffix(".json") && entry.name != "index.json" {
            guard let fileURL = entry.downloadURL else { continue }
            let (body, fileResponse) = try await URLSession.shared.data(from: fileURL)
            guard (fileResponse as? HTTPURLResponse)?.statusCode == 200 else { continue }
            guard let package = try? JSONDecoder().decode(MapPackage.self, from: body), Self.listed(package) else { continue }
            packages.append(package)
        }
        return packages.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private static func bundle() -> URL? { Bundle.main.resourceURL }
    private static func saved() -> URL? { manifests() }

    private static func manifests() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("blackout-maps", isDirectory: true)
            .appendingPathComponent("manifests", isDirectory: true)
    }

    private static func read(_ root: URL?) -> [MapPackage] {
        guard let root, let found = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        let decoder = JSONDecoder()
        var packages: [MapPackage] = []
        for case let url as URL in found where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let package = try? decoder.decode(MapPackage.self, from: data),
                  listed(package) else { continue }
            packages.append(package)
        }
        return packages
    }

    private static func listed(_ package: MapPackage) -> Bool {
        let keys = Set(package.files.map(\.key))
        return !package.name.isEmpty && !package.flag.isEmpty && keys.contains("water") && keys.contains("addresses")
    }
}

final class Downloader: NSObject, URLSessionDownloadDelegate {
    private let lock = NSLock()
    private var onStatus: (String, String, String?) -> Void = { _, _, _ in }
    private var session: URLSession!
    private var waits: [Int: CheckedContinuation<URL, Error>] = [:]
    private var destinations: [Int: URL] = [:]

    func start(onStatus: @escaping (String, String, String?) -> Void) {
        self.onStatus = onStatus
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func prepare(_ pack: RemotePack, package: String) async throws -> URL {
        let dest = Store.file(package, pack.file)
        if present(pack, at: dest) { return dest }
        onStatus(pack.key, pack.label, nil)
        let parts = pack.downloadParts
        guard !parts.isEmpty else { throw EngineError("url") }
        if parts.count > 1 || pack.sha256 != nil || (pack.url == nil && !pack.parts.isEmpty) {
            try await fetchParts(pack, parts: parts, dest: dest)
        } else {
            guard let url = pack.url ?? parts.first?.url else { throw EngineError("url") }
            let partial = Store.file(package, pack.file + ".part")
            let downloaded = try await download(url, to: partial) { [weak self] written, expected in
                self?.report(pack, written: written, expected: expected)
            }
            if pack.gzip {
                let code = PTGunzip(downloaded, dest)
                try? FileManager.default.removeItem(at: downloaded)
                if code != 0 { throw EngineError("gzip") }
            } else if downloaded != dest {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: downloaded, to: dest)
            }
        }
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
        if let bytes = pack.bytes, finalSize != bytes { throw EngineError("short") }
        if finalSize == 0 { throw EngineError("short") }
        if let sha = pack.sha256, (try? sha256File(dest)) != sha {
            try? FileManager.default.removeItem(at: dest)
            throw EngineError("checksum")
        }
        if let sha = pack.sha256 {
            try? sha.write(to: checksumFile(dest), atomically: true, encoding: .utf8)
        }
        return dest
    }

    func present(_ pack: RemotePack, at dest: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
        if let bytes = pack.bytes {
            if size != bytes { return false }
        } else if size <= 0 {
            return false
        }
        guard let sha = pack.sha256 else { return true }
        let mark = checksumFile(dest)
        if let saved = try? String(contentsOf: mark, encoding: .utf8), saved.trimmingCharacters(in: .whitespacesAndNewlines) == sha {
            return true
        }
        guard let actual = try? sha256File(dest), actual == sha else { return false }
        try? sha.write(to: mark, atomically: true, encoding: .utf8)
        return true
    }

    private func fetchParts(_ pack: RemotePack, parts: [RemotePart], dest: URL) async throws {
        let dir = dest.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let total = parts.reduce(0) { $0 + max($1.bytes, 0) }
        var before = 0
        var partFiles: [URL] = []
        for (index, part) in parts.enumerated() {
            let file = dir.appendingPathComponent(String(format: "%@.%03d.part", dest.lastPathComponent, index))
            let verified = URL(fileURLWithPath: file.path + ".ok")
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
            let ok = (try? String(contentsOf: verified, encoding: .utf8)) == part.sha256
            if !(size == part.bytes && ok) {
                try? FileManager.default.removeItem(at: verified)
                if size > part.bytes { try? FileManager.default.removeItem(at: file) }
                if size == part.bytes, (try? sha256File(file)) != part.sha256 {
                    try? FileManager.default.removeItem(at: file)
                }
                let have = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
                if have < part.bytes {
                    _ = try await download(part.url, to: file, resumeFrom: have) { [weak self] written, _ in
                        self?.report(pack, written: Int64(before) + written, expected: Int64(total))
                    }
                }
                let got = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
                if got != part.bytes || (try? sha256File(file)) != part.sha256 {
                    try? FileManager.default.removeItem(at: file)
                    throw EngineError("checksum")
                }
                try? part.sha256.write(to: verified, atomically: true, encoding: .utf8)
            }
            before += part.bytes
            report(pack, written: Int64(before), expected: Int64(total))
            partFiles.append(file)
        }
        let tmp = dir.appendingPathComponent(dest.lastPathComponent + ".tmp")
        try? FileManager.default.removeItem(at: tmp)
        if pack.gzip {
            let joined = dir.appendingPathComponent(dest.lastPathComponent + ".joined")
            try? FileManager.default.removeItem(at: joined)
            FileManager.default.createFile(atPath: joined.path, contents: nil)
            let joinHandle = try FileHandle(forWritingTo: joined)
            for file in partFiles {
                try appendFile(file, onto: joinHandle)
            }
            try joinHandle.close()
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let code = PTGunzip(joined, tmp)
            try? FileManager.default.removeItem(at: joined)
            if code != 0 { throw EngineError("gzip") }
        } else {
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let out = try FileHandle(forWritingTo: tmp)
            for file in partFiles {
                try appendFile(file, onto: out)
            }
            try out.close()
        }
        let finalSize = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)?.intValue ?? 0
        if let bytes = pack.bytes, finalSize != bytes {
            try? FileManager.default.removeItem(at: tmp)
            throw EngineError("checksum")
        }
        if let sha = pack.sha256, (try? sha256File(tmp)) != sha {
            try? FileManager.default.removeItem(at: tmp)
            throw EngineError("checksum")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        for file in partFiles {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: file.path + ".ok"))
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func appendFile(_ source: URL, onto handle: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        while true {
            let chunk = input.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
        }
    }

    private func report(_ pack: RemotePack, written: Int64, expected: Int64) {
        let amount: String
        if pack.key == "map", expected > 0 {
            amount = "\(min(100, Int((Double(written) / Double(expected) * 100).rounded())))%"
        } else {
            amount = "\(written / 1_000_000) MB"
        }
        onStatus(pack.key, pack.label, amount)
    }

    private func checksumFile(_ dest: URL) -> URL {
        URL(fileURLWithPath: dest.path + ".sha256")
    }

    private func sha256File(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func download(_ url: URL, to dest: URL, resumeFrom: Int = 0, progress: @escaping (Int64, Int64) -> Void) async throws -> URL {
        if resumeFrom > 0 {
            return try await downloadResumed(url, to: dest, resumeFrom: resumeFrom, progress: progress)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: url)
            lock.lock()
            waits[task.taskIdentifier] = continuation
            destinations[task.taskIdentifier] = dest
            lock.unlock()
            objc_setAssociatedObject(task, &ProgressKey.token, ProgressBox(progress), .OBJC_ASSOCIATION_RETAIN)
            task.resume()
        }
    }

    private func downloadResumed(_ url: URL, to dest: URL, resumeFrom: Int, progress: @escaping (Int64, Int64) -> Void) async throws -> URL {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw EngineError("http")
        }
        let append = resumeFrom > 0 && http.statusCode == 206
        if !append { try? FileManager.default.removeItem(at: dest) }
        if !FileManager.default.fileExists(atPath: dest.path) {
            FileManager.default.createFile(atPath: dest.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: dest)
        defer { try? handle.close() }
        if append {
            try handle.seekToEnd()
        } else {
            try handle.truncate(atOffset: 0)
        }
        var got = Int64(append ? resumeFrom : 0)
        let expected = http.expectedContentLength > 0
            ? Int64(append ? resumeFrom : 0) + http.expectedContentLength
            : -1
        var buffer = Data()
        buffer.reserveCapacity(1 << 16)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 16 {
                try handle.write(contentsOf: buffer)
                got += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress(got, expected)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            got += Int64(buffer.count)
            progress(got, expected)
        }
        return dest
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        (objc_getAssociatedObject(downloadTask, &ProgressKey.token) as? ProgressBox)?.progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        let dest = destinations[downloadTask.taskIdentifier]
        lock.unlock()
        guard let dest else { return }
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            finish(downloadTask.taskIdentifier, result: .success(dest))
        } catch {
            finish(downloadTask.taskIdentifier, result: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        finish(task.taskIdentifier, result: .failure(error))
    }

    private func finish(_ id: Int, result: Result<URL, Error>) {
        lock.lock()
        destinations[id] = nil
        let continuation = waits.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private func PTGunzip(_ source: URL, _ dest: URL) -> Int32 {
    source.withUnsafeFileSystemRepresentation { src in
        dest.withUnsafeFileSystemRepresentation { dst in
            guard let src, let dst else { return 1 }
            return PTGunzipFile(src, dst)
        }
    }
}

private enum ProgressKey { static var token = 0 }
private final class ProgressBox: NSObject {
    let progress: (Int64, Int64) -> Void
    init(_ progress: @escaping (Int64, Int64) -> Void) { self.progress = progress }
}
