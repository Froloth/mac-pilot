"""Production resident custody: exact image pin, copied bootstrap, detached native callback."""
import importlib.util, json, os, shutil, signal, socket, subprocess, sys, time
from pathlib import Path

HERE = RESOURCE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import resident_protocol as p, resident_support as support
_spec = importlib.util.spec_from_file_location('resident_capture_support', RESOURCE / 'capture.py')
c = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(c)
BOOTSTRAP_SECONDS, CHILD_GRACE_SECONDS, REAP_SECONDS = 30, 10, 10
_EVIDENCE = (*p.NAMES, 'main-thread-entry.json', 'loaded-image.json', 'load-attempt.json', 'submission-attempt.json', 'debugger-result.json', 'worker.json')

def submission(address, folder):
    p.scalar(address, 1); p.absolute(str(folder))
    return '(int)((int (*)(const char *))0x%x)(%s)' % (address, json.dumps(str(folder)))

def verify_resident_exports(target, lldb, image, image_uuid):
    exports = target.FindGlobalFunctions('mac_cu_resident_', 16, lldb.eMatchTypeStartsWith)
    p.require(exports.GetSize() <= 1, 'duplicate/unknown resident exports; target restart required')
    if exports.GetSize():
        ctx = exports.GetContextAtIndex(0); mod = ctx.GetModule(); name = ctx.GetFunction().GetName() or ctx.GetSymbol().GetName()
        p.require(name == 'mac_cu_resident_submit_v2' and (mod.GetUUIDString() or '').upper() == image_uuid.upper()
                  and Path(str(mod.GetFileSpec())).resolve() == Path(image), 'unknown resident ABI/image; no second load; target restart required')

def resident_entry(module, lldb):
    matches = module.FindSymbols('mac_cu_resident_submit_v2', lldb.eSymbolTypeAny)
    p.require(matches.GetSize() == 1, 'fixed exported entry is ambiguous')
    sym = matches.GetContextAtIndex(0).GetSymbol()
    p.require(sym.GetName() == 'mac_cu_resident_submit_v2' and sym.GetType() == lldb.eSymbolTypeCode, 'fixed exported entry is ambiguous')
    return sym

