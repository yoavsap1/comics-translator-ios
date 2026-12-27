"""Generate image-derived body polygon proposals; never export training labels.

Original boxes only locate search regions. Color/contour proposals are not ground
truth: every polygon needs visual review, including any removed tail attachment.
"""
import argparse
from collections import Counter
import hashlib
import json
import math
import os
from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageDraw
from shapely.geometry import Polygon

ROOT = Path(__file__).resolve().parents[2]
POLICY = 'bubble-body-small-margin-v1'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate_polygon(points, width, height):
    if len(points) < 3 or any(len(p) != 2 or not all(math.isfinite(v) for v in p) for p in points):
        raise ValueError('Invalid polygon coordinates')
    if any(not (0 <= x < width and 0 <= y < height) for x, y in points):
        raise ValueError('Polygon outside image')
    p = Polygon(points)
    if not p.is_valid or p.area < 4:
        raise ValueError('Invalid or empty polygon')


def trace(rgb, bbox, class_id=0, exclusions=()):
    """Conservative local color tracing with explicit uncertainty; no ellipse fallback."""
    h, w = rgb.shape[:2]
    x1, y1, x2, y2 = bbox
    bw, bh = x2-x1, y2-y1
    if min(bw, bh) < 5:
        return None, ['source_box_too_small']
    pad = max(3, round(min(bw, bh)*.035))
    l, t = max(0, math.floor(x1)-pad), max(0, math.floor(y1)-pad)
    r, b = min(w, math.ceil(x2)+pad), min(h, math.ceil(y2)+pad)
    crop = rgb[t:b, l:r]
    lab = cv2.cvtColor(crop, cv2.COLOR_RGB2LAB).astype(np.float32)
    ch, cw = lab.shape[:2]
    # Candidate fill colors from the interior; text and outlines should not seed.
    inner = lab[ch//5:max(ch//5+1, ch*4//5), cw//5:max(cw//5+1, cw*4//5)].reshape(-1, 3)
    bright = inner[inner[:, 0] >= np.percentile(inner[:, 0], 50)]
    quant, counts = np.unique((bright//16).astype(int), axis=0, return_counts=True)
    colors = [np.median(bright[bright[:, 0] >= np.percentile(bright[:, 0], 80)], axis=0)]
    colors.append(np.median(inner[inner[:, 0] <= np.percentile(inner[:, 0], 20)], axis=0))
    best = None
    for color in colors:
        mask = (np.linalg.norm(lab-color, axis=2) < 18).astype('uint8')*255
        for points in exclusions:
            local = np.array(points, dtype=np.float32) - [l, t]
            cv2.fillPoly(mask, [np.rint(local).astype(np.int32)], 0)
        # Keep container ink as a barrier.
        # Keep thin ink boundaries intact; closing can leak into adjacent artwork.
        contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        for contour in contours:
            area = cv2.contourArea(contour)
            if area < bw*bh*.18:
                continue
            filled = np.zeros_like(mask)
            cv2.drawContours(filled, [contour], -1, 255, -1)
            center = filled[ch//3:ch*2//3, cw//3:cw*2//3]
            coverage = np.mean(center > 0)
            score = area*coverage
            if best is None or score > best[0]:
                best = score, filled
    if best is None:
        return None, ['no_reliable_fill_component']
    mask = best[1]
    radius = max(1, round(min(bw, bh)*(.015 if exclusions or class_id == 1 else .16)))
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2*radius+1, 2*radius+1))
    mask = cv2.morphologyEx(mask, cv2.MORPH_OPEN, kernel)
    margin = max(2, round(min(bw, bh)*.018))
    mask = cv2.dilate(mask, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (margin*2+1, margin*2+1)))
    for points in exclusions:
        local = np.array(points, dtype=np.float32) - [l, t]
        cv2.fillPoly(mask, [np.rint(local).astype(np.int32)], 0)
    contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if not contours:
        return None, ['body_removed_by_tail_filter']
    c = max(contours, key=cv2.contourArea)
    c = cv2.approxPolyDP(c, max(.65, min(bw, bh)*.006), True)
    points = [[int(x)+l, int(y)+t] for x, y in c[:, 0]]
    try:
        validate_polygon(points, w, h)
    except ValueError:
        return None, ['invalid_traced_geometry']
    flags = ['visual_review_required', 'check_tail_and_connection_cut']
    ratio = Polygon(points).area/(bw*bh)
    if ratio < .45 or ratio > 1.08:
        flags.append('unusual_area')
    edge = sum(x <= l+1 or y <= t+1 or x >= r-2 or y >= b-2 for x, y in points)
    if edge >= 3:
        flags.append('search_boundary_contact')
    return points, flags


def render(rgb, row, destination):
    im = Image.fromarray(rgb)
    draw = ImageDraw.Draw(im)
    for a in row['annotations']:
        p = a['polygon']
        color = '#00b85c' if a['class_id'] != 1 else '#008dff'
        if p:
            draw.line([tuple(v) for v in p+[p[0]]], fill=color, width=max(2, im.width//500))
        else:
            draw.rectangle(a['source_bbox'], outline='#ff3333', width=3)
        x, y = a['source_bbox'][:2]
        draw.text((x, max(0, y-13)), a['id'], fill=color, stroke_width=1, stroke_fill='black')
    im.thumbnail((1200, 1800))
    im.save(destination, quality=85)


def build(output, source_manifest):
    if output.exists():
        raise ValueError('Choose a new output directory')
    split_data = json.loads(source_manifest.read_text())
    sources = {}
    for p in (ROOT/'images').rglob('*'):
        if p.is_file() and p.suffix.lower() in {'.jpg','.jpeg','.png','.webp','.bmp'}:
            sources.setdefault(p.name, []).append(p)
    planned = []
    for split, data in split_data['splits'].items():
        for name in data['pages']:
            matches = sources.get(name, [])
            if len(matches) != 1:
                raise ValueError(f'{name}: expected one source image, got {len(matches)}')
            ap = ROOT/'data/annotations/bubbles'/f'{Path(name).stem}.json'
            original = json.loads(ap.read_text())
            with Image.open(matches[0]) as im:
                if im.size != (original['width'], original['height']):
                    raise ValueError(f'{name}: dimensions differ')
            planned.append((name, split, matches[0], ap, original))
    output.mkdir(parents=True)
    (output/'pages').mkdir(); (output/'previews').mkdir()
    manifest = dict(schema_version=1, policy=POLICY, status='automatic_drafts_not_training_ready',
                    body_only=True, source_manifest=str(source_manifest), source_manifest_sha256=digest(source_manifest),
                    excluded_unavailable_source_annotations=split_data.get('skipped_missing_images', []),
                    note='All polygons need visual review. Original boxes, models, and book results are unchanged.', pages=[])
    for name, split, image, ap, original in sorted(planned):
        with Image.open(image) as im:
            rgb = np.array(im.convert('RGB'))
        row = dict(image=name, source=str(image), source_sha256=digest(image),
                   source_annotation=str(ap), source_annotation_sha256=digest(ap),
                   width=original['width'], height=original['height'], split=split,
                   status='needs_visual_review', policy=POLICY, annotations=[])
        for index, a in enumerate(original['annotations']):
            if a['class_id'] == 3:
                continue
            polygon, flags = trace(rgb, a['bbox'], a['class_id'])
            row['annotations'].append(dict(id=f'B{index+1:03d}', source_index=index,
                class_id=a['class_id'], source_bbox=a['bbox'], polygon=polygon,
                status='automatic_draft' if polygon else 'needs_manual_trace', flags=flags))
        stem = Path(name).stem
        render(rgb, row, output/'previews'/f'{stem}.jpg')
        (output/'pages'/f'{stem}.json').write_text(json.dumps(row, indent=2)+'\n')
        manifest['pages'].append(dict(image=name, source=str(image),
            source_relative=os.path.relpath(image, output), json=f'pages/{stem}.json',
            preview=f'previews/{stem}.jpg', split=split, annotations=len(row['annotations']),
            polygons=sum(a['polygon'] is not None for a in row['annotations'])))
        # Checkpoint each page with its preview before processing another source.
        (output/'manifest.json').write_text(json.dumps(manifest, indent=2)+'\n')
    stats = Counter()
    for p in manifest['pages']:
        stats['pages'] += 1; stats['targets'] += p['annotations']; stats['polygon_drafts'] += p['polygons']
    stats['needs_manual_trace'] = stats['targets']-stats['polygon_drafts']
    stats['visually_reviewed'] = 0
    (output/'summary.json').write_text(json.dumps(dict(stats), indent=2)+'\n')
    print(json.dumps(dict(stats), indent=2))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--source-manifest', type=Path, default=ROOT/'data/datasets/bubble_types_reviewed_20261031/manifest.json')
    a = p.parse_args(); build(a.output.resolve(), a.source_manifest.resolve())
