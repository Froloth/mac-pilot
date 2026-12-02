"""Bounded UIKit/SwiftUI view capture supervisor and LLDB transport base."""
import argparse
import base64
import ctypes
import importlib.util
import json
import os
import plistlib
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

MAX_BYTES = 16 * 1024 * 1024
WORK_SECONDS = 45
CLEANUP_SECONDS = 100
WORKER_GRACE = 70
FIXTURE_BUNDLE = 'local.mac-pilot.hierarchy-fixture'
GENERAL_APP_CAPTURE_QUALIFIED = False
HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location('mac_cu_edit_backend', HERE / 'edit_backend.py')
edit_backend = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edit_backend)
CaptureError = edit_backend.BackendError
fail = edit_backend.fail
monotonic = edit_backend.monotonic
_req = edit_backend._req


def read_json(path):
    with open(path, 'rb') as stream:
        data = stream.read(MAX_BYTES + 1)
    _req(len(data) <= MAX_BYTES, 'Capture exceeds the 16 MiB resource limit', 'invalidResponse')
    return json.loads(data)


def write_json(path, value):
    tmp = Path(str(path) + '.new')
    with open(tmp, 'x', encoding='utf-8') as stream:
        os.chmod(tmp, 0o600)
        json.dump(value, stream, allow_nan=False)
    tmp.replace(path)


def request_contract(raw):
    if type(raw) is dict and type(raw.get('schemaVersion')) is int and raw['schemaVersion'] == 2:
        return edit_backend.contract(raw, request_contract)
    required = {'schemaVersion', 'target', 'query', 'validationOnly'}
    _req(isinstance(raw, dict) and required <= set(raw) and not (set(raw) - required - {'validationTextureProbe'}),
         'Invalid capture request fields')
    _req(type(raw['schemaVersion']) is int and raw['schemaVersion'] == 1, 'Unsupported request version')
    edit_backend.validate_target(raw['target'])
    _req(isinstance(raw['query'], str) and len(raw['query'].encode()) <= 1024 and '\0' not in raw['query'],
         'Query must be at most 1024 UTF-8 bytes')
    _req(type(raw['validationOnly']) is bool, 'Invalid validation policy')
    if 'validationTextureProbe' in raw:
        _req(type(raw['validationTextureProbe']) is bool and raw['validationOnly'],
             'Texture probe requires a boolean and fixture validation')
    return raw


class BSDInfo(ctypes.Structure):
    _fields_ = (
        [(n, ctypes.c_uint32) for n in 'flags status xstatus pid ppid uid gid ruid rgid svuid svgid reserved'.split()]
        + [('comm', ctypes.c_char * 16), ('name', ctypes.c_char * 32)]
        + [(n, ctypes.c_uint32) for n in 'nfiles pgid pjobc tdev tpgid'.split()]
        + [('nice', ctypes.c_int32), ('sec', ctypes.c_uint64), ('usec', ctypes.c_uint64)]
    )


class ProcessProbe:
    def __init__(self):
        c = self.libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        c.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        c.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        c.sysctl.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_void_p,
                             ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t]

    def status(self, pid):
        info = BSDInfo()
        ok = self.libc.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info)) == ctypes.sizeof(info)
        _req(ok and info.pid == pid, 'Cannot read process state/start identity', 'identityUnknown')
        return {'pid': pid, 'start': [int(info.sec), int(info.usec)], 'state': int(info.status),
                'traced': bool(info.flags & 2), 'parent': int(info.ppid)}

    def environ_values(self, pid, prefix):
        data = ctypes.create_string_buffer(1024 * 1024)
        size = ctypes.c_size_t(len(data))
        _req(not self.libc.sysctl((ctypes.c_int * 3)(1, 49, pid), 3, data, ctypes.byref(size), None, 0),
             'Cannot read Simulator process environment', 'identityUnknown')
        buf = data.raw[:size.value]
        argc = int.from_bytes(buf[:4], sys.byteorder, signed=True)
        pos = buf.find(b'\0', 4) + 1
        _req(0 < argc < 65536 and pos > 4, 'Invalid process argument identity', 'identityUnknown')
        while pos < len(buf) and buf[pos] == 0:
            pos += 1
        for _ in range(argc):
            pos = buf.find(b'\0', pos) + 1
            _req(pos > 0, 'Incomplete process arguments', 'identityUnknown')
        return [v.split(b'=', 1)[1] for v in buf[pos:].split(b'\0') if v.startswith(prefix)]

    def identity(self, pid, device=False):
        before = self.status(pid)
        path = ctypes.create_string_buffer(4096)
        _req(self.libc.proc_pidpath(pid, path, len(path)) > 0, 'Cannot read executable identity', 'identityUnknown')
        res = {**before, 'path': os.path.realpath(os.fsdecode(path.value))}
        if device:
            vals = self.environ_values(pid, b'SIMULATOR_UDID=')
            _req(len(vals) == 1, 'Simulator UDID is unknown or ambiguous', 'identityUnknown')
            res['deviceID'] = vals[0].decode('ascii').upper()
        latest = self.status(pid)
        _req(latest['start'] == before['start'], 'Process lifetime changed while reading identity', 'identityChanged')
        return {**res, **latest}


