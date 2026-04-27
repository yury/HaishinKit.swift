import AVFoundation
import HaishinKit
import Logboard
import ReplayKit
import VideoToolbox

let logger = LBLogger.with(HaishinKitIdentifier)

@available(iOS 10.0, *)
open class SampleHandler: RPBroadcastSampleHandler {
    private let audioQueue = DispatchQueue(label: "com.haishinkit.Screencast.audio")
    private lazy var audioMixer = ReplayKitAudioMixer { [weak self] buffer, when in
        self?.rtmpStream.append(buffer, when: when)
    }

    private lazy var rtmpConnection: RTMPConnection = {
        let conneciton = RTMPConnection()
        conneciton.addEventListener(.rtmpStatus, selector: #selector(rtmpStatusEvent), observer: self)
        conneciton.addEventListener(.ioError, selector: #selector(rtmpErrorHandler), observer: self)
        return conneciton
    }()

    private lazy var rtmpStream: RTMPStream = {
        RTMPStream(connection: rtmpConnection)
    }()

    deinit {
//        rtmpConnection.removeEventListener(.ioError, selector: #selector(rtmpErrorHandler), observer: self)
//        rtmpConnection.removeEventListener(.rtmpStatus, selector: #selector(rtmpStatusEvent), observer: self)
    }

    override open func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        /*
         let socket = SocketAppender()
         socket.connect("192.168.1.9", port: 22222)
         logger.level = .debug
         logger.appender = socket
         logger.level = .debug
         */
        LBLogger.with(HaishinKitIdentifier).level = .info
        configureAudioSession()
        audioQueue.async {
            self.audioMixer.reset()
        }
        rtmpStream.audioSettings = AudioCodecSettings(bitRate: 96 * 1000, sampleRate: 44100, channels: 2)
//        rtmpConnection.connect(Preference.defaultInstance.uri!, arguments: nil)
    }

    override open func broadcastFinished() {
        audioQueue.async {
            self.audioMixer.finish()
        }
        rtmpStream.close()
        rtmpConnection.close()
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    override open func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
//        return
//
//        switch sampleBufferType {
//        case .video:
//            if let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
//                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
//                rtmpStream.videoSettings.videoSize = .init(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
//                rtmpStream.videoSettings.profileLevel = kVTProfileLevel_H264_Baseline_AutoLevel as String
//            }
//            rtmpStream.append(sampleBuffer)
//        case .audioMic:
//            appendAudio(sampleBuffer, source: .microphone)
//        case .audioApp:
//            appendAudio(sampleBuffer, source: .application)
//        @unknown default:
//            break
//        }
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, source: ReplayKitAudioMixer.Source) {
//        guard CMSampleBufferDataIsReady(sampleBuffer) else {
//            return
//        }
//        audioQueue.async {
//            self.audioMixer.append(sampleBuffer, source: source)
//        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            logger.warn(error)
        }
    }

    @objc
    private func rtmpErrorHandler(_ notification: Notification) {
        logger.info(notification)
//        rtmpConnection.connect(Preference.defaultInstance.uri!)
    }

    @objc
    private func rtmpStatusEvent(_ status: Notification) {
//        let e = Event.from(status)
//        logger.info(e)
//        guard
//            let data: ASObject = e.data as? ASObject,
//            let code: String = data["code"] as? String else {
//            return
//        }
//        switch code {
//        case RTMPConnection.Code.connectSuccess.rawValue:
//            rtmpStream.publish(Preference.defaultInstance.streamName!)
//        default:
//            break
//        }
    }
}

private final class ReplayKitAudioMixer {
    enum Source {
        case microphone
        case application

        var gain: Float {
            switch self {
            case .microphone:
                return 1.0
            case .application:
                return 0.6
            }
        }
    }

    private struct Chunk {
        let startFrame: Int64
        let buffer: AVAudioPCMBuffer

        var endFrame: Int64 {
            startFrame + Int64(buffer.frameLength)
        }
    }

