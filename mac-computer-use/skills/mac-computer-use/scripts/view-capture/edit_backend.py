"""Closed fixture edit protocol, durable host admission and fixed expression generation."""
import base64, fcntl, hashlib, importlib.util, json, math, os, re, stat, sys, tempfile, time, uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAX_OPERATIONS, MAX_RESULTS, MAX_RETIRED_EPOCHS, MAX_NODES, TTL = 4096, 256, 64, 20000, 120
FIXTURE_EDIT_ENABLED, GENERAL_APP_EDIT_QUALIFIED = True, False
_KINDS = ('capture', 'edit', 'revert', 'release')
_AUTHORITIES = ('inactive', 'active', 'revoked', 'released', 'quarantined', 'expired')
_STATUSES = set('success noChange rejected conflict expired busy outcomeUncertain resultUnavailable '
                'undoConflict keyCollision ownershipConflict capacityExceeded unsupported failed'.split())
_OUTCOMES = ('notEntered', 'appliedObserved', 'enteredUnverified', 'uncertain', 'notApplicable')
_PROOF_FIELDS = set('ownerID inspectionID targetEpoch captureID operationID requestDigest sequence entryTransitionID'.split())
_UNDO_FIELDS = set('nodeToken property before applied revision expectedParentToken expectedWindowToken expectedClass'.split())
_STORED_FIELDS = set(
    'schemaVersion validationOnly status operationID requestDigest ownerID inspectionID targetEpoch captureID target '
    'reasonCode phase mutationOutcome setterEntered before requested observed undoToken needsRefresh propertyRevision '
    'nodeToken property postcondition authorityRevoked registryReleased remainingOwnedEntries residualState releaseProof '
    'evidenceDirectory'.split())
_UPPER_KEYS = ('ownerID inspectionID operationID targetEpoch replaceCaptureID captureID '
               'nodeToken expectedParentToken expectedWindowToken undoToken').split()
SWIFTUI_STARTUP = (
    'closure #1 (Swift.UnsafeMutablePointer<Swift.Optional<Swift.UnsafeMutablePointer<Swift.Int8>>>) '
    '-> Swift.Never in SwiftUI.KitRendererCommon(Swift.AnyObject.Type) -> Swift.Never',
    'SwiftUI.runApp<τ_0_0 where τ_0_0: SwiftUI.App>(τ_0_0) -> Swift.Never', 'static SwiftUI.App.main() -> ()')
_SYS_ALLOWED = {
    'libsystem_kernel.dylib': set('mach_msg2_trap mach_msg_trap mach_msg2_internal mach_msg_overwrite mach_msg'.split()),
    'CoreFoundation': set('__CFRunLoopServiceMachPort __CFRunLoopRun CFRunLoopRunSpecific _CFRunLoopRunSpecificWithOptions'.split()),
    'GraphicsServices': {'GSEventRunModal'}, 'UIKitCore': {'UIApplicationMain', '-[UIApplication _run]'}}

class BackendError(Exception):
    def __init__(self, status, message): self.status = status; super().__init__(message)
def fail(status, message): raise BackendError(status, message)
def _req(cond, msg, status='invalidRequest'):
    if not cond: fail(status, msg)
def monotonic(): return time.clock_gettime(time.CLOCK_MONOTONIC)
def canonical(v): return json.dumps(v, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()
def digest(v): return hashlib.sha256(canonical(v)).hexdigest()
def is_int(v, lo, hi): return type(v) is int and lo <= v <= hi
def is_hex64(v): return type(v) is str and len(v) == 64 and all(c in '0123456789abcdef' for c in v)
def is_str(v, hi, lo=1): return type(v) is str and lo <= len(v.encode()) <= hi and '\0' not in v
def _eq_all(a, b, keys): return all(a.get(k) == b[k] for k in keys)
def is_private(info, *, directory=False, mode_mask=0o077):
    return (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)) and info.st_uid == os.getuid() and (info.st_mode & mode_mask) == 0
def _evict(mapping, cap=MAX_RESULTS):
    while len(mapping) > cap: del mapping[next(iter(mapping))]
def _clean_release_ok(c):
    return c.get('detach') == 'success' and c.get('childrenReaped') is True and c.get('recovery', {}).get('verified') is True and not c.get('closeError')
