"""Validate reviewed body geometry, source identity, scope and split assignments."""
import argparse
from collections import Counter
import json
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from pipeline_v2.annotation.trace_bubble_bodies import digest, validate_polygon

def validate(root):
    manifest = json.loads((root/'manifest.json').read_text())
    source_manifest = Path(manifest['source_manifest'])
    assert digest(source_manifest) == manifest['source_manifest_sha256'], 'Source manifest changed'
    source = json.loads(source_manifest.read_text())
    splits = {name: split for split, data in source['splits'].items() for name in data['pages']}
    assert {p['image'] for p in manifest['pages']} == set(splits), 'Page scope differs'
    stats = Counter()
    for record in manifest['pages']:
        page = json.loads((root/record['json']).read_text())
        assert page['split'] == record['split'] == splits[page['image']]
        assert digest(Path(page['source'])) == page['source_sha256'], page['image']
        ap = Path(page['source_annotation'])
        assert digest(ap) == page['source_annotation_sha256'], str(ap)
        original = json.loads(ap.read_text())
        expected = {i for i,a in enumerate(original['annotations']) if a['class_id'] != 3}
        assert {a['source_index'] for a in page['annotations']} == expected
        assert len(page['annotations']) == len(expected)
        assert page['status'] == ('assistant_visually_reviewed' if page['annotations'] else 'no_body_targets_in_source')
        for a in page['annotations']:
            old = original['annotations'][a['source_index']]
            assert a['source_bbox'] == old['bbox'] and a['class_id'] == old['class_id']
            validate_polygon(a['polygon'], page['width'], page['height'])
            assert a['status'] == 'assistant_visually_reviewed' and not a['flags']
            stats['targets'] += 1
            stats[f'class_{a["class_id"]}'] += 1
        assert (root/record['preview']).is_file()
        stats['pages'] += 1
    return dict(stats)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dataset',type=Path)
    args=parser.parse_args()
    print(json.dumps(validate(args.dataset.resolve()),indent=2))
