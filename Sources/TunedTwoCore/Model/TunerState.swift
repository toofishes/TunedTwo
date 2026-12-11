//
//  TunerState.swift
//  TunedTwo
//
//  Observable application state that drives the SwiftUI views.
//
//  MainActor-isolated: the tuner session (a background actor) feeds updates
//  into this class exclusively through the awaited ``TunerEventSink``
//  methods, so UI-owned state is only ever mutated on the main thread.
//

import CNrsc5
import Collections
import Combine
import Foundation

@Observable
public final class ProgramState {
    public var available: Bool = false
    public var serviceName: String = ""

    public var title: String = ""
    public var artist: String = ""
    public var album: String = ""
    public var genre: String = ""

    public var showCover: Bool = false
    public var coverLotID: Int = -1
    public var programLotID: Int = -1

    public var bitsPerSecond: Int = 0
    public var crcErrors: Int = 0

    func clear() {
        available = false
        serviceName = ""
        title = ""
        artist = ""
        album = ""
        genre = ""
        showCover = false
        coverLotID = -1
        programLotID = -1
        bitsPerSecond = 0
        crcErrors = 0
    }
}

private class BPSTracker {
    private var byteCount: Int = 0
    private var receiveCount: Int = 0
    public private(set) var bitsPerSecond: Int = 0

    func calculateBPS(size: Int) -> Bool {
        byteCount += size
        receiveCount += 1
        if receiveCount >= 64 || bitsPerSecond == 0 {
            bitsPerSecond =
                byteCount * 8 * Int(NRSC5_SAMPLE_RATE_AUDIO) / Int(NRSC5_AUDIO_FRAME_SAMPLES) / receiveCount
            byteCount = 0
            receiveCount = 0
            return true
        }
        return false
    }

    func clear() {
        byteCount = 0
        receiveCount = 0
        bitsPerSecond = 0
    }
}

@MainActor
@Observable
public final class TunerState {
    private static let allowedProgramCount: Int = 5

    /// Frequency in MHz when using an RTL-SDR.
    public var frequencyMHz: Double = 103.5

    /// US FM broadcast band (MHz).
    public static let frequencyRangeMHz: ClosedRange<Double> = 87.9...107.9

    /// Clamps to the FM band and snaps to the 0.1-offset 0.2 MHz channel
    /// grid (87.9, 88.1, … 107.9).
    public static func snappedFrequencyMHz(_ mhz: Double) -> Double {
        let clamped = min(max(mhz, frequencyRangeMHz.lowerBound), frequencyRangeMHz.upperBound)
        let shifted = (clamped - 0.1) * 5.0
        return (shifted.rounded(.toNearestOrEven) * 0.2) + 0.1
    }

    /// Set when the current session is playing from `TUNEDTWO_SAMPLE_FILE`.
    public var isSampleFile: Bool = false

    /// The resolved path of the sample file being played, if any.
    public var sampleFilePath: String? = nil

    /// Selected HD Radio program (0 = HD1, 7 = HD8).
    public var currentProgram: Int = 0

    public var isPlaying: Bool = false

    public var status: String = "Ready"

    public var stationCountry: String = ""
    public var stationID: Int = -1
    public var stationLocation: Location?
    public var stationName: String = ""
    public var stationSlogan: String = ""
    public var stationMessage: String = ""

    private var bpsTrackers: [BPSTracker] = (0..<allowedProgramCount).map { _ in BPSTracker() }
    public var programStates: [ProgramState] = (0..<allowedProgramCount).map { _ in ProgramState() }

    public var currentProgramState: ProgramState {
        programStates[currentProgram]
    }

    public var merLower: Float = 0
    public var merUpper: Float = 0
    public var ber: Float = 0

    public var frequencyHz: Float? {
        return Float(frequencyMHz * 1_000_000)
    }

    public var traffic = TrafficMap()
    public var weather = WeatherMap()