def load_sibling(name, filename):
    if name not in sys.modules:
        spec = importlib.util.spec_from_file_location(name, HERE / filename)
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); sys.modules[name] = mod
    return sys.modules[name]
def swiftui_product(): return load_sibling('mac_cu_swiftui_product', 'swiftui_product.py')

def identifier(value, nullable=False):
    if value is None and nullable: return
    try:
        if type(value) is not str or str(uuid.UUID(value)) != value.lower(): raise ValueError()
    except (ValueError, TypeError, AttributeError): fail('invalidRequest', 'Expected canonical UUID')

def scalar(prop, value):
    if prop == 'hidden' and type(value) is bool: return value
    if prop == 'alpha' and type(value) in (int, float) and 0 <= value <= 1 and math.isfinite(value): return float(value)
    fail('invalidRequest', 'Invalid property scalar')

def validate_target(target, *, exact_path=False, upper_device=False):
    _req(type(target) is dict and set(target) == {'pid', 'start', 'path', 'deviceID'}, 'Invalid target fields')
    _req(is_int(target['pid'], 1, 2147483647), 'Invalid PID')
    s = target['start']
    _req(type(s) is list and len(s) == 2 and is_int(s[0], 1, 2**64 - 1) and is_int(s[1], 0, 999999), 'Invalid process start')
    p = target['path']
    _req(is_str(p, 4096) and p.startswith('/') and (not exact_path or os.path.realpath(p) == p), 'Invalid executable path')
    identifier(target['deviceID'])
    _req(not upper_device or target['deviceID'] == target['deviceID'].upper(), 'Expected canonical device UUID')

def contract(raw, validate_v1=None):
    common = set('schemaVersion kind target validationOnly ownerID inspectionID targetEpoch operationID sequence'.split())
    extras = {'capture': {'replaceCaptureID'}, 'revert': {'captureID', 'undoToken'}, 'release': {'captureID', 'reason'},
              'edit': set('captureID nodeToken expectedParentToken expectedWindowToken expectedClass property expectedValue value'.split())}
    _req(type(raw) is dict and type(raw.get('kind')) is str and raw['kind'] in extras, 'Invalid edit operation')
    kind = raw['kind']
    _req(set(raw) - ({'inspectionScope'} if kind == 'capture' else set()) == common | extras[kind]
         and type(raw['schemaVersion']) is int and raw['schemaVersion'] == 2, 'Invalid schema 2 fields')
    _req(type(raw['validationOnly']) is bool, 'Invalid validation policy'); validate_target(raw['target'])
    _req(not raw['validationOnly'] or FIXTURE_EDIT_ENABLED, 'Fixture edit disabled', 'unavailable')
    for k in ('ownerID', 'inspectionID', 'operationID'): identifier(raw[k])
    identifier(raw['targetEpoch'], nullable=kind == 'capture')
    _req(is_int(raw['sequence'], 1, MAX_OPERATIONS), 'Sequence exceeds capacity')
    if kind == 'capture':
        identifier(raw['replaceCaptureID'], nullable=True)
        _req((raw['targetEpoch'] is None) == (raw['replaceCaptureID'] is None), 'Refresh requires epoch and replaceCaptureID')
    else: identifier(raw['captureID'])
    if kind == 'edit':
        for k in ('nodeToken', 'expectedWindowToken'): identifier(raw[k])
        identifier(raw['expectedParentToken'], nullable=True)
        _req(is_str(raw['expectedClass'], 512), 'Invalid class identity')
        _req(type(raw['property']) is str and raw['property'] in ('hidden', 'alpha'), 'Unsupported property')
        scalar(raw['property'], raw['expectedValue']); scalar(raw['property'], raw['value'])
    elif kind == 'revert': identifier(raw['undoToken'])
    elif kind == 'release': _req(raw['reason'] in ('close', 'refresh', 'expired', 'cancel', 'targetChanged'), 'Invalid release reason')
    if 'inspectionScope' in raw:
        try: swiftui_product().validate_scope(raw['inspectionScope'], raw['target']['deviceID'])
        except ValueError as e: fail('invalidRequest', str(e))
    norm = {**raw, 'target': {**raw['target'], 'deviceID': raw['target']['deviceID'].upper(), 'path': os.path.realpath(raw['target']['path'])}}
    for k in _UPPER_KEYS:
        if norm.get(k) is not None: norm[k] = norm[k].upper()
    return norm

