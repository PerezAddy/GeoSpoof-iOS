import SwiftUI
import MapKit
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var vm: MapViewModel
    @EnvironmentObject private var engine: LocationSpooferEngine
    @EnvironmentObject private var network: NetworkTunnelMonitor
    @EnvironmentObject private var pairing: PairingManager
    @EnvironmentObject private var favorites: FavoritesStore

    @State private var showSettings = false
    @State private var showFavorites = false
    @State private var showGPXImporter = false
    @State private var showGPXExporter = false
    @State private var gpxDocument: GPXDocument?
    @State private var showAddFavorite = false
    @State private var favoriteName = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            mapLayer
                .ignoresSafeArea()

            if vm.useCenterPin {
                CenterCrosshair()
                    .allowsHitTesting(false)
            }

            VStack(spacing: 8) {
                searchBar
                if !vm.searchResults.isEmpty || vm.isSearching || vm.searchError != nil {
                    searchResultsList
                }
                if network.showCellularBanner {
                    CellularBanner { network.showCellularBanner = false }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if !pairing.isLoaded {
                    InfoBanner(icon: "key.slash", color: .orange,
                               text: "Falta el archivo RPPairing. Impórtalo en Ajustes.") {
                        showSettings = true
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .animation(.easeInOut(duration: 0.25), value: network.showCellularBanner)

            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    if vm.mode == .joystick && engine.isJoystickActive {
                        JoystickOverlay()
                            .transition(.scale.combined(with: .opacity))
                    }
                    Spacer()
                    mapSideButtons
                }
                .padding(.horizontal, 12)
                controlPanel
            }
            .animation(.spring(response: 0.3), value: engine.isJoystickActive)

            if let toast = vm.toast {
                ToastView(text: toast)
                    .padding(.top, 120)
                    .onTapGesture { vm.toast = nil }
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if vm.toast == toast { vm.toast = nil }
                    }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsTroubleshooterView()
                .environmentObject(pairing)
                .environmentObject(network)
                .environmentObject(engine)
        }
        .sheet(isPresented: $showFavorites) {
            FavoritesView { saved in
                showFavorites = false
                vm.teleport(to: saved)
            }
            .environmentObject(favorites)
            .presentationDetents([.medium, .large])
        }
        .fileImporter(isPresented: $showGPXImporter,
                      allowedContentTypes: [.gpx, .xml],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { vm.importGPX(from: url) }
            case .failure(let error):
                vm.toast = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $showGPXExporter,
                      document: gpxDocument,
                      contentType: .gpx,
                      defaultFilename: "GeoSpoof-ruta") { result in
            if case .failure(let error) = result { vm.toast = error.localizedDescription }
            else { vm.toast = "GPX exportado" }
        }
        .alert("Guardar favorito", isPresented: $showAddFavorite) {
            TextField("Nombre", text: $favoriteName)
            Button("Guardar") {
                if let coordinate = vm.selectedCoordinate ?? engine.simulatedCoordinate {
                    favorites.addFavorite(name: favoriteName, coordinate: coordinate)
                    vm.toast = "Guardado en favoritos"
                }
            }
            Button("Cancelar", role: .cancel) {}
        }
        .onChange(of: engine.lastError) { _, newValue in
            if let newValue, !newValue.isEmpty, engine.state != .simulating {
                vm.toast = newValue
            }
        }
    }

    // MARK: - Mapa

    private var mapLayer: some View {
        MapReader { proxy in
            Map(position: $vm.cameraPosition) {
                UserAnnotation()

                if let selected = vm.selectedCoordinate, vm.mode != .route {
                    Marker(vm.selectedName ?? "Destino", systemImage: "mappin", coordinate: selected)
                        .tint(.red)
                }

                if let simulated = engine.simulatedCoordinate {
                    Annotation("GPS simulado", coordinate: simulated, anchor: .center) {
                        SimulatedDot(isLive: engine.state == .simulating)
                    }
                }

                if vm.mode == .route {
                    ForEach(Array(vm.waypoints.enumerated()), id: \.offset) { index, waypoint in
                        Marker("\(index + 1)", systemImage: index == 0 ? "flag.fill" : "circle.fill",
                               coordinate: waypoint)
                            .tint(index == 0 ? .green : .orange)
                    }
                    if vm.effectiveRoute.count >= 2 {
                        MapPolyline(coordinates: vm.effectiveRoute)
                            .stroke(.blue.opacity(0.8),
                                    style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            .mapStyle(vm.mapStyle.style)
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                vm.visibleCenter = context.region.center
                vm.visibleSpan = context.region.span
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                    .onEnded { value in
                        if case .second(true, let drag?) = value,
                           let coordinate = proxy.convert(drag.location, from: .local) {
                            vm.handleMapPress(coordinate)
                        }
                    }
            )
        }
    }

    private var mapSideButtons: some View {
        VStack(spacing: 10) {
            Menu {
                Picker("Vista", selection: $vm.mapStyle) {
                    ForEach(MapViewModel.MapStyleOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
            } label: {
                CircleIcon(systemName: "map")
            }
            Button { vm.useCenterPin.toggle() } label: {
                CircleIcon(systemName: vm.useCenterPin ? "scope" : "plus.viewfinder",
                           active: vm.useCenterPin)
            }
            Button { vm.focusOnSimulated() } label: {
                CircleIcon(systemName: "location.fill")
            }
            .disabled(engine.simulatedCoordinate == nil)
            Button { showFavorites = true } label: {
                CircleIcon(systemName: "star.fill")
            }
            Button { showSettings = true } label: {
                CircleIcon(systemName: "gearshape.fill",
                           badgeColor: statusColor)
            }
        }
        .padding(.bottom, 8)
    }

    // MARK: - Búsqueda

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Buscar lugar o \"lat, lon\"", text: $vm.searchText)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { vm.submitSearch() }
                .onChange(of: vm.searchText) { _, _ in vm.searchTextChanged() }
            if vm.isSearching {
                ProgressView().controlSize(.small)
            }
            if !vm.searchText.isEmpty {
                Button {
                    vm.clearSearch()
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
    }

    private var searchResultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = vm.searchError, vm.searchResults.isEmpty, !vm.isSearching {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(12)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(vm.searchResults, id: \.self) { item in
                        Button {
                            vm.selectSearchResult(item)
                            searchFocused = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name ?? "Sin nombre").font(.subheadline.weight(.semibold))
                                Text(subtitle(for: item))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 12)
                    }
                }
            }
            .frame(maxHeight: 260)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func subtitle(for item: MKMapItem) -> String {
        let placemark = item.placemark
        let parts = [placemark.thoroughfare, placemark.locality, placemark.administrativeArea, placemark.country]
            .compactMap { $0 }
        return parts.isEmpty ? GeoMath.formatCoordinate(placemark.coordinate) : parts.joined(separator: ", ")
    }

    // MARK: - Panel inferior

    private var statusColor: Color {
        switch engine.state {
        case .simulating: return .green
        case .connecting, .reconnecting: return .yellow
        case .failed: return .red
        case .idle: return pairing.isLoaded ? .gray : .orange
        }
    }

    private var controlPanel: some View {
        VStack(spacing: 12) {
            Picker("Modo", selection: $vm.mode) {
                ForEach(LocationSpooferEngine.Mode.allCases) { mode in
                    Label(mode.title, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            statusRow

            switch vm.mode {
            case .teleport:
                teleportControls
            case .joystick:
                joystickControls
            case .route:
                routeControls
            }

            HStack(spacing: 10) {
                Button(action: vm.primaryAction) {
                    Label(vm.primaryButtonTitle,
                          systemImage: vm.primaryButtonIsStop ? "stop.fill" : "location.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.primaryButtonIsStop ? .red : .accentColor)

                if vm.mode == .teleport && vm.canTeleportToNewSelection {
                    Button(action: vm.stopAll) {
                        Image(systemName: "stop.fill")
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .accessibilityLabel("Detener simulación")
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, y: -2)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 10, height: 10)
            Text(engine.state.label).font(.subheadline.weight(.semibold))
            Spacer()
            if let simulated = engine.simulatedCoordinate {
                Text(GeoMath.formatCoordinate(simulated))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var teleportControls: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.selectedName ?? (vm.useCenterPin ? "Centro del mapa" : "Destino"))
                    .font(.subheadline).lineLimit(1)
                Text(vm.targetCoordinate.map(GeoMath.formatCoordinate) ?? "Toque largo en el mapa para fijar")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                favoriteName = vm.selectedName ?? ""
                showAddFavorite = true
            } label: {
                Image(systemName: vm.targetCoordinate.map(favorites.isFavorite) == true ? "star.fill" : "star")
            }
            .disabled(vm.selectedCoordinate == nil && engine.simulatedCoordinate == nil)
            Button { vm.pinCenter() } label: {
                Image(systemName: "mappin.circle")
            }
            .accessibilityLabel("Fijar pin en el centro")
        }
        .buttonStyle(.bordered)
    }

    private var joystickControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !engine.isJoystickActive {
                SpeedPicker(speed: $engine.speed)
                Text("El joystick parte de la ubicación simulada actual o del pin seleccionado.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Arrastra el joystick; se envía una coordenada por segundo.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var routeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            SpeedPicker(speed: $engine.speed)

            HStack {
                Text("\(vm.waypoints.count) puntos").font(.subheadline)
                if let eta = vm.routeETA {
                    Text("· \(eta)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Calles", isOn: $vm.useRealRoads)
                    .toggleStyle(.button)
                    .font(.caption)
                Toggle(isOn: $engine.loopRoute) {
                    Image(systemName: "repeat")
                }
                .toggleStyle(.button)
                .font(.caption)
            }

            if engine.isRouteRunning || engine.routeProgress > 0 {
                ProgressView(value: engine.routeProgress)
                    .tint(.blue)
            }

            if let error = vm.routeError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await vm.calculateRoute() }
                } label: {
                    if vm.isCalculatingRoute {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Calcular", systemImage: "arrow.triangle.turn.up.right.diamond")
                    }
                }
                .disabled(vm.waypoints.count < 2 || vm.isCalculatingRoute || engine.isRouteRunning)

                Button { vm.undoWaypoint() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(vm.waypoints.isEmpty || engine.isRouteRunning)
                Button(role: .destructive) { vm.clearRoute() } label: { Image(systemName: "trash") }
                    .disabled(vm.waypoints.isEmpty)

                Spacer()

                Menu {
                    Button { showGPXImporter = true } label: {
                        Label("Importar GPX", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        if let document = vm.exportGPXDocument() {
                            gpxDocument = document
                            showGPXExporter = true
                        }
                    } label: {
                        Label("Exportar GPX", systemImage: "square.and.arrow.up")
                    }
                    .disabled(vm.effectiveRoute.isEmpty)
                } label: {
                    Label("GPX", systemImage: "doc.text")
                }
            }
            .buttonStyle(.bordered)
            .font(.subheadline)
        }
    }
}

// MARK: - Componentes

private struct CircleIcon: View {
    let systemName: String
    var active = false
    var badgeColor: Color? = nil

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(active ? Color.white : Color.primary)
            .frame(width: 44, height: 44)
            .background(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.regularMaterial), in: Circle())
            .overlay(alignment: .topTrailing) {
                if let badgeColor {
                    Circle().fill(badgeColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        .offset(x: 1, y: -1)
                }
            }
            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
    }
}

private struct SimulatedDot: View {
    let isLive: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.purple.opacity(0.25))
                .frame(width: 44, height: 44)
                .scaleEffect(pulse ? 1.2 : 0.7)
                .opacity(pulse ? 0 : 1)
            Circle()
                .fill(isLive ? Color.purple : Color.gray)
                .frame(width: 18, height: 18)
                .overlay(Circle().stroke(.white, lineWidth: 3))
                .shadow(radius: 2)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

private struct CenterCrosshair: View {
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Image(systemName: "plus")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.red)
                Circle().stroke(Color.red.opacity(0.6), lineWidth: 1.5).frame(width: 36, height: 36)
            }
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .ignoresSafeArea()
    }
}

struct CellularBanner: View {
    var onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(NetworkTunnelMonitor.cellularBannerText)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Reintentando automáticamente…").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.orange.opacity(0.6)))
    }
}

private struct InfoBanner: View {
    let icon: String
    let color: Color
    let text: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(color)
                Text(text).font(.subheadline).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct ToastView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThickMaterial, in: Capsule())
            .shadow(radius: 6)
            .padding(.horizontal, 24)
            .transition(.opacity)
    }
}

