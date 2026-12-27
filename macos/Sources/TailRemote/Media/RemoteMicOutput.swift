import AudioToolbox
import CoreAudio
import Foundation
import os
import OSLog

enum RemoteMicPacket {
    static let stopTag: UInt8 = 0x07
    static let audioTag: UInt8 = 0x08
    static let headerSize = 5
    static let maxSamplesPerPacket = 4096

    enum Decoded: Equatable {
        case stop
        case audio(seq: UInt16, sampleRate: Int, samples: [Int16])
    }

    static func decode(pointer: UnsafeRawPointer, count: Int) -> Decoded? {
        guard count >= 1 else { return nil }
        let base = pointer.assumingMemoryBound(to: UInt8.self)
        let tag = base[0]
        if tag == stopTag {
            return .stop
        }
        guard tag == audioTag, count >= headerSize else { return nil }
        let sampleRate = Int(UInt16(base[3]) | (UInt16(base[4]) << 8))
        guard (8_000...48_000).contains(sampleRate) else { return nil }
        let pcmBytes = count - headerSize
        guard pcmBytes > 0, pcmBytes % 2 == 0 else { return nil }
        let sampleCount = pcmBytes / 2
        guard sampleCount <= maxSamplesPerPacket else { return nil }
        let seq = UInt16(base[1]) | (UInt16(base[2]) << 8)
        var samples = [Int16](repeating: 0, count: sampleCount)
        samples.withUnsafeMutableBytes { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: headerSize), count: pcmBytes))
        }
        return .audio(seq: seq, sampleRate: sampleRate, samples: samples)
    }

    static func decode(_ data: Data) -> Decoded? {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return decode(pointer: base, count: raw.count)
        }
    }
}

struct RemoteMicDevice: Equatable, Sendable {
    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Int
    let isVirtual: Bool

    var priorityScore: Int {
        let lower = name.lowercased()
        if lower.contains("blackhole") { return 100 }
        if lower.contains("yosei microphone") || (lower.contains("yosei") && lower.contains("mic")) { return 90 }
        if lower.contains("vb-cable") || lower.contains("soundflower") || lower.contains("loopback") { return 85 }
        if lower.contains("jump desktop microphone") { return 80 }
        if lower.contains("microphone") || lower.contains("mic") { return 70 }
        if lower.contains("audio") || lower.contains("speaker") || name.contains("扬声器") { return 10 }
        return 50
    }

    var dictionary: [String: Any] {
        [
            "uid": uid,
            "name": name,
            "channels": outputChannels,
            "sampleRate": sampleRate
        ]
    }
}