def release_proof_valid(proof):
    if type(proof) is not dict or set(proof) != _PROOF_FIELDS: return False
    try:
        identifier(proof['entryTransitionID'], nullable=True)
        for k in _PROOF_FIELDS - {'requestDigest', 'sequence', 'entryTransitionID'}:
            identifier(proof[k])
            if proof[k] != proof[k].upper(): return False
        return is_int(proof['sequence'], 1, MAX_OPERATIONS) and is_hex64(proof['requestDigest'])
    except BackendError: return False

def retired_valid(retired):
    return (type(retired) is list and len(retired) <= MAX_RETIRED_EPOCHS and all(release_proof_valid(p) for p in retired)
            and len({p['targetEpoch'] for p in retired}) == len(retired) and len({p['inspectionID'] for p in retired}) == len(retired)
            and len({p['entryTransitionID'] for p in retired if p['entryTransitionID'] is not None})
            == sum(p['entryTransitionID'] is not None for p in retired))

def receipt(request, status, reason, outcome='notEntered'):
    return {'schemaVersion': 2, 'operationID': request['operationID'], 'requestDigest': digest(request),
            'status': status, 'reasonCode': reason, 'phase': 'admission', 'mutationOutcome': outcome,
            'before': None, 'requested': request.get('value'), 'observed': None, 'undoToken': None,
            'setterEntered': False, 'postcondition': 'unavailable', 'needsRefresh': status != 'success', 'cleanup': {}}

def secure_directory(path):
    path = Path(path); path.mkdir(mode=0o700, parents=True, exist_ok=True)
    _req(is_private(path.lstat(), directory=True), 'Invalid ledger directory', 'ownershipFailed')
    return path

def atomic_write(path, value):
    fd, name = tempfile.mkstemp(prefix='.reservation-', dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, 'wb') as s: s.write(canonical(value)); s.flush(); os.fsync(s.fileno())
        os.replace(name, path); parent = os.open(path.parent, os.O_RDONLY)
        try: os.fsync(parent)
        finally: os.close(parent)
    finally:
        if os.path.exists(name): os.unlink(name)