    public var lotCache: [Int: TunerLotFile] = [:]

    /// Insertion order used to evict the oldest image LOT entries.
    private var lotCacheOrder: OrderedSet<Int> = []
    /// Maximum number of image LOT files to retain. Without a cap the cache
    /// grows forever as stations broadcast new cover art / logos.
    private let maxLotCacheSize = 200

    public var logEntries: Deque<LogEvent> = Deque()
    public var eventCounts: [String: Int] = .init()
    private let maxLogEntries = 10000

    public init() {}

    /// Stores an image LOT file and evicts the oldest entries once the cache
    /// grows past ``maxLotCacheSize``. Currently referenced artwork is protected
    /// so the on-screen images do not disappear prematurely.
    private func cacheLotFile(_ file: TunerLotFile) {
        lotCache[file.lotID] = file
        lotCacheOrder.remove(file.lotID)
        lotCacheOrder.append(file.lotID)
        pruneLotCache()
    }

    private func pruneLotCache() {
        guard lotCache.count > maxLotCacheSize else { return }

        let referencedIDs = programStates.reduce(into: Set<Int>()) { ids, program in
            if program.coverLotID > 0 { ids.insert(program.coverLotID) }
            if program.programLotID > 0 { ids.insert(program.programLotID) }
        }

        while lotCache.count > maxLotCacheSize, let oldest = lotCacheOrder.first {
            if referencedIDs.contains(oldest) {
                // Protect artwork that is still on screen, but move it to the
                // end of the LRU so it can be evicted once it is no longer
                // referenced. If every remaining entry is referenced, stop
                // pruning and allow the cache to briefly exceed the limit.
                lotCacheOrder.remove(oldest)
                lotCacheOrder.append(oldest)
                break
            }
            lotCache.removeValue(forKey: oldest)
            lotCacheOrder.remove(oldest)
        }
    }

    public func clearForFrequencyChange() {
        stationCountry = ""
        stationID = -1
        stationLocation = nil
        stationName = ""
        stationSlogan = ""
        stationMessage = ""

        programStates.forEach { $0.clear() }
        bpsTrackers.forEach { $0.clear() }

        merLower = 0
        merUpper = 0
        ber = 0

        lotCache.removeAll()
        lotCacheOrder.removeAll()
    }
}

// MARK: - TunerEventSink

