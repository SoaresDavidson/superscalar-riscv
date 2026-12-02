#!/usr/bin/env python3
"""Interactive status of the LibreLane runs (make librelane-watch).

One line per config (rtl/*/config*.json): its latest run under runs/, the
state, how many steps finished and the step it is in. The list refreshes by
itself. Keys (vim style):

  list of configs                     logs of one run
  j / k, arrows   move                j / k, arrows   move
  gg / G          first / last        gg / G          first / last
  Ctrl-d / Ctrl-u half a page         Ctrl-d / Ctrl-u half a page
  Enter / l       logs of the run     Enter / l       open the log in less
  x               run the config      f               follow the log (less +F)
  s               stop the run        h / Esc / q     back
  r               refresh now
  q               quit

States. A run is live when a LibreLane container is running it: the
container's command names the run (--run-tag) or, for `make librelane`, the
config. Then:

  done      the last line of flow.log says "Flow complete"
  running   a container is running it, whatever error.log says
  FAIL      no container, and error.log has a real error
  ended     no container, no real error, final/ views saved
  stopped   no container and nothing of the above: the run was killed

Some lines of error.log are not failures: the OpenRAM SRAM macros carry GDS
layers that Magic and KLayout do not know ("Unknown layer/datatype", "placed
on top of itself"), and LibreLane logs those as errors at every run with the
macros. They are ignored. Without docker (or with no access to it), the state
falls back to the files alone: FAIL on any error.log line, and stalled? for a
run whose flow.log has been idle for 15 minutes.

x asks for confirmation, then starts `make librelane-run/<config>` in the
background, in its own session: the run goes on if this screen is closed. The
config shows as starting until LibreLane creates its run folder.

s asks for confirmation, then runs `docker stop` on the containers running the
selected config. The run keeps the step folders it finished and shows as
stopped.
"""

import argparse
import curses
import glob
import os
import re
import subprocess
import time

REFRESH_S = 2.0
STALE_S = 15 * 60   # running, but flow.log idle this long: probably dead
STEP_RE = re.compile(r"^(\d+)-(.+)$")


# -----------------------------------------------------------------------------
# Runs on disk
# -----------------------------------------------------------------------------
def latest_run(config):
    base = os.path.splitext(os.path.basename(config))[0]
    runs = glob.glob(os.path.join(os.path.dirname(config), "runs", base + "_*/"))
    return max(runs, key=os.path.getmtime) if runs else None


def step_dirs(run):
    steps = []
    for name in os.listdir(run):
        m = STEP_RE.match(name)
        if m and os.path.isdir(os.path.join(run, name)):
            steps.append((int(m.group(1)), m.group(2), os.path.join(run, name)))
    return sorted(steps)


def last_line(path):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 4096))
            lines = f.read().decode(errors="replace").strip().splitlines()
            return lines[-1] if lines else ""
    except OSError:
        return ""


# Lines LibreLane writes to error.log that do not fail the flow.
BENIGN_ERR = ("Unknown layer/datatype", "placed on top of itself")


def has_real_error(err):
    try:
        with open(err, errors="replace") as f:
            return any(line.strip() and not any(b in line for b in BENIGN_ERR)
                       for line in f)
    except OSError:
        return False