class Ledger:
    def __init__(self, request, root=None, now=time.time):
        self.request, self.now = request, now
        self.root = secure_directory(root or Path.home() / 'Library/Application Support/mac-cu/view-edit-ledger')
        key = digest(request['target']); self.path = self.root / (key + '.json')
        _req(self.path.exists() or len(list(self.root.glob('*.json'))) < 128, 'Ledger target capacity exhausted', 'capacityExceeded')
        self.lock = os.open(self.root / (key + '.lock'), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            _req(is_private(os.fstat(self.lock)), 'Invalid ledger lock', 'ownershipFailed')
            try: fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError: fail('busy', 'Target already has a host operation')
            self.state = self.read()
            if self.state and any(op.get('state') == 'reserved' for op in self.state['operations'].values()): self.state['authority'] = 'quarantined'
        except BaseException: os.close(self.lock); raise

    def read(self):
        try: fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW)
        except FileNotFoundError: return None
        with os.fdopen(fd, 'rb') as stream:
            _req(is_private(os.fstat(stream.fileno())), 'Invalid ledger file', 'ownershipFailed')
            data = stream.read(32 * 1024 * 1024 + 1)
        _req(len(data) <= 32 * 1024 * 1024, 'Ledger exceeds capacity', 'ownershipFailed')
        try:
            s = json.loads(data)
            assert type(s['schema']) is int and s['schema'] == 2 and s['target'] == self.request['target']
            assert type(s['lifecycleVersion']) is int and s['lifecycleVersion'] == 1 and retired_valid(s['retired'])
            for k in ('ownerID', 'inspectionID', 'epoch', 'captureID'): identifier(s[k])
            assert s['authority'] in _AUTHORITIES and is_int(s['highWater'], 0, MAX_OPERATIONS)
            for k, cap in (('operations', MAX_OPERATIONS), ('results', MAX_RESULTS), ('nodes', MAX_NODES), ('undo', MAX_RESULTS)):
                assert type(s[k]) is dict and len(s[k]) <= cap
            for op_id, op in s['operations'].items():
                identifier(op_id)
                assert type(op) is dict and op['state'] in ('reserved', 'finished') and op['kind'] in _KINDS
                assert is_int(op['sequence'], 1, s['highWater']) and type(op['digest']) is str and len(op['digest']) == 64
                if 'wireDigest' in op: assert is_hex64(op['wireDigest'])
            assert not any(p['targetEpoch'] == s['epoch'] or p['inspectionID'] == s['inspectionID'] for p in s['retired'])
            if (proof := s.get('releaseProof')) is not None:
                assert release_proof_valid(proof) and proof['sequence'] == s['highWater'] and _eq_all(proof, s, ('ownerID', 'inspectionID'))
                assert proof['targetEpoch'] == s['epoch'] and proof['entryTransitionID'] == (s.get('transition') or {}).get('transitionID')
                op = s['operations'][proof['operationID']]
                assert {k: v for k, v in op.items() if k != 'wireDigest'} == {'kind': 'release', 'digest': proof['requestDigest'], 'sequence': proof['sequence'], 'state': 'finished'}
            if s['authority'] == 'released':
                assert proof is not None and not s['nodes'] and not s['undo'] and all(v['state'] == 'finished' for v in s['operations'].values())
                rel = s['results'][proof['operationID']]
                assert all(rel[k] == v for k, v in (('status', 'success'), ('registryReleased', True), ('releaseProof', proof),
                    ('remainingOwnedEntries', 0), ('residualState', 'tombstone'), ('mutationOutcome', 'notApplicable'),
                    ('setterEntered', False), ('authorityRevoked', True))) and _clean_release_ok(rel['cleanup'])
            tr = s.get('transition'); assert bool(s['retired']) == (tr is not None)
            if tr is not None:
                assert type(tr) is dict and set(tr) == {'transitionID', 'predecessor', 'retired'}; identifier(tr['transitionID'])
                assert retired_valid(tr['retired']) and release_proof_valid(tr['predecessor']) and s['retired'] == tr['retired'] + [tr['predecessor']]
                assert not any(p['entryTransitionID'] == tr['transitionID'] for p in s['retired'])
        except (ValueError, KeyError, TypeError, AssertionError, BackendError): fail('ownershipFailed', 'Ledger is invalid')
        return s

    def close(self): os.close(self.lock)
    def save(self): atomic_write(self.path, self.state)

    def new_epoch(self, retired, transition=None):
        r, epoch = self.request, str(uuid.uuid4()).upper()
        _req(not any(p['targetEpoch'] == epoch for p in retired), 'Epoch collision', 'ownershipFailed')
        return {'schema': 2, 'lifecycleVersion': 1, 'target': r['target'], 'ownerID': r['ownerID'], 'inspectionID': r['inspectionID'],
                'epoch': epoch, 'highWater': 0, 'captureID': str(uuid.uuid4()).upper(), 'expiresAt': 0, 'authority': 'inactive',
                'nodes': {}, 'operations': {}, 'results': {}, 'undo': {}, 'retired': retired, 'transition': transition}

    def reserve(self):
        r, s = self.request, self.state
        if s is None:
            _req(r['kind'] == 'capture' and r['targetEpoch'] is None and r['sequence'] == 1, 'Initial capture required', 'expired')
            self.state = self.new_epoch([]); return self.reserve_new(self.state)
        _req(not any(p['inspectionID'] == r['inspectionID'] or p['targetEpoch'] == r['targetEpoch'] for p in s['retired']), 'retiredInspectionOrEpoch', 'expired')
        if s['ownerID'] != r['ownerID'] or s['inspectionID'] != r['inspectionID']:
            _req(r['kind'] == 'capture' and r['targetEpoch'] is None and r['sequence'] == 1 and r['inspectionID'] != s['inspectionID'], 'Ownership conflict', 'ownershipConflict')
            _req(s['authority'] == 'released' and s.get('releaseProof'), 'predecessorNotVerifiedReleased; noTargetStateRetirementUnsupported', 'ownershipConflict')
            _req(len(s['retired']) < MAX_RETIRED_EPOCHS, 'Retired epoch capacity exhausted', 'capacityExceeded')
            tr = {'transitionID': str(uuid.uuid4()).upper(), 'predecessor': s['releaseProof'], 'retired': s['retired']}
            _req(not any(p['entryTransitionID'] == tr['transitionID'] for p in s['retired'] + [s['releaseProof']]), 'Transition collision', 'ownershipFailed')
            self.state = self.new_epoch(s['retired'] + [s['releaseProof']], tr); return self.reserve_new(self.state)
        if old := s['operations'].get(r['operationID']):
            _req(old['digest'] == digest(r), 'operationID digest conflict', 'conflict')
            if old['state'] == 'reserved':
                s['authority'] = 'quarantined'; self.save()
                return {**receipt(r, 'outcomeUncertain', 'interruptedReservation', 'uncertain'), 'target': s['target'],
                        'ownerID': s['ownerID'], 'inspectionID': s['inspectionID'], 'targetEpoch': s['epoch'], 'captureID': s['captureID']}
            cached = {**s['results'].get(r['operationID'], receipt(r, 'resultUnavailable', 'resultEvicted', 'uncertain')), 'replayed': True}
            if s['authority'] != 'active' and r['kind'] != 'release': cached.update(needsRefresh=True, undoToken=None); cached.pop('editing', None)
            return cached
        _req(r['sequence'] > s['highWater'], 'Sequence <= high-water', 'resultUnavailable')
        _req(r['targetEpoch'] == s['epoch'], 'Target epoch differs', 'expired')
        if r['kind'] == 'capture': _req(r['replaceCaptureID'] == s['captureID'], 'Replacement capture differs', 'conflict')
        else: _req(r['captureID'] == s['captureID'] or (r['kind'] == 'release' and r['captureID'] == s.get('attemptedCaptureID')), 'Capture differs', 'expired')
        if r['kind'] in ('edit', 'revert'):
            _req(s['authority'] == 'active', 'Inspection revoked/quarantined', 'outcomeUncertain')
            if self.now() >= s['expiresAt'] or monotonic() >= s.get('expiresMonotonic', 0):
                s['authority'] = 'expired'; self.save(); fail('expired', 'Capture expired')
            if r['kind'] == 'edit':
                n = s['nodes'].get(r['nodeToken'])
                _req(n is not None and all(n[k] == r[q] for k, q in (
                    ('parentToken', 'expectedParentToken'), ('windowToken', 'expectedWindowToken'), ('className', 'expectedClass'))), 'Graph mismatch', 'conflict')
            else: _req(r['undoToken'] in s['undo'], 'Undo receipt unavailable', 'undoConflict')
        return self.reserve_new(s)

    def reserve_new(self, s):
        r = self.request
        _req(len(s['operations']) < MAX_OPERATIONS, 'Operation capacity exhausted', 'capacityExceeded')
        s.pop('releaseProof', None)
        if r['kind'] in ('capture', 'release'): s['authority'], s['nodes'], s['undo'] = 'revoked', {}, {}
        s['highWater'] = r['sequence']
        s['operations'][r['operationID']] = {'kind': r['kind'], 'digest': digest(r), 'sequence': r['sequence'], 'state': 'reserved'}
        self.save()

    def wire(self, capture_id):
        r, s = self.request, self.state
        if r['kind'] == 'capture' and r['targetEpoch'] is None: capture_id = s['captureID']
        wire = {**r, 'targetEpoch': s['epoch'], 'requestDigest': digest(r), 'newCaptureID': capture_id,
                'expiresAt': self.now() + TTL, 'replaceAttemptedCaptureID': s.get('attemptedCaptureID')}
        if r['kind'] == 'capture':
            if r['targetEpoch'] is None and s.get('transition'): wire['transition'] = s['transition']
            s['attemptedCaptureID'], s['expiresMonotonic'] = capture_id, monotonic() + TTL; self.save()
        elif r['kind'] == 'revert': wire['undoReceipt'] = s['undo'][r['undoToken']]
        elif r['kind'] == 'release':
            wire['releaseCaptureIDs'] = [v for v in (s['captureID'], s.get('attemptedCaptureID')) if v is not None]
            wire['entryTransitionID'] = (s.get('transition') or {}).get('transitionID')
        return wire

    def revoke(self): self.state['authority'], self.state['undo'] = 'quarantined', {}; self.save()

    def bind_wire(self, wire):
        op = self.state['operations'][self.request['operationID']]
        _req(op['state'] == 'reserved' and 'wireDigest' not in op, 'Wire binding requires a fresh reservation', 'ownershipFailed')
        op['wireDigest'] = digest(wire); self.save()

    def finish(self, result):
        r, s, op = self.request, self.state, self.request['operationID']
        if result.get('status') == 'success' and r['kind'] == 'capture':
            s['captureID'], s['expiresAt'] = result['captureID'], result['editing']['expiresAt']
            s['nodes'] = {n['editToken']: {k: n[k] for k in ('parentToken', 'windowToken', 'className')} for n in result['editableNodes']}
            s['authority'] = 'active'; s.pop('attemptedCaptureID', None)
        elif result.get('needsRefresh') or result.get('status') not in ('success', 'noChange'): s['authority'], s['undo'] = 'quarantined', {}
        if r['kind'] == 'capture' and s['captureID'] is None: s['captureID'] = result.get('captureID')
        if r['kind'] in ('edit', 'revert') and result.get('mutationOutcome') == 'appliedObserved':
            node, prop = result.get('nodeToken'), result.get('property')
            s['undo'] = {k: u for k, u in s['undo'].items() if (u['nodeToken'], u['property']) != (node, prop)}
            if result.get('undoReceipt') and s['authority'] == 'active': s['undo'][result['undoToken']] = result['undoReceipt']; _evict(s['undo'])
        if r['kind'] == 'release':
            s['authority'], s['nodes'], s['undo'] = 'revoked', {}, {}; result['authorityRevoked'] = True
            proof = result.get('releaseProof')
            if (result.get('status') == 'success' and result.get('registryReleased') is True and release_proof_valid(proof)
                    and _clean_release_ok(result.get('cleanup', {})) and not any(v['state'] == 'reserved' for k, v in s['operations'].items() if k != op)):
                s['authority'], s['releaseProof'] = 'released', proof; s.pop('attemptedCaptureID', None)
        s['operations'][op]['state'] = 'finished'
        stored = {k: v for k, v in result.items() if k in _STORED_FIELDS}
        c = result.get('cleanup', {}); rec = c.get('recovery', {})
        stored['cleanup'] = {'detach': str(c.get('detach', 'unknown'))[:512], 'childrenReaped': c.get('childrenReaped', False),
                             'recovery': {'verified': rec.get('verified', False), 'error': str(rec.get('error', ''))[:512]},
                             'closeError': str(c.get('closeError') or '')[:512]}
        _req(len(canonical(stored)) <= 16384, 'Receipt exceeds 16 KiB', 'capacityExceeded')
        if r['kind'] == 'capture' and stored.get('status') == 'success':
            stored.update(status='resultUnavailable', reasonCode='capturePayloadNotCached', needsRefresh=True)
        s['results'][op] = stored; _evict(s['results']); self.save()

