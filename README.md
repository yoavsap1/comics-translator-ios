# Comics Translator for iPhone

Translate comic pages on your iPhone with on-device text recognition and Apple Translation. Read the translated pages in the app or export a copy.

[Support](docs/support-ads.md) · [Privacy](docs/privacy-ads.md) · [AdMob integration](test_app/Sources/MobileAdsService.swift) · [Import source](test_app/Sources/ComicImport.swift)

## What’s new in 1.4 (build 37)

- **Import several books at once.** Select PDFs, CBZ, CBR, ZIP and RAR files together. Loose images become one book in numeric filename order.
- **Choose which pages to translate.** Preview a page at full size, then translate the whole book or select a range.
- **Zoom in on sharper text.** New translations redraw lettering as you zoom. The reader also supports landscape orientation.
- **Keep your place.** Resume an interrupted translation or translate the whole book again as a separate copy.
- **Export from Ready to read.** Save a book as CBZ, PDF or ZIP, or share a single page.

See the [1.4 support guide](docs/support-ads.md) for step-by-step instructions.

## Public source code · 1.0 (build 33)

The code and build instructions below cover build 33. The 1.4 changes described above are not included in this snapshot.

Double-tap the artwork to read one panel at a time. The reader remembers your place and reading direction for each book. You can switch between original and translated pages, then export a page or a whole book.

This public snapshot uses Google test ad IDs in all iOS configurations and omits the signing team and three unused artwork files. Both Core ML detectors have the same weights as the TestFlight build. The bubble detector has redacted local paths. The earlier ad-free edition has separate [support](docs/support.md) and [privacy](docs/privacy.md) pages.

## Build

Open [BubbleLab.xcodeproj](BubbleLab.xcodeproj) in Xcode 26.6, resolve the pinned Swift packages and select the BubbleLab scheme. Choose an iPhone simulator running iOS 18 or later. For a physical device, select your own signing team and unique bundle identifier. Both compiled models are included. You can build the app without Python or a training dataset.

To reproduce the release compilation without signing, run this command from the repository root. Pass the C++ flag on the command line so it also applies to the UnRAR dependency. Build 33 disables RAR decryption and accepts only single-volume, unencrypted archives.

```sh
xcodebuild -project BubbleLab.xcodeproj -scheme BubbleLab -configuration Release \
  -destination 'generic/platform=iOS' -disableAutomaticPackageResolution \
  'OTHER_CPLUSPLUSFLAGS=$(inherited) -DRAR_NOCRYPT' CODE_SIGNING_ALLOWED=NO build
```

For a local Mac preview, choose the Debug configuration and Mac Catalyst on macOS 26 or later. The Mac preview uses a separate library and omits mobile ads.

For your own deployment, set GADApplicationIdentifier in test_app/Info.plist and replace the banner and translation IDs only inside the ADMOB_PRODUCTION branch of MobileAdsService.swift. Configure consent messages in your AdMob account and update the support and privacy links in ComicHome.swift. Keep test units for development and simulators.

## Licensing

Original app code is provided under [GNU AGPL v3](LICENSE) without warranty. The Xcode project fetches Google Mobile Ads, User Messaging Platform, ZIPFoundation and Unrar.swift. Third-party components retain their own terms. See the [software and artwork notices](test_app/Resources/Retro/Notices.txt) including the UnRAR restrictions, [font license](test_app/Resources/ComicFonts/OFL.txt) and [Google SDK terms](https://developers.google.com/admob/ios/download). App Store distribution compatibility and training data rights remain under review.

## Bubble detector

Ultralytics YOLO11n-seg under AGPL v3 was fine-tuned in three stages for speech and narration and exported to Core ML. The training directory contains model checkpoints, run settings, training and preparation code. Local path metadata was replaced in the checkpoints and the exporter checks the new digest. See training/coreml_manifest.json for versions and original and redacted hashes. The initial upstream model was yolo11n-seg.pt. The training comics and annotations are excluded. Historical training snapshots also check a separate local baseline for accidental modification. They document training and require the original environment and datasets for full replay.

To regenerate the app weights on macOS with Python 3.11+ and compatible dependencies, use Ultralytics 8.4.176, torch 2.14.1 and coremltools 9.0. Only load trusted checkpoints.

    python3 scripts/export_bubble_detector.py
    xcrun coremlcompiler compile mobile_models/BubbleDetector.mlpackage mobile_models
    cmp mobile_models/BubbleDetector.mlmodelc/weights/weight.bin test_app/Resources/BubbleDetector.mlmodelc/weights/weight.bin

To use your own converted model, replace the BubbleDetector.mlmodelc directory under test_app/Resources before building. Match the input and output formats in ios/BubbleModelRunner.swift.

## Panel detector

[PanelDetector.swift](ios/PanelDetector.swift) runs a fine-tuned Ultralytics YOLO11s-seg model on the original page. The [exporter](scripts/export_panel_detector.py) keeps the bounding boxes and confidence scores. It uses a 960 × 960 RGB input and produces a `[1, 5, 18900]` array. See the [conversion settings and checkpoint digest](training/panel_manifest.json).

Panel order follows the page gutters and reading direction. Irregular borders and insets can produce an incomplete or unexpected sequence. Panel detection affects reading only. Translations and exported files retain the full page.

The [training snapshot](training/runs/panel_small_20_20261114) includes the best checkpoint, the initial training command, the recipe and the settings from the resumed run. The checkpoint omits personal paths and private Git details. Its 561 model tensors are unchanged. The bundled Core ML metadata identifies the original checkpoint. The conversion manifest records both digests.

To regenerate the panel weights, use the same conversion environment as the bubble detector. Run these commands from the repository root.

```sh
python3 scripts/export_panel_detector.py
xcrun coremlcompiler compile mobile_models/PanelDetector.mlpackage mobile_models
cmp mobile_models/PanelDetector.mlmodelc/weights/weight.bin test_app/Resources/PanelDetector.mlmodelc/weights/weight.bin
```

The [mask preparation tool](training/pipeline_v2/annotation/panel_pilot.py), [dataset adapter](training/pipeline_v2/training/panel_mask_dataset.py) and [training runner](training/pipeline_v2/training/train_panel_pilot.py) document how the panel model was trained. The command paths are relative to `training/`. Retraining requires the upstream YOLO11s-seg checkpoint, a prepared dataset and review records. The source comics, annotations and reviewer records are excluded. You can regenerate the Core ML weights from the supplied checkpoint without those files.
