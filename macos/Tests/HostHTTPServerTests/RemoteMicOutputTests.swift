import XCTest
@testable import TailRemote

final class RemoteMicOutputTests: XCTestCase {
    func testDecodeStopPacket() {
        let data = Data([RemoteMicPacket.stopTag])
        XCTAssertEqual(RemoteMicPacket.decode(data), .stop)
    }

    func testDecodeAudioPacket() {
        let samples: [Int16] = [0, 1234, -5678, 32767, -32768]
        var bytes: [UInt8] = [
            RemoteMicPacket.audioTag,
            0x34, 0x12,       // seq = 0x1234
            0x80, 0x3E        // sampleRate = 16000
        ]
        for s in samples {
            let u = UInt16(bitPattern: s)
            bytes.append(UInt8(u & 0xFF))
            bytes.append(UInt8((u >> 8) & 0xFF))
        }
        guard case .audio(let seq, let sampleRate, let decoded)? = RemoteMicPacket.decode(Data(bytes)) else {
            return XCTFail("Expected audio packet")
        }
        XCTAssertEqual(seq, 0x1234)
        XCTAssertEqual(sampleRate, 16_000)
        XCTAssertEqual(decoded, samples)
    }

    func testDecodeRejectsMalformedPackets() {
        XCTAssertNil(RemoteMicPacket.decode(Data()))
        XCTAssertNil(RemoteMicPacket.decode(Data([0x06, 0x00, 0x00, 0x80, 0x3E, 0x00, 0x00])))
        XCTAssertNil(RemoteMicPacket.decode(Data([RemoteMicPacket.audioTag, 0, 0, 0x80, 0x3E]))) // no PCM
        XCTAssertNil(RemoteMicPacket.decode(Data([RemoteMicPacket.audioTag, 0, 0, 0x80, 0x3E, 0x01]))) // odd byte count
        XCTAssertNil(RemoteMicPacket.decode(Data([RemoteMicPacket.audioTag, 0, 0, 0xE8, 0x03, 0x00, 0x00]))) // 1000 Hz invalid
    }

    func testRingBufferResamplesAndFadesOnUnderrun() {
        let ring = RemoteMicRingBuffer(outputSampleRate: 48_000, capacityMs: 400, startThresholdMs: 20, maxBufferedMs: 200)
        // Push 40 ms of 16 kHz DC = 640 samples -> ~1920 samples at 48 kHz
        let input = [Int16](repeating: 16_384, count: 640)
        input.withUnsafeBufferPointer { ptr in
            ring.enqueue(samples: ptr.baseAddress!, sampleCount: ptr.count, inputSampleRate: 16_000)
        }

        var out = [Float](repeating: 0, count: 1024)
        out.withUnsafeMutableBufferPointer { dst in
            ring.dequeue(into: dst.baseAddress!, frameCount: dst.count)
        }
        // After prebuffer is satisfied, steady-state samples should match ~0.5
        XCTAssertEqual(out[512], 0.5, accuracy: 0.02)

        // Drain past end to trigger underrun fade to zero
        var tail = [Float](repeating: 1, count: 1500)
        tail.withUnsafeMutableBufferPointer { dst in
            ring.dequeue(into: dst.baseAddress!, frameCount: dst.count)
        }
        XCTAssertEqual(tail.last ?? 1, 0, accuracy: 0.0001)

        // Subsequent dequeue stays silent until threshold is filled again
        var silent = [Float](repeating: 1, count: 256)
        silent.withUnsafeMutableBufferPointer { dst in
            ring.dequeue(into: dst.baseAddress!, frameCount: dst.count)
        }
        XCTAssertTrue(silent.allSatisfy { $0 == 0 })
    }

    func testPriorityPrefersMicOverGenericAudio() {
        let mic = RemoteMicDevice(deviceID: 1, uid: "m", name: "Yosei Microphone", inputChannels: 2, outputChannels: 2, sampleRate: 48_000, isVirtual: true)
        let blackhole = RemoteMicDevice(deviceID: 2, uid: "b", name: "BlackHole 2ch", inputChannels: 2, outputChannels: 2, sampleRate: 48_000, isVirtual: true)
        let speaker = RemoteMicDevice(deviceID: 3, uid: "s", name: "Jump Desktop Audio", inputChannels: 8, outputChannels: 8, sampleRate: 48_000, isVirtual: true)
        XCTAssertGreaterThan(blackhole.priorityScore, mic.priorityScore)
        XCTAssertGreaterThan(mic.priorityScore, speaker.priorityScore)
    }
}
