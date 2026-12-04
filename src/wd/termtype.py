"""``wd type``: type a message into a Claude Code session that runs in tmux on
this machine, exactly as if it were typed there (Return included).

It is the far end of Switchboard's "send to a session on another machine": the
app runs ``ssh <host> wd type --pid P --session S`` with the message on stdin.
Everything is checked here, next to the session, right before typing:

* the pid still belongs to that session (its ``sessions/<pid>.json``);
* it is idle -- at a permission or question prompt the Return would pick an
  option, so a busy or waiting session is reported as "try again later". A
  status of busy whose transcript shows the turn has ended counts as idle:
  Claude Code keeps saying busy while background agents run, but its prompt
  takes input;
* it owns the foreground of its terminal -- a suspended session would hand the
  text to the shell;
* the tmux pane that will receive the text is that process's terminal.

The text is staged in a tmux buffer, the checks run again, and then one tmux
command pastes it (a bracketed paste, so line breaks don't each send) and
presses Enter. Deliveries to the same session are serialized.
"""

from __future__ import annotations

import fcntl
import glob
import json
import os
import shutil
import subprocess
import tempfile
import uuid
from contextlib import contextmanager
from pathlib import Path

OK, ERROR, REFUSED, RETRY = 0, 1, 2, 3
_TMUX_DIRS = ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin")  # ssh's PATH is often bare


def payload(text: str) -> str:
    """The text to paste: only characters that would steer the terminal are
    removed (C0/C1 controls other than tab and newline, DEL). Empty if blank."""
    t = text.replace("\r\n", "\n").replace("\r", "\n")
    t = "".join(c for c in t if c in "\n\t" or not (ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F))
    return t if t.strip() else ""


def find_status(config_dirs: list[Path], pid: int, session_id: str) -> dict | None:
    """The session's own status file, only if it still describes `session_id`.
    Profiles can share a sessions/ folder (symlinks) or hold a stale copy: the
    entry the live process keeps updating -- the newest -- is the one that counts."""
    seen: set[str] = set()
    found: list[dict] = []
    dirs = [str(d) for d in config_dirs] + glob.glob(os.path.expanduser("~/.claude*"))
    for d in dirs:
        f = os.path.realpath(os.path.join(os.path.expanduser(d), "sessions", f"{pid}.json"))
        if f in seen:
            continue
        seen.add(f)
        try:
            data = json.loads(Path(f).read_text())
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and data.get("sessionId") == session_id and _same_process(pid, data):
            found.append(data)
    if not found:
        return None
    stamp = lambda e: max(int(e.get("statusUpdatedAt") or 0), int(e.get("updatedAt") or 0))  # noqa: E731
    found.sort(key=stamp, reverse=True)
    if len(found) > 1 and stamp(found[0]) == stamp(found[1]) and found[0].get("status") != found[1].get("status"):
        return None  # two equally fresh entries that disagree: don't guess
    return found[0]


def _same_process(pid: int, entry: dict) -> bool:
    """The live process is the one the entry was written for (a crashed session
    can leave an entry whose pid the OS hands to another process)."""
    from wd.collect.claude import matches_entry, process_start

    started = process_start(pid)
    return started is not None and matches_entry(started[0], started[1], entry)


def _transcript(config_dirs: list[Path], session_id: str) -> Path | None:
    """The live copy of the session's transcript: profiles can hold old copies of
    the same session; the running process keeps appending to its own."""
    dirs = [str(d) for d in config_dirs] + glob.glob(os.path.expanduser("~/.claude*"))
    hits = {os.path.realpath(h) for d in dirs
            for h in glob.glob(os.path.join(os.path.expanduser(d), "projects", "*", f"{session_id}.jsonl"))}
    best = None
    for h in hits:
        try:
            m = os.stat(h).st_mtime
        except OSError:
            continue
        if best is None or m > best[0]:
            best = (m, h)
    return Path(best[1]) if best else None


def turn_over(config_dirs: list[Path], session_id: str) -> bool:
    """The session's last turn has ended (only background work is left)."""
    from wd.collect.claude import turn_ended

    path = _transcript(config_dirs, session_id)
    return path is not None and turn_ended(path)


