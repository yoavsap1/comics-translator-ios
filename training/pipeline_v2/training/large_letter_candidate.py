"""Prepare an isolated two-class replay dataset with reviewed full-page additions.

The shared v4 training recipe remains in bubble_scale_candidate. This module
never changes source labels, saved books, checkpoints, or production defaults.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
from types import SimpleNamespace

from PIL import Image
import yaml

from pipeline_v2.annotation.trace_bubble_bodies import validate_polygon
from pipeline_v2.training.bubble_scale_candidate import verify as verify_parent

POLICY = 'balloon-and-owned-print-excluding-speaker-tail-v1'


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def pixel_sha(path):
    with Image.open(path) as image:
        return hashlib.sha256(image.convert('RGB').tobytes()).hexdigest()


def load_additions(manifest_path, allow_assistant_reviewed=False):
    manifest_path = Path(manifest_path).resolve()
    manifest = json.loads(manifest_path.read_text())
    if manifest['policy'] != POLICY:
        raise ValueError('An explicit compatible annotation policy is required')
    pages, pixels, groups = [], set(), {}
    for entry in manifest['pages']:
        annotation = manifest_path.parent / entry['file']
        if sha(annotation) != entry['sha256']:
            raise ValueError(f'Changed annotation: {annotation}')
        page = json.loads(annotation.read_text())
        if not page['complete_page_review'] or page['unresolved_flags']:
            raise ValueError('All page targets and unresolved regions must be reviewed')
        if page['split'] != 'train':
            raise ValueError('New pages are train-only; frozen validation/test stay unchanged')
        if page['policy'] != POLICY or not page['source_group']:
            raise ValueError('Missing policy or source issue group')
        if page['status'] != 'human_approved' and not (
                allow_assistant_reviewed and page['status'] == 'assistant_visually_reviewed'):
            raise ValueError('Assistant-reviewed experimental labels require explicit opt-in')
        source = Path(page['source']).resolve()
        if sha(source) != page['source_sha256']:
            raise ValueError(f'Changed source: {source}')
        with Image.open(source) as image:
            width, height = image.size
        pixel_hash = pixel_sha(source)
        if pixel_hash in pixels:
            raise ValueError('Duplicate added source pixels; repeat via sampling, not annotation copies')
        pixels.add(pixel_hash)
        groups[page['source_group']] = 'train'
        ids = [a['id'] for a in page['annotations']]
        if len(ids) != len(set(ids)):
            raise ValueError('Duplicate annotation IDs')
        for target in page['annotations']:
            if target['class_id'] not in (0, 1) or target['unresolved_flags']:
                raise ValueError('Unexpected class or unresolved target')
            if target['status'] != page['status']:
                raise ValueError('Target and page review states differ')
            validate_polygon(target['polygon'], width, height)
        pages.append(dict(page, source=str(source), pixel_sha256=pixel_hash,
                          width=width, height=height, annotation=str(annotation),
                          annotation_sha256=sha(annotation)))
    if not pages:
        raise ValueError('No complete reviewed training pages')
    reserved = set(manifest.get('reserved_source_groups', []))
    if reserved.intersection(groups):
        raise ValueError('A source issue is both training and reserved evaluation')
    return manifest, pages


def prepare(parent, annotations, output, repeats=4, allow_assistant_reviewed=False):
    parent, annotations, output = map(lambda p: Path(p).resolve(), (parent, annotations, output))
    if output.exists():
        raise FileExistsError(output)
    if not 1 <= repeats <= 8:
        raise ValueError('Repeat count must be bounded between 1 and 8')
    verify_parent(parent)
    parent_manifest = parent / 'manifest.json'
    inherited = json.loads(parent_manifest.read_text())
    collection, pages = load_additions(annotations, allow_assistant_reviewed)
    original_pixels = {pixel_sha(e['source']): e['split'] for e in inherited['originals']}
    for page in pages:
        if page['pixel_sha256'] in original_pixels:
            raise ValueError('Added source duplicates inherited train/validation/test pixels')
    output.mkdir(parents=True)
    try:
        for split in ('train', 'val', 'test'):
            (output / 'images' / split).mkdir(parents=True)
            (output / 'labels' / split).mkdir(parents=True)
        originals = list(inherited['originals'])
        crops = list(inherited['crops'])
        for entry in originals:
            name, split = entry['image'], entry['split']
            (output / 'images' / split / name).symlink_to(Path(entry['source']).resolve())
            (output / 'labels' / split / (Path(name).stem + '.txt')).symlink_to(Path(entry['label']).resolve())
        for entry in crops:
            name = Path(entry['image']).name
            (output / 'images/train' / name).symlink_to(Path(entry['image']).resolve())
            (output / 'labels/train' / (Path(name).stem + '.txt')).symlink_to(Path(entry['label']).resolve())
        additions = []
        for index, page in enumerate(pages, 1):
            lines = []
            for target in page['annotations']:
                coordinates = [v / (page['width'] if j % 2 == 0 else page['height'])
                               for j, v in enumerate(sum(target['polygon'], []))]
                lines.append(str(target['class_id']) + ' ' + ' '.join(f'{v:.9f}' for v in coordinates))
            label = output / 'labels/train' / f'addition-{index:04d}-r01.txt'
            label.write_text('\n'.join(lines) + ('\n' if lines else ''))
            for repeat in range(1, repeats + 1):
                name = f'addition-{index:04d}-r{repeat:02d}{Path(page["source"]).suffix.lower()}'
                (output / 'images/train' / name).symlink_to(page['source'])
                label_path = output / 'labels/train' / (Path(name).stem + '.txt')
                if label_path != label:
                    label_path.symlink_to(label)
                entry = dict(image=name, source=page['source'], source_sha256=page['source_sha256'],
                             label=str(label_path), label_sha256=sha(label_path), split='train',
                             annotation_sha256=page['annotation_sha256'], targets=len(page['annotations']),
                             source_group=page['source_group'], pixel_sha256=page['pixel_sha256'],
                             kind='reviewed_full_page_addition', sampling_repeat=repeat,
                             human_approved=page['status'] == 'human_approved')
                originals.append(entry)
                additions.append(entry)
        config = dict(path=str(output), train='images/train', val='images/val', test='images/test',
                      names={0: 'speech', 1: 'narration'})
        (output / 'dataset.yaml').write_text(yaml.safe_dump(config))
        manifest = dict(parent=str(parent), parent_manifest_sha256=sha(parent_manifest),
                        originals=originals, crops=crops, annotation_manifest=str(annotations),
                        annotation_manifest_sha256=sha(annotations), policy=POLICY,
                        allow_assistant_reviewed=allow_assistant_reviewed,
                        reserved_source_groups=collection.get('reserved_source_groups', []),
                        additions=additions, distinct_added_pages=len(pages), sampling_repeats=repeats,
                        note='Repeats are sampling weight, not independent pages. Legacy source-family metadata is incomplete; only exact decoded-pixel disjointness is established against inherited pages.')
        (output / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        verify_parent(output)
        if sha(annotations) != manifest['annotation_manifest_sha256']:
            raise ValueError('Annotation manifest changed while preparing')
        for page in pages:
            if sha(page['annotation']) != page['annotation_sha256']:
                raise ValueError('Annotation changed while preparing')
        return manifest
    except BaseException:
        # Only remove this invocation's incomplete derived directory.
        shutil.rmtree(output)
        raise


def verify(dataset):
    dataset = Path(dataset).resolve()
    verify_parent(dataset)
    data = json.loads((dataset / 'manifest.json').read_text())
    if sha(data['annotation_manifest']) != data['annotation_manifest_sha256']:
        raise ValueError('Changed reviewed annotation collection')
    _, pages = load_additions(data['annotation_manifest'], data['allow_assistant_reviewed'])
    actual = {p['annotation_sha256'] for p in pages}
    expected = {e['annotation_sha256'] for e in data['additions']}
    if actual != expected:
        raise ValueError('Changed reviewed annotation pages')
    return data


def train(dataset, model, name, epochs):
    from pipeline_v2.training.bubble_scale_candidate import train as train_replay
    dataset = Path(dataset).resolve()
    verify(dataset)
    if not name.startswith('bubble_large_letter_') or '/' in name or '\\' in name:
        raise ValueError('Use an isolated bubble_large_letter_ run name')
    if not 1 <= epochs <= 25:
        raise ValueError('Pilot is bounded to at most 25 epochs')
    train_replay(SimpleNamespace(dataset=dataset, model=Path(model).resolve(), name=name, epochs=epochs))
    verify(dataset)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['prepare', 'verify', 'train'])
    parser.add_argument('--parent', type=Path)
    parser.add_argument('--annotations', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--repeats', type=int, default=4)
    parser.add_argument('--allow-assistant-reviewed', action='store_true')
    parser.add_argument('--model', type=Path)
    parser.add_argument('--name', default='bubble_large_letter_20261114_v1')
    parser.add_argument('--epochs', type=int, default=25)
    args = parser.parse_args()
    if args.action == 'prepare':
        if args.parent is None or args.annotations is None:
            parser.error('prepare requires --parent and --annotations')
        prepared = prepare(args.parent, args.annotations, args.output, args.repeats, args.allow_assistant_reviewed)
        print(json.dumps({k: prepared[k] for k in ('distinct_added_pages', 'sampling_repeats', 'allow_assistant_reviewed')}, indent=2))
    elif args.action == 'verify':
        verify(args.output)
        print('Verified immutable replay and reviewed annotation inputs')
    else:
        if args.model is None:
            parser.error('train requires --model')
        train(args.output, args.model, args.name, args.epochs)
