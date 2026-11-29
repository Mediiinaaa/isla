import AppKit
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Música

enum Player: String {
    case spotify = "Spotify"
    case music = "Music"

    var bundleID: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var notification: String { self == .spotify ? "com.spotify.client.PlaybackStateChanged" : "com.apple.Music.playerInfo" }

    /// Códigos de su diccionario de scripting.
    fileprivate var suite: String { self == .spotify ? "spfy" : "hook" }
    fileprivate var shuffleProperty: String { self == .spotify ? "pShu" : "pShE" }
    fileprivate var repeatProperty: String { self == .spotify ? "pRep" : "pRpt" }

    /// Estas tres llamadas bloquean: solo se usan desde la cola del reproductor.
    fileprivate func get(_ specifier: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let event = AppleEvent.make("core", "getd", to: bundleID)
        event.setParam(specifier, forKeyword: AppleEvent.code("----"))
        return AppleEvent.send(event)
    }

    fileprivate func set(_ specifier: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) {
        let event = AppleEvent.make("core", "setd", to: bundleID)
        event.setParam(specifier, forKeyword: AppleEvent.code("----"))
        event.setParam(value, forKeyword: AppleEvent.code("data"))
        AppleEvent.send(event)
    }

    fileprivate func perform(_ command: MediaCommand) {
        AppleEvent.send(AppleEvent.make(suite, command.rawValue, to: bundleID))
    }
}

enum RepeatMode: Equatable {
    case off, all, one

    var symbol: String { self == .one ? "repeat.1" : "repeat" }

    /// Spotify responde con un booleano y Música con «kRpO», «kAll» o «kRp1».
    fileprivate init(_ value: NSAppleEventDescriptor?, player: Player) {
        switch player {
        case .spotify:
            self = value?.bool == true ? .all : .off
        case .music:
            switch value?.enumCodeValue ?? 0 {
            case AppleEvent.code("kRp1"): self = .one
            case AppleEvent.code("kAll"): self = .all
            default: self = .off
            }
        }
    }

    /// Música pasa por todas, una y desactivado; Spotify no permite repetir una sola.
    fileprivate func next(for player: Player) -> RepeatMode {
        switch (self, player) {
        case (.off, _): return .all
        case (.all, .music): return .one
        default: return .off
        }
    }

    fileprivate func descriptor(for player: Player) -> NSAppleEventDescriptor {
        switch player {
        case .spotify:
            return AppleEvent.boolean(self != .off)
        case .music:
            let code = self == .one ? "kRp1" : self == .all ? "kAll" : "kRpO"
            return NSAppleEventDescriptor(enumCode: AppleEvent.code(code))
        }
    }
}

struct Track: Equatable {
    var player: Player
    var title: String
    var artist: String
    var isPlaying: Bool
    var duration: Double?
    var position: Double?
    var positionDate = Date()
    var shuffle: Bool?
    var repeatMode: RepeatMode?

    func position(at date: Date) -> Double? {
        guard let position else { return nil }
        let elapsed = isPlaying ? date.timeIntervalSince(positionDate) : 0
        return min(position + elapsed, duration ?? .greatestFiniteMagnitude)
    }
}

enum MediaCommand: String {
    case playPause = "PlPs"
    case next = "Next"
    case previous = "Prev"
}

/// Dónde está la carátula: Spotify da un enlace y Música los bytes de la imagen.
private enum ArtworkSource {
    case none
    case url(URL)
    case data(Data)
}

/// Lo que las notificaciones no traen (o no traen fiable) y se pregunta al reproductor.
private struct Details {
    var duration: Double?
    var position: Double?
    var shuffle: Bool
    var repeatMode: RepeatMode
    var artwork = ArtworkSource.none

