import json
from pathlib import Path
import sys
sys.path.insert(0,str(Path.cwd()))
from datetime import datetime, timezone
from ultralytics import YOLO
from pipeline_v2.training.panel_mask_dataset import VisiblePanelTrainer, validate_inventory
from pipeline_v2.annotation.panel_pilot import verify_approval, sha, write
root = Path('outputs/pipeline_v2/panel_small_20_20261114').resolve()
training = root/'training'
verify_approval(root/'pilot', root/'pilot/human-approval.json')
validate_inventory(root/'pilot')
last = training/'candidate/weights/last.pt'
prior = [json.loads(x) for x in (training/'epochs.jsonl').read_text().splitlines()]
offset = max(x['optimizer_updates'] for x in prior)
recovery = dict(status='running', reason='MPS abort during final validation after epoch12; resume saved epoch11 optimizer state', started_at=datetime.now(timezone.utc).isoformat(), checkpoint_sha256=sha(last), committed_optimizer_updates=offset, discarded_unsaved_optimizer_steps=106, device='mps')
write(training/'recovery.json', recovery)
write(training/'status.json', dict(status='recovering',started_at=json.loads((training/'provenance.json').read_text())['approval']['reviewed_at']))
model = YOLO(str(last))
assert model.names == {0:'panel'} and model.task == 'segment'
def record(trainer):
    updates=offset+getattr(trainer,'measured_updates',0)
    phase='final_validation' if updates==getattr(trainer,'_recovery_updates',-1) else 'optimizer_epoch'
    trainer._recovery_updates=updates
    with (training/'epochs.jsonl').open('a') as f:
        f.write(json.dumps(dict(epoch=trainer.epoch+1,phase=phase,optimizer_updates=updates,recovery=True,metrics={k:float(v) for k,v in trainer.metrics.items()}))+'\n')
model.add_callback('on_fit_epoch_end',record)
try:
    model.train(trainer=VisiblePanelTrainer,resume=str(last),device='mps')
    best=Path(model.trainer.best);last=Path(model.trainer.last)
    trained=YOLO(str(best));assert trained.task=='segment' and trained.names=={0:'panel'}
    recovery.update(status='complete',finished_at=datetime.now(timezone.utc).isoformat())
    status=dict(status='complete',started_at=json.loads((training/'provenance.json').read_text())['approval']['reviewed_at'],finished_at=recovery['finished_at'],best=str(best),last=str(last),best_sha256=sha(best),last_sha256=sha(last),recovery=str(training/'recovery.json'))
    write(training/'status.json',status)
except BaseException as exc:
    recovery.update(status='failed',error=str(exc));write(training/'status.json',dict(status='failed',error=str(exc)));raise
finally:
    write(training/'recovery.json',recovery)
