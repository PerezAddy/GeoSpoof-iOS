import Foundation
import SwiftUI
import UIKit
import MapKit
import CoreLocation
import Combine

@MainActor
final class MapViewModel: NSObject, ObservableObject {
    enum MapStyleOption: String, CaseIterable, Identifiable {
        case standard, hybrid, satellite
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: return "Estándar"
            case .hybrid: return "Híbrido"
            case .satellite: return "Satélite"
            }
        }
        var style: MapStyle {
            switch self {
            case .standard: return .standard(elevation: .realistic, pointsOfInterest: .all)
            case .hybrid: return .hybrid(elevation: .realistic, pointsOfInterest: .all)
            case .satellite: return .imagery(elevation: .realistic)
            }
        }
    }

    // Mapa
    @Published var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)
    @Published var mapStyle: MapStyleOption = .standard
    @Published var visibleCenter: CLLocationCoordinate2D?
    @Published var visibleSpan: MKCoordinateSpan?
    @Published var useCenterPin = false

    // Selección / modo
    @Published var mode: LocationSpooferEngine.Mode = .teleport {
        didSet { if mode != oldValue { modeChanged(from: oldValue) } }
    }
    @Published var selectedCoordinate: CLLocationCoordinate2D?
    @Published var selectedName: String?

    // Búsqueda
    @Published var searchText = ""
    @Published private(set) var searchResults: [MKMapItem] = []
    @Published private(set) var isSearching = false
    @Published var searchError: String?

    // Rutas
    @Published var waypoints: [CLLocationCoordinate2D] = [] {
        didSet { routeCoordinates = []; routeDistance = 0 }
    }
    @Published private(set) var routeCoordinates: [CLLocationCoordinate2D] = []
    @Published private(set) var routeDistance: CLLocationDistance = 0
    @Published private(set) var isCalculatingRoute = false
    @Published var useRealRoads = true
    @Published var routeError: String?

    // Mensajes generales
    @Published var toast: String?

    let engine: LocationSpooferEngine
    let favorites: FavoritesStore

    private let locationManager = CLLocationManager()
    private var searchTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(engine: LocationSpooferEngine, favorites: FavoritesStore) {
        self.engine = engine
        self.favorites = favorites
        super.init()
        locationManager.requestWhenInUseAuthorization()

        // Reenvía los cambios del motor para que las vistas que solo observan el VM se refresquen.
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Coordenada efectiva

    /// Punto a usar para Teleport / inicio de joystick: pin seleccionado o centro del mapa.
    var targetCoordinate: CLLocationCoordinate2D? {
        if useCenterPin, let center = visibleCenter { return center }
        return selectedCoordinate ?? visibleCenter
    }

    /// Ruta que se recorrerá (calculada con MKDirections o en línea recta entre waypoints).
    var effectiveRoute: [CLLocationCoordinate2D] {
        routeCoordinates.count >= 2 ? routeCoordinates : waypoints
    }

    // MARK: - Interacción con el mapa

    /// Toque largo en el mapa.
    func handleMapPress(_ coordinate: CLLocationCoordinate2D) {
        switch mode {
        case .teleport, .joystick:
            selectedCoordinate = coordinate
            selectedName = nil
            useCenterPin = false
            reverseGeocode(coordinate)
        case .route:
            waypoints.append(coordinate)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func pinCenter() {
        guard let center = visibleCenter else { return }
        handleMapPress(center)
    }

    func focus(on coordinate: CLLocationCoordinate2D, spanDelta: CLLocationDegrees = 0.01) {
        withAnimation(.easeInOut(duration: 0.6)) {
            cameraPosition = .region(MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: spanDelta, longitudeDelta: spanDelta)))
        }
    }

    func focusOnSimulated() {
        if let coordinate = engine.simulatedCoordinate { focus(on: coordinate) }
    }

    func fitRoute() {
        let points = effectiveRoute
        guard points.count >= 2 else { return }
        let lats = points.map(\.latitude), lons = points.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(), let minLon = lons.min(), let maxLon = lons.max() else { return }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max(0.005, (maxLat - minLat) * 1.4),
                                    longitudeDelta: max(0.005, (maxLon - minLon) * 1.4))
        withAnimation { cameraPosition = .region(MKCoordinateRegion(center: center, span: span)) }
    }

    private func modeChanged(from old: LocationSpooferEngine.Mode) {
        if old == .joystick { engine.stopJoystick() }
        if old == .route { engine.stopRoute() }
    }

    // MARK: - Acción principal

    var primaryButtonTitle: String {
        switch mode {
        case .teleport:
            return (engine.isActive && !canTeleportToNewSelection) ? "Stop" : "Teleport"
        case .joystick:
            return engine.isJoystickActive ? "Stop" : "Iniciar joystick"
        case .route:
            return engine.isRouteRunning ? "Stop" : "Iniciar ruta"
        }
    }

    var primaryButtonIsStop: Bool {
        switch mode {
        case .teleport: return engine.isActive && !canTeleportToNewSelection
        case .joystick: return engine.isJoystickActive
        case .route: return engine.isRouteRunning
        }
    }

    func primaryAction() {
        switch mode {
        case .teleport:
            if engine.isActive && (selectedCoordinate == nil || isSelectedAlreadyApplied) {
                engine.stop()
            } else {
                teleportToTarget()
            }
        case .joystick:
            if engine.isJoystickActive {
                engine.stopJoystick()
            } else if let start = engine.simulatedCoordinate ?? targetCoordinate {
                engine.startJoystick(from: start)
            } else {
                toast = "Mantén pulsado el mapa para elegir el punto de inicio."
            }
        case .route:
            if engine.isRouteRunning {
                engine.stopRoute()
            } else {
                startRoute()
            }
        }
    }

    /// Botón Teleport secundario (cuando ya hay simulación y se eligió otro punto).
    var canTeleportToNewSelection: Bool {
        engine.isActive && selectedCoordinate != nil && !isSelectedAlreadyApplied
    }

    private var isSelectedAlreadyApplied: Bool {
        guard let selected = selectedCoordinate, let simulated = engine.simulatedCoordinate else { return false }
        return selected.isNear(simulated, meters: 2)
    }

    func teleportToTarget() {
        guard let target = targetCoordinate else {
            toast = "Mantén pulsado el mapa o busca un lugar."
            return
        }
        engine.teleport(to: target)
        favorites.recordHistory(name: selectedName, coordinate: target)
    }

    func teleport(to saved: SavedLocation) {
        selectedCoordinate = saved.coordinate
        selectedName = saved.name
        mode = .teleport
        focus(on: saved.coordinate)
        engine.teleport(to: saved.coordinate)
        favorites.recordHistory(name: saved.name, coordinate: saved.coordinate)
    }

    func stopAll() {
        engine.stop()
    }

    // MARK: - Búsqueda global (MKLocalSearch)

    func searchTextChanged() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else {
            searchResults = []
            isSearching = false
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000) // debounce
            guard !Task.isCancelled else { return }
            await self?.performSearch(query)
        }
    }

    func submitSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let coordinate = GeoMath.parseCoordinate(query) {
            selectSearchCoordinate(coordinate, name: query)
            return
        }
        searchTask?.cancel()
        searchTask = Task { [weak self] in await self?.performSearch(query) }
    }

    private func performSearch(_ query: String) async {
        if let coordinate = GeoMath.parseCoordinate(query) {
            let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
            item.name = "Coordenadas \(GeoMath.formatCoordinate(coordinate))"
            searchResults = [item]
            return
        }
        isSearching = true
        defer { isSearching = false }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.address, .pointOfInterest]
        // Sin región: búsqueda global. Si hay vista, se usa como sesgo suave.
        if let center = visibleCenter {
            request.region = MKCoordinateRegion(center: center,
                                                span: MKCoordinateSpan(latitudeDelta: 60, longitudeDelta: 60))
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard !Task.isCancelled else { return }
            searchResults = Array(response.mapItems.prefix(15))
            searchError = searchResults.isEmpty ? "Sin resultados" : nil
        } catch {
            guard !Task.isCancelled else { return }
            searchResults = []
            if let mkError = error as? MKError, mkError.code == .placemarkNotFound {
                searchError = "Sin resultados"
            } else {
                searchError = error.localizedDescription
            }
        }
    }

    func selectSearchResult(_ item: MKMapItem) {
        selectSearchCoordinate(item.placemark.coordinate, name: item.name)
    }

    private func selectSearchCoordinate(_ coordinate: CLLocationCoordinate2D, name: String?) {
        searchResults = []
        searchText = name ?? ""
        searchError = nil
        if mode == .route {
            waypoints.append(coordinate)
        } else {
            selectedCoordinate = coordinate
            selectedName = name
            useCenterPin = false
        }
        focus(on: coordinate)
    }

    func clearSearch() {
        searchTask?.cancel()
        searchText = ""
        searchResults = []
        searchError = nil
    }

    private func reverseGeocode(_ coordinate: CLLocationCoordinate2D) {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        Task { [weak self] in
            let placemarks = try? await CLGeocoder().reverseGeocodeLocation(location)
            guard let self, let placemark = placemarks?.first,
                  let selected = self.selectedCoordinate, selected.isNear(coordinate) else { return }
            self.selectedName = [placemark.name, placemark.locality]
                .compactMap { $0 }
                .removingDuplicates()
                .joined(separator: ", ")
        }
    }

    // MARK: - Rutas (MKDirections)

    func calculateRoute() async {
        guard waypoints.count >= 2 else {
            routeError = "Agrega al menos 2 puntos (toque largo en el mapa)."
            return
        }
        guard useRealRoads else {
            routeCoordinates = waypoints
            routeDistance = GeoMath.totalDistance(waypoints)
            return
        }

        isCalculatingRoute = true
        routeError = nil
        defer { isCalculatingRoute = false }

        let transport: MKDirectionsTransportType = engine.speed == .car ? .automobile : .walking
        var combined: [CLLocationCoordinate2D] = []
        var distance: CLLocationDistance = 0
        let snapshot = waypoints

        for index in 0..<(snapshot.count - 1) {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: snapshot[index]))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: snapshot[index + 1]))
            request.transportType = transport
            request.requestsAlternateRoutes = false
            do {
                let response = try await MKDirections(request: request).calculate()
                guard let route = response.routes.first else { throw MKError(.directionsNotFound) }
                var segment = route.polyline.coordinateArray
                if !combined.isEmpty, !segment.isEmpty { segment.removeFirst() }
                combined.append(contentsOf: segment)
                distance += route.distance
            } catch {
                // Tramo sin ruta: se une en línea recta para no romper el recorrido.
                routeError = "Tramo \(index + 1) sin ruta vial; se usará línea recta."
                if combined.isEmpty { combined.append(snapshot[index]) }
                combined.append(snapshot[index + 1])
                distance += GeoMath.distance(snapshot[index], snapshot[index + 1])
            }
        }
        // Evita que el didSet de waypoints borre el resultado: asignamos al final.
        routeCoordinates = combined
        routeDistance = distance
        fitRoute()
    }

    func startRoute() {
        Task {
            if routeCoordinates.count < 2 && waypoints.count >= 2 {
                await calculateRoute()
            }
            let points = effectiveRoute
            guard points.count >= 2 else {
                toast = "Agrega al menos 2 puntos a la ruta (toque largo en el mapa)."
                return
            }
            engine.startRoute(points)
        }
    }

    func undoWaypoint() {
        guard !waypoints.isEmpty else { return }
        waypoints.removeLast()
    }

    func clearRoute() {
        engine.stopRoute()
        waypoints = []
        routeError = nil
    }

    var routeETA: String? {
        let distance = routeDistance > 0 ? routeDistance : GeoMath.totalDistance(effectiveRoute)
        guard distance > 0 else { return nil }
        let seconds = distance / engine.speed.metersPerSecond
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return "\(GeoMath.formatDistance(distance)) · \(formatter.string(from: seconds) ?? "")"
    }

    // MARK: - GPX

    func importGPX(from url: URL) {
        do {
            let parsed = try GPXService.parse(url: url)
            applyImportedGPX(parsed)
        } catch {
            toast = error.localizedDescription
        }
    }

    func importGPX(data: Data) {
        do {
            applyImportedGPX(try GPXService.parse(data: data))
        } catch {
            toast = error.localizedDescription
        }
    }

    private func applyImportedGPX(_ parsed: GPXService.ParsedGPX) {
        let path = parsed.bestPath
        if path.count == 1 {
            mode = .teleport
            selectedCoordinate = path[0]
            selectedName = parsed.name
            focus(on: path[0])
        } else {
            mode = .route
            useRealRoads = false
            waypoints = path
            routeCoordinates = path
            routeDistance = GeoMath.totalDistance(path)
            fitRoute()
        }
        toast = "GPX importado: \(path.count) puntos\(parsed.name.map { " (\($0))" } ?? "")"
    }

    func exportGPXDocument() -> GPXDocument? {
        let points = effectiveRoute
        guard !points.isEmpty else {
            toast = "No hay ruta para exportar."
            return nil
        }
        let data = GPXService.export(points: points,
                                     name: "GeoSpoof \(Date().formatted(date: .abbreviated, time: .shortened))",
                                     metersPerSecond: engine.speed.metersPerSecond)
        return GPXDocument(data: data)
    }
}

extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
