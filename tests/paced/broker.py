#!/usr/bin/env python3
"""(copied from the 0.1.5 drift test; 0.1.6: the music socket holds 32 kB, as hassmic's)
Minimal hassmic broker for the soloist plugin (host x86 build): handshake, UDP port, storage, a music stream read
at a sink rate (SINK_PPM off nominal, 40 ms reads like hassmic), MUSIC_POS 5/s.  Records the sink output with times."""
import array, json, os, socket, struct, subprocess, sys, threading, time

def pkt(t, id_, body=b""): return struct.pack("<HHI", t, 0, id_) + body
def s(x): b = x.encode(); return struct.pack("<H", len(b)) + b

class Broker:
    def __init__(self, plugin, sink_ppm=0.0, out="out.raw"):
        self.sink_rate = 44100 * (1 + sink_ppm * 1e-6)
        a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        if 3 in (a.fileno(), b.fileno()):
            import fcntl
            a = socket.socket(fileno=fcntl.fcntl(a.fileno(), fcntl.F_DUPFD, 10)); b = socket.socket(fileno=fcntl.fcntl(b.fileno(), fcntl.F_DUPFD, 10))
        self.ctl = a
        self.logs = []
        os.dup2(b.fileno(), 3)          # the plugin's control socket is fd 3 (inherited)
        if b.fileno() != 3: b.close()
        self.p = subprocess.Popen([plugin], pass_fds=(3,), stderr=subprocess.PIPE, env=dict(os.environ, HASSMIC_PLUGIN="1"))
        os.close(3)
        threading.Thread(target=self.errloop, daemon=True).start()
        self.udp_port = None; self.music = None; self.store = {}
        self.out = open(out, "wb"); self.reads = []   # (t, frames_total)
        self.sockq = []  # (t, bytes in the stream socket, not yet read by the sink)
        self.played = 0; self.written = 0; self.t_lock = threading.Lock()
        self.state = None

    def errloop(self):
        for l in self.p.stderr:
            l = l.decode(errors="replace").rstrip(); self.logs.append((time.monotonic(), l)); print("  [plugin]", l, flush=True)

    def send(self, t, id_, body=b"", fd=None):
        data = pkt(t, id_, body)
        if fd is None: self.ctl.send(data)
        else: self.ctl.sendmsg([data], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])

    def handshake(self):
        scopes = ["core", "storage", "net.udp", "audio.music", "audio.volume", "ha.entities", "ha.actions"]
        while True:
            d = self.ctl.recv(65536)
            t, f, i = struct.unpack("<HHI", d[:8])
            if t == 1:
                body = struct.pack("<I", 1) + s("echo") + s("echo") + s("Echo") + s("")
                body += struct.pack("<H", len(scopes)) + b"".join(s(x) + struct.pack("<H", 1) for x in scopes)
                self.send(2, i, body); self.send(4, 0, struct.pack("<H", 0))
            elif t == 5:
                self.send(67, 0, struct.pack("<IIB", 0x7F000001, 0xFF000000, 1)); return

    def serveloop(self):
        while True:
            try: d = self.ctl.recv(65536)
            except OSError: return
            if not d: return
            t, f, i = struct.unpack("<HHI", d[:8]); b = d[8:]
            if t == 61:
                u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("127.0.0.1", 0))
                self.udp_port = u.getsockname()[1]
                self.send(62, i, struct.pack("<BH", 0, self.udp_port), u.fileno()); u.close()
            elif t == 70:
                x, y = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
                x.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 32768)
                y.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 32768)
                y.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 16384)   # the plugin's end: 32 kB as hassmic's (the kernel doubles it)
                self.send(10, i, b"", y.fileno()); y.close()
                self.music = x; self.played = 0; self.written = 0
                threading.Thread(target=self.sink, args=(x,), daemon=True).start()
            elif t == 40:
                self.send(11, i, struct.pack("<H", 6))
            elif t in (42, 43):
                self.send(10, i)
            elif t == 71:
                self.state = b[0]
            elif t == 72:
                self.send(10, i)

    def sink(self, fd):
        fd.setblocking(False)
        chunk = int(44100 / 25) * 4
        t0 = time.monotonic(); consumed = 0.0; last = t0; nextpos = t0
        buf = b""
        while self.music is fd:
            now = time.monotonic()
            consumed += (now - last) * self.sink_rate * 4; last = now
            want = int(consumed) - self.written
            want = min(want, chunk * 2) & ~3
            if want >= 4:
                try:
                    r = fd.recv(want)
                    if r:
                        self.written += len(r); self.out.write(r); self.reads.append((now, self.written))
                except BlockingIOError: pass
            if int(now * 10) != getattr(self, "_lq", -1):
                self._lq = int(now * 10)
                try:
                    import fcntl, termios
                    q = array.array("i", [0]); fcntl.ioctl(fd, termios.FIONREAD, q, True); self.sockq.append((now, q[0]))
                except Exception: pass
            if now >= nextpos:
                # frames that reached the speaker: read so far; queued 0 (the sink plays what it reads at once)
                with self.t_lock:
                    self.send(73, 0, struct.pack("<QQI", self.written // 4, int(now * 1e6), 0))
                nextpos += 0.2
            time.sleep(0.005)

def own():
    pass
