"""Collect live Claude Code sessions from one config dir.

Sources, cheapest first:

1. ``<config_dir>/sessions/<pid>.json`` -- Claude Code's own live registry
   (status busy/idle/waiting, name, cwd, tmux pane, Remote Control id).
   Reading a few small JSON files costs ~nothing, so we do it every poll.
   Profiles may share one registry (a symlinked ``sessions/``), so each entry is
   kept only if its process provably runs with this config dir (``read_env``).
2. The tail of each session's transcript ``projects/*/<sessionId>.jsonl`` --
   only the newest ``ai-title``, ``last-prompt``, ``away_summary`` (Claude's own
   "what I'm doing / what's next" note), ``gitBranch``, and whether the last
   turn has ended (Claude Code keeps the status "busy" while background agents
   run, though its prompt already takes input). Read incrementally:
   after the first read we only parse bytes appended since the last poll.
3. ``claude agents --json`` -- the documented interface, used only as a fallback
   when the registry dir is missing (it spawns a ~150 MB process each call).

Nothing here reads message bodies, tool calls or tool results.
"""

from __future__ import annotations

import calendar
import json
import os
import re
import subprocess
import sys
import time
import unicodedata
from dataclasses import dataclass

from wd.snapshot import REPLY_MAX, _clip_lines
from datetime import datetime
from pathlib import Path

from wd.snapshot import SessionSnap

FIRST_READ_BYTES = 4 * 1024 * 1024
MAX_CATCHUP_BYTES = 8 * 1024 * 1024