def expression(wire, answer):
    return ((HERE / 'edit.expr').read_text().replace('__OPERATION__', (HERE / 'operation.inc').read_text())
            .replace('__WIRE__', base64.b64encode(canonical(wire)).decode()).replace('__ANSWER_PATH__', json.dumps(str(answer))))

def swiftui_idle_entry(frames, executable, runtime):
    if len(frames) != 16 or not runtime or not runtime.endswith('/RuntimeRoot'): return False
    fw = runtime + '/System/Library/'
    expected = ([(n, '/usr/lib/system/libsystem_kernel.dylib') for n in ('mach_msg2_trap', 'mach_msg2_internal', 'mach_msg_overwrite', 'mach_msg')]
                + [(n, fw + 'Frameworks/CoreFoundation.framework/CoreFoundation') for n in ('__CFRunLoopServiceMachPort', '__CFRunLoopRun', '_CFRunLoopRunSpecificWithOptions')]
                + [('GSEventRunModal', fw + 'PrivateFrameworks/GraphicsServices.framework/GraphicsServices'),
                   ('UIApplicationMain', fw + 'PrivateFrameworks/UIKitCore.framework/UIKitCore')]
                + [(n, fw + 'Frameworks/SwiftUI.framework/SwiftUI') for n in SWIFTUI_STARTUP])
    gen = frames[12]; name = gen.get('function', ''); proof = gen.get('symbol', {})
    if (not re.fullmatch(r'static [A-Za-z_][A-Za-z_0-9]{0,127}\.[A-Za-z_][A-Za-z_0-9]{0,127}\.\$main\(\) -> \(\)', name)
            or proof.get('name') != name or proof.get('module') != executable
            or not re.fullmatch(r'\$s[A-Za-z_0-9$]{1,512}[VOC]5\$mainyyFZ', proof.get('mangled', ''))): return False
    vals = [proof.get(k) for k in ('start', 'pc', 'end')]
    if not all(is_int(v, 1, 2**64 - 2) for v in vals) or not vals[0] <= vals[1] < vals[2]: return False
    expected += [(name, executable), ('main', executable), ('start_sim', runtime + '/usr/lib/dyld_sim'), ('start', '/usr/lib/dyld')]
    return [(f.get('function'), f.get('module')) for f in frames] == expected

