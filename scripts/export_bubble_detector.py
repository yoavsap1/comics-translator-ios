#!/usr/bin/env python3
"""Export the existing ComicAI bubble segmenter without modifying ComicAI."""
import argparse
import hashlib
import json
import os
import shutil
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECKPOINT = ROOT / 'training/runs/bubble_large_letter_20261114_v1/weights/best.pt'
EXPECTED_SHA = 'e4fd3e483a988b0329f85e1f56c3457dbf3808b9d04bc06a45e159c3312fb460'
CLASSES = {0: 'speech', 1: 'narration'}
SIZE = 640


def sha(path):
    with path.open('rb') as handle:
        return hashlib.file_digest(handle, 'sha256').hexdigest()


def offline_environment():
    cache = ROOT / '.conversion/yolo'
    cache.mkdir(parents=True, exist_ok=True)
    os.environ['YOLO_CONFIG_DIR'] = str(cache)
    os.environ['YOLO_AUTOINSTALL'] = 'False'
    os.environ['YOLO_OFFLINE'] = 'True'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--checkpoint', type=Path, default=CHECKPOINT)
    p.add_argument('--format', choices=('torchscript', 'coreml'), default='coreml')
    p.add_argument('--output-dir', type=Path, default=ROOT / 'mobile_models')
    p.add_argument('--force', action='store_true')
    a = p.parse_args()
    offline_environment()
    if a.format == 'coreml':
        try:
            import coremltools  # noqa: F401
        except ImportError as exc:
            p.exit(2, f'Core ML export requires coremltools>=9.0 in this Python environment: {exc}\n')
    from ultralytics import YOLO, __version__ as yolo_version, settings
    import torch
    settings.update({'sync': False})
    checkpoint = a.checkpoint.expanduser().resolve()
    if not checkpoint.is_file():
        p.error(f'Checkpoint not found: {checkpoint}')
    digest = sha(checkpoint)
    if digest != EXPECTED_SHA:
        p.error('Checkpoint does not match the approved ComicAI production SHA-256.')
    out = a.output_dir.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=True)
    suffix = '.mlpackage' if a.format == 'coreml' else '.torchscript'
    final = out / f'BubbleDetector{suffix}'
    manifest = out / f'{a.format}_manifest.json'
    if (final.exists() or manifest.exists()) and not a.force:
        p.error(f'Output already exists: {final}. Use --force to overwrite.')
    # Ultralytics strips apostrophes from model paths; stage the model
    # in a temporary directory outside the project path.
    with tempfile.TemporaryDirectory(prefix='comic-bubble-export-') as directory:
        working_checkpoint = Path(directory) / 'BubbleDetector.pt'
        shutil.copy2(checkpoint, working_checkpoint)
        model = YOLO(str(working_checkpoint))
        if model.task != 'segment' or model.names != CLASSES:
            p.error(f'Unexpected source model: task={model.task!r}, classes={model.names!r}')
        options = dict(format=a.format, imgsz=SIZE, batch=1, device='cpu',
                       dynamic=False, nms=False)
        if a.format == 'coreml':
            options['quantize'] = 16  # FP16 ML Program, keep raw masks and scores
        exported = Path(model.export(**options))
        if not exported.exists():
            raise RuntimeError('Exporter returned no artifact')
        if final.exists():
            if final.is_dir():
                shutil.rmtree(final)
            else:
                final.unlink()
        shutil.move(str(exported), str(final))
    manifest.write_text(json.dumps({
        'source_checkpoint': str(checkpoint), 'source_sha256': digest,
        'format': a.format, 'artifact': final.name,
        'precision': 'fp16' if a.format == 'coreml' else 'fp32',
        'size_bytes': sum(x.stat().st_size for x in final.rglob('*') if x.is_file()) if final.is_dir() else final.stat().st_size,
        'input': {'batch': 1, 'width': SIZE, 'height': SIZE, 'color': 'RGB', 'letterbox_fill': 114},
        'classes': CLASSES, 'task': 'instance_segmentation',
        'postprocessing': {'confidence': .50, 'class_aware_nms_iou': .70, 'max_detections': 300,
                           'source_resolution_masks': True, 'nms_embedded': False},
        'ultralytics_version': yolo_version, 'torch_version': torch.__version__,
        'note': 'Fixed 640x640 raw segmentation output. Run parity tests before using in an iOS application.'
    }, indent=2) + '\n')
    print(f'Exported {final}\nManifest: {manifest}')


if __name__ == '__main__':
    main()
