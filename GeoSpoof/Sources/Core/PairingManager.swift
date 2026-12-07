import Foundation
import SwiftUI
import UIKit
#if canImport(IDevice)
import IDevice
#endif

/// Resumen legible del archivo RPPairing guardado.
struct PairingSummary: Equatable {
    let fileSize: Int
    let modified: Date
    let keyNames: [String]
    let identifier: String?
    let validatedByLibrary: Bool
}

enum PairingError: LocalizedError {
    case unreadable
    case notAPropertyList
    case legacyLockdownFormat
    case emptyDictionary
    case rejectedByLibrary(String)
    case clipboardEmpty

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "No se pudo leer el archivo seleccionado."
        case .notAPropertyList:
            return "El archivo no es un .plist válido (XML o binario)."
        case .legacyLockdownFormat:
            return "Este es un pairing antiguo de lockdown (.mobiledevicepairing). GeoSpoof necesita un archivo RPPairing generado con idevice_pair."
        case .emptyDictionary:
            return "El .plist está vacío."
        case .rejectedByLibrary(let message):
            return "idevice rechazó el archivo RPPairing: \(message)"
        case .clipboardEmpty:
            return "El portapapeles no contiene texto de un .plist."
        }
    }
}

/// Importa, valida, guarda y exporta el archivo RPPairing en Documents/Pairing/.
@MainActor
final class PairingManager: ObservableObject {
    @Published private(set) var isLoaded = false
    @Published private(set) var summary: PairingSummary?
    @Published var lastError: String?

    let directory: URL

    var pairingFileURL: URL {
        directory.appendingPathComponent("rp_pairing.plist")
    }

    /// Ruta POSIX que se entrega a `rp_pairing_file_read` / `rp_pairing_file_write`.
    var pairingFilePath: String { pairingFileURL.path }

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = documents.appendingPathComponent("Pairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        reload()
    }

    // MARK: - Carga

    /// Relee el archivo del disco (también tras un pair-setup que lo haya actualizado).
    func reload() {
        guard let data = try? Data(contentsOf: pairingFileURL) else {
            isLoaded = false
            summary = nil
            return
        }
        do {
            summary = try Self.validate(data: data, modified: modificationDate())
            isLoaded = true
        } catch {
            isLoaded = false
            summary = nil
            lastError = error.localizedDescription
        }
    }

    /// Revalida el archivo guardado (usado por el Troubleshooter).
    func validateStoredFile() -> Bool {
        reload()
        return isLoaded
    }

    // MARK: - Importación

    /// Importa desde una URL de `fileImporter` / `onOpenURL` (maneja security-scoped resources).
    func importFile(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var coordinatedError: NSError?
        var readData: Data?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatedError) { readURL in
            readData = try? Data(contentsOf: readURL)
        }
        guard let data = readData else {
            throw coordinatedError ?? PairingError.unreadable
        }
        try importData(data)
    }

    /// Importa el contenido XML del plist pegado desde el portapapeles.
    func importFromClipboard() throws {
        guard let text = UIPasteboard.general.string,
              let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              !data.isEmpty else {
            throw PairingError.clipboardEmpty
        }
        try importData(data)
    }

    func importData(_ data: Data) throws {
        _ = try Self.validate(data: data, modified: Date())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: pairingFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        lastError = nil
        reload()
    }

    func delete() {
        try? FileManager.default.removeItem(at: pairingFileURL)
        reload()
    }

    /// Copia con nombre fechado para respaldar con ShareLink / fileExporter.
    func exportURL() -> URL? {
        guard isLoaded else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let name = "GeoSpoof-RPPairing-\(formatter.string(from: Date())).plist"
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: pairingFileURL, to: destination)
            return destination
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func exportData() -> Data? {
        try? Data(contentsOf: pairingFileURL)
    }

    // MARK: - Validación

    private func modificationDate() -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: pairingFileURL.path)
        return (attributes?[.modificationDate] as? Date) ?? Date()
    }

    nonisolated static func validate(data: Data, modified: Date) throws -> PairingSummary {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw PairingError.notAPropertyList
        }
        guard let dictionary = object as? [String: Any] else {
            throw PairingError.notAPropertyList
        }
        guard !dictionary.isEmpty else { throw PairingError.emptyDictionary }

        // Formato lockdown clásico (SideStore / jitterbug): no sirve para RPPairing.
        let lockdownKeys: Set<String> = ["HostCertificate", "DeviceCertificate", "RootCertificate", "SystemBUID", "HostID"]
        if lockdownKeys.isSubset(of: Set(dictionary.keys)) || dictionary["DeviceCertificate"] != nil {
            throw PairingError.legacyLockdownFormat
        }

        let identifier = dictionary.first { key, value in
            key.lowercased().contains("identifier") && value is String
        }?.value as? String

        let validated = try validateWithLibrary(data: data)

        return PairingSummary(
            fileSize: data.count,
            modified: modified,
            keyNames: dictionary.keys.sorted(),
            identifier: identifier,
            validatedByLibrary: validated
        )
    }

    /// Validación autoritativa: el propio parser de idevice debe aceptar el archivo.
    nonisolated private static func validateWithLibrary(data: Data) throws -> Bool {
        #if canImport(IDevice)
        var handle: OpaquePointer?
        let error = data.withUnsafeBytes { buffer -> UnsafeMutablePointer<IdeviceFfiError>? in
            let base = buffer.bindMemory(to: UInt8.self).baseAddress
            return // numericCast: funciona tanto si cbindgen emite uintptr_t (UInt) como size_t (Int).
            return rp_pairing_file_from_bytes(base, numericCast(buffer.count), &handle)
        }
        if let error {
            let message = IDeviceFFI.message(from: error)
            idevice_error_free(error)
            throw PairingError.rejectedByLibrary(message)
        }
        rp_pairing_file_free(handle)
        return true
        #else
        return false
        #endif
    }
}
