import Foundation
import CoreLocation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Declarado en Info.plist (UTImportedTypeDeclarations).
    static var gpx: UTType { UTType(importedAs: "com.topografix.gpx", conformingTo: .xml) }
}

enum GPXError: LocalizedError {
    case parseFailed(String)
    case noPoints

    var errorDescription: String? {
        switch self {
        case .parseFailed(let reason): return "No se pudo leer el GPX: \(reason)"
        case .noPoints: return "El GPX no contiene puntos (trkpt / rtept / wpt)."
        }
    }
}

/// Importa y exporta archivos GPX 1.1 estándar.
enum GPXService {
    struct ParsedGPX {
        var name: String?
        var trackPoints: [CLLocationCoordinate2D]
        var routePoints: [CLLocationCoordinate2D]
        var waypoints: [CLLocationCoordinate2D]

        /// Prioridad: track > ruta > waypoints.
        var bestPath: [CLLocationCoordinate2D] {
            if trackPoints.count >= 2 { return trackPoints }
            if routePoints.count >= 2 { return routePoints }
            return waypoints
        }
    }

    static func parse(data: Data) throws -> ParsedGPX {
        let delegate = GPXParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        guard parser.parse() else {
            throw GPXError.parseFailed(parser.parserError?.localizedDescription ?? "XML inválido")
        }
        let result = ParsedGPX(name: delegate.name,
                               trackPoints: delegate.trackPoints,
                               routePoints: delegate.routePoints,
                               waypoints: delegate.waypoints)
        guard !result.bestPath.isEmpty else { throw GPXError.noPoints }
        return result
    }

    static func parse(url: URL) throws -> ParsedGPX {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try parse(data: Data(contentsOf: url))
    }

    /// Exporta como <trk> con marcas de tiempo espaciadas según la velocidad.
    static func export(points: [CLLocationCoordinate2D],
                       name: String = "GeoSpoof",
                       metersPerSecond: Double? = nil) -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var time = Date()

        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="GeoSpoof" xmlns="http://www.topografix.com/GPX/1/1" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd">
          <metadata>
            <name>\(escape(name))</name>
            <time>\(formatter.string(from: time))</time>
          </metadata>
          <trk>
            <name>\(escape(name))</name>
            <trkseg>

        """
        var previous: CLLocationCoordinate2D?
        for point in points {
            if let previous, let speed = metersPerSecond, speed > 0 {
                time = time.addingTimeInterval(GeoMath.distance(previous, point) / speed)
            }
            xml += String(format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">", point.latitude, point.longitude)
            if metersPerSecond != nil {
                xml += "<time>\(formatter.string(from: time))</time>"
            }
            xml += "</trkpt>\n"
            previous = point
        }
        xml += """
            </trkseg>
          </trk>
        </gpx>

        """
        return Data(xml.utf8)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    var name: String?
    var trackPoints: [CLLocationCoordinate2D] = []
    var routePoints: [CLLocationCoordinate2D] = []
    var waypoints: [CLLocationCoordinate2D] = []

    private var elementStack: [String] = []
    private var textBuffer = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let element = elementName.lowercased()
        elementStack.append(element)
        textBuffer = ""

        guard ["trkpt", "rtept", "wpt"].contains(element),
              let latText = attributeDict["lat"], let lonText = attributeDict["lon"],
              let lat = Double(latText), let lon = Double(lonText) else { return }
        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }

        switch element {
        case "trkpt": trackPoints.append(coordinate)
        case "rtept": routePoints.append(coordinate)
        default: waypoints.append(coordinate)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let element = elementName.lowercased()
        if element == "name", name == nil {
            let parent = elementStack.dropLast().last
            if parent == "metadata" || parent == "trk" || parent == "rte" {
                let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { name = trimmed }
            }
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
        textBuffer = ""
    }
}

/// Documento para `fileExporter` / `fileImporter`.
struct GPXDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.gpx, .xml] }
    static var writableContentTypes: [UTType] { [.gpx] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