class Engine(c.LLDBEngine):
    active_call = None

    def select_stopped_main(self):
        p.require(self.process.GetState() == self.lldb.eStateStopped, 'load requires stopped process')
        cands = [t for i in range(self.process.GetNumThreads()) if (t := self.process.GetThreadAtIndex(i)).GetQueueName() == 'com.apple.main-thread']
        p.require(len(cands) == 1, 'main queue thread is ambiguous')
        thread, frames = cands[0], []
        for idx in range(65):
            f = thread.GetFrameAtIndex(idx)
            if not f.IsValid(): break
            row = {'function': f.GetFunctionName() or '', 'module': str(f.GetModule().GetFileSpec())}
            if '.$main()' in row['function'] and (sym := f.GetSymbol()).IsValid():
                s, e = sym.GetStartAddress(), sym.GetEndAddress()
                row['symbol'] = {'name': sym.GetName() or '', 'mangled': sym.GetMangledName() or '', 'module': str(s.GetModule().GetFileSpec()),
                                 'start': s.GetLoadAddress(self.target), 'end': e.GetLoadAddress(self.target), 'pc': f.GetPC()}
            frames.append(row)
        c.write_json(Path(self.config['evidenceDirectory']) / 'main-thread-entry.json', {'frames': frames})
        rt = self.config['admission']['runtime']['runtimeRoot']
        p.require(c.edit_backend.safe_entry(frames, self.config['request']['target']['path'], rt), 'unsupported main entry')
        self.process.SetSelectedThread(thread); self.frame = thread.GetFrameAtIndex(0)
        p.require(self.frame.IsValid(), 'invalid main-thread frame')
        p.require(all(not ('/RuntimeRoot/' in f['module']) or f['module'].startswith(rt + '/') for f in frames), 'stack runtime differs from selected runtime')
        return {'threadID': thread.GetThreadID(), 'queue': thread.GetQueueName(), 'frames': frames}

    def load_submit(self, folder, image, image_uuid):
        self.control(); self.check_server()
        p.require(self.target.GetTriple().startswith('arm64-') and self.target.GetTriple().endswith('-simulator'), 'only arm64 Simulator supported')
        verify_resident_exports(self.target, self.lldb, image, image_uuid)
        mods = lambda: [self.target.GetModuleAtIndex(i) for i in range(self.target.GetNumModules())]
        prior = [m for m in mods() if 'mac-cu-resident' in str(m.GetFileSpec()) or (m.GetUUIDString() or '').upper() == image_uuid.upper()]
        existing = self.target.FindFunctions('mac_cu_resident_submit_v2').GetSize()
        p.require(not self.target.FindFunctions('mac_cu_resident_submit').GetSize() and len(prior) <= 1, 'unknown/duplicate resident image; target restart required')
        token = None
        if prior or existing:
            p.require(len(prior) == 1 and existing > 0 and (prior[0].GetUUIDString() or '').upper() == image_uuid.upper()
                      and Path(str(prior[0].GetFileSpec())).resolve() == Path(image), 'resident version/path conflict; target restart required')
        else:
            err = self.lldb.SBError()
            c.write_json(folder / 'load-attempt.json', {'image': image, 'uuid': image_uuid, 'monotonicNS': p.monotonic_ns()})
            self.active_call = 'load'
            token = self.process.LoadImage(self.lldb.SBFileSpec(image), err)
            p.require(err.Success() and token != self.lldb.LLDB_INVALID_IMAGE_TOKEN, 'LoadImage uncertain: ' + str(err))
            p.require(self.process.GetState() == self.lldb.eStateStopped, 'LoadImage did not return stopped')
            self.active_call = None
        found = [m for m in mods() if (m.GetUUIDString() or '').upper() == image_uuid.upper()]
        p.require(len(found) == 1, 'loaded helper UUID is not unique')
        mod = found[0]
        p.require(Path(str(mod.GetFileSpec())).resolve() == Path(image), 'loaded helper path differs')
        addr = resident_entry(mod, self.lldb).GetStartAddress().GetLoadAddress(self.target)
        text = mod.FindSection('__TEXT').FindSubSection('__text')
        lo = text.GetLoadAddress(self.target)
        hi = lo + text.GetByteSize()
        p.require(text.IsValid() and lo <= addr < hi, 'entry not inside helper text')
        img_ev = {'loadToken': token, 'uuid': image_uuid, 'path': image, 'loadCount': 0 if prior else 1, 'residentImages': 1, 'reused': bool(prior), 'abi': 2,
                  'textStart': lo, 'textEnd': hi, 'submitPC': addr, 'residentFileBytes': Path(image).stat().st_size,
                  'mappedSectionBytes': sum(mod.GetSectionAtIndex(i).GetByteSize() for i in range(mod.GetNumSections()))}
        c.write_json(folder / 'loaded-image.json', img_ev)
        self.control()
        opts = self.lldb.SBExpressionOptions()
        for k, v in (('Language', self.lldb.eLanguageTypeObjC_plus_plus), ('AutoApplyFixIts', False), ('TryAllThreads', False), ('StopOthers', True),
                     ('UnwindOnError', False), ('TrapExceptions', False), ('IgnoreBreakpoints', True), ('TimeoutInMicroSeconds', 2000000), ('OneThreadTimeoutInMicroSeconds', 2000000)):
            getattr(opts, 'Set' + k)(v)
        c.write_json(folder / 'submission-attempt.json', {'monotonicNS': p.monotonic_ns(), 'replayAllowed': False})
        self.active_call = 'submission'
        val = self.frame.EvaluateExpression(submission(addr, folder), opts)
        p.require(val.GetError().Success(), 'submission uncertain: ' + str(val.GetError()))
        returned = p.monotonic_ns()
        p.require(self.process.GetState() == self.lldb.eStateStopped, 'submission did not leave main stopped')
        self.active_call = None
        p.require(val.GetValueAsSigned() == 1, 'submission returned refusal')
        c.verify_target(self.probe, self.config['request']['target'], running=False)
        p.require(not (folder / 'entered.json').exists() and not (folder / 'terminal.json').exists(), 'callback ran before detach')
        return {'image': img_ev, 'submitReturnedNS': returned}

def finish_engine(engine, result):
    result['activeCall'] = engine.active_call
    if engine.active_call is not None:
        result.update(custodyRequired=True, detach='withheld: JIT caller completion unknown', debuggerClosed=False)
        return False
    try:
        result['detachStartedNS'] = p.monotonic_ns()
        result['detach'] = engine.detach()
        result['detachReturnedNS'] = p.monotonic_ns()
        p.require(result['detach'] in ('success', 'not attached', 'target exited', 'already detached'), 'detach unknown; debugger retained')
        engine.close()
        result['debuggerClosed'] = True
        return True
    except BaseException as error:
        result.update(cleanupError=repr(error), custodyRequired=True, debuggerClosed=False)
        return False

