import Foundation
import Observation

@Observable
@MainActor
final class AppSettings {
    private enum Keys {
        static let port = "blur.settings.port"
        static let autoLaunch = "blur.settings.autoLaunch"
        static let enableCrossOriginIsolation = "blur.settings.enableCrossOriginIsolation"
        static let allowLANAccess = "blur.settings.allowLANAccess"
        static let ignoreSafeArea = "blur.settings.ignoreSafeArea"
    }

    static let defaultPort: UInt16 = 8000

    private let defaults: UserDefaults

    var port: UInt16 {
        didSet {
            defaults.set(Int(port), forKey: Keys.port)
        }
    }

    var autoLaunchGame: Bool {
        didSet {
            defaults.set(autoLaunchGame, forKey: Keys.autoLaunch)
        }
    }

    var enableCrossOriginIsolation: Bool {
        didSet {
            defaults.set(enableCrossOriginIsolation, forKey: Keys.enableCrossOriginIsolation)
        }
    }

    var allowLANAccess: Bool {
        didSet {
            defaults.set(allowLANAccess, forKey: Keys.allowLANAccess)
        }
    }

    var ignoreSafeArea: Bool {
        didSet {
            defaults.set(ignoreSafeArea, forKey: Keys.ignoreSafeArea)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedPort = defaults.integer(forKey: Keys.port)
        if storedPort >= 1024 && storedPort <= 65535 {
            self.port = UInt16(storedPort)
        } else {
            self.port = Self.defaultPort
        }

        self.autoLaunchGame = defaults.bool(forKey: Keys.autoLaunch)
        self.enableCrossOriginIsolation = defaults.bool(forKey: Keys.enableCrossOriginIsolation)
        self.allowLANAccess = defaults.bool(forKey: Keys.allowLANAccess)

        if defaults.object(forKey: Keys.ignoreSafeArea) != nil {
            self.ignoreSafeArea = defaults.bool(forKey: Keys.ignoreSafeArea)
        } else {
            self.ignoreSafeArea = true
        }
    }
}