/// Lock-protected mono Float32 ring buffer with linear resampling to the output device rate.
final class RemoteMicRingBuffer: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var buffer: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private let capacity: Int
    private let startThreshold: Int
    private let maxBuffered: Int
    private var started = false
    private var srcFrac: Double = 0
    private var lastSample: Float = 0

    let outputSampleRate: Double

    init(outputSampleRate: Double, capacityMs: Int = 400, startThresholdMs: Int = 60, maxBufferedMs: Int = 180) {
        let rate = max(8_000, outputSampleRate)
        self.outputSampleRate = rate
        self.capacity = max(4_096, Int(rate * Double(capacityMs) / 1000.0))
        self.startThreshold = max(256, Int(rate * Double(startThresholdMs) / 1000.0))
        self.maxBuffered = max(self.startThreshold * 2, min(self.capacity - 1, Int(rate * Double(maxBufferedMs) / 1000.0)))
        self.buffer = [Float](repeating: 0, count: self.capacity)
    }

    func reset() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        started = false
        srcFrac = 0
        lastSample = 0
        os_unfair_lock_unlock(&lock)
    }

    func enqueue(samples: UnsafePointer<Int16>, sampleCount: Int, inputSampleRate: Int) {
        guard sampleCount > 0, inputSampleRate >= 8_000 else { return }
        let ratio = outputSampleRate / Double(inputSampleRate)
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        let estimatedOut = Int(ceil(Double(sampleCount) * ratio)) + 2
        if estimatedOut >= capacity {
            readIndex = 0
            writeIndex = 0
            count = 0
            started = false
            srcFrac = 0
        }

        let invScale: Float = 1.0 / 32768.0
        var pos = srcFrac
        let prevSample = lastSample
        while pos < Double(sampleCount) {
            let idx = Int(floor(pos))
            let frac = Float(pos - Double(idx))
            let s0: Float = idx < 0 ? prevSample : Float(samples[idx]) * invScale
            let s1Idx = idx + 1
            let s1: Float = s1Idx < sampleCount ? Float(samples[s1Idx]) * invScale : (idx >= 0 ? Float(samples[idx]) * invScale : prevSample)
            let interpolated = s0 + (s1 - s0) * frac

            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
            }
            buffer[writeIndex] = interpolated
            writeIndex = (writeIndex + 1) % capacity
            count += 1
            pos += 1.0 / ratio
        }
        srcFrac = pos - Double(sampleCount)
        lastSample = Float(samples[sampleCount - 1]) * invScale

        // Keep latency bounded if packets bunch up after a Wi-Fi stall.
        if count > maxBuffered {
            let drop = count - maxBuffered
            readIndex = (readIndex + drop) % capacity
            count = maxBuffered
        }
        if !started && count >= startThreshold {
            started = true
        }
    }

    func dequeue(into dst: UnsafeMutablePointer<Float>, frameCount: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        guard started, count > 0 else {
            memset(dst, 0, frameCount * MemoryLayout<Float>.size)
            return
        }

        let available = min(frameCount, count)
        for i in 0..<available {
            dst[i] = buffer[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        count -= available

        if available < frameCount {
            // Brief underrun: fade last sample smoothly to silence and re-arm prebuffer.
            let tail = available > 0 ? dst[available - 1] : 0
            let fadeFrames = min(frameCount - available, 32)
            for i in 0..<fadeFrames {
                let gain = Float(fadeFrames - i) / Float(fadeFrames + 1)
                dst[available + i] = tail * gain
            }
            if available + fadeFrames < frameCount {
                memset(dst.advanced(by: available + fadeFrames), 0, (frameCount - available - fadeFrames) * MemoryLayout<Float>.size)
            }
            started = false
        }
    }
}

final class RemoteMicController: @unchecked Sendable {
    static let shared = RemoteMicController()

    private let logger = Logger(subsystem: "com.reddawn.tailremote", category: "RemoteMic")
    private let lock = NSLock()
    private var selectedUID: String?
    private var selectionVersion: UInt64 = 0
    private weak var activeOwner: RemoteMicOutput?

    private init() {
        self.selectedUID = SettingsStore.loadRemoteMicDeviceUID()
    }

    static func listVirtualMicDevices() -> [RemoteMicDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioDeviceID>.size else {
            return []
        }
        let deviceCount = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return []
        }

        var devices: [RemoteMicDevice] = []
        for id in deviceIDs {
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let hasTransport = AudioObjectGetPropertyData(id, &transportAddr, 0, nil, &transportSize, &transport) == noErr
            let isVirtual = hasTransport && transport == kAudioDeviceTransportTypeVirtual
            guard isVirtual else { continue }

            let inChannels = channelCount(for: id, scope: kAudioDevicePropertyScopeInput)
            let outChannels = channelCount(for: id, scope: kAudioDevicePropertyScopeOutput)
            guard inChannels > 0, outChannels > 0 else { continue }

            guard let uid = stringProperty(for: id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(for: id, selector: kAudioObjectPropertyName) else {
                continue
            }
            let rate = Int(nominalSampleRate(for: id).rounded())
            devices.append(RemoteMicDevice(
                deviceID: id,
                uid: uid,
                name: name,
                inputChannels: inChannels,
                outputChannels: outChannels,
                sampleRate: rate > 0 ? rate : 48_000,
                isVirtual: true
            ))
        }
        return devices.sorted {
            if $0.priorityScore != $1.priorityScore { return $0.priorityScore > $1.priorityScore }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func currentSelectionVersion() -> UInt64 {
        lock.withLock { selectionVersion }
    }

    func resolveSelection(from devices: [RemoteMicDevice] = RemoteMicController.listVirtualMicDevices()) -> (version: UInt64, device: RemoteMicDevice?) {
        let (version, preferred) = lock.withLock { (selectionVersion, selectedUID) }
        if let preferred, !preferred.isEmpty, preferred != "auto",
           let match = devices.first(where: { $0.uid == preferred }) {
            return (version, match)
        }
        return (version, devices.first)
    }

    func resolveActiveDevice(from devices: [RemoteMicDevice] = RemoteMicController.listVirtualMicDevices()) -> RemoteMicDevice? {
        resolveSelection(from: devices).device
    }

    func selectDevice(uid rawUID: String?) throws -> [String: Any] {
        let trimmed = rawUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextUID: String? = (trimmed == nil || trimmed!.isEmpty || trimmed == "auto") ? nil : trimmed
        if let nextUID {
            let devices = Self.listVirtualMicDevices()
            guard devices.contains(where: { $0.uid == nextUID }) else {
                throw PlatformError("Selected virtual microphone device is unavailable.", status: 404)
            }
        }
        try SettingsStore.saveRemoteMicDeviceUID(nextUID)
        let oldOwner: RemoteMicOutput? = lock.withLock {
            selectionVersion &+= 1
            selectedUID = nextUID
            let owner = activeOwner
            activeOwner = nil
            return owner
        }
        oldOwner?.stop()
        logger.info("Updated remote mic device preference: \(nextUID ?? "auto", privacy: .public)")
        return statusPayload()
    }

    func statusPayload() -> [String: Any] {
        let devices = Self.listVirtualMicDevices()
        let preferred = lock.withLock { selectedUID } ?? "auto"
        let active = resolveActiveDevice(from: devices)
        var payload: [String: Any] = [
            "available": active != nil,
            "selected": (preferred != "auto" && devices.contains(where: { $0.uid == preferred })) ? preferred : "auto",
            "devices": devices.map(\.dictionary)
        ]
        if let active {
            payload["activeDevice"] = active.dictionary
        }
        return payload
    }

    @discardableResult
    func claimOwnership(_ output: RemoteMicOutput, expectedVersion: UInt64) -> Bool {
        let previous: RemoteMicOutput? = lock.withLock {
            guard selectionVersion == expectedVersion else { return nil }
            guard activeOwner !== output else { return nil }
            let old = activeOwner
            activeOwner = output
            return old
        }
        let accepted = lock.withLock { selectionVersion == expectedVersion }
        guard accepted else { return false }
        previous?.stop()
        return true
    }

    func releaseOwnership(_ output: RemoteMicOutput) {
        lock.withLock {
            if activeOwner === output {
                activeOwner = nil
            }
        }
    }

    private static func channelCount(for deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, listPtr) == noErr else {
            return 0
        }
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(for deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 48_000
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return 48_000
        }
        return rate
    }
}

final class RemoteMicOutput: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.reddawn.tailremote", category: "RemoteMic")
    private static let idleTimeoutNs: UInt64 = 1_500_000_000

    private final class RenderContext {
        let ring: RemoteMicRingBuffer
        let scratch: UnsafeMutablePointer<Float>
        let scratchFrames: Int

        init(ring: RemoteMicRingBuffer, scratchFrames: Int) {
            self.ring = ring
            self.scratchFrames = scratchFrames
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames)
            buf.initialize(repeating: 0, count: scratchFrames)
            self.scratch = buf
        }

        deinit {
            scratch.deallocate()
        }
    }

    private let lock = NSLock()
    private var audioUnit: AudioUnit?
    private var activeDeviceUID: String?
    private var activeChannels: Int = 2
    private var renderContext: RenderContext?
    private var renderContextRef: Unmanaged<RenderContext>?
    private var lastPacketNs: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    private var lastStartFailureNs: UInt64 = 0
    private var starting = false
    private var cancelStart = false

    deinit {
        stop()
    }

    func handleRawPacket(pointer: UnsafeRawPointer, count: Int) {
        guard count >= 1 else { return }
        let base = pointer.assumingMemoryBound(to: UInt8.self)
        let tag = base[0]
        if tag == RemoteMicPacket.stopTag {
            stop()
            return
        }
        guard tag == RemoteMicPacket.audioTag,
              count >= RemoteMicPacket.headerSize else { return }

        let sampleRate = Int(UInt16(base[3]) | (UInt16(base[4]) << 8))
        guard (8_000...48_000).contains(sampleRate) else { return }
        let pcmBytes = count - RemoteMicPacket.headerSize
        guard pcmBytes > 0, pcmBytes % 2 == 0 else { return }
        let sampleCount = pcmBytes / 2
        guard sampleCount <= RemoteMicPacket.maxSamplesPerPacket else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        guard let ring = ensureStarted(nowNs: nowNs) else { return }

        // Copy samples into aligned stack/local Int16 storage if the byte offset (+5) is unaligned.
        let pcmPtr = base.advanced(by: RemoteMicPacket.headerSize)
        if Int(bitPattern: pcmPtr) % MemoryLayout<Int16>.alignment == 0 {
            pcmPtr.withMemoryRebound(to: Int16.self, capacity: sampleCount) { samplesPtr in
                ring.enqueue(samples: samplesPtr, sampleCount: sampleCount, inputSampleRate: sampleRate)
            }
        } else {
            var aligned = [Int16](repeating: 0, count: sampleCount)
            aligned.withUnsafeMutableBytes { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: pcmPtr, count: pcmBytes))
            }
            aligned.withUnsafeBufferPointer { buf in
                if let ptr = buf.baseAddress {
                    ring.enqueue(samples: ptr, sampleCount: sampleCount, inputSampleRate: sampleRate)
                }
            }
        }
    }

    private func ensureStarted(nowNs: UInt64) -> RemoteMicRingBuffer? {
        lock.lock()
        if audioUnit != nil, let ctx = renderContext {
            lastPacketNs = nowNs
            lock.unlock()
            return ctx.ring
        }
        if starting {
            lock.unlock()
            return nil
        }
        // Throttle retries if device initialization failed recently.
        if lastStartFailureNs != 0, nowNs >= lastStartFailureNs, (nowNs - lastStartFailureNs) < 1_000_000_000 {
            lock.unlock()
            return nil
        }
        starting = true
        cancelStart = false
        lock.unlock()

        let selection = RemoteMicController.shared.resolveSelection()
        guard let device = selection.device else {
            lock.lock()
            starting = false
            lastStartFailureNs = nowNs
            lock.unlock()
            Self.logger.warning("No virtual microphone output device found")
            return nil
        }
        guard RemoteMicController.shared.claimOwnership(self, expectedVersion: selection.version) else {
            lock.lock()
            starting = false
            lock.unlock()
            return nil
        }

        do {
            let created = try startAudioUnit(for: device)
            let versionMatches = RemoteMicController.shared.currentSelectionVersion() == selection.version
            lock.lock()
            let shouldInstall = !cancelStart && versionMatches
            starting = false
            if shouldInstall {
                self.audioUnit = created.unit
                self.activeDeviceUID = device.uid
                self.activeChannels = created.channels
                self.renderContext = created.context
                self.renderContextRef = created.contextRef
                self.lastPacketNs = nowNs
                self.lastStartFailureNs = 0
                startIdleTimerLocked()
                lock.unlock()
                Self.logger.info("Remote mic output started on \(device.name, privacy: .public) (\(created.channels)ch @ \(Int(created.context.ring.outputSampleRate))Hz)")
                return created.context.ring
            }
            lock.unlock()
            AudioOutputUnitStop(created.unit)
            AudioUnitUninitialize(created.unit)
            AudioComponentInstanceDispose(created.unit)
            created.context.ring.reset()
            created.contextRef.release()
            RemoteMicController.shared.releaseOwnership(self)
            return nil
        } catch {
            lock.lock()
            starting = false
            lastStartFailureNs = nowNs
            lock.unlock()
            RemoteMicController.shared.releaseOwnership(self)
            Self.logger.error("Failed to start remote mic output on \(device.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func startAudioUnit(for device: RemoteMicDevice) throws -> (unit: AudioUnit, channels: Int, context: RenderContext, contextRef: Unmanaged<RenderContext>) {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw MediaError("HALOutput audio component not found.")
        }
        var unitOpt: AudioUnit?
        let newStatus = AudioComponentInstanceNew(component, &unitOpt)
        guard newStatus == noErr, let unit = unitOpt else {
            throw MediaError("AudioComponentInstanceNew failed (\(newStatus)).")
        }
        var cleanupNeeded = true
        var cleanupContextRef: Unmanaged<RenderContext>?
        defer {
            if cleanupNeeded {
                AudioOutputUnitStop(unit)
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
                cleanupContextRef?.release()
            }
        }

        var enableOutput: UInt32 = 1
        var status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
            &enableOutput, UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else { throw MediaError("EnableIO(output) failed (\(status)).") }

        var disableInput: UInt32 = 0
        status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &disableInput, UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else { throw MediaError("EnableIO(input) failed (\(status)).") }

        var deviceID = device.deviceID
        status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw MediaError("SetCurrentDevice failed (\(status)).") }

        let sampleRate = Double(max(8_000, device.sampleRate))
        let channels = max(1, device.outputChannels)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        status = AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
            &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else { throw MediaError("SetStreamFormat failed (\(status)).") }

        let context = RenderContext(ring: RemoteMicRingBuffer(outputSampleRate: sampleRate), scratchFrames: 4096)
        let contextRef = Unmanaged.passRetained(context)
        cleanupContextRef = contextRef
        var renderCallback = AURenderCallbackStruct(
            inputProc: Self.renderProc,
            inputProcRefCon: contextRef.toOpaque()
        )
        status = AudioUnitSetProperty(
            unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
            &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else {
            throw MediaError("SetRenderCallback failed (\(status)).")
        }

        status = AudioUnitInitialize(unit)
        guard status == noErr else {
            throw MediaError("AudioUnitInitialize failed (\(status)).")
        }
        status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw MediaError("AudioOutputUnitStart failed (\(status)).")
        }

        cleanupContextRef = nil
        cleanupNeeded = false
        return (unit, channels, context, contextRef)
    }

    private static let renderProc: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
        guard let ioData else { return noErr }
        let context = Unmanaged<RenderContext>.fromOpaque(inRefCon).takeUnretainedValue()
        let frames = Int(inNumberFrames)
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)

        guard frames > 0, frames <= context.scratchFrames else {
            for buf in buffers {
                if let data = buf.mData {
                    memset(data, 0, Int(buf.mDataByteSize))
                }
            }
            return noErr
        }

        context.ring.dequeue(into: context.scratch, frameCount: frames)
        let byteCount = frames * MemoryLayout<Float>.size
        for (idx, buf) in buffers.enumerated() {
            guard let data = buf.mData else { continue }
            let cap = Int(buf.mDataByteSize)
            if idx < 2 {
                memcpy(data, context.scratch, min(byteCount, cap))
                if cap > byteCount {
                    memset(data.advanced(by: byteCount), 0, cap - byteCount)
                }
            } else {
                memset(data, 0, cap)
            }
        }
        return noErr
    }

    private func startIdleTimerLocked() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let shouldStop: Bool = self.lock.withLock {
                guard self.audioUnit != nil, self.lastPacketNs != 0, nowNs >= self.lastPacketNs else {
                    return false
                }
                return (nowNs - self.lastPacketNs) >= Self.idleTimeoutNs
            }
            if shouldStop {
                self.stop()
            }
        }
        timer.resume()
        idleTimer = timer
    }

    func stop() {
        let tornDown: (AudioUnit?, RenderContext?, Unmanaged<RenderContext>?, DispatchSourceTimer?) = lock.withLock {
            cancelStart = true
            let unit = audioUnit
            let ctx = renderContext
            let ref = renderContextRef
            let timer = idleTimer
            audioUnit = nil
            activeDeviceUID = nil
            renderContext = nil
            renderContextRef = nil
            lastPacketNs = 0
            idleTimer = nil
            return (unit, ctx, ref, timer)
        }
        tornDown.3?.cancel()
        if let unit = tornDown.0 {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            RemoteMicController.shared.releaseOwnership(self)
        }
        tornDown.1?.ring.reset()
        tornDown.2?.release()
    }
}
