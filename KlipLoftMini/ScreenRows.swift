import AppKit

/// Panel Size (rows) remembered per screen and resolution (Settings → Clips), as KlipLoft
/// remembers Card Size and Font Size.
///
/// Everything keeps reading the live `Prefs.rowCount`; this keeps a copy for each screen and swaps
/// it in when the panel opens on a different one. A new screen starts with the rows in effect, so
/// nothing jumps.
enum ScreenRows {
    private static let nameKey = "name", widthKey = "width", heightKey = "height", rowsKey = "rows"

    /// The screen whose rows are in `Prefs.recentCount` right now.
    static var activeID: String? {
        get { UserDefaults.standard.string(forKey: Prefs.screenRowsActive) }
        set { UserDefaults.standard.set(newValue, forKey: Prefs.screenRowsActive) }
    }

    /// One screen at one resolution, keyed as KlipLoft keys it: the display's vendor, model and
    /// serial number (so two monitors with the same resolution stay apart) plus its size in points.
    static func id(of screen: NSScreen) -> String {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        let display = "\(CGDisplayVendorNumber(number))-\(CGDisplayModelNumber(number))-\(CGDisplaySerialNumber(number))"
        return "\(display) \(Int(screen.frame.width))x\(Int(screen.frame.height))"
    }

    /// "Built-in Retina Display, 1512 × 982", for Settings.
    static func title(of screen: NSScreen) -> String {
        "\(screen.localizedName), \(Int(screen.frame.width)) × \(Int(screen.frame.height))"
    }

    /// The panel or Settings is opening on this screen: saves the live rows to the screen they
    /// belong to, then loads this screen's (a screen not seen before keeps the rows in effect).
    static func activate(_ screen: NSScreen) {
        let id = id(of: screen)
        guard id != activeID else { return }
        let defaults = UserDefaults.standard
        var all = saved
        if let current = activeID, all[current] != nil {
            all[current]?[rowsKey] = Prefs.rowCount
        }
        if let rows = all[id]?[rowsKey] as? Int, Prefs.rowChoices.contains(rows) {
            // Only on change, so Settings and the panel don't redraw for nothing.
            if rows != Prefs.rowCount { defaults.set(rows, forKey: Prefs.recentCount) }
        } else {
            all[id] = [
                nameKey: screen.localizedName,
                widthKey: Int(screen.frame.width),
                heightKey: Int(screen.frame.height),
                rowsKey: Prefs.rowCount,
            ]
        }
        saved = all
        activeID = id
    }

    /// Screen ID → name, size in points and its rows.
    private static var saved: [String: [String: Any]] {
        get { UserDefaults.standard.dictionary(forKey: Prefs.screenRows) as? [String: [String: Any]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Prefs.screenRows) }
    }
}
