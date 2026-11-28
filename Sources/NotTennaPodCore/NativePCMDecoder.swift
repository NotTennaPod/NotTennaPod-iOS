import CoreMedia
import Foundation

/// The decoded PCM every decoder emits (`PCMDecoding`), and the decoders' shared failures.
public enum NativePCMDecoder {
    public struct Packet: Sendable {
        public let samples: [Int16]
        public let sampleRate: Int
        public let channels: Int
        public let presentationTime: CMTime
        /// Container timestamps are checked once per decoded buffer, before chunk splitting.
        public let startsDecodedBuffer: Bool
        public let discontinuity: Bool
        /// Original media coordinates, when editing has changed presentation
        /// time. Encoder-padding intervals refer to this unedited sample data.
        let uneditedTime: CMTime?
        public var frameCount: Int { samples.count / channels }

        init(samples: [Int16], sampleRate: Int, channels: Int, presentationTime: CMTime,
             startsDecodedBuffer: Bool = true, discontinuity: Bool = false, uneditedTime: CMTime? = nil) {
            self.samples = samples
            self.sampleRate = sampleRate
            self.channels = channels
            self.presentationTime = presentationTime
            self.startsDecodedBuffer = startsDecodedBuffer
            self.discontinuity = discontinuity
            self.uneditedTime = uneditedTime
        }
    }
    /// `concurrentRead`: a second read while one is pending, a caller's programming error.
    public enum Failure: Error, Equatable { case notLocal, invalidFormat, invalidStart, cancelled, concurrentRead }
}
