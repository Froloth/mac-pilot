"""Capture-local, read-only SwiftUI graph decoding. Used by the resident capture normalizer."""
from dataclasses import dataclass
import hashlib, json, math, re

@dataclass(frozen=True)
class Limits:
    wire_bytes: int = 16 * 1024 * 1024; json_depth: int = 128; json_values: int = 200000
    container_items: int = 8192; string_bytes: int = 256 * 1024; total_string_bytes: int = 8 * 1024 * 1024
    numeric_chars: int = 128; nodes: int = 4096; node_depth: int = 64
    children: int = 4096; properties: int = 64; attributes: int = 32768; attribute_depth: int = 64

class Budget(ValueError): pass
TOKEN = re.compile(r'\s+|"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null|[{}\[\],:]')
_uint = lambda v: type(v) is int and 0 <= v < 2**32
def _req(cond, msg, exc=ValueError):
    if not cond: raise exc(msg)

def _wire_scan(raw, lim):
    text = raw.decode('utf-8', errors='strict'); stack, pos, tokens, strings = [], 0, 0, 0
    while pos < len(text):
        m = TOKEN.match(text, pos); _req(m is not None, 'invalid JSON token'); pos, tok = m.end(), m[0]
        if tok.isspace() or tok in ',:': continue
        if tok in '}]': _req(stack and stack.pop()[0] == ('{' if tok == '}' else '['), 'unbalanced JSON'); continue
        tokens += 1; _req(tokens <= lim.json_values * 2, 'lexical tokens', Budget)
        if stack:
            stack[-1][1] += 1; _req(stack[-1][1] <= lim.container_items * (2 if stack[-1][0] == '{' else 1), 'container items', Budget)
        if tok in '{[': _req(len(stack) <= lim.json_depth, 'JSON depth', Budget); stack.append([tok, 0])
        elif tok[0] == '"':
            sz = len(json.loads(tok).encode('utf-8')); strings += sz
            _req(sz <= lim.string_bytes and strings <= lim.total_string_bytes, 'string bytes', Budget)
        elif tok[0] in '-0123456789': _req(len(tok) <= lim.numeric_chars, 'numeric characters', Budget)
    _req(pos == len(text) and not stack, 'incomplete JSON'); return text

def _pairs(pairs):
    out = {}
    for k, v in pairs: _req(k not in out, 'duplicate JSON key'); out[k] = v
    return out

