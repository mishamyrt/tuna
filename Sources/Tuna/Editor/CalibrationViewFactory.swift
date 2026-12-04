import AppKit
import AudioToolbox
import SwiftUI

#if TUNA_DEV
@objc(TunaDevViewFactory)
#else
@objc(CalibrationViewFactory)
#endif
final class CalibrationViewFactory: NSObject, AUCocoaUIBase {
    func interfaceVersion() -> UInt32 { 0 }

    func uiView(forAudioUnit audioUnit: AudioUnit, with size: NSSize) -> NSView? {
        let makeView = { @MainActor in
            let bundle = Bundle(for: CalibrationViewFactory.self)
            let directory = URL.applicationSupportDirectory
                .appending(path: bundle.bundleIdentifier ?? bundle.bundleURL.deletingPathExtension().lastPathComponent)
                .appending(path: "Profiles", directoryHint: .isDirectory)
            let model = EditorModel(unit: audioUnit, library: ProfileLibrary(directory: directory))
            let view = NSHostingView(rootView: Editor(model: model))
            view.frame = NSRect(x: 0, y: 0, width: 690, height: 468)
            return view
        }
        if Thread.isMainThread { return MainActor.assumeIsolated { makeView() } }
        return DispatchQueue.main.sync { makeView() }
    }
}
