# Comics Translator for iPhone

Translate comic pages on your iPhone with on-device text recognition and Apple Translation. Import images or CBZ, CBR, ZIP and RAR archives. Read the translated pages in the app or export a copy.

[Support](docs/support-ads.md) · [Privacy](docs/privacy-ads.md) · [AdMob integration](test_app/Sources/MobileAdsService.swift) · [Archive import](test_app/Sources/ComicImport.swift)

## Version 1.0 (25)

This source corresponds to the ad-supported build. It includes adaptive banners, a translation interstitial, consent controls and ad reporting. The public project substitutes Google sample identifiers for the live AdMob identifiers and omits the development team setting. The compiled detector has sanitized metadata and identical weights. Three unused artwork files are excluded. The earlier ad-free build has separate [support](docs/support.md) and [privacy](docs/privacy.md) pages.

## Build

Open BubbleLab.xcodeproj in Xcode 26.6, resolve the pinned Swift packages and select the BubbleLab scheme. Choose an iPhone simulator running iOS 18 or later. For a physical device, select your own signing team and unique bundle identifier. No Python installation, server or training dataset is needed to build the app.

All public configurations use test ads. For your own deployment, set GADApplicationIdentifier in test_app/Info.plist and replace the banner and translation IDs only inside the ADMOB_PRODUCTION branch of MobileAdsService.swift. Configure consent messages in your AdMob account and update the support and privacy links in ComicHome.swift. Keep test units for development and simulators.

## Licensing

Original app code is provided under [GNU AGPL v3](LICENSE) without warranty. The Xcode project fetches Google Mobile Ads, User Messaging Platform, ZIPFoundation and Unrar.swift. Third-party components retain their own terms. See the [software and artwork notices](test_app/Resources/Retro/Notices.txt) including the UnRAR restrictions, [font license](test_app/Resources/ComicFonts/OFL.txt) and [Google SDK terms](https://developers.google.com/admob/ios/download). App Store distribution compatibility and training data rights remain under review.

## Detector

Ultralytics YOLO11n-seg under AGPL v3 was fine-tuned in three stages for speech and narration and exported to Core ML. The training directory contains model checkpoints, run settings, training and preparation code. Local path metadata was replaced in the checkpoints and the exporter checks the new digest. See training/coreml_manifest.json for versions and original and redacted hashes. The initial upstream model was yolo11n-seg.pt. The training comics and annotations are excluded. Historical training snapshots also check a separate local baseline for accidental modification. They document training and require the original environment and datasets for full replay.

To regenerate the app weights on macOS with Python 3.11+ and compatible dependencies, use Ultralytics 8.4.176, torch 2.14.1 and coremltools 9.0. Only load trusted checkpoints.

    python3 scripts/export_bubble_detector.py
    xcrun coremlcompiler compile mobile_models/BubbleDetector.mlpackage mobile_models
    cmp mobile_models/BubbleDetector.mlmodelc/weights/weight.bin test_app/Resources/BubbleDetector.mlmodelc/weights/weight.bin

To use your own converted model, replace the BubbleDetector.mlmodelc directory under test_app/Resources before building. Match the input and output formats in ios/BubbleModelRunner.swift.
