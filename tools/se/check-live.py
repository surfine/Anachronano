# SPDX-License-Identifier: MIT
"""Check an already running test app without reinstalling or stopping it."""
import argparse, json, subprocess, time, uuid
from pathlib import Path
from deploy import Device, data_container, ipc_request, ROOT

args = argparse.ArgumentParser(description=__doc__)
args.add_argument('--ios27', metavar='UDID', help='use Nano Lab via CoreDevice instead of USB SE')
args.add_argument('--tap', nargs=2, type=int, metavar=('X','Y'))
args.add_argument('--layout',action='store_true',help='check both LCD sizes and edge hit targets')
opt = args.parse_args()
out = ROOT / 'build' / ('ios27' if opt.ios27 else 'se') / 'runs' / uuid.uuid4().hex
out.mkdir(parents=True)
print(out, flush=True)

def copy(direction, src, dest):
    return subprocess.run(['xcrun','devicectl','device','copy',direction,'--device',opt.ios27,
        '--domain-type','appDataContainer','--domain-identifier','me.aaronlau.NanoTCTILab',
        '--source',src,'--destination',dest,'--timeout','15'],capture_output=True,text=True)

if opt.ios27:
    base = 'Documents/nano-test'
    build = (ROOT/'build/ios27/NanoOnSE.app/b0-build.txt').read_text().strip()
else:
    dev = Device()
    base = data_container(dev) + '/Documents/nano-test'
    build = dev.run('cat /var/containers/Bundle/Application/*/NanoOnSE.app/b0-build.txt')[1].strip()

def request(cmd, params=None):
    rid = uuid.uuid4().hex
    if opt.ios27:
        src = out/(rid+'.request.json')
        src.write_text(json.dumps(dict(command=cmd,params=params or {},request_id=rid)))
        sent = copy('to',src,f'{base}/requests/{rid}.json')
        # A fast poller can consume the request before devicectl stats it.
        dest = out/(rid+'.json')
        for _ in range(5):
            time.sleep(.3)
            got = copy('from',f'{base}/responses/{rid}.json',dest)
            if not got.returncode:
                break
        else:
            raise RuntimeError(sent.stderr + got.stderr)
        res = json.loads(dest.read_text())
        if res.get('request_id') != rid:
            raise RuntimeError('wrong response')
    else:
        res = ipc_request(dev,base,rid,cmd,params)
        (out/(rid+'.json')).write_text(json.dumps(res))
    if not res.get('ok'):
        raise RuntimeError(res)
    return res['result']

def status():
    st = request('status')
    if not (st.get('build_id') == build and st.get('test_build') and st.get('launch_id')
            and st['protected_data_available'] and st['app_state']=='active'
            and st['guest']['ready'] and st['pid']==pid and not st['load_rejected']):
        raise RuntimeError(st)
    jit = st['jit']
    if opt.ios27:
        if jit['backend']!='tcti' or jit['requested'] or jit['self_test']!='not_requested':
            raise RuntimeError(jit)
    elif jit['backend']!='jit' or jit['self_test']!='passed':
        raise RuntimeError(jit)
    return st

def screenshot(name):
    result = request('screenshot',{'name':out.name+name})
    path = f'{base}/screenshots/{out.name}{name}.png'
    target = out/(name+'.png')
    if opt.ios27:
        copy('from',path,target).check_returncode()
    else:
        target.write_bytes(dev.cat_bytes(path))
    data = target.read_bytes()
    if data[:8]!=b'\x89PNG\r\n\x1a\n' or data[16:24]!=b'\0\0\0\xf0\0\0\x01\xb0':
        raise RuntimeError('invalid screenshot')
    return result['frame']

pid = request('ping')['pid']
first = status()
if opt.layout:
    sizes = {(547,984),(960,1728)} if opt.ios27 else {(387,697),(480,864)}
    regular = request('layout')
    other = request('layout',{'toggle':True})
    restored = request('layout',{'toggle':True})
    print(regular,other,restored)
    if (regular!=restored or {tuple(r['lcd_px']) for r in [regular,other]}!=sizes or
        any(r['edges']!=4 or r['buttons']!=7 for r in [regular,other])):
        raise RuntimeError('LCD size or hit-test failure')
before = screenshot('before')
if opt.tap:
    x,y = opt.tap
    if not (0<=x<240 and 0<=y<432):
        raise ValueError(opt.tap)
    request('tap',dict(x=x,y=y,ms=90))
    time.sleep(2)
    if screenshot('after') <= before or (out/'after.png').read_bytes()==(out/'before.png').read_bytes():
        raise RuntimeError('guest did not redraw')
last = status()
if last['launch_id']!=first['launch_id'] or last['heartbeat']<=first['heartbeat']:
    raise RuntimeError('app restarted or stopped responding')
print(json.dumps(last))