def classify(raw, *, limits=Limits()):
    if raw is None: return {'status': 'nil', 'bytes': 0}
    report = {'bytes': len(raw), 'sha256': hashlib.sha256(raw).hexdigest()}
    try:
        _req(len(raw) <= limits.wire_bytes, 'wire bytes', Budget)
        def number(t): v = float(t); _req(math.isfinite(v), 'nonfinite number'); return v
        value = json.loads(_wire_scan(raw, limits), object_pairs_hook=_pairs, parse_float=number,
                           parse_constant=lambda t: _req(False, 'nonfinite number: ' + t))
        pending, count, depth, containers = [(value, 0)], 0, 0, 0
        while pending:
            item, d = pending.pop(); count += 1; depth = max(depth, d)
            _req(count <= limits.json_values and d <= limits.json_depth, 'JSON values/depth', Budget)
            if isinstance(item, (dict, list)):
                containers += 1; _req(len(item) <= limits.container_items, 'container items', Budget)
                pending.extend((x, d + 1) for x in (item.values() if isinstance(item, dict) else item))
        report.update(serializedValueCount=count, maxJSONDepth=depth, containerCount=containers)
        if isinstance(value, dict): return dict(report, status='errorObject', objectKeys=sorted(value))
        _req(isinstance(value, list), 'root must be array')
        if not value: return dict(report, status='emptyArray', rootCount=0, nodeCount=0)
        nodes, attrs, max_ad, max_nd = [], 0, 0, 0
        todo = [(n, None, i, 0) for i, n in reversed(list(enumerate(value)))]
        while todo:
            node, parent, ordinal, d = todo.pop()
            _req(len(nodes) < limits.nodes and d <= limits.node_depth, 'declarative nodes/depth', Budget)
            _req(isinstance(node, dict) and isinstance(node.get('properties'), list) and isinstance(node.get('children'), list), 'node requires properties/children')
            props, children = node['properties'], node['children']
            _req(len(props) <= limits.properties and len(children) <= limits.children, 'properties/children', Budget)
            seen_ids = set()
            for prop in props:
                _req(isinstance(prop, dict) and _uint(prop.get('id')) and isinstance(prop.get('attribute'), dict), 'invalid property')
                _req(prop['id'] not in seen_ids, 'duplicate property id'); seen_ids.add(prop['id']); atodo = [(prop['attribute'], 0)]
                while atodo:
                    attr, ad = atodo.pop(); attrs += 1; max_ad = max(max_ad, ad)
                    _req(attrs <= limits.attributes and ad <= limits.attribute_depth, 'reflected attributes/depth', Budget)
                    _req(isinstance(attr, dict), 'attribute must be object')
                    for f in ('type', 'readableType', 'name'): _req(f not in attr or isinstance(attr[f], str), 'attribute ' + f)
                    _req('flags' not in attr or _uint(attr['flags']), 'attribute flags')
                    if 'subattributes' in attr:
                        _req(isinstance(attr['subattributes'], list), 'subattributes must be array')
                        atodo.extend((a, ad + 1) for a in attr['subattributes'])
            idx = len(nodes); max_nd = max(max_nd, d)
            nodes.append(dict(index=idx, parentIndex=parent, childOrdinal=ordinal, depth=d, properties=props,
                              metadataProvenance='completeOpaqueJSON', opaqueFields={k: v for k, v in node.items() if k not in ('properties', 'children')}))
            todo.extend((c, idx, i, d + 1) for i, c in reversed(list(enumerate(children))))
        return dict(report, status='rootArray', rootCount=len(value), nodeCount=len(nodes), nodes=nodes,
                    maxDeclarativeDepth=max_nd, attributeCount=attrs, maxAttributeDepth=max_ad, identityScope='captureLocal', editableProperties=[])
    except Budget as e: return dict(report, status='overbudget', reason=str(e), metadataProvenance='unavailable', graphAccepted=False)
    except (ValueError, UnicodeError, RecursionError, OverflowError) as e: return dict(report, status='malformed', reason=str(e), graphAccepted=False)

def observe(raw, began=None, returned=None, *, limits=Limits()):
    if began is None:
        empty = raw is None and returned is None
        return {'status': 'notCalled' if empty else 'malformed', 'provenance': 'noBeginReceipt' if empty else 'orphanArtifact'}
    if returned is None: return {'status': 'unavailable', 'provenance': 'beganWithoutReturn'}
    bad = lambda msg: {'status': 'malformed', 'reason': msg}
    if began.get('phase') != 'began' or returned.get('phase') != 'returned': return bad('invalid stage receipt')
    if any(not began.get(k) or began[k] != returned.get(k) for k in ('operationID', 'requestDigest', 'action')): return bad('receipt identity mismatch')
    if type(began.get('monotonicNS')) is not int or type(returned.get('monotonicNS')) is not int or returned['monotonicNS'] < began['monotonicNS']: return bad('receipt interval invalid')
    if type(began.get('callBegan')) is not bool or returned.get('callBegan') is not began['callBegan']: return bad('invalid call receipt')
    outcome = returned.get('outcome')
    if not began['callBegan'] and outcome != 'unsupported': return bad('uncalled action claims return value')
    if outcome in ('nil', 'unsupported', 'overbudget', 'unavailable'):
        return bad('receipt contradicts bytes') if raw is not None else {'status': outcome, 'provenance': 'returnReceipt'}
    if outcome != 'bytes' or raw is None or returned.get('bytes') != len(raw): return {'status': 'unavailable', 'provenance': 'missingOrContradictoryBytes'}
    return classify(raw, limits=limits)
