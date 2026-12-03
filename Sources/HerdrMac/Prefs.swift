import Foundation
import Observation

/// The few preferences the window's views read, kept in UserDefaults. Not `@AppStorage`: that
/// makes its view again on every write to UserDefaults, whatever the key (the shown terminal,
/// a window's frame), and the window, the sidebar with all its rows and the mods panel were
/// made again with each, holding the main thread 25–70 ms (enough to tear the terminal).
@MainActor @Observable
final class Prefs {
    static let shared = Prefs()

    /// The mods panel is open.
    var showMods: Bool { didSet { if showMods != oldValue { defaults.set(showMods, forKey: "showMods") } } }
    /// The mod the panel shows.
    var panelMod: String { didSet { if panelMod != oldValue { defaults.set(panelMod, forKey: "modPanel.mod") } } }
    /// The panel shows its mod's log.
    var panelShowsLog: Bool { didSet { if panelShowsLog != oldValue { defaults.set(panelShowsLog, forKey: "modPanel.showLog") } } }
    /// Spaces folded away in the sidebar, by id, space-separated.
    var collapsedSpaces: String {
        didSet { if collapsedSpaces != oldValue { defaults.set(collapsedSpaces, forKey: "HerdrMac Collapsed Spaces") } }
    }
    /// Other machines folded away in the sidebar, by name.
    var collapsedMachines: [String] {
        didSet { if collapsedMachines != oldValue { defaults.set(collapsedMachines, forKey: "HerdrMac Collapsed Machines") } }
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    private init() {
        showMods = defaults.bool(forKey: "showMods")
        panelMod = defaults.string(forKey: "modPanel.mod") ?? ""
        panelShowsLog = defaults.bool(forKey: "modPanel.showLog")
        collapsedSpaces = defaults.string(forKey: "HerdrMac Collapsed Spaces") ?? ""
        collapsedMachines = defaults.stringArray(forKey: "HerdrMac Collapsed Machines") ?? []
    }
}