def live_runs():
    """Run tags and config paths of the running LibreLane containers, each
    mapped to the IDs of the containers, or None when docker cannot be asked."""
    try:
        out = subprocess.run(
            ["docker", "ps", "--no-trunc", "--format", "{{.ID}} {{.Command}}"],
            capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0:
        return None
    tags, configs = {}, {}
    for line in out.stdout.splitlines():
        cid, _, cmd = line.partition(" ")
        words = cmd.strip('"').split()
        if not words or words[0] != "librelane":
            continue
        if "--run-tag" in words[:-1]:
            tags.setdefault(words[words.index("--run-tag") + 1], set()).add(cid)
        for w in words:
            if w.startswith("/work/") and w.endswith(".json"):
                configs.setdefault(w[len("/work/"):], set()).add(cid)
    return tags, configs


def live_containers(config, run, live):
    """IDs of the containers running this config's latest run."""
    tags, configs = live
    ids = set(tags.get(os.path.basename(os.path.normpath(run)), ()))
    cfg = os.path.abspath(config)
    for c, cids in configs.items():
        if cfg.endswith("/" + c):
            ids |= cids
    return ids


def is_live(config, run, live):
    return bool(live_containers(config, run, live))


def run_state(config, total, live=None):
    run = latest_run(config)
    if run is None:
        return {"config": config, "run": None, "state": "not run", "n": 0,
                "total": total, "step": "-", "age": None}
    steps = step_dirs(run)
    flow = os.path.join(run, "flow.log")
    err = os.path.join(run, "error.log")
    final = os.path.exists(os.path.join(run, "final", "metrics.json"))
    age = time.time() - os.path.getmtime(flow) if os.path.exists(flow) else None
    if "Flow complete" in last_line(flow):
        state = "done"
    elif live is not None:
        if is_live(config, run, live):
            state = "running"
        elif has_real_error(err):
            state = "FAIL"
        else:
            state = "ended" if final else "stopped"
    else:   # no docker: the files alone
        if os.path.exists(err) and os.path.getsize(err) > 0:
            state = "FAIL"
        elif final:
            state = "ended"
        elif age is not None and age > STALE_S:
            state = "stalled?"
        else:
            state = "running"
    return {"config": config, "run": run, "state": state, "n": len(steps),
            "total": total, "step": steps[-1][1] if steps else "-", "age": age}


def run_logs(run):
    """The logs of a run: the flow's own, then one per step."""
    items = []
    for name in ("flow.log", "error.log", "warning.log"):
        path = os.path.join(run, name)
        if os.path.exists(path):
            size = os.path.getsize(path)
            items.append((name, path, "empty" if size == 0 else human_size(size)))
    for num, name, d in step_dirs(run):
        logs = sorted(glob.glob(os.path.join(d, "*.log")))
        items.append((f"{num:02d}-{name}", logs[0] if logs else None,
                      "" if logs else "no log"))
    return items


def human_size(n):
    for unit in ("B", "K", "M", "G"):
        if n < 1024:
            return f"{n:.0f}{unit}"
        n /= 1024
    return f"{n:.0f}T"


def human_age(s):
    if s is None:
        return "-"
    s = int(s)
    if s < 60:
        return f"{s}s"
    if s < 3600:
        return f"{s // 60}m"
    if s < 86400:
        return f"{s // 3600}h{(s % 3600) // 60:02d}"
    return f"{s // 86400}d"


# -----------------------------------------------------------------------------
# Screen
# -----------------------------------------------------------------------------
C_CONFIG, C_DONE, C_FAIL, C_RUN, C_STALE, C_NONE, C_STEPS, C_STEP, C_AGE, \
    C_HEAD, C_HELP, C_BAR = range(1, 13)

STATE_COLOR = {"done": C_DONE, "ended": C_DONE, "FAIL": C_FAIL,
               "running": C_RUN, "starting": C_STEPS, "stalled?": C_STALE,
               "stopped": C_STALE, "not run": C_NONE}


def init_colors():
    curses.start_color()
    curses.use_default_colors()
    pairs = {
        C_CONFIG: curses.COLOR_CYAN, C_DONE: curses.COLOR_GREEN,
        C_FAIL: curses.COLOR_RED, C_RUN: curses.COLOR_YELLOW,
        C_STALE: curses.COLOR_MAGENTA, C_NONE: -1, C_STEPS: curses.COLOR_BLUE,
        C_STEP: curses.COLOR_WHITE, C_AGE: -1, C_HEAD: curses.COLOR_CYAN,
        C_HELP: -1, C_BAR: curses.COLOR_BLUE,
    }
    for pair, fg in pairs.items():
        curses.init_pair(pair, fg, -1)


def put(win, y, x, text, attr=0, width=None):
    h, w = win.getmaxyx()
    if y >= h or x >= w:
        return
    room = w - x - (1 if y == h - 1 else 0)
    if width is not None:
        text = text[:width].ljust(width)
    try:
        win.addstr(y, x, text[:max(0, room)], attr)
    except curses.error:
        pass


class ListNav:
    """Cursor over a list, with the vim moves shared by both views."""

    def __init__(self):
        self.sel = 0
        self.top = 0
        self.pending_g = False

    def key(self, ch, count, page):
        if count == 0:
            self.sel = 0
            return True
        if ch == ord("g"):
            if self.pending_g:
                self.sel = 0
            self.pending_g = not self.pending_g
            return True
        self.pending_g = False
        if ch in (ord("j"), curses.KEY_DOWN):
            self.sel += 1
        elif ch in (ord("k"), curses.KEY_UP):
            self.sel -= 1
        elif ch == ord("G"):
            self.sel = count - 1
        elif ch == 4:     # Ctrl-d
            self.sel += max(1, page // 2)
        elif ch == 21:    # Ctrl-u
            self.sel -= max(1, page // 2)
        else:
            return False
        self.sel = max(0, min(count - 1, self.sel))
        return True

    def window(self, count, page):
        self.sel = max(0, min(count - 1, self.sel)) if count else 0
        if self.sel < self.top:
            self.top = self.sel
        elif self.sel >= self.top + page:
            self.top = self.sel - page + 1
        self.top = max(0, min(self.top, max(0, count - page)))
        return self.top


def open_in_less(scr, path, follow=False):
    curses.def_prog_mode()
    curses.endwin()
    args = ["less", "-R", "+F" if follow else "+G", path]
    try:
        subprocess.call(args)
    except FileNotFoundError:
        subprocess.call(["more", path])
    curses.reset_prog_mode()
    scr.refresh()


def draw_list(scr, rows, nav, msg):
    scr.erase()
    h, w = scr.getmaxyx()
    cw = max([len("CONFIG")] + [len(r["config"]) for r in rows]) + 2
    put(scr, 0, 0, "LibreLane runs", curses.color_pair(C_HEAD) | curses.A_BOLD)
    put(scr, 0, 16, time.strftime("%H:%M:%S"), curses.A_DIM)
    x = 0
    heads = [("CONFIG", cw), ("STATE", 10), ("STEPS", 22), ("AGE", 7), ("CURRENT STEP", 0)]
    for title, width in heads:
        put(scr, 1, x, title, curses.A_BOLD | curses.A_UNDERLINE)
        x += width
    page = max(1, h - 4)
    top = nav.window(len(rows), page)
    for i, r in enumerate(rows[top:top + page]):
        y = 2 + i
        sel = (top + i) == nav.sel
        rev = curses.A_REVERSE if sel else 0
        if sel:
            put(scr, y, 0, " " * (w - 1), rev)
        x = 0
        put(scr, y, x, r["config"], curses.color_pair(C_CONFIG) | rev, cw)
        x += cw
        st_attr = curses.color_pair(STATE_COLOR[r["state"]]) | curses.A_BOLD | rev
        if r["state"] == "not run":
            st_attr = curses.A_DIM | rev
        put(scr, y, x, r["state"], st_attr, 10)
        x += 10
        frac = r["n"] / r["total"] if r["total"] else 0
        bar = "█" * round(10 * frac) + "·" * (10 - round(10 * frac))
        put(scr, y, x, bar, curses.color_pair(C_BAR) | rev)
        put(scr, y, x + 11, f"{r['n']:3d}/{r['total']}", curses.color_pair(C_STEPS) | rev, 11)
        x += 22
        age_attr = curses.color_pair(C_STALE) if r["state"] in ("stalled?", "stopped") else curses.A_DIM
        put(scr, y, x, human_age(r["age"]), age_attr | rev, 7)
        x += 7
        put(scr, y, x, r["step"], curses.color_pair(C_STEP) | rev)
    help_ = "j/k move  gg/G ends  C-d/C-u page  Enter/l logs  x run  s stop  r refresh  q quit"
    put(scr, h - 1, 0, msg or help_, curses.A_DIM)
    scr.refresh()


def draw_logs(scr, row, items, nav, msg):
    scr.erase()
    h, w = scr.getmaxyx()
    put(scr, 0, 0, row["config"], curses.color_pair(C_CONFIG) | curses.A_BOLD)
    put(scr, 0, len(row["config"]) + 2, row["state"],
        curses.color_pair(STATE_COLOR[row["state"]]) | curses.A_BOLD)
    put(scr, 1, 0, os.path.relpath(row["run"]), curses.A_DIM)
    page = max(1, h - 4)
    top = nav.window(len(items), page)
    last_step = max((i for i, it in enumerate(items) if STEP_RE.match(it[0])), default=-1)
    for i, (name, path, note) in enumerate(items[top:top + page]):
        y = 2 + i
        idx = top + i
        sel = idx == nav.sel
        rev = curses.A_REVERSE if sel else 0
        if sel:
            put(scr, y, 0, " " * (w - 1), rev)
        if name == "error.log" and note != "empty":
            attr = curses.color_pair(C_FAIL) | curses.A_BOLD
        elif name == "warning.log" and note != "empty":
            attr = curses.color_pair(C_RUN)
        elif STEP_RE.match(name):
            attr = curses.color_pair(C_STEP)
            if idx == last_step:
                attr = curses.color_pair(STATE_COLOR[row["state"]]) | curses.A_BOLD
        else:
            attr = curses.color_pair(C_CONFIG)
        put(scr, y, 0, name, attr | rev, 40)
        put(scr, y, 40, note, curses.A_DIM | rev)
    help_ = "j/k move  gg/G ends  Enter/l open  f follow  h/Esc back  q quit"
    put(scr, h - 1, 0, msg or help_, curses.A_DIM)
    scr.refresh()


def start_run(config):
    """make librelane-run/<config>, detached: it outlives this screen."""
    return subprocess.Popen(
        ["make", "-s", f"librelane-run/{config}"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True)


def stop_run(ids):
    """docker stop, detached: it can take seconds and must not freeze the
    screen."""
    return subprocess.Popen(
        ["docker", "stop", *sorted(ids)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True)


def apply_jobs(rows, jobs):
    """Marks the configs started here; reports the ones whose make ended."""
    done = []
    for row in rows:
        job = jobs.get(row["config"])
        if job is None:
            continue
        proc, t0 = job
        new_run = row["run"] and os.path.getmtime(row["run"]) >= t0
        if proc.poll() is None:
            if not new_run:
                row["state"] = "starting"
        else:
            done.append(f"{row['config']}: make {'OK' if proc.returncode == 0 else 'FAILED'}")
            del jobs[row["config"]]
    return "  ".join(done)


def main(scr, configs, total):
    curses.curs_set(0)
    init_colors()
    scr.timeout(250)
    list_nav, log_nav = ListNav(), ListNav()
    view, cur = "list", None
    rows, last_scan, msg = [], 0.0, ""
    jobs = {}          # config -> (make process, start time)
    confirm = None     # (action, config, container IDs) waiting for y/n
    while True:
        now = time.time()
        if now - last_scan >= REFRESH_S:
            live = live_runs()
            rows = [run_state(c, total, live) for c in configs]
            msg = apply_jobs(rows, jobs) or msg
            last_scan = now
        h, _ = scr.getmaxyx()
        page = max(1, h - 4)
        if view == "list":
            draw_list(scr, rows, list_nav, msg)
        else:
            cur = next((r for r in rows if r["config"] == cur["config"]), cur)
            items = run_logs(cur["run"]) if cur["run"] and os.path.isdir(cur["run"]) else []
            draw_logs(scr, cur, items, log_nav, msg)
        ch = scr.getch()
        if ch == -1:
            continue
        msg = ""
        if confirm is not None:
            action, config, ids = confirm
            if ch in (ord("y"), ord("Y")):
                if action == "run":
                    jobs[config] = (start_run(config), time.time())
                    msg = f"started {config}"
                else:
                    stop_run(ids)
                    msg = f"stopping {config}"
                last_scan = 0.0
            else:
                msg = "cancelled"
            confirm = None
            continue
        if view == "list":
            if ch == ord("x") and rows:
                row = rows[list_nav.sel]
                busy = row["state"] in ("running", "starting")
                confirm = ("run", row["config"], None)
                msg = (f"{row['config']} looks busy ({row['state']}); run it again anyway? [y/N]"
                       if busy else f"run {row['config']}? [y/N]")
                continue
            if ch == ord("s") and rows:
                row = rows[list_nav.sel]
                live = live_runs()
                ids = (live_containers(row["config"], row["run"], live)
                       if live is not None and row["run"] else set())
                if live is None:
                    msg = "docker is not reachable: cannot stop"
                elif not ids:
                    msg = f"{row['config']} has no running container"
                else:
                    confirm = ("stop", row["config"], ids)
                    msg = f"stop {row['config']} ({len(ids)} container)? [y/N]"
                continue
            if ch == ord("q"):
                return
            if ch == ord("r"):
                last_scan = 0.0
            elif ch in (10, 13, curses.KEY_ENTER, ord("l"), curses.KEY_RIGHT):
                if rows and rows[list_nav.sel]["run"]:
                    cur, view = rows[list_nav.sel], "logs"
                    log_nav = ListNav()
                else:
                    msg = "this config has no run yet"
            else:
                list_nav.key(ch, len(rows), page)
        else:
            if ch in (ord("h"), 27, ord("q"), curses.KEY_LEFT):
                view = "list"
            elif ch in (10, 13, curses.KEY_ENTER, ord("l"), curses.KEY_RIGHT, ord("f")):
                if items:
                    name, path, _ = items[log_nav.sel]
                    if path:
                        open_in_less(scr, path, follow=(ch == ord("f")))
                    else:
                        msg = f"{name} has no log file"
            else:
                log_nav.key(ch, len(items), page)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("configs", nargs="*",
                    help="LibreLane configs (default: rtl/*/config*.json)")
    ap.add_argument("--steps", type=int, default=74,
                    help="steps in the flow, for the progress column")
    a = ap.parse_args()
    cfgs = a.configs or sorted(glob.glob("rtl/*/config*.json"))
    if not cfgs:
        raise SystemExit("no LibreLane config found (rtl/*/config*.json)")
    os.environ.setdefault("ESCDELAY", "25")
    curses.wrapper(main, cfgs, a.steps)
