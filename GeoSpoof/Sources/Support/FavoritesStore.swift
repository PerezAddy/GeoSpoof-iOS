import Foundation
import CoreLocation

struct SavedLocation: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var date: Date = Date()

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(name: String, coordinate: CLLocationCoordinate2D, date: Date = Date()) {
        self.name = name
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.date = date
    }
}

/// Favoritos e historial reciente persistidos como JSON en UserDefaults.
@MainActor
final class FavoritesStore: ObservableObject {
    @Published private(set) var favorites: [SavedLocation] = []
    @Published private(set) var history: [SavedLocation] = []

    private let favoritesKey = "geospoof.favorites.v1"
    private let historyKey = "geospoof.history.v1"
    private let maxHistory = 40
    private let defaults = UserDefaults.standard

    init() {
        favorites = load(key: favoritesKey)
        history = load(key: historyKey)
    }

    // MARK: Favoritos

    func addFavorite(name: String, coordinate: CLLocationCoordinate2D) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? GeoMath.formatCoordinate(coordinate) : trimmed
        if let index = favorites.firstIndex(where: { $0.coordinate.isNear(coordinate, meters: 5) }) {
            favorites[index].name = finalName
        } else {
            favorites.insert(SavedLocation(name: finalName, coordinate: coordinate), at: 0)
        }
        save(favorites, key: favoritesKey)
    }

    func rename(_ item: SavedLocation, to name: String) {
        guard let index = favorites.firstIndex(of: item) else { return }
        favorites[index].name = name
        save(favorites, key: favoritesKey)
    }

    func removeFavorites(at offsets: IndexSet) {
        favorites.remove(atOffsets: offsets)
        save(favorites, key: favoritesKey)
    }

    func moveFavorites(from source: IndexSet, to destination: Int) {
        favorites.move(fromOffsets: source, toOffset: destination)
        save(favorites, key: favoritesKey)
    }

    func isFavorite(_ coordinate: CLLocationCoordinate2D) -> Bool {
        favorites.contains { $0.coordinate.isNear(coordinate, meters: 5) }
    }

    // MARK: Historial

    func recordHistory(name: String?, coordinate: CLLocationCoordinate2D) {
        history.removeAll { $0.coordinate.isNear(coordinate, meters: 5) }
        let label = name?.isEmpty == false ? name! : GeoMath.formatCoordinate(coordinate)
        history.insert(SavedLocation(name: label, coordinate: coordinate), at: 0)
        if history.count > maxHistory {
            history.removeLast(history.count - maxHistory)
        }
        save(history, key: historyKey)
    }

    func removeHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        save(history, key: historyKey)
    }

    func clearHistory() {
        history.removeAll()
        save(history, key: historyKey)
    }

    // MARK: Persistencia

    private func load(key: String) -> [SavedLocation] {
        guard let data = defaults.data(forKey: key),
              let items = try? JSONDecoder().decode([SavedLocation].self, from: data) else { return [] }
        return items
    }

    private func save(_ items: [SavedLocation], key: String) {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: key)
        }
    }
}