# Tool name -> what the person at the desk is doing (no arguments, no content).
ACTIVITY = {
    **dict.fromkeys(("Edit", "Write", "MultiEdit", "NotebookEdit"), "edit"),
    **dict.fromkeys(("Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "ToolSearch"), "read"),
    **dict.fromkeys(("Bash", "BashOutput", "Monitor", "KillShell", "TaskStop"), "run"),
    **dict.fromkeys(("Task", "Agent", "SendMessage", "Workflow"), "delegate"),
    **dict.fromkeys(("TodoWrite", "EnterPlanMode", "ExitPlanMode"), "plan"),
}


def activity_of(name: str) -> str:
    return ACTIVITY.get(name, "tool" if name else "")


TURN_WINDOW = 8 * 1024 * 1024  # how far back a sender looks for the last turn record


def turn_marker(line: bytes) -> bool | None:
    """What one complete transcript line says about the main thread:
    True  -- Claude Code's end-of-turn record with background agents or a
             workflow still running (the status stays busy, but the prompt
             takes input);
    False -- a main-thread message: a turn is under way (or just ended with
             nothing in the background, when the status says idle anyway);
             also any candidate line that can't be parsed (play safe);
    None  -- says nothing (bookkeeping, sidechain, an end record with nothing
             in the background -- Claude Code also writes those late, after
             the next turn has started)."""
    if b'"turn_duration"' not in line and b'"user"' not in line and b'"assistant"' not in line:
        return None  # cheap prefilter; the decision below reads the real top-level fields
    try:
        d = json.loads(line)
    except (json.JSONDecodeError, UnicodeDecodeError, RecursionError):
        return False
    if not isinstance(d, dict) or d.get("isSidechain"):
        return None
    t = d.get("type")
    if t == "system" and d.get("subtype") == "turn_duration":
        pending = [d.get("pendingBackgroundAgentCount"), d.get("pendingWorkflowCount")]
        return True if any(isinstance(n, int) and not isinstance(n, bool) and n > 0 for n in pending) else None
    return False if t in ("user", "assistant") else None


def last_turn_marker(lines) -> bool | None:
    """The newest decisive marker among complete lines (oldest first)."""
    for line in reversed(lines):
        mark = turn_marker(line)
        if mark is not None:
            return mark
    return None


def turn_ended(path: Path, max_bytes: int = TURN_WINDOW) -> bool:
    """True when the session's last turn is over and only background agents are
    left, judged from the end of its transcript. A record still being written
    counts as "not over" (read again on the next try)."""
    try:
        with open(path, "rb") as f:
            size = f.seek(0, os.SEEK_END)
            start = max(0, size - max_bytes)
            f.seek(start)
            data = f.read(size - start)
    except OSError:
        return False
    lines = data.split(b"\n")
    if lines[-1].strip():
        return False  # a record is being appended right now
    lines = lines[1:-1] if start > 0 else lines[:-1]  # drop the window's partial first line
    return last_turn_marker(lines) is True


def _first_ts(f) -> int:
    """Timestamp of the first record that has one (reads at most 256 KB)."""
    pos = f.tell()
    try:
        f.seek(0)
        for line in f.read(256 * 1024).splitlines():
            if b'"timestamp"' in line:
                try:
                    rec = json.loads(line)
                    ms = _iso_ms(rec.get("timestamp", "")) if isinstance(rec, dict) else 0
                except (ValueError, AttributeError, RecursionError, TypeError):
                    continue
                if ms:
                    return ms
        return 0
    finally:
        f.seek(pos)


def _iso_ms(ts) -> int:
    try:
        return int(datetime.fromisoformat(str(ts).replace("Z", "+00:00")).timestamp() * 1000)
    except (ValueError, AttributeError, TypeError, OverflowError):
        return 0


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


_HAS_PROC = os.path.isdir("/proc/self")
_libc = None


def _darwin_sysctl(mib: list[int], size: int) -> bytes | None:
    global _libc
    import ctypes
    import ctypes.util

    if _libc is None:
        _libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
        _libc.sysctl.argtypes = [ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
                                 ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t]
    name = (ctypes.c_int * len(mib))(*mib)
    buf = ctypes.create_string_buffer(size)
    n = ctypes.c_size_t(size)
    if _libc.sysctl(name, len(mib), buf, ctypes.byref(n), None, 0) != 0:
        return None
    return buf.raw[:n.value]


_ENV_ENTRY = re.compile(rb"[A-Za-z_][A-Za-z0-9_]*=")


def _has_home(env: list[bytes]) -> bool:
    return any(e.startswith((b"HOME=", b"PATH=")) for e in env)


def parse_procargs(raw: bytes) -> list[bytes] | None:
    """The environment in a macOS KERN_PROCARGS2 buffer: argc, exec path, NUL
    padding, argv[], environ[]. The same source `ps -E` prints, but with every
    boundary kept, so an argument that merely mentions CLAUDE_CONFIG_DIR= can't
    pass for the environment."""
    if len(raw) < 4:
        return None
    argc = int.from_bytes(raw[:4], sys.byteorder)
    rest = raw[4:]
    i = rest.find(b"\0")
    if i < 0:
        return None
    while i < len(rest) and rest[i] == 0:
        i += 1
    toks = rest[i:].split(b"\0")

    def run(start: int) -> list[bytes]:
        out = []
        for t in toks[start:]:
            if not t:
                break
            out.append(t)
        return out

    env = run(argc)
    if _has_home(env):
        return env
    # A process that set its title (Node's process.title) keeps argc, but argv[0]
    # now holds the title and the rest of the old argv area is NULs, so counting
    # argc strings lands in that padding. Skip the title and the padding, and
    # accept what follows only if every entry reads as NAME=value.
    k = 1
    while k < len(toks) and not toks[k]:
        k += 1
    env = run(k) if k > 1 else []
    return env if env and _has_home(env) and all(_ENV_ENTRY.match(e) for e in env) else None


_btime: float | None = None


def process_start(pid: int) -> tuple[str | int, float | None] | None:
    """(start identity, start time in epoch seconds) of a live process, or None.
    The identity is what Claude Code records as ``procStart``: clock ticks after
    boot on Linux, epoch seconds on macOS. Cheap enough to check every poll."""
    global _btime
    if _HAS_PROC:
        try:
            stat = Path(f"/proc/{pid}/stat").read_bytes()
            fields = stat[stat.rfind(b")") + 2:].split()
            ticks = fields[19].decode()
        except (OSError, IndexError, ValueError):
            return None
        if _btime is None:
            try:
                for line in Path("/proc/stat").read_text().splitlines():
                    if line.startswith("btime "):
                        _btime = float(line.split()[1])
            except (OSError, ValueError):
                pass  # e.g. procfs mounted with subset=pid: ticks alone still compare
        try:
            began = _btime + int(ticks) / os.sysconf("SC_CLK_TCK") if _btime is not None else None
        except (ValueError, OSError):
            began = None
        return ticks, began
    if sys.platform == "darwin":
        info = _darwin_sysctl([1, 14, 1, pid], 1024)  # CTL_KERN, KERN_PROC, KERN_PROC_PID
        if not info or len(info) < 8:
            return None
        sec = int.from_bytes(info[:8], sys.byteorder, signed=True)  # kp_proc.p_starttime.tv_sec
        return sec, float(sec)
    return None


def read_env(pid: int) -> dict[str, str] | None:
    """A live process's environment as it was started, or None when it can't be
    read: gone, another user's, or a system binary whose environment is hidden."""
    if _HAS_PROC:
        try:
            entries = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        except OSError:
            return None
    elif sys.platform == "darwin":
        raw = _darwin_sysctl([1, 49, pid], 1 << 20)  # CTL_KERN, KERN_PROCARGS2
        entries = parse_procargs(raw) if raw else None
        if entries is None:
            return None
    else:
        return None
    env = {}
    for e in entries:
        k, sep, v = e.partition(b"=")
        if sep:
            env[os.fsdecode(k)] = os.fsdecode(v)
    return env or None


def owner_dir(env: dict[str, str]) -> Path | None:
    """The config dir Claude Code uses in this environment: CLAUDE_CONFIG_DIR as
    given, else $HOME/.claude, NFC-normalized as Claude Code does. None when that
    can't be pinned down: a relative (or ``~``) value would resolve against the
    session's own launch directory.

    Assumes the config dir is fixed at launch: a CLAUDE_CONFIG_DIR set later
    through a settings file's ``env`` block is not visible here."""
    val = env.get("CLAUDE_CONFIG_DIR")
    if val is None:
        home = env.get("HOME", "")
        if not os.path.isabs(home):
            return None
        val = os.path.join(home, ".claude")
    val = unicodedata.normalize("NFC", val)
    return Path(val) if os.path.isabs(val) else None


def matches_entry(start: str | int | None, began: float | None, d: dict) -> bool:
    """Whether the live process is the one a registry entry was written for. A
    crash can leave an entry behind whose pid the OS later hands to another
    process; that must not inherit the entry (or its realm)."""
    rec = " ".join(str(d.get("procStart") or "").split())
    if rec and start is not None:
        if isinstance(start, str):  # Linux: both are clock ticks after boot
            return start == rec
        try:  # macOS: Claude Code writes `ps -o lstart` in UTC
            return abs(calendar.timegm(time.strptime(rec, "%a %b %d %H:%M:%S %Y")) - start) <= 1
        except ValueError:
            pass  # a format we don't know: fall back to startedAt
    registered = d.get("startedAt")
    if isinstance(registered, (int, float)) and registered > 0 and began is not None:
        return began <= registered / 1000 + 1  # the process predates its entry; 1 s for rounding
    return False


def _dir_id(p: Path, pid: int | None = None) -> tuple[int, int] | None:
    """Filesystem identity of a directory, so two spellings of the same dir (case
    on macOS, symlinks) compare equal. With a pid on Linux the path is looked up
    from that process's root, as the process itself sees it (containers). None
    when it can't be inspected."""
    path = f"/proc/{pid}/root{p}" if pid is not None and _HAS_PROC else str(p)
    try:
        st = os.stat(path)
    except OSError:
        return None
    return st.st_dev, st.st_ino


@dataclass
class TailState:
    ident: tuple = ()  # (st_dev, st_ino) of the file the offset refers to
    offset: int = 0
    ai_title: str = ""
    last_prompt: str = ""
    away_summary: str = ""
    away_summary_at: int = 0
    last_reply: str = ""
    last_reply_at: int = 0
    git_branch: str = ""
    ai_title_at: int = 0  # when this title was (probably) written; Claude Code never refreshes it
    activity: str = ""  # what the last tool call was for: edit | read | run | delegate | plan | tool
    activity_at: int = 0
    first_ts: int = 0  # first timestamp in the transcript
    last_ts: int = 0  # latest timestamp seen while reading
    turn_ended: bool = False  # the last turn is over, background agents still running (see turn_marker)
    appending: bool = False  # a record is half written at the end (judge again next poll)


class TranscriptTail:
    """Incrementally extracts summary fields from one transcript file."""

    def __init__(self, path: Path, ambiguous: bool = False):
        self.path = path
        self.ambiguous = ambiguous  # the session has other transcript copies here: no turn verdict
        self.state = TailState()

    def update(self) -> TailState:
        try:
            f = open(self.path, "rb")
        except FileNotFoundError:
            return self.state
        with f:
            fst = os.fstat(f.fileno())  # stat the file we actually read
            size, ident = fst.st_size, (fst.st_dev, fst.st_ino)
            if ident != self.state.ident or size < self.state.offset:
                # new file or truncated: nothing we extracted before is valid
                self.state = TailState(ident=ident)
            st = self.state
            if not st.first_ts:
                st.first_ts = _first_ts(f)
            start = st.offset
            if start == 0 or size - start > MAX_CATCHUP_BYTES:
                start = max(0, size - FIRST_READ_BYTES)
            if start >= size:
                return st
            f.seek(start)
            chunk = f.read(size - start)
        size = start + len(chunk)  # what we really got, even if the file grew meanwhile
        if start > 0 and start != st.offset:
            # we jumped into the middle of a line; drop the partial first line
            nl = chunk.find(b"\n")
            chunk = chunk[nl + 1 :] if nl >= 0 else b""
            st.turn_ended = False  # what we skipped may have started a turn
        # keep an unterminated last line for the next poll
        end = chunk.rfind(b"\n")
        st.appending = bool(chunk[end + 1 :].strip())
        if end < 0:
            return st
        consumed = chunk[: end + 1]
        leftover = len(chunk) - (end + 1)  # bytes of the unterminated last line
        st.offset = size - leftover  # chunk always ends at `size`
        lines = consumed.split(b"\n")[:-1]
        mark = last_turn_marker(lines)
        if mark is not None:
            st.turn_ended = mark
        for line in lines:
            try:
                self._absorb(line)
            except Exception:  # one malformed record must never stop collection
                continue
        return st

    def _absorb(self, line: bytes) -> None:
        # cheap prefilter: only parse the few record types we care about
        reply = b'"assistant"' in line and (b'"text"' in line or b'"tool_use"' in line)
        if not (reply or b'"ai-title"' in line or b'"last-prompt"' in line or b"away_summary" in line or b'"gitBranch"' in line):
            return
        try:
            d = json.loads(line)
        except (json.JSONDecodeError, UnicodeDecodeError, RecursionError):
            return
        if not isinstance(d, dict):
            return
        t = d.get("type")
        st = self.state
        if d.get("timestamp"):
            st.last_ts = _iso_ms(d["timestamp"]) or st.last_ts
        if t == "ai-title" and d.get("aiTitle"):
            title = str(d["aiTitle"])
            if title != st.ai_title:
                # A change we watched happen dates itself; a title already there
                # when we started reading dates from the transcript's start
                # (Claude Code titles a session once, early, and re-appends it).
                st.ai_title_at = (st.last_ts or st.first_ts) if st.ai_title else st.first_ts
                st.ai_title = title
        elif t == "last-prompt" and d.get("lastPrompt"):
            st.last_prompt = str(d["lastPrompt"])
        elif t == "system" and d.get("subtype") == "away_summary" and d.get("content"):
            st.away_summary = str(d["content"])
            st.away_summary_at = _iso_ms(d.get("timestamp", ""))
        elif t == "assistant" and not d.get("isSidechain"):
            msg = d.get("message")
            parts = msg.get("content") if isinstance(msg, dict) else None
            parts = parts if isinstance(parts, list) else []
            tools = [x.get("name") for x in parts if isinstance(x, dict) and x.get("type") == "tool_use" and isinstance(x.get("name"), str)]
            if tools:
                st.activity = activity_of(str(tools[-1]))
                st.activity_at = _iso_ms(d.get("timestamp", "")) or st.last_ts
            text = "\n".join(x["text"] for x in parts if isinstance(x, dict) and x.get("type") == "text" and isinstance(x.get("text"), str))
            if text.strip():
                # normalized and clipped here, once, the same way redact() would (so a
                # cut is always marked with …)
                st.last_reply = _clip_lines(text, REPLY_MAX)
                st.last_reply_at = _iso_ms(d.get("timestamp", ""))
        if d.get("gitBranch"):
            st.git_branch = str(d["gitBranch"])


def _detail(entry: dict, turn_over: bool) -> str:
    """What a waiting session waits for; "background" for a session whose status
    says busy but whose turn has ended (background agents still running): it is
    at its prompt and takes input."""
    status = entry.get("status")
    if status == "waiting":
        return str(entry.get("waitingFor") or "")
    if status == "busy" and turn_over:
        return "background"
    return ""


def read_account(config_dir: Path) -> dict | None:
    """Which Claude account this config dir is logged into (email + org name).

    Claude Code keeps the login in ``<CLAUDE_CONFIG_DIR>/.claude.json``; for the
    default ``~/.claude`` it lives one level up, in ``~/.claude.json``. Running
    sessions rewrite that file often, so a read can catch it half-written:
    returns ``None`` for "couldn't read", ``{}`` for "readable, not logged in".
    """
    candidates = [config_dir / ".claude.json"]
    if config_dir.resolve() == (Path.home() / ".claude").resolve():
        candidates.append(Path.home() / ".claude.json")
    failed = False
    for p in candidates:
        try:
            oa = (json.loads(p.read_text(encoding="utf-8")) or {}).get("oauthAccount") or {}
        except FileNotFoundError:
            continue
        except (OSError, ValueError, AttributeError):  # ValueError covers JSON + Unicode errors
            failed = True
            continue
        if isinstance(oa, dict) and oa.get("emailAddress"):
            return {"email": str(oa["emailAddress"]), "org": str(oa.get("organizationName") or "")}
    return None if failed else {}


class ClaudeCollector:
    """Keeps per-session transcript tails between polls for one config dir."""

    ACCOUNT_TTL_S = 60

    def __init__(self, config_dir: Path, host: str, profile: str, realm: str):
        self.config_dir = config_dir
        self.host = host
        self.profile = profile
        self.realm = realm
        # registry entry -> (start identity of its live process, id of the config
        # dir it runs with, or None for a stale entry)
        self._owners: dict[tuple, tuple] = {}
        self._unreadable: set[tuple] = set()  # already warned about
        self._tails: dict[str, TranscriptTail] = {}
        self._account: dict = {}
        self._account_at = 0.0

    def account(self) -> dict:
        """Cached read of the profile's login (it changes only on /login).
        A failed read keeps the last good value and retries in a few seconds."""
        now = time.time()
        if now - self._account_at > self.ACCOUNT_TTL_S:
            got = read_account(self.config_dir)
            if got is None:
                self._account_at = now - self.ACCOUNT_TTL_S + 5
            else:
                self._account, self._account_at = got, now
        return self._account

    def _registry(self) -> tuple[list[dict], bool]:
        """(live entries, whether they came from the shared-able registry files)."""
        sdir = self.config_dir / "sessions"
        if not sdir.is_dir():
            return self._via_cli(), False  # `claude agents` is scoped to this config dir
        out = []
        for p in sdir.glob("*.json"):
            try:
                d = json.loads(p.read_text())
            except (OSError, json.JSONDecodeError):
                continue
            pid = d.get("pid")
            if isinstance(pid, int) and pid_alive(pid):
                out.append(d)
        return out, True

    def _via_cli(self) -> list[dict]:
        env = dict(os.environ, CLAUDE_CONFIG_DIR=str(self.config_dir))
        try:
            r = subprocess.run(["claude", "agents", "--json"], env=env, capture_output=True, text=True, timeout=30)
            return [d for d in json.loads(r.stdout or "[]") if isinstance(d, dict)]
        except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
            return []

    def _tail_for(self, session_id: str) -> TailState | None:
        if not session_id:
            return None
        tail = self._tails.get(session_id)
        if tail is None:
            hits = list((self.config_dir / "projects").glob(f"*/{session_id}.jsonl"))
            if not hits:
                return None
            ambiguous = len({os.path.realpath(h) for h in hits}) > 1
            tail = self._tails[session_id] = TranscriptTail(hits[0], ambiguous)
        try:
            return tail.update()
        except Exception:  # an unreadable transcript costs that session its summary, nothing more
            return tail.state

    def turn_over(self, session_id: str) -> bool:
        tail = self._tails.get(session_id)
        st = tail.state if tail else None
        return bool(tail and not tail.ambiguous and st.turn_ended and not st.appending)

    def transcript_path(self, session_id: str) -> str:
        """The transcript file found for a session ("" if none yet)."""
        tail = self._tails.get(session_id)
        return str(tail.path) if tail is not None else ""

    def _unknown(self, key: tuple) -> None:
        if key not in self._unreadable:
            self._unreadable.add(key)
            print(f"wd: can't tell which config dir pid {key[0]} uses; its session is not reported", file=sys.stderr)

    def _owner(self, d: dict) -> tuple[int, int] | None:
        """Identity of the config dir the process behind a registry entry runs
        with. None when that can't be read or the pid now belongs to another
        process; the caller then drops the entry. Profiles can share one registry
        through a symlinked sessions/ dir, and nothing on our side can rule out a
        link from another profile, so an entry is reported only when it provably
        belongs here."""
        pid = d.get("pid")
        if not isinstance(pid, int):
            return None
        key = (pid, str(d.get("procStart") or ""), str(d.get("startedAt") or ""))
        live = process_start(pid)
        if live is None:
            self._unknown(key)
            return None
        hit = self._owners.get(key)
        if hit is not None and hit[0] == live[0]:  # same process as last poll
            return hit[1]
        if not matches_entry(live[0], live[1], d):
            self._owners[key] = (live[0], None)
            return None
        env = read_env(pid)
        owner = owner_dir(env) if env else None
        ident = _dir_id(owner, pid) if owner else None
        if ident is None or process_start(pid) != live:  # not cached: retried next poll
            self._unknown(key)
            return None
        self._owners[key] = (live[0], ident)
        return ident

    def collect(self) -> list[SessionSnap]:
        snaps = []
        live_ids = set()
        acct = self.account()
        registry, check = self._registry()
        home = _dir_id(self.config_dir) if check else None
        for d in registry:
            if check and (home is None or self._owner(d) != home):
                continue  # another profile's session, a stale entry, or one we can't attribute
            sid = str(d.get("sessionId", ""))
            live_ids.add(sid)
            t = self._tail_for(sid)
            snaps.append(
                SessionSnap(
                    realm=self.realm,
                    host=self.host,
                    profile=self.profile,
                    pid=int(d.get("pid", 0)),
                    session_id=sid,
                    name=str(d.get("name", "")),
                    kind=str(d.get("kind", "interactive")),
                    status=str(d.get("status", "unknown")),
                    status_since=int(d.get("statusUpdatedAt") or d.get("updatedAt") or 0),
                    status_detail=_detail(d, self.turn_over(sid)),
                    updated_at=int(d.get("updatedAt") or 0),
                    started_at=int(d.get("startedAt") or 0),
                    version=str(d.get("version", "")),
                    cwd=str(d.get("cwd", "")),
                    tmux=str(d.get("tmux") or ""),
                    bridge_session_id=str(d.get("bridgeSessionId") or ""),
                    git_branch=t.git_branch if t else "",
                    ai_title=t.ai_title if t else "",
                    ai_title_at=t.ai_title_at if t else 0,
                    activity=t.activity if t else "",
                    activity_at=t.activity_at if t else 0,
                    away_summary=t.away_summary if t else "",
                    away_summary_at=t.away_summary_at if t else 0,
                    last_prompt=t.last_prompt if t else "",
                    last_reply=t.last_reply if t else "",
                    last_reply_at=t.last_reply_at if t else 0,
                    account=acct.get("email", ""),
                    account_org=acct.get("org", ""),
                )
            )
        for sid in list(self._tails):  # forget tails of ended sessions
            if sid not in live_ids:
                del self._tails[sid]
        live_pids = {d.get("pid") for d in registry}
        self._owners = {k: v for k, v in self._owners.items() if k[0] in live_pids}
        self._unreadable = {k for k in self._unreadable if k[0] in live_pids}
        return snaps
