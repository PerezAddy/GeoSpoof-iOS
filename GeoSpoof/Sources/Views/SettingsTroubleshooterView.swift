import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SettingsTroubleshooterView: View {
    @EnvironmentObject private var pairing: PairingManager
    @EnvironmentObject private var network: NetworkTunnelMonitor
    @EnvironmentObject private var engine: LocationSpooferEngine
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppSettings.tunnelHostKey) private var tunnelHost = AppSettings.defaultTunnelHost
    @AppStorage(AppSettings.tunnelPortKey) private var tunnelPort = AppSettings.defaultTunnelPort
    @AppStorage(AppSettings.healthIntervalKey) private var healthInterval = AppSettings.defaultHealthInterval
    @AppStorage(AppSettings.backgroundKeepAliveKey) private var backgroundKeepAlive = true

    @State private var diagnostics: LocationSpooferEngine.Diagnostics?
    @State private var isRunningDiagnostics = false
    @State private var showPairingImporter = false
    @State private var showPairingExporter = false
    @State private var exportDocument: PairingDocument?
    @State private var confirmDelete = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                troubleshooterSection
                pairingSection
                tunnelSection
                engineSection
                setupGuideSection
                aboutSection
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showPairingImporter,
                          allowedContentTypes: [.propertyList, .xml, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        try pairing.importFile(from: url)
                        message = "RPPairing importado correctamente."
                        Task { await runDiagnostics() }
                    } catch {
                        message = error.localizedDescription
                    }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
            .fileExporter(isPresented: $showPairingExporter,
                          document: exportDocument,
                          contentType: .propertyList,
                          defaultFilename: "GeoSpoof-RPPairing") { result in
                switch result {
                case .success: message = "Respaldo guardado."
                case .failure(let error): message = error.localizedDescription
                }
            }
            .confirmationDialog("¿Eliminar el archivo RPPairing?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Eliminar", role: .destructive) {
                    engine.stop()
                    pairing.delete()
                    diagnostics = nil
                }
            } message: {
                Text("Tendrás que volver a importarlo. Haz un respaldo antes si no lo tienes guardado.")
            }
            .alert("GeoSpoof", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .task {
                if diagnostics == nil { await runDiagnostics() }
            }
        }
    }

    // MARK: - Troubleshooter

    private var troubleshooterSection: some View {
        Section {
            DiagnosticRow(title: "Archivo RPPairing",
                          ok: diagnostics?.pairingLoaded ?? pairing.isLoaded,
                          detail: diagnostics?.pairingDetail ?? (pairing.isLoaded ? "Cargado" : "No importado"),
                          pending: isRunningDiagnostics && diagnostics == nil)
            DiagnosticRow(title: "Túnel LocalDevVPN",
                          ok: diagnostics?.tunnelOK ?? network.tunnelReachable,
                          detail: diagnostics?.tunnelDetail ?? network.routeDescription,
                          pending: isRunningDiagnostics)
            DiagnosticRow(title: "Conexión RSD · LocationSimulation",
                          ok: diagnostics?.rsdOK ?? engine.rsdConnected,
                          detail: diagnostics?.rsdDetail ?? (engine.rsdConnected ? "Conectado" : "Sin sesión"),
                          pending: isRunningDiagnostics)

            Button {
                Task { await runDiagnostics() }
            } label: {
                HStack {
                    Label("Volver a diagnosticar", systemImage: "stethoscope")
                    Spacer()
                    if isRunningDiagnostics { ProgressView() }
                }
            }
            .disabled(isRunningDiagnostics)

            if network.isCellularOnly && !(diagnostics?.tunnelOK ?? true) {
                Label(NetworkTunnelMonitor.cellularBannerText, systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Diagnóstico")
        } footer: {
            if let date = diagnostics?.date {
                Text("Última prueba: \(date.formatted(date: .omitted, time: .standard))")
            }
        }
    }

    private func runDiagnostics() async {
        isRunningDiagnostics = true
        diagnostics = await engine.runDiagnostics()
        isRunningDiagnostics = false
    }

    // MARK: - Emparejamiento

    private var pairingSection: some View {
        Section {
            if let summary = pairing.summary {
                LabeledContent("Estado", value: summary.validatedByLibrary ? "Válido (idevice)" : "Cargado")
                LabeledContent("Tamaño", value: ByteCountFormatter.string(fromByteCount: Int64(summary.fileSize), countStyle: .file))
                LabeledContent("Modificado", value: summary.modified.formatted(date: .abbreviated, time: .shortened))
                if let identifier = summary.identifier {
                    LabeledContent("Identificador") {
                        Text(identifier).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                }
            } else {
                Label("Sin archivo RPPairing", systemImage: "key.slash").foregroundStyle(.orange)
            }

            Button {
                showPairingImporter = true
            } label: {
                Label(pairing.isLoaded ? "Reemplazar archivo RPPairing…" : "Importar archivo RPPairing…",
                      systemImage: "square.and.arrow.down")
            }

            Button {
                do {
                    try pairing.importFromClipboard()
                    message = "RPPairing pegado e importado."
                    Task { await runDiagnostics() }
                } catch {
                    message = error.localizedDescription
                }
            } label: {
                Label("Pegar RPPairing desde el portapapeles", systemImage: "doc.on.clipboard")
            }

            if pairing.isLoaded {
                ShareLink(item: pairing.pairingFileURL) {
                    Label("Compartir respaldo (AirDrop, iCloud…)", systemImage: "square.and.arrow.up")
                }
                Button {
                    if let data = pairing.exportData() {
                        exportDocument = PairingDocument(data: data)
                        showPairingExporter = true
                    }
                } label: {
                    Label("Guardar respaldo en Archivos…", systemImage: "externaldrive")
                }
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("Eliminar RPPairing", systemImage: "trash")
                }
            }

            if let error = pairing.lastError, !pairing.isLoaded {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Emparejamiento (RPPairing)")
        } footer: {
            Text("Genera el archivo en tu computadora con jkcoxson/idevice_pair (formato RPPairing, no el antiguo .mobiledevicepairing). Se guarda en Documents/Pairing/ y también es visible en la app Archivos → GeoSpoof.")
        }
    }

    // MARK: - Túnel

    private var tunnelSection: some View {
        Section {
            LabeledContent("Red actual", value: network.routeDescription)
            LabeledContent("Interfaz túnel") {
                if let name = network.tunnelInterfaceName {
                    Text("\(name) · \(network.tunnelLocalAddress ?? "")").font(.callout.monospaced())
                } else {
                    Text("No detectada").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Host")
                Spacer()
                TextField(AppSettings.defaultTunnelHost, text: $tunnelHost)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            }
            HStack {
                Text("Puerto RPPairing")
                Spacer()
                TextField("\(AppSettings.defaultTunnelPort)", value: $tunnelPort, format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .font(.body.monospaced())
            }
            Button("Restablecer valores del túnel") {
                tunnelHost = AppSettings.defaultTunnelHost
                tunnelPort = AppSettings.defaultTunnelPort
            }
        } header: {
            Text("Túnel loopback (LocalDevVPN)")
        } footer: {
            Text("GeoSpoof no crea su propio VPN (la firma gratuita no incluye NetworkExtension). Abre LocalDevVPN, pulsa Conectar y vuelve aquí. Valores por defecto: 10.7.0.1:49152.")
        }
    }

    // MARK: - Motor

    private var engineSection: some View {
        Section {
            Stepper(value: $healthInterval, in: 3...60, step: 1) {
                LabeledContent("Monitor de salud", value: "cada \(Int(healthInterval)) s")
            }
            Toggle("Mantener activa en segundo plano", isOn: $backgroundKeepAlive)
            if let date = engine.lastHealthCheck {
                LabeledContent("Última verificación", value: date.formatted(date: .omitted, time: .standard))
            }
            if let error = engine.lastError {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Último error").font(.caption).foregroundStyle(.secondary)
                    Text(error).font(.footnote).textSelection(.enabled)
                }
            }
            Button(role: .destructive) {
                engine.stop()
            } label: {
                Label("Detener simulación y restaurar GPS real", systemImage: "location.slash")
            }
        } header: {
            Text("Motor de simulación")
        } footer: {
            Text("El monitor reaplica la última coordenada periódicamente; si el túnel sufre un microcorte, reconecta solo. Segundo plano usa ubicación de baja precisión para que iOS no suspenda la app durante rutas o joystick.")
        }
    }

    // MARK: - Guía

    private var setupGuideSection: some View {
        Section("Guía rápida") {
            GuideStep(number: 1, text: "Activa Modo de desarrollador: Ajustes → Privacidad y seguridad → Modo de desarrollador.")
            GuideStep(number: 2, text: "En tu computadora, genera el archivo RPPairing con idevice_pair y pásalo al iPhone (AirDrop / Archivos).")
            GuideStep(number: 3, text: "Importa el archivo arriba y guarda un respaldo.")
            GuideStep(number: 4, text: "Instala LocalDevVPN desde el App Store y pulsa Conectar.")
            GuideStep(number: 5, text: "Usa Wi-Fi para el primer Teleport. Con solo datos móviles, si falla: apaga Datos Móviles 3 s y vuelve a encenderlos.")
        }
    }

    private var aboutSection: some View {
        Section("Acerca de") {
            LabeledContent("Versión", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
            LabeledContent("Motor", value: "jkcoxson/idevice (FFI)")
            LabeledContent("Servicio", value: "DVT LocationSimulation vía RSD")
        }
    }
}

// MARK: - Componentes

private struct DiagnosticRow: View {
    let title: String
    let ok: Bool
    let detail: String
    var pending = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if pending {
                    ProgressView().controlSize(.small)
                } else {
                    Circle()
                        .fill(ok ? Color.green : Color.red)
                        .frame(width: 14, height: 14)
                        .overlay(
                            Image(systemName: ok ? "checkmark" : "xmark")
                                .font(.system(size: 8, weight: .black))
                                .foregroundStyle(.white)
                        )
                }
            }
            .frame(width: 18, height: 18)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(ok ? "Correcto" : "Con problemas")
    }
}

private struct GuideStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())
            Text(text).font(.footnote)
        }
    }
}

/// Documento para `fileExporter` del respaldo RPPairing.
struct PairingDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.propertyList] }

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