def safe_entry(frames, executable, runtime=None):
    if not 6 <= len(frames) <= 64: return False
    if swiftui_idle_entry(frames, executable, runtime): return True
    names = [f.get('function', '') for f in frames]
    if names[0] not in ('mach_msg2_trap', 'mach_msg_trap'): return False
    aliases = {'CFRunLoopRunSpecific': ('CFRunLoopRunSpecific', '_CFRunLoopRunSpecificWithOptions')}
    indices = []
    for req in ('__CFRunLoopServiceMachPort', '__CFRunLoopRun', 'CFRunLoopRunSpecific', 'UIApplicationMain', 'main'):
        found = [i for i, n in enumerate(names) if n in aliases.get(req, (req,))]
        if len(found) != 1: return False
        indices.append(found[0])
    if indices != sorted(indices): return False
    app_runner, app_main = indices[-2:]
    startup = [(f.get('function', ''), f.get('module', '')) for f in frames[app_runner + 1:app_main + 1]]
    c_start = [('main', executable)]
    swift_start = [('static HierarchyFixture.FixtureEntry.main() -> ()', executable), ('static HierarchyFixture.FixtureEntry.$main() -> ()', executable), ('main', executable)]
    if startup not in (c_start, swift_start): return False
    loader = [(f.get('function', ''), f.get('module', '')) for f in frames[app_main + 1:]]
    host_loader = [('start', '/usr/lib/dyld')]
    ui_path, ui_suf = frames[app_runner].get('module', ''), '/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore'
    rt = ui_path[:-len(ui_suf)] if ui_path.endswith(ui_suf) else ''
    if not ((rt.endswith('/RuntimeRoot') and loader == [('start_sim', rt + '/usr/lib/dyld_sim'), *host_loader]) or (startup == c_start and loader == host_loader)): return False
    return all((p.startswith(('/usr/lib/', '/System/Library/')) or '/RuntimeRoot/usr/lib/' in p or '/RuntimeRoot/System/Library/' in p)
               and f.get('function', '') in _SYS_ALLOWED.get(Path(p).name, set()) for f in frames[:app_runner + 1] for p in (f.get('module', ''),))

