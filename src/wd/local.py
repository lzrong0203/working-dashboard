"""This machine's sessions, read locally -- no hub, nothing leaves the machine.

``wd sessions --json`` is what a local front end (the macOS menu-bar app in
``macos/``) reads to show sessions and to start new background ones. Besides the
sessions it lists each profile's launch details: which ``CLAUDE_CONFIG_DIR`` to
start ``claude`` with, and the folders that profile already trusts (``claude
--bg`` refuses any other folder).

``--watch`` keeps one process (and so the collectors' incremental transcript
offsets) alive: it prints a JSON line whenever the state changes, at least once
a minute, and right away when it reads a line on stdin. It exits when stdin
closes, so it never outlives the app that started it.
"""

from __future__ import annotations

import json
import os
import select
import sys
import time
from pathlib import Path

from wd import config as cfgmod
from wd.collect.claude import ClaudeCollector
from wd.snapshot import redact

DEFAULT_DIR = Path("~/.claude").expanduser()
HEARTBEAT_S = 60.0


def _same(a: Path, b: Path) -> bool:
    try:
        return os.path.samefile(a, b)
    except OSError:
        return os.path.normpath(a) == os.path.normpath(b)


def launch_config_dir(config_dir: Path) -> str | None:
    """The CLAUDE_CONFIG_DIR to start ``claude`` with, or None to leave it unset.

    The default profile must run with the variable unset: set to ``~/.claude``,
    Claude Code reads ``~/.claude/.claude.json`` instead of ``~/.claude.json``
    and so loses the login state and folder trust kept there.
    """
    return None if _same(config_dir, DEFAULT_DIR) else str(config_dir)


def _state_file(config_dir: Path) -> Path:
    if launch_config_dir(config_dir) is None:
        return Path("~/.claude.json").expanduser()
    return config_dir / ".claude.json"


def trusted_dirs(config_dir: Path) -> list[str]:
    """Local folders this profile has accepted the trust prompt for."""
    try:
        with open(_state_file(config_dir), encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return []
    projects = data.get("projects") if isinstance(data, dict) else None
    if not isinstance(projects, dict):
        return []
    out = []
    for path, meta in projects.items():
        if isinstance(meta, dict) and meta.get("hasTrustDialogAccepted") and os.path.isabs(path) and os.path.isdir(path):
            out.append(path)
    return sorted(out)


def view_ports(cfg: cfgmod.Config) -> dict[str, int]:
    """Where each realm's board can be opened on this machine (same rule as ``wd view``)."""
    out = {}
    for name, r in cfg.realms.items():
        port = r.view_port or (cfg.hub.port if cfg.hub.realm == name else 0)
        if port:
            out[name] = port
    return out


def local_state(cfg: cfgmod.Config, collectors: dict[str, ClaudeCollector] | None = None) -> dict:
    collectors = {} if collectors is None else collectors
    profiles, sessions = [], []
    for p in cfg.profiles:
        ident = f"{p.label}|{p.config_dir}|{p.realm}"
        col = collectors.get(ident)
        if col is None:
            col = collectors[ident] = ClaudeCollector(p.config_dir, cfg.host, p.label, p.realm)
        profiles.append({
            "label": p.label,
            "realm": p.realm,
            "config_dir": str(p.config_dir),
            "launch_config_dir": launch_config_dir(p.config_dir),
            "trusted_dirs": trusted_dirs(p.config_dir),
        })
        # same clipping and status folding as the wire format (e.g. "shell" -> busy);
        # local only, so the transcript path can be included for a full view
        for snap in col.collect():
            d = redact(snap, "full").to_dict()
            d["transcript"] = col.transcript_path(snap.session_id)
            sessions.append(d)
    return {
        "host": cfg.host,
        "profiles": profiles,
        "views": view_ports(cfg),
        "browser": cfg.view.browser,
        "browser_profiles": dict(cfg.view.browser_profiles),
        "realm_labels": dict(cfg.view.browser_labels),
        # how to reach each realm's hub machine (ssh targets in order, and its wd):
        # Switchboard types into sessions there with `wd type`
        "hubs": {name: {"targets": [t for t in r.hub if t != "local"], "cmd": r.hub_cmd}
                 for name, r in cfg.realms.items() if any(t != "local" for t in r.hub)},
        "sessions": sessions,
    }


def _mtime(path) -> float:
    try:
        return os.stat(path).st_mtime if path else 0.0
    except OSError:
        return 0.0


def watch(cfg: cfgmod.Config, interval: float = 5.0, out=None, inp=None) -> int:
    out = out or sys.stdout
    inp = inp or sys.stdin
    collectors: dict[str, ClaudeCollector] = {}
    last, last_sent, asked = "", 0.0, False
    # watch the requested path even if it doesn't exist yet (zero-config start,
    # then a first config.toml is created to add accounts)
    path = getattr(cfg, "path", None) or cfgmod.expand(os.environ.get("WD_CONFIG") or cfgmod.DEFAULT_CONFIG)
    seen = _mtime(path)
    while True:
        # an edited config.toml takes effect without restarting the app; collectors
        # (and their transcript offsets) are kept only for unchanged profiles
        if path and _mtime(path) != seen:
            seen = _mtime(path)
            try:
                cfg = cfgmod.load(path)
            except Exception as e:  # keep the last good config
                print(f"wd sessions: config not reloaded: {e}", file=sys.stderr)
            wanted = {f"{p.label}|{p.config_dir}|{p.realm}" for p in cfg.profiles}
            for k in list(collectors):
                if k not in wanted:
                    del collectors[k]
        line = json.dumps(local_state(cfg, collectors), ensure_ascii=False, sort_keys=True)
        if asked or line != last or time.time() - last_sent >= HEARTBEAT_S:
            try:
                out.write(line + "\n")
                out.flush()
            except BrokenPipeError:
                return 0
            last, last_sent = line, time.time()
        ready, _, _ = select.select([inp], [], [], interval)
        asked = bool(ready)
        if ready and not inp.readline():
            return 0  # stdin closed: the app is gone
