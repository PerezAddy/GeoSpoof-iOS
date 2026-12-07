import Foundation
import CoreLocation
import Combine
#if canImport(IDevice)
import IDevice
#endif

// MARK: - Errores

struct IDeviceError: LocalizedError, Equatable {
    let code: Int32
    let message: String

    var errorDescription: String? { "idevice [\(code)]: \(message)" }

    static let libraryMissing = IDeviceError(code: -1, message: "libidevice_ffi no está enlazada en esta compilación.")
    static let notConnected = IDeviceError(code: -2, message: "No hay sesión RSD activa.")
    static let invalidAddress = IDeviceError(code: -3, message: "Dirección IPv4 del túnel inválida.")
}

enum EngineError: LocalizedError {
    case noPairing
    case tunnelUnavailable(cellularOnly: Bool)

    var errorDescription: String? {
        switch self {
        case .noPairing:
            return "Importa primero tu archivo RPPairing (Ajustes → Emparejamiento)."
        case .tunnelUnavailable(let cellularOnly):
            return cellularOnly
                ? NetworkTunnelMonitor.cellularBannerText
                : "No se alcanza el túnel de LocalDevVPN. Abre LocalDevVPN y pulsa Conectar."
        }
    }
}

// MARK: - Helpers FFI

#if canImport(IDevice)
enum IDeviceFFI {
    static func message(from error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        if let cMessage = error.pointee.message {
            return String(cString: cMessage)
        }
        return "Error desconocido"
    }

    /// Convierte el puntero de error de idevice en `throw` y lo libera.
    static func check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
        guard let error else { return }
        let code = error.pointee.code
        let text = message(from: error)
        idevice_error_free(error)
        throw IDeviceError(code: code, message: text)
    }
}
#endif

// MARK: - Sesión RSD / DVT (hilo dedicado)

/// Envuelve los handles C de idevice. Todas las llamadas se serializan en una cola propia
/// porque las funciones FFI son bloqueantes (runtime tokio interno de idevice).
final class IDeviceSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "geospoof.idevice.ffi", qos: .userInitiated)

    #if canImport(IDevice)
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var locationSimulation: OpaquePointer?
    #endif

    private var connected = false

    deinit {
        #if canImport(IDevice)
        let loc = locationSimulation, server = remoteServer, hs = handshake, ad = adapter
        if loc != nil || server != nil || hs != nil || ad != nil {
            location_simulation_free(loc)
            remote_server_free(server)
            rsd_handshake_free(hs)
            adapter_free(ad)
        }
        #endif
    }

    private func run<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func isConnected() async -> Bool {
        (try? await run { self.connected }) ?? false
    }

    /// RPPairing → túnel (tunnel_create_rppairing) → RSD → RemoteServer DVT → LocationSimulation.
    func connect(pairingPath: String, host: String, port: UInt16) async throws {
        try await run { try self.connectBlocking(pairingPath: pairingPath, host: host, port: port) }
    }

    func setLocation(_ coordinate: CLLocationCoordinate2D) async throws {
        let latitude = coordinate.latitude
        let longitude = coordinate.longitude
        try await run {
            #if canImport(IDevice)
            guard self.connected, let handle = self.locationSimulation else { throw IDeviceError.notConnected }
            do {
                try IDeviceFFI.check(location_simulation_set(handle, latitude, longitude))
            } catch {
                // Cualquier error de transporte invalida la sesión: el self-healing reconectará.
                self.closeBlocking()
                throw error
            }
            #else
            throw IDeviceError.libraryMissing
            #endif
        }
    }

    func clearLocation() async throws {
        try await run {
            #if canImport(IDevice)
            guard self.connected, let handle = self.locationSimulation else { throw IDeviceError.notConnected }
            do {
                try IDeviceFFI.check(location_simulation_clear(handle))
            } catch {
                self.closeBlocking()
                throw error
            }
            #else
            throw IDeviceError.libraryMissing
            #endif
        }
    }

    func close() async {
        _ = try? await run { self.closeBlocking() }
    }

    // MARK: Bloqueantes (solo en `queue`)

    private func connectBlocking(pairingPath: String, host: String, port: UInt16) throws {
        #if canImport(IDevice)
        closeBlocking()

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw IDeviceError.invalidAddress }

        // 1. Archivo RPPairing
        var pairing: OpaquePointer?
        try IDeviceFFI.check(rp_pairing_file_read(pairingPath, &pairing))
        defer { rp_pairing_file_free(pairing) }

        // 2. Túnel RPPairing (pair-verify; si falla hace pair-setup y actualiza el archivo en memoria)
        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let tunnelError = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                tunnel_create_rppairing(
                    sockaddrPointer,
                    numericCast(MemoryLayout<sockaddr_in>.size),
                    "GeoSpoof",
                    pairing,
                    nil,   // pin_callback: en iPhone no se necesita PIN
                    nil,   // pin_context
                    &newAdapter,
                    &newHandshake
                )
            }
        }
        try IDeviceFFI.check(tunnelError)

        // Persistir posibles cambios del pair-setup (recomendado por idevice).
        if let error = rp_pairing_file_write(pairing, pairingPath) {
            idevice_error_free(error)
        }

        // 3. RemoteServer (DVT / instruments) sobre RSD
        var newServer: OpaquePointer?
        do {
            try IDeviceFFI.check(remote_server_connect_rsd(newAdapter, newHandshake, &newServer))
        } catch {
            rsd_handshake_free(newHandshake)
            adapter_free(newAdapter)
            throw error
        }

        // 4. Cliente com.apple.instruments.server.services.LocationSimulation
        var newLocation: OpaquePointer?
        do {
            try IDeviceFFI.check(location_simulation_new(newServer, &newLocation))
        } catch {
            remote_server_free(newServer)
            rsd_handshake_free(newHandshake)
            adapter_free(newAdapter)
            throw error
        }

        adapter = newAdapter
        handshake = newHandshake
        remoteServer = newServer
        locationSimulation = newLocation
        connected = true
        #else
        throw IDeviceError.libraryMissing
        #endif
    }

    private func closeBlocking() {
        #if canImport(IDevice)
        // Orden inverso de creación: el cliente de ubicación toma prestado el RemoteServer.
        if let handle = locationSimulation { location_simulation_free(handle) }
        if let handle = remoteServer { remote_server_free(handle) }
        if let handle = handshake { rsd_handshake_free(handle) }
        if let handle = adapter { adapter_free(handle) }
        locationSimulation = nil
        remoteServer = nil
        handshake = nil
        adapter = nil
        #endif
        connected = false
    }
}

