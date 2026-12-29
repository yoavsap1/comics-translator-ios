"""Training-only canonical mask adapter; carrier polygons are never mask targets.

Geometry augmentation is deliberately disabled in this pilot. No production
inference or saved-book polygon schema is changed.
"""
import json
from pathlib import Path

import cv2
import numpy as np
import torch
from ultralytics.data.dataset import YOLODataset
from ultralytics.models.yolo.segment import SegmentationTrainer, SegmentationValidator

from pipeline_v2.annotation.panel_pilot import mask_boxes, sha, target_frame


def validate_inventory(pilot):
    """Bind the files actually loaded, not just the shared originals, to review."""
    pilot = Path(pilot).resolve()
    manifest = json.loads((pilot/'manifest.json').read_text())
    if sha(pilot/'annotations.json') != manifest['annotations_sha256']:
        raise ValueError('Frozen annotations changed')
    document = json.loads((pilot/'annotations.json').read_text())
    pages = {p['id']: p for p in document['pages']}
    if set(pages) != {p['id'] for p in manifest['pages']}:
        raise ValueError('Manifest/annotation page inventory differs')
    config = json.loads((pilot/'dataset/data.yaml').read_text())
    if (Path(config['path']).resolve() != pilot/'dataset'
            or Path(config['visible_panel_pilot']).resolve() != pilot
            or config['train'] != 'images/train' or config['val'] != 'images/val'):
        raise ValueError('Dataset config points outside frozen pilot')
    expected = {s: {} for s in ('train', 'val', 'diagnostic')}
    for row in manifest['pages']:
        p = pages[row['id']]
        if any(p[k] != row[k] for k in ('source', 'source_sha256', 'split')):
            raise ValueError('Manifest/page split or source differs')
        coords = []
        for x1,y1,x2,y2 in p['visible_boxes_xyxy']:
            values = [x1,y1,x2,y1,x2,y2,x1,y2]
            coords.append('0 '+' '.join(f'{v/(p["width"] if i%2==0 else p["height"]):.9f}'
                                        for i,v in enumerate(values)))
        expected[p['split']][p['source_sha256']] = (p, '\n'.join(coords)+'\n')
    for row in manifest['legacy_replay']:
        if sha(row['label']) != row['label_sha256']:
            raise ValueError('Shared historical label changed')
        expected['train']['legacy_'+row['source_sha256']] = (row, None)
    for split, entries in expected.items():
        images = list((pilot/'dataset/images'/split).iterdir())
        labels = list((pilot/'dataset/labels'/split).iterdir())
        if (len(images) != len(entries) or {p.stem for p in images} != set(entries)
                or {p.name for p in labels} != {key+'.txt' for key in entries}):
            raise ValueError(f'Exact dataset inventory/split differs: {split}')
        for image in images:
            row, carrier = entries[image.stem]
            if (image.resolve() != Path(row['source']).resolve()
                    or sha(image) != row['source_sha256']):
                raise ValueError('Actual training image target/hash differs')
            label = pilot/'dataset/labels'/split/(image.stem+'.txt')
            if carrier is not None:
                if label.read_text() != carrier:
                    raise ValueError('Canonical carrier label changed')
            elif sha(label) != row['label_sha256']:
                raise ValueError('Copied historical label changed')
        # Owned regenerable caches must not bypass byte-level checks above.
        (pilot/'dataset/labels'/f'{split}.cache').unlink(missing_ok=True)
    return manifest


def read_masks(pilot, page):
    path = Path(pilot)/'masks'/f"{page['source_sha256']}.npz"
    if sha(path) != page['masks_sha256']:
        raise ValueError('Canonical mask file changed')
    with np.load(path, allow_pickle=False) as saved:
        shape = tuple(int(v) for v in saved['shape'])
        return np.unpackbits(saved['packed'], axis=2)[:, :, :shape[2]].reshape(shape)


class VisiblePanelDataset(YOLODataset):
    def __init__(self, *args, **kwargs):
        self.pilot = Path(kwargs['data']['visible_panel_pilot'])
        manifest = json.loads((self.pilot/'manifest.json').read_text())
        if sha(self.pilot/'annotations.json') != manifest['annotations_sha256']:
            raise ValueError('Annotations changed after manifest freeze')
        document = json.loads((self.pilot/'annotations.json').read_text())
        self.canonical_pages = {p['source_sha256']: p for p in document['pages']}
        self.ratio = kwargs['hyp'].mask_ratio
        if kwargs['hyp'].overlap_mask:
            raise ValueError('Pilot requires overlap_mask=False')
        # Keep image/box transform geometry deterministic for train and val.
        kwargs.update(augment=False, rect=False, cache=False, pad=0.0)
        super().__init__(*args, **kwargs)

    def __getitem__(self, index):
        sample = super().__getitem__(index)
        key = Path(sample['im_file']).stem
        if key not in self.canonical_pages:
            if not key.startswith('legacy_'):
                raise ValueError('Page missing canonical masks')
            return sample  # historical replay keeps historical polygon targets
        page = self.canonical_pages[key]
        if sha(page['source']) != page['source_sha256']:
            raise ValueError('Source changed after pilot freeze')
        masks = read_masks(self.pilot, page)
        targets, (nw, nh, left, top) = target_frame(masks, self.imgsz, self.ratio)
        if (tuple(sample['ori_shape']) != (page['height'], page['width'])
                or tuple(sample['img'].shape[-2:]) != (self.imgsz, self.imgsz)
                or len(sample['cls']) != len(masks)):
            raise ValueError('Loader frame/count differs from canonical target contract')
        ratio_pad = sample['ratio_pad']
        if (tuple(ratio_pad[1]) != (left, top)
                or not np.allclose(ratio_pad[0], (nh/page['height'], nw/page['width']))):
            raise ValueError('Installed loader letterbox transform changed')
        b = np.asarray(mask_boxes(masks), dtype=np.float32)
        b[:, [0,2]] = b[:, [0,2]]*nw/page['width']+left
        b[:, [1,3]] = b[:, [1,3]]*nh/page['height']+top
        xywh = np.column_stack(((b[:,0]+b[:,2])/2, (b[:,1]+b[:,3])/2,
                               b[:,2]-b[:,0], b[:,3]-b[:,1]))/self.imgsz
        if not np.allclose(sample['bboxes'].numpy(), xywh, atol=2e-6):
            raise ValueError('Carrier class/box order differs from canonical mask order')
        sample['bboxes'] = torch.from_numpy(xywh.astype(np.float32))
        sample['masks'] = torch.from_numpy(targets)
        if (targets.reshape(len(masks), -1).sum(axis=1) == 0).any():
            raise ValueError('Inset vanished at training resolution')
        if targets.sum(axis=0).max() > 1:
            raise ValueError('Visible masks overlap')
        return sample


