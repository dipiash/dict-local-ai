# Third-party notices

Dict Local AI source: MIT (LICENSE). The application's source license does not grant rights to third-party models, binaries or assets.

## Project artwork

The project owner generated the following images with ChatGPT for Dict Local AI:

- `Resources/App/AppIcon.icns` — macOS app icon
- `Resources/App/BrandMark.png` — in-app logo
- `Resources/Installer/DMGBackground.png` — DMG installer background

## Speech models (downloaded separately)

- Parakeet Ultra: [Moondream / M87 Labs](https://huggingface.co/moondream/parakeet-ultra), based on [NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3). The model's stated license is [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Core ML conversion: [FluidInference](https://huggingface.co/FluidInference/parakeet-ultra-coreml).
- Nemotron 3 Diarization: [NVIDIA](https://huggingface.co/nvidia/nemotron-3-diarization) and [FluidInference Core ML conversion](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml). The stated model license is NVIDIA Open Model Data Weights License 1.1. Review the model card and license at the actual downloaded revision.

- WeSpeaker ResNet34-LM (downloaded for voice profiles): [WeSpeaker authors](https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The original model was trained on VoxCeleb2 dev; review the associated dataset terms independently. The application retrieves `wespeaker_v2.mlmodelc` from [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml) at revision `7eab74f3463c736418d0eb10296261ae581146c9`. Fluid Inference converted the intermediate [pyannote/wespeaker-voxceleb-resnet34-LM](https://huggingface.co/pyannote/wespeaker-voxceleb-resnet34-LM) checkpoint (revision `837717dd`) to Core ML using fixed input shapes, an integrated fbank frontend and 8-bit palettized weights. See the [upstream conversion notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md#legacy-artifacts).
- Silero VAD 6.3 (bundled for voice enrollment): [Silero Team](https://github.com/snakers4/silero-vad), MIT, Copyright (c) 2020-present Silero Team. The weights originate from the `silero-vad` 6.3 wheel; `task bench:silero-coreml` converts the model format to Core ML. The compiled model resides in `Resources/Models/silero_vad_v63.mlmodelc`. The full license is in `Resources/Licenses/Silero-VAD-6.3-MIT-LICENSE.txt` and is included in application builds.

Silero VAD is the only bundled model. The other models are installed at runtime. These notices do not imply endorsement by any upstream author.

## Swift dependency and system frameworks

[FluidAudio](https://github.com/FluidInference/FluidAudio) at commit `503b4bd1bbf7220882de39fe8ae6716aae4132da` is Apache-2.0. The main license and the pinned upstream notices for FastCluster, VBx and NemoTextProcessing are in `Resources/Licenses/`. Its manifest includes FastClusterWrapper, MachTaskSelfWrapper, a checksum-pinned NemoTextProcessing binary from [text-processing-rs v0.3.1](https://github.com/FluidInference/text-processing-rs/releases/tag/v0.3.1), and packaged resources. Inspect all applicable bundled third-party notices, Rust dependencies and resource licenses before redistributing a compiled app.

SQLite is a system library (public domain). Apple frameworks are provided by macOS. Build and evaluation tools (Homebrew, SwiftLint, ShellCheck, Task, Gitleaks, ds_store and mac_alias (MIT), optional pyannote.metrics and ffmpeg) are development dependencies and are not embedded in the distributed app. Their separate terms apply to their respective distributions.

Publication gate: confirm the license terms for the exact retrieved model revisions and all linked binary components. This notice is not a certification of redistribution rights.
