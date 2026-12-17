import Foundation
#if RECOVERY
import SherpaOnnx
#endif

/// One worker owns the stream. Never call Run until the user-supplied PCM was accepted:
/// without it the online API learns from the microphone and passes input through.
nonisolated final class TargetSpeaker {
    enum Failure: Error, Equatable {
        case unavailable, invalidModel, invalidReference, initialization, invalidInput, invalidOutput
    }

    static let sampleRate = 16_000
    static let referenceCount = 3 * sampleRate
    static let inputCount = 1280
    static let latencySamples = 384

    private static let enrollFile = "voxlock_enroll.onnx"
    private static let chunkFile = "voxlock_chunk_int8_full.onnx"

    static func isAvailable(in directory: URL) -> Bool {
        #if RECOVERY
        guard directory.isFileURL else { return false }
        return [enrollFile, chunkFile].allSatisfy { name in
            var isDirectory: ObjCBool = false
            let path = directory.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        #else
        return false
        #endif
    }

    #if RECOVERY
    private let handle: OpaquePointer
    private var first = true
    private var failed = false

    private static func checked(_ file: URL, size: Int, hash: String) throws -> String {
        let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info?.isRegularFile == true, info?.isSymbolicLink == false,
              info?.fileSize == size,
              verifiedData(file, sha256: hash) != nil else { throw Failure.invalidModel }
        return file.path
    }

    private static func create(enroll: String, chunk: String) throws -> OpaquePointer {
        let created = enroll.withCString { enrollPath in
            chunk.withCString { chunkPath in
                "cpu".withCString { provider in
                    var configuration = SherpaOnnxOnlineSpeechDenoiserConfig()
                    configuration.model.provider = provider
                    configuration.model.num_threads = 2
                    configuration.model.voxlock.enroll_model = enrollPath
                    configuration.model.voxlock.chunk_model = chunkPath
                    return SherpaOnnxCreateOnlineSpeechDenoiser(&configuration)
                }
            }
        }
        guard let created else { throw Failure.initialization }
        return created
    }
    #endif

    init(directory: URL, reference: [Float]) throws {
        guard reference.count == Self.referenceCount,
              reference.allSatisfy({ abs($0) <= 1 }),
              reference.contains(where: { $0 != reference[0] }) else { throw Failure.invalidReference }
        #if RECOVERY
        guard Self.isAvailable(in: directory) else { throw Failure.unavailable }
        let enroll = try Self.checked(directory.appendingPathComponent(Self.enrollFile), size: 12_476_014,
                                      hash: "5d06048c156bb8cd422d29848e6d38fb26a7b39f6f7fd92eccf2a6ed1ce003c6")
        let chunk = try Self.checked(directory.appendingPathComponent(Self.chunkFile), size: 57_740_538,
                                     hash: "28648542825b778123f33fef91e76d27ec31f744651e6413d2297d47db53bc9e")
        let created = try Self.create(enroll: enroll, chunk: chunk)
        guard SherpaOnnxOnlineSpeechDenoiserGetSampleRate(created) == Self.sampleRate,
              SherpaOnnxOnlineSpeechDenoiserGetFrameShiftInSamples(created) == 128 else {
            SherpaOnnxDestroyOnlineSpeechDenoiser(created)
            throw Failure.initialization
        }
        let result = reference.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineSpeechDenoiserSetVoiceSample(created, buffer.baseAddress,
                                                        Int32(buffer.count), Int32(Self.sampleRate))
        }
        guard result == 0 else {
            SherpaOnnxDestroyOnlineSpeechDenoiser(created)
            throw Failure.invalidReference
        }
        handle = created
        #else
        throw Failure.unavailable
        #endif
    }

    deinit {
        #if RECOVERY
        SherpaOnnxDestroyOnlineSpeechDenoiser(handle)
        #endif
    }

    /// One expensive native reset per interrupted inference. During a stall
    /// several input gaps may arrive before another full packet is processed.
    @discardableResult
    func reset() throws -> Bool {
        #if RECOVERY
        // The pinned runtime preserves explicit enrollment across Reset. Require the
        // enrolled stream's shortened first packet again, never a passthrough packet.
        guard !failed else { throw Failure.invalidOutput }
        guard !first else { return false }
        SherpaOnnxOnlineSpeechDenoiserReset(handle)
        first = true
        return true
        #else
        throw Failure.unavailable
        #endif
    }

    /// The enrolled stream has a known delay. A full first packet or a bit-for-bit copy
    /// of non-silent input is inconsistent with this model's isolation path.
    static func checkedOutput(_ output: UnsafeBufferPointer<Float>, input: [Float], first: Bool) throws -> [Float] {
        let expected = first ? inputCount - latencySamples : inputCount
        guard input.count == inputCount, output.count == expected, output.allSatisfy(\.isFinite),
              !output.elementsEqual(input.prefix(expected)) || output.allSatisfy({ $0 == 0 }) else {
            throw Failure.invalidOutput
        }
        return Array(output)
    }

    func process(_ samples: [Float]) throws -> [Float] {
        #if RECOVERY
        guard !failed else { throw Failure.invalidOutput }
        guard samples.count == Self.inputCount, samples.allSatisfy({ abs($0) <= 1 }) else {
            throw Failure.invalidInput
        }
        let packet = samples.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineSpeechDenoiserRun(handle, buffer.baseAddress, Int32(buffer.count), Int32(Self.sampleRate))
        }
        // The bundled model returns exactly three frame shifts fewer on the first call.
        // For inputCount > latencySamples even that first packet must be nonempty.
        failed = true
        guard let packet else { throw Failure.invalidOutput }
        defer { SherpaOnnxDestroyDenoisedAudio(packet) }
        let audio = packet.pointee
        guard audio.sample_rate == Self.sampleRate, audio.n > 0, audio.n <= Self.inputCount,
              let pointer = audio.samples else { throw Failure.invalidOutput }
        let output = UnsafeBufferPointer(start: pointer, count: Int(audio.n))
        let result = try Self.checkedOutput(output, input: samples, first: first)
        first = false
        failed = false
        return result
        #else
        throw Failure.unavailable
        #endif
    }
}
