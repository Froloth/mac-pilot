"""Canonical mac-cu mixed Swift/Objective-C compilation (no launch or install)."""
import hashlib, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path

SOURCE = Path(__file__).resolve().parent / 'mac-cu-src'
STUB_MODULES, STUB_FOLDER, PRIVATE_FRAMEWORKS = ('CoreDeviceUtilities', 'CoreDevice'), 'CoreDeviceStubs', '/Library/Developer/PrivateFrameworks'

def native_inputs(source=SOURCE):
    src = Path(source)
    return [src / 'SimulatorAXAdapter.h', src / 'SimulatorAXAdapter.m',
            *(src / STUB_FOLDER / f'{n}.swift' for n in STUB_MODULES), Path(__file__).resolve()]

def emit_stub_modules(directory, *, source=SOURCE, **kwargs):
    directory = Path(directory); directory.mkdir(parents=True, exist_ok=True)
    for name in STUB_MODULES:
        res = subprocess.run(['swiftc', '-emit-module', '-parse-as-library', '-enable-library-evolution',
                              '-suppress-warnings', '-module-name', name, '-I', str(directory),
                              str(Path(source) / STUB_FOLDER / f'{name}.swift'),
                              '-emit-module-path', str(directory / f'{name}.swiftmodule')], **kwargs)
        if res.returncode: return res
    return None

def coredevice_flags(modules):
    return ['-I', str(modules), '-F', PRIVATE_FRAMEWORKS, '-Xlinker', '-weak_framework', '-Xlinker', 'CoreDevice',
            '-Xlinker', '-weak_framework', '-Xlinker', 'CoreDeviceUtilities', '-Xlinker', '-rpath', '-Xlinker',
            '/Library/Apple/System/Library/PrivateFrameworks', '-Xlinker', '-rpath', '-Xlinker', PRIVATE_FRAMEWORKS]

def run_swift(command, *, source=SOURCE, **kwargs):
    command, source = list(map(str, command)), Path(source).resolve()
    header = ['-import-objc-header', str(source / 'SimulatorAXAdapter.h')]
    with tempfile.TemporaryDirectory(prefix='mac-cu-native-build-') as directory:
        modules = Path(directory) / 'modules'
        if (failed := emit_stub_modules(modules, source=source, **kwargs)) is not None: return failed
        coredevice = coredevice_flags(modules)
        if '-typecheck' in command: return subprocess.run([*command, *header, *coredevice], **kwargs)
        obj, flags = str(Path(directory) / 'SimulatorAXAdapter.o'), []
        for i, flag in enumerate(command):
            if flag in ('-target', '-sdk'): flags.extend(['-isysroot' if flag == '-sdk' else flag, command[i + 1]])
            elif flag in ('-g', '-O', '-Onone'): flags.append('-O0' if flag == '-Onone' else flag)
        compiled = subprocess.run(['clang', '-fobjc-arc', '-fobjc-exceptions', '-fobjc-arc-exceptions', '-fblocks',
                                   '-Wall', '-Wextra', '-Werror', *flags, '-c', str(source / 'SimulatorAXAdapter.m'), '-o', obj], **kwargs)
        if compiled.returncode: return compiled
        linked = subprocess.run([*command, *header, *coredevice, obj], **kwargs)
        for stream in ('stdout', 'stderr'):
            before, after = getattr(compiled, stream), getattr(linked, stream)
            if before is not None and after is not None: setattr(linked, stream, before + after)
        return linked

