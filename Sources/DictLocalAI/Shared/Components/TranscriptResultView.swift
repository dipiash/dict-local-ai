import DictCore
import SwiftUI

struct TranscriptResultView: View {
  let transcript: FileTranscript
  var usageScreen: UsageTelemetry.Screen = .workspace
  var editable = false
  var rename: (String, String) -> Void = { _, _ in }
  var editText: ((Int, String) -> Void)?
  var assignSpeaker: ((Int, String?) -> Void)?
  var addSpeaker: ((Int) -> Void)?
  var playFromTimestamp: ((Double) -> Void)?
  var profileNames: [String: String] = [:]
  var speakerExtras: ((String) -> AnyView)?
  var body: some View {
    let shown = profileNames.isEmpty ? transcript : transcript.showingProfileNames(profileNames)
    VStack(alignment: .leading) {
      if (editable || speakerExtras != nil) && !transcript.speakerIDs.isEmpty {
        DisclosureGroup(L10n.text("transcript.speaker-names")) {
          ScrollView {
            ForEach(transcript.speakerIDs, id: \.self) { id in
              VStack(alignment: .leading) {
                if editable {
                  TextField(
                    shown.speakerTitle(id),
                    text: Binding(
                      get: { transcript.speakerNames[id] ?? "" }, set: { rename(id, $0) })
                  )
                  .onSubmit { UsageTelemetry.action(usageScreen, .confirmSpeakerName) }
                } else {
                  Text(shown.speakerTitle(id))
                }
                if editable, let candidate = transcript.speakerNameSuggestions[id],
                  (transcript.speakerNames[id] ?? "").isEmpty
                {
                  Button(L10n.text("transcript.confirm-name", "\(candidate)")) {
                    UsageTelemetry.action(usageScreen, .confirmSpeakerName)
                    rename(id, candidate)
                  }.font(
                    AppStyle.caption)
                }
                speakerExtras?(id)
              }
            }
          }.frame(maxHeight: DesignTokens.Layout.speakerNameMaximumHeight)
        }
      }
      ScrollView(.vertical) {
        LazyVStack(alignment: .leading, spacing: AppStyle.spacing) {
          ForEach(transcript.segments.indices, id: \.self) { index in
            let segment = transcript.segments[index]
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
              HStack(spacing: DesignTokens.Spacing.xs) {
                Text(
                  "\(FileTranscript.segmentTime(segment.start))–\(FileTranscript.segmentTime(segment.end))"
                    + (transcript.speakerRecognitionEnabled == false
                      ? "" : " · \(shown.speakerTitle(segment.speakerID))")
                    + (segment.channel.map {
                      $0 == "microphone"
                        ? L10n.text("transcript.microphone") : L10n.text("transcript.system-audio")
                    } ?? "")
                )
                .font(AppStyle.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("transcript-segment-header-\(index)")
                if let playFromTimestamp {
                  Button {
                    playFromTimestamp(segment.start)
                  } label: {
                    Image(systemName: "play.fill")
                  }
                  .buttonStyle(.borderless)
                  .font(AppStyle.caption)
                  .help(L10n.text("history.listen-from-here"))
                  .accessibilityLabel(L10n.text("history.listen-from-here"))
                  .accessibilityIdentifier("history-segment-play-\(index)")
                }
              }
              if editable, transcript.speakerRecognitionEnabled != false,
                let assignSpeaker, let addSpeaker
              {
                Menu(L10n.text("transcript.change-speaker")) {
                  ForEach(transcript.speakerIDs, id: \.self) { speaker in
                    Button(shown.speakerTitle(speaker)) {
                      UsageTelemetry.action(usageScreen, .assignSpeaker)
                      assignSpeaker(index, speaker)
                    }
                  }
                  Divider()
                  Button(L10n.text("transcript.new-speaker")) {
                    UsageTelemetry.action(usageScreen, .addSpeaker)
                    addSpeaker(index)
                  }
                  Button(L10n.text("transcript.unknown-speaker")) {
                    UsageTelemetry.action(usageScreen, .clearSpeaker)
                    assignSpeaker(index, nil)
                  }
                }
                .font(AppStyle.caption)
              }
              if editable, let editText {
                TextField(
                  L10n.text("transcript.segment-text"),
                  text: Binding(
                    get: { segment.text }, set: { editText(index, $0) }), axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit { UsageTelemetry.action(usageScreen, .commitTextEdit) }
              } else {
                Text(segment.text)
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
      .scrollIndicators(.visible)
    }
  }
}
