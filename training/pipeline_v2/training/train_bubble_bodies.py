"""Export reviewed body contours and train an isolated YOLO segmentation candidate."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import sys
import time
ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT))
from pipeline_v2.annotation.validate_bubble_bodies import validate
from pipeline_v2.annotation.trace_bubble_bodies import digest

def save(path,obj):
    temp=path.with_suffix('.tmp');temp.write_text(json.dumps(obj,indent=2)+'\n');temp.replace(path)

def prepare(annotations,output):
    import yaml
    from PIL import Image
    validate(annotations)
    manifest=json.loads((annotations/'manifest.json').read_text())
    entries=[];seen={};counts={s:Counter() for s in ('train','val','test')}
    # Complete checks before publishing the snapshot.
    for record in manifest['pages']:
        pagefile=annotations/record['json'];d=json.loads(pagefile.read_text())
        assert digest(pagefile)==record['json_sha256']
        with Image.open(d['source']) as im:
            pixelhash=__import__('hashlib').sha256(im.convert('RGB').tobytes()).hexdigest()
        if pixelhash in seen and seen[pixelhash]!=d['split']:
            raise ValueError('Duplicate source pixels cross splits: '+d['image'])
        seen[pixelhash]=d['split']
        lines=[]
        for a in d['annotations']:
            cls=1 if a['class_id']==1 else 0
            lines.append(str(cls)+' '+' '.join(f'{v/(d["width"] if i%2==0 else d["height"]):.9f}' for i,v in enumerate(sum(a['polygon'],[]))))
            counts[d['split']][cls]+=1
        entries.append((d,lines,digest(pagefile)))
    output.mkdir(parents=True,exist_ok=False)
    for split in counts:
        (output/'images'/split).mkdir(parents=True);(output/'labels'/split).mkdir(parents=True)
    records=[]
    for d,lines,sha in entries:
        dest=output/'images'/d['split']/d['image']
        dest.symlink_to(Path(d['source']))
        label=output/'labels'/d['split']/(Path(d['image']).stem+'.txt')
        label.write_text('\n'.join(lines)+ ('\n' if lines else ''))
        records.append(dict(image=d['image'],source=d['source'],source_sha256=d['source_sha256'],split=d['split'],annotation_sha256=sha,label=str(label),label_sha256=digest(label),targets=len(lines)))
    config=dict(path=str(output),train='images/train',val='images/val',test='images/test',names={0:'speech',1:'narration'})
    (output/'dataset.yaml').write_text(yaml.safe_dump(config,sort_keys=False))
    save(output/'manifest.json',dict(annotations=str(annotations),annotations_manifest_sha256=digest(annotations/'manifest.json'),counts={s:dict(v) for s,v in counts.items()},pages=dict(Counter(d['split'] for d,_,_ in entries)),entries=records))
    print(json.dumps({s:dict(v) for s,v in counts.items()}),flush=True)

def train(args):
    import torch
    from ultralytics import YOLO
    from highway_detection.mps_validation import MPSTrainer,MPSValidation
    manifest=json.loads((args.dataset/'manifest.json').read_text())
    assert digest(Path(manifest['annotations'])/'manifest.json')==manifest['annotations_manifest_sha256']
    for e in manifest['entries']:
        assert digest(Path(e['source']))==e['source_sha256']
        assert digest(Path(e['label']))==e['label_sha256']
    run=ROOT/'runs'/args.name
    if run.exists():raise FileExistsError(run)
    if args.device=='mps' and not torch.backends.mps.is_available():raise RuntimeError('MPS unavailable in this execution context')
    torch.set_num_threads(8)
    baseline=ROOT/'runs/bubble_types/weights/best.pt'; baseline_hash=digest(baseline)
    statusfile=args.dataset/'training_status.json'
    status=dict(state='training',started_at=time.time(),device=args.device,run=str(run),initial_checkpoint=str(args.model),initial_checkpoint_sha256=digest(args.model),baseline_sha256=baseline_hash)
    save(statusfile,status)
    def epoch_done(trainer):
        status.update(epoch=trainer.epoch+1,epochs=args.epochs,metrics={k:float(v) for k,v in trainer.metrics.items()},updated_at=time.time());save(statusfile,status)
    try:
        model=YOLO(str(args.model));assert model.task=='segment'
        model.add_callback('on_fit_epoch_end',epoch_done)
        model.train(data=str(args.dataset/'dataset.yaml'),epochs=args.epochs,patience=25,imgsz=640,batch=4,device=args.device,workers=0,seed=42,project=str(ROOT/'runs'),name=args.name,exist_ok=False,cache=False,optimizer='AdamW',lr0=.001,mosaic=0.0,mixup=0.0,fliplr=0.0,flipud=0.0,degrees=0.0,scale=.2,translate=.05,overlap_mask=False,mask_ratio=2,save_period=-1,trainer=MPSTrainer)
        best=Path(model.trainer.best)
        status.update(state='evaluating',best=str(best));save(statusfile,status)
        metrics=YOLO(str(best)).val(data=str(args.dataset/'dataset.yaml'),split='test',device=args.device,batch=4,workers=0,imgsz=640,validator=MPSValidation,project=str(run),name='heldout_test',plots=True)
        save(run/'evaluation_summary.json',dict(metrics={k:float(v) for k,v in metrics.results_dict.items()},best=str(best),best_sha256=digest(best),note='Held-out split retained; assistant-reviewed masks, not independent human ground truth. Production model unchanged.'))
        assert digest(baseline)==baseline_hash
        status.update(state='complete',best=str(best),finished_at=time.time(),test_metrics={k:float(v) for k,v in metrics.results_dict.items()})
    except BaseException as exc:
        status.update(state='failed',error=repr(exc),finished_at=time.time());raise
    finally:save(statusfile,status)

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--annotations',type=Path,default=ROOT/'outputs/pipeline_v2/bubble_body_annotations_20261107_v2')
    p.add_argument('--dataset',type=Path,default=ROOT/'data/datasets/bubble_bodies_seg_20261107')
    p.add_argument('--model',type=Path,default=ROOT/'models/pretrained/yolo11n-seg.pt')
    p.add_argument('--name',default='bubble_bodies_seg_20261107')
    p.add_argument('--epochs',type=int,default=100)
    p.add_argument('--device',default='mps')
    p.add_argument('--prepare',action='store_true')
    args=p.parse_args()
    if args.prepare:prepare(args.annotations.resolve(),args.dataset.resolve())
    else:train(args)