// MARK: - Motor principal

@MainActor
final class LocationSpooferEngine: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case simulating
        case reconnecting(attempt: Int)
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "Inactivo"
            case .connecting: return "Conectando…"
            case .simulating: return "Simulando"
            case .reconnecting(let attempt): return "Reconectando (intento \(attempt))…"
            case .failed: return "Error"
            }
        }
    }

    enum Mode: String, CaseIterable, Identifiable {
        case teleport, joystick, route
        var id: String { rawValue }
        var title: String {
            switch self {
            case .teleport: return "Teleport"
            case .joystick: return "Joystick"
            case .route: return "Ruta"
            }
        }
        var icon: String {
            switch self {
            case .teleport: return "mappin.and.ellipse"
            case .joystick: return "gamecontroller"
            case .route: return "point.topleft.down.to.point.bottomright.curvepath"
            }
        }
    }

    enum MovementSpeed: String, CaseIterable, Identifiable {
        case walk, run, bike, car
        var id: String { rawValue }
        var kilometersPerHour: Double {
            switch self {
            case .walk: return 5
            case .run: return 12
            case .bike: return 25
            case .car: return 60
            }
        }
        var metersPerSecond: Double { kilometersPerHour / 3.6 }
        var title: String {
            switch self {
            case .walk: return "Caminar"
            case .run: return "Correr"
            case .bike: return "Bici"
            case .car: return "Auto"
            }
        }
        var icon: String {
            switch self {
            case .walk: return "figure.walk"
            case .run: return "figure.run"
            case .bike: return "bicycle"
            case .car: return "car.fill"
            }
        }
    }

    // Estado publicado
    @Published private(set) var state: State = .idle
    @Published private(set) var simulatedCoordinate: CLLocationCoordinate2D?
    @Published private(set) var rsdConnected = false
    @Published private(set) var lastError: String?
    @Published private(set) var isJoystickActive = false
    @Published private(set) var isRouteRunning = false
    @Published private(set) var routeProgress: Double = 0
    @Published private(set) var routeTotalDistance: Double = 0
    @Published private(set) var lastHealthCheck: Date?
    @Published var speed: MovementSpeed = .walk
    @Published var loopRoute = false

    /// Hay una simulación activa o en proceso de (re)conexión.
    var isActive: Bool {
        switch state {
        case .simulating, .connecting, .reconnecting: return true
        default: return false
        }
    }

    // Dependencias
    private let session = IDeviceSession()
    private let pairing: PairingManager
    private let network: NetworkTunnelMonitor
    private let keepAlive = BackgroundKeepAlive()

    // Coordenada que el usuario quiere tener aplicada (fuente de verdad para self-healing).
    private var desiredCoordinate: CLLocationCoordinate2D?

    // Tareas
    private var healthTask: Task<Void, Never>?
    private var movementTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectToken: UUID?
    private var sendInFlight = false

    // Joystick
    private var joystickBearing: Double = 0
    private var joystickMagnitude: Double = 0

    // Ruta
    private var routePoints: [CLLocationCoordinate2D] = []
    private var routeCumulative: [Double] = []
    private var routeTravelled: Double = 0

    private static let tickInterval: Double = 1.0
    private static let maxReconnectAttempts = 120

    init(pairing: PairingManager, network: NetworkTunnelMonitor) {
        self.pairing = pairing
        self.network = network
    }

    // MARK: - API pública

    /// Fija una coordenada (modo Teleport).
    func teleport(to coordinate: CLLocationCoordinate2D) {
        stopMovement()
        Task { await apply(coordinate, startHealth: true) }
    }

    /// Detiene todo y restaura el GPS real.
    func stop() {
        stopMovement()
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectToken = nil
        healthTask?.cancel()
        healthTask = nil
        desiredCoordinate = nil
        network.showCellularBanner = false
        keepAlive.stop()

        Task {
            do {
                try await ensureConnected()
                try await session.clearLocation()
                lastError = nil
            } catch {
                lastError = "No se pudo limpiar la ubicación: \(error.localizedDescription)"
            }
            await session.close()
            rsdConnected = false
            simulatedCoordinate = nil
            state = .idle
        }
    }

    // MARK: Joystick

    func startJoystick(from start: CLLocationCoordinate2D) {
        stopMovement()
        joystickBearing = 0
        joystickMagnitude = 0
        isJoystickActive = true
        if simulatedCoordinate == nil || desiredCoordinate == nil {
            desiredCoordinate = start
        }
        let origin = desiredCoordinate ?? start
        Task { await apply(origin, startHealth: true) }
        startKeepAliveIfNeeded()

        movementTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.tickInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                await self.joystickTick()
            }
        }
    }

    /// bearing en grados (0 = norte, sentido horario); magnitude 0…1.
    func updateJoystick(bearing: Double, magnitude: Double) {
        joystickBearing = bearing
        joystickMagnitude = max(0, min(1, magnitude))
    }

    func stopJoystick() {
        guard isJoystickActive else { return }
        stopMovement()
    }

    private func joystickTick() async {
        guard isJoystickActive, joystickMagnitude > 0.05,
              let current = desiredCoordinate ?? simulatedCoordinate else { return }
        let distance = speed.metersPerSecond * Self.tickInterval * joystickMagnitude
        let next = GeoMath.destination(from: current, bearingDegrees: joystickBearing, distanceMeters: distance)
        await push(next)
    }

    // MARK: Rutas

    /// Recorre la polilínea respetando la velocidad elegida (1 actualización por segundo).
    func startRoute(_ coordinates: [CLLocationCoordinate2D]) {
        let points = coordinates.filter(CLLocationCoordinate2DIsValid)
        guard points.count >= 2 else {
            lastError = "La ruta necesita al menos 2 puntos."
            return
        }
        stopMovement()
        routePoints = points
        routeCumulative = GeoMath.cumulativeDistances(points)
        routeTotalDistance = routeCumulative.last ?? 0
        routeTravelled = 0
        routeProgress = 0
        isRouteRunning = true
        startKeepAliveIfNeeded()

        Task { await apply(points[0], startHealth: true) }

        movementTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.tickInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let keepGoing = await self.routeTick()
                if !keepGoing { return }
            }
        }
    }

    func stopRoute() {
        guard isRouteRunning else { return }
        stopMovement()
    }

    /// Devuelve false cuando la ruta terminó (sin bucle).
    private func routeTick() async -> Bool {
        guard isRouteRunning, routeTotalDistance > 0 else { return false }
        // Si estamos reconectando no avanzamos: así no se "teletransporta" al volver.
        guard reconnectTask == nil else { return true }

        routeTravelled += speed.metersPerSecond * Self.tickInterval
        if routeTravelled >= routeTotalDistance {
            if loopRoute {
                routeTravelled = routeTravelled.truncatingRemainder(dividingBy: routeTotalDistance)
            } else {
                routeTravelled = routeTotalDistance
            }
        }
        routeProgress = routeTravelled / routeTotalDistance
        let position = GeoMath.coordinate(alongDistance: routeTravelled, points: routePoints, cumulative: routeCumulative)
        await push(position)

        if !loopRoute && routeTravelled >= routeTotalDistance {
            isRouteRunning = false
            movementTask = nil
            keepAlive.stop()
            return false
        }
        return true
    }

    // MARK: Ciclo de vida de la app

    func appBecameActive() {
        // Al volver al primer plano reaplicamos de inmediato.
        guard let coordinate = desiredCoordinate, reconnectTask == nil else { return }
        Task { await push(coordinate) }
    }

    func appEnteredBackground() {
        if !(isJoystickActive || isRouteRunning) {
            keepAlive.stop()
        }
    }

    // MARK: - Diagnóstico

    struct Diagnostics {
        var pairingLoaded: Bool
        var pairingDetail: String
        var tunnelOK: Bool
        var tunnelDetail: String
        var rsdOK: Bool
        var rsdDetail: String
        var date = Date()
    }

    func runDiagnostics() async -> Diagnostics {
        let pairingOK = pairing.validateStoredFile()
        let pairingDetail: String = {
            if let summary = pairing.summary {
                let source = summary.validatedByLibrary ? "validado por idevice" : "validación básica"
                return "\(summary.fileSize) bytes · \(source)"
            }
            return pairing.lastError ?? "No hay archivo en Documents/Pairing/"
        }()

        network.refreshTunnelInterface()
        let reachable = await network.probeTunnel()
        var tunnelDetail = "\(network.tunnelHost):\(network.tunnelPort) · \(network.routeDescription)"
        if let name = network.tunnelInterfaceName, let address = network.tunnelLocalAddress {
            tunnelDetail += " · \(name) \(address)"
        } else {
            tunnelDetail += " · sin interfaz utun 10.7.0.x"
        }
        if !reachable && network.isCellularOnly {
            tunnelDetail += "\n" + NetworkTunnelMonitor.cellularBannerText
        }

        var rsdOK = false
        var rsdDetail = "No probado"
        if await session.isConnected() {
            rsdOK = true
            rsdDetail = "Sesión activa con LocationSimulation"
        } else if pairingOK && reachable {
            do {
                try await session.connect(pairingPath: pairing.pairingFilePath,
                                          host: AppSettings.tunnelHost,
                                          port: AppSettings.tunnelPort)
                rsdOK = true
                rsdDetail = "Conexión RSD + DVT correcta"
                pairing.reload()
                if !isActive { await session.close() }
            } catch {
                rsdDetail = error.localizedDescription
            }
        } else {
            rsdDetail = pairingOK ? "Túnel no disponible" : "Falta RPPairing"
        }
        rsdConnected = await session.isConnected()

        return Diagnostics(pairingLoaded: pairingOK, pairingDetail: pairingDetail,
                           tunnelOK: reachable, tunnelDetail: tunnelDetail,
                           rsdOK: rsdOK, rsdDetail: rsdDetail)
    }

    // MARK: - Núcleo de conexión

    private func ensureConnected() async throws {
        if await session.isConnected() {
            rsdConnected = true
            return
        }
        rsdConnected = false
        guard pairing.validateStoredFile() else { throw EngineError.noPairing }

        let reachable = await network.probeTunnel()
        guard reachable else {
            if network.isCellularOnly { network.showCellularBanner = true }
            throw EngineError.tunnelUnavailable(cellularOnly: network.isCellularOnly)
        }

        do {
            try await session.connect(pairingPath: pairing.pairingFilePath,
                                      host: AppSettings.tunnelHost,
                                      port: AppSettings.tunnelPort)
        } catch {
            if network.isCellularOnly { network.showCellularBanner = true }
            throw error
        }
        rsdConnected = true
        network.showCellularBanner = false
        pairing.reload()
    }

    /// Primer envío de una coordenada (teleport / inicio de joystick o ruta).
    private func apply(_ coordinate: CLLocationCoordinate2D, startHealth: Bool) async {
        desiredCoordinate = coordinate
        if case .simulating = state {} else { state = .connecting }
        do {
            try await ensureConnected()
            try await session.setLocation(coordinate)
            simulatedCoordinate = coordinate
            state = .simulating
            lastError = nil
            if startHealth { startHealthMonitor() }
        } catch EngineError.noPairing {
            failPermanently(EngineError.noPairing)
        } catch {
            lastError = error.localizedDescription
            scheduleReconnect()
        }
    }

    /// Envío periódico durante joystick / ruta. Si falla, entra en self-healing.
    private func push(_ coordinate: CLLocationCoordinate2D) async {
        desiredCoordinate = coordinate
        guard reconnectTask == nil, !sendInFlight else { return }
        sendInFlight = true
        defer { sendInFlight = false }
        do {
            try await session.setLocation(coordinate)
            simulatedCoordinate = coordinate
            if state != .simulating { state = .simulating }
        } catch {
            lastError = error.localizedDescription
            scheduleReconnect()
        }
    }

    // MARK: - Self-healing

    private func startHealthMonitor() {
        guard healthTask == nil else { return }
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = AppSettings.healthInterval
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                await self.healthCheck()
            }
        }
    }

    /// Verifica la sesión RSD reaplicando la última coordenada (detecta microcortes del túnel).
    private func healthCheck() async {
        lastHealthCheck = Date()
        guard let coordinate = desiredCoordinate, reconnectTask == nil, !sendInFlight else { return }
        // Durante joystick/ruta cada tick ya verifica la sesión.
        if isRouteRunning || (isJoystickActive && joystickMagnitude > 0.05) { return }

        sendInFlight = true
        defer { sendInFlight = false }
        do {
            try await session.setLocation(coordinate)
            simulatedCoordinate = coordinate
            rsdConnected = true
        } catch {
            lastError = "Microcorte detectado: \(error.localizedDescription)"
            rsdConnected = false
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil, desiredCoordinate != nil else {
            if desiredCoordinate == nil { state = .failed(lastError ?? "Error desconocido") }
            return
        }
        // Sin RPPairing no tiene sentido reintentar.
        guard pairing.isLoaded else {
            failPermanently(EngineError.noPairing)
            return
        }
        let token = UUID()
        reconnectToken = token
        reconnectTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self = self else { return }
                guard let target = self.desiredCoordinate else { break }
                attempt += 1
                if attempt > Self.maxReconnectAttempts {
                    self.state = .failed(self.lastError ?? "No se pudo reconectar")
                    break
                }
                self.state = .reconnecting(attempt: attempt)
                await self.session.close()
                self.rsdConnected = false

                do {
                    try await self.ensureConnected()
                    try await self.session.setLocation(target)
                    self.simulatedCoordinate = target
                    self.state = .simulating
                    self.lastError = nil
                    self.network.showCellularBanner = false
                    self.startHealthMonitor()
                    break
                } catch EngineError.noPairing {
                    self.failPermanently(EngineError.noPairing)
                    break
                } catch {
                    self.lastError = error.localizedDescription
                    if self.network.isCellularOnly {
                        self.network.showCellularBanner = true
                    }
                }

                // Backoff 1s, 2s, 3s… máx 5s; se interrumpe en cuanto cambia la ruta de red.
                let delay = min(5.0, Double(attempt))
                await self.waitForPathChange(orTimeout: delay)
            }
            // Solo limpia si nadie creó otra tarea de reconexión mientras tanto.
            if let self, self.reconnectToken == token {
                self.reconnectTask = nil
                self.reconnectToken = nil
            }
        }
    }

    private func failPermanently(_ error: Error) {
        lastError = error.localizedDescription
        state = .failed(error.localizedDescription)
        desiredCoordinate = nil
        stopMovement()
        healthTask?.cancel()
        healthTask = nil
    }

    /// Espera hasta `timeout` o hasta que NWPathMonitor reporte un cambio (p. ej. datos móviles OFF/ON).
    private func waitForPathChange(orTimeout timeout: Double) async {
        let startCounter = network.pathChangeCounter
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if network.pathChangeCounter != startCounter {
                // Dejamos 0,5 s para que LocalDevVPN reinstale su ruta.
                try? await Task.sleep(nanoseconds: 500_000_000)
                return
            }
        }
    }

    // MARK: - Utilidades

    private func stopMovement() {
        movementTask?.cancel()
        movementTask = nil
        isJoystickActive = false
        isRouteRunning = false
        joystickMagnitude = 0
        if !isActive { keepAlive.stop() }
    }

    private func startKeepAliveIfNeeded() {
        if AppSettings.backgroundKeepAlive {
            keepAlive.start()
        }
    }
}

// MARK: - Mantener la app viva en segundo plano

/// Actualizaciones de ubicación de baja precisión con `allowsBackgroundLocationUpdates`
/// para que iOS no suspenda la app mientras recorre rutas o usa el joystick.
@MainActor
final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var running = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        guard !running else { return }
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        guard manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways else {
            return
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        running = true
    }

    func stop() {
        guard running else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        running = false
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
