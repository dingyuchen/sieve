#!/usr/bin/env python3
"""Shrinks flow recordings so GitHub accepts them as PR attachments (under 10 MB each).

    python3 -I compress.py <ffmpeg> <output-dir> <recording.mp4> ...

Each output keeps its file name: 12 fps, 540 px wide, H.264, no audio, faststart.
Usually 0.5-5 MB. A clip still over 10 MB is re-encoded at a bitrate that fits.
"""
from pathlib import Path
import re
import subprocess
import sys

LIMIT = 10_000_000  # GitHub's per-file limit for videos on free plans

if len(sys.argv) < 4:
    sys.exit(__doc__)
ffmpeg, out_dir = sys.argv[1], Path(sys.argv[2])
out_dir.mkdir(parents=True, exist_ok=True)

for source in map(Path, sys.argv[3:]):
    output = out_dir / source.name
    probe = subprocess.run([ffmpeg, "-i", str(source)], capture_output=True, text=True)
    match = re.search(r"Duration: (\d+):(\d+):([\d.]+)", probe.stderr)
    if not match:
        sys.exit(f"{source}: not a readable video")
    hours, minutes, seconds = match.groups()
    duration = int(hours) * 3600 + int(minutes) * 60 + float(seconds)
    common = [
        ffmpeg, "-nostdin", "-y", "-loglevel", "error", "-i", str(source),
        "-an", "-vf", "fps=12,scale=540:-2", "-filter_threads", "2",
        "-threads", "2", "-c:v", "libx264", "-preset", "fast", "-pix_fmt", "yuv420p",
        "-movflags", "+faststart",
    ]
    subprocess.run(common + ["-crf", "27", str(output)], check=True)
    if output.stat().st_size >= LIMIT:
        kbps = int(70_000 / duration)  # about 8.75 MB in total
        subprocess.run(common + [
            "-b:v", f"{kbps}k", "-maxrate", f"{kbps}k", "-bufsize", f"{kbps * 2}k", str(output),
        ], check=True)
    if output.stat().st_size >= LIMIT:
        sys.exit(f"{output}: still {output.stat().st_size:,} bytes")
    print(f"{output.name}: {duration:.0f}s, {output.stat().st_size:,} bytes", flush=True)
