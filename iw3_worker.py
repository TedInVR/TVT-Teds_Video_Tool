"""Run inside the user's installed IW3 environment, never TVT's system Python."""
import json
import os
import sys
import time
from iw3_progress import processing_rate, remaining_seconds, write_status


def main():
    import torch
    if sys.platform == 'darwin':
        available = torch.backends.mps.is_available()
        device = 'MPS'
    else:
        available = torch.cuda.is_available()
        device = 'CUDA'
    if not available:
        raise RuntimeError(device + ' is unavailable in this IW3 installation. No CPU fallback was used.')
    # Use exactly the installed parser/engine so unsupported recipes fail visibly.
    # Keep installed model/cache files unchanged. Existing weights can be read;
    # download attempts fail with instructions rather than replacing shared weights.
    def no_download(*unused, **kwargs):
        raise RuntimeError('Required IW3 weights are missing. Load this recipe in IW3 first, '
                           'after the existing job finishes; TVT will not download shared weights.')
    torch.hub.download_url_to_file = no_download
    from iw3.utils import create_parser, set_state_args, iw3_main
    from tqdm import tqdm
    args = create_parser().parse_args(sys.argv[1:])
    progress = os.environ.get('TVT_PROGRESS_FILE')
    class Progress(tqdm):
        def __init__(self, *values, **options):
            self.last_write = 0.0
            self.tvt_closed = False
            super().__init__(*values, **options)
            self.report()

        def report(self):
            if not self.total:
                return
            info = self.format_dict
            phase = 'scenes' if 'scene' in str(self.desc).lower() else 'conversion'
            fraction = min(1.0, max(0.0, self.n / self.total))
            percent = fraction * 10 if phase == 'scenes' else 10 + fraction * 80
            rate = processing_rate(self.n, info.get('elapsed', 0), info.get('rate'))
            estimate = remaining_seconds(self.n, self.total, info.get('elapsed', 0), rate)
            write_status(progress, phase, percent, estimate, self.n, self.total, rate)
            if progress:
                try:
                    with open(progress, 'a', encoding='utf-8') as stream:
                        stream.write('out_time_us=%d\n' % (percent * 10000))
                except OSError:
                    pass

        def update(self, n=1):
            result = super().update(n)
            now = time.monotonic()
            if now - self.last_write > 0.4:
                self.last_write = now
                self.report()
            return result

        def close(self):
            if not getattr(self, 'tvt_closed', True):
                self.tvt_closed = True
                if hasattr(self, 'start_t'):
                    self.report()
            super().close()

    print(json.dumps({'recipe': vars(args)}, default=str), flush=True)
    set_state_args(args, tqdm_fn=Progress)
    iw3_main(args)


if __name__ == '__main__':
    main()
