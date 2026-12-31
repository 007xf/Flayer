import AppKit
import SwiftUI

/// Remembers the window a dialog view sits in (the sheet window or the stand-alone panel), so that a save or open panel started
/// from the dialog can hang from it. Not observable: nothing is redrawn when it is set.
@MainActor
final class FlayerDialogWindowHolder: ObservableObject {
    weak var window: NSWindow?
}

/// A zero-size background view that reports the window its view is in.
struct FlayerDialogWindowReader: NSViewRepresentable {
    let holder: FlayerDialogWindowHolder

    final class Probe: NSView {
        weak var holder: FlayerDialogWindowHolder?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let found = window
            MainActor.assumeIsolated { holder?.window = found }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.holder = holder
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) { view.holder = holder }
}
