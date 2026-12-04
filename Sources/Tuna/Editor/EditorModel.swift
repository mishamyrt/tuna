import AppKit
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

let bandCount = Int(ACUserBands)

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var config = ACConfig()
    @Published private(set) var plot = CurvePlot()
    @Published private(set) var rate = 44_100.0
    @Published private(set) var clipping = false
    @Published var error: String?
    @Published var selection: Int? {
        didSet {
            if selection != oldValue { updateCurves() }
        }
    }
    @Published private var savedProfiles: [CalibrationProfile]

    private let unit: AudioUnit
    private let library: ProfileLibrary
    private var calculatingCurves = false
    private var needsCurveUpdate = false
    private var settingsSave: Task<Void, Never>?
    private var lastClip = Date.distantPast

    init(unit: AudioUnit, library: ProfileLibrary) {
        self.unit = unit
        self.library = library
        savedProfiles = library.load()
        refresh()
    }

    var activeProfile: CalibrationProfile? { CalibrationProfile(config: config) }

    var profiles: [CalibrationProfile] {
        var profiles = savedProfiles
        if let activeProfile, !profiles.contains(where: { $0.id == activeProfile.id }) {
            profiles.append(activeProfile)
        }
        return profiles.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var upperFrequency: Double { min(20_000, rate * 0.49) }
    var latencyMS: Double { 1000 * Double(ac_latency(config.mode, rate)) / rate }

    func band(_ index: Int) -> ACBand {
        withUnsafePointer(to: config) { ac_user_band($0, index) }
    }

    func refresh() {
        var status = ACStatus()
        var statusSize = UInt32(MemoryLayout<ACStatus>.size)
        var needsUpdate = false
        if AudioUnitGetProperty(unit, UInt32(ACStatusProperty), kAudioUnitScope_Global, 0,
                                &status, &statusSize) == noErr {
            if status.sample_rate != rate {
                rate = status.sample_rate
                needsUpdate = true
            }
            if status.peak > 1 {
                lastClip = Date()
            }
            let clipped = Date().timeIntervalSince(lastClip) < 1.25
            if clipping != clipped { clipping = clipped }
        }

        var current = ACConfig()
        var configSize = UInt32(MemoryLayout<ACConfig>.size)
        if AudioUnitGetProperty(unit, UInt32(ACConfigProperty), kAudioUnitScope_Global, 0,
                                &current, &configSize) == noErr,
           !withUnsafeBytes(of: current, { newBytes in
               withUnsafeBytes(of: config) { newBytes.elementsEqual($0) }
           }) {
            config = current
            let index = selection ?? 0
            if selection == nil || band(index).channels == 0 {
                selection = nearbyBand(from: index)
            }
            needsUpdate = true
        }
        if needsUpdate { updateCurves() }
    }

    func importProfile() {
        let panel = NSOpenPanel()
        panel.title = "Import SoundID Reference Profile"
        panel.allowedContentTypes = [UTType(filenameExtension: "tmreq") ?? .data]
        panel.message = "Choose the stereo Room EQ file exported for RME."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try self.addProfile(from: url)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func addProfile(from url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 64 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            error = "The profile exceeds 64 KB."
            return
        }
        var candidate = config
        let valid = url.deletingPathExtension().lastPathComponent.withCString { name in
            data.withUnsafeBytes {
                ac_import($0.bindMemory(to: UInt8.self).baseAddress, $0.count, name, &candidate)
            }
        }
        guard valid, let profile = CalibrationProfile(config: candidate) else {
            error = "Couldn’t read this preset. Export a stereo Room EQ (.tmreq) file for RME from SoundID Reference."
            return
        }
        try remember(profile)
        selectProfile(profile)
    }

    func selectProfile(_ profile: CalibrationProfile) {
        let active = activeProfile
        guard active?.id != profile.id else { return }
        do {
            let saved = try library.settings(for: profile)
            if let active {
                try remember(active)
                try library.saveSettings(config, for: active)
            }
            settingsSave?.cancel()
            var candidate = saved ?? config
            if saved == nil, active != nil {
                candidate = ACConfig()
                candidate.version = 2
                candidate.safe_headroom = 1
                candidate.wet = 1
            }
            profile.apply(to: &candidate)
            if send(candidate) {
                selection = nearbyBand(from: 0)
                if saved == nil { scheduleSettingsSave() }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remember(_ profile: CalibrationProfile) throws {
        guard !savedProfiles.contains(where: { $0.id == profile.id }) else { return }
        try library.save(profile)
        savedProfiles = library.load()
    }

    func change(_ update: (inout ACConfig) -> Void) {
        var edited = config
        update(&edited)
        if send(edited) { scheduleSettingsSave() }
    }

    private func scheduleSettingsSave() {
        settingsSave?.cancel()
        settingsSave = Task { [weak self, config, library] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                if let profile = CalibrationProfile(config: config) {
                    try library.saveSettings(config, for: profile)
                }
            } catch is CancellationError {
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }

    func edit(_ index: Int, _ update: (inout ACBand) -> Void) {
        var value = band(index)
        update(&value)
        change { ac_set_user_band(&$0, index, value) }
    }

    func addBand() {
        guard let index = (0..<bandCount).first(where: { band($0).channels == 0 }) else { return }
        edit(index) { $0 = ACBand(frequency: 1000, gain: 0, q: 1, kind: 0, channels: 3) }
        selection = index
    }

    func removeBand(_ index: Int) {
        edit(index) { $0 = ACBand() }
        if selection == index, band(index).channels == 0 {
            selection = nearbyBand(from: index)
        }
    }

    private func nearbyBand(from index: Int) -> Int? {
        (0..<index).last { band($0).channels != 0 }
            ?? (index..<bandCount).first { band($0).channels != 0 }
    }

    private func send(_ candidate: ACConfig) -> Bool {
        var edit = ACConfigEdit(original: config, updated: candidate)
        let result = AudioUnitSetProperty(unit, UInt32(ACConfigEditProperty), kAudioUnitScope_Global, 0,
                                          &edit, UInt32(MemoryLayout<ACConfigEdit>.size))
        if result == noErr {
            config = candidate
            updateCurves()
            return true
        } else {
            if result == ACConfigChanged {
                refresh()
                error = "The host changed the settings. Apply your edit again."
                return false
            }
            error = "The audio effect couldn’t apply the settings (\(result))."
            return false
        }
    }

    private func updateCurves() {
        if calculatingCurves {
            needsCurveUpdate = true
            return
        }
        calculatingCurves = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, config, rate, selection] in
            let result = CurvePlot.calculate(config: config, rate: rate, selection: selection)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.plot = result
                self.calculatingCurves = false
                if self.needsCurveUpdate {
                    self.needsCurveUpdate = false
                    self.updateCurves()
                }
            }
        }
    }
}
