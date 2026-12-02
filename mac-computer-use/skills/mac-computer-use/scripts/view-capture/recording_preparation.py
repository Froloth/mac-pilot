"""Explicit inspector restart. No attach, global environment, or dispatch retry."""
import datetime, hashlib, json, math, os, re, signal, subprocess, time
from pathlib import Path
import capture, edit_backend, resident_support

def _req(cond, msg):
    if not cond: raise ValueError(msg)
def _target(target):
    try: edit_backend.validate_target(target, exact_path=True, upper_device=True)
    except edit_backend.BackendError as e: raise ValueError(str(e))
def _boot_target(scope):
    parts = scope['bootIdentity'].split(':', 4)
    _req(len(parts) == 5 and all(re.fullmatch(r'[1-9][0-9]*|0', v) for v in parts[1:4]), 'Invalid boot identity')
    dev, pid, sec, usec, path = parts
    boot = dict(deviceID=dev, pid=int(pid), start=[int(sec), int(usec)], path=path); _target(boot)
    _req(dev == scope['deviceID'] and Path(path).name == 'launchd_sim', 'Invalid boot identity'); return boot
def validate_request(request):
    _req(type(request) is dict and set(request) == {'explicitClick', 'target', 'scope'} and request['explicitClick'] is True,
         'Explicit click and exact preparation fields required')
    target, scope = request['target'], request['scope']; _target(target)
    fields = set('deviceID bootIdentity presentation generation runtime'.split())
    _req(type(scope) is dict and set(scope) == fields, 'Invalid scope fields')
    _req(all(edit_backend.is_str(scope[k], 1024) for k in fields - {'generation'}), 'Invalid scope identity')
    _req(edit_backend.is_int(scope['generation'], 0, 2**64 - 1), 'Invalid generation')
    _req(scope['deviceID'] == target['deviceID'], 'Device mismatch'); _boot_target(scope)
def _unique(pairs):
    out = {}
    for k, v in pairs: _req(k not in out, 'Duplicate claim key'); out[k] = v
    return out
def _since(claim):
    val = datetime.datetime.fromisoformat(claim['since'].replace('Z', '+00:00'))
    _req(val.tzinfo is not None and val.utcoffset() is not None and math.isfinite(val.timestamp()), 'Invalid claim since'); return val
def _selected_claim(path, device):
    try: fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError: return None
    with os.fdopen(fd, 'rb') as s:
        before = os.fstat(s.fileno())
        _req(edit_backend.is_private(before, mode_mask=0o022) and before.st_size <= 1024 * 1024, 'Invalid claim file')
        data = s.read(1024 * 1024 + 1)
        fp = lambda v: (v.st_dev, v.st_ino, v.st_size, v.st_mtime_ns, v.st_ctime_ns)
        _req(len(data) <= 1024 * 1024 and fp(before) == fp(os.fstat(s.fileno())) == fp(os.stat(path, follow_symlinks=False)), 'Claim file changed')
    claims = json.loads(data, object_pairs_hook=_unique, parse_constant=lambda _: _req(False, 'Nonfinite claim JSON'))
    _req(type(claims) is dict, 'Invalid claims object')
    sel = [v for k, v in claims.items() if k.upper() == device.upper()]
    _req(len(sel) <= 1, 'Duplicate device claim')
    if not sel: return None
    c = sel[0]
    _req(type(c) is dict and set(c) == {'pid', 'by', 'note', 'since'} and edit_backend.is_int(c['pid'], 2, 2147483647), 'Invalid claim')
    _req(all(type(c[k]) is str for k in ('by', 'note', 'since')) and bool(c['by']), 'Invalid claim text')
    _since(c); return c
def _dead(pid):
    try: os.kill(pid, 0); return False
    except ProcessLookupError: return True
def _native(probe, pid):
    samples = (probe.status(pid), probe.identity(pid), probe.identity(pid), probe.status(pid))
    before, first, second, after = samples
    _req(all(x[k] == after[k] for x in (before, first, second) for k in ('pid', 'start', 'parent'))
         and first['path'] == second['path'] and all(x['state'] in (2, 3) for x in samples), 'Native ancestry invalid')
    _target(dict(pid=pid, start=after['start'], path=first['path'], deviceID='00000000-0000-4000-8000-000000000000'))
    return dict(pid=pid, start=after['start'], parent=after['parent'], path=first['path'])

class ClaimAdmission:
    def __init__(self, device, probe, *, _path_override=None, _wall=time.time, _dead_probe=_dead):
        self.device, self.probe, self.wall, self.dead = device, probe, _wall, _dead_probe
        self.path = _path_override or Path.home() / 'Library/Application Support/sim-pilot/claims.json'
        self.selected = _selected_claim(self.path, device); self.chain = None
        if self.selected is not None:
            self._time_check()
            if not self.dead(self.selected['pid']): self.chain = self._chain()
        self.recheck()
    def _time_check(self):
        now = self.wall(); _req(math.isfinite(now) and _since(self.selected).timestamp() <= now, 'Claim since later than observation')
    def _chain(self):
        pid, seen, chain = os.getpid(), set(), []
        for _ in range(32):
            _req(pid > 1 and pid not in seen, 'Invalid claimant ancestry'); seen.add(pid); nat = _native(self.probe, pid); chain.append(nat)
            if pid == self.selected['pid']:
                born = datetime.datetime.fromtimestamp(nat['start'][0], datetime.timezone.utc) + datetime.timedelta(microseconds=nat['start'][1])
                _req(born <= _since(self.selected) and all(_native(self.probe, it['pid']) == it for it in chain), 'Claimant ancestry invalid')
                return chain
            pid = nat['parent']
        raise ValueError('Claimant ancestry exceeds bound')
    def recheck(self):
        _req(_selected_claim(self.path, self.device) == self.selected, 'Selected claim changed')
        if self.selected is not None:
            self._time_check()
            if self.chain is None: _req(self.dead(self.selected['pid']), 'Dead claim is now live')
            else: _req(self._chain() == self.chain, 'Claimant ancestry changed')