def build_dataset(args, data, image_path, batch, stride=32):
    return VisiblePanelDataset(img_path=image_path, imgsz=args.imgsz, batch_size=batch,
          hyp=args, augment=False, rect=False, cache=False, single_cls=False,
          stride=stride, pad=0.0, prefix='visible-panel: ', task='segment', data=data)


class VisiblePanelValidator(SegmentationValidator):
    def build_dataset(self, img_path, mode='val', batch=None):
        return build_dataset(self.args, self.data, img_path, batch, self.stride)


class VisiblePanelTrainer(SegmentationTrainer):
    def build_dataset(self, img_path, mode='train', batch=None):
        return build_dataset(self.args, self.data, img_path, batch)

    def get_validator(self):
        from copy import copy
        return VisiblePanelValidator(self.test_loader, save_dir=self.save_dir,
                                     args=copy(self.args), _callbacks=self.callbacks)

    def optimizer_step(self):
        super().optimizer_step()
        self.measured_updates = getattr(self, 'measured_updates', 0)+1


def verify_loader(pilot):
    """Exercise actual YOLODataset/Format and collate, plus independent mask warp."""
    from ultralytics.cfg import get_cfg
    pilot = Path(pilot).resolve()
    manifest = validate_inventory(pilot)
    annotations = json.loads((pilot/'annotations.json').read_text())
    pages = {p['source_sha256']: p for p in annotations['pages']}
    data = json.loads((pilot/'dataset/data.yaml').read_text())
    cfg = get_cfg(overrides={'task':'segment', **manifest['recipe']})
    records = []
    for split in ('train', 'val'):
        dataset = build_dataset(cfg, data, str(pilot/'dataset/images'/split), 2)
        for i, file in enumerate(dataset.im_files):
            key = Path(file).stem
            if key not in pages:
                continue
            page = pages[key]
            sample = dataset[i]
            masks = read_masks(pilot, page)
            # Independent affine inverse mapping into the source pixel grid.
            # Target pixel nearest mapping must match the two-stage canonical warp.
            ratio_pad = sample['ratio_pad']
            sy, sx = ratio_pad[0]; left, top = ratio_pad[1]
            nh, nw = round(page['height']*sy), round(page['width']*sx)
            size, ratio = cfg.imgsz, cfg.mask_ratio
            ys = np.arange(size//ratio)*ratio-top
            xs = np.arange(size//ratio)*ratio-left
            valid_y, valid_x = (ys >= 0)&(ys < nh), (xs >= 0)&(xs < nw)
            yi = np.clip(np.floor(ys*page['height']/nh).astype(int),0,page['height']-1)
            xi = np.clip(np.floor(xs*page['width']/nw).astype(int),0,page['width']-1)
            expected = masks[:, yi[:,None], xi[None,:]]*(valid_y[:,None]&valid_x[None,:])
            actual = sample['masks'].numpy()
            differences = int(np.count_nonzero(expected != actual))
            if differences:
                raise ValueError(f'Independent loader mask mismatch: {differences} pixels')
            # Exercise collate interface expected by the segmentation trainer.
            batch = dataset.collate_fn([sample, sample])
            if len(batch['masks']) != 2*len(masks):
                raise ValueError('Collate lost an instance')
            records.append(dict(id=page['id'], split=split, masks=len(masks),
                         mask_shape=list(actual.shape), differing_pixels=differences,
                         overlap_pixels=int((actual.sum(axis=0)>1).sum()),
                         foreground_pixels=[int(v) for v in actual.reshape(len(masks),-1).sum(axis=1)]))
    report = dict(status='passed', manifest_sha256=sha(pilot/'manifest.json'),
                  annotations_sha256=sha(pilot/'annotations.json'),
                  adapter_sha256=sha(__file__), records=records,
                  training_started=False, approval_required=True)
    if {r['id'] for r in records} != {p['id'] for p in annotations['pages']}:
        raise ValueError('Loader did not verify every canonical page')
    (pilot/'loader-verification.json').write_text(json.dumps(report,indent=2)+'\n')
    return report
