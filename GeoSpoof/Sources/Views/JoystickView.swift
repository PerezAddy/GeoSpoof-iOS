import SwiftUI
import UIKit

/// Joystick direccional de 360°. Reporta rumbo (0° = norte, sentido horario) y magnitud 0…1.
struct JoystickView: View {
    var radius: CGFloat = 64
    var onChange: (_ bearingDegrees: Double, _ magnitude: Double) -> Void

    @State private var knobOffset: CGSize = .zero
    @State private var isDragging = false
    @State private var lastHapticSector = -1

    private var knobRadius: CGFloat { radius * 0.42 }

    var body: some View {
        ZStack {
            // Base
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))
                .frame(width: radius * 2, height: radius * 2)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 3)

            // Marcas cardinales
            ForEach(0..<4, id: \.self) { index in
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(index == 0 ? Color.red.opacity(0.8) : Color.secondary.opacity(0.6))
                    .offset(y: -radius + 12)
                    .rotationEffect(.degrees(Double(index) * 90))
            }
            Text("N")
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(.red.opacity(0.8))
                .offset(y: -radius + 24)

            // Perilla
            Circle()
                .fill(
                    LinearGradient(colors: [Color.accentColor.opacity(0.95), Color.accentColor.opacity(0.7)],
                                   startPoint: .top, endPoint: .bottom)
                )
                .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 2))
                .frame(width: knobRadius * 2, height: knobRadius * 2)
                .shadow(color: .black.opacity(0.3), radius: isDragging ? 6 : 3)
                .offset(knobOffset)
                .scaleEffect(isDragging ? 1.05 : 1)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isDragging = true
                    let translation = value.translation
                    let distance = hypot(translation.width, translation.height)
                    let maxDistance = radius - knobRadius * 0.5
                    let clamped = min(distance, maxDistance)
                    let scale = distance > 0 ? clamped / distance : 0
                    knobOffset = CGSize(width: translation.width * scale, height: translation.height * scale)

                    let magnitude = maxDistance > 0 ? Double(clamped / maxDistance) : 0
                    // Pantalla: y crece hacia abajo. Norte = arriba.
                    var bearing = atan2(Double(translation.width), Double(-translation.height)) * 180 / .pi
                    if bearing < 0 { bearing += 360 }
                    onChange(bearing, magnitude)

                    let sector = magnitude > 0.2 ? Int((bearing + 22.5) / 45) % 8 : -1
                    if sector != lastHapticSector {
                        lastHapticSector = sector
                        if sector >= 0 { UISelectionFeedbackGenerator().selectionChanged() }
                    }
                }
                .onEnded { _ in
                    isDragging = false
                    lastHapticSector = -1
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) {
                        knobOffset = .zero
                    }
                    onChange(0, 0)
                }
        )
        .accessibilityLabel("Joystick de dirección")
    }
}

/// Panel flotante: joystick + selector de velocidad + rumbo actual.
struct JoystickOverlay: View {
    @EnvironmentObject private var engine: LocationSpooferEngine
    @State private var bearing: Double = 0
    @State private var magnitude: Double = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Label(engine.speed.title, systemImage: engine.speed.icon)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(magnitude > 0.05
                     ? String(format: "%.0f° · %.1f km/h", bearing, engine.speed.kilometersPerHour * magnitude)
                     : "En pausa")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            JoystickView { newBearing, newMagnitude in
                bearing = newBearing
                magnitude = newMagnitude
                engine.updateJoystick(bearing: newBearing, magnitude: newMagnitude)
            }

            SpeedPicker(speed: $engine.speed)
        }
        .padding(12)
        .frame(width: 220)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }
}

/// Selector de velocidad (Caminar 5 · Correr 12 · Bici 25 · Auto 60 km/h).
struct SpeedPicker: View {
    @Binding var speed: LocationSpooferEngine.MovementSpeed

    var body: some View {
        HStack(spacing: 6) {
            ForEach(LocationSpooferEngine.MovementSpeed.allCases) { option in
                Button {
                    speed = option
                    UISelectionFeedbackGenerator().selectionChanged()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: option.icon)
                            .font(.system(size: 15, weight: .semibold))
                        Text("\(Int(option.kilometersPerHour))")
                            .font(.system(size: 9, weight: .medium).monospacedDigit())
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(speed == option ? Color.accentColor.opacity(0.2) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(speed == option ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                    .foregroundStyle(speed == option ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(option.title) \(Int(option.kilometersPerHour)) km/h")
            }
        }
    }
}
