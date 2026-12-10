#!/usr/bin/env python3
"""Extended live checks for ghosthand, over one MCP stdio session.

Covers JSON-RPC edge cases, settling after actions, long typing, wait_for,
window selectors, screenshots, stale refs and cleanup. Needs TextEdit and
Calculator in the allowlist; leaves no TextEdit documents behind.

Usage: scripts/e2e_extra.py [path/to/ghosthand]
"""

import json
import os
import pathlib
import re
import subprocess
import sys
import time
from typing import Any

_DEFAULT_BIN = (
    pathlib.Path(__file__).resolve().parent.parent
    / '.build/release/ghosthand'
)


class _Server:
    """One ghosthand process spoken to over stdio."""

    def __init__(self, exe: str):
        # Tests never show the permission dialog: apps not listed are refused.
        env = dict(os.environ, GHOSTHAND_ASK='0')
        self._proc = subprocess.Popen(
            [exe],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        self._next_id = 0

    def send(self, message: Any, reply: bool = True) -> dict[str, Any] | None:
        """Writes one JSON-RPC line; returns the reply line, parsed."""
        line = message if isinstance(message, str) else json.dumps(message)
        self._proc.stdin.write(line + '\n')
        self._proc.stdin.flush()
        if not reply:
            return None
        return json.loads(self._proc.stdout.readline())

    def call(
        self, name: str, args: dict[str, Any],
    ) -> tuple[str, bool, float, dict[str, Any]]:
        """Calls a tool; returns (text, is_error, milliseconds, result)."""
        self._next_id += 1
        start = time.perf_counter()
        reply = self.send({
            'jsonrpc': '2.0',
            'id': self._next_id,
            'method': 'tools/call',
            'params': {'name': name, 'arguments': args},
        })
        ms = (time.perf_counter() - start) * 1000
        result = reply.get('result', {})
        text = '\n'.join(
            c.get('text', '') for c in result.get('content', [])
            if c.get('type') == 'text'
        )
        return text, result.get('isError', False), ms, result

    def close(self) -> None:
        self._proc.stdin.close()
        self._proc.wait()


class _Report:
    """Counts and prints check results."""

    def __init__(self):
        self.passed = 0
        self.failed = 0

    def check(self, name: str, ok: bool, detail: str = '') -> None:
        if ok:
            self.passed += 1
            print(f'PASS {name}')
        else:
            self.failed += 1
            print(f'FAIL {name}\n   ' + detail[:600].replace('\n', '\n   '))


def _has_image(result: dict[str, Any]) -> bool:
    """Whether a tool result carries an image."""
    return any(c.get('type') == 'image' for c in result.get('content', []))


def _ref(pattern: str, text: str) -> str | None:
    """Returns the ref of the first line matching `pattern`, if any."""
    match = re.search(r'\[(e\d+)\][^\n]*' + pattern, text)
    return match.group(1) if match else None


def _protocol(server: _Server, report: _Report) -> None:
    """Checks JSON-RPC error handling and argument limits."""
    reply = server.send('{not json')
    report.check('invalid JSON -> -32700',
                 reply.get('error', {}).get('code') == -32700, str(reply))
    reply = server.send({'jsonrpc': '2.0', 'id': 900, 'method': 'nope'})
    report.check('unknown method -> -32601',
                 reply.get('error', {}).get('code') == -32601, str(reply))
    server.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'},
                reply=False)
    reply = server.send({'jsonrpc': '2.0', 'id': 901, 'method': 'ping'})
    report.check('notification gets no reply; ping answers',
                 reply.get('id') == 901 and 'result' in reply, str(reply))
    reply = server.send({})
    report.check('{} -> -32600 Invalid Request',
                 reply.get('error', {}).get('code') == -32600, str(reply))
    text, err, _, _ = server.call(
        'snapshot', {'app': 'Calculator', 'window': str(-2**63)})
    report.check('window Int.min: clear error, no crash',
                 err and 'No window' in text, text)
    text, err, _, _ = server.call('no_such_tool', {})
    report.check('unknown tool is an error', err, text)
    text, err, _, _ = server.call(
        'act', {'app': 'Calculator', 'actions': [{'press': 'e1'}] * 51})
    report.check('more than 50 actions refused', err and '50' in text, text)
    _, _, _, shot = server.call('screenshot', {'app': 'Calculator'})
    if _has_image(shot):
        text, err, _, _ = server.call('act', {'app': 'Calculator', 'actions': [
            {'click': [500, 500], 'foreground': True}]})
        report.check('foreground click refused',
                     err and 'Foreground clicks are off' in text, text)
    text, err, _, _ = server.call(
        'act', {'app': 'Calculator', 'actions': [{'set': 'e1'}]})
    report.check('set without a value refused',
                 err and 'set needs a value' in text, text)
    snap, _, _, _ = server.call('snapshot', {'app': 'Calculator'})
    zoom = _ref(r'Button "ZoomButton"', snap)
    text, err, ms, _ = server.call(
        'act', {'app': 'Calculator', 'actions': [{'press': zoom}]})
    report.check(f'no-op press settles fast ({ms:.0f} ms)',
                 zoom and not err and ms < 800, text)