def same_target(actual, expected):
    return all(actual.get(k) == expected[k] for k in ('pid', 'start', 'path', 'deviceID'))


def verify_target(probe, target, running=True):
    actual = probe.identity(target['pid'], device=True)
    expected = {**target, 'path': os.path.realpath(target['path']), 'deviceID': target['deviceID'].upper()}
    _req(same_target(actual, expected), 'Target identity changed', 'identityChanged')
    _req(not running or (actual['state'] in (2, 3) and not actual['traced']),
         'Target must be running and untraced', 'targetUnavailable')
    return actual


def admit_debuggable_app(target, run=subprocess.run):
    executable = Path(os.path.realpath(target['path']))
    app = executable.parent
    try:
        info = plistlib.loads((app / 'Info.plist').read_bytes())
        if (app.suffix != '.app' or info.get('CFBundleExecutable') != executable.name
                or not isinstance(info.get('CFBundleIdentifier'), str) or not info['CFBundleIdentifier']):
            fail('unsupported', 'Target is not a recognized app executable')
        res = run(['/usr/bin/codesign', '-d', '--entitlements', '-', str(executable)],
                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3, check=False)
        if res.returncode != 0 or len(res.stdout) > 65536:
            fail('unsupported', 'Signed debug entitlement could not be established')
        ent = plistlib.loads(res.stdout)
        if not isinstance(ent, dict) or ent.get('get-task-allow') is not True:
            fail('unsupported', 'Target does not declare get-task-allow')
    except (OSError, ValueError, TypeError, subprocess.TimeoutExpired, plistlib.InvalidFileException):
        fail('unsupported', 'App identity or signed debug entitlement could not be established')
    return {'bundleID': info['CFBundleIdentifier'], 'executable': str(executable)}


def validation_policy(request):
    if not request['validationOnly']:
        if request.get('schemaVersion') != 2:
            fail('unavailable', 'General-app capture requires schema 2 resident backend')
        sys.path.insert(0, str(HERE))
        import resident_support
        try:
            resident_support.admit(request)
        except Exception as error:
            fail('unsupported', str(error))
        return
    exe = Path(request['target']['path'])
    try:
        info = plistlib.loads((exe.parent / 'Info.plist').read_bytes())
    except (OSError, ValueError):
        fail('unsupported', 'Only the isolated UIKit hierarchy fixture is admitted')
    _req(info.get('CFBundleIdentifier') == FIXTURE_BUNDLE and exe.name == 'HierarchyFixture'
         and info.get('CFBundleExecutable') == exe.name and exe.parent.suffix == '.app',
         'Only the isolated UIKit hierarchy fixture is admitted', 'unsupported')


def validate_simulator_sdk(sdk):
    try:
        meta = (json.loads((sdk / 'SDKSettings.json').read_text()) if (sdk / 'SDKSettings.json').is_file()
                else plistlib.loads((sdk / 'SDKSettings.plist').read_bytes()))
        if (not meta.get('CanonicalName', '').startswith('iphonesimulator')
                or meta.get('DefaultProperties', {}).get('PLATFORM_NAME') != 'iphonesimulator'
                or not all((sdk / f'System/Library/Frameworks/{n}.framework/Modules/module.modulemap').is_file()
                           for n in ('Foundation', 'UIKit'))):
            raise ValueError('invalid iOS Simulator SDK')
    except (OSError, ValueError) as error:
        fail('unsupported', 'Simulator SDK unavailable: ' + str(error))
    return meta['CanonicalName']


def tools_for_xcode():
    dev = Path(subprocess.check_output(['/usr/bin/xcode-select', '-p'], text=True, timeout=3).strip())
    fw = dev.parent / 'SharedFrameworks/LLDB.framework/Resources'
    server, python = (fw / 'debugserver').resolve(), fw / 'Python'
    _req(server.is_file() and (python / 'lldb/__init__.py').is_file(), 'Missing bundled debugserver/LLDB', 'unsupported')
    sdk = Path(subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'],
                                       env={**os.environ, 'DEVELOPER_DIR': str(dev)}, text=True, timeout=3).strip()).resolve()
    validate_simulator_sdk(sdk)
    return server, python, sdk