def tty_of(pid: int) -> str:
    """'ttys003' / 'pts/3' (as ps prints it), or '' when there's none."""
    try:
        out = subprocess.run(["ps", "-o", "tty=", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""
    return "" if out in ("", "?", "??") else out


@contextmanager
def _lock(pid: int):
    path = Path(tempfile.gettempdir()) / f"wd-type-{os.getuid()}-{pid}.lock"
    with open(path, "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def foreground(pid: int) -> bool:
    """True when the process's group is its terminal's foreground group."""
    try:
        out = subprocess.run(["ps", "-o", "pgid=,tpgid=", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    ids = out.split()
    return len(ids) == 2 and ids[0] == ids[1]


def pane_of(tmux_field: str) -> str:
    """'main:@1.%1' -> '%1' (the pane id); anything else is used as given."""
    tail = tmux_field.rsplit(".", 1)[-1]
    return tail if tail.startswith("%") else tmux_field


def tmux_bin() -> str | None:
    return shutil.which("tmux") or next((p for d in _TMUX_DIRS if os.access(p := f"{d}/tmux", os.X_OK)), None)


def _ready(config_dirs, pid, session_id, is_foreground, turn_done=turn_over) -> tuple[int, str, dict | None]:
    st = find_status(config_dirs, pid, session_id)
    if st is None:
        return REFUSED, "這個 session 已經結束或換了，沒有送出。", None
    status = str(st.get("status") or "")
    if status == "busy" and turn_done(config_dirs, session_id):
        # the turn is over, only background agents run; the status is read again
        # after the transcript, so a prompt that appeared meanwhile still counts
        st = find_status(config_dirs, pid, session_id)
        if st is None:
            return REFUSED, "這個 session 已經結束或換了，沒有送出。", None
        status = str(st.get("status") or "")
        if status == "busy":
            status = "idle"
    if status == "waiting":
        return RETRY, "它正在等你回覆權限或問題。", None
    if status == "busy":
        return RETRY, "它正在工作。", None
    if status not in ("idle", "shell"):  # "shell": at its prompt, a background command still running
        return REFUSED, f"它現在不在等輸入（{status or '狀態不明'}），沒有送出。", None
    if not str(st.get("tmux") or ""):
        return REFUSED, "它不在 tmux 裡；其他機器上只能對 tmux 裡的 session 打字。", None
    if not is_foreground(pid):
        return REFUSED, "它現在不在 tmux 窗格的前景（可能被暫停了），沒有送出。", None
    return OK, "", st


def _tmux(cmd: list[str], data: str | None = None) -> tuple[bool, str]:
    try:
        r = subprocess.run(cmd, input=data, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as e:
        return False, str(e)
    return r.returncode == 0, (r.stdout if r.returncode == 0 else (r.stderr or r.stdout)).strip()


def type_into(config_dirs: list[Path], pid: int, session_id: str, text: str,
              tmux: str | None = None, is_foreground=foreground, tty=tty_of, turn_done=turn_over) -> tuple[int, str]:
    msg = payload(text)
    if not msg:
        return REFUSED, "沒有要送的內容。"
    with _lock(pid):
        code, why, st = _ready(config_dirs, pid, session_id, is_foreground, turn_done)
        if code != OK:
            return code, why
        exe = tmux or tmux_bin()
        if not exe:
            return ERROR, "這台機器找不到 tmux。"
        # the pane that gets the text must be the session's own terminal (a pane
        # index can move and a pane id is only unique within one tmux server):
        # resolve it once to a pane id and use only that from here on
        ok, info = _tmux([exe, "display-message", "-p", "-t", pane_of(str(st.get("tmux"))), "#{pane_id} #{pane_tty}"])
        pane, _, pane_tty = info.partition(" ")
        own = tty(pid)
        if not ok or not pane.startswith("%") or not own or os.path.basename(pane_tty) != os.path.basename(own):
            return REFUSED, "找不到它所在的 tmux 窗格（可能在另一個 tmux 伺服器），沒有送出。"
        buf = f"wd-type-{uuid.uuid4().hex[:8]}"
        ok, err = _tmux([exe, "load-buffer", "-b", buf, "-"], msg)
        if not ok:
            _tmux([exe, "delete-buffer", "-b", buf])
            return ERROR, f"tmux 失敗：{err[:200]}"
        try:
            # staging took a moment: check again right before typing
            code, why, _ = _ready(config_dirs, pid, session_id, is_foreground, turn_done)
            if code != OK:
                return code, why
            # paste (bracketed, LF kept) and Enter in one tmux command: nothing can come between them
            ok, err = _tmux([exe, "paste-buffer", "-p", "-r", "-d", "-b", buf, "-t", pane, ";", "send-keys", "-t", pane, "Enter"])
            if not ok:
                return ERROR, f"tmux 失敗：{err[:200]}"
        finally:
            _tmux([exe, "delete-buffer", "-b", buf])  # gone already after a paste; never leave the text behind
    return OK, "已送出"
