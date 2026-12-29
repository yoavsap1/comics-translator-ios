"""Build and review visible-instance panel targets without changing saved books."""
import argparse
import hashlib
import html
import json
import math
from pathlib import Path
import shutil
import tempfile

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFont
from shapely.geometry import Polygon, box, mapping
from shapely.ops import unary_union

POLICY = 'panel-visible-instance-v1'
COLORS = ['#52d6ff', '#ffd166', '#ef709d', '#73e2a7', '#b1a0ff', '#ff9854', '#e2ef70']


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write(path, value):
    Path(path).write_text(json.dumps(value, indent=2)+'\n')


def visible_shapes(page):
    """Subtract higher scene footprints, including partial/boundary-touching cuts."""
    width, height = page['width'], page['height']
    panels = page['panels']
    ids = [p['id'] for p in panels]
    if len(ids) != len(set(ids)):
        raise ValueError('Duplicate panel IDs')
    shapes = []
    for p in panels:
        coords = p['extent_xy']
        if len(coords) < 3 or any(len(c) != 2 or not all(math.isfinite(v) for v in c)
                or not 0 <= c[0] <= width or not 0 <= c[1] <= height for c in coords):
            raise ValueError('Invalid/out-of-bounds panel extent')
        shape = Polygon(coords)
        if not shape.is_valid or shape.area < 4:
            raise ValueError('Invalid/empty panel extent')
        if type(p['z_order']) is not int or p['z_order'] < 0:
            raise ValueError('Invalid stacking order')
        parent = p.get('parent_id')
        if parent is not None:
            if parent not in ids or parent == p['id']:
                raise ValueError('Unknown/self parent')
            parent_panel = panels[ids.index(parent)]
            if parent_panel['z_order'] >= p['z_order']:
                raise ValueError('Parent must be behind child')
            if Polygon(parent_panel['extent_xy']).intersection(shape).area <= 0:
                raise ValueError('Inset must intersect its parent')
        shapes.append(shape)
    result = []
    for i, (p, shape) in enumerate(zip(panels, shapes)):
        for j in range(i):
            if p['z_order'] == panels[j]['z_order'] and shape.intersection(shapes[j]).area > 1:
                raise ValueError(f"Ambiguous same-layer overlap: {p['id']}/{panels[j]['id']}")
        front = [s for q, s in zip(panels, shapes) if q['z_order'] > p['z_order']]
        visible = shape.difference(unary_union(front)) if front else shape
        if visible.is_empty or visible.area < 4 or visible.geom_type not in ('Polygon', 'MultiPolygon'):
            raise ValueError('Panel is fully hidden or invalid')
        result.append(visible.intersection(box(0, 0, width, height)))
    return result


def raster_masks(page):
    """Pixel-center rasterization of footprints with explicit occlusion ownership.

    OpenCV coordinates are shifted by half a source pixel. Boundary ties on the
    same depth use stable panel ID order; they do not create overlapping targets.
    """
    visible_shapes(page)  # fail on semantic ambiguity before pixel tie-breaking
    w, h = page['width'], page['height']
    masks = np.zeros((len(page['panels']), h, w), dtype=np.uint8)
    occupied = np.zeros((h, w), dtype=bool)
    order = sorted(range(len(page['panels'])),
                   key=lambda i: (page['panels'][i]['z_order'], page['panels'][i]['id']), reverse=True)
    for i in order:
        points = np.rint((np.asarray(page['panels'][i]['extent_xy'])-.5)*256).astype(np.int32)
        cv2.fillPoly(masks[i], [points], 1, shift=8)
        masks[i][occupied] = 0
        occupied |= masks[i].astype(bool)
        if not masks[i].any():
            raise ValueError('Rasterized panel became empty')
    return masks


def mask_boxes(masks):
    boxes = []
    for mask in masks:
        y, x = np.where(mask)
        if len(x) == 0:
            raise ValueError('Empty mask')
        boxes.append([int(x.min()), int(y.min()), int(x.max()+1), int(y.max()+1)])
    return boxes