    /// Envía un evento por dato, como haría AppleScript. Solo desde la cola del reproductor.
    init?(player: Player, artwork wantsArtwork: Bool) {
        // Sin posición el reproductor no ha respondido o no hay permiso: no se toca nada
        guard let position = player.get(AppleEvent.property("pPos")) else { return nil }
        let track = AppleEvent.property("pTrk")
        self.position = position.number
        // Spotify da la duración en milisegundos y Música en segundos
        duration = player.get(AppleEvent.property("pDur", of: track))?.number.map { player == .spotify ? $0 / 1000 : $0 }
        shuffle = player.get(AppleEvent.property(player.shuffleProperty))?.bool ?? false
        repeatMode = RepeatMode(player.get(AppleEvent.property(player.repeatProperty)), player: player)
        // La carátula solo se pide al cambiar de canción: en Música son los bytes de la imagen
        guard wantsArtwork else { return }
        switch player {
        case .spotify:
            if let link = player.get(AppleEvent.property("aUrl", of: track))?.text,
               let url = URL(string: link), url.scheme == "https" {
                artwork = .url(url)
            }
        case .music:
            let raw = AppleEvent.property("pRaw", of: AppleEvent.element("cArt", at: 1, of: track))
            if let data = player.get(raw)?.data, !data.isEmpty { artwork = .data(data) }
        }
    }
}

/// Spotify y Música anuncian cada cambio con una notificación distribuida.
final class MediaMonitor {
    var onChange: ((Track?) -> Void)?
    var onArtwork: ((Artwork?) -> Void)?
    private var current: Track?
    private var artworkKey: String?
    /// Una posición pedida antes de un salto llega con el valor antiguo y se descarta.
    private var seekDate = Date.distantPast
    /// Una sola cola en segundo plano: los eventos llegan en orden y el hilo principal nunca espera,
    /// ni siquiera mientras macOS pide permiso para controlar el reproductor.
    private let queue = DispatchQueue(label: "io.github.mediiinaaa.isla.player", qos: .utility)

