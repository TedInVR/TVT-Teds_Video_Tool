"""Small status protocol shared by the IW3 bridge and its installed-runtime worker."""
import json
import math
import os
import time
from pathlib import Path


def processing_rate(completed, elapsed, smoothed=None):
    """Frames processed per wall-clock second, after a brief warm-up."""
    if not all(isinstance(v, (int, float)) and math.isfinite(v) for v in (completed, elapsed)):
        return None
    if completed < 2 or elapsed < 3:
        return None
    if isinstance(smoothed, (int, float)) and math.isfinite(smoothed) and smoothed > 0:
        return smoothed
    return completed / elapsed


def remaining_seconds(completed, total, elapsed, rate=None):
    if not isinstance(total, (int, float)) or not math.isfinite(total) or total <= 0:
        return None
    rate = processing_rate(completed, elapsed, rate)
    if rate is None or completed >= total:
        return None
    seconds = (total - completed) / rate
    return seconds if math.isfinite(seconds) and seconds >= 0 else None


def fps_text(rate):
    if not isinstance(rate, (int, float)) or not math.isfinite(rate) or rate <= 0:
        return 'Measuring fps'
    return '<0.01 fps' if rate < 0.01 else '%.2f fps' % rate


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
    if phase == 'conversion':
        label = fps_text(rate) + ' - ' + label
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