def _text_editing(server: _Server, report: _Report) -> None:
    """Checks typing, keys, wait_for and window selectors in TextEdit."""
    server.call('act',
                {'app': 'TextEdit', 'actions': [{'menu': ['File', 'New']}]})
    text, err, ms, _ = server.call(
        'snapshot',
        {'app': 'TextEdit', 'wait_for': 'TextArea', 'timeout': 5})
    report.check(f'wait_for finds the new document ({ms:.0f} ms)',
                 not err and 'TextArea' in text, text)
    area = _ref('TextArea', text)
    typed = 'abcdefghij' * 30 + 'END'
    text, err, ms, _ = server.call(
        'act',
        {'app': 'TextEdit', 'actions': [{'type': typed, 'ref': area}]})
    report.check(f'type 303 chars, diff shows the end ({ms:.0f} ms)',
                 'END' in text and not err, text)
    text, err, ms, _ = server.call('act', {'app': 'TextEdit', 'actions': [
        {'key': 'return', 'ref': area, 'times': 3},
        {'type': 'tail', 'ref': area},
    ]})
    report.check(f'keys then type: the diff shows both ({ms:.0f} ms)',
                 'END\\n\\n\\ntail' in text and not err, text)
    text, err, ms, _ = server.call(
        'snapshot',
        {'app': 'TextEdit', 'wait_for': 'NoSuchThing123', 'timeout': 1})
    report.check(f'wait_for times out on time ({ms:.0f} ms)',
                 err and ms < 2000, text)
    server.call('act',
                {'app': 'TextEdit', 'actions': [{'menu': ['File', 'New']}]})
    text, _, _, _ = server.call(
        'snapshot', {'app': 'TextEdit', 'window': 'all', 'find': 'Window'})
    count = len(re.findall(r'\] Window', text))
    report.check(f'window all lists both documents ({count})', count >= 2, text)
    text, err, _, _ = server.call(
        'snapshot', {'app': 'TextEdit', 'window': '2', 'find': 'Window'})
    report.check('window "2" picks one window',
                 not err and len(re.findall(r'\] Window', text)) == 1, text)
    text, err, _, _ = server.call(
        'snapshot', {'app': 'TextEdit', 'window': 'zzz-none'})
    report.check('unknown window title is a clear error',
                 err and 'No window title' in text, text)
    text, err, ms, result = server.call('screenshot', {'app': 'TextEdit'})
    report.check(f'screenshot: image or clear refusal ({ms:.0f} ms)',
                 _has_image(result) or (err and len(text) > 20), text)
    text, _, _, _ = server.call('act', {'app': 'TextEdit', 'actions': [
        {'scroll': area, 'direction': 'up'}]})
    report.check('scroll answers (done or clear error)', bool(text), text)
    _close_documents(server)
    text, err, _, _ = server.call(
        'act', {'app': 'TextEdit', 'actions': [{'press': area}]})
    report.check('ref of a closed document refused',
                 err and ('no longer exists' in text
                          or 'not in the latest' in text), text)
    text, err, _, _ = server.call('snapshot', {'app': 'TextEdit'})
    report.check('all test documents closed',
                 err and 'no open window' in text, text)


def _close_documents(server: _Server) -> None:
    """Closes TextEdit's documents without saving them."""
    for _ in range(4):
        snap, err, _, _ = server.call('snapshot', {'app': 'TextEdit'})
        close = _ref(r'Button "CloseButton"', snap)
        if err or not close:
            return
        out, _, _, _ = server.call(
            'act', {'app': 'TextEdit', 'actions': [{'press': close}]})
        dont_save = _ref(r'Button "(Delete|Don.t Save)"', out)
        if dont_save:
            server.call('act', {'app': 'TextEdit',
                                   'actions': [{'press': dont_save}]})


def main() -> int:
    exe = sys.argv[1] if len(sys.argv) > 1 else str(_DEFAULT_BIN)
    server = _Server(exe)
    report = _Report()
    server.send({'jsonrpc': '2.0', 'id': 0, 'method': 'initialize',
                 'params': {'protocolVersion': '2025-06-18'}})
    try:
        _protocol(server, report)
        _text_editing(server, report)
    finally:
        server.close()
    print(f'passed {report.passed}, failed {report.failed}')
    return 1 if report.failed else 0


if __name__ == '__main__':
    sys.exit(main())