def build_view_capture_resources(destination):
    root, dest = Path(__file__).resolve().parent / 'view-capture', Path(destination)
    shutil.copytree(root, dest, ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
    out = lambda *a: subprocess.check_output(list(a), text=True, stderr=subprocess.PIPE, timeout=15).strip()
    xcrun = lambda *a: out('/usr/bin/xcrun', *a)
    sha = lambda p: hashlib.sha256(Path(p).read_bytes()).hexdigest()
    developer, sdk = Path(out('/usr/bin/xcode-select', '-p')).resolve(), Path(xcrun('--sdk', 'iphonesimulator', '--show-sdk-path')).resolve()
    clang, swift = Path(xcrun('--find', 'clang++')).resolve(), Path(xcrun('--find', 'swiftc'))
    image, bridge, resident = dest / 'mac-cu-resident-v2.dylib', dest / 'SwiftUIBridge.o', dest / 'resident.o'
    target = 'arm64-apple-ios17.0-simulator'
    common = ['-target', target, '-sdk', str(sdk), '-parse-as-library']
    swift_cmd = [str(swift), *common, '-module-name', 'MacCUResidentBridge', '-emit-object',
                 '-emit-objc-header-path', str(dest / 'SwiftUIBridge-Swift.h'), str(root / 'SwiftUIBridge.swift'), '-o', str(bridge)]
    clang_cmd = [str(clang), '-std=c++17', '-target', target, '-isysroot', str(sdk), '-fno-objc-arc', '-fobjc-exceptions',
                 '-fexceptions', '-fmodules', '-fcxx-modules', '-fblocks', '-Wall', '-Wextra', '-Werror',
                 '-Wno-deprecated-declarations', '-I', str(dest), '-c', str(root / 'resident.mm'), '-o', str(resident)]
    link_cmd = [str(swift), *common, '-emit-library', str(bridge), str(resident), '-framework', 'UIKit', '-framework',
                'SwiftUI', '-lc++', '-Xlinker', '-install_name', '-Xlinker', '@rpath/mac-cu-resident-v2.dylib', '-o', str(image)]
    for cmd, timeout in ((swift_cmd, 90), (clang_cmd, 90), (link_cmd, 90),
                         (['/usr/bin/codesign', '--force', '--sign', '-', str(image)], 15),
                         (['/usr/bin/codesign', '--verify', '--strict', str(image)], 15)):
        subprocess.run(cmd, check=True, timeout=timeout)
    uuid = re.search(r'UUID: ([A-F0-9-]{36})', xcrun('dwarfdump', '--uuid', str(image)))[1]
    fw = developer.parent / 'SharedFrameworks/LLDB.framework'
    swiftui_if = sdk / 'System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule/arm64-apple-ios-simulator.swiftinterface'
    manifest = {
        'abi': 2, 'image': image.name, 'uuid': uuid, 'sha256': sha(image),
        'architecture': xcrun('lipo', '-archs', str(image)), 'xcodeVersion': out('/usr/bin/xcodebuild', '-version'),
        'developer': str(developer), 'sdk': str(sdk), 'sdkSHA256': sha(sdk / 'SDKSettings.json'),
        'lldbSHA256': sha((fw / 'LLDB').resolve()), 'debugserverSHA256': sha((fw / 'Resources/debugserver').resolve()),
        'swiftCompilerSHA256': sha(swift), 'swiftVersion': out(str(swift), '--version'),
        'swiftCommand': swift_cmd, 'linkCommand': link_cmd, 'swiftInterfaceSHA256': sha(swiftui_if),
        'compilerSHA256': sha(clang), 'command': clang_cmd, 'signature': 'verified ad-hoc Simulator image',
        'sources': {p.name: sha(p) for p in root.iterdir() if p.is_file()},
    }
    if manifest['architecture'] != 'arm64': raise RuntimeError('Resident architecture mismatch')
    (dest / 'resident-build.json').write_text(json.dumps(manifest, indent=2) + '\n')
    bridge.unlink(); resident.unlink()
    return manifest

if __name__ == '__main__':
    if sys.argv[1:2] == ['--emit-stub-modules'] and len(sys.argv) == 3:
        target = Path(sys.argv[2]).resolve()
        failed = emit_stub_modules(target)
        if failed is None: print(' '.join(coredevice_flags(target)))
        raise SystemExit(failed.returncode if failed is not None else 0)
    raise SystemExit(run_swift(['swiftc', *sys.argv[1:]]).returncode)