// MARK: - Favoritos e historial

struct FavoritesView: View {
    @EnvironmentObject private var favorites: FavoritesStore
    @Environment(\.dismiss) private var dismiss
    var onSelect: (SavedLocation) -> Void

    @State private var tab = 0

    var body: some View {
        NavigationStack {
            List {
                Picker("", selection: $tab) {
                    Text("Favoritos").tag(0)
                    Text("Recientes").tag(1)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)

                if tab == 0 {
                    if favorites.favorites.isEmpty {
                        ContentUnavailableView("Sin favoritos", systemImage: "star",
                                               description: Text("Usa la estrella del panel para guardar un punto."))
                    }
                    ForEach(favorites.favorites) { item in
                        row(item, icon: "star.fill", tint: .yellow)
                    }
                    .onDelete(perform: favorites.removeFavorites)
                    .onMove(perform: favorites.moveFavorites)
                } else {
                    if favorites.history.isEmpty {
                        ContentUnavailableView("Sin historial", systemImage: "clock",
                                               description: Text("Aquí aparecen tus últimos teleports."))
                    }
                    ForEach(favorites.history) { item in
                        row(item, icon: "clock", tint: .secondary)
                            .swipeActions(edge: .leading) {
                                Button {
                                    favorites.addFavorite(name: item.name, coordinate: item.coordinate)
                                } label: {
                                    Label("Favorito", systemImage: "star")
                                }
                                .tint(.yellow)
                            }
                    }
                    .onDelete(perform: favorites.removeHistory)
                }
            }
            .navigationTitle("Ubicaciones")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if tab == 0 {
                        EditButton()
                    } else {
                        Button("Borrar todo", role: .destructive) { favorites.clearHistory() }
                            .disabled(favorites.history.isEmpty)
                    }
                }
            }
        }
    }

    private func row(_ item: SavedLocation, icon: String, tint: Color) -> some View {
        Button {
            onSelect(item)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.body).foregroundStyle(.primary).lineLimit(1)
                    Text(GeoMath.formatCoordinate(item.coordinate))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Text(item.date, style: .date).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
