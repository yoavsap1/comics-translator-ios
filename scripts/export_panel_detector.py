"""Export the box and confidence channels of ComicAI's selected panel segmenter."""
import argparse
import hashlib
import json
import os
import shutil
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECKPOINT = ROOT / "training/runs/panel_small_20_20261114/weights/best.pt"
SHA = "e4f1c9bc6468971a0567ed1ff85ad62a8a57df0b32c1d834ce001ef5465c09bb"
SIZE = 960


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, default=CHECKPOINT)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "mobile_models")
    args = parser.parse_args()
    path = args.checkpoint.expanduser().resolve()
    if hashlib.sha256(path.read_bytes()).hexdigest() != SHA:
        parser.error("Unexpected panel checkpoint digest")
    cache = ROOT / ".conversion/yolo"
    cache.mkdir(parents=True, exist_ok=True)
    os.environ.update(YOLO_CONFIG_DIR=str(cache), YOLO_AUTOINSTALL="False", YOLO_OFFLINE="True")
    import coremltools as ct
    import numpy as np
    import torch
    import ultralytics

    class ReaderBoxes(torch.nn.Module):
        def __init__(self, model):
            super().__init__()
            self.model = model

        def forward(self, image):
            boxes, _ = self.model(image)
            return boxes[:, :5, :]  # xywh and one panel score, in letterboxed pixels

    # Ultralytics may strip apostrophes from paths in the checkout.
    ultralytics.settings.update({"sync": False})
    with tempfile.TemporaryDirectory(prefix="comic-panel-export-") as directory:
        staged = Path(directory) / "PanelDetector.pt"
        shutil.copyfile(path, staged)
        yolo = ultralytics.YOLO(str(staged))
    if yolo.task != "segment" or yolo.names != {0: "panel"}:
        parser.error("Expected a single-class panel segmenter")
    model = yolo.model.cpu().float().eval().fuse()
    head = model.model[-1]
    head.export = True
    head.format = "torchscript"
    net = ReaderBoxes(model).eval().requires_grad_(False)
    sample = torch.zeros(1, 3, SIZE, SIZE)
    with torch.no_grad():
        assert net(sample).shape == (1, 5, 18900)
        traced = torch.jit.trace(net, sample, strict=False)
    exported = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        inputs=[ct.ImageType(name="image", shape=sample.shape, scale=1/255, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="panels", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16, skip_model_load=True)
    exported.short_description = "ComicAI panel boxes for guided reading (YOLO11s-seg)"
    exported.user_defined_metadata["checkpoint_sha256"] = SHA
    out = args.output_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    exported.save(str(out / "PanelDetector.mlpackage"))
    (out / "panel_manifest.json").write_text(json.dumps({
        "source_sha256": SHA, "model": "ComicAI panel_small_20_20261114",
        "input": {"size": SIZE, "letterbox": 114, "color": "RGB"},
        "output": "panels [1, 5, 18900] xywh in pixels and panel score",
        "confidence": 0.25, "iou": 0.70, "precision": "fp16",
        "ultralytics": ultralytics.__version__, "torch": torch.__version__, "coremltools": ct.__version__
    }, indent=2) + "\n")


if __name__ == "__main__":
    main()