def compiler_context(debugger, target, sdk):
    vals = lambda k: (v := debugger.GetInternalVariableValue(k, debugger.GetInstanceName())) and [
        v.GetStringAtIndex(i) for i in range(v.GetSize())]
    exe = str(target.GetExecutable())
    return {'sdkPath': str(sdk), 'sdkSetting': vals('target.sdk-path'),
            'moduleSearchPaths': vals('target.clang-module-search-paths'),
            'triple': target.GetTriple(), 'platform': target.GetPlatform().GetName(),
            'executable': os.path.realpath(exe) if exe else None}


def configure_target(debugger, lldb, executable, sdk, control):
    sdk = Path(sdk).resolve()
    validate_simulator_sdk(sdk)
    control()
    err = lldb.SBError()
    target = debugger.CreateTarget(executable, None, 'ios-simulator', False, err)
    _req(not err.Fail() and target.IsValid() and not target.GetProcess().IsValid(),
         'Cannot create Simulator target: ' + str(err), 'unsupported')
    _req('-ios' in target.GetTriple() and target.GetTriple().endswith('-simulator'),
         'Not an iOS Simulator target', 'unsupported')
    return target, import_target_modules(debugger, lldb, target, sdk, control)


def import_target_modules(debugger, lldb, target, sdk, control):
    _req(target.GetPlatform().GetName() == 'ios-simulator' and target.GetTriple().endswith('-simulator'),
         'Lost Simulator platform', 'unsupported')
    debugger.SetSelectedTarget(target)
    target.GetPlatform().SetSDKRoot(str(sdk))
    err = debugger.SetInternalVariable('target.sdk-path', str(sdk), debugger.GetInstanceName())
    _req(not err.Fail(), 'Cannot set Simulator SDK: ' + str(err), 'unsupported')
    for mod in ('Foundation', 'UIKit', 'Darwin'):
        control()
        res = lldb.SBCommandReturnObject()
        debugger.GetCommandInterpreter().HandleCommand('expression -j false -l objc++ -- @import ' + mod, res)
        _req(res.Succeeded(), f'Target module import failed: {mod}: {res.GetError() or ""}', 'expressionError')
    return {**compiler_context(debugger, target, sdk), 'sdkName': validate_simulator_sdk(Path(sdk)),
            'modules': ['Foundation', 'UIKit', 'Darwin']}


def stop_child(child):
    if child is None:
        return None
    if child.poll() is None:
        child.terminate()
        try:
            return child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
    return child.wait(timeout=5)


def recovered(probe, target, seconds=5):
    deadline, last = time.monotonic() + seconds, None
    while True:
        try:
            return {'verified': True, 'target': verify_target(probe, target)}
        except Exception as error:
            last = str(error)
        if time.monotonic() >= deadline:
            return {'verified': False, 'error': last}
        time.sleep(.05)


def hierarchy_request(texture_probe=False):
    props = ('frame bounds center transform clipsToBounds hidden alpha accessibilityIdentifier accessibilityLabel text '
             'firstItem firstAttribute relation secondItem secondAttribute multiplier constant priority active identifier').split()
    if texture_probe:
        props.append('snapshotImage')
    return {'DBGHierarchyRequestIdentifier': str(uuid.uuid4()), 'DBGHierarchyRequestInitiatorVersionKey': 4,
            'DBGHierarchyRequestPriority': 0, 'DBGHierarchyRequestTransportCompression': False,
            'DBGHierarchyObjectDiscovery': 1,
            'DBGHierarchyRequestActions': [{'actionClass': 'DebugHierarchyPropertyAction', 'visibility': 1,
                                            'propertyNamesAreExclusive': False, 'propertyNames': props}]}


def collection_expression(answer, texture_probe=False, request_path=None):
    wire = json.dumps(hierarchy_request(texture_probe)).encode()
    if texture_probe and request_path is not None:
        with open(request_path, 'xb') as stream:
            os.chmod(request_path, 0o600)
            stream.write(wire)
    encoded = base64.b64encode(wire).decode('ascii')
    source = (HERE / 'collect.expr').read_text()
    if texture_probe:
        marker = '    NSDictionary *hierarchy = raw ?'
        assert source.count(marker) == 1
        raw_path = json.dumps(str(answer.parent / 'hierarchy-response.json'))
        source = source.replace(
            marker,
            '    if (raw && [raw length] <= 16777216) [raw writeToFile:@' + raw_path + ' atomically:YES];\n' + marker,
        )
    return (source.replace('__REQUEST_BASE64__', encoded)
            .replace('__TEXTURE_PREFLIGHT__', 'YES' if texture_probe else 'NO')
            .replace('__ANSWER_PATH__', json.dumps(str(answer))))


