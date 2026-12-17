#!/usr/bin/env python3
"""Host test of the paced tap (0.1.6): the plugin (host build) under a fake hassmic whose speaker runs PPM off nominal,
fed by pace-sim (a Soloist-like writer using shim/pace.h).
  run.py PLUGIN SIM PPM SECS OUT [scenario]
scenario: pause at 20 s for 3 s, flush (seek) at 30 s, the plugin stopped (SIGSTOP) 40-44 s, killed at 52 s and a new
one started at 55 s (as hassmic restarts a plugin: the shim must find it again by itself)."""
import os, pickle, signal, subprocess, sys, threading, time
from broker import Broker
plugin, sim, ppm, secs, out = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
scen = len(sys.argv) > 6
pf = out + ".port"
def start(raw):
    b = Broker(plugin, ppm, raw); b.handshake()
    # its output file away from fd 3, which the next Broker takes for its plugin's control socket
    import fcntl; hi = fcntl.fcntl(b.out.fileno(), fcntl.F_DUPFD, 20); b.out.close(); b.out = os.fdopen(hi, "wb")
    threading.Thread(target=b.serveloop, daemon=True).start()
    while b.udp_port is None: time.sleep(0.02)
    open(pf + ".new", "w").write(str(b.udp_port)); os.replace(pf + ".new", pf)
    return b
b = start(out + ".raw")
args = [sim, pf, str(secs)] + (["20", "3", "30"] if scen else [])
s = subprocess.Popen(args, stdout=open(out + ".sim", "w"))
t0 = time.monotonic(); ev = []; b2 = None
def at(t):
    d = t0 + t - time.monotonic()
    if d > 0: time.sleep(d)
if scen:
    at(40); b.p.send_signal(signal.SIGSTOP); ev.append(("stop", time.monotonic()))
    at(44); b.p.send_signal(signal.SIGCONT); ev.append(("cont", time.monotonic()))
    at(52); b.p.kill(); ev.append(("kill", time.monotonic()))
    at(55); b2 = start(out + "-2.raw"); ev.append(("restart", time.monotonic()))
s.wait(); time.sleep(0.3)
for x in (b, b2):
    if x: x.p.terminate(); x.out.close()
pickle.dump((b.reads, b.sockq, b.logs, ev), open(out + ".reads", "wb"))
if b2: pickle.dump((b2.reads, b2.sockq, b2.logs, ev), open(out + "-2.reads", "wb"))
