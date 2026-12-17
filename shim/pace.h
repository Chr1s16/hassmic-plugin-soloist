/* pace.h: backpressure for the soloshim tap (0.1.6), shared by the shim and the host test (tests/pace-sim.c).
 *
 * Why: until 0.1.5 Soloist was paced by PulseAudio's null sink, i.e. the system clock, while the plugin plays at the
 * speaker's (DAC) clock.  The two differ by a few hundred ppm, so the plugin's buffer slowly drained or filled.
 *
 * The plugin cannot be reached over TCP from the Echo itself: hassmic's net.listen accepts "never the Echo's own"
 * addresses and net.lan refuses loopback and the Echo's own addresses (sdk/PROTOCOL.md, LISTEN and CONNECT).  The
 * plugin's UDP port (net.udp) is the only local way in, and the plugin cannot send back to the Echo either.  So the
 * feedback is read where the kernel keeps it: the plugin's unread datagrams, the rx_queue of its UDP socket in
 * /proc/net/udp (the shim runs as root; /proc is bound into its chroot).  The plugin reads its socket only while its
 * ring has room (it is drained at the DAC's pace), so a growing rx_queue means "slow down": a backpressured stream,
 * with the UDP socket as the (small) pipe between the two.
 *
 * pace_room() gives how many frames Soloist may write now:
 *   - at most MAXQ datagrams unread in the plugin's socket (about 80 ms), counted from rx_queue (bytes of kernel
 *     memory: PACE_DG_TS a full datagram, a 4 kB slab and the sk_buff; a shorter one counts less);
 *   - and a token bucket on the wall clock, RATE_X above the nominal rate with a BURST for a fast start: Soloist never
 *     runs away when the plugin reads everything at once (paused, held, an old plugin);
 *   - a plugin that reads nothing for STALL_MS while Soloist is held back (stopped, hung) is taken as gone: the bucket
 *     alone at the nominal rate, so Soloist never waits on it for long; once it reads again (its queue falls), it
 *     paces again, and Soloist waits while it catches up with what piled up;
 *   - no socket on the plugin's port (no plugin, it restarts): -1, the caller goes back to the old behaviour; the next
 *     call looks again, so a restarted plugin is picked up by itself.
 * MIT licence. */
#ifndef SOLOSHIM_PACE_H
#define SOLOSHIM_PACE_H
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PACE_MAXQ       4          /* datagrams unread in the plugin's socket */
#define PACE_DG_BYTES   3456       /* PCM bytes in a paced datagram: with the headers it stays in one 4 kB slab */
#define PACE_BURST_MS   400        /* the bucket: what may go at once (start, seek) */
#define PACE_RATE_X     1.005      /* the bucket's rate, nominal + 0.5 % (more than any crystal's drift) */
#define PACE_STALL_MS   1500       /* the plugin read nothing this long while we held Soloist back: not waited on */
#define PACE_PROC_MS    4          /* /proc/net/udp read at most this often */
#define PACE_DG_TS      4352       /* rx_queue bytes of one full datagram */

struct pace {
    int port;                       /* the plugin's UDP port */
    unsigned rate, fbytes;          /* frames a second; bytes of a frame on the wire (s16) */
    double tokens;                  /* frames */
    long long t_last, rxq_t, zero_since;
    long rxq;                       /* the cached rx_queue (bytes), -1 no socket; plus what was sent since it was read */
    long real_rq;                   /* the last rx_queue read from /proc */
    unsigned long sent_dg;          /* datagrams sent since */
    long long alive_t, stall_t;     /* the plugin was last seen reading (or with nothing to read); stalled since */
    int stalled, have_socket;
    unsigned long long stalls, waits;
    int fd4, fd6;
};

static long long pace_now_us(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (long long)t.tv_sec * 1000000 + t.tv_nsec / 1000; }
static unsigned pace_dg_frames(const struct pace *p) { return p->fbytes ? PACE_DG_BYTES / p->fbytes : 0; }

static void pace_init(struct pace *p, int port, unsigned rate, unsigned fbytes)
{
    int f4 = p->fd4, f6 = p->fd6, keep = p->port || p->fd4 || p->fd6;
    memset(p, 0, sizeof *p);
    p->fd4 = keep ? f4 : -1; p->fd6 = keep ? f6 : -1;
    p->port = port; p->rate = rate; p->fbytes = fbytes;
    p->tokens = (double)rate * PACE_BURST_MS / 1000.0; p->rxq = p->real_rq = -1;
}
static void pace_reset(struct pace *p)          /* a flush: the bucket full again, the stall clock off */
{
    p->tokens = (double)p->rate * PACE_BURST_MS / 1000.0; p->zero_since = 0;
}

