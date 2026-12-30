#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build, verify, install (TrollStore helper) and test NanoOnSE on the iPhone SE.

State machine kept in build/se/runs/<run_id>/run.json; evidence (status, install
log, guest screenshots) in the same folder. build/se is ignored by git.

The root password is read from SE_SUDO_PASSWORD or prompted; it is never
written to disk or printed. System settings are not modified.

    SE_SUDO_PASSWORD=... python3 tools/se/deploy.py --test --smoke
"""
import uuid
import argparse, getpass, hashlib, json, os, re, shlex, subprocess, sys, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
W = ROOT / 'build/se'
USB = W / 'usb-login'
BUNDLE_ID = 'me.aaron.nanoonse'


class DeployError(RuntimeError):
    pass


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()


class Device:
    def __init__(self):
        self.password = os.environ.get('SE_SUDO_PASSWORD')

    def _pw(self):
        if not self.password:
            if not sys.stdin.isatty():
                raise DeployError('root action needs SE_SUDO_PASSWORD or an interactive terminal')
            self.password = getpass.getpass('SE sudo password: ')
        return self.password

    def _sanitize(self, text):
        pw = self.password
        if pw and text:
            text = text.replace(pw, '***')
        return text

    def run(self, script, timeout=120):
        """Run a sh script as mobile; returns (rc, stdout, stderr)."""
        payload = '( set -e\n' + script + '\n)\n__rc=$?\necho __RC=$__rc\n'
        p = subprocess.run([str(USB), 'sh -s'], input=payload, text=True,
                           capture_output=True, timeout=timeout)
        out, err = p.stdout or '', p.stderr or ''
        m = re.findall(r'^__RC=(-?\d+)$', out, re.M)
        rc = int(m[-1]) if m else p.returncode
        out = re.sub(r'^__RC=-?\d+\n?$', '', out, flags=re.M)
        return rc, self._sanitize(out), self._sanitize(err)

    def sudo(self, cmd, timeout=180):
        pw = self._pw()
        line = ("printf '%s\\n' " + shlex.quote(pw) + ' | sudo -S sh -c ' +
                shlex.quote(cmd) + ' 2>&1; __rc=$?; echo __RC=$__rc')
        p = subprocess.run([str(USB), 'sh -s'], input=line + '\n', text=True,
                           capture_output=True, timeout=timeout)
        out, err = p.stdout or '', p.stderr or ''
        m = re.findall(r'^__RC=(-?\d+)$', out, re.M)
        rc = int(m[-1]) if m else p.returncode
        out = re.sub(r'^__RC=-?\d+\n?$', '', out, flags=re.M)
        out = out.replace('[sudo] password for mobile: ', '')
        return rc, self._sanitize(out), self._sanitize(err)

    def cat(self, path, timeout=60):
        rc, out, err = self.run(f'cat "{path}"', timeout=timeout)
        return out if rc == 0 else None

    def cat_bytes(self, path, timeout=120):
        p = subprocess.run([str(USB), f'cat "{path}"'], capture_output=True, timeout=timeout)
        if p.returncode != 0:
            return None
        return p.stdout

    def put(self, path, data, timeout=180):
        if isinstance(data, str):
            data = data.encode()
        p = subprocess.run([str(USB), f'cat > "{path}"'], input=data,
                           capture_output=True, timeout=timeout)
        if p.returncode != 0:
            raise DeployError('upload failed: ' + self._sanitize(p.stderr.decode('utf-8', 'replace')))

    def exists(self, path):
        return self.run(f'test -e "{path}"')[0] == 0

    def pid(self):
        rc, out, _ = self.run("ps -axo pid,comm | grep '/NanoOnSE$' | grep -v grep || true")
        if rc != 0:
            raise DeployError("cannot determine running app PID")
        for line in out.splitlines():
            parts = line.split()
            if parts and parts[0].isdigit():
                return int(parts[0])
        return 0


def discover(dev, label, pattern):
    rc, out, err = dev.run(f'for p in {pattern}; do [ -e "$p" ] && echo "$p"; done')
    items = [l for l in out.splitlines() if l.strip()]
    if len(items) > 1:
        raise DeployError(f'multiple candidates for {label}: {items}')
    return items[0] if items else None


def bundle_path(dev):
    rc, out, _ = dev.run('for p in /var/containers/Bundle/Application/*/*.app; do '
                         '[ -f "$p/Info.plist" ] || continue; '
                         f'grep -q {BUNDLE_ID} "$p/Info.plist" 2>/dev/null && echo "$p"; done')
    items = sorted(set(l.strip() for l in out.splitlines() if l.strip()))
    if len(items) > 1:
        raise DeployError('multiple app bundles for ' + BUNDLE_ID + ': ' + repr(items))
    return items[0] if items else None


def data_container(dev):
    rc, out, _ = dev.run('for p in /var/mobile/Containers/Data/Application/*; do '
                         '[ -d "$p/Documents/nano" ] && echo "$p"; done')
    items = sorted(set(l.strip() for l in out.splitlines() if l.strip()))
    if len(items) > 1:
        raise DeployError('multiple data containers with Documents/nano: ' + repr(items))
    return items[0] if items else None


def downloads_dir(dev):
    rc, out, _ = dev.run('for d in /var/mobile/Containers/Shared/AppGroup/*/"File Provider Storage/Downloads"; '
                         'do [ -d "$d" ] && echo "$d"; done')
    items = [l for l in out.splitlines() if l.strip()]
    if len(items) != 1:
        raise DeployError('Downloads folder not unique: ' + repr(items))
    return items[0]


def trollstore_helper(dev):
    rc, out, _ = dev.run('for p in /var/containers/Bundle/Application/*/TrollStore.app/trollstorehelper; '
                         'do [ -x "$p" ] && echo "$p"; done')
    items = [l for l in out.splitlines() if l.strip()]
    if len(items) != 1:
        raise DeployError('TrollStore helper not found: ' + repr(items))
    return items[0]


def read_status(dev, dpath):
    text = dev.cat(dpath + '/Documents/nano/b0-status.json')
    if not text:
        return None
    try:
        return json.loads(text)
    except ValueError:
        return None


def wait_for(fn, timeout, interval=1.0, what='condition'):
    t0 = time.monotonic()
    last = None
    while time.monotonic() - t0 < timeout:
        last = fn()
        if last:
            return last
        time.sleep(interval)
    raise DeployError(f'timeout waiting for {what}')


class Run:
    def __init__(self, run_id, testing):
        self.id = run_id
        self.dir = W / 'runs' / run_id
        self.dir.mkdir(parents=True, exist_ok=True)
        self.data = {'schema': 1, 'run_id': run_id, 'testing': testing,
                     'started': time.time(), 'state': 'START', 'states': [], 'events': {}}
        self.save()

    def state(self, name, **extra):
        self.data['state'] = name
        self.data['states'].append({'state': name, 't': time.time(), **extra})
        self.data['events'][name] = {'t': time.time(), **extra}
        self.save()

    def save(self):
        (self.dir / 'run.json').write_text(json.dumps(self.data, indent=2) + '\n')

    def write(self, name, obj):
        p = self.dir / name
        if isinstance(obj, (dict, list)):
            p.write_text(json.dumps(obj, indent=2) + '\n')
        elif isinstance(obj, bytes):
            p.write_bytes(obj)
        else:
            p.write_text(str(obj))


def build_and_verify(run, testing):
    env = dict(os.environ)
    env.pop("IOS27_UDID", None)
    if testing:
        env['SE_TESTING'] = '1'
    else:
        env.pop('SE_TESTING', None)
    p = subprocess.run(['bash', 'tools/se/build-app.sh'], cwd=ROOT, env=env,
                       capture_output=True, text=True, timeout=600)
    run.write('build.log', p.stdout + p.stderr)
    if p.returncode != 0:
        raise DeployError('build-app.sh failed (see build.log)')
    app = W / 'NanoOnSE.app'
    tipa = W / 'NanoOnSE.tipa'
    build_id = (app / 'b0-build.txt').read_text().strip()
    if not tipa.is_file() or tipa.stat().st_size == 0:
        raise DeployError('tipa missing')
    listing = subprocess.check_output(['unzip', '-Z1', str(tipa)], text=True)
    for need in ('Payload/NanoOnSE.app/NanoOnSE', 'Payload/NanoOnSE.app/Info.plist',
                 'Payload/NanoOnSE.app/b0-build.txt'):
        if need not in listing.splitlines():
            raise DeployError('tipa missing ' + need)
    t = subprocess.run(['unzip', '-tq', str(tipa)], capture_output=True, text=True)
    if t.returncode != 0:
        raise DeployError('tipa zip check failed: ' + t.stderr)
    inner = subprocess.check_output(['unzip', '-p', str(tipa),
                                     'Payload/NanoOnSE.app/b0-build.txt'], text=True).strip()
    if inner != build_id:
        raise DeployError('tipa b0-build mismatch')
    digest = sha256(tipa)
    rel_manifest = W / 'releases' / build_id / 'manifest.json'
    rel = json.loads(rel_manifest.read_text()) if rel_manifest.is_file() else {}
    if rel and rel.get('tipa_sha256') != digest:
        raise DeployError('release manifest sha mismatch')
    if rel and bool(rel.get('testing')) != bool(testing):
        raise DeployError('release manifest testing flag mismatch')
    info = {'build_id': build_id, 'tipa_sha256': digest, 'tipa_bytes': tipa.stat().st_size,
            'release_manifest': str(rel_manifest.relative_to(ROOT)) if rel_manifest.is_file() else None}
    run.data['build'] = info
    run.state('BUILD_VERIFIED', **info)
    return build_id, digest


def stop_running_app(dev, run):
    dpath = data_container(dev)
    pid = dev.pid()
    if not pid:
        run.state('APP_NOT_RUNNING')
        return dpath
    old = read_status(dev, dpath) if dpath else None
    if not old or old.get('schema') != 2 or old.get('pid') != pid or not old.get('launch_id'):
        raise DeployError('no current status for running PID; open NanoOnSE and retry')
    if not old.get('protected_data_available'):
        raise DeployError('BLOCKED_DEVICE_LOCKED: unlock and open NanoOnSE before updating')
    old_gen = old['save']['generation']
    # A committed generation persists after resume, even during new playback.
    if old['app_state'] != 'active':
        raise DeployError('open NanoOnSE first to establish a fresh save boundary')
    run.data.update(previous_launch_id=old['launch_id'], save_before=old_gen)
    if old['app_state'] == 'active':
        rc, _, _ = dev.run('uiopen --bundleid com.apple.Preferences')
        if rc:
            raise DeployError('cannot background app')

    def saved():
        st = read_status(dev, dpath)
        if not st:
            return None
        if st.get('pid') != pid or st.get('launch_id') != old['launch_id']:
            raise DeployError('app changed while waiting for save')
        save = st.get('save') or {}
        if save.get('state') == 'failed':
            raise DeployError('background save failed; update stopped')
        if st.get('app_state') != 'background' or save.get('state') != 'committed':
            return None
        gen = save.get('generation', 0)
        if gen > old_gen:
            return st

    verified = wait_for(saved, 90, 1.0, 'background save (pause playback before updating)')
    run.write('status-after-save.json', verified)
    slot = dpath + '/Documents/nano/st/slot0'
    manifest = json.loads(dev.cat(slot + '/manifest.json') or '{}')
    if manifest.get('generation') != verified['save']['generation'] or not dev.exists(slot + '/devices.vmstate'):
        raise DeployError('save manifest or vmstate missing or stale')
    dev._pw()  # prompt before the final state check, never after it
    current = saved()
    if not current or current['save']['generation'] != manifest['generation'] or dev.pid() != pid:
        raise DeployError('app no longer safely backgrounded')
    rc, out, err = dev.sudo(f'kill -TERM {pid}', timeout=60)
    if rc != 0:
        raise DeployError('could not stop app: ' + out + err)
    wait_for(lambda: dev.pid() == 0, 15, 0.5, 'app to stop')
    run.state('APP_STOPPED', pid=pid, save_verified=bool(verified))
    return data_container(dev) or dpath


def upload(dev, tipa, digest, run_id):
    dl = downloads_dir(dev)
    partial = f'{dl}/NanoOnSE-{run_id}.tipa.partial'
    final = f'{dl}/NanoOnSE-{run_id}.tipa'
    data = tipa.read_bytes()
    for attempt in range(3):
        rc, out, err = dev.run(f'rm -f "{partial}"')
        dev.put(partial, data)
        back = dev.cat_bytes(partial)
        if back is not None and hashlib.sha256(back).hexdigest() == digest:
            break
        time.sleep(1)
    else:
        dev.run(f'rm -f "{partial}"')
        raise DeployError('upload hash mismatch after retries')
    rc, out, err = dev.run(f'mv "{partial}" "{final}"')
    if rc != 0:
        raise DeployError('rename partial failed: ' + out + err)
    back = dev.cat_bytes(final)
    if back is None or hashlib.sha256(back).hexdigest() != digest:
        raise DeployError('remote final hash mismatch')
    run = {'remote_path': final, 'remote_partial': partial, 'bytes': len(data)}
    return run


def install(dev, helper, remote_path, run):
    rc, out, err = dev.sudo(f'"{helper}" install "{remote_path}"', timeout=300)
    run.write('install.log', out + ('\n[stderr]\n' + err if err else ''))
    if rc != 0:
        hints = {171: 'app ownership conflict (do not auto force)',
                 181: 'app registration failed', 182: 'developer mode required',
                 183: 'developer mode handling failed', 184: 'encrypted executable check',
                 185: 'signature processing failed'}
        raise DeployError(f'trollstorehelper failed rc={rc} ({hints.get(rc, "unknown")})')
    if 'trollstorehelper returning 0' not in out:
        raise DeployError('helper rc=0 but success line missing: ' + out.strip()[-200:])
    t0 = time.time()
    while True:
        b = bundle_path(dev)
        if b:
            rc2, bid, _ = dev.run(f'cat "{b}/b0-build.txt"')
            if rc2 == 0 and bid.strip():
                break
        if time.time() - t0 > 20:
            raise DeployError('installed bundle not found after install')
        time.sleep(1)
    return b, bid.strip()


def ipc_request(dev, ipc_dir, req_id, command, params=None, timeout=15):
    req_id = f"{uuid.uuid4().hex}-{req_id}"
    body = json.dumps({'request_id': req_id, 'command': command, 'params': params or {}})
    base = ipc_dir + '/requests'
    tmp = f'{base}/{req_id}.json.tmp'
    fin = f'{base}/{req_id}.json'
    dev.put(tmp, body + '\n')
    rc, out, err = dev.run(f'mv "{tmp}" "{fin}"')
    if rc != 0:
        raise DeployError('cannot queue IPC request: ' + out + err)
    resp_path = f'{ipc_dir}/responses/{req_id}.json'
    t0 = time.time()
    while time.time() - t0 < timeout:
        text = dev.cat(resp_path)
        if text:
            try:
                reply = json.loads(text)
                if reply.get('request_id') != req_id:
                    raise DeployError('IPC response identity mismatch')
                return reply
            except ValueError:
                pass
        time.sleep(0.4)
    raise DeployError(f'IPC timeout: {command}')


def pull_file(dev, remote, local):
    data = dev.cat_bytes(remote)
    if not data or not data.startswith(b'\x89PNG\r\n\x1a\n'):
        raise DeployError('missing or invalid guest PNG')
    local.write_bytes(data)
    return local


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--test', action='store_true', help='build with NANO_SE_TESTING=1 and use the test IPC')
    ap.add_argument('--smoke', action='store_true', help='verify guest redraw after test taps')
    args = ap.parse_args()
    testing = args.test or args.smoke
    run_id = 'R' + time.strftime('%Y%m%d-%H%M%S')
    run = Run(run_id, testing)
    dev = Device()
    files = {}
    try:
        build_id, digest = build_and_verify(run, testing)
        rc, out, err = dev.run('echo up')
        if rc != 0 or out.strip() != 'up':
            raise DeployError('SE not reachable over usb-login: ' + err.strip())
        helper = trollstore_helper(dev)
        bundle_before = bundle_path(dev)
        container_before = data_container(dev)
        run.data['before'] = {'bundle': bundle_before, 'container': container_before}
        run.write('containers-before.json', run.data['before'])
        dpath = stop_running_app(dev, run)
        if not dpath or not dev.exists(dpath + '/Documents/nano'):
            raise DeployError('data container with Documents/nano not found')
        up = upload(dev, W / 'NanoOnSE.tipa', digest, run_id)
        files['remote_tipa'] = up['remote_path']
        files['remote_partial'] = up['remote_partial']
        run.state('UPLOAD_VERIFIED', bytes=up['bytes'], sha256=digest)
        run.state('INSTALL_STARTED')
        bpath, installed_bid = install(dev, helper, up['remote_path'], run)
        if installed_bid != build_id:
            raise DeployError(f'installed build {installed_bid} != built {build_id}')
        run.data['installed'] = {'bundle': bpath, 'build_id': installed_bid}
        run.state('BUILD_MATCHED', bundle=bpath, build_id=installed_bid)
        container_after = data_container(dev)
        bundle_after = bundle_path(dev)
        run.data['after'] = {'bundle': bundle_after, 'container': container_after}
        run.write('containers-after.json', run.data['after'])
        if container_before and container_after != container_before:
            raise DeployError('CONTAINER_CHANGED: data container changed after install '
                              f'({container_before} -> {container_after}); stopping before launch, '
                              'restore Documents/nano before continuing')
        dpath = container_after or dpath
        checks = ('vrom_skip2.bin', 'N31.bootloader.rb3', 'gid.tab', 'nand.factory.idx',
                  'apps', 'media', 'st/slot0/devices.vmstate')
        present = {}
        for name in checks:
            rc, o, _ = dev.run(f'if [ -d "{dpath}/Documents/nano/{name}" ]; then echo dir; else wc -c < "{dpath}/Documents/nano/{name}" 2>/dev/null || true; fi')
            present[name] = o.strip()
        missing = [k for k, v in present.items() if not v]
        if missing:
            raise DeployError('data container missing: ' + ', '.join(missing))
        manifest_text = dev.cat(dpath + '/Documents/nano/st/slot0/manifest.json')
        manifest = None
        if manifest_text:
            try:
                manifest = json.loads(manifest_text)
            except ValueError:
                manifest = None
        run.data['data'] = {'container': dpath, 'present': present,
                            'manifest': manifest}
        run.state('DATA_VERIFIED', container=dpath, manifest_generation=(manifest or {}).get('generation'))
        dev.put(dpath + '/Documents/nano/run-id.txt', run_id + '\n')
        old_launch = run.data.get('previous_launch_id')
        rc, out, err = dev.run(f'uiopen --bundleid {BUNDLE_ID}')
        if rc != 0:
            raise DeployError('uiopen failed: ' + out + err)

        def ready():
            st = read_status(dev, dpath)
            if not st or st.get('schema', 0) < 2:
                return None
            if st.get('build_id') != build_id or st.get('run_id') != run_id:
                return None
            if old_launch and st.get('launch_id') == old_launch:
                return None
            if st.get('app_state') == 'active' and not st.get('protected_data_available'):
                raise DeployError('BLOCKED_DEVICE_LOCKED: app active but protected_data_available=false; '
                                  'wait for the user to unlock the device with its passcode')
            if st.get('app_state') != 'active' or not st.get('protected_data_available'):
                return None
            if ((st.get('jit') or {}).get('self_test') != 'passed'):
                return None
            if not (st.get('guest') or {}).get('ready'):
                return None
            return st

        st = wait_for(ready, 120, 1.5, 'foreground app status (schema 2)')
        run.write('status.json', st)
        run.state('FOREGROUND_READY', pid=st.get('pid'), launch_id=st.get('launch_id'),
                  backend=(st.get('jit') or {}).get('backend'),
                  boot_to_first_frame_s=(st.get('guest') or {}).get('boot_to_first_frame_s'))
        hb1 = st.get('heartbeat', 0)
        def live():
            current = ready()
            if current and current.get('launch_id') == st['launch_id'] and current.get('heartbeat', 0) > hb1:
                return current

        wait_for(live, 15, 1.0, 'heartbeat increase')

        if testing:
            ipc = dpath + '/Documents/nano-test'
            t0 = time.time()
            while time.time() - t0 < 20:
                if dev.exists(ipc + '/requests'):
                    break
                time.sleep(1)
            else:
                raise DeployError('test IPC folder missing (test build not active?)')
            pong = ipc_request(dev, ipc, 1, 'ping')
            if not pong.get('ok') or pong['result'].get('pid') != st['pid']:
                raise DeployError('IPC ping failed: ' + json.dumps(pong))
            status2 = ipc_request(dev, ipc, 2, 'status')
            if not status2.get('ok') or status2['result'].get('launch_id') != st['launch_id']:
                raise DeployError('IPC launch changed')
            run.write('status-ipc.json', status2)
            shot = ipc_request(dev, ipc, 3, 'screenshot', {'name': 'guest-home'})
            if not shot.get('ok'):
                raise DeployError('guest screenshot failed: ' + json.dumps(shot))
            rel = shot['result']['path']
            pull_file(dev, ipc + '/' + rel, run.dir / 'guest-home.png')
            run.state('TEST_IPC_READY', screenshot=rel)
            if args.smoke:
                taps = [(4, 60, 80, 1.5), (5, 120, 250, 1.2),
                        (6, 120, 42, 1.2), (7, 120, 80, 2.2)]
                for rid, x, y, pause in taps:
                    r = ipc_request(dev, ipc, rid, 'tap', {'x': x, 'y': y, 'ms': 90})
                    if not r.get('ok'):
                        raise DeployError('tap failed: ' + json.dumps(r))
                    time.sleep(pause)
                shot2 = ipc_request(dev, ipc, 8, 'screenshot', {'name': 'guest-after-taps'})
                if not shot2.get('ok'):
                    raise DeployError('guest screenshot failed: ' + json.dumps(shot2))
                pull_file(dev, ipc + '/' + shot2['result']['path'], run.dir / 'guest-after-taps.png')
                if (run.dir / 'guest-home.png').read_bytes() == (run.dir / 'guest-after-taps.png').read_bytes():
                    raise DeployError('no visible change after taps')
                time.sleep(1.5)
                st3 = live()
                if not st3:
                    raise DeployError('app not healthy after smoke test')
                run.write('status-after-smoke.json', st3)
            run.state('REGRESSION_PASSED')

        # Cleanup: uploaded packages only (never touch TrollStore, containers or caches).
        removed = []
        for key in ('remote_tipa', 'remote_partial'):
            p = files.get(key)
            if p and dev.exists(p):
                rc, _, _ = dev.run(f'rm -f "{p}"')
                if rc == 0:
                    removed.append(p)
        stale = [p for p in removed if not dev.exists(p)]
        run.data['cleanup'] = {'removed': stale,
                               'project_files_clean': [p for p in files.values() if p and dev.exists(p)] == [],
                               'app_data_verified': True, 'app_build_verified': True,
                               'springboard_runtime_clean': None,
                               'result': 'PASS_WITH_RUNTIME_RESIDUE_NOTE'}
        if not run.data['cleanup']['project_files_clean']:
            raise DeployError('upload cleanup incomplete')
        run.state('CLEANUP_VERIFIED', **run.data['cleanup'])
        run.data['finished'] = time.time()
        run.data['result'] = 'PASS'
        run.state('DONE')
        print(json.dumps({'run_id': run_id, 'result': 'PASS', 'run_dir': str(run.dir),
                          'build_id': build_id, 'bundle': bpath, 'data_container': dpath,
                          'state': run.data['state']}, ensure_ascii=False))
    except Exception as e:
        msg = dev._sanitize(str(e)) if isinstance(e, DeployError) else dev._sanitize(f'{type(e).__name__}: {e}')
        run.data['result'] = 'FAIL'
        run.data['error'] = msg
        run.state('FAILED', error=msg)
        for key in ('remote_tipa', 'remote_partial'):
            p = files.get(key)
            if p:
                dev.run(f'rm -f "{p}"')
        print(json.dumps({'run_id': run_id, 'result': 'FAIL', 'error': msg,
                          'run_dir': str(run.dir)}, ensure_ascii=False), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
