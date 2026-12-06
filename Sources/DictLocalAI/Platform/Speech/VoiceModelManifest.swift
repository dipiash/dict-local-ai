import Foundation

enum VoiceModelManifest {
  struct Folder {
    let folder: String
    let files: [String: String]
  }

  static let repository = "FluidInference/speaker-diarization-coreml"
  static let revision = "7eab74f3463c736418d0eb10296261ae581146c9"

  static let embedding = Folder(
    folder: "wespeaker_v2.mlmodelc",
    files: [
      "analytics/coremldata.bin":
        "d2b1fcde6121aea3ff0e14c1dc50d09dacb0314a2e89156353c31804230a422f",
      "coremldata.bin":
        "6feb2472a71fa9d8a84020c85206138a4f6261c565c9884bf518d59dd5838da7",
      "metadata.json":
        "ddc4858b4051254098015cd0b97080149839d697faf7b036f933190e70b26758",
      "model.mil":
        "2850f775d6ba659f01f616fed77ce6a45a25de3eb7e4bf3a4b07b658be4e13dd",
      "weights/weight.bin":
        "34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151",
    ])

  static let vad = Folder(
    folder: "silero_vad_v63.mlmodelc",
    files: [
      "analytics/coremldata.bin":
        "145d7d973d25449308e1dc1943099b535c2eea6afba71968adcfff1fd133f993",
      "coremldata.bin":
        "fb26b51a63bba93bcd80dd9be0bc2c99e150754a4b87845289b034e3781cba35",
      "metadata.json":
        "f5e693734ce6c4d4decafdbd462ebd2639d03483cab49e07ecffc8609add1578",
      "model.mil":
        "1a06697525115a0f15f032e92adf33b82fa6180a298110ee4a5e83009cc6d20f",
      "weights/weight.bin":
        "959f10cc85fcec2bb38d3c94b453f08535a5a1d930db023581c2172dca8b8b5d",
    ])

  static var bundles: [Folder] { [embedding, vad] }

  static var expectedDigests: [String: String] {
    Dictionary(
      uniqueKeysWithValues: bundles.flatMap { bundle in
        bundle.files.map { ("\(bundle.folder)/\($0.key)", $0.value) }
      })
  }

  static var weightsSHA256: String { embedding.files["weights/weight.bin"]! }
}
