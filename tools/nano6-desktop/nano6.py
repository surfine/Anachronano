#!/usr/bin/python3
# SPDX-License-Identifier: MIT
"""Local iPod nano 6G / 7G QEMU console (NanoEmu parity, standalone zero-GDB)."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
# Inside Anachronano.app the launcher sets ANACHRONANO_BUNDLE to Contents/Resources.
# Then the app is self-contained: the helpers live next to this file, and firmware
# and saved state live under ~/Library/Application Support/Anachronano.
BUNDLE = Path(os.environ['ANACHRONANO_BUNDLE']) if os.environ.get('ANACHRONANO_BUNDLE') else None
ROOT = HERE.parents[1] if not BUNDLE else BUNDLE
APP_SUPPORT = (Path.home() / 'Library/Application Support/Anachronano') if BUNDLE else None

def _pick_first(*paths):
    for p in paths:
        if p and Path(p).is_file():
            return Path(p)
    return next(Path(p) for p in paths if p is not None)

def _pick_dir(*paths):
    for p in paths:
        if p and Path(p).is_dir():
            return Path(p)
    return next(Path(p) for p in paths if p is not None)

_ENV_FW = Path(os.environ['ANACHRONANO_FW_DIR']) if os.environ.get('ANACHRONANO_FW_DIR') else (
    (APP_SUPPORT / 'firmware') if BUNDLE else None)
# The release firmware archive unpacks into NanoQEMU/ and NanoQEMU6/ inside the
# firmware folder; keep accepting flat files from ./anachronano setup.
_FW7 = (_ENV_FW / 'NanoQEMU') if _ENV_FW else None
_FW6 = (_ENV_FW / 'NanoQEMU6') if _ENV_FW else None
_N6_OUT = ROOT / 'build/firmware/nano6/out'
_N7_OUT = ROOT / 'build/firmware/nano7/out'

T = _pick_dir(
    _ENV_FW,
    _N6_OUT if (_N6_OUT / 'bootloader-fs.dec').is_file() else None,
    HERE / 'inputs',
    ROOT / 'run/nano6-boot/inputs',
)
QEMU = _pick_first(
    os.environ.get('ANACHRONANO_QEMU'),
    (HERE.parent / 'bin/qemu-system-arm') if BUNDLE else None,
    ROOT / 'build/macos/bin/qemu-system-arm',
    ROOT / 'build/touch4-cross/qemu-8.2.7/build-mac-control/qemu-system-arm',
)
ROM = _pick_first(
    (_FW6 / 'n6g_bootrom.bin') if _FW6 else None,
    (_ENV_FW / 'n6g_bootrom.bin') if _ENV_FW else None,
    _N6_OUT / 'n6g_bootrom.bin',
    T / 'n6g_bootrom.bin',
    ROOT / 'firmware/nano6/n6g_bootrom.bin',
)
NAND = _pick_first(
    (_FW6 / 'nand-full2.bin') if _FW6 else None,
    (_FW6 / 'nand-full2.n6nz') if _FW6 else None,
    (_ENV_FW / 'nand-full2.bin') if _ENV_FW else None,
    (_ENV_FW / 'nand-full2.n6nz') if _ENV_FW else None,
    _N6_OUT / 'nand-full2.bin',
    T / 'nand-full2.bin',
)
BOOT = _pick_first(
    (_FW6 / 'bootloader-fs.dec') if _FW6 else None,
    (_ENV_FW / 'bootloader-fs.dec') if _ENV_FW else None,
    _N6_OUT / 'bootloader-fs.dec',
    T / 'bootloader-fs.dec',
)
STATE_DIR_N6 = (APP_SUPPORT / 'state') if BUNDLE else HERE / 'state'

# Optional local iPod nano 7G files (for dual-model desktop switching)
N7_VROM = _pick_first(
    (_FW7 / 'vrom_skip2.bin') if _FW7 else None,
    (_ENV_FW / 'vrom_skip2.bin') if _ENV_FW else None,
    _N7_OUT / 'vrom_skip2.bin',
    ROOT / 'firmware/roms/vrom_skip2.bin',
)
N7_BOOT = _pick_first(
    (_FW7 / 'N31.bootloader.rb3') if _FW7 else None,
    (_ENV_FW / 'N31.bootloader.rb3') if _ENV_FW else None,
    _N7_OUT / 'N31.bootloader.rb3',
    ROOT / 'firmware/coldboot/N31.bootloader.rb3',
    ROOT / 'build/touch4-cross/N31.bootloader.rb3',
)
N7_NAND = _pick_first(
    (_FW7 / 'nand.factory.n7pg') if _FW7 else None,
    (_FW7 / 'nand.n7pg') if _FW7 else None,
    (_ENV_FW / 'nand.factory.n7pg') if _ENV_FW else None,
    (_ENV_FW / 'nand.n7pg') if _ENV_FW else None,
    _N7_OUT / 'nand.factory.n7pg',
    ROOT / 'firmware/coldboot/nand.n7pg',
    ROOT / 'build/touch4-cross/nand.n7pg',
)
N7_GID = _pick_first(
    (_FW7 / 'gid.tab') if _FW7 else None,
    (_ENV_FW / 'gid.tab') if _ENV_FW else None,
    _N7_OUT / 'gid.tab',
    ROOT / 'firmware/coldboot/gid.tab',
    ROOT / 'build/touch4-cross/gid.tab',
)
N7_STATE = (APP_SUPPORT / 'state7') if BUNDLE else HERE / 'state7'

UI_BIN = HERE / 'nano6-ui'
UI_SWIFT = HERE / 'nano6_ui.swift'
AUDIO_C = HERE / 'nano6_audio.c'
AUDIO_H = HERE / 'nano6_audio.h'


def ensure_native_ui():
    # The app bundle ships prebuilt helpers; users have no compiler.
    if BUNDLE and UI_BIN.is_file():
        return UI_BIN
    sources = [UI_SWIFT, AUDIO_C, AUDIO_H]
    hashab = [ROOT / 'src/coldboot-machine-20261201/hashab' / f
              for f in ('calcHashAB.c', 'cipher.c', 'cipher_tables.c', 'edonr.c', 'expand.c', 'hash.c', 'reduce.c')]
    vol_sources = [ROOT / 'tools/nano6/volume.c', ROOT / 'ios/nanolib_nand.c', *hashab]
    vol_headers = [ROOT / 'ios/nanolib.h', ROOT / 'tools/medialib/nano7_schema.h']
    tool = HERE / 'nano6-volume'
    if not tool.is_file() or any(f.stat().st_mtime > tool.stat().st_mtime for f in vol_sources + vol_headers):
        subprocess.run([
            'clang', '-O2', '-I', ROOT / 'ios', '-I', ROOT / 'tools/medialib',
            '-I', ROOT / 'src/coldboot-machine-20261201/hashab',
            *vol_sources, '-lsqlite3', '-framework', 'AudioToolbox', '-framework', 'CoreFoundation',
            '-o', tool,
        ], check=True)
    if not all(p.is_file() for p in sources):
        return None
    if UI_BIN.is_file():
        bin_mtime = UI_BIN.stat().st_mtime
        if all(p.stat().st_mtime <= bin_mtime for p in sources):
            return UI_BIN
    obj = HERE / 'nano6_audio.o'
    try:
        subprocess.run(
            ['clang', '-c', '-O2', '-Wall', '-Wextra', '-Werror', str(AUDIO_C), '-o', str(obj)],
            check=True,
        )
        subprocess.run(
            [
                'swiftc', '-O', '-swift-version', '6', '-warnings-as-errors',
                '-import-objc-header', str(AUDIO_H),
                str(UI_SWIFT), str(obj),
                '-framework', 'AppKit',
                '-framework', 'AudioToolbox',
                '-framework', 'CoreFoundation',
                '-framework', 'CryptoKit',
                '-framework', 'UniformTypeIdentifiers',
                '-o', str(UI_BIN),
            ],
            check=True,
        )
    finally:
        obj.unlink(missing_ok=True)
    return UI_BIN


def connect(path, process):
    for _ in range(200):
        if process.poll() is not None:
            break
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(15)
        try:
            s.connect(str(path))
            return s
        except (ConnectionRefusedError, FileNotFoundError):
            s.close()
            time.sleep(.03)
    raise RuntimeError('QEMU did not open ' + str(path))


def wait_for_socket(path, process):
    for _ in range(200):
        if process.poll() is not None:
            break
        if path.exists():
            return
        time.sleep(.03)
    raise RuntimeError('QEMU did not open ' + str(path))


def is_setup(data):
    h = hashlib.sha256(data[-172800:]).hexdigest()
    return h.startswith('6c0c88e13854') or h.startswith('fbf83ab1bf19')


def frame_hash(path):
    data = path.read_bytes()
    if not data.startswith(b'P6\n240 240\n255\n') or len(data) != 172815:
        raise RuntimeError('Bad frame ' + str(path))
    pixels = data[15:]
    h = hashlib.sha256(pixels).hexdigest()
    count = sum(pixels[i:i+3] != bytes(3) for i in range(0, len(pixels), 3))
    return h, count


class Console:
    def __init__(self, sock, folder):
        self.stream = sock.makefile('rwb', buffering=0)
        self.folder = folder
        if 'QMP' not in json.loads(self.stream.readline()):
            raise RuntimeError('Missing QMP greeting')
        self.cmd('qmp_capabilities')

    def cmd(self, name, **args):
        self.stream.write(json.dumps(dict(execute=name, arguments=args)).encode() + b'\n')
        while True:
            msg = json.loads(self.stream.readline())
            if 'error' in msg:
                raise RuntimeError(msg['error'])
            if 'return' in msg:
                return msg['return']

    def frame(self, name='screen'):
        path = self.folder / (name + '.ppm')
        self.cmd('screendump', filename=str(path))
        return path

    @staticmethod
    def _scale(v):
        return round(max(0, min(239, v)) * 32767 / 239)

    def touch(self, x, y, down=None):
        events = [dict(type='abs', data=dict(axis=k, value=self._scale(v)))
                  for k, v in [('x', x), ('y', y)]]
        if down is not None:
            events.append(dict(type='btn', data=dict(button='left', down=down)))
        self.cmd('input-send-event', events=events)

    def key(self, qcode, down):
        self.cmd('input-send-event', events=[dict(
            type='key', data=dict(down=down, key=dict(type='qcode', data=qcode))
        )])

    def tap_key(self, qcode, hold=0.11):
        self.key(qcode, True)
        time.sleep(hold)
        self.key(qcode, False)

    def multi(self, points, phase):
        events = []
        for i, (x, y) in enumerate(points[:2]):
            def evt(typ, axis='x', v=0):
                return dict(type='mtt', data={
                    'type': typ, 'slot': i, 'tracking-id': i + 1,
                    'axis': axis, 'value': self._scale(v),
                })
            events.append(evt(phase))
            if phase not in ('end', 'cancel'):
                events.extend([evt('data', 'x', x), evt('data', 'y', y)])
        self.cmd('input-send-event', events=events)

    def tap(self, x, y):
        self.touch(x, y, True)
        time.sleep(.112)
        self.touch(x, y, False)

    def hold(self, x, y, dur=1.4):
        self.touch(x, y, True)
        time.sleep(dur)
        self.touch(x, y, False)

    def swipe(self, x0, y0, x1, y1, dur=0.35):
        self.touch(x0, y0, True)
        time.sleep(.045)
        steps = max(4, round(dur / .02))
        for i in range(1, steps + 1):
            self.touch(x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps)
            time.sleep(dur / steps)
        self.touch(x1, y1, False)

    def rotate(self, deg=90, start_deg=None, radius=88):
        if start_deg is None:
            start_deg = -45.0 if deg >= 0 else 45.0
        xy = []
        for i in range(30):
            a = math.radians(start_deg + min(1.0, max(0.0, (i - 4) / 21.0)) * deg)
            xy = [(119.5 + k * radius * math.cos(a), 119.5 + k * radius * math.sin(a)) for k in (1, -1)]
            self.multi(xy, 'begin' if i == 0 else 'update')
            time.sleep(.019)
        self.multi(xy, 'end')

    def setup(self):
        for _ in range(160):
            data = self.frame().read_bytes()
            if is_setup(data):
                self.frame('setup')
                time.sleep(.8)
                self.tap(199, 50)
                time.sleep(3.6)
                self.frame('home')
                return True
            time.sleep(.1)
        return False


def check(c):
    if not c.setup():
        raise RuntimeError('Initial setup not detected')
    c.touch(205, 120, True)
    for i in range(1, 21):
        time.sleep(.02)
        c.touch(205 - 8 * i, 120)
    c.touch(45, 120, False)
    time.sleep(1.6)
    c.frame('swiped')
    c.tap(120, 120)
    time.sleep(2)
    c.frame('opened')
    c.tap(120, 155)
    time.sleep(1.6)
    c.frame('detail')
    seen = set()
    for name in ['setup', 'home', 'swiped', 'opened', 'detail']:
        h, count = frame_hash(c.folder / (name + '.ppm'))
        print(name, h[:12], count, flush=True)
        if count < 2000 or h in seen:
            raise RuntimeError('Blank or duplicate frame ' + name)
        seen.add(h)


def check_all(c):
    """Verify gestures, 4 orientations, MBX 3D, hardware buttons, save state, and live CoreAudio."""
    if not c.setup():
        raise RuntimeError('Initial setup not detected')
    home_h, _ = frame_hash(c.folder / 'home.ppm')
    print('home', home_h[:12], flush=True)

    # 1. Four orientations via two-finger rotation (MBX 3D W4/W6)
    rot_hashes = []
    for idx in range(4):
        c.rotate(90)
        time.sleep(1.0)
        rh, rcnt = frame_hash(c.frame(f'rot{idx}'))
        assert rcnt > 2000, f'Blank rotated frame rot{idx}'
        rot_hashes.append(rh)
        print(f'rot{idx}', rh[:12], flush=True)
    assert len(set(rot_hashes)) == 4, 'Expected 4 distinct orientations'
    assert rot_hashes[3] == home_h, 'Full 360 rotation did not return byte-exact home'

    # 2. Rotated touch interaction (90 deg CW) + CCW rotation back
    c.rotate(90)
    time.sleep(1.0)
    cw_h, _ = frame_hash(c.frame('cw90'))
    assert cw_h == rot_hashes[0], 'Repeat 90 CW mismatch'
    c.swipe(121, 194, 121, 56)
    time.sleep(1.0)
    cw_next_h, _ = frame_hash(c.frame('cw90_next'))
    assert cw_next_h != cw_h, 'Rotated vertical swipe did not advance icon'
    c.swipe(121, 56, 121, 194)
    time.sleep(1.0)
    cw_back_h, _ = frame_hash(c.frame('cw90_back'))
    assert cw_back_h == cw_h, 'Rotated reverse swipe did not return to Music'
    c.rotate(-90)
    time.sleep(1.0)
    ccw_h, _ = frame_hash(c.frame('ccw_home'))
    assert ccw_h == home_h, '90 CCW did not return byte-exact home'
    print('rotated_touch_and_ccw ok', cw_next_h[:12], ccw_h[:12], flush=True)

    # 3. Hardware Volume+ / Volume- buttons (Apple volume HUD)
    c.tap_key('equal', 0.12)
    time.sleep(0.35)
    volup_h, _ = frame_hash(c.frame('volup'))
    assert volup_h != home_h, 'Vol+ button did not show volume HUD'
    c.tap_key('minus', 0.12)
    time.sleep(0.35)
    voldn_h, _ = frame_hash(c.frame('voldown'))
    assert voldn_h != volup_h, 'Vol- button did not update volume HUD'
    time.sleep(2.4)
    print('volume_buttons ok', volup_h[:12], voldn_h[:12], flush=True)

    # 4. Single-finger swipe -> Radio -> dismiss tip -> touch-and-hold Home
    c.swipe(194, 121, 56, 121)
    time.sleep(1.2)
    c.frame('radio_icon')
    c.tap(120, 120)
    time.sleep(1.6)
    c.tap(120, 155)
    time.sleep(1.2)
    radio_h, _ = frame_hash(c.frame('radio_main'))
    assert radio_h != home_h, 'Failed to open Radio'
    c.hold(20, 20, 1.8)
    time.sleep(1.2)
    held_h, _ = frame_hash(c.frame('held_home'))
    assert held_h == home_h, 'Touch-and-hold did not return to Home'
    print('hold_home ok', held_h[:12], flush=True)

    # 5. Clock -> Timer -> When Timer Ends -> Alarm preview + LIVE CoreAudio verify
    for _ in range(3):
        c.swipe(194, 121, 56, 121)
        time.sleep(1.1)
    c.frame('clock_icon')
    c.tap(120, 120)
    time.sleep(1.8)
    c.tap(120, 155)
    time.sleep(1.3)
    for _ in range(2):
        c.swipe(194, 121, 56, 121, dur=0.38)
        time.sleep(1.3)
    timer_h, _ = frame_hash(c.frame('timer'))
    # Don't tap Start if the first tap landed while the carousel was settling.
    for _ in range(3):
        c.hold(226, 224, .20)
        time.sleep(1.5)
        if frame_hash(c.frame('sound_list'))[0] != timer_h:
            break
    else:
        raise AssertionError('Timer did not open the sound list')

    ring = c.folder / 'audio.ring'
    ui_bin = ensure_native_ui()
    assert ui_bin is not None, 'Native UI binary unavailable for audio verification'
    audio_proc = subprocess.Popen(
        [str(ui_bin), '--verify-audio', str(ring), '--duration', '3.6'],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    time.sleep(0.35)
    c.hold(60, 219, .20)
    time.sleep(1.4)
    c.frame('alarm_selected')
    out, err = audio_proc.communicate(timeout=15)
    if audio_proc.returncode != 0:
        raise RuntimeError(f'CoreAudio verification failed (rc={audio_proc.returncode}): {out} {err}')
    stats = json.loads(out.strip().splitlines()[-1])
    print('coreaudio', json.dumps(stats, sort_keys=True), flush=True)
    assert stats['ring_mapped'] and stats['callbacks'] > 0
    assert stats['nonzero_frames'] > 0 and stats['peak'] > 100

    # 6. Return to Home -> Jiggle mode -> Sleep/Wake button exits jiggle -> Sleep -> Wake
    c.hold(20, 20, 1.8)
    time.sleep(1.2)
    back_home_h, _ = frame_hash(c.frame('back_home2'))
    assert back_home_h == home_h, 'Second hold-home did not return to Home'
    c.hold(120, 120, 1.8)
    time.sleep(0.5)
    jiggle_h, jiggle_cnt = frame_hash(c.frame('jiggle'))
    assert jiggle_cnt > 20000 and jiggle_h != home_h, 'Home icon hold did not enter jiggle mode'
    c.tap_key('p', 0.12)
    time.sleep(0.6)
    exited_h, _ = frame_hash(c.frame('jiggle_exited'))
    assert exited_h == home_h, 'Sleep/Wake did not exit jiggle mode'
    c.tap_key('p', 0.12)
    time.sleep(0.7)
    _, sleep_nb = frame_hash(c.frame('asleep'))
    assert sleep_nb == 0, f'Sleep/Wake did not turn backlight off (nb={sleep_nb})'
    c.tap_key('p', 0.12)
    time.sleep(0.7)
    _, wake_nb = frame_hash(c.frame('awake'))
    assert wake_nb > 15000, f'Sleep/Wake did not wake display (nb={wake_nb})'
    print('jiggle_and_sleep_wake ok', jiggle_h[:12], sleep_nb, wake_nb, flush=True)


def can_run_nano7():
    return all(p.is_file() for p in [N7_VROM, N7_BOOT, N7_NAND, N7_GID])


def _firmware_hint(path):
    """A plain message when a file is missing from the app's firmware folder."""
    if BUNDLE and _ENV_FW and Path(path).parent == _ENV_FW:
        return (f'Missing firmware file: {Path(path).name}\n'
                f'Copy the firmware files from the setup wizard into:\n  {_ENV_FW}')
    return None


