import Foundation
import Network
import Darwin

/// Observa la ruta de red (Wi-Fi / datos móviles) y el estado del túnel loopback de LocalDevVPN.
@MainActor
final class NetworkTunnelMonitor: ObservableObject {
    // Ruta de red
    @Published private(set) var pathSatisfied = false
    @Published private(set) var usesWiFi = false
    @Published private(set) var usesCellular = false
    @Published private(set) var usesWired = false
    @Published private(set) var hasOtherInterface = false

    // Túnel LocalDevVPN
    @Published private(set) var tunnelInterfaceUp = false
    @Published private(set) var tunnelInterfaceName: String?
    @Published private(set) var tunnelLocalAddress: String?
    @Published private(set) var tunnelReachable = false
    @Published private(set) var lastProbeDate: Date?

    /// Banner no bloqueante de "Apaga Datos Móviles 3 segundos…".
    @Published var showCellularBanner = false

    /// Se incrementa cada vez que cambia la ruta; el motor lo usa para reintentar al instante.
    @Published private(set) var pathChangeCounter = 0

    /// Callback opcional para que el motor reaccione a cambios de ruta.
    var onPathChange: (() -> Void)?

    nonisolated static let cellularBannerText = "Apaga Datos Móviles por 3 segundos para que conecte el túnel y vuelve a encenderlos"

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "geospoof.network.path")
    private var started = false

    /// Solo datos móviles (sin Wi-Fi ni cable): escenario del conflicto de ruta IPv4 de LocalDevVPN.
    var isCellularOnly: Bool {
        usesCellular && !usesWiFi && !usesWired
    }

    var tunnelHost: String { AppSettings.tunnelHost }
    var tunnelPort: UInt16 { AppSettings.tunnelPort }

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi)
            let cellular = path.usesInterfaceType(.cellular)
            let wired = path.usesInterfaceType(.wiredEthernet)
            let other = path.usesInterfaceType(.other)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pathSatisfied = satisfied
                self.usesWiFi = wifi
                self.usesCellular = cellular
                self.usesWired = wired
                self.hasOtherInterface = other
                self.pathChangeCounter &+= 1
                self.refreshTunnelInterface()
                if !self.isCellularOnly {
                    // Con Wi-Fi el conflicto de ruta no aplica.
                    self.showCellularBanner = false
                }
                self.onPathChange?()
            }
        }
        monitor.start(queue: monitorQueue)
        refreshTunnelInterface()
    }

    func stop() {
        monitor.cancel()
        started = false
    }

    // MARK: - Interfaz utun

    /// Busca una interfaz activa (normalmente utunN) con IPv4 en la misma /24 que el host del túnel (10.7.0.x).
    func refreshTunnelInterface() {
        let result = Self.findTunnelInterface(matchingHost: tunnelHost)
        tunnelInterfaceUp = result != nil
        tunnelInterfaceName = result?.name
        tunnelLocalAddress = result?.address
    }

    nonisolated static func findTunnelInterface(matchingHost host: String) -> (name: String, address: String)? {
        var hostAddr = in_addr()
        guard inet_pton(AF_INET, host, &hostAddr) == 1 else { return nil }
        // Máscara /24 en orden de red.
        let mask = UInt32(0xFFFF_FF00).bigEndian
        let hostNet = hostAddr.s_addr & mask

        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else { return nil }
        defer { freeifaddrs(ifaddrPointer) }

        var fallback: (name: String, address: String)?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 else { continue }
            guard let sockaddrPointer = entry.pointee.ifa_addr,
                  sockaddrPointer.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let name = String(cString: entry.pointee.ifa_name)
            let address = sockaddrPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addressCopy = address
            inet_ntop(AF_INET, &addressCopy, &buffer, socklen_t(INET_ADDRSTRLEN))
            let addressString = String(cString: buffer)

            if (address.s_addr & mask) == hostNet {
                if name.hasPrefix("utun") || name.hasPrefix("tun") {
                    return (name, addressString)
                }
                fallback = fallback ?? (name, addressString)
            }
        }
        return fallback
    }

    // MARK: - Sonda TCP

    /// Intenta abrir un TCP hacia host:puerto del túnel (RPPairing). True si llega a `.ready`.
    @discardableResult
    func probeTunnel(timeout: TimeInterval = 3) async -> Bool {
        refreshTunnelInterface()
        let reachable = await Self.tcpProbe(host: tunnelHost, port: tunnelPort, timeout: timeout)
        tunnelReachable = reachable
        lastProbeDate = Date()
        return reachable
    }

    nonisolated static func tcpProbe(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = []
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let queue = DispatchQueue(label: "geospoof.network.probe")
        let gate = OneShotGate()

        return await withCheckedContinuation { continuation in
            let finish: (Bool) -> Void = { value in
                guard gate.open() else { return }
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                case .waiting:
                    // .waiting = sin ruta / conexión rechazada; seguimos hasta el timeout por si se libera.
                    break
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }

    /// Diagnóstico textual para la pantalla Troubleshooter.
    var routeDescription: String {
        guard pathSatisfied else { return "Sin conexión de red" }
        var parts: [String] = []
        if usesWiFi { parts.append("Wi-Fi") }
        if usesCellular { parts.append("Datos móviles") }
        if usesWired { parts.append("Cable") }
        if hasOtherInterface { parts.append("VPN/otra") }
        return parts.isEmpty ? "Conectado" : parts.joined(separator: " + ")
    }
}

/// Garantiza que una continuación se reanude una sola vez desde varios callbacks.
final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func open() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