def finish_children(child, server, result):
    if child is not None and result.get('debuggerClosed') is not True:
        result.update(custodyRequired=True, childrenReaped=False,
                      retainedChildren=[{'role': n, 'pid': o.pid, 'returncode': o.poll()} for n, o in (('lldb', child), ('debugserver', server)) if o is not None])
        return False
    for label, owned in (('lldb', child), ('debugserver', server)):
        try: result[label + 'Exit'] = c.stop_child(owned)
        except BaseException as error: result[label + 'CleanupError'] = repr(error)
    result['childrenReaped'] = all(x is None or x.returncode is not None for x in (child, server))
    return result['childrenReaped']

def bootstrap_control(folder, deadline):
    p.require(p.monotonic() < deadline, 'bootstrap deadline exceeded')
    p.require(not (folder / 'cancel').exists(), 'bootstrap cancelled before submission')

def worker(folder, fd):
    config = json.loads((folder / 'worker.json').read_text())
    p.require(os.getppid() == config['supervisor'] and os.environ.get('MAC_CU_RESIDENT_WORKER') == config['token'], 'worker parent/token mismatch')
    for sig in (signal.SIGTERM, signal.SIGINT): signal.signal(sig, lambda *_: None)
    result, engine = {'status': 'pending/uncertain', 'detach': 'not attempted'}, None
    try:
        c.request_contract(config['request'])
        p.require(support.sha(config['image']) == support.manifest()['sha256'], 'staged resident hash changed')
        support.run(['/usr/bin/codesign', '--verify', '--strict', config['image']])
        c.verify_target(c.ProcessProbe(), config['request']['target'])
        engine = Engine(config, fd, c.ProcessProbe(), lambda: bootstrap_control(folder, config['deadline']))
        engine.connect(); engine.attach(config['request']['target']); result['main'] = engine.select_stopped_main()
        result.update(engine.load_submit(folder, config['image'], config['imageUUID']), status='submitted')
    except BaseException as error: result['error'] = repr(error)
    finally:
        closed = finish_engine(engine, result) if engine else True
        if not engine: result['debuggerClosed'] = True
        c.write_json(folder / 'debugger-result.json', result)
        if not closed:
            while True: signal.pause()
    return 0 if result['status'] == 'submitted' and result['detach'] == 'success' and 'cleanupError' not in result else 1

