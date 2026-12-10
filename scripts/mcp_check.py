#!/usr/bin/env python3
"""Checks ghosthand's MCP protocol handling over stdio, touching no app.

Covers both protocol eras (initialize-based 2025-11-25 and earlier, per-request
_meta 2026-07-28), error codes, and tool schemas that strict clients accept.
Needs no Accessibility permission, so CI can run it.

Usage: scripts/mcp_check.py [path/to/ghosthand]
"""

import json
import os
import pathlib
import subprocess
import sys

_ROOT = pathlib.Path(__file__).resolve().parent.parent
_DEFAULT_EXE = _ROOT / '.build' / 'release' / 'ghosthand'
_MODERN = '2026-07-28'
_VERSION_KEY = 'io.modelcontextprotocol/protocolVersion'
_INFO_KEY = 'io.modelcontextprotocol/serverInfo'


class Server:
    """A ghosthand process spoken to over stdio."""

    def __init__(self, exe):
        env = dict(os.environ, GHOSTHAND_ASK='0',
                   GHOSTHAND_ALLOW_FILE=os.devnull,
                              GHOSTHAND_BADGE='0')
        self._proc = subprocess.Popen(
                [exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, text=True, env=env)
        self._next = 0

    def send(self, message):
        """Writes one raw line."""
        self._proc.stdin.write(message + '\n')
        self._proc.stdin.flush()

    def request(self, method, params=None, version=None):
        """Sends a request and returns the parsed response."""
        self._next += 1
        params = dict(params or {})
        if version:
            params['_meta'] = {_VERSION_KEY: version}
        self.send(json.dumps({'jsonrpc': '2.0', 'id': self._next,
                              'method': method, 'params': params}))
        return self.read()

    @property
    def last_id(self):
        """The id of the last request sent."""
        return self._next

    def read(self):
        """Returns the next response line, parsed."""
        return json.loads(self._proc.stdout.readline())

    def close(self):
        """Closes stdin and waits for the process to exit; returns its code."""
        self._proc.stdin.close()
        return self._proc.wait(timeout=30)


def _schema_problems(schema, path):
    """Returns places where a schema would trip strict clients."""
    problems = []
    kind = schema.get('type')
    if kind == 'array' and 'items' not in schema:
        problems.append(f'{path}: array without items')
    if kind == 'object':
        for name, sub in schema.get('properties', {}).items():
            problems += _schema_problems(sub, f'{path}.{name}')
        for name in schema.get('required', []):
            if name not in schema.get('properties', {}):
                problems.append(f'{path}: required {name} is not a property')
    if kind == 'array' and isinstance(schema.get('items'), dict):
        problems += _schema_problems(schema['items'], f'{path}[]')
    return problems


def _cacheable(result):
    """Whether a 2026-07-28 CacheableResult has its required fields."""
    ttl = result.get('ttlMs')
    return (isinstance(ttl, int) and ttl >= 0
            and result.get('cacheScope') in ('public', 'private'))


def main(argv):
    exe = argv[1] if len(argv) > 1 else str(_DEFAULT_EXE)
    results = []

    def check(name, ok, detail=''):
        results.append(bool(ok))
        suffix = '' if ok else f': {detail}'
        print(('ok   ' if ok else 'FAIL ') + name + suffix)

    # Legacy era: initialize handshake.
    server = Server(exe)
    r = server.request('initialize', {
            'protocolVersion': '2025-11-25', 'capabilities': {},
            'clientInfo': {'name': 'mcp_check', 'version': '1'}})
    res = r.get('result', {})
    check('initialize answers 2025-11-25',
                res.get('protocolVersion') == '2025-11-25', r)
    check('initialize offers tools and instructions',
                'tools' in res.get('capabilities', {})
                and res.get('instructions'), r)
    r = server.request('initialize', {'protocolVersion': '2099-01-01'})
    check('initialize falls back to a known version',
                r.get('result', {}).get('protocolVersion') == '2025-11-25', r)
    server.send(json.dumps({'jsonrpc': '2.0',
                            'method': 'notifications/initialized'}))
    r = server.request('ping')
    check('notification gets no reply; ping answers {}',
                r.get('result') == {} and r.get('id') == 3, r)
    r = server.request('tools/list')
    tools = r.get('result', {}).get('tools', [])
    names = sorted(t['name'] for t in tools)
    check('five tools listed',
                names == ['act', 'apps', 'done', 'screenshot', 'snapshot'],
                names)
    check('legacy results carry no resultType',
                'resultType' not in r.get('result', {}), r)
    problems = [p for t in tools
                for p in _schema_problems(t['inputSchema'], t['name'])]
    check('schemas: arrays have items, required names exist', not problems,
                problems)
    check('every tool has annotations',
                all('annotations' in t for t in tools), names)
    hints = {t['name']: t.get('annotations', {}).get('openWorldHint')
             for t in tools}
    check('act, snapshot, screenshot reach the open world (web pages)',
          hints.get('act') and hints.get('snapshot')
          and hints.get('screenshot') and hints.get('apps') is False, hints)
    notes = {t['name']: t.get('annotations', {}) for t in tools}
    check('every tool has an annotation title (directory policy 5E)',
          all(isinstance(a.get('title'), str) and a['title']
              for a in notes.values()), notes)
    harm = {n: a.get('destructiveHint') for n, a in notes.items()}
    check('act and done may destroy; the rest may not',
          harm == {'act': True, 'done': True, 'apps': False,
                   'snapshot': False, 'screenshot': False}, harm)
    empty = [t['name'] for t in tools
             if t['inputSchema'].get('required') == []]
    check('no empty required lists (draft-04 validators reject them)',
          not empty, empty)
    r = server.request('tools/call', {'name': 'no_such_tool', 'arguments': {}})
    check('unknown tool is a tool error, not a protocol error',
                r.get('result', {}).get('isError') is True, r)
    r = server.request('no/such/method')
    check('unknown method is -32601',
                r.get('error', {}).get('code') == -32601, r)
    server.send('{not json')
    check('bad JSON is -32700', server.read().get('error', {}).get('code')
                == -32700)
    server.send(json.dumps({'jsonrpc': '2.0', 'id': None, 'method': 'ping'}))
    check('a null id is -32600', server.read().get('error', {}).get('code')
          == -32600)
    server.send(json.dumps({'jsonrpc': '2.0', 'id': 50, 'result': {}}))
    r = server.request('ping')
    check('a response from the client gets no reply',
          r.get('id') == server.last_id and r.get('result') == {}, r)
    server.send(json.dumps([{'jsonrpc': '2.0', 'id': 99, 'method': 'ping'}]))
    check('a batch is -32600', server.read().get('error', {}).get('code')
                == -32600)
    check('exits 0 when stdin closes', server.close() == 0)

    # Modern era: no handshake, version in _meta on every request.
    server = Server(exe)
    r = server.request('server/discover', version=_MODERN)
    res = r.get('result', {})
    check('server/discover lists versions',
                _MODERN in res.get('supportedVersions', [])
                and '2025-11-25' in res.get('supportedVersions', []), r)
    check('server/discover gives identity and tools',
                res.get('_meta', {}).get(_INFO_KEY, {}).get('name')
                == 'ghosthand'
                and 'tools' in res.get('capabilities', {})
                and res.get('resultType') == 'complete', r)
    check('server/discover is cacheable (ttlMs, cacheScope)',
          _cacheable(res), r)
    r = server.request('tools/list', version=_MODERN)
    check('tools/list without initialize works',
                len(r.get('result', {}).get('tools', [])) == 5
                and r['result'].get('resultType') == 'complete', r)
    check('tools/list is cacheable (ttlMs, cacheScope)',
          _cacheable(r.get('result', {})), r)
    r = server.request('tools/call', {'name': 'no_such_tool', 'arguments': {}},
                                          version=_MODERN)
    check('tools/call result is complete',
                r.get('result', {}).get('resultType') == 'complete'
                and r['result'].get('isError') is True, r)
    r = server.request('tools/list', version='1900-01-01')
    err = r.get('error', {})
    check('unknown version is -32022 with the supported list',
                err.get('code') == -32022
                and _MODERN in err.get('data', {}).get('supported', [])
                and err.get('data', {}).get('requested') == '1900-01-01', r)
    check('exits 0 when stdin closes', server.close() == 0)

    passed = sum(results)
    print(f'passed {passed}, failed {len(results) - passed}')
    return 0 if passed == len(results) else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