def run_session(model, args):
    volatile = args.volatile or args.check or args.check_all or args.smoke_ui > 0
    folder = Path(tempfile.mkdtemp(prefix=f'{model}-', dir=os.environ.get('TMPDIR', tempfile.gettempdir())))
    print(folder, flush=True)
    ring_path = folder / 'audio.ring'
    fb_shm_path = folder / 'fb.shm'
    switch_out = folder / 'switch.model'
    env = {k: v for k, v in os.environ.items() if not k.startswith(('NANO6_', 'NANO7_'))}

    if model == 'nano6':
        loader = _pick_first(
            (_ENV_FW / 'bootloader-diag.dec') if _ENV_FW else None,
            _N6_OUT / 'bootloader-diag.dec',
            T / 'bootloader-diag.dec',
        ) if args.mode == 'diag' else BOOT
        image = _pick_first(
            (_FW6 / f'{args.mode}.dec') if _FW6 else None,
            (_ENV_FW / f'{args.mode}.dec') if _ENV_FW else None,
            _N6_OUT / f'{args.mode}.dec',
            T / f'{args.mode}.dec',
            ROOT / 'firmware/nano6/dec' / (args.mode + '.dec'),
        )
        env['NANO6_FIRMWARE'] = str(image)
        for path in [QEMU, ROM, NAND, loader, image]:
            if not path.is_file() or not path.stat().st_size:
                if group := _firmware_hint(path):
                    raise SystemExit(group)
                raise SystemExit('Missing or empty file: ' + str(path))
        state_dir = (folder / 'state') if volatile else Path(args.state_dir)
        if args.volume:
            vol = Path(args.volume).resolve(strict=True)
            if not vol.is_file():
                raise SystemExit('Need a nano6 volume file')
            env['NANO6_VOLUME'] = str(vol)
            st = vol.stat()
            state_dir = state_dir / f'volume-{st.st_ino}-{st.st_mtime_ns}'
        if args.mode != 'osos':
            state_dir = state_dir / args.mode
        state_dir.mkdir(parents=True, exist_ok=True)
        rtc_mode = '0' if (args.check or args.check_all) else args.rtc
        if args.mode == 'osos' and not volatile and not args.fresh:
            env['NANO6_LOAD_STATE'] = '1'
            env['NANO6_SAVE_ON_EXIT'] = '1'
        if args.tk:
            env['NANO6_DISP_LCD_TRACE'] = '1'
        mach = (
            f'nano6,bootrom={ROM},dfu-image={loader},nand-store={NAND},'
            f'state-dir={state_dir},rtc={rtc_mode},'
            f'audio-out=file:{ring_path},fb-shm={fb_shm_path}'
        )
        cmd = [
            str(QEMU), '-M', mach, '-display', 'none',
            '-serial', 'none', '-monitor', 'none', '-accel', 'tcg',
            '-chardev', 'null,id=semi',
            '-semihosting-config', 'enable=on,target=native,chardev=semi',
            '-qmp', 'unix:qmp,server=on,wait=off',
        ]
    else:
        if not can_run_nano7():
            raise SystemExit(_firmware_hint(N7_NAND) or 'nano7 firmware files not present under firmware/coldboot/')
        state_dir = (folder / 'state') if volatile else N7_STATE
        state_dir.mkdir(parents=True, exist_ok=True)
        env.update(
            NANO7_NAND_OVERLAY='1',
            NANO7_SKIP_BOOT_STATE='1',
            NANO7_V7_MMUOFF_UNALIGNED='1',
            NANO7_OS_ALIGN_OFF='1',
            NANO7_PPN_GEOM='real',
            NANO7_AES_GID_TABLE=str(N7_GID),
            NANO7_NANDC_FILE=str(N7_BOOT),
            NANO7_NAND_CACHE='1',
            NANO7_STATE_GZ='1',
        )
        if not volatile and not args.fresh:
            if (state_dir / 'slot0' / 'devices.vmstate').is_file():
                env['NANO7_LOAD_STATE'] = '1'
            env['NANO7_SAVE_ON_EXIT'] = '1'
        mach = (
            f'nano7,bootrom={N7_VROM},nand-miss=blank,nand-store={N7_NAND},'
            f'state-dir={state_dir},rtc={args.rtc},audio-out=file:{ring_path}'
        )
        cmd = [
            str(QEMU), '-M', mach, '-display', 'none',
            '-serial', 'none', '-monitor', 'none', '-accel', 'tcg',
            '-qmp', 'unix:qmp,server=on,wait=off',
        ]

    next_model = None
    with (folder / 'run.log').open('wb') as log:
        p = subprocess.Popen(cmd, cwd=folder, env=env, stdout=log, stderr=log)
        try:
            wait_for_socket(folder / 'qmp', p)
            if args.check or args.check_all:
                with connect(folder / 'qmp', p) as qmp:
                    c = Console(qmp, folder)
                    if args.check_all:
                        check_all(c)
                    else:
                        check(c)
                    if args.hold > 0:
                        time.sleep(args.hold)
                        c.frame('final')
            else:
                ui_bin = ensure_native_ui()
                assert ui_bin is not None, 'Native UI unavailable'
                ui_cmd = [
                    str(ui_bin),
                    '--model', model,
                    '--qmp', str(folder / 'qmp'),
                    '--log', str(folder / 'run.log'),
                    '--frame', str(folder / 'screen.ppm'),
                    '--ring', str(ring_path),
                    '--switch-out', str(switch_out),
                ]
                if model == 'nano6':
                    ui_cmd.extend(['--fb-shm', str(fb_shm_path)])
                if can_run_nano7() or model == 'nano7':
                    ui_cmd.append('--can-switch')
                if model == 'nano6':
                    ui_cmd.extend(['--state-dir', str(state_dir.resolve())])
                    if args.volume:
                        ui_cmd.extend(['--volume', str(vol)])
                if args.manual or (model == 'nano6' and args.mode != 'osos'):
                    ui_cmd.append('--manual')
                if args.smoke_ui > 0:
                    ui_cmd.extend(['--smoke-test', str(args.smoke_ui)])
                subprocess.run(ui_cmd, check=True)
                if switch_out.is_file():
                    want = switch_out.read_text().strip()
                    if want.startswith('volume='):
                        args.volume = want[len('volume='):] or None
                        next_model = 'nano6'
                    elif want in ('osos', 'disk', 'diag'):
                        args.mode, next_model = want, 'nano6'
                    elif want in ('nano6', 'nano7'):
                        args.mode = 'osos'
                        next_model = want
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
            if volatile and args.clean_tmp:
                shutil.rmtree(folder, ignore_errors=True)
    return next_model


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--volume', help='compact FAT32 volume from tools/nano6/volume.c')
    parser.add_argument('--mode', choices=['osos', 'disk', 'diag'], default='osos')
    parser.add_argument('--model', choices=['nano6', 'nano7'], default='nano6', help='starting iPod nano model')
    parser.add_argument('--rtc', default='host', help='RTC mode: host, 0, or Unix seconds')
    parser.add_argument('--state-dir', default=str(STATE_DIR_N6), help='save-state directory for persistent slot0')
    parser.add_argument('--fresh', action='store_true', help='cold boot without loading slot0')
    parser.add_argument('--volatile', action='store_true', help='run with temporary state directory')
    parser.add_argument('--clean-tmp', action='store_true', help='remove temporary run directory on exit')
    parser.add_argument('--check', action='store_true', help='test Phase 1 console input and five frames')
    parser.add_argument('--check-all', action='store_true', help='verify gestures, 4 orientations, MBX 3D, buttons, and live CoreAudio')
    parser.add_argument('--manual', action='store_true', help='leave first-run selection to the user')
    parser.add_argument('--hold', type=float, default=0, help='extra seconds after --check')
    parser.add_argument('--tk', action='store_true', help='enable legacy frame log traces')
    parser.add_argument('--smoke-ui', type=float, default=0, help='launch native UI for N seconds then exit cleanly')
    args = parser.parse_args()

    if args.model == 'nano7' and args.mode != 'osos':
        parser.error('--mode disk/diag requires --model nano6')
    model = args.model
    while model:
        model = run_session(model, args)


if __name__ == '__main__':
    main()