def validate_payload(payload, wire):
    try: return _validate_payload(payload, wire)
    except BackendError as e:
        if e.status == 'invalidRequest': fail('invalidResponse', str(e))
        raise
    except (KeyError, TypeError, ValueError, OverflowError) as e: fail('invalidResponse', 'Malformed target receipt: ' + str(e)[:512])

def _validate_payload(payload, wire):
    req = lambda cond, msg: _req(cond, msg, 'invalidResponse')
    req(type(payload) is dict, 'Receipt not an object')
    for k in ('operationID', 'requestDigest', 'ownerID', 'inspectionID', 'targetEpoch'): req(payload.get(k) == wire[k], 'Identity mismatch: ' + k)
    req(payload.get('status') in _STATUSES and type(payload.get('reasonCode')) is str and len(payload['reasonCode'].encode()) <= 512, 'Invalid status/reason')
    req(type(payload.get('setterEntered')) is bool and type(payload.get('needsRefresh')) is bool, 'Invalid receipt flags')
    req(payload.get('mutationOutcome') in _OUTCOMES, 'Invalid outcome')
    if wire['kind'] == 'release' and payload['status'] == 'success':
        proof = payload.get('releaseProof')
        req(release_proof_valid(proof) and _eq_all(proof, wire, ('ownerID', 'inspectionID', 'targetEpoch', 'operationID', 'requestDigest', 'sequence', 'entryTransitionID'))
            and proof['captureID'] in wire['releaseCaptureIDs'] and payload.get('registryReleased') is True and payload.get('authorityRevoked') is True
            and type(payload.get('remainingOwnedEntries')) is int and payload['remainingOwnedEntries'] == 0
            and payload.get('residualState') == 'tombstone' and not payload['setterEntered'] and payload['mutationOutcome'] == 'notApplicable', 'Invalid release receipt')
    if payload['mutationOutcome'] == 'appliedObserved':
        prop = payload.get('property')
        req(prop in ('hidden', 'alpha') and scalar(prop, payload.get('requested')) == scalar(prop, payload.get('observed')), 'Invalid readback')
        req(payload.get('status') == 'success' and payload['setterEntered'], 'Missing setter evidence')
        bind = wire.get('undoReceipt') if wire['kind'] == 'revert' else wire
        req(isinstance(bind, dict) and payload.get('nodeToken') == bind.get('nodeToken') and prop == bind.get('property')
            and scalar(prop, payload['before']) == scalar(prop, bind['applied' if wire['kind'] == 'revert' else 'expectedValue'])
            and scalar(prop, payload['requested']) == scalar(prop, bind['before' if wire['kind'] == 'revert' else 'value']), 'Applied receipt mismatch')
        if (u := payload.get('undoReceipt')) is not None:
            identifier(payload.get('undoToken'))
            req(wire['kind'] == 'edit' and type(u) is dict and set(u) == _UNDO_FIELDS
                and _eq_all(u, wire, ('nodeToken', 'property', 'expectedParentToken', 'expectedWindowToken', 'expectedClass'))
                and u['revision'] == wire['sequence'] and type(u['revision']) is int
                and scalar(prop, u['before']) == scalar(prop, payload['before']) and scalar(prop, u['applied']) == scalar(prop, payload['observed']), 'Invalid undo receipt')
    if wire['kind'] == 'capture' and payload.get('status') == 'success':
        nodes, ed = payload.get('editableNodes'), payload.get('editing')
        req(type(nodes) is list and 0 < len(nodes) <= MAX_NODES and type(ed) is dict and payload.get('captureID') == wire['newCaptureID']
            and ed.get('registryState') == 'active' and ed.get('expiresAt') == wire['expiresAt']
            and type(payload.get('captureTime')) is str and 1 <= len(payload['captureTime']) <= 64 and _eq_all(ed, wire, ('ownerID', 'inspectionID', 'targetEpoch')), 'Invalid capture')
        by_id = {}
        for n in nodes:
            req(type(n) is dict, 'Invalid node'); identifier(n.get('editToken'))
            req(n['editToken'] not in by_id and n.get('id') == n['editToken'] and is_str(n.get('className'), 512) and is_int(n.get('siblingIndex'), 0, MAX_NODES), 'Invalid node fields')
            by_id[n['editToken']] = n; scalar('hidden', n.get('hidden')); scalar('alpha', n.get('alpha'))
        for n in nodes:
            req(n.get('windowToken') in by_id and (n.get('parentToken') is None or n['parentToken'] in by_id), 'Missing graph token')
            seen, cur = set(), n
            while cur.get('parentToken') is not None:
                tok = cur['parentToken']; req(tok not in seen and len(seen) < 512, 'Cyclic/deep graph'); seen.add(tok); cur = by_id[tok]
            req(cur['editToken'] == n['windowToken'], 'Window ancestry mismatch')
        if 'hierarchy' in payload:
            joins, tex = payload.get('textureJoins'), payload.get('textureCapture')
            req(type(payload['hierarchy']) is dict and type(joins) is dict and len(joins) == len(nodes)
                and type(tex) is dict and tex.get('sameOperationIdentity') is True, 'Invalid texture')
            joined = set()
            for addr, b in joins.items():
                req(type(addr) is str and addr.startswith('0x') and len(addr) <= 32 and type(b) is dict and set(b) == {'nodeToken', 'className', 'parentAddress'}
                    and b['nodeToken'] in by_id and b['nodeToken'] not in joined, 'Invalid texture join')
                joined.add(b['nodeToken']); node = by_id[b['nodeToken']]
                par = joins.get(b['parentAddress']) if b['parentAddress'] is not None else None
                req(b['className'] == node['className'] and (par.get('nodeToken') if isinstance(par, dict) else None) == node['parentToken'], 'Texture join mismatch')
    return payload
