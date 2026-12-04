#!/usr/bin/env python3
"""Runs the same scenario against the Swift app or the Electron app.

  T3_BENCH_THREAD=<thread id> bench.py swift|electron

Scenario: fresh launch → open the large thread → settle 20s → idle 60s →
open 20 threads, 2s each → idle 20s. Only client processes are measured;
Electron's bundled backend server is excluded.
"""
import json
import os
import signal
import subprocess
import sys
import time

APP = sys.argv[1]
TMP = "/tmp/t3seed"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "../../.."))
BIG = os.environ["T3_BENCH_THREAD"]  # the largest thread in the seeded data
CYCLE = open(f"{TMP}/cycle-ids").read().strip()
MEASURE = [sys.executable, os.path.join(HERE, "measure.py")]


def measure(label, pids, seconds):
    out = subprocess.run(MEASURE + [label, ",".join(map(str, pids)), str(seconds)], capture_output=True, text=True)
    result = json.loads(out.stdout)
    result["app"] = APP
    print(json.dumps(result), flush=True)
    return result


def children(pid):
    out = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split()
    return [int(p) for p in out]


def pair_url():
    out = subprocess.run(
        ["node", "apps/server/src/bin.ts", "pair", "--label", "bench", "--ttl", "10m"],
        cwd=ROOT, capture_output=True, text=True,
    ).stdout
    import re
    return re.search(r"https?://\S+#token=[A-Z0-9]+", out).group(0).replace(":6409", ":14449")


def cdp(expression):
    return subprocess.run(["node", f"{TMP}/cdp.mjs", expression], capture_output=True, text=True).stdout.strip()


env = dict(os.environ)
env.pop("ELECTRON_RUN_AS_NODE", None)
launched = time.time()

PAIRING = pair_url() if APP == "swift" else None
if APP == "swift":
    launched = time.time()
    env.update(
        T3_PAIRING_URL=PAIRING, T3_OPEN_THREAD=BIG, T3_CYCLE_THREADS=CYCLE, T3_TRACE="1",
    )
    log = open(f"{TMP}/bench-swift.log", "w")
    proc = subprocess.Popen([os.path.join(HERE, "../.build/release/T3App")], env=env, stderr=log, stdout=log)
    while "thread live" not in open(f"{TMP}/bench-swift.log").read():
        time.sleep(0.05)
    print(json.dumps({"app": APP, "label": "launch-to-thread-live", "seconds": round(time.time() - launched, 2)}), flush=True)
    client = [proc.pid]
    trigger = lambda: os.kill(proc.pid, signal.SIGUSR1)
else:
    env.update(HOME=f"{TMP}/fakehome", T3CODE_HOME=f"{TMP}/desktop-home", T3CODE_DISABLE_AUTO_UPDATE="1")
    desktop = os.path.join(ROOT, "apps/desktop")
    proc = subprocess.Popen(
        ["./.electron-runtime/T3 Code (Beta).app/Contents/MacOS/Electron", "dist-electron/main.cjs", "--remote-debugging-port=9333"],
        cwd=desktop, env=env, stdout=open(f"{TMP}/bench-electron.log", "w"), stderr=subprocess.STDOUT,
    )
    environment_id = open(f"{TMP}/desktop-home/userdata/environment-id").read().strip()
    # The renderer is ready once the router has mounted; then route in-app.
    while cdp("typeof document !== 'undefined' && !!document.querySelector('nav, aside')") != "true":
        time.sleep(0.1)
    cdp(f"location.hash = '/{environment_id}/{BIG}'; 1")
    while cdp("document.body.innerText.includes('Ask anything')") != "true":
        time.sleep(0.05)
    print(json.dumps({"app": APP, "label": "launch-to-thread-shown", "seconds": round(time.time() - launched, 2)}), flush=True)
    backend = [p for p in children(proc.pid) if "bin.mjs" in subprocess.run(["ps", "-o", "command=", "-p", str(p)], capture_output=True, text=True).stdout]
    client = [proc.pid] + [p for p in children(proc.pid) if p not in backend]
    ids = CYCLE.split(",")
    script = ";".join(
        f"setTimeout(() => {{ location.hash = '/{environment_id}/{tid}' }}, {i * 2000})" for i, tid in enumerate(ids)
    )
    trigger = lambda: cdp(script + "; 1")

time.sleep(20)
measure("idle-60s", client, 60)
trigger()
measure("cycle-20-threads", client, 44)
measure("idle-after-cycle-20s", client, 20)
proc.terminate()
proc.wait(timeout=30)
