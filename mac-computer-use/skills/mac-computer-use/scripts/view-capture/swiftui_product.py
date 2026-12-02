"""Normalize resident graph bytes. No target execution or cross-capture authority."""
import base64, importlib.util, sys
from dataclasses import replace
from pathlib import Path

_spec = importlib.util.spec_from_file_location('mac_cu_swiftui_graph', Path(__file__).with_name('swiftui_graph.py'))
_graph = importlib.util.module_from_spec(_spec); sys.modules[_spec.name] = _graph; _spec.loader.exec_module(_graph)
classify, Limits = _graph.classify, _graph.Limits
_STATUS = {'rootArray': 'available', 'emptyArray': 'empty', 'overbudget': 'overbudget', 'nil': 'unavailable', 'notCalled': 'unavailable'}
def _req(cond, msg):
    if not cond: raise ValueError(msg)

def validate_scope(scope, device):
    fields = set('deviceID bootIdentity displayID presentation generation runtime'.split())
    _req(isinstance(scope, dict) and set(scope) == fields, 'Invalid scope fields')
    _req(all(type(scope[k]) is str and 0 < len(scope[k].encode()) <= 1024 for k in fields - {'generation'}), 'Invalid scope identity')
    _req(scope['deviceID'] == device and type(scope['generation']) is int and 0 <= scope['generation'] < 2**64, 'Scope mismatch')
    return scope

def normalize(payload, expected_scope):
    validate_scope(expected_scope, payload['target']['deviceID'])
    _req(payload.get('inspectionScope') == expected_scope, 'SwiftUI scope mismatch')
    hosts = payload.get('swiftUIRaw'); _req(isinstance(hosts, list) and len(hosts) <= 64, 'Invalid SwiftUI host list')
    registry = {n['id']: n for n in payload['editableNodes']}; seen, result, rem, total_bytes = set(), [], Limits(), 0
    for host in hosts:
        token = host.get('hostingNodeID'); node = registry.get(token)
        _req(node is not None and token not in seen and host.get('captureID') == payload['captureID'] and host.get('sceneID') == node.get('sceneID'), 'SwiftUI join mismatch')
        seen.add(token); state, raw = host.get('graphStatus'), host.get('graphBase64')
        if state == 'returned':
            iv = host.get('graphInterval')
            _req(type(raw) is str and host.get('graphCallBegan') is True, 'Missing SwiftUI call/bytes')
            _req(isinstance(iv, list) and len(iv) == 2 and all(type(x) in (int, float) for x in iv) and 0 <= iv[0] <= iv[1], 'Invalid call interval')
            dec = base64.b64decode(raw, validate=True); total_bytes += len(dec)
            report = classify(dec, limits=replace(rem, wire_bytes=max(0, 4 * 1024 * 1024 - (total_bytes - len(dec)))))
        elif state in ('nil', 'notCalled', 'error', 'overbudget') and raw is None:
            _req(state != 'nil' or (host.get('graphCallBegan') is True and 'graphInterval' in host), 'Nil graph lacks call receipt')
            report = {'status': state, 'reason': host.get('reason', state)}
        else: _req(False, 'Contradictory SwiftUI graph outcome')
        state, nodes = report['status'], report.get('nodes', [])
        if nodes: rem = replace(rem, nodes=rem.nodes - len(nodes), attributes=rem.attributes - report['attributeCount'], json_values=rem.json_values - report['serializedValueCount'])
        prefix = f"swiftui:{payload['captureID']}:{token}:"
        norm = [dict(id=prefix + str(n['index']), parentID=None if n['parentIndex'] is None else prefix + str(n['parentIndex']),
                     childOrdinal=n['childOrdinal'], properties=n['properties']) for n in nodes]
        rend = host.get('rendering')
        _req(isinstance(rend, dict) and rend.get('status') in ('available', 'unavailable', 'error', 'overbudget'), 'Invalid SwiftUI rendering')
        _req(rend['status'] != 'available' or (rend.get('drawHierarchyReturned') is True and isinstance(rend.get('data'), str)), 'Contradictory SwiftUI composite')
        result.append(dict(hostingNodeID=token, sceneID=host['sceneID'], status=_STATUS.get(state, 'error'),
                           reason=('SwiftUI recording preparation required' if state in ('emptyArray', 'nil') else report.get('reason')),
                           graphStatus=state, nodes=norm, rendering={**rend, 'representation': 'hostingSubtreeComposite', 'assetID': None}))
    return dict(schemaVersion=1, captureID=payload['captureID'], inspectionScope=expected_scope, hosts=result)