    func start() {
        for player in [Player.spotify, .music] {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(player.notification),
                object: nil,
                queue: .main
            ) { [weak self] note in
                self?.handle(note.userInfo, from: player)
            }
            queryIfRunning(player)
        }
    }

    func send(_ command: MediaCommand) {
        guard let player = current?.player else { return }
        queue.async(qos: .userInitiated) { player.perform(command) }
    }

    func toggleShuffle() {
        guard var track = current else { return }
        let player = track.player
        queue.async(qos: .userInitiated) {
            // Se lee el valor real, como «set shuffling to not shuffling»
            let property = AppleEvent.property(player.shuffleProperty)
            guard let shuffle = player.get(property)?.bool else { return }
            player.set(property, to: AppleEvent.boolean(!shuffle))
        }
        track.shuffle = !(track.shuffle ?? false)
        current = track
        onChange?(track)
    }

    func toggleRepeat() {
        guard var track = current else { return }
        let player = track.player
        queue.async(qos: .userInitiated) {
            let property = AppleEvent.property(player.repeatProperty)
            guard let value = player.get(property) else { return }
            player.set(property, to: RepeatMode(value, player: player).next(for: player).descriptor(for: player))
        }
        track.repeatMode = (track.repeatMode ?? .off).next(for: player)
        current = track
        onChange?(track)
    }

    func seek(to seconds: Double) {
        guard var track = current else { return }
        let player = track.player
        queue.async(qos: .userInitiated) { [weak self] in
            player.set(AppleEvent.property("pPos"), to: NSAppleEventDescriptor(double: seconds))
            // Se vuelve a preguntar al terminar para no leer la posición antigua mientras el reproductor salta.
            DispatchQueue.main.async { self?.refreshDetails() }
        }
        track.position = seconds
        track.positionDate = Date()
        seekDate = track.positionDate
        current = track
        onChange?(track)
    }

    /// Las notificaciones no traen carátula ni posición fiables, así que se piden al reproductor.
    func refreshDetails() {
        guard let track = current else { return }
        let player = track.player
        let key = player.rawValue + track.title + track.artist
        let wantsArtwork = artworkKey != key
        queue.async { [weak self] in
            guard let details = Details(player: player, artwork: wantsArtwork) else { return }
            DispatchQueue.main.async {
                guard let self, var latest = self.current, latest.player == player,
                      latest.title == track.title, latest.artist == track.artist
                else { return }
                latest.duration = details.duration
                latest.position = details.position
                latest.positionDate = Date()
                latest.shuffle = details.shuffle
                latest.repeatMode = details.repeatMode
                self.current = latest
                self.onChange?(latest)
                if wantsArtwork, self.artworkKey != key {
                    self.artworkKey = key
                    self.loadArtwork(details.artwork)
                }
            }
        }
    }

    /// Solo la posición: es barato y mantiene la letra a tiempo aunque se salte desde el propio reproductor.
    func syncPosition() {
        guard let track = current, track.isPlaying else { return }
        let requested = Date()
        // Si el reproductor se ha cerrado el evento falla al momento, sin volver a abrirlo
        queue.async { [weak self] in
            guard let position = track.player.get(AppleEvent.property("pPos"))?.number else { return }
            DispatchQueue.main.async {
                guard let self, requested > self.seekDate, var latest = self.current, latest.player == track.player,
                      latest.title == track.title, latest.artist == track.artist
                else { return }
                let now = Date()
                // Un desfase pequeño es el propio retraso de la respuesta: corregirlo haría temblar la barra
                if let estimated = latest.position(at: now), abs(estimated - position) < 0.3 { return }
                latest.position = position
                latest.positionDate = now
                self.current = latest
                self.onChange?(latest)
            }
        }
    }

    /// Se decodifica fuera del hilo principal y ya reducida al tamaño al que se dibuja.
    private func loadArtwork(_ source: ArtworkSource) {
        let key = artworkKey
        let deliver: (Artwork?) -> Void = { [weak self] artwork in
            DispatchQueue.main.async {
                guard let self, self.artworkKey == key else { return }
                self.onArtwork?(artwork)
            }
        }
        switch source {
        case .none:
            onArtwork?(nil)
        case .data(let data):
            DispatchQueue.global(qos: .utility).async { deliver(Artwork(data: data)) }
        case .url(let url):
            onArtwork?(nil)
            Network.session.dataTask(with: url) { data, _, _ in
                deliver(data.flatMap(Artwork.init(data:)))
            }.resume()
        }
    }

    private func handle(_ info: [AnyHashable: Any]?, from player: Player) {
        let state = info?["Player State"] as? String
        if state == "Stopped" {
            if current?.player == player { update(nil) }
            return
        }
        var track = Track(
            player: player,
            title: info?["Name"] as? String ?? "",
            artist: info?["Artist"] as? String ?? "",
            isPlaying: state == "Playing"
        )
        // Si sigue la misma canción se conservan los datos para que la barra no se vacíe hasta el siguiente refresco.
        if let current, current.player == player, current.title == track.title, current.artist == track.artist {
            track.duration = current.duration
            track.position = current.position(at: Date())
            track.shuffle = current.shuffle
            track.repeatMode = current.repeatMode
        }
        // Spotify manda «Duration» y Música «Total Time», los dos en milisegundos
        if let milliseconds = (info?["Duration"] ?? info?["Total Time"]) as? NSNumber, milliseconds.doubleValue > 0 {
            track.duration = milliseconds.doubleValue / 1000
        }
        if let position = info?["Playback Position"] as? Double { track.position = position }
        update(track)
    }

    /// Las notificaciones solo llegan al cambiar algo, así que al arrancar se pregunta al reproductor.
    private func queryIfRunning(_ player: Player) {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: player.bundleID).isEmpty else { return }
        queue.async { [weak self] in
            guard player.get(AppleEvent.property("pPlS"))?.enumCodeValue == AppleEvent.code("kPSP") else { return }
            let track = AppleEvent.property("pTrk")
            guard let title = player.get(AppleEvent.property("pnam", of: track))?.text else { return }
            let artist = player.get(AppleEvent.property("pArt", of: track))?.text ?? ""
            DispatchQueue.main.async {
                self?.update(Track(player: player, title: title, artist: artist, isPlaying: true))
            }
        }
    }

    private func update(_ track: Track?) {
        current = track
        onChange?(track)
        if track == nil {
            artworkKey = nil
            onArtwork?(nil)
        } else {
            refreshDetails()
        }
    }
}