    private static let frameCount = AVAudioFrameCount(1024)
    private static let latencyFrames: Int64 = 2048

    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 44100,
        channels: 2,
        interleaved: false
    )!
    private let onMixedBuffer: (AVAudioPCMBuffer, AVAudioTime) -> Void
    private var converters: [Source: AVAudioConverter] = [:]
    private var chunks: [Source: [Chunk]] = [.microphone: [], .application: []]
    private var nextOutputFrame: Int64?

    init(onMixedBuffer: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        self.onMixedBuffer = onMixedBuffer
    }

    func reset() {
        converters.removeAll()
        chunks = [.microphone: [], .application: []]
        nextOutputFrame = nil
    }

    func finish() {
        render(flush: true)
        reset()
    }

    func append(_ sampleBuffer: CMSampleBuffer, source: Source) {
        guard let buffer = makePCMBuffer(from: sampleBuffer, source: source) else {
            return
        }
        let startFrame = Int64((sampleBuffer.presentationTimeStamp.seconds * outputFormat.sampleRate).rounded())
        chunks[source, default: []].append(Chunk(startFrame: startFrame, buffer: buffer))
        if nextOutputFrame == nil {
            nextOutputFrame = startFrame
        }
        render(flush: false)
    }

    private func render(flush: Bool) {
        guard var outputFrame = nextOutputFrame else {
            return
        }
        while outputFrame + Int64(Self.frameCount) <= renderableFrame(flush: flush) {
            guard let mixedBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: Self.frameCount) else {
                return
            }
            mixedBuffer.frameLength = Self.frameCount
            zero(mixedBuffer)
            mix(into: mixedBuffer, outputFrame: outputFrame)
            let when = AVAudioTime(
                hostTime: AVAudioTime.hostTime(forSeconds: Double(outputFrame) / outputFormat.sampleRate),
                sampleTime: outputFrame,
                atRate: outputFormat.sampleRate
            )
            onMixedBuffer(mixedBuffer, when)
            outputFrame += Int64(Self.frameCount)
            trim(before: outputFrame)
        }
        nextOutputFrame = outputFrame
    }

    private func zero(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else {
            return
        }
        for channel in 0..<Int(buffer.format.channelCount) {
            channels[channel].update(repeating: 0, count: Int(buffer.frameLength))
        }
    }

    private func renderableFrame(flush: Bool) -> Int64 {
        let latestFrame = chunks.values.flatMap { $0 }.map(\.endFrame).max() ?? 0
        return flush ? latestFrame : max(0, latestFrame - Self.latencyFrames)
    }

    private func mix(into outputBuffer: AVAudioPCMBuffer, outputFrame: Int64) {
        guard let outputChannels = outputBuffer.floatChannelData else {
            return
        }
        let outputLength = Int(outputBuffer.frameLength)
        for (source, sourceChunks) in chunks {
            for chunk in sourceChunks where chunk.endFrame > outputFrame && chunk.startFrame < outputFrame + Int64(outputLength) {
                guard let inputChannels = chunk.buffer.floatChannelData else {
                    continue
                }
                let overlapStart = max(outputFrame, chunk.startFrame)
                let overlapEnd = min(outputFrame + Int64(outputLength), chunk.endFrame)
                let outputOffset = Int(overlapStart - outputFrame)
                let inputOffset = Int(overlapStart - chunk.startFrame)
                let count = Int(overlapEnd - overlapStart)
                for channel in 0..<Int(outputFormat.channelCount) {
                    let output = outputChannels[channel].advanced(by: outputOffset)
                    let input = inputChannels[channel].advanced(by: inputOffset)
                    for index in 0..<count {
                        output[index] = max(-1, min(1, output[index] + input[index] * source.gain))
                    }
                }
            }
        }
    }

    private func trim(before outputFrame: Int64) {
        for source in chunks.keys {
            chunks[source]?.removeAll { $0.endFrame <= outputFrame }
        }
    }

    private func makePCMBuffer(from sampleBuffer: CMSampleBuffer, source: Source) -> AVAudioPCMBuffer? {
        guard
            let formatDescription = sampleBuffer.formatDescription,
            var streamDescription = formatDescription.audioStreamBasicDescription,
            streamDescription.mFormatID == kAudioFormatLinearPCM,
            let inputFormat = AVAudioFormat(streamDescription: &streamDescription),
            let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(sampleBuffer.numSamples)) else {
            return nil
        }
        inputBuffer.frameLength = AVAudioFrameCount(sampleBuffer.numSamples)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(sampleBuffer.numSamples),
            into: inputBuffer.mutableAudioBufferList
        )
        guard status == noErr else {
            logger.warn("CMSampleBufferCopyPCMDataIntoAudioBufferList returned error: ", status)
            return nil
        }
        return convert(inputBuffer, source: source)
    }

    private func convert(_ inputBuffer: AVAudioPCMBuffer, source: Source) -> AVAudioPCMBuffer? {
        let converter = converter(for: inputBuffer.format, source: source)
        let capacity = AVAudioFrameCount(
            ceil(Double(inputBuffer.frameLength) * outputFormat.sampleRate / inputBuffer.format.sampleRate)
        ) + Self.frameCount
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }
        var didProvideInput = false
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        switch status {
        case .haveData, .inputRanDry, .endOfStream:
            return outputBuffer.frameLength == 0 ? nil : outputBuffer
        case .error:
            if let error {
                logger.warn(error)
            }
            return nil
        @unknown default:
            return nil
        }
    }

    private func converter(for inputFormat: AVAudioFormat, source: Source) -> AVAudioConverter {
        if let converter = converters[source], converter.inputFormat == inputFormat {
            return converter
        }
        let converter = AVAudioConverter(from: inputFormat, to: outputFormat)!
        converter.channelMap = inputFormat.channelCount == 1 ? [0, 0] : [0, 1]
        converters[source] = converter
        return converter
    }
}
