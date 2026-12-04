import AppKit
import AudioToolbox
import CoreAudio
import IOKit.ps
import os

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

    /// El reproductor contesta en milisegundos: si tarda más, el envío se ha quedado colgado.
    /// Antes se esperaba 30 s y, como todo pasa por una cola, cada botón quedaba detrás de esas esperas.
    private static let queryTimeout: TimeInterval = 3
    private static let commandTimeout: TimeInterval = 2

    /// Envía un Apple Event directo y anota si el canal responde. Bloquea: solo desde las colas del monitor.
    private func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) -> Result<NSAppleEventDescriptor, AppleEventError> {
        let result = AppleEvent.send(event, timeout: timeout)
        switch result {
        case .success:
            directLink.withLock { $0 = true }
        case .failure(let error):
            if error.answered {
                directLink.withLock { $0 = true }
            } else if error.unresponsive {
                directLink.withLock { $0 = false }
            }
        }
        return result
    }

    fileprivate func get(_ specifier: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let event = AppleEvent.make("core", "getd", to: bundleID)
        event.setParam(specifier, forKeyword: AppleEvent.code("----"))
        return try? send(event, timeout: Self.queryTimeout).get()
    }

    private func set(_ specifier: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) -> AppleEventError? {
        let event = AppleEvent.make("core", "setd", to: bundleID)
        event.setParam(specifier, forKeyword: AppleEvent.code("----"))
        event.setParam(value, forKeyword: AppleEvent.code("data"))
        return failure(of: send(event, timeout: Self.commandTimeout))
    }

    private func command(_ id: String) -> AppleEventError? {
        failure(of: send(AppleEvent.make(suite, id, to: bundleID), timeout: Self.commandTimeout))
    }

    private func failure(of result: Result<NSAppleEventDescriptor, AppleEventError>) -> AppleEventError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    /// Una orden de los botones o los gestos. Bloquea: solo desde la cola de órdenes.
    fileprivate func run(_ action: PlayerAction) {
        if directLink.withLock({ $0 }) {
            guard let error = perform(action), error.unresponsive else { return }
            // Saltar de canción no se reintenta: si el evento llegase tarde, saltaría dos
            guard action.isRepeatable else { return }
        }
        Osascript.run(script(for: action))
    }

    /// nil si el reproductor la ha atendido.
    private func perform(_ action: PlayerAction) -> AppleEventError? {
        switch action {
        case .play: return command("Play")
        case .pause: return command("Paus")
        case .next: return command("Next")
        case .previous: return command("Prev")
        case .shuffle(let on): return set(AppleEvent.property(shuffleProperty), to: AppleEvent.boolean(on))
        case .repeatMode(let mode): return set(AppleEvent.property(repeatProperty), to: mode.descriptor(for: self))
        case .seek(let seconds): return set(AppleEvent.property("pPos"), to: NSAppleEventDescriptor(double: seconds))
        }
    }

    /// La misma orden en AppleScript, para osascript. No abre el reproductor si se ha cerrado.
    private func script(for action: PlayerAction) -> String {
        let order: String
        switch action {
        case .play: order = "play"
        case .pause: order = "pause"
        case .next: order = "next track"
        case .previous: order = "previous track"
        case .shuffle(let on):
            order = (self == .spotify ? "set shuffling to " : "set shuffle enabled to ") + (on ? "true" : "false")
        case .repeatMode(let mode):
            switch self {
            case .spotify: order = "set repeating to " + (mode == .off ? "false" : "true")
            case .music: order = "set song repeat to " + (mode == .one ? "one" : mode == .all ? "all" : "off")
            }
        case .seek(let seconds):
            order = String(format: "set player position to %.2f", seconds)
        }
        return "if application \"\(rawValue)\" is running then tell application \"\(rawValue)\" to \(order)"
    }
}

/// Si los Apple Events directos de Isla obtienen respuesta. A veces se quedan colgados dentro de la app:
/// cada envío esperaba sin llegar al reproductor hasta reiniciarla. Entonces las órdenes van por osascript,
/// que es un proceso nuevo cada vez, y las consultas siguen probando el camino directo hasta que vuelva a contestar.
private let directLink = OSAllocatedUnfairLock(initialState: true)