// MARK: - Batería

struct BatteryState: Equatable {
    var level: Int
    var pluggedIn: Bool
}

final class PowerMonitor {
    private static let changed = Notification.Name("IslaPowerChanged")
    var onChange: ((BatteryState?) -> Void)?

    func start() {
        NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { [weak self] _ in
            self?.onChange?(Self.read())
        }
        let source = IOPSNotificationCreateRunLoopSource({ _ in
            NotificationCenter.default.post(name: PowerMonitor.changed, object: nil)
        }, nil).takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        onChange?(Self.read())
    }

    private static func read() -> BatteryState? {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as Array
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let level = description[kIOPSCurrentCapacityKey] as? Int
            else { continue }
            let state = description[kIOPSPowerSourceStateKey] as? String
            return BatteryState(level: level, pluggedIn: state == kIOPSACPowerValue)
        }
        return nil
    }
}

// MARK: - Volumen

final class VolumeMonitor {
    var onChange: ((Float) -> Void)?
    var onOutputChange: ((AudioOutput) -> Void)?
    var onDevicesChange: (() -> Void)?
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var lastVolume: Float?

    private var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    private var muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )

    private lazy var volumeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self, let volume = self.effectiveVolume(), volume != self.lastVolume else { return }
        self.lastVolume = volume
        self.onChange?(volume)
    }

    func start() {
        var defaultDevice = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultDevice, .main) { [weak self] _, _ in
            guard let self else { return }
            self.bindDefaultDevice()
            if let output = AudioOutputs.output(for: self.device) { self.onOutputChange?(output) }
        }
        var devices = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, .main) { [weak self] _, _ in
            self?.onDevicesChange?()
        }
        bindDefaultDevice()
    }

    func adjust(by delta: Float) -> Bool {
        guard var volume = readVolume() else { return false }
        volume = min(max(volume + delta, 0), 1)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectSetPropertyData(device, &volumeAddress, 0, nil, size, &volume) == noErr else { return false }
        if isMuted == true {
            var unmuted = UInt32(0)
            size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &unmuted)
        }
        return true
    }

    func toggleMute() -> Bool {
        guard let muted = isMuted else { return false }
        var value: UInt32 = muted ? 0 : 1
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &value) == noErr
    }

    private func bindDefaultDevice() {
        if device != kAudioObjectUnknown {
            AudioObjectRemovePropertyListenerBlock(device, &volumeAddress, .main, volumeListener)
            AudioObjectRemovePropertyListenerBlock(device, &muteAddress, .main, volumeListener)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard device != kAudioObjectUnknown else { return }
        // Cambiar de altavoz o auriculares no debe mostrarse como un cambio de volumen
        lastVolume = effectiveVolume()
        if AudioObjectHasProperty(device, &volumeAddress) {
            AudioObjectAddPropertyListenerBlock(device, &volumeAddress, .main, volumeListener)
        }
        if AudioObjectHasProperty(device, &muteAddress) {
            AudioObjectAddPropertyListenerBlock(device, &muteAddress, .main, volumeListener)
        }
    }

    private var isMuted: Bool? {
        guard device != kAudioObjectUnknown, AudioObjectHasProperty(device, &muteAddress) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    private func effectiveVolume() -> Float? {
        isMuted == true ? 0 : readVolume()
    }

    private func readVolume() -> Float? {
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(device, &volumeAddress, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }
}

// MARK: - Salidas de audio

struct AudioOutput: Identifiable, Equatable {
    var id: AudioObjectID
    var name: String
    var transport: UInt32

    var symbol: String {
        let name = name.lowercased()
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            if name.contains("airpods max") { return "airpodsmax" }
            if name.contains("airpods pro") { return "airpodspro" }
            if name.contains("airpods") { return "airpods" }
            if name.contains("beats") { return "beats.headphones" }
            return name.contains("speaker") || name.contains("altavoz") ? "hifispeaker.fill" : "headphones"
        case kAudioDeviceTransportTypeAirPlay:
            return name.contains("homepod") ? "homepod.fill" : "airplayaudio"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "tv"
        case kAudioDeviceTransportTypeBuiltIn:
            if name.contains("auricular") || name.contains("headphone") { return "headphones" }
            return name.contains("macbook") ? "laptopcomputer" : "speaker.wave.2.fill"
        default:
            return "hifispeaker.fill"
        }
    }
}

enum AudioOutputs {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    /// Dispositivos que pueden sonar y que macOS ofrece como salida, por orden alfabético.
    static func all() -> [AudioOutput] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(output(for:)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func output(for device: AudioObjectID) -> AudioOutput? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return nil }

        // Los dispositivos ocultos o que no pueden ser la salida principal no se ofrecen
        var flag = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyIsHidden
        address.mScope = kAudioObjectPropertyScopeGlobal
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &flag) == noErr, flag != 0 { return nil }
        address.mSelector = kAudioDevicePropertyDeviceCanBeDefaultDevice
        address.mScope = kAudioDevicePropertyScopeOutput
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &flag) == noErr, flag == 0 { return nil }

        address.mSelector = kAudioObjectPropertyName
        address.mScope = kAudioObjectPropertyScopeGlobal
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let label = name?.takeRetainedValue() as String?, !label.hasPrefix("CADefaultDeviceAggregate")
        else { return nil }

        address.mSelector = kAudioDevicePropertyTransportType
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        return AudioOutput(id: device, name: label, transport: transport)
    }

    static var defaultID: AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device)
        return device
    }

    static func select(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = device
        let size = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectSetPropertyData(system, &address, 0, nil, size, &device) == noErr
    }
}

