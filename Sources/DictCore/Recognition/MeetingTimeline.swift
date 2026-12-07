import Foundation

public struct MeetingTimeline: Sendable {
  public struct Placement: Equatable, Sendable {
    public let pad: Int
    public let drop: Int
    public let keep: Int
    public let rewound: Int

    public init(pad: Int, drop: Int, keep: Int, rewound: Int = 0) {
      self.pad = pad
      self.drop = drop
      self.keep = keep
      self.rewound = rewound
    }
  }

  public static let maximumSamples = FileTranscript.maximumSeconds * AudioWindow.sampleRate
  public static let overlapTolerance = 160

  private let rate = AudioWindow.sampleRate
  private let gapLimit: Int
  private let end: Int
  private var shift = 0
  private var pendingShift: Int?
  public private(set) var length = 0

  public init(
    gapLimit: Int = MeetingTimeline.maximumSamples, limit: Int = MeetingTimeline.maximumSamples
  ) {
    self.gapLimit = gapLimit
    end = limit
  }

  public mutating func place(count: Int, at seconds: Double) -> Placement {
    guard seconds.isFinite, count > 0 else { return Placement(pad: 0, drop: 0, keep: 0) }
    let raw = Int((max(0, seconds) * Double(rate)).rounded())
    var target = raw - shift
    var drop = 0
    var rewound = 0
    var behind = length - target
    if behind > Self.overlapTolerance {
      if let pending = pendingShift, abs(raw - pending - length) <= Self.overlapTolerance {
        shift = pending
        pendingShift = nil
        target = raw - shift
        behind = length - target
      } else {
        rewound = behind
        pendingShift = raw - length
        target = length
        behind = 0
      }
    } else {
      pendingShift = nil
    }
    if behind > 0 { drop = min(count, behind) }
    let gap = max(0, target - length)
    let pad = min(gap, gapLimit, max(0, end - length))
    shift += gap - pad
    let room = max(0, end - length - pad)
    let keep = min(count - drop, room)
    length += pad + keep
    return Placement(pad: pad, drop: drop, keep: keep, rewound: rewound)
  }
}
