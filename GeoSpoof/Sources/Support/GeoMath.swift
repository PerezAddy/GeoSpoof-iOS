import Foundation
import CoreLocation
import MapKit

/// Cálculos geodésicos sobre la esfera (radio medio WGS-84).
enum GeoMath {
    static let earthRadius: Double = 6_371_008.8

    @inline(__always) static func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
    @inline(__always) static func degrees(_ radians: Double) -> Double { radians * 180 / .pi }

    /// Punto destino a partir de un origen, un rumbo (0° = norte, horario) y una distancia en metros.
    static func destination(from origin: CLLocationCoordinate2D,
                            bearingDegrees: Double,
                            distanceMeters: Double) -> CLLocationCoordinate2D {
        guard distanceMeters > 0 else { return origin }
        let angular = distanceMeters / earthRadius
        let bearing = radians(bearingDegrees)
        let lat1 = radians(origin.latitude)
        let lon1 = radians(origin.longitude)

        let sinLat2 = sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(bearing)
        let lat2 = asin(max(-1, min(1, sinLat2)))
        let y = sin(bearing) * sin(angular) * cos(lat1)
        let x = cos(angular) - sin(lat1) * sinLat2
        var lon2 = lon1 + atan2(y, x)
        // Normaliza a [-180, 180)
        lon2 = (lon2 + 3 * .pi).truncatingRemainder(dividingBy: 2 * .pi) - .pi

        return CLLocationCoordinate2D(latitude: degrees(lat2), longitude: degrees(lon2))
    }

    /// Distancia de haversine en metros.
    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = radians(b.latitude - a.latitude)
        let dLon = radians(b.longitude - a.longitude)
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(radians(a.latitude)) * cos(radians(b.latitude)) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadius * asin(min(1, sqrt(h)))
    }

    /// Rumbo inicial de a → b en grados [0, 360).
    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let lat1 = radians(a.latitude), lat2 = radians(b.latitude)
        let dLon = radians(b.longitude - a.longitude)
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let value = degrees(atan2(y, x))
        return (value + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Interpolación sobre el círculo máximo entre a y b (fraction 0…1).
    static func interpolate(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, fraction: Double) -> CLLocationCoordinate2D {
        let f = max(0, min(1, fraction))
        let total = distance(a, b)
        guard total > 0.01 else { return a }
        return destination(from: a, bearingDegrees: bearing(from: a, to: b), distanceMeters: total * f)
    }

    /// Distancias acumuladas desde el primer punto (mismo tamaño que `points`).
    static func cumulativeDistances(_ points: [CLLocationCoordinate2D]) -> [Double] {
        guard !points.isEmpty else { return [] }
        var result: [Double] = [0]
        result.reserveCapacity(points.count)
        for index in 1..<points.count {
            result.append(result[index - 1] + distance(points[index - 1], points[index]))
        }
        return result
    }

    static func totalDistance(_ points: [CLLocationCoordinate2D]) -> Double {
        cumulativeDistances(points).last ?? 0
    }

    /// Posición tras recorrer `distance` metros sobre la polilínea.
    static func coordinate(alongDistance distance: Double,
                           points: [CLLocationCoordinate2D],
                           cumulative: [Double]) -> CLLocationCoordinate2D {
        guard let first = points.first else { return kCLLocationCoordinate2DInvalid }
        guard points.count > 1, let total = cumulative.last, total > 0 else { return first }
        if distance <= 0 { return first }
        if distance >= total { return points[points.count - 1] }

        // Búsqueda binaria del segmento.
        var low = 0
        var high = cumulative.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if cumulative[mid] <= distance { low = mid } else { high = mid }
        }
        let segmentLength = cumulative[high] - cumulative[low]
        let fraction = segmentLength > 0 ? (distance - cumulative[low]) / segmentLength : 0
        return interpolate(points[low], points[high], fraction: fraction)
    }

    static func formatDistance(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.2f km", meters / 1000) : String(format: "%.0f m", meters)
    }

    static func formatCoordinate(_ coordinate: CLLocationCoordinate2D) -> String {
        String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)
    }

    /// Acepta "19.4326, -99.1332" o "19.4326 -99.1332".
    static func parseCoordinate(_ text: String) -> CLLocationCoordinate2D? {
        let cleaned = text.replacingOccurrences(of: ";", with: ",")
        let parts = cleaned
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard parts.count == 2,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

extension MKPolyline {
    /// Todas las coordenadas de la polilínea (MKDirections).
    var coordinateArray: [CLLocationCoordinate2D] {
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

extension CLLocationCoordinate2D {
    func isNear(_ other: CLLocationCoordinate2D, meters: Double = 1) -> Bool {
        GeoMath.distance(self, other) <= meters
    }
}
