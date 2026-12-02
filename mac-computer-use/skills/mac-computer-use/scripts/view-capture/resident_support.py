"""Locally verified build, target signature and selected Simulator tuple admission."""
import hashlib, json, os, plistlib, subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
def run(args): return subprocess.check_output(args, stderr=subprocess.PIPE, timeout=8)
def sha(path): return hashlib.sha256(Path(path).read_bytes()).hexdigest()
def _req(cond, msg):
    if not cond: raise RuntimeError(msg)

def manifest():
    v = json.loads((HERE / 'resident-build.json').read_text()); img = HERE / v['image']
    _req(v['abi'] == 2 and v['image'] == 'mac-cu-resident-v2.dylib' and v['architecture'] == 'arm64' and sha(img) == v['sha256'], 'Resident ABI/image hash mismatch')
    for name, expected in v['sources'].items():
        _req(Path(name).name == name and sha(HERE / name) == expected, 'Resident resource changed: ' + name)
    run(['/usr/bin/codesign', '--verify', '--strict', str(img)]); return v

def admit(request):
    m = manifest(); out = lambda *a: run(list(a)).decode().strip()
    dev = Path(out('/usr/bin/xcode-select', '-p')).resolve()
    sdk = Path(out('/usr/bin/xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path')).resolve()
    fw, ver = dev.parent / 'SharedFrameworks/LLDB.framework', 'Xcode 27.2\nBuild version 27B48'
    _req(str(dev) == m['developer'] and str(sdk) == m['sdk'] and out('/usr/bin/xcodebuild', '-version') == ver == m['xcodeVersion']
         and sha(sdk / 'SDKSettings.json') == m['sdkSHA256'] and sha((fw / 'LLDB').resolve()) == m['lldbSHA256']
         and sha((fw / 'Resources/debugserver').resolve()) == m['debugserverSHA256'], 'Unsupported Xcode/LLDB/SDK tuple')
    simctl = lambda *a: run(['/usr/bin/xcrun', 'simctl', *a])
    dev_id = request['target']['deviceID']
    sel = [(rt, d) for rt, ds in json.loads(simctl('list', 'devices', '--json'))['devices'].items() for d in ds if d['udid'].upper() == dev_id.upper()]
    _req(len(sel) == 1 and sel[0][1]['state'] == 'Booted', 'Selected device must be Booted')
    found = [r for r in json.loads(simctl('list', 'runtimes', '--json'))['runtimes'] if r['identifier'] == sel[0][0]]
    _req(len(found) == 1 and found[0].get('version') == '27.2' and found[0].get('buildversion') == '24B114' and found[0].get('isAvailable'), 'Unsupported Simulator runtime')
    exe = Path(request['target']['path']).resolve(); app = exe.parent
    info = plistlib.loads((app / 'Info.plist').read_bytes()); bundle = info.get('CFBundleIdentifier')
    _req(app.suffix == '.app' and info.get('CFBundleExecutable') == exe.name and isinstance(bundle, str)
         and not bundle.startswith('com.apple.') and '/Containers/Bundle/Application/' in str(app), 'Installed user app required')
    _req(Path(simctl('get_app_container', dev_id, bundle, 'app').decode().strip()).resolve() == app, 'App container mismatch')
    run(['/usr/bin/codesign', '--verify', '--strict', str(app)])
    raw = run(['/usr/bin/codesign', '-d', '--xml', '--entitlements', '-', str(exe)])
    _req(len(raw) <= 65536 and plistlib.loads(raw).get('com.apple.security.get-task-allow') is True, 'Missing get-task-allow')
    data = Path(simctl('get_app_container', dev_id, bundle, 'data').decode().strip()).resolve()
    _req('/Containers/Data/Application/' in str(data), 'Unrecognized data container')
    return {'build': m, 'bundleID': bundle, 'data': str(data), 'runtime': found[0],
            'signedDebugEntitlement': 'com.apple.security.get-task-allow', 'targetResigned': False, 'executableSHA256': sha(exe)}

def stage(wire, admission):
    m = admission['build']; import resident_protocol as p
    key = hashlib.sha256(p.json_bytes(wire['target'])).hexdigest()
    root = Path(admission['data']) / 'Library/Caches/org.oozoofrog.mac-cu-resident' / key
    root.parent.mkdir(mode=0o700, exist_ok=True); root.mkdir(mode=0o700, exist_ok=True); os.close(p.directory(root))
    pin, image = root / 'pin.json', root / m['image']
    expected = {'target': wire['target'], 'abi': 2, 'sha256': m['sha256'], 'uuid': m['uuid'], 'path': str(image)}
    if pin.exists():
        _req(not pin.is_symlink() and json.loads(pin.read_text()) == expected and not image.is_symlink() and sha(image) == m['sha256'], 'Damaged resident pin')
    else:
        for path, payload, mode in ((image, (HERE / m['image']).read_bytes(), 0o700), (pin, json.dumps(expected).encode(), 0o600)):
            with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, mode), 'wb') as f:
                f.write(payload); f.flush(); os.fsync(f.fileno())
            if path == image: run(['/usr/bin/codesign', '--verify', '--strict', str(image)])
    channel = root / wire['operationID']; channel.mkdir(mode=0o700); return image, channel
