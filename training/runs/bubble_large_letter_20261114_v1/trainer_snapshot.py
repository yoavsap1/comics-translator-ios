"""Isolated complete-body scale augmentation; no production promotion."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import shutil
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
import cv2
import numpy as np
from PIL import Image
import yaml


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def save(path, data):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(data, indent=2) + '\n')
    temp.replace(path)


def read_labels(path, w, h):
    result = []
    for line in Path(path).read_text().splitlines():
        a = list(map(float, line.split()))
        result.append((int(a[0]), np.array(a[1:]).reshape(-1, 2) * [w, h]))
    return result


def closed_crop(polygons, target, width, height, fraction):
    """Expand context until every intersecting reference bbox is wholly inside."""
    p = polygons[target]
    area = cv2.contourArea(p.astype(np.float32))
    lo, hi = p.min(0), p.max(0)
    side = max(math.sqrt(area / fraction), float(max(hi - lo)) + 24)
    center = (lo + hi) / 2
    bounds = [max(0, math.floor(center[0]-side/2)), max(0, math.floor(center[1]-side/2)),
              min(width, math.ceil(center[0]+side/2)), min(height, math.ceil(center[1]+side/2))]
    for _ in range(len(polygons) + 2):
        old = bounds.copy()
        for q in polygons:
            a,b = q.min(0),q.max(0)
            if b[0] > bounds[0] and a[0] < bounds[2] and b[1] > bounds[1] and a[1] < bounds[3]:
                bounds = [max(0,min(bounds[0],math.floor(a[0])-3)), max(0,min(bounds[1],math.floor(a[1])-3)),
                          min(width,max(bounds[2],math.ceil(b[0])+3)), min(height,max(bounds[3],math.ceil(b[1])+3))]
        if bounds == old:
            return bounds
    raise RuntimeError('Crop closure failed')


def prepare(dataset, output):
    manifest = json.loads((dataset/'manifest.json').read_text())
    if output.exists():
        raise FileExistsError(output)
    for e in manifest['entries']:
        if digest(e['source']) != e['source_sha256'] or digest(e['label']) != e['label_sha256']:
            raise ValueError('Changed input: '+e['image'])
    output.mkdir(parents=True)
    records=[]; crops=[]
    for split in ('train','val','test'):
        (output/'images'/split).mkdir(parents=True); (output/'labels'/split).mkdir(parents=True)
    for e in manifest['entries']:
        (output/'images'/e['split']/e['image']).symlink_to(Path(e['source']).resolve())
        dest=output/'labels'/e['split']/Path(e['label']).name
        dest.symlink_to(Path(e['label']).resolve())
        records.append(e)
        if e['split']!='train': continue
        with Image.open(e['source']) as opened: im=opened.convert('RGB')
        w,h=im.size;labels=read_labels(e['label'],w,h)
        candidates=sorted([i for i,(c,p) in enumerate(labels) if c==0],key=lambda i:-cv2.contourArea(labels[i][1].astype(np.float32)))
        best=None
        for i in candidates[:5]:
            for fraction in (.06,.10,.16):
                box=closed_crop([p for c,p in labels],i,w,h,fraction)
                cw,ch=box[2]-box[0],box[3]-box[1]
                area=cv2.contourArea(labels[i][1].astype(np.float32))/(cw*ch)
                if .04<=area<=.25 and cw*ch<.7*w*h:
                    score=abs(area-.10)
                    if best is None or score<best[0]:best=(score,i,box,area)
        if best is None:continue
        _,i,box,area=best;x0,y0,x1,y1=box;cw,ch=x1-x0,y1-y0
        name=Path(e['image']).stem+'__scale.png';imagepath=output/'images/train'/name
        im.crop(box).save(imagepath)
        lines=[];included=[]
        for j,(c,p) in enumerate(labels):
            a,b=p.min(0),p.max(0)
            intersects=b[0]>x0 and a[0]<x1 and b[1]>y0 and a[1]<y1
            if not intersects:continue
            if not (a[0]>=x0 and a[1]>=y0 and b[0]<=x1 and b[1]<=y1):raise ValueError('Truncated reference')
            q=(p-[x0,y0])/[cw,ch]
            lines.append(str(c)+' '+' '.join(f'{v:.9f}' for v in q.flatten()));included.append(j)
        labelpath=output/'labels/train'/Path(name).with_suffix('.txt');labelpath.write_text('\n'.join(lines)+'\n')
        crops.append(dict(source=e['source'],source_sha256=e['source_sha256'],box=box,target=i,target_area_fraction=area,included_indices=included,image=str(imagepath),image_sha256=digest(imagepath),label=str(labelpath),label_sha256=digest(labelpath)))
    config=dict(path=str(output),train='images/train',val='images/val',test='images/test',names={0:'speech',1:'narration'})
    (output/'dataset.yaml').write_text(yaml.safe_dump(config))
    save(output/'manifest.json',dict(parent=str(dataset),parent_manifest_sha256=digest(dataset/'manifest.json'),originals=records,crops=crops))
    print('Prepared',len(crops),'complete-body crops; bytes',sum(Path(c['image']).stat().st_size for c in crops),flush=True)


def verify(dataset):
    d=json.loads((dataset/'manifest.json').read_text())
    if digest(Path(d['parent'])/'manifest.json')!=d['parent_manifest_sha256']:raise ValueError('Changed parent')
    for e in d['originals']:
        if digest(e['source'])!=e['source_sha256'] or digest(e['label'])!=e['label_sha256']:raise ValueError('Changed original')
    for e in d['crops']:
        if digest(e['image'])!=e['image_sha256'] or digest(e['label'])!=e['label_sha256']:raise ValueError('Changed crop')


def train(args):
    import torch
    from ultralytics import YOLO
    from highway_detection.mps_validation import MPSTrainer, MPSValidation
    verify(args.dataset)
    run=ROOT/'runs'/args.name
    if run.exists():raise FileExistsError(run)
    baseline_hash=digest(args.model);production=ROOT/'runs/bubble_types/weights/best.pt';production_hash=digest(production)
    status=dict(state='training',started_at=time.time(),initial_checkpoint=str(args.model),initial_sha256=baseline_hash,epochs=args.epochs)
    statuspath=args.dataset/'training_status.json';save(statuspath,status);torch.set_num_threads(8)
    def callback(trainer):
        status.update(epoch=trainer.epoch+1,metrics={k:float(v) for k,v in trainer.metrics.items()},updated_at=time.time());save(statuspath,status)
    try:
        model=YOLO(str(args.model));model.add_callback('on_fit_epoch_end',callback)
        model.train(data=str(args.dataset/'dataset.yaml'),epochs=args.epochs,patience=8,imgsz=640,batch=4,nbs=4,device='cpu',workers=0,seed=42,project=str(ROOT/'runs'),name=args.name,exist_ok=False,cache=False,optimizer='AdamW',lr0=.0001,lrf=.1,warmup_epochs=1,mosaic=0,mixup=0,fliplr=0,flipud=0,degrees=0,scale=0,translate=0,overlap_mask=False,mask_ratio=2,save_period=-1,plots=False,trainer=MPSTrainer)
        best=Path(model.trainer.best);status.update(state='evaluating',best=str(best));save(statuspath,status)
        metrics=YOLO(str(best)).val(data=str(args.dataset/'dataset.yaml'),split='test',device='cpu',batch=4,workers=0,imgsz=640,validator=MPSValidation,project=str(run),name='heldout_test',plots=False)
        save(run/'evaluation_summary.json',dict(metrics={k:float(v) for k,v in metrics.results_dict.items()},best=str(best),best_sha256=digest(best),note='Previously inspected frozen test; assistant reference labels. No production promotion.'))
        verify(args.dataset)
        if digest(args.model)!=baseline_hash or digest(production)!=production_hash:raise ValueError('Changed baseline/production')
        shutil.copyfile(__file__,run/'trainer_snapshot.py')
        status.update(state='complete',finished_at=time.time(),test_metrics={k:float(v) for k,v in metrics.results_dict.items()})
    except BaseException as exc:
        status.update(state='failed',error=repr(exc));raise
    finally:save(statuspath,status)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('action',choices=['prepare','train']);p.add_argument('--parent',type=Path,default=ROOT/'data/datasets/bubble_bodies_seg_20261108_v3');p.add_argument('--dataset',type=Path,required=True);p.add_argument('--model',type=Path,default=ROOT/'runs/bubble_bodies_seg_20261108_v3/weights/best.pt');p.add_argument('--name',default='bubble_bodies_scale_20261109_v4');p.add_argument('--epochs',type=int,default=25);args=p.parse_args()
    if args.action=='prepare':prepare(args.parent.resolve(),args.dataset.resolve())
    else:train(args)
