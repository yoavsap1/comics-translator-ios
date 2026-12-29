"""Run an isolated approved panel pilot using canonical masks and legacy replay."""
import argparse
import json
from pathlib import Path
from datetime import datetime, timezone

from pipeline_v2.annotation.panel_pilot import sha, verify_approval, write
from pipeline_v2.training.panel_mask_dataset import VisiblePanelTrainer, verify_loader


def checkpoint_initialization(detector, initialize_panel_head=False):
    if detector.task != 'segment':
        raise ValueError('Segmentation checkpoint required')
    if detector.names == {0: 'panel'}:
        return 'existing_panel_checkpoint'
    if not initialize_panel_head:
        raise ValueError('Single-class panel checkpoint required; use --initialize-panel-head for a pretrained segmentation backbone')
    if len(detector.names) < 2:
        raise ValueError('Expected a multiclass pretrained segmentation checkpoint')
    return 'pretrained_segmentation_backbone_new_panel_head'


def train(pilot, approval, model, output, device='mps', epochs=None, initialize_panel_head=False):
    from ultralytics import YOLO, __version__
    pilot, model, output = map(lambda p: Path(p).resolve(), (pilot, model, output))
    review = verify_approval(pilot, approval)
    manifest = json.loads((pilot/'manifest.json').read_text())
    # Recheck every immutable shared source/label before training starts.
    for row in manifest['pages']+manifest['legacy_replay']:
        if sha(row['source']) != row['source_sha256']:
            raise ValueError('Shared source changed')
        if row.get('label') and sha(row['label']) != row['label_sha256']:
            raise ValueError('Shared replay label changed')
    if output.exists():
        raise ValueError('Run output already exists')
    model_info = dict(path=str(model), sha256=sha(model))
    detector = YOLO(str(model))
    model_info['initialization'] = checkpoint_initialization(detector, initialize_panel_head)
    model_info['source_classes'] = detector.names
    verification = verify_loader(pilot)
    recipe = dict(manifest['recipe'])
    if epochs is not None:
        if not 1 <= epochs <= 12:
            raise ValueError('Pilot epoch override must be between 1 and 12')
        recipe['epochs'] = epochs
    output.mkdir(parents=True)
    write(output/'provenance.json', dict(model=model_info, approval=review,
        manifest_sha256=sha(pilot/'manifest.json'), annotations_sha256=sha(pilot/'annotations.json'),
        adapter_sha256=verification['adapter_sha256'], ultralytics_version=__version__,
        runner_sha256=sha(__file__),
        parameters=recipe, device=device, production_promotion=False))
    status = dict(status='running', started_at=datetime.now(timezone.utc).isoformat())
    write(output/'status.json', status)
    def record_epoch(trainer):
        updates=getattr(trainer,'measured_updates',0)
        phase='final_validation' if updates==getattr(trainer,'_pilot_recorded_updates',-1) else 'optimizer_epoch'
        trainer._pilot_recorded_updates=updates
        with (output/'epochs.jsonl').open('a') as f:
            f.write(json.dumps(dict(epoch=trainer.epoch+1,phase=phase, optimizer_updates=updates,
                      metrics={k:float(v) for k,v in trainer.metrics.items()}))+'\n')
    detector.add_callback('on_fit_epoch_end', record_epoch)
    try:
        detector.train(trainer=VisiblePanelTrainer, data=str(pilot/'dataset/data.yaml'),
                       project=str(output), name='candidate', exist_ok=False, device=device, **recipe)
        trained = YOLO(str(detector.trainer.best))
        if trained.task != 'segment' or trained.names != {0: 'panel'}:
            raise ValueError('Trained checkpoint does not expose the single panel class')
        status.update(status='complete',best=str(detector.trainer.best),last=str(detector.trainer.last),
                      best_sha256=sha(detector.trainer.best),last_sha256=sha(detector.trainer.last))
    except BaseException as exc:
        status.update(status='failed', error=str(exc))
        raise
    finally:
        status['finished_at'] = datetime.now(timezone.utc).isoformat()
        write(output/'status.json', status)
    return status


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for key in ('pilot','approval','model','output'):
        parser.add_argument('--'+key,type=Path,required=True)
    parser.add_argument('--device',default='mps')
    parser.add_argument('--epochs',type=int)
    parser.add_argument('--initialize-panel-head', action='store_true',
                        help='Explicitly transfer a multiclass pretrained segmentation backbone to the one-class panel dataset')
    args=parser.parse_args()
    print(json.dumps(train(args.pilot,args.approval,args.model,args.output,args.device,args.epochs,args.initialize_panel_head)))