extension TunerState: TunerEventSink {
    public func tunerSessionDidEmit(_ event: TunerEvent) async {
        recordEventCount(event.caseName)
        switch event {
        case .started:
            isPlaying = true
            status = "Playing"
        case .stopped:
            isPlaying = false
            status = "Stopped"
        case .failed(let message):
            isPlaying = false
            status = "Error: \(message)"
            appendLog(
                LogEvent(
                    title: "Tuner Failed",
                    description: message,
                    systemImage: "exclamationmark.triangle.fill",
                    tintColor: .red))
        case .audioOutputRouteChanged:
            status = "Audio output changed"
            appendLog(
                LogEvent(
                    title: "Audio Output Changed",
                    description: "The system audio output device changed.",
                    systemImage: "hifispeaker",
                    tintColor: .orange))
        case .audioOutputInterrupted:
            status = "Audio paused for sleep"
            appendLog(
                LogEvent(
                    title: "Audio Interrupted",
                    description: "Playback was paused because the system is going to sleep.",
                    systemImage: "moon.fill",
                    tintColor: .orange))
        case .audioOutputResumed:
            status = "Playing"
            appendLog(
                LogEvent(
                    title: "Audio Resumed",
                    description: "Playback is resuming after the system awoke from sleep.",
                    systemImage: "hifispeaker.fill",
                    tintColor: .green))
        case .audioOutputFailed(let message):
            status = "Audio error: \(message)"
            appendLog(
                LogEvent(
                    title: "Audio Error",
                    description: message,
                    systemImage: "exclamationmark.triangle.fill",
                    tintColor: .red))
        case .lostDevice:
            status = "Lost device"
            isPlaying = false
            appendLog(
                LogEvent(
                    title: "Lost Device",
                    description: "The tuner device was disconnected.",
                    systemImage: "exclamationmark.triangle.fill",
                    tintColor: .red))
        case .agc(let gainDB, let peakDBFS, let isFinal):
            if isFinal {
                let oneDecimalFormat = FloatingPointFormatStyle<Float>.number.precision(.fractionLength(1))
                appendLog(
                    LogEvent(
                        title: "AGC",
                        description:
                            "Gain \(gainDB.formatted(oneDecimalFormat)) dB, Peak \(peakDBFS.formatted(oneDecimalFormat)) dBFS",
                        systemImage: "chart.line.uptrend.xyaxis", tintColor: .orange))
            }
        case .syncAchieved(let freqOffset, let psmi, let pli, let hppi, let aabi, let rdbi):
            status = "Synchronized"
            appendLog(
                LogEvent(
                    title: "Synchronized",
                    description:
                        "Frequency offset \(freqOffset.formatted(.number.precision(.fractionLength(0)))) Hz, Primary service mode \(psmi), PLI \(pli), HPPI \(hppi), AABI \(aabi), RDBI \(rdbi)",
                    systemImage: "arrow.trianglehead.2.clockwise.rotate.90", tintColor: .blue))
        case .lostSync:
            status = "Lost synchronization"
            appendLog(
                LogEvent(
                    title: "Lost Synchronization",
                    description: "The tuner lost synchronization with the radio signal.",
                    systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90",
                    tintColor: .red))
        case .mer(let lower, let upper):
            merLower = lower
            merUpper = upper
        case .ber(let cber):
            ber = cber
        case .hdc(let program, let size, let flags):
            if flags & UInt(NRSC5_PKT_FLAGS_CRC_ERROR) != 0 {
                programStates[program].crcErrors += 1
            }
            if bpsTrackers[program].calculateBPS(size: size) {
                programStates[program].bitsPerSecond = bpsTrackers[program].bitsPerSecond
            }
        case .stationName(let name):
            stationName = name
            appendLog(
                LogEvent(
                    title: "Station Name", description: name, systemImage: "dot.radiowaves.right",
                    tintColor: .blue))
        case .stationSlogan(let slogan):
            stationSlogan = slogan
            appendLog(
                LogEvent(
                    title: "Station Slogan", description: slogan,
                    systemImage: "message.fill", tintColor: .blue))
        case .stationMessage(let message):
            stationMessage = message
            appendLog(
                LogEvent(
                    title: "Station Message", description: message,
                    systemImage: "message.fill", tintColor: .blue))
        case .stationID(let countryCode, let fccFacilityID):
            stationCountry = countryCode
            stationID = fccFacilityID
            appendLog(
                LogEvent(
                    title: "Station ID", description: "Country \(countryCode) ID \(fccFacilityID)",
                    systemImage: "dot.radiowaves.right", tintColor: .blue))
        case .stationLocation(let location):
            stationLocation = location
            break
        case .emergencyAlert(let message, _, let category1, let category2, _, _):
            appendLog(
                LogEvent(
                    title: "Emergency Alert",
                    description: "\(message)\nCategory 1: \(category1), Category 2: \(category2)",
                    systemImage: "light.beacon.min.fill", tintColor: .red))
            break
        case .id3(let program, let id3):
            let ps = programStates[program]
            ps.title = id3.title
            ps.artist = id3.artist
            ps.album = id3.album
            ps.genre = id3.genre
            ps.showCover = id3.showCover
            ps.coverLotID = id3.lotID
        case .lot(let file, let service, let component):
            let isImage = file.mime == NRSC5_MIME_JPEG || file.mime == NRSC5_MIME_PNG
            if isImage {
                cacheLotFile(file)
            }
            let mimeName = nameForNRSC5MIMEType(file.mime)

            var compMimeName = "Unknown"
            if let component {
                switch component {
                case .data(_, _, _, _, let mime):
                    compMimeName = nameForNRSC5MIMEType(mime)
                    if mime == NRSC5_MIME_PRIMARY_IMAGE && isImage {
                        cacheLotFile(file)
                    } else if mime == NRSC5_MIME_STATION_LOGO && isImage {
                        cacheLotFile(file)
                        if let ac = service?.audioComponent, case .audio(_, let port, _, _) = ac {
                            programStates[Int(port)].programLotID = file.lotID
                        }
                    } else if mime == NRSC5_MIME_TTN_STM_TRAFFIC {
                        if isImage {
                            traffic.processImageFile(name: file.name, data: file.data)
                        } else {
                            traffic.processConfigFile(data: file.data)
                        }
                    } else if mime == NRSC5_MIME_TTN_STM_WEATHER {
                        if isImage {
                            weather.processImageFile(name: file.name, data: file.data)
                        } else {
                            weather.processConfigFile(data: file.data)
                        }
                    }
                case .audio(_, _, _, let mime):
                    compMimeName = nameForNRSC5MIMEType(mime)
                case .unknown:
                    compMimeName = "Unknown"
                }
            }

            let serviceDesc =
                service.map { "type=\($0.type) #\($0.number) \($0.name) (\($0.components.count) components)" }
                ?? "None"

            let componentDesc: String
            if let component {
                switch component {
                case .data(let cid, let port, let serviceDataType, let aasType, _):
                    componentDesc = "data id=\(cid) port=\(port) sdt=\(serviceDataType) aas=\(aasType)"
                case .audio(let cid, let port, let programType, _):
                    componentDesc = "audio id=\(cid) port=\(port) programType=\(programType)"
                case .unknown(let cid):
                    componentDesc = "unknown id=\(cid)"
                }
            } else {
                componentDesc = "None"
            }

            appendLog(
                LogEvent(
                    title: "LOT File - \(mimeName), \(compMimeName)",
                    description:
                        "ID: \(file.lotID), File: \(file.name), Size: \(file.data.count), MIME: \(mimeName), Expires: \(file.expiry?.formatted(date: .numeric, time: .shortened) ?? "N/A"), Service: \(serviceDesc), Component: \(componentDesc), Component MIME: \(compMimeName)",
                    systemImage: "checkmark.icloud.fill", tintColor: .blue))
        case .hereImage(let image):
            switch image.type {
            case .traffic:
                traffic.processHereImageFile(hereImage: image)
            case .weather:
                weather.processHereImageFile(hereImage: image)
            case .unknown:
                break
            }
            let typeStr =
                switch image.type {
                case .traffic:
                    "Traffic"
                case .weather:
                    "Weather"
                case .unknown:
                    "Unknown"
                }
            let coordinateFormat = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(4))
            let first = image.boundingBox.0
            let second = image.boundingBox.1
            let latitude1 = first.latitude.formatted(coordinateFormat)
            let longitude1 = first.longitude.formatted(coordinateFormat)
            let latitude2 = second.latitude.formatted(coordinateFormat)
            let longitude2 = second.longitude.formatted(coordinateFormat)
            let bounds = "(\(latitude1), \(longitude1)) to (\(latitude2), \(longitude2))"
            appendLog(
                LogEvent(
                    title: "HERE Image - \(typeStr)",
                    description:
                        "File: \(image.name), Size: \(image.data.count), Sequence: \(image.sequence), N1: \(image.n1), N2: \(image.n2) Time: \(image.time?.formatted(date: .numeric, time: .shortened) ?? "N/A"), Bounds: \(bounds)",
                    systemImage: "photo", tintColor: .blue))
        case .audioService(
            let program, let access, let type, let codecMode, let blendControl, let gain, let delay, let latency):
            programStates[program].available = true
            appendLog(
                LogEvent(
                    title: "Audio Service",
                    description:
                        "Program \(program), Access \(access), Type \(type), Codec \(codecMode), Blend \(blendControl), Gain \(gain), Delay \(delay), Latency \(latency)",
                    systemImage: "speaker.wave.2.fill", tintColor: .blue))
        case .audioServiceDescriptor(let desc):
            programStates[desc.program].available = true
            appendLog(
                LogEvent(
                    title: "Audio Service Descriptor",
                    description:
                        "Program \(desc.program), Access \(desc.access), Type \(desc.type), SoundExp \(desc.soundExp)",
                    systemImage: "waveform",
                    tintColor: .blue))
        case .dataServiceDescriptor(let desc):
            appendLog(
                LogEvent(
                    title: "Data Service Descriptor",
                    description:
                        "Access \(desc.access), Type \(desc.type), MIME \(nameForDSDMIMEType(desc.mimeType))",
                    systemImage: "waveform",
                    tintColor: .purple))
        case .exciterInfo(let info, let importerConnected):
            appendLog(
                LogEvent(
                    title: "Exciter Info",
                    description:
                        "Manufacturer \(info.manufacturerID), Core \(info.coreVersionString) (\(info.coreStatus)), Manufacturer \(info.manufacturerVersionString) (\(info.manufacturerStatus)), Importer \(importerConnected)",
                    systemImage: "antenna.radiowaves.left.and.right", tintColor: .green))
        case .importerInfo(let info):
            appendLog(
                LogEvent(
                    title: "Importer Info",
                    description:
                        "Manufacturer \(info.manufacturerID), Core \(info.coreVersionString) (\(info.coreStatus)), Manufacturer \(info.manufacturerVersionString) (\(info.manufacturerStatus))",
                    systemImage: "arrow.down.circle.fill", tintColor: .green))
        case .leapSecondOffset(let pendingOffset, let currentOffset, let pendingALFN):
            appendLog(
                LogEvent(
                    title: "Leap Second Offset",
                    description: "Pending \(pendingOffset)s, Current \(currentOffset)s, ALFN \(pendingALFN)",
                    systemImage: "clock", tintColor: .orange))
        case .localTime(let utcOffsetMinutes, let dstRegional, let dstLocal, let dstSchedule):
            appendLog(
                LogEvent(
                    title: "Local Time",
                    description:
                        "UTC Offset \(utcOffsetMinutes) min, Regional DST \(dstRegional), Local DST \(dstLocal), Schedule \(dstSchedule)",
                    systemImage: "clock.badge.checkmark", tintColor: .orange))
        case .sig(let services):
            for service in services {
                if case .audio(_, let port, _, _) = service.audioComponent {
                    programStates[Int(port)].serviceName = service.name
                }
            }
            let list = services.map { "#\($0.number) \($0.name) (\($0.components.count) components)" }.joined(
                separator: ", ")
            appendLog(
                LogEvent(
                    title: "SIG", description: "Services: \(list)",
                    systemImage: "antenna.radiowaves.left.and.right", tintColor: .purple))
        default:
            // Newly-added nrsc5 events are forwarded to the sink but not yet displayed in the UI.
            break
        }
    }
}

// MARK: - Logging helpers

@MainActor
extension TunerState {
    /// Accumulates an event count. Counts are batched and only flushed to the
    /// observable `eventCounts` while the log view is visible, to avoid SwiftUI
    /// redraws for every event.
    fileprivate func recordEventCount(_ name: String) {
        eventCounts[name, default: 0] += 1
    }

    /// Buffers a log entry. Entries are always captured, but are only flushed to
    /// the observable `logEntries` while the log view is visible or when the
    /// pending buffer reaches a fraction of the total limit.
    fileprivate func appendLog(_ event: LogEvent) {
        logEntries.append(event)
        let overflow = logEntries.count - maxLogEntries
        if overflow > 0 {
            logEntries.removeFirst(overflow)
        }
    }
}