def _supervise(request, folder, probe, cancelled, popen=subprocess.Popen, discover=tools_for_xcode, edit_wire=None, revoke=lambda: None):
    if edit_wire is not None:
        sys.path.insert(0, str(HERE))
        import resident_transport
        return resident_transport.supervise(request, edit_wire, folder, probe, cancelled, revoke)
    return _supervise_debugger(request, folder, probe, cancelled, popen, discover)


def _supervise_debugger(request, folder, probe, cancelled, popen=subprocess.Popen, discover=tools_for_xcode, edit_wire=None, revoke=lambda: None):
    request = request_contract(request)
    validation_policy(request)
    result = {'schemaVersion': 1, 'captureID': str(uuid.uuid4()), 'status': 'failed',
              'verified': False, 'overlayEnabled': False, 'target': request['target'],
              'captureTime': None, 'hierarchy': None, 'geometry': None, 'cleanup': {},
              'limitations': ['Preflight and attach are not atomic; another debugger can race this session.',
                              'Debugger evaluation runs target code; detach cannot roll back its side effects.',
                              'UIKit and coordinate collection have not been live-validated.']}
    if edit_wire is not None:
        result.update(edit_backend.receipt(request, 'failed', 'notDispatched'))
        result['captureID'] = edit_wire['newCaptureID'] if request['kind'] == 'capture' else request['captureID']
        result['evidenceDirectory'] = str(folder)
    server = worker = left = right = None
    start = monotonic()
    deadline = start + WORK_SECONDS
    cancel_file = folder / 'cancel'
    try:
        verify_target(probe, request['target'])
        if cancelled() or cancel_file.exists():
            fail('cancelled', 'Capture cancelled before starting children')
        server_path, python_path, sdk_path = discover()
        left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('DYLD_', 'PYTHON', 'MAC_CU_'))}
        server = popen([str(server_path), '--fd', str(right.fileno())], pass_fds=(right.fileno(),),
                       env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        right.close()
        info = probe.identity(server.pid)
        if server.poll() is not None or info['parent'] != os.getpid() or info['path'] != str(server_path):
            fail('ownershipFailed', 'Exact direct debugserver child identity could not be established')
        config = {'request': request, 'server': info, 'supervisor': os.getpid(),
                  'pythonPath': str(python_path), 'sdkPath': str(sdk_path), 'deadline': deadline,
                  'captureID': result['captureID'], 'clock': 'CLOCK_MONOTONIC',
                  'sentMonotonic': monotonic(), 'evidenceDirectory': str(folder)}
        if edit_wire is not None:
            config['editWire'] = edit_wire
        result['clockTransmission'] = {'clock': config['clock'], 'deadlineMonotonic': deadline,
                                       'sentMonotonic': config['sentMonotonic'],
                                       'remainingAtSendSeconds': deadline - config['sentMonotonic']}
        write_json(folder / 'worker.json', config)
        worker = popen([sys.executable, '-I', str(HERE / 'capture.py'), '--worker', str(folder), str(left.fileno())],
                       pass_fds=(left.fileno(),), env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        left.close()
        reason = None
        while worker.poll() is None:
            if cancelled() or cancel_file.exists() or monotonic() >= deadline:
                reason = 'cancelled' if cancelled() or cancel_file.exists() else 'timeout'
                cancel_file.touch(mode=0o600, exist_ok=True)
                try:
                    worker.wait(timeout=WORKER_GRACE)
                except subprocess.TimeoutExpired:
                    result['cleanup']['workerDeadlineExceeded'] = True
                break
            time.sleep(.025)
        if (folder / 'engine.json').is_file():
            worker_result = read_json(folder / 'engine.json')
            worker_cleanup = worker_result.pop('cleanup', {})
            result.update(worker_result)
            result['cleanup'].update(worker_cleanup)
        else:
            result.update(status='failed', message='Capture worker ended without a result')
        if reason:
            result['interruptionReason'] = reason
            if result['status'] != 'cleanupFailed':
                result.update(status=reason, message='Capture ' + reason)
    except CaptureError as error:
        result.update(status=error.status, message=str(error))
    except Exception as error:
        result.update(status='failed', message=str(error))
    finally:
        for sock in (left, right):
            if sock is not None:
                sock.close()
        for label, child in (('worker', worker), ('debugserver', server)):
            try:
                result['cleanup'][label + 'Exit'] = stop_child(child)
            except Exception as error:
                result['cleanup'][label + 'Error'] = str(error)
        result['cleanup']['recovery'] = recovered(probe, request['target'])
        result['elapsedSeconds'] = monotonic() - start
        result['cleanup']['childrenReaped'] = all(c is None or c.returncode is not None for c in (worker, server))
        if (not result['cleanup']['recovery']['verified'] or not result['cleanup']['childrenReaped']
                or result['cleanup'].get('workerDeadlineExceeded')
                or (worker is not None and not (folder / 'engine.json').is_file())):
            result.update(status='cleanupFailed', message='Same-target recovery or owned child reaping is unverified')
        if result['status'] in ('success', 'noChange') and result.get('detach') != 'success':
            result.update(status='cleanupFailed', message='Successful debugger detach was not established')
        if result['status'] != 'success':
            result['hierarchy'] = result['geometry'] = None
        if edit_wire is not None:
            if worker is not None and not (folder / 'engine.json').is_file():
                result.update(mutationOutcome='uncertain', needsRefresh=True, reasonCode='workerResultLost')
            if result['status'] not in ('success', 'noChange'):
                result['needsRefresh'] = True
                result.pop('editing', None)
                result.pop('editableNodes', None)
            result['cleanup'].update(detach=result.get('detach', 'not attempted'))
    return result


def supervise(request, folder, probe, cancelled, popen=subprocess.Popen, discover=tools_for_xcode, ledger_root=None):
    if type(request) is not dict or (request.get('schemaVersion') != 2 and 'kind' not in request):
        return _supervise(request, folder, probe, cancelled, popen, discover)
    ledger = value = None
    dispatched = False
    try:
        request = request_contract(request)
        validation_policy(request)
        ledger = edit_backend.Ledger(request, ledger_root)
        cached = ledger.reserve()
        if cached is not None:
            return cached
        wire = ledger.wire(str(uuid.uuid4()).upper())
        if request['kind'] == 'capture':
            wire['textureRequestBase64'] = base64.b64encode(json.dumps(hierarchy_request(True)).encode()).decode('ascii')
        ledger.bind_wire(wire)
        dispatched = True
        value = _supervise(request, folder, probe, cancelled, popen, discover, wire, ledger.revoke)
        value.update(ownerID=request['ownerID'], inspectionID=request['inspectionID'], targetEpoch=wire['targetEpoch'])
        if request['kind'] == 'capture' and value.get('status') == 'success' and 'inspectionScope' in request:
            try:
                value['swiftUI'] = edit_backend.swiftui_product().normalize(value, request['inspectionScope'])
                value.pop('swiftUIRaw', None)
            except (ValueError, TypeError, KeyError) as error:
                value.update(status='invalidResponse', message=str(error), needsRefresh=True)
        ledger.finish(value)
        return value
    except Exception as error:
        if value is not None:
            value.update(status='cleanupFailed', needsRefresh=True, ledgerError=str(error))
            value.pop('editing', None)
            value.pop('editableNodes', None)
            return value
        is_cap = isinstance(error, CaptureError)
        st = error.status if is_cap else 'ownershipFailed'
        return {'schemaVersion': 2, 'status': 'cleanupFailed' if dispatched else st,
                'reasonCode': ('transportEscapedWithoutReceipt' if is_cap and dispatched else str(error) if is_cap else 'durableReservationFailed'),
                'mutationOutcome': 'uncertain' if dispatched or (is_cap and st in ('outcomeUncertain', 'resultUnavailable')) else 'notEntered',
                'setterEntered': False, 'needsRefresh': True, 'before': None, 'requested': None, 'observed': None,
                'undoToken': None, 'cleanup': {}, 'neverDispatched': not dispatched,
                **({} if is_cap else {'message': str(error)}),
                **({'operationID': request.get('operationID')} if isinstance(request, dict) else {})}
    finally:
        if ledger is not None:
            ledger.close()


class LLDBEngine:
    def __init__(self, config, fd, probe, control):
        sys.path.insert(0, config['pythonPath'])
        import lldb
        self.lldb = lldb
        self.config = config
        self.fd = fd
        self.probe = probe
        self.control = control
        self.debugger = lldb.SBDebugger.Create()
        self.debugger.SetAsync(False)
        self.process = self.frame = self.interrupt_thread = None
        self.attach_requested = False

    def check_server(self):
        exp = self.config['server']
        cur = self.probe.identity(exp['pid'])
        _req(all(cur[k] == exp[k] for k in ('pid', 'start', 'path', 'parent'))
             and cur['parent'] == self.config['supervisor'] == os.getppid(),
             'Debugserver identity changed', 'ownershipFailed')

    def wait_state(self, wanted):
        l = self.lldb
        until = min(self.config['deadline'], monotonic() + 12)
        term = (l.eStateExited, l.eStateDetached, l.eStateCrashed, l.eStateUnloaded)
        while monotonic() < until:
            self.control()
            st = self.process.GetState()
            if st == wanted:
                return
            _req(st not in term, 'Debugger ended: ' + str(st), 'failed')
            ev = l.SBEvent()
            if self.listener.WaitForEvent(1, ev) and l.SBProcess.EventIsProcessEvent(ev):
                st = l.SBProcess.GetStateFromEvent(ev)
                if st == wanted:
                    return
                _req(st not in term, 'Debugger event ended: ' + str(st), 'failed')
        fail('timeout', 'Debugger state timed out')

    def connect(self):
        self.check_server()
        sock = socket.socket(fileno=self.fd)
        _req(sock.family == socket.AF_UNIX and sock.type & socket.SOCK_STREAM == socket.SOCK_STREAM,
             'Expected AF_UNIX stream', 'ownershipFailed')
        sock.detach()
        self.listener = self.lldb.SBListener('mac-cu UIKit capture')
        self.target, self.compiler_context = configure_target(
            self.debugger, self.lldb, self.config['request']['target']['path'], self.config['sdkPath'], self.control)
        err = self.lldb.SBError()
        self.process = self.target.ConnectRemote(self.listener, 'fd://' + str(self.fd), 'gdb-remote', err)
        _req(not err.Fail() and self.process.IsValid(), 'Debugserver connect failed: ' + str(err), 'failed')
        self.wait_state(self.lldb.eStateConnected)

    def attach(self, target):
        self.check_server()
        err = self.lldb.SBError()
        self.attach_requested = True
        _req(self.process.RemoteAttachToProcessWithID(target['pid'], err) and not err.Fail(),
             'Remote attach failed: ' + str(err), 'failed')
        self.wait_state(self.lldb.eStateStopped)
        _req(self.process.GetProcessID() == target['pid'], 'PID mismatch after attach', 'identityChanged')
        cur = verify_target(self.probe, target, running=False)
        _req(cur['state'] == 4 and cur['traced'], 'Expected stopped traced target', 'targetUnavailable')

    def select_main(self):
        candidates = [self.process.GetThreadAtIndex(i) for i in range(self.process.GetNumThreads())
                      if self.process.GetThreadAtIndex(i).GetQueueName() == 'com.apple.main-thread']
        _req(len(candidates) == 1, 'Cannot uniquely identify the main dispatch queue thread', 'unsupported')
        thread = candidates[0]
        self.process.SetSelectedThread(thread)
        self.frame = thread.GetFrameAtIndex(0)
        _req(self.frame.IsValid(), 'Selected main thread has no valid frame', 'unsupported')
        frames = []
        for idx in range(min(thread.GetNumFrames(), 65)):
            frame = thread.GetFrameAtIndex(idx)
            mod = frame.GetModule().GetFileSpec()
            path = os.path.join(mod.GetDirectory() or '', mod.GetFilename() or '')
            frames.append({'index': idx, 'function': (frame.GetFunctionName() or '')[:1024], 'module': path[:4096]})
        self.entry_metadata = {
            'id': int(thread.GetThreadID()), 'queue': thread.GetQueueName(), 'frames': frames,
            'candidateIdle': edit_backend.safe_entry(frames, self.config['request']['target']['path']),
            'qualifiedForGeneralApps': False,
        }
        write_json(Path(self.config['evidenceDirectory']) / 'main-thread-entry.json', self.entry_metadata)
        if self.config['request']['schemaVersion'] == 2 and not self.entry_metadata['candidateIdle']:
            fail('unsafeEntry', 'Main thread does not match the conservative fixture idle-stack candidate')
        self.compiler_context = import_target_modules(
            self.debugger, self.lldb, self.process.GetTarget(), self.config['sdkPath'], self.control)
        if self.evaluate('(BOOL)[NSThread isMainThread]').GetValueAsUnsigned() != 1:
            fail('unsupported', 'Selected thread did not confirm NSThread.isMainThread')
        if self.config['request']['schemaVersion'] == 2:
            features = self.evaluate('(unsigned long)(__has_feature(objc_arc)\n'
                                     '#ifdef OBJC_ZEROCOST_EXCEPTIONS\n | 2\n#endif\n)').GetValueAsUnsigned()
            if features & 1:
                fail('unsupported', 'Editable expression requires MRC ownership')
            self.compiler_context.update(
                editExpressionOwnership='MRC',
                editExceptionHandling='targetCatchAndLLDBTrap' if features & 2 else 'lldbTrapAndHostUncertainty',
            )
        return {**self.entry_metadata, 'isMainThread': True}

    def evaluate(self, source):
        self.control()
        opts = self.lldb.SBExpressionOptions()
        opts.SetLanguage(self.lldb.eLanguageTypeObjC_plus_plus)
        if self.config['request']['schemaVersion'] == 2:
            opts.SetAutoApplyFixIts(False)
        for k, v in (('TryAllThreads', False), ('OneThreadTimeoutInMicroSeconds', 500000), ('UnwindOnError', True),
                     ('TrapExceptions', True), ('IgnoreBreakpoints', True),
                     ('TimeoutInMicroSeconds', max(1, int(min(8, self.config['deadline'] - monotonic()) * 1000000)))):
            getattr(opts, 'Set' + k)(v)
        active = threading.Event()
        active.set()

        def interrupt():
            while active.is_set():
                time.sleep(.02)
                try:
                    self.control()
                except CaptureError:
                    if active.is_set():
                        try:
                            self.check_server()
                            verify_target(self.probe, self.config['request']['target'], running=False)
                            self.process.SendAsyncInterrupt()
                        except Exception:
                            pass
                    return

        watcher = threading.Thread(target=interrupt, daemon=True)
        self.interrupt_thread = watcher
        watcher.start()
        try:
            value = self.frame.EvaluateExpression(source, opts)
        finally:
            active.clear()
            watcher.join(timeout=2)
        _req(not watcher.is_alive(), 'Expression interrupt control did not finish', 'failed')
        self.control()
        err = value.GetError()
        if err.Fail():
            status = ('timeout' if err.GetType() == self.lldb.eErrorTypeExpression
                      and err.GetError() == self.lldb.eExpressionTimedOut else 'expressionError')
            fail(status, str(err))
        return value

    def collect(self, answer):
        if self.evaluate('(void *)dlopen("/usr/lib/libViewDebuggerSupport.dylib", 2)').GetValueAsUnsigned() == 0:
            fail('unsupported', 'Runtime ViewDebuggerSupport could not be loaded')
        texture_probe = self.config['request'].get('validationTextureProbe', False)
        expr = collection_expression(answer, texture_probe, answer.parent / 'hierarchy-request.json')
        if self.evaluate(expr).GetValueAsUnsigned() != 1:
            fail('unsupported', 'Runtime DBGTargetHub did not produce a hierarchy response')
        payload = read_json(answer)
        if (not isinstance(payload, dict) or not isinstance(payload.get('hierarchy'), dict)
                or not isinstance(payload['hierarchy'].get('topLevelGroups'), dict)
                or not isinstance(payload.get('geometry'), dict) or not isinstance(payload.get('captureTime'), str)):
            fail('invalidResponse', 'Malformed runtime capture envelope')
        if texture_probe and read_json(answer.parent / 'hierarchy-response.json') != payload['hierarchy']:
            fail('invalidResponse', 'Raw hierarchy response differs from capture envelope')
        return payload

    def edit_operation(self, answer):
        fail('unsupported', 'Schema 2 requires the compiled resident transport')

    def detach(self):
        if self.interrupt_thread and self.interrupt_thread.is_alive():
            return 'not attempted: expression interrupt control is still active'
        if not self.attach_requested or self.process is None or not self.process.IsValid():
            return 'not attached'
        st = self.process.GetState()
        if st in (self.lldb.eStateExited, self.lldb.eStateDetached):
            return 'target exited' if st == self.lldb.eStateExited else 'already detached'
        err = self.process.Detach(False)
        return 'success' if err.Success() else str(err)

    def close(self):
        _req(not (self.interrupt_thread and self.interrupt_thread.is_alive()),
             'Cannot destroy debugger concurrently with interrupt control', 'cleanupFailed')
        self.lldb.SBDebugger.Destroy(self.debugger)
        os.close(self.fd)


def run_engine(config, folder, engine_factory, probe):
    request = request_contract(config['request'])
    received = monotonic()
    result = {'status': 'failed', 'detach': 'not attempted', 'hierarchy': None, 'geometry': None,
              'connected': False, 'attachRequested': False,
              'deadlineReceipt': {'clock': 'CLOCK_MONOTONIC', 'deadlineMonotonic': config['deadline'],
                                  'receivedMonotonic': received,
                                  'remainingAtReceiptSeconds': config['deadline'] - received}}
    engine = None
    attach_requested = dispatch_started = payload_received = False
    editable = request['schemaVersion'] == 2
    config['evidenceDirectory'] = str(folder)
    if editable:
        result.update(edit_backend.receipt(request, 'failed', 'notDispatched'))

    def control():
        if (folder / 'cancel').exists():
            fail('cancelled', 'Capture cancelled')
        if monotonic() >= config['deadline']:
            fail('timeout', 'Capture deadline exceeded')

    try:
        validation_policy(request)
        if editable and (not isinstance(config.get('editWire'), dict)
                         or config['editWire'].get('requestDigest') != edit_backend.digest(request)):
            fail('ownershipFailed', 'Missing supervisor-owned edit reservation')
        control()
        result['targetBefore' if editable else 'before'] = verify_target(probe, request['target'])
        engine = engine_factory(control)
        engine.connect()
        result['connected'] = True
        result['compilerContextBeforeAttach'] = getattr(engine, 'compiler_context', None)
        control()
        result['beforeAttach'] = verify_target(probe, request['target'])
        attach_requested = result['attachRequested'] = True
        engine.attach(request['target'])
        result['afterAttach'] = verify_target(probe, request['target'], running=False)
        if isinstance(engine, LLDBEngine):
            result['compilerContextAfterAttach'] = compiler_context(engine.debugger, engine.process.GetTarget(), config['sdkPath'])
        result['mainThread'] = engine.select_main()
        result['compilerContext'] = getattr(engine, 'compiler_context', None)
        control()
        if editable:
            dispatch_started = True
            write_json(folder / 'dispatch-started.json', {'operationID': config['editWire']['operationID'],
                                                          'requestDigest': config['editWire']['requestDigest'],
                                                          'phase': 'dispatching'})
            payload = engine.edit_operation(folder / 'answer.json')
            edit_backend.validate_payload(payload, config['editWire'])
            result.update(payload)
            payload_received = True
        else:
            result.update(engine.collect(folder / 'answer.json'), status='success')
        control()
    except CaptureError as error:
        result.update(status=error.status, message=str(error))
    except Exception as error:
        result.update(status='failed', message=str(error))
    finally:
        if editable and dispatch_started and not payload_received:
            result.update(mutationOutcome='uncertain', needsRefresh=True, phase='dispatchResultLost', reasonCode='resultLost')
        if engine and hasattr(engine, 'entry_metadata'):
            result['mainThreadEntry'] = engine.entry_metadata
        if engine:
            try:
                result['detach'] = engine.detach()
            except Exception as error:
                result['detach'] = str(error)
            try:
                engine.close()
            except Exception as error:
                result['closeError'] = str(error)
        result['recovery'] = recovered(probe, request['target'])
        if engine and ((attach_requested and (result['detach'] != 'success' or not result['recovery']['verified']))
                       or 'closeError' in result):
            result.update(status='cleanupFailed', message='Debugger detach/recovery did not complete cleanly')
        if result['status'] != 'success':
            result['hierarchy'] = result['geometry'] = None
        if editable and result['status'] not in ('success', 'noChange'):
            result['needsRefresh'] = True
            result.pop('editing', None)
            result.pop('editableNodes', None)
        if editable:
            result['cleanup'] = {'detach': result['detach'], 'recovery': result['recovery'],
                                 'closeError': result.get('closeError')}
    return result


def private_folder(path):
    folder = Path(path).resolve()
    _req(edit_backend.is_private(folder.stat(), directory=True), 'Capture directory must be private to the current user (0700)')
    return folder


def main():
    if os.environ.get('MAC_CU_NATIVE_CHECK_CHILD'):
        sys.exit(64)
    parser = argparse.ArgumentParser(allow_abbrev=False)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--identity', nargs=2, metavar=('PID', 'DEVICE'))
    group.add_argument('--capture', metavar='REQUEST')
    group.add_argument('--prepare-recording', metavar='REQUEST')
    group.add_argument('--worker', nargs=2, metavar=('FOLDER', 'FD'))
    args = parser.parse_args()
    probe = ProcessProbe()
    if args.identity:
        val = probe.identity(int(args.identity[0]), device=True)
        dev = str(uuid.UUID(args.identity[1])).upper()
        _req(val['deviceID'] == dev and val['state'] in (2, 3) and not val['traced'],
             'Target device/state does not match', 'targetUnavailable')
        print(json.dumps({'status': 'success', 'target': {k: val[k] for k in ('pid', 'start', 'path', 'deviceID')}}))
    elif args.prepare_recording:
        sys.path.insert(0, str(HERE))
        import recording_preparation
        path = Path(args.prepare_recording).resolve()
        print(json.dumps(recording_preparation.run(read_json(path), private_folder(path.parent), probe)))
    elif args.capture:
        path = Path(args.capture).resolve()
        folder = private_folder(path.parent)
        interrupted = threading.Event()
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, lambda *_: interrupted.set())
        print(json.dumps(supervise(read_json(path), folder, probe, interrupted.is_set), allow_nan=False))
    else:
        folder = private_folder(args.worker[0])
        config = read_json(folder / 'worker.json')
        _req(config['supervisor'] == os.getppid(), 'Worker requires its owning supervisor', 'ownershipFailed')
        fd = int(args.worker[1])
        result = run_engine(config, folder, lambda control: LLDBEngine(config, fd, probe, control), probe)
        write_json(folder / 'engine.json', result)


if __name__ == '__main__':
    try:
        main()
    except (CaptureError, ValueError, OSError) as error:
        print(json.dumps({'schemaVersion': 1, 'status': getattr(error, 'status', 'invalidRequest'),
                          'message': str(error), 'verified': False, 'overlayEnabled': False}))
        sys.exit(1)