def check_boot(scope, probe): capture.verify_target(probe, _boot_target(scope))
def recording_enabled(probe, pid):
    try: return capture.ProcessProbe.environ_values(probe, pid, b'SWIFTUI_VIEW_DEBUG=') == [b'287']
    except Exception: return False
def validate_setting(admission):
    res = Path(admission['build']['developer']).parent / 'PlugIns/DebuggerUI.framework/Versions/A/Resources/DebuggerUI.xcplugindata'
    _req(hashlib.sha256(res.read_bytes()).hexdigest() == 'fae3c0680c4ce3124c07159a38376d21999317973c34c45d76ff31a71b69cc3e', 'Unqualified Xcode')

def run(request, folder, probe, *, admit=resident_support.admit, _claim_capture=ClaimAdmission,
        boot=check_boot, setting=validate_setting, enabled=recording_enabled, execute=subprocess.run, terminate=os.kill, clock=time.monotonic, sleep=time.sleep):
    ledger, stage = None, 'notDispatched'; result = {'status': 'failed', 'stage': stage}
    try:
        validate_request(request); target, scope = request['target'], request['scope']
        claim = _claim_capture(target['deviceID'], probe); admission = admit({'target': target}); setting(admission); bundle = admission['bundleID']
        ledger = edit_backend.Ledger({'target': target})
        _req(ledger.state and ledger.state['authority'] == 'released', 'Released ledger required')
        marker = ledger.root / (edit_backend.digest(target) + '.recording')
        _req(not marker.exists(), 'Restart already dispatched')
        def fresh(require_target=True):
            _req(not (folder / 'cancel').exists(), 'Cancelled'); claim.recheck(); boot(scope, probe)
            if require_target: capture.verify_target(probe, target)
        fresh(); edit_backend.atomic_write(marker, {'stage': 'terminationDispatch', 'target': target})
        stage = 'terminationDispatch'; fresh(); terminate(target['pid'], signal.SIGTERM); deadline = clock() + 8
        while True:
            try: st = probe.status(target['pid']); gone = st['start'] != target['start'] or st['state'] == 5
            except Exception: gone = _dead(target['pid'])
            if gone: break
            _req(clock() < deadline, 'Termination not observed'); sleep(.05)
        stage = 'terminated'; fresh(False); edit_backend.atomic_write(marker, {'stage': 'launchDispatch', 'target': target}); stage = 'launchDispatch'
        env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(Path.home()), 'DEVELOPER_DIR': admission['build']['developer'], 'SIMCTL_CHILD_SWIFTUI_VIEW_DEBUG': '287'}
        sim = lambda args, t: execute(['/usr/bin/xcrun', 'simctl', *args], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=t, check=False)
        fresh(False)
        try:
            launched = sim(['launch', target['deviceID'], bundle], 15)
            m = re.fullmatch(re.escape(bundle) + r': (\d+)\s*', launched.stdout.decode())
            _req(not launched.returncode and m, 'Launch PID unverified'); pid = int(m[1])
        except (subprocess.TimeoutExpired, ValueError):
            listing = sim(['spawn', target['deviceID'], 'launchctl', 'list'], 5)
            matches = re.findall(r'(?m)^(\d+)\s+[^\s]+\s+UIKitApplication:' + re.escape(bundle) + r'\[[^\]]+\]\s*$', listing.stdout.decode())
            result['reconciliation'] = 'matchingLifetimeObserved' if len(matches) == 1 else 'unresolved'
            if len(matches) == 1:
                actual = probe.identity(int(matches[0]), device=True)
                if actual['deviceID'] == target['deviceID'] and actual['path'] == target['path'] and actual['start'] != target['start']:
                    result['observedTarget'] = {k: actual[k] for k in target}
            raise ValueError('Launch outcome uncertain')
        fresh(False); actual = probe.identity(pid, device=True); new = {k: actual[k] for k in ('pid', 'start', 'path', 'deviceID')}
        _req(new['path'] == target['path'] and new['deviceID'] == target['deviceID'] and new['start'] != target['start'], 'Launched lifetime mismatch')
        capture.verify_target(probe, new); _req(enabled(probe, pid), 'Recording env unverified')
        capture.verify_target(probe, new); fresh(False); result.update(status='success', target=new); stage = 'newLifetimeBound'
    except Exception as error: result.update(status='outcomeUncertain' if stage in ('terminationDispatch', 'launchDispatch') else 'failed', message=str(error))
    finally:
        result['stage'] = stage
        if ledger is not None: ledger.close()
    return result