def supervise(request, wire, folder, probe, cancelled, revoke):
    folder = Path(folder)
    result = {**c.edit_backend.receipt(request, 'failed', 'notDispatched'), 'target': request['target'], 'validationOnly': request['validationOnly'],
              'captureID': wire['newCaptureID'] if request['kind'] == 'capture' else request['captureID'],
              'evidenceDirectory': str(folder), 'verified': False, 'overlayEnabled': False}
    server = child = left = right = channel = digest = None
    bootstrap, revoked, dispatched, deadline = {'status': 'pending/uncertain', 'childrenReaped': False}, False, False, p.monotonic() + c.WORK_SECONDS
    def cancel_authority(reason):
        nonlocal revoked
        if revoked: return
        revoke(); revoked = True
        c.write_json(folder / 'authority.json', {'authority': 'revoked', 'reason': reason, 'operationID': request['operationID'], 'monotonicNS': p.monotonic_ns()})
        if channel and digest: p.write(channel, 'cancel', digest.encode())
    def check():
        if cancelled() or (folder / 'cancel').exists(): cancel_authority('cancelled')
        if p.monotonic() >= deadline: cancel_authority('deadline')
    def uncertain(status, reason, cancel_reason=None, **kw):
        if cancel_reason: cancel_authority(cancel_reason)
        result.update(status=status, mutationOutcome='uncertain', needsRefresh=True, reasonCode=reason, **kw); return result
    try:
        c.verify_target(probe, request['target'])
        admission = support.admit(request); c.write_json(folder / 'admission.json', admission)
        check(); p.require(not revoked, 'cancelled before dispatch')
        image, channel = support.stage(wire, admission); raw, digest = p.encode(wire, str(image), admission['build']['uuid'])
        p.write(channel, 'request.bin', raw)
        c.write_json(folder / 'channel.json', {'path': str(channel), 'image': str(image), 'transportDigest': digest}); c.write_json(folder / 'wire.json', wire)
        server_path, python_path, sdk = c.tools_for_xcode(); left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('DYLD_', 'PYTHON', 'MAC_CU_'))}
        server = subprocess.Popen(
            [str(server_path), '--fd', str(right.fileno())], pass_fds=(right.fileno(),),
            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        right.close(); ident = probe.identity(server.pid)
        p.require(ident['parent'] == os.getpid() and ident['path'] == str(server_path), 'debugserver ownership unknown')
        token = os.urandom(16).hex(); env['MAC_CU_RESIDENT_WORKER'] = token
        config = {'request': request, 'server': ident, 'supervisor': os.getpid(), 'token': token, 'image': str(image), 'imageUUID': admission['build']['uuid'],
                  'admission': admission, 'pythonPath': str(python_path), 'sdkPath': str(sdk),
                  'deadline': min(deadline, p.monotonic() + BOOTSTRAP_SECONDS), 'evidenceDirectory': str(channel)}
        c.write_json(channel / 'worker.json', config); dispatched = True
        with (folder / 'debugger.log').open('w') as log:
            child = subprocess.Popen([sys.executable, '-I', str(HERE / 'resident_transport.py'), '--worker', str(channel), str(left.fileno())],
                                     pass_fds=(left.fileno(),), env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
            left.close()
            while child.poll() is None:
                check()
                if p.monotonic() >= config['deadline']: raise TimeoutError('bootstrap pending/uncertain; no replay')
                time.sleep(.025)
        bootstrap.update(c.read_json(channel / 'debugger-result.json'))
    except BaseException as error: result.update(status='failed', message=str(error))
    finally:
        for sock in (left, right):
            if sock is not None: sock.close()
        if child and child.poll() is None:
            try: child.wait(timeout=CHILD_GRACE_SECONDS)
            except subprocess.TimeoutExpired: bootstrap['bootstrapTimeout'] = True
        if channel and (channel / 'debugger-result.json').is_file(): bootstrap.update(c.read_json(channel / 'debugger-result.json'))
        closed = finish_children(child, server, bootstrap)
        bootstrap['recovery'] = c.recovered(probe, request['target']) if closed else {'verified': False, 'error': 'JIT/debugger custody retained'}
        result['cleanup'] = {**bootstrap, 'detach': bootstrap.get('detach', 'not attempted')}; c.write_json(folder / 'bootstrap.json', bootstrap)
    try:
        if bootstrap.get('status') != 'submitted' or bootstrap.get('detach') != 'success' or not bootstrap.get('childrenReaped') or not bootstrap['recovery']['verified']:
            if (dispatched and not (channel / 'load-attempt.json').exists() and not (channel / 'submission-attempt.json').exists()
                    and bootstrap.get('debuggerClosed') and bootstrap.get('childrenReaped') and bootstrap['recovery']['verified']):
                result.update(status='unsupported', reasonCode='unsupportedMainEntry',
                              message=bootstrap.get('error', 'unsupported main entry'), mutationOutcome='notEntered', needsRefresh=True)
                return result
            return uncertain('cleanupFailed', 'bootstrapUncertain', 'bootstrap uncertain') if dispatched else result
        terminal_deadline, terminal = deadline + 30, None
        while p.monotonic() < terminal_deadline:
            check()
            if (channel / 'terminal.json').exists(): terminal = json.loads(p.read(channel, 'terminal.json')); break
            time.sleep(.025)
        if terminal is None: return uncertain('outcomeUncertain', 'callbackPending', 'native callback pending', targetCallbackPending=True)
        pin = bootstrap['image']
        checks = {'abi': 2, 'operationID': request['operationID'], 'requestDigest': digest, 'poolExited': True, 'operationContexts': 0,
                  'mainThread': True, 'traced': 0, 'imageUUID': pin['uuid'], 'answerPublished': True}
        p.require(all(terminal.get(k) == v for k, v in checks.items()) and pin['textStart'] <= terminal['callbackPC'] < pin['textEnd']
                  and terminal['callbackNS'] <= terminal['workFinishedNS'] <= terminal['poolExitedNS'] <= terminal['publicationNS'], 'native terminal proof failed')
        result.update(c.edit_backend.validate_payload(json.loads(p.read(channel, 'answer.json', limit=16777216)), wire), resident=terminal)
        if revoked: result.update(status='cancelled', needsRefresh=True, authorityRevoked=True); result.pop('editing', None); result.pop('editableNodes', None)
        result['cleanup']['recovery'] = c.recovered(probe, request['target'])
        if not result['cleanup']['recovery']['verified']: result.update(status='cleanupFailed', needsRefresh=True)
        return result
    except BaseException as error: return uncertain('outcomeUncertain', 'nativeReceiptUnverified', 'receipt uncertainty', message=str(error))
    finally:
        if channel:
            for name in _EVIDENCE:
                path = channel / name
                if path.is_file() and not path.is_symlink(): shutil.copyfile(path, folder / ('resident-' + name))

if __name__ == '__main__':
    if len(sys.argv) != 4 or sys.argv[1] != '--worker': raise SystemExit(64)
    raise SystemExit(worker(Path(sys.argv[2]), int(sys.argv[3])))
