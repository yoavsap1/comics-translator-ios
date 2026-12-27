"""Keep model computation on MPS; evaluate segmentation masks on CPU.

Avoid Metal zero-size buffer operations for empty detections/negative images.
No predictions or validation examples are filtered out.
"""
from copy import copy
from contextlib import contextmanager
import torch
from ultralytics.models.yolo.segment import SegmentationTrainer, SegmentationValidator


def to_cpu(value):
    if isinstance(value, torch.Tensor):
        return value.detach().cpu()
    if isinstance(value, dict):
        return {k: to_cpu(v) for k, v in value.items()}
    if isinstance(value, tuple):
        return tuple(to_cpu(v) for v in value)
    if isinstance(value, list):
        return [to_cpu(v) for v in value]
    return value


class MPSValidation(SegmentationValidator):
    @contextmanager
    def metric_device(self):
        original = self.device
        if original.type == 'mps':
            self.device = torch.device('cpu')
        try:
            yield
        finally:
            self.device = original

    def postprocess(self, preds):
        if self.device.type == 'mps':
            preds = to_cpu(preds)
        return super().postprocess(preds)

    def update_metrics(self, preds, batch):
        if self.device.type == 'mps':
            batch = to_cpu(batch)
        with self.metric_device():
            return super().update_metrics(preds, batch)

    def plot_val_samples(self, batch, ni):
        if self.device.type == 'mps':
            batch = to_cpu(batch)
        with self.metric_device():
            return super().plot_val_samples(batch, ni)

    def plot_predictions(self, batch, preds, ni, max_det=None):
        if self.device.type == 'mps':
            batch = to_cpu(batch)
        with self.metric_device():
            return super().plot_predictions(batch, preds, ni, max_det)


class MPSTrainer(SegmentationTrainer):
    def get_validator(self):
        return MPSValidation(self.test_loader, save_dir=self.save_dir,
                             args=copy(self.args), _callbacks=self.callbacks)
