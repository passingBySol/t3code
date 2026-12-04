#!/usr/bin/env python3
"""Energy comparison: Swift app vs Electron app on one streaming thread.

Both clients watch the same thread on Electron's bundled server, which uses
the fake Codex (harness/fake-codex.mjs), so the stream is identical and free.
`top`'s POWER column is the per-process Energy Impact that Activity Monitor
shows; IDLEW is wakeups from idle per second.

  energy.py [--swift-only|--electron-only]
"""
import json
import os
import re
import subprocess
import sys
import threading
import time

TMP = "/tmp/t3seed"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "../../.."))
EMBEDDED = "http://127.0.0.1:3774"
THREAD = open(f"{TMP}/stream-thread").read().strip()


def run(*args, **kwargs):
    return subprocess.run(list(args), capture_output=True, text=True, **kwargs).stdout


def children(pid):
    return [int(p) for p in run("pgrep", "-P", str(pid)).split()]


def electron_client_pids():
    main = int(open(f"{TMP}/electron.pid").read())
    return [main] + [p for p in children(main) if "bin.mjs" not in run("ps", "-o", "command=", "-p", str(p))]


def pair_embedded():
    out = run("node", "apps/server/src/bin.ts", "pair", "--base-dir", f"{TMP}/desktop-home", "--label", "energy", "--ttl", "10m", cwd=ROOT)
    return re.search(r"https?://\S+#token=[A-Z0-9]+", out).group(0)


def sample(groups, seconds):
    """Mean POWER, CPU% and idle wakeups/s per group over `seconds` of 1 s samples."""
    out = run("top", "-l", str(int(seconds) + 1), "-s", "1", "-stats", "pid,cpu,idlew,power,command", "-n", "1500")
    blocks = out.split("PID ")[2:]  # the first block is since-boot, not a 1 s delta
    totals = {name: [0.0, 0.0, 0.0] for name in groups}
    for block in blocks:
        for line in block.splitlines()[1:]:
            parts = line.split()
            if len(parts) < 5 or not parts[0].isdigit():
                continue
            pid = int(parts[0])
            cpu, idlew, power = float(parts[1]), float(parts[2].rstrip("+")), float(parts[3])
            for name, pids in groups.items():
                if (pid in pids) if pids else (" ".join(parts[4:]).startswith("WindowServer")):
                    totals[name][0] += power
                    totals[name][1] += cpu
                    totals[name][2] += idlew
    n = max(len(blocks), 1)
    return {name: {"power": round(v[0] / n, 2), "cpu%": round(v[1] / n, 2), "wakeups/s": round(v[2] / n, 1)} for name, v in totals.items()}


env = dict(os.environ, T3_SERVER=EMBEDDED, T3_BEARER=open(f"{TMP}/emb-bearer").read().strip())
environment_id = open(f"{TMP}/desktop-home/userdata/environment-id").read().strip()
only = next((a for a in sys.argv[1:] if a.endswith("-only")), None)


def fresh_thread():
    return run("node", os.path.join(HERE, "stream-setup.ts"), "create", env=env).strip().splitlines()[-1]


def scenario(name, pids, thread, check_visible):
    results = {}
    time.sleep(15)
    results["idle"] = sample({name: pids}, 60)[name]
    threading.Timer(1.0, lambda: run("node", os.path.join(HERE, "stream-setup.ts"), "send", thread, env=env)).start()
    results["streaming"] = sample({name: pids}, 48)[name]
    results["visible"] = check_visible()
    results["after"] = sample({name: pids}, 30)[name]
    for phase in ("idle", "streaming", "after"):
        print(json.dumps({"app": name, "phase": phase, **results[phase], "visible": results["visible"]}), flush=True)


if only != "--electron-only":
    thread = fresh_thread()
    run("node", f"{TMP}/cdp.mjs", "location.hash = '/settings/general'; 1")
    log = f"{TMP}/energy-swift.log"
    swift = subprocess.Popen(
        [os.path.join(HERE, "../.build/release/T3App")],
        env=dict(
            os.environ, T3_PAIRING_URL=pair_embedded(), T3_OPEN_THREAD=thread, T3_TRACE="1",
            **({"T3_HIDE_AFTER": "10"} if "--hidden" in sys.argv else {}),
        ),
        stdout=open(log, "w"), stderr=subprocess.STDOUT,
    )
    last_visibility = lambda: ([l for l in open(log) if "window " in l] or ["window visible"])[-1].strip().split()[-1]
    scenario("swift", [swift.pid], thread, last_visibility)
    swift.terminate()
    swift.wait()

if only != "--swift-only":
    thread = fresh_thread()
    run("node", f"{TMP}/cdp.mjs", f"location.hash = '/{environment_id}/{thread}'; 1")
    scenario(
        "electron", electron_client_pids(), thread,
        lambda: run("node", f"{TMP}/cdp.mjs", "document.visibilityState").strip().strip('"'),
    )