def target_frame(masks, size, ratio):
    """Source raster -> installed loader's long-side resize, center pad, stride."""
    _, h, w = masks.shape
    factor = size/max(h, w)
    nw, nh = min(math.ceil(w*factor), size), min(math.ceil(h*factor), size)
    left, top = round((size-nw)/2-.1), round((size-nh)/2-.1)
    framed = []
    for mask in masks:
        resized = cv2.resize(mask, (nw, nh), interpolation=cv2.INTER_NEAREST)
        plane = np.zeros((size, size), np.uint8)
        plane[top:top+nh, left:left+nw] = resized
        framed.append(cv2.resize(plane, (size//ratio, size//ratio), interpolation=cv2.INTER_NEAREST))
    return np.asarray(framed), (nw, nh, left, top)


def verify_approval(pilot, approval_path):
    pilot = Path(pilot)
    approval = json.loads(Path(approval_path).read_text())
    manifest = json.loads((pilot/'manifest.json').read_text())
    if (approval.get('manifest_sha256') != sha(pilot/'manifest.json')
            or approval.get('annotations_sha256') != sha(pilot/'annotations.json')
            or not str(approval.get('reviewer', '')).strip()
            or not approval.get('reviewed_at')):
        raise ValueError('Approval does not identify this exact pilot and reviewer')
    rows = approval.get('pages', [])
    if (len(rows) != len(manifest['pages']) or len({r['id'] for r in rows}) != len(rows)
            or {r['id'] for r in rows} != {p['id'] for p in manifest['pages']}
            or any(r.get('decision') != 'approved' for r in rows)):
        raise ValueError('All pilot pages require explicit human approval')
    return approval


def preview(page, masks, destination):
    with Image.open(page['source']) as image:
        image = image.convert('RGB')
    rgb = np.asarray(image).copy()
    for i, mask in enumerate(masks):
        color = np.array(tuple(int(COLORS[i % len(COLORS)][j:j+2], 16) for j in (1, 3, 5)))
        rgb[mask.astype(bool)] = (.72*rgb[mask.astype(bool)] + .28*color).astype(np.uint8)
        contours, _ = cv2.findContours(mask, cv2.RETR_LIST, cv2.CHAIN_APPROX_SIMPLE)
        cv2.drawContours(rgb, contours, -1, tuple(int(v) for v in color), 3)
    image = Image.fromarray(rgb)
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(size=max(22, page['width']//45))
    for p, mask in zip(page['panels'], masks):
        y, x = np.where(mask)
        draw.text((int(x[len(x)//2]), int(y[len(y)//2])), p['id'], fill='white',
                  stroke_fill='black', stroke_width=2, font=font)
    image.thumbnail((1000, 1500))
    image.save(destination, quality=92)


def build(drafts_path, output, legacy_dataset=None, size=960, mask_ratio=2):
    drafts_path, output = Path(drafts_path).resolve(), Path(output).resolve()
    if output.exists():
        raise ValueError(f'Output exists: {output}')
    document = json.loads(drafts_path.read_text())
    if document['policy_version'] != POLICY or size % 32 or mask_ratio not in (1, 2, 4) or size < 32:
        raise ValueError('Unsupported policy or training frame')
    pages = document['pages']
    if not pages or len({p['id'] for p in pages}) != len(pages):
        raise ValueError('Empty/duplicate pages')
    groups, pixels, hashes = {}, set(), set()
    for p in pages:
        if p['split'] not in ('train', 'val', 'diagnostic'):
            raise ValueError('Invalid split')
        if p['book_group'] in groups and groups[p['book_group']] != p['split']:
            raise ValueError('Book group crosses splits')
        groups[p['book_group']] = p['split']
        p['source'] = str(Path(p['source']).resolve())
        p['source_sha256'] = sha(p['source'])
        with Image.open(p['source']) as image:
            if image.getexif().get(274, 1) != 1:
                raise ValueError('Source orientation must be normalized')
            image = image.convert('RGB')
            p['width'], p['height'] = image.size
            key = hashlib.sha256(str(image.size).encode()+image.tobytes()).hexdigest()
        if key in pixels or p['source_sha256'] in hashes:
            raise ValueError('Duplicate page pixels/bytes')
        pixels.add(key); hashes.add(p['source_sha256'])
        p['pixel_sha256'] = key
        p['review_status'] = 'assistant_reviewed_draft_pending_human'
        visible_shapes(p)
    if not any(p['split'] == 'train' for p in pages) or not any(p['split'] == 'val' for p in pages):
        raise ValueError('Nonempty train/val required')
    legacy = []
    if legacy_dataset:
        data = Path(legacy_dataset).resolve()
        # Replay historical train only; do not relabel legacy data as approved gold.
        for source in sorted((data/'images/train').glob('*')):
            if not source.is_file():
                continue
            label = data/'labels/train'/f'{source.stem}.txt'
            if sha(source) in hashes:
                raise ValueError('Pilot/legacy byte duplicate')
            with Image.open(source) as image:
                image = image.convert('RGB')
                key = hashlib.sha256(str(image.size).encode()+image.tobytes()).hexdigest()
            if key in pixels:
                raise ValueError('Pilot/legacy pixel duplicate')
            legacy.append(dict(source=str(source), source_sha256=sha(source),
                               label=str(label), label_sha256=sha(label),
                               split='train', status='historical_training_replay_no_new_approval_claim'))
    output.parent.mkdir(parents=True, exist_ok=True)
    temp = Path(tempfile.mkdtemp(prefix='.panel-pilot-', dir=output.parent))
    try:
        for name in ('previews', 'masks', 'source_previews', 'mask_previews'):
            (temp/name).mkdir()
        for split in ('train', 'val', 'diagnostic'):
            (temp/'dataset/images'/split).mkdir(parents=True)
            (temp/'dataset/labels'/split).mkdir(parents=True)
        ledger = []
        for p in pages:
            key = p['source_sha256']
            masks = raster_masks(p)
            boxes = mask_boxes(masks)
            np.savez_compressed(temp/'masks'/f'{key}.npz', packed=np.packbits(masks, axis=2), shape=masks.shape)
            p['masks_sha256'] = sha(temp/'masks'/f'{key}.npz')
            p['visible_geometry'] = [mapping(s) for s in visible_shapes(p)]
            p['visible_boxes_xyxy'] = boxes
            image_path = output/'dataset/images'/p['split']/(key+Path(p['source']).suffix.lower())
            (temp/'dataset/images'/p['split']/image_path.name).symlink_to(p['source'])
            lines = []
            for x1, y1, x2, y2 in boxes:
                # Carrier rectangles supply correct classes/boxes only. Mask planes
                # are mandatory and supplied by VisiblePanelDataset, never these rings.
                coords = [x1,y1,x2,y1,x2,y2,x1,y2]
                lines.append('0 '+' '.join(f'{v/(p["width"] if i%2==0 else p["height"]):.9f}' for i,v in enumerate(coords)))
            (temp/'dataset/labels'/p['split']/f'{key}.txt').write_text('\n'.join(lines)+'\n')
            preview(p, masks, temp/'previews'/f'{key}.jpg')
            for i, mask in enumerate(masks):
                Image.fromarray(mask*255).convert('1').save(temp/'mask_previews'/f'{key}-{i}.png')
            with Image.open(p['source']) as image:
                image = image.convert('RGB'); image.thumbnail((1000,1500)); image.save(temp/'source_previews'/f'{key}.jpg', quality=92)
            ledger.append(dict(id=p['id'], key=key, split=p['split'], source=p['source'],
                               panels=len(p['panels']), source_sha256=key))
        for r in legacy:
            key = 'legacy_'+r['source_sha256']
            (temp/'dataset/images/train'/(key+Path(r['source']).suffix.lower())).symlink_to(r['source'])
            # Own label copy prevents cache/label changes from touching shared data.
            shutil.copyfile(r['label'], temp/'dataset/labels/train'/f'{key}.txt')
        write(temp/'annotations.json', document)
        manifest = dict(policy_version=POLICY, status='draft_pending_human_approval',
                        source_drafts_sha256=sha(drafts_path), annotations_sha256=sha(temp/'annotations.json'),
                        pages=ledger, legacy_replay=legacy, training_started=False,
                        dataset_adapter_required=True, carrier_labels_are_not_mask_ground_truth=True,
                        limitations=['Other-title pages are assistant-viewed, not blind holdout.',
                                     'Legacy issue membership and starting-checkpoint title exposure are not fully audited.',
                                     'Legacy replay lacks modern approval metadata.',
                                     'Same-source grouping and exact byte/pixel dedup do not prove absence of near duplicates.'],
                        recipe=dict(imgsz=size, mask_ratio=mask_ratio, overlap_mask=False,
                                    epochs=12, batch=2, nbs=2, optimizer='AdamW', lr0=.0001,
                                    warmup_epochs=0, workers=0, cache=False, amp=False,
                                    mosaic=0, mixup=0, copy_paste=0, fliplr=0, flipud=0,
                                    scale=0, translate=0, degrees=0, shear=0, perspective=0,
                                    rect=False, seed=42, deterministic=True, plots=False, save_period=-1))
        write(temp/'manifest.json', manifest)
        write(temp/'dataset/data.yaml', dict(path=str(output/'dataset'), train='images/train',
              val='images/val', names={0:'panel'}, nc=1, visible_panel_pilot=str(output)))
        render_review(temp, output)
        if output.exists():
            raise ValueError('Output appeared during build')
        temp.rename(output)
    except BaseException:
        shutil.rmtree(temp, ignore_errors=True)
        raise
    return manifest


def render_review(directory, final_path):
    directory = Path(directory)
    doc = json.loads((directory/'annotations.json').read_text())
    manifest = json.loads((directory/'manifest.json').read_text())
    context = dict(manifest_sha256=sha(directory/'manifest.json'),
                   annotations_sha256=sha(directory/'annotations.json'),
                   pages=[dict(id=p['id'], decision='pending') for p in manifest['pages']])
    parts = ['''<!doctype html><html lang="en"><meta charset="utf-8"><title>Panel mask pilot review</title>
<style>body{background:#111827;color:#edf2f7;font:17px system-ui;margin:28px auto;max-width:1400px;padding:20px}p{line-height:1.5}.pair{display:grid;grid-template-columns:1fr 1fr;gap:12px}img{width:100%}select,input,button{font:inherit;padding:9px;margin:8px}article{border-top:1px solid #64748b;margin-top:30px}button{cursor:pointer}li{margin:7px 0}</style>
<h1>Corrected panel mask pilot</h1><p>Draft targets for human review. Left: original; right: visible instance masks. Background cutouts stay transparent and genuine insets stay separate. Each scene remains one instance, including disconnected pieces. Caption/balloon contents are retained as part of their scene footprint. Check borders, missing scenes, inset relationships and all background components before approval.</p>
<p>No training or production replacement has run for this export. These pages were assistant-viewed and are not blind evaluation. Legacy replay is historical training data, with its original provenance limitations.</p>''']
    for p in doc['pages']:
        key = p['source_sha256']
        parts.append(f'<article><h2>{html.escape(p["id"])} — {p["split"]}, {len(p["panels"])} scenes</h2><p>{html.escape(p.get("notes", ""))}</p><p>{len(p.get("rejected_candidates", []))} rejected duplicate/edge-strip candidates. These are not empty-background crops or a new object class; the corrected full-page instances provide their training supervision.</p><div class="pair"><img src="source_previews/{key}.jpg" alt="Original page"><img src="previews/{key}.jpg" alt="Visible instance masks"></div><ul>')
        for i, panel in enumerate(p['panels']):
            parts.append(f'<li style="color:{COLORS[i%len(COLORS)]}">{panel["id"]}: parent={html.escape(str(panel.get("parent_id")))}, layer={panel["z_order"]}. {html.escape(panel.get("notes", ""))}</li>')
        options=''.join(f'<option value="mask_previews/{key}-{i}.png">{panel["id"]}</option>' for i,panel in enumerate(p['panels']))
        parts.append(f'</ul><details><summary>Inspect individual mask silhouettes (white = scene, black = excluded)</summary><select onchange="this.parentElement.querySelector(\'img\').src=this.value">{options}</select><img style="max-width:500px;display:block" src="mask_previews/{key}-0.png" alt="Individual mask silhouette"></details><label>Review this page <select data-page="{html.escape(p["id"], quote=True)}"><option value="pending">Pending</option><option value="approved">Approve masks</option><option value="needs_changes">Needs changes</option></select></label></article>')
    parts.append('<p>Reviewer <input id="reviewer" placeholder="Your name"><button id="download">Download review decisions</button><span id="status"></span></p>')
    payload = json.dumps(context).replace('<', '\\u003c')
    parts.append('''<script>const context='''+payload+''';document.querySelector('#download').onclick=()=>{const reviewer=document.querySelector('#reviewer').value.trim();if(!reviewer){document.querySelector('#status').textContent='Enter your name.';return}const pages=[...document.querySelectorAll('select[data-page]')].map(e=>({id:e.dataset.page,decision:e.value}));const review={...context,reviewer,reviewed_at:new Date().toISOString(),pages};const blob=new Blob([JSON.stringify(review,null,2)+'\\n'],{type:'application/json'});const a=document.createElement('a');a.href=URL.createObjectURL(blob);a.download='panel-pilot-review.json';a.click();setTimeout(()=>URL.revokeObjectURL(a.href),1000);document.querySelector('#status').textContent=pages.every(p=>p.decision==='approved')?'Approval exported.':'Review exported; training remains blocked.'};</script></html>''')
    (directory/'review.html').write_text('\n'.join(parts))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--drafts', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--legacy-dataset', type=Path)
    p.add_argument('--imgsz', type=int, default=960)
    p.add_argument('--mask-ratio', type=int, default=2)
    a = p.parse_args()
    result = build(a.drafts, a.output, a.legacy_dataset, a.imgsz, a.mask_ratio)
    print(json.dumps(dict(pages=len(result['pages']), replay=len(result['legacy_replay']), status=result['status'])))


if __name__ == '__main__':
    main()
