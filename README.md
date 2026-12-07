# GeoSpoof

App nativa de iOS (SwiftUI + MapKit) que simula la ubicación GPS **del sistema** en iOS 17.4+ sin jailbreak, sin servidores y sin licencias. Usa el mismo mecanismo que Xcode: el servicio de desarrollador **DVT LocationSimulation**, al que se llega por **RSD/RemoteXPC** con un archivo **RPPairing** y el túnel loopback de **LocalDevVPN**.

```
GeoSpoof ──► LocalDevVPN (10.7.0.1:49152)
         ──► tunnel_create_rppairing (RPPairing: pair-verify / pair-setup)
         ──► RSD handshake ──► remote_server_connect_rsd (DVT)
         ──► location_simulation_set / location_simulation_clear
```

## Estructura

```
GeoSpoof/
├── project.yml                         # XcodeGen (iOS 17.4+, sin firma)
├── .github/workflows/build-ipa.yml     # CI: Rust → IDevice.xcframework → .ipa
├── Vendor/                             # Aquí el CI deja IDevice.xcframework
└── GeoSpoof/Sources/
    ├── App/GeoSpoofApp.swift           # Punto de entrada + AppSettings
    ├── Core/
    │   ├── PairingManager.swift        # Importar/validar/respaldar RPPairing
    │   ├── NetworkTunnelMonitor.swift  # NWPathMonitor + utun 10.7.0.x + sonda TCP
    │   └── LocationSpooferEngine.swift # Wrapper FFI idevice + self-healing + joystick/rutas
    ├── Support/
    │   ├── GeoMath.swift               # Geodesia (destino, haversine, interpolación)
    │   ├── GPXService.swift            # Importar/exportar GPX 1.1
    │   └── FavoritesStore.swift        # Favoritos + historial (UserDefaults)
    └── Views/
        ├── ContentView.swift           # Mapa, búsqueda, panel, favoritos
        ├── MapViewModel.swift          # Búsqueda MKLocalSearch, rutas MKDirections
        ├── JoystickView.swift          # Joystick 360° + selector de velocidad
        └── SettingsTroubleshooterView.swift
```

## Compilar sin Mac (GitHub Actions)

1. Sube este repositorio a GitHub.
2. Pestaña **Actions** → *Build GeoSpoof IPA* → **Run workflow** (opcionalmente indica una rama/tag/commit de `jkcoxson/idevice`).
3. Al terminar, descarga el artifact **GeoSpoof-ipa** (contiene `GeoSpoof.ipa` sin firmar).
4. Instálalo con **SideStore** o **AltStore** (ellos lo firman con tu Apple ID gratuito).

El workflow comprueba que el header `idevice.h` declare todas las funciones que usa la app. Si `idevice` cambia su API, el paso falla con un mensaje claro en vez de un error de enlazado críptico. En ese caso fija `idevice_ref` a un commit que funcione.

## Puesta en marcha en el iPhone

1. **Modo de desarrollador**: Ajustes → Privacidad y seguridad → Modo de desarrollador (se reinicia el equipo).
2. **RPPairing**: en tu computadora, genera el archivo con [`jkcoxson/idevice_pair`](https://github.com/jkcoxson/idevice_pair) y pásalo al iPhone. Los `.mobiledevicepairing` antiguos de lockdown se rechazan con un aviso.
3. En GeoSpoof: **Ajustes → Importar archivo RPPairing** (o *Pegar desde el portapapeles*). Después usa **Compartir respaldo** o **Guardar respaldo en Archivos** para no perderlo si reinstalas la app.
4. Instala **LocalDevVPN** (App Store) y pulsa *Conectar*.
5. Abre **Ajustes → Diagnóstico**: los tres indicadores deben estar en verde.

### Datos móviles (sin Wi-Fi)
Si solo tienes 5G/LTE y LocalDevVPN no logra enrutar IPv4, GeoSpoof muestra un banner no bloqueante: *"Apaga Datos Móviles por 3 segundos para que conecte el túnel y vuelve a encenderlos"*. El motor sigue reintentando en segundo plano y, en cuanto `NWPathMonitor` detecta el cambio de ruta, reconecta al instante.

## Funciones

- **Teleport / Stop**: toque largo en el mapa, pin central (botón de mira) o búsqueda global. El buscador también acepta `lat, lon`.
- **Joystick**: overlay flotante de 360°. Envía una coordenada por segundo calculada con la fórmula geodésica de destino. Velocidades: Caminar 5, Correr 12, Bici 25 y Auto 60 km/h.
- **Rutas**: varios puntos con toque largo; *Calcular* usa `MKDirections` (por calles) o línea recta. Se recorre a la velocidad elegida, con bucle opcional.
- **GPX**: importa `trk`/`rte`/`wpt` y exporta como `trk` con marcas de tiempo según la velocidad.
- **Self-healing**: cada N segundos (10 por defecto) reaplica la última coordenada. Si falla, reconecta con backoff y vuelve a aplicarla.
- **Segundo plano**: ubicación de baja precisión con `allowsBackgroundLocationUpdates` para que iOS no suspenda la app durante rutas o joystick (se puede desactivar).

## Notas técnicas

- Las llamadas FFI son bloqueantes y se serializan en una cola dedicada (`IDeviceSession`).
- Tras `tunnel_create_rppairing`, el archivo RPPairing se vuelve a escribir con `rp_pairing_file_write`, porque idevice puede actualizarlo si tuvo que hacer pair-setup.
- Si compilas en una Mac sin `Vendor/IDevice.xcframework`, el código compila igual gracias a `#if canImport(IDevice)`. Eso sí, el motor responde *"libidevice_ffi no está enlazada"*; quita la dependencia del framework en `project.yml` para hacer esa prueba.
- Host y puerto del túnel se pueden cambiar en Ajustes (por defecto `10.7.0.1:49152`).

## Aviso

Usa GeoSpoof en tus propios dispositivos. Muchas apps y juegos prohíben falsear la ubicación en sus términos de servicio y pueden suspender tu cuenta.

## Licencias

`jkcoxson/idevice` es MIT. Respeta su licencia al redistribuir el `.ipa`.
