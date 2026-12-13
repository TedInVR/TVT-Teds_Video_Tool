"""Small status protocol shared by the IW3 bridge and its installed-runtime worker."""
import json
import math
import os
import time
from pathlib import Path


def remaining_seconds(completed, total, elapsed, rate=None):
    """Wait for a sample, then prefer tqdm's smoothed rate to the average rate."""
    values = (completed, total, elapsed)
    if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in values):
        return None
    if total <= 0 or completed < 2 or elapsed < 3 or completed >= total:
        return None
    if rate is None or not math.isfinite(rate) or rate <= 0:
        rate = completed / elapsed
    seconds = (total - completed) / rate
    return seconds if math.isfinite(seconds) and seconds >= 0 else None


def time_text(seconds):
    seconds = max(1, math.ceil(seconds))
    hours, seconds = divmod(seconds, 3600)
    minutes, seconds = divmod(seconds, 60)
    if hours:
        return '%dh %dm' % (hours, minutes)
    if minutes:
        return '%dm %ds' % (minutes, seconds)
    return '%ds' % seconds


def write_status(progress, phase, percent=None, remaining=None, frames=None, total=None, rate=None):
    if not progress:
        return
    names = {'loading': 'Loading IW3 and models', 'scenes': 'Analyzing scenes',
             'conversion': 'Converting to 3D', 'finishing': 'Finishing audio',
             'validating': 'Checking output', 'saving': 'Saving video'}
    label = names[phase]
    if remaining is not None:
        scope = 'conversion' if phase == 'conversion' else 'scene analysis'
        label = 'About %s left in %s' % (time_text(remaining), scope)
    elif phase in ('scenes', 'conversion'):
        complete = frames is not None and total is not None and frames >= total
        label += ' - finishing' if complete else ' - estimating time'
    if percent is not None:
        label = '%d%% - %s' % (min(99, max(0, percent)), label)
    status = {'phase': phase, 'summary': label, 'updated_at': time.time(),
              'remaining_seconds': remaining, 'frames': frames, 'total_frames': total, 'fps': rate if rate is not None and math.isfinite(rate) else None}
    target = Path(str(progress) + '.status.json')
    temporary = target.with_name(target.name + '.tmp')
    try:
        temporary.write_text(json.dumps(status), encoding='utf-8')
        os.replace(temporary, target)
    except OSError:
        # Display/reporting failures must not interrupt a video conversion.
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
