# Comics Translator for iPhone

Translate comic pages on your iPhone with on-device text recognition and Apple Translation. Import images or CBZ and ZIP archives, then read translated pages in the app.

[Support](docs/support.md) · [Privacy](docs/privacy.md)

Version 1.0 (23) is a source preview. App Store distribution and training data rights remain under review. Original code is licensed under GNU AGPL v3, without warranty. See LICENSE. This candidate removes advertising and RAR support from build 22. ZIPFoundation is MIT licensed. See test_app/Resources/Retro/Notices.txt for software notices and Pepper&Carrot artwork credits, and test_app/Resources/ComicFonts/OFL.txt under Resources for the font license.

## Build

Open BubbleLab.xcodeproj in Xcode 26.6, resolve the pinned ZIPFoundation package and select BubbleLab. For a personal device build choose your team and a unique bundle identifier. Use a separate identifier to avoid replacing an installed app. For a simulator build no team is needed. The compiled detector is included. No comics, Python environment or server are needed to compile.

For distribution set SOURCE_CODE_URL to the public source for this exact release and PRIVACY_POLICY_URL to the published policy in Xcode build settings. Empty values hide the links. Confirm both in Settings after archiving.

## Detector

Ultralytics YOLO11n-seg under AGPL v3 was fine-tuned in three stages for speech and narration and exported to Core ML. The training directory contains model checkpoints, run settings, training and preparation code. Local path metadata was replaced in the checkpoints and the exporter checks the new digest. See training/coreml_manifest.json for versions and original and redacted hashes. The initial upstream model was yolo11n-seg.pt. The training comics and annotations are excluded. Historical training snapshots also check a separate local baseline for accidental modification. They document training and require the original environment and datasets for full replay.

To regenerate the app weights on macOS with Python 3.11+ and compatible dependencies, use Ultralytics 8.4.176, torch 2.14.1 and coremltools 9.0. Only load trusted checkpoints.

    python3 scripts/export_bubble_detector.py
    xcrun coremlcompiler compile mobile_models/BubbleDetector.mlpackage mobile_models
    cmp mobile_models/BubbleDetector.mlmodelc/weights/weight.bin test_app/Resources/BubbleDetector.mlmodelc/weights/weight.bin

To use your own converted model, replace the BubbleDetector.mlmodelc directory under test_app/Resources before building. Match the input and output formats in ios/BubbleModelRunner.swift.
