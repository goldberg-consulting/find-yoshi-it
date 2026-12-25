import Foundation

/// Curated catalog of native macOS System Settings panes with verified `x-apple.systempreferences:`
/// extension URLs, synonym keywords, and SF Symbol metadata for instant launcher search.
public enum SystemSettingsCatalog {
    public static let systemSettingsAppPath = "/System/Applications/System Settings.app"

    public static let builtInPanes: [ApplicationRecord] = [
        pane(
            name: "Wi-Fi",
            extensionID: "com.apple.wifi-settings-extension",
            symbol: "wifi",
            tint: "blue",
            keywords: ["wifi", "wi-fi", "wireless", "wlan", "hotspot", "ssid", "internet"]
        ),
        pane(
            name: "Sound",
            extensionID: "com.apple.Sound-Settings.extension",
            symbol: "speaker.wave.3.fill",
            tint: "pink",
            keywords: ["sound", "audio", "volume", "speaker", "speakers", "microphone", "mic", "output", "input", "alert", "headphones"]
        ),
        pane(
            name: "Bluetooth",
            extensionID: "com.apple.BluetoothSettings",
            symbol: "dot.radiowaves.left.and.right",
            tint: "blue",
            keywords: ["bluetooth", "bt", "airpods", "headphones", "pairing", "wireless devices"]
        ),
        pane(
            name: "Network",
            extensionID: "com.apple.Network-Settings.extension",
            symbol: "network",
            tint: "blue",
            keywords: ["network", "ethernet", "dns", "proxy", "ip address", "internet", "tcp", "lan"]
        ),
        pane(
            name: "VPN",
            extensionID: "com.apple.NetworkExtensionSettingsUI.NESettingsUIExtension",
            symbol: "lock.shield",
            tint: "blue",
            keywords: ["vpn", "tunnel", "wireguard", "cisco"]
        ),
        pane(
            name: "Displays",
            extensionID: "com.apple.Displays-Settings.extension",
            symbol: "display",
            tint: "blue",
            keywords: ["display", "displays", "monitor", "monitors", "screen", "resolution", "brightness", "night shift", "true tone", "refresh rate", "mirror", "arrangement"]
        ),
        pane(
            name: "Battery",
            extensionID: "com.apple.Battery-Settings.extension",
            symbol: "battery.100",
            tint: "green",
            keywords: ["battery", "power", "energy", "charging", "low power", "sleep"]
        ),
        pane(
            name: "Keyboard",
            extensionID: "com.apple.Keyboard-Settings.extension",
            symbol: "keyboard",
            tint: "gray",
            keywords: ["keyboard", "shortcuts", "hotkeys", "keybindings", "dictation", "input sources", "caps lock", "modifier keys", "text replacement"]
        ),
        pane(
            name: "Trackpad",
            extensionID: "com.apple.Trackpad-Settings.extension",
            symbol: "rectangle.and.hand.point.up.left.filled",
            tint: "gray",
            keywords: ["trackpad", "gestures", "tap to click", "natural scrolling", "scroll", "pointing"]
        ),
        pane(
            name: "Mouse",
            extensionID: "com.apple.Mouse-Settings.extension",
            symbol: "computermouse.fill",
            tint: "gray",
            keywords: ["mouse", "pointer", "cursor", "tracking speed", "secondary click"]
        ),
        pane(
            name: "Privacy & Security",
            extensionID: "com.apple.settings.PrivacySecurity.extension",
            symbol: "hand.raised.fill",
            tint: "blue",
            keywords: ["privacy", "security", "permissions", "full disk access", "screen recording", "camera", "microphone access", "location services", "filevault", "gatekeeper", "firewall"]
        ),
        pane(
            name: "Notifications",
            extensionID: "com.apple.Notifications-Settings.extension",
            symbol: "bell.badge.fill",
            tint: "red",
            keywords: ["notifications", "notification", "alerts", "banners", "badges"]
        ),
        pane(
            name: "Focus",
            extensionID: "com.apple.Focus-Settings.extension",
            symbol: "moon.fill",
            tint: "indigo",
            keywords: ["focus", "do not disturb", "dnd"]
        ),
        pane(
            name: "Screen Time",
            extensionID: "com.apple.Screen-Time-Settings.extension",
            symbol: "hourglass",
            tint: "indigo",
            keywords: ["screen time", "app limits", "downtime", "usage"]
        ),
        pane(
            name: "General",
            extensionID: "com.apple.systempreferences.GeneralSettings",
            symbol: "gear",
            tint: "gray",
            keywords: ["general"]
        ),
        pane(
            name: "About",
            extensionID: "com.apple.SystemProfiler.AboutExtension",
            symbol: "laptopcomputer",
            tint: "gray",
            keywords: ["about", "about this mac", "serial number", "specs", "chip", "memory", "macos version"]
        ),
        pane(
            name: "Software Update",
            extensionID: "com.apple.Software-Update-Settings.extension",
            symbol: "arrow.triangle.2.circlepath",
            tint: "gray",
            keywords: ["software update", "update", "updates", "upgrade", "macos update", "system update"]
        ),
        pane(
            name: "Storage",
            extensionID: "com.apple.settings.Storage",
            symbol: "internaldrive.fill",
            tint: "gray",
            keywords: ["storage", "disk space", "free space", "hard drive", "ssd"]
        ),
        pane(
            name: "AirDrop & Handoff",
            extensionID: "com.apple.AirDrop-Handoff-Settings.extension",
            symbol: "airplayaudio",
            tint: "blue",
            keywords: ["airdrop", "handoff", "continuity", "universal clipboard", "airplay"]
        ),
        pane(
            name: "Login Items & Extensions",
            extensionID: "com.apple.LoginItems-Settings.extension",
            symbol: "puzzlepiece.extension.fill",
            tint: "gray",
            keywords: ["login items", "startup", "launch at login", "extensions", "background items"]
        ),
        pane(
            name: "Language & Region",
            extensionID: "com.apple.Localization-Settings.extension",
            symbol: "globe",
            tint: "blue",
            keywords: ["language", "region", "locale", "currency", "temperature"]
        ),
        pane(
            name: "Date & Time",
            extensionID: "com.apple.Date-Time-Settings.extension",
            symbol: "clock.fill",
            tint: "blue",
            keywords: ["date", "time", "clock", "timezone", "time zone", "24 hour"]
        ),
        pane(
            name: "Sharing",
            extensionID: "com.apple.Sharing-Settings.extension",
            symbol: "person.2.wave.2.fill",
            tint: "blue",
            keywords: ["sharing", "ssh", "remote login", "screen sharing", "file sharing", "smb", "hostname", "computer name"]
        ),
        pane(
            name: "Time Machine",
            extensionID: "com.apple.Time-Machine-Settings.extension",
            symbol: "clock.arrow.circlepath",
            tint: "green",
            keywords: ["time machine", "backup", "backups", "restore"]
        ),
        pane(
            name: "Transfer or Reset",
            extensionID: "com.apple.Transfer-Reset-Settings.extension",
            symbol: "arrow.uturn.backward.circle.fill",
            tint: "gray",
            keywords: ["transfer", "reset", "erase", "migration assistant", "factory reset"]
        ),
        pane(
            name: "Startup Disk",
            extensionID: "com.apple.Startup-Disk-Settings.extension",
            symbol: "externaldrive.fill",
            tint: "gray",
            keywords: ["startup disk", "boot", "boot disk"]
        ),
        pane(
            name: "Appearance",
            extensionID: "com.apple.Appearance-Settings.extension",
            symbol: "circle.lefthalf.filled",
            tint: "indigo",
            keywords: ["appearance", "dark mode", "light mode", "theme", "accent color", "highlight color", "scroll bars"]
        ),
        pane(
            name: "Accessibility",
            extensionID: "com.apple.Accessibility-Settings.extension",
            symbol: "accessibility",
            tint: "blue",
            keywords: ["accessibility", "voiceover", "zoom", "reduce motion", "contrast", "captions", "pointer size"]
        ),
        pane(
            name: "Control Center",
            extensionID: "com.apple.ControlCenter-Settings.extension",
            symbol: "switch.2",
            tint: "gray",
            keywords: ["control center", "menu bar", "status bar"]
        ),
        pane(
            name: "Desktop & Dock",
            extensionID: "com.apple.Desktop-Settings.extension",
            symbol: "dock.rectangle",
            tint: "blue",
            keywords: ["desktop", "dock", "mission control", "hot corners", "stage manager", "widgets", "autohide"]
        ),
        pane(
            name: "Wallpaper",
            extensionID: "com.apple.Wallpaper-Settings.extension",
            symbol: "photo.fill",
            tint: "teal",
            keywords: ["wallpaper", "background", "desktop picture", "screen saver"]
        ),
        pane(
            name: "Lock Screen",
            extensionID: "com.apple.Lock-Screen-Settings.extension",
            symbol: "lock.fill",
            tint: "gray",
            keywords: ["lock screen", "screen saver", "idle", "require password"]
        ),
        pane(
            name: "Touch ID & Password",
            extensionID: "com.apple.Touch-ID-Settings.extension",
            symbol: "touchid",
            tint: "pink",
            keywords: ["touch id", "touchid", "fingerprint", "password", "apple watch unlock", "login password"]
        ),
        pane(
            name: "Users & Groups",
            extensionID: "com.apple.Users-Groups-Settings.extension",
            symbol: "person.2.fill",
            tint: "blue",
            keywords: ["users", "groups", "accounts", "admin", "guest user"]
        ),
        pane(
            name: "Internet Accounts",
            extensionID: "com.apple.Internet-Accounts-Settings.extension",
            symbol: "at",
            tint: "blue",
            keywords: ["internet accounts", "mail accounts", "google account", "exchange", "calendar accounts"]
        ),
        pane(
            name: "Apple Account",
            extensionID: "com.apple.systempreferences.AppleIDSettings",
            symbol: "person.crop.circle.fill",
            tint: "blue",
            keywords: ["apple account", "apple id", "icloud", "icloud drive", "find my", "subscriptions"]
        ),
        pane(
            name: "Family",
            extensionID: "com.apple.Family-Settings.extension",
            symbol: "figure.2.and.child.holdinghands",
            tint: "blue",
            keywords: ["family", "family sharing"]
        ),
        pane(
            name: "Siri",
            extensionID: "com.apple.Siri-Settings.extension",
            symbol: "waveform.circle.fill",
            tint: "indigo",
            keywords: ["siri", "apple intelligence", "voice assistant"]
        ),
        pane(
            name: "Spotlight",
            extensionID: "com.apple.Spotlight-Settings.extension",
            symbol: "magnifyingglass",
            tint: "gray",
            keywords: ["spotlight", "siri suggestions"]
        ),
        pane(
            name: "Printers & Scanners",
            extensionID: "com.apple.Print-Scan-Settings.extension",
            symbol: "printer.fill",
            tint: "gray",
            keywords: ["printer", "printers", "scanner", "scanners", "print"]
        ),
        pane(
            name: "Wallet & Apple Pay",
            extensionID: "com.apple.WalletSettingsExtension",
            symbol: "creditcard.fill",
            tint: "gray",
            keywords: ["wallet", "apple pay", "cards", "payment"]
        ),
        pane(
            name: "Game Center",
            extensionID: "com.apple.Game-Center-Settings.extension",
            symbol: "gamecontroller.fill",
            tint: "indigo",
            keywords: ["game center"]
        ),
        pane(
            name: "Game Controllers",
            extensionID: "com.apple.Game-Controller-Settings.extension",
            symbol: "gamecontroller",
            tint: "gray",
            keywords: ["game controllers", "controller", "gamepad", "joystick"]
        ),
        pane(
            name: "Device Management",
            extensionID: "com.apple.Profiles-Settings.extension",
            symbol: "gear.badge.checkmark",
            tint: "gray",
            keywords: ["device management", "profiles", "mdm", "configuration profiles"]
        )
    ]

    private static func pane(
        name: String,
        extensionID: String,
        symbol: String,
        tint: String,
        keywords: [String]
    ) -> ApplicationRecord {
        ApplicationRecord(
            path: "x-apple.systempreferences:\(extensionID)",
            name: name,
            bundleIdentifier: extensionID,
            kind: .systemSetting,
            subtitle: "System Settings",
            keywords: keywords,
            symbolName: symbol,
            symbolTint: tint
        )
    }
}
