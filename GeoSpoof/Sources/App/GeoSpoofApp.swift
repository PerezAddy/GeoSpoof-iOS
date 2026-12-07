import SwiftUI

@main
struct GeoSpoofApp: App {
    @StateObject private var pairing: PairingManager
    @StateObject private var network: NetworkTunnelMonitor
    @StateObject private var engine: LocationSpooferEngine
    @StateObject private var favorites: FavoritesStore
    @StateObject private var mapViewModel: MapViewModel

    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppSettings.registerDefaults()

        let pairing = PairingManager()
        let network = NetworkTunnelMonitor()
        let engine = LocationSpooferEngine(pairing: pairing, network: network)
        let favorites = FavoritesStore()
        let mapViewModel = MapViewModel(engine: engine, favorites: favorites)

        _pairing = StateObject(wrappedValue: pairing)
        _network = StateObject(wrappedValue: network)
        _engine = StateObject(wrappedValue: engine)
        _favorites = StateObject(wrappedValue: favorites)
        _mapViewModel = StateObject(wrappedValue: mapViewModel)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(pairing)
                .environmentObject(network)
                .environmentObject(engine)
                .environmentObject(favorites)
                .environmentObject(mapViewModel)
                .onAppear {
                    network.start()
                }
                .onOpenURL { url in
                    handleIncoming(url: url)
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                network.refreshTunnelInterface()
                engine.appBecameActive()
            case .background:
                engine.appEnteredBackground()
            default:
                break
            }
        }
    }

    /// Archivos abiertos desde Archivos / AirDrop / "Abrir en GeoSpoof".
    private func handleIncoming(url: URL) {
        switch url.pathExtension.lowercased() {
        case "gpx":
            mapViewModel.importGPX(from: url)
        case "plist", "rppairing":
            do {
                try pairing.importFile(from: url)
            } catch {
                pairing.lastError = error.localizedDescription
            }
        default:
            break
        }
    }
}

/// Claves de configuración persistidas en UserDefaults (también usadas con @AppStorage).
enum AppSettings {
    static let tunnelHostKey = "tunnelHost"
    static let tunnelPortKey = "tunnelPort"
    static let healthIntervalKey = "healthCheckInterval"
    static let backgroundKeepAliveKey = "backgroundKeepAlive"

    static let defaultTunnelHost = "10.7.0.1"
    static let defaultTunnelPort = 49152
    static let defaultHealthInterval = 10.0

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            tunnelHostKey: defaultTunnelHost,
            tunnelPortKey: defaultTunnelPort,
            healthIntervalKey: defaultHealthInterval,
            backgroundKeepAliveKey: true
        ])
    }

    static var tunnelHost: String {
        let value = UserDefaults.standard.string(forKey: tunnelHostKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? defaultTunnelHost : value
    }

    static var tunnelPort: UInt16 {
        let value = UserDefaults.standard.integer(forKey: tunnelPortKey)
        guard value > 0, value <= Int(UInt16.max) else { return UInt16(defaultTunnelPort) }
        return UInt16(value)
    }

    static var healthInterval: Double {
        let value = UserDefaults.standard.double(forKey: healthIntervalKey)
        return value >= 3 ? value : defaultHealthInterval
    }

    static var backgroundKeepAlive: Bool {
        UserDefaults.standard.bool(forKey: backgroundKeepAliveKey)
    }
}
