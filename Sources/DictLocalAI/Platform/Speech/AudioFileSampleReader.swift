import DictCore
import Foundation

protocol VoiceSampleFileReading: Sendable {
  func source(at url: URL) throws -> VoiceSampleSource
}

extension VoiceSampleFileReading {
  func samples(at url: URL) throws -> [Float] { try source(at: url).allSamples() }
}

struct AudioFileSampleReader: VoiceSampleFileReading {
  func source(at url: URL) throws -> VoiceSampleSource {
    _ = try AudioFileReader(url: url)
    return VoiceSampleSource(open: {
      let reader = try AudioFileReader(url: url).sequential()
      let session = RecognitionSession()
      return { PCM16.roundTrip(try reader.read(VoiceSampleSource.blockSamples, session: session)) }
    })
  }
}
