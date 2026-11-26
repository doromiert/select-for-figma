#!/usr/bin/env python3
"""Check actual CEF and GTK GLArea raster buffers on a private fractional-scale Mutter display."""
import argparse
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import time

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--select', required=True, type=Path)
p.add_argument('--gpu', action='store_true', help='Exercise shared GPU textures rather than CPU upload')
p.add_argument('--probe', required=True, type=Path)
p.add_argument('--mutter', required=True, type=Path)
p.add_argument('--log', type=Path, default=Path('/tmp/select-fractional-scale.log'))
p.add_argument('--inside', action='store_true', help=argparse.SUPPRESS)
a = p.parse_args()
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
if not a.inside:
    with tempfile.TemporaryDirectory(prefix='select-fractional-') as directory, a.log.open('w') as log:
        root = Path(directory)
        (root / 'runtime').mkdir(mode=0o700)
        (root / 'home').mkdir(mode=0o700)
        # CEF150's GTK4 theme bridge expects the font DPI normally supplied by GNOME's portal.
        settings = root / 'config' / 'gtk-4.0'
        settings.mkdir(parents=True)
        (settings / 'settings.ini').write_text('[Settings]\ngtk-xft-dpi=98304\n')
        config = root / 'bus.conf'
        config.write_text('<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen><auth>EXTERNAL</auth>'
                          '<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>'
                          '<allow own="*"/></policy></busconfig>')
        env = dict(os.environ, HOME=str(root / 'home'), XDG_RUNTIME_DIR=str(root / 'runtime'),
                   XDG_CONFIG_HOME=str(root / 'config'), XDG_DATA_HOME=str(root / 'data'),
                   XDG_CACHE_HOME=str(root / 'cache'), GSETTINGS_BACKEND='keyfile',
                   GDK_BACKEND='wayland', GTK_A11Y='none', WAYLAND_DISPLAY='select-fractional-test')
        for key in ('DISPLAY', 'DBUS_SESSION_BUS_ADDRESS', 'LD_PRELOAD'):
            env.pop(key, None)
        proc = subprocess.Popen(['dbus-run-session', '--config-file=' + str(config), '--', sys.executable,
                                 str(Path(__file__).resolve()), *sys.argv[1:], '--inside'],
                                env=env, stdout=log, stderr=log, start_new_session=True)
        try:
            result = proc.wait(timeout=120)
        finally:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            proc.wait(timeout=5)
    evidence = a.log.read_text()
    if (result or 'FRACTIONAL_SCALE_PASS' not in evidence or 'title=WebGL OK' not in evidence
            or (a.gpu and 'GPU shared frames=yes' not in evidence)):
        raise SystemExit(f'Fractional-scale regression failed; see {a.log}')
    print('FRACTIONAL_SCALE_PASS: actual CEF/GLArea buffers and live 100/166.67/200/125/150/100% transitions')
    raise SystemExit(0)

compositor = subprocess.Popen([str(a.mutter), '--headless', '--wayland', '--no-x11',
                               '--virtual-monitor', '3840x2160', '--wayland-display', 'select-fractional-test'])
try:
    for _ in range(100):
        assert compositor.poll() is None, 'Private Mutter exited'
        if (Path(os.environ['XDG_RUNTIME_DIR']) / 'select-fractional-test').is_socket():
            break
        time.sleep(.1)
    else:
        raise AssertionError('Private Wayland display unavailable')
    env = dict(os.environ, LD_PRELOAD=str(a.probe.resolve()), SELECT_FRACTIONAL_TEST='1')
    command = [str(a.select.resolve()), '--render-test']
    if not a.gpu:
        command.append('--software-rendering')
    subprocess.run(command, env=env, check=True, timeout=35)
finally:
    compositor.terminate()
    try:
        compositor.wait(timeout=5)
    except subprocess.TimeoutExpired:
        compositor.kill()
        compositor.wait()
