import Foundation

public enum PCM16 {
  public static func roundTrip(_ samples: [Float]) -> [Float] {
    samples.map { Float(max(-32_768, min(32_767, ($0 * 32_768).rounded()))) / 32_768 }
  }
}
