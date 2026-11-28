import CFFmpegCodec
import Foundation

/// Ogg and Matroska are identified by the bundled demuxer's own probe, before the native parser
/// is asked; the typed demux still validates their streams.
enum PCMFileContainer {
    static func isBufferedContainer(_ bytes: Data) -> Bool {
        guard !bytes.isEmpty else { return false }
        // libavformat requires zero padding after the available probe bytes.
        var padded = Array(bytes) + [UInt8](repeating: 0, count: Int(AVPROBE_PADDING_SIZE))
        return padded.withUnsafeMutableBufferPointer { buffer in
            "".withCString { filename in
                var probe = AVProbeData(filename: filename, buf: buffer.baseAddress,
                    buf_size: Int32(bytes.count), mime_type: nil)
                var score: Int32 = 0
                guard let format = av_probe_input_format3(&probe, 1, &score), score > 0,
                      let name = format.pointee.name else { return false }
                let names = String(cString: name).split(separator: ",")
                return names.contains("ogg") || names.contains("matroska")
            }
        }
    }
}