// MARK: - Bloqueo

/// Avisa cuando el Mac se bloquea o se apaga la pantalla (al pulsar el botón de encendido,
/// por ejemplo), para que la isla no se vea mientras tanto.
final class ScreenLockMonitor {
    /// true mientras la isla debe estar oculta.
    var onChange: ((Bool) -> Void)?
    private var locked = false
    private var displaysAsleep = false
    private var hidden = false
    private var check: Timer?

    func start() {
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, "com.apple.screenIsLocked") { $0.setLocked(true) }
        observe(distributed, "com.apple.screenIsUnlocked") { $0.setLocked(false) }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification.rawValue) { $0.displaysAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification.rawValue) { $0.displaysAsleep = false }
        if Self.sessionIsLocked() { setLocked(true) }
        update()
    }

    private func observe(_ center: NotificationCenter, _ name: String, _ change: @escaping (ScreenLockMonitor) -> Void) {
        center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            change(self)
            self.update()
        }
    }

    private func update() {
        updateCheck()
        let value = locked || displaysAsleep
        guard value != hidden else { return }
        hidden = value
        onChange?(value)
    }

    private func setLocked(_ value: Bool) {
        locked = value
    }

    /// Por si se pierde el aviso de desbloqueo: la isla no debe quedarse escondida.
    /// Solo con la pantalla encendida, que es cuando se puede desbloquear: bloqueado toda la noche
    /// con la pantalla apagada no despierta a la app.
    private func updateCheck() {
        let needed = locked && !displaysAsleep
        guard needed != (check != nil) else { return }
        check?.invalidate()
        check = nil
        guard needed else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, !Self.sessionIsLocked() else { return }
            self.setLocked(false)
            self.update()
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        check = timer
    }

    private static func sessionIsLocked() -> Bool {
        let info = CGSessionCopyCurrentDictionary() as NSDictionary?
        return info?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
