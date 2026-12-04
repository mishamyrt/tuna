import CryptoKit
import Foundation

struct CalibrationProfile: Identifiable {
    let id: String
    let name: String
    private let config: ACConfig

    init?(config: ACConfig) {
        var profile = ACConfig()
        profile.version = 2
        profile.left = config.left
        profile.right = config.right
        profile.name = config.name
        let name = withUnsafeBytes(of: profile.name) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let data = withUnsafeBytes(of: profile) { Data($0) }
        var empty = ACConfig()
        empty.version = 2
        guard !withUnsafeBytes(of: empty, { data.elementsEqual($0) }), ac_validate(&profile) else {
            return nil
        }
        self.config = profile
        self.name = name.isEmpty ? "Calibration profile" : name
        id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init?(data: Data) {
        guard data.count == MemoryLayout<ACConfig>.size else { return nil }
        let config = data.withUnsafeBytes { $0.loadUnaligned(as: ACConfig.self) }
        guard config.version == 2 else { return nil }
        self.init(config: config)
    }

    func apply(to candidate: inout ACConfig) {
        candidate.left = config.left
        candidate.right = config.right
        candidate.name = config.name
    }

    var data: Data { withUnsafeBytes(of: config) { Data($0) } }
}

struct ProfileLibrary {
    let directory: URL

    func load() -> [CalibrationProfile] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: .skipsHiddenFiles
        )) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "tunaprofile",
                  let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  properties.isRegularFile == true, properties.fileSize == MemoryLayout<ACConfig>.size,
                  let data = try? Data(contentsOf: url),
                  let profile = CalibrationProfile(data: data),
                  url.deletingPathExtension().lastPathComponent == profile.id else { return nil }
            return profile
        }
    }

    func save(_ profile: CalibrationProfile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: profile.id).appendingPathExtension("tunaprofile")
        try profile.data.write(to: url, options: .atomic)
    }

    func settings(for profile: CalibrationProfile) throws -> ACConfig? {
        let url = settingsURL(for: profile)
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = MemoryLayout<ACConfig>.size
            let data = try handle.read(upToCount: size + 1) ?? Data()
            guard data.count == size else { throw CocoaError(.fileReadCorruptFile) }
            var config = data.withUnsafeBytes { $0.loadUnaligned(as: ACConfig.self) }
            guard ac_validate(&config), CalibrationProfile(config: config)?.id == profile.id else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return config
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func saveSettings(_ config: ACConfig, for profile: CalibrationProfile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try withUnsafeBytes(of: config) {
            try Data($0).write(to: settingsURL(for: profile), options: .atomic)
        }
    }

    private func settingsURL(for profile: CalibrationProfile) -> URL {
        directory.appending(path: profile.id).appendingPathExtension("tunasettings")
    }
}