/* the rx_queue of the socket bound to port (any local address) in one /proc/net/udp* file; -1 none, -2 unreadable */
static long pace_scan(int *fd, const char *path, int port)
{
    static char buf[32768];
    if (*fd < 0) *fd = open(path, O_RDONLY | O_CLOEXEC);
    if (*fd < 0) return -2;
    if (lseek(*fd, 0, SEEK_SET) < 0) { close(*fd); *fd = -1; return -2; }
    size_t n = 0; ssize_t k;
    while (n < sizeof buf - 1 && (k = read(*fd, buf + n, sizeof buf - 1 - n)) > 0) n += (size_t)k;
    buf[n] = 0;
    long best = -1;
    for (char *l = strchr(buf, '\n'); l && *++l; l = strchr(l, '\n')) {
        /* "  12: 00000000:7114 00000000:0000 07 00000000:00000000 ..." (udp6: 32 hex digits for the address) */
        char *c = strchr(l, ':'); if (!c) break;
        char *pp = strchr(c + 1, ':'); if (!pp) break;
        long lp = strtol(pp + 1, NULL, 16);
        if (lp == port) {
            char *q = pp + 1; int sp = 0;            /* the fifth field: tx_queue:rx_queue */
            while (*q && *q != '\n' && sp < 3) { if (*q == ' ') { sp++; while (q[1] == ' ') q++; } q++; }
            char *colon = strchr(q, ':');
            if (colon) { long rq = strtol(colon + 1, NULL, 16); if (rq > best) best = rq; }
        }
    }
    return best;
}

static long pace_backlog(struct pace *p, long long now)
{
    if (p->rxq_t && now - p->rxq_t < PACE_PROC_MS * 1000) return p->rxq;
    long a = pace_scan(&p->fd4, "/proc/net/udp", p->port), b = pace_scan(&p->fd6, "/proc/net/udp6", p->port);
    long rq = a > b ? a : b, prev = p->real_rq;
    if (rq < -1) rq = -1;
    p->rxq_t = now;
    if (rq >= 0) {
        /* the plugin reads: its queue fell since the last look, or holds less than a datagram (a hung plugin's queue
         * only grows, and stays put once full) */
        if (prev < 0 || rq < PACE_DG_TS || rq < prev) p->alive_t = now;
    }
    p->rxq = p->real_rq = rq; p->sent_dg = 0;
    return rq;
}

/* frames Soloist may write now; -1: no plugin socket (do as before) */
static long pace_room(struct pace *p)
{
    long long now = pace_now_us();
    if (!p->port || !p->rate || !p->fbytes) return -1;
    double burst = (double)p->rate * PACE_BURST_MS / 1000.0;
    if (p->t_last) {
        double dt = (now - p->t_last) / 1e6; if (dt < 0) dt = 0; if (dt > 1) dt = 1;
        p->tokens += dt * p->rate * (p->stalled ? 1.0 : PACE_RATE_X);
        if (p->tokens > burst) p->tokens = burst;
    }
    p->t_last = now;
    long rq = pace_backlog(p, now);
    if (rq < 0) { p->have_socket = 0; p->stalled = 0; p->zero_since = 0; return -1; }
    p->have_socket = 1;
    long room = (PACE_MAXQ * PACE_DG_TS - rq) / PACE_DG_TS * (long)pace_dg_frames(p);
    if (room <= 0) {
        room = 0;
        if (!p->zero_since) p->zero_since = now;
        if (!p->stalled && now - p->zero_since > PACE_STALL_MS * 1000LL && now - p->alive_t > PACE_STALL_MS * 1000LL) { p->stalled = 1; p->stalls++; p->stall_t = now; }
        else if (p->stalled && p->alive_t > p->stall_t) { p->stalled = 0; p->zero_since = now; }
    } else { p->zero_since = 0; p->stalled = 0; }
    long tk = p->tokens > 0 ? (long)p->tokens : 0;
    if (p->stalled) return tk;
    if (room < tk) p->waits++;
    return room < tk ? room : tk;
}

/* frames handed on: the bucket and the cached backlog (until /proc is read again) take them */
static void pace_wrote(struct pace *p, unsigned long frames)
{
    unsigned dgf = pace_dg_frames(p);
    p->tokens -= (double)frames;
    if (dgf) { unsigned long d = (frames + dgf - 1) / dgf; p->sent_dg += d; if (p->rxq >= 0) p->rxq += (long)d * PACE_DG_TS; }
}
#endif
