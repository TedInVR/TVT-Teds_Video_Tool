#!/usr/bin/env python3
"""TVT bridge: reuse installed IW3; isolate jobs; keep every source/output."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from iw3_progress import write_status

HERE = Path(__file__).resolve().parent
LAYOUTS = {'full': [], 'half': ['--half-sbs'], 'anaglyph': ['--anaglyph', 'dubois']}


def runtime(root):
    root = Path(root).expanduser().resolve()
    if not (root / 'iw3' / '__init__.py').is_file():
        raise RuntimeError('Choose the nunif folder containing the iw3 folder. TVT does not install or update IW3.')
    candidates = []
    if os.environ.get('TVT_IW3_PYTHON'):
        candidates.append(Path(os.environ['TVT_IW3_PYTHON']))
    if os.name == 'nt':
        for parent in [root, root.parent]:
            candidates += [parent / 'venv/Scripts/python.exe', parent / '.venv/Scripts/python.exe',
                           parent / 'python/python.exe', parent / 'python.exe']
    else:
        for parent in [root.parent, root]:
            candidates += [parent / 'venv/bin/python', parent / '.venv/bin/python']
        candidates += [Path('/opt/homebrew/opt/python@3.12/bin/python3.12')]
    for python in candidates:
        if python.is_file():
            return root, python
    raise RuntimeError('The IW3 Python environment was not found beside nunif. '
                       'Keep your existing iw3/nunif and iw3/venv folders together. '
                       'No software was installed or changed.')


def recipe_arguments(source, output, depth, layout, cache):
    if depth not in {'384', '448', '512'} or layout not in LAYOUTS:
        raise ValueError('Choose depth resolution 384, 448 or 512 and a supported stereo format.')
    args = json.loads((HERE / 'iw3_recipe.json').read_text(encoding='utf-8'))['arguments']
    return ['-i', str(source), '-o', str(output)] + args + [
        '--resolution', depth, '--scene-cache-file', str(cache)] + LAYOUTS[layout]


def tool(name):
    override = os.environ.get('MOVIEPARTS_' + name.upper())
    path = override or shutil.which(name)
    if not path and os.name != 'nt':
        path = '/opt/homebrew/bin/' + name
    if not path or not Path(path).is_file():
        raise RuntimeError(name + ' is required. See the TVT User Guide.')
    return path


def probe(path):
    result = subprocess.run([tool('ffprobe'), '-v', 'error', '-show_streams', '-show_format',
                             '-of', 'json', str(path)], capture_output=True, text=True, timeout=60)
    if result.returncode:
        raise RuntimeError('Could not inspect video: ' + result.stderr[-1500:])
    return json.loads(result.stdout)


def validate_dimensions(source_info, result_info, layout):
    source = next(s for s in source_info['streams'] if s['codec_type'] == 'video')
    result = next((s for s in result_info['streams'] if s['codec_type'] == 'video'), None)
    # Half SBS halves each eye horizontally; it must not halve picture height.
    # Allow only even-pixel rounding required by yuv420p. IPD padding may add width.
    height = int(source['height']) // 2 * 2
    width = int(source['width']) // 2 * 2
    minimum_width = width * 2 if layout == 'full' else width
    if (result is None or int(result.get('height', 0)) < height or
            int(result.get('width', 0)) < minimum_width - 2):
        actual = '%sx%s' % (result.get('width', 0), result.get('height', 0)) if result else 'missing'
        raise RuntimeError('IW3 unexpectedly reduced picture resolution to %s. '
                           'The export was stopped; the original was kept. '
                           'Check the IW3 runtime for resizing limits.' % actual)


def validate(source_info, result_info, layout):
    validate_dimensions(source_info, result_info, layout)
    videos = [s for s in result_info['streams'] if s['codec_type'] == 'video']
    if not videos or videos[0].get('width', 0) < 2:
        raise RuntimeError('IW3 produced no readable video.')
    before = len([s for s in source_info['streams'] if s['codec_type'] == 'audio'])
    after = len([s for s in result_info['streams'] if s['codec_type'] == 'audio'])
    if before != after:
        raise RuntimeError('Audio track validation failed; the original was kept.')
    original = float(source_info['format']['duration'])
    rendered = float(result_info['format']['duration'])
    if abs(original - rendered) > max(2.0, original * 0.001):
        raise RuntimeError('Output duration did not match the source; the original was kept.')


def publish(rendered, destination):
    # Exclusive creation protects sources, previous exports and race-time collisions.
    # Works on filesystems without hard-link support as well.
    created = False
    try:
        with open(destination, 'xb') as output:
            created = True
            with open(rendered, 'rb') as source:
                shutil.copyfileobj(source, output, 4 * 1024 * 1024)
            output.flush()
            os.fsync(output.fileno())
    except BaseException:
        if created:
            Path(destination).unlink(missing_ok=True)
        raise


def convert(root, depth, layout, source, destination):
    root, python = runtime(root)
    source = Path(source).resolve(strict=True)
    destination = Path(destination).absolute()
    if destination.suffix.lower() != '.mp4':
        raise ValueError('This tool saves MP4. Choose an .mp4 filename.')
    if destination.exists() or destination.is_symlink():
        raise FileExistsError('That output already exists. Choose a new filename. Originals were kept.')
    source_info = probe(source)
    if not any(s['codec_type'] == 'video' for s in source_info['streams']):
        raise ValueError('Choose a video file.')
    logs = (Path('/Applications/VFLR Development/IW3 Logs') if sys.platform == 'darwin' else
            Path(os.environ.get('LOCALAPPDATA', str(Path.home()))) / 'TVT/IW3 Logs')
    logs.mkdir(parents=True, exist_ok=True)
    fd, log_name = tempfile.mkstemp(prefix=time.strftime('%Y%m%d-%H%M%S-'), suffix='.log', dir=logs)
    progress = os.environ.get('TVT_PROGRESS_FILE')
    if progress:
        Path(progress + '.duration').write_text('1\n', encoding='utf-8')
    write_status(progress, 'loading', 0)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as log, tempfile.TemporaryDirectory(
                prefix='.tvt-iw3-', dir=destination.parent) as folder:
            folder = Path(folder)
            generated = folder / 'stereo.mp4'
            final = folder / 'finished.mp4'
            argv = recipe_arguments(source, generated, depth, layout, folder / 'scene-cache.json')
            # -m is essential: the working directory supplies the installed iw3 package.
            # Worker uses its own bootstrap path without changing the installed source.
            env = os.environ.copy()
            env['PYTHONPATH'] = str(root) + os.pathsep + env.get('PYTHONPATH', '')
            env['PYTHONUNBUFFERED'] = '1'
            env['PYTHONDONTWRITEBYTECODE'] = '1'
            result = subprocess.run([str(python), str(HERE / 'iw3_worker.py')] + argv,
                                    cwd=root, env=env, stdout=log, stderr=log)
            if result.returncode:
                raise RuntimeError('IW3 conversion failed (exit %d).' % result.returncode)
            if not generated.is_file() or generated.stat().st_size == 0:
                raise RuntimeError('IW3 did not produce the expected output.')
            if progress:
                with open(progress, 'a', encoding='utf-8') as stream:
                    stream.write('out_time_us=900000\n')
            validate_dimensions(source_info, probe(generated), layout)
            write_status(progress, 'finishing', 90)
            # IW3 may retain only one audio track. Always restore ALL original tracks,
            # preserving their relative timestamps, and encode AAC for MP4 compatibility.
            result = subprocess.run([tool('ffmpeg'), '-hide_banner', '-nostdin', '-v', 'warning', '-n',
                                     '-i', str(generated), '-i', str(source), '-map', '0:v:0', '-map', '1:a?',
                                     '-map_metadata', '1', '-map_chapters', '1', '-c:v', 'copy',
                                     '-c:a', 'aac', '-b:a', '256k', '-sn', '-dn', '-movflags', '+faststart',
                                     str(final)], stdout=log, stderr=log)
            if result.returncode:
                raise RuntimeError('Could not restore source audio to the converted video.')
            write_status(progress, 'validating', 95)
            validate(source_info, probe(final), layout)
            write_status(progress, 'saving', 98)
            publish(final, destination)
        print(str(destination), flush=True)
    except Exception as error:
        try:
            detail = Path(log_name).read_text(encoding='utf-8', errors='replace')[-2500:]
        except OSError:
            detail = ''
        raise RuntimeError(str(error) + '\nLog: ' + log_name + '\n' + detail) from error


def main():
    if len(sys.argv) != 7 or sys.argv[1] != 'convert':
        raise ValueError('Usage: iw3_tools.py convert NUNIF_FOLDER DEPTH FORMAT SOURCE OUTPUT')
    convert(*sys.argv[2:])


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