/// AppleScript en un proceso aparte. Cuesta más que un Apple Event directo, así que solo es el respaldo
/// de las órdenes: cada vez parte de cero y no le afecta que los eventos de la app se hayan quedado colgados.
private enum Osascript {
    static func run(_ source: String, timeout: TimeInterval = 10) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut { process.terminate() }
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
    /// «spotify:track:…»: con él se encuentra la portada aunque no haya permiso para preguntar a Spotify.
    var spotifyID: String?

    func position(at date: Date) -> Double? {
        guard let position else { return nil }
        let elapsed = isPlaying ? date.timeIntervalSince(positionDate) : 0
        return min(position + elapsed, duration ?? .greatestFiniteMagnitude)
    }
}

/// Lo que se le pide al reproductor desde la isla. Reproducir, pausar y los modos se piden con su valor final
/// y no como «cambia»: así repetir una orden que no llegó a contestar no la deshace.
enum PlayerAction {
    case play, pause, next, previous
    case shuffle(Bool)
    case repeatMode(RepeatMode)
    case seek(Double)

    /// Hacerla dos veces deja lo mismo que una.
    var isRepeatable: Bool {
        switch self {
        case .next, .previous: return false
        default: return true
        }
    }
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
            if let link = player.get(AppleEvent.property("aUrl", of: track))?.text, let url = ArtworkLookup.secure(link) {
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
    /// Las consultas van en una cola en segundo plano: llegan en orden y el hilo principal nunca espera,
    /// ni siquiera mientras macOS pide permiso para controlar el reproductor.
    private let queue = DispatchQueue(label: "io.github.mediiinaaa.isla.player", qos: .utility)
    /// Los botones van en otra: una consulta lenta no debe retrasar la orden que da el usuario.
    private let commands = DispatchQueue(label: "io.github.mediiinaaa.isla.commands", qos: .userInitiated)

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

    private func run(_ action: PlayerAction, on player: Player, then completion: (() -> Void)? = nil) {
        commands.async {
            player.run(action)
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    func togglePlayback() {
        guard let track = current else { return }
        run(track.isPlaying ? .pause : .play, on: track.player)
    }

    func nextTrack() {
        guard let player = current?.player else { return }
        run(.next, on: player)
    }

    func previousTrack() {
        guard let player = current?.player else { return }
        run(.previous, on: player)
    }

    /// Se pide el valor que muestra la isla al pulsar, el mismo que ve el usuario.
    func toggleShuffle() {
        guard var track = current else { return }
        let shuffle = !(track.shuffle ?? false)
        run(.shuffle(shuffle), on: track.player)
        track.shuffle = shuffle
        current = track
        onChange?(track)
    }

    func toggleRepeat() {
        guard var track = current else { return }
        let mode = (track.repeatMode ?? .off).next(for: track.player)
        run(.repeatMode(mode), on: track.player)
        track.repeatMode = mode
        current = track
        onChange?(track)
    }

    func seek(to seconds: Double) {
        guard var track = current else { return }
        // Se vuelve a preguntar al terminar para no leer la posición antigua mientras el reproductor salta.
        run(.seek(seconds), on: track.player) { [weak self] in self?.refreshDetails() }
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
            let details = Details(player: player, artwork: wantsArtwork)
            DispatchQueue.main.async {
                guard let self, var latest = self.current, latest.player == player,
                      latest.title == track.title, latest.artist == track.artist
                else { return }
                if let details {
                    latest.duration = details.duration
                    latest.position = details.position
                    latest.positionDate = Date()
                    latest.shuffle = details.shuffle
                    latest.repeatMode = details.repeatMode
                    self.current = latest
                    self.onChange?(latest)
                }
                // Aunque el reproductor no responda (sin permiso, por ejemplo) se busca la portada por otra vía
                if wantsArtwork, self.artworkKey != key {
                    self.artworkKey = key
                    self.loadArtwork(details?.artwork ?? .none, for: latest)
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
    /// Si el reproductor no la da, se busca en Spotify por el ID de la canción o en el catálogo de Apple.
    private func loadArtwork(_ source: ArtworkSource, for track: Track) {
        let key = artworkKey
        // Mientras llega la nueva no debe verse la de la canción anterior
        if case .data = source {} else { onArtwork?(nil) }
        Task { @MainActor [weak self] in
            let artwork = await Task.detached(priority: .utility) { await ArtworkLookup.resolve(source, for: track) }.value
            guard let self, self.artworkKey == key else { return }
            self.onArtwork?(artwork)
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
        if player == .spotify { track.spotifyID = info?["Track ID"] as? String }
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
            let id = player == .spotify ? player.get(AppleEvent.property("ID  ", of: track))?.text : nil
            DispatchQueue.main.async {
                self?.update(Track(player: player, title: title, artist: artist, isPlaying: true, spotifyID: id))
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

/// Portadas que el reproductor no da: Spotify las ofrece por oEmbed con el ID de la canción, sin cuenta,
/// y las canciones de Apple Music que no están en la biblioteca no la dan por AppleScript.
enum ArtworkLookup {
    /// Spotify da a veces el enlace con «http», que macOS bloquea; el servidor sirve lo mismo por https.
    static func secure(_ link: String) -> URL? {
        guard var components = URLComponents(string: link),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return nil }
        components.scheme = "https"
        return components.url
    }

    static func download(_ url: URL) async -> Artwork? {
        guard let (data, response) = try? await Network.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return Artwork(data: data)
    }

    /// Fuera del hilo principal: decodificar y descargar no debe frenar la interfaz.
    fileprivate static func resolve(_ source: ArtworkSource, for track: Track) async -> Artwork? {
        var artwork: Artwork?
        switch source {
        case .data(let data): artwork = Artwork(data: data)
        case .url(let url): artwork = await download(url)
        case .none: break
        }
        if artwork == nil, let url = await fallback(for: track) { artwork = await download(url) }
        return artwork
    }

    static func fallback(for track: Track) async -> URL? {
        switch track.player {
        case .spotify: return await spotify(id: track.spotifyID)
        case .music: return await apple(title: track.title, artist: track.artist)
        }
    }

    private static func spotify(id: String?) async -> URL? {
        // Los archivos locales y los anuncios no tienen portada en Spotify
        guard let id, id.hasPrefix("spotify:"), !id.hasPrefix("spotify:local:"), !id.hasPrefix("spotify:ad:"),
              var components = URLComponents(string: "https://open.spotify.com/oembed")
        else { return nil }
        components.queryItems = [URLQueryItem(name: "url", value: id)]
        struct Embed: Decodable { var thumbnail_url: String? }
        guard let url = components.url,
              let (data, response) = try? await Network.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let link = (try? JSONDecoder().decode(Embed.self, from: data))?.thumbnail_url
        else { return nil }
        return secure(link)
    }

    private static func apple(title: String, artist: String) async -> URL? {
        guard !title.isEmpty, var components = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "term", value: artist.isEmpty ? title : "\(title) \(artist)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "5"),
            URLQueryItem(name: "country", value: Locale.current.region?.identifier ?? "US"),
        ]
        struct Results: Decodable {
            struct Item: Decodable {
                var trackName: String?
                var artistName: String?
                var artworkUrl100: String?
            }
            var results: [Item]
        }
        guard let url = components.url,
              let (data, response) = try? await Network.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let items = (try? JSONDecoder().decode(Results.self, from: data))?.results
        else { return nil }
        // Mejor la que coincide en título y artista; si no, la primera que dé el catálogo
        func same(_ a: String?, _ b: String) -> Bool { a?.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        let item = items.first { same($0.trackName, title) && (artist.isEmpty || same($0.artistName, artist)) }
            ?? items.first { same($0.trackName, title) } ?? items.first
        // La miniatura de 100 px se puede pedir mayor cambiando su tamaño en el enlace
        guard let link = item?.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "256x256bb") else { return nil }
        return secure(link)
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
