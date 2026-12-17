/* hassmic plugin "soloist": Spotify Connect (Spotify's Soloist player) as a music source of hassmic.
 *
 * Soloist itself runs as a root service beside hassmic (service/soloist-service.sh): a plugin cannot start programs.
 * Its audio reaches this plugin as UDP datagrams from the Echo's own address (the "soloshim" inside Soloist taps what
 * Soloist hands to PulseAudio) and the plugin plays it on hassmic's music stream, so hassmic treats Spotify like
 * Music Assistant or AirPlay: the newest source wins, it is ducked under the wake word and the assistant's answers, the
 * action button, "stop" and Home Assistant's media player control it, and the Echo's volume is the volume.
 *
 * What goes the other way (pause, play, next, the Echo's volume for Spotify's slider, update, restart) the plugin writes
 * into its storage ("cmd", "vol"); the service reads those files.  The service writes "status" there for the card.
 * MIT licence. */
#include "hassmic_plugin.h"
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define RING_BYTES (48000 * 4 * 3)      /* 3 s of 48 kHz stereo s16 */
static unsigned char ring[RING_BYTES];
static size_t r_head, r_len;            /* read position, bytes held */

static int udp = -1, udp_h = -1, udp_port;
static uint32_t me;                     /* the Echo's own address: the only sender taken */
static int music = -1, mstate = HM_MUSIC_STOPPED, opened_rate, opened_ch;
static unsigned rate = 44100, chans = 2;
static int soloist_playing;             /* what the tap last said: 1 playing, 0 paused/stopped */
static int held;                        /* hassmic paused us: drop what comes until Soloist says it paused */
static long long held_at, last_pcm_ms, last_status_ms, last_volset_ms, cmd_sent_ms;
static int prebuffering = 1, prebuf_again;   /* prebuf_again: after an underrun (300 ms) rather than the start (750 ms) */
static int echo_vol = -1, last_volset = -1, sync_volume = 1, vol_known;
static unsigned cmd_seq;
static char title[128], artist[128], st_line[256], st_track[256], st_days[16], st_version[64];
static unsigned long long dropped_foreign;

/* ---- the TCP stream (0.1.7) ----
 * The shim sends Soloist's PCM over a TCP connection to this plugin's net.listen port (shim/tcpout.h; hassmic, with
 * the root own-address net.listen patch, hands over connections from the Echo's own address when a process of root's made
 * them).  This plugin reads it only while the ring is below TCP_TARGET_MS, with a bounded receive buffer: TCP's flow
 * control then holds the shim back, and the shim lets Soloist write only what the stream takes.  So the speaker's
 * clock, through hassmic's music stream, sets the pace of everything back to Soloist, and no drift compensation is
 * needed (the resampler is for type 'P', the timed tap over UDP, still there when there is no TCP stream).  The stream
 * is read eagerly whenever nothing drains the ring (paused, held, prebuffering).  Control (cork, flush, volume) stays
 * on UDP, which is always read at once.
 * Framing: 'S' 'T' type(1) channels(1) rate(u32 le) epoch(u16 le) length(u16 le), payload.  'A': s16le PCM.  A flush
 * ('X' over UDP) carries the new epoch: audio of an older one still in the stream is dropped; audio of a newer one is
 * a flush too (should the datagram be lost). */
#define TCP_TARGET_MS     250       /* the ring while playing */
#define TCP_PREBUF_MS     200       /* start: then play */
#define TCP_AGAIN_MS      100       /* after an underrun */
#define TCP_RCVBUF        65536     /* not smaller: on lo (MSS 64 kB) a window under the MSS stalls the sender (persist timer) */
#define TCP_MSG_MAX       (12 + 8192)
static int tcp_in;                  /* the last PCM came over TCP */
static int tcpfd = -1, lis_port, watching;    /* watching: tcpfd is polled (hm_watch) */
static long long lis_try_ms;
static unsigned char ib[2 * TCP_MSG_MAX]; static size_t ib_len;
static uint32_t rx_pcm, credit_sent, last_q_len;  /* (0.1.9) PCM bytes of this connection received; the last credit told */
static void credit_send(int force);
static uint16_t cur_epoch; static int epoch_known;
static uint32_t last_seq; static int seq_known;
static unsigned pc_underruns, pc_lazy, pc_lost, pc_restarts, pc_modes, pc_conns, pc_stale;
static long long pc_log_t;
static void on_udp(void *ctx, int fd);
static void on_tcp(void *ctx, int fd);

static long long now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000; }
static size_t bps(void) { return (size_t)rate * chans * 2; }

static void put_cmd(const char *what)
{
    char b[64]; int why = 0, n = snprintf(b, sizeof b, "%u %s\n", ++cmd_seq, what);
    if (hm_store_put("cmd", b, (size_t)n, &why) < 0) hm_log("could not ask the service to %s (%d)", what, why);
    cmd_sent_ms = now_ms();
}

static void say(int st)
{
    if (st == mstate && st != HM_MUSIC_PLAYING) return;
    mstate = st;
    if (tcpfd >= 0 && !watching) { hm_watch(tcpfd, on_tcp); watching = 1; }    /* nothing may drain the ring now: read */
    hm_music_state(st, title[0] ? title : "Spotify", artist[0] ? artist : "Spotify Connect");
}

/* ---- clock-drift compensation (0.1.5) ----
 * Soloist hands its audio to PulseAudio's null sink, which drains it on the system clock; hassmic's music stream is read
 * at the speaker's pace.  The two clocks differ by a few hundred ppm, so the ring slowly drains (and underruns: 300 ms
 * without sound, then 300 ms gathered again) or slowly fills (and past 1.2 s is cut back to 0.3 s).  The fix: the ring is
 * read through a resampler whose ratio (input frames per output frame) follows the fill, ring plus what is written and
 * not yet played, measured against a target taken a few seconds after playing starts.  A PI controller, the fill
 * smoothed over seconds, the ratio within +-0.5 % and moving slowly: no audible pitch change.  Both directions. */
#define DRIFT_TAU_MS     4000.0     /* smoothing of the fill */
#define DRIFT_KP         0.004      /* ratio per second of fill error */
#define DRIFT_KI         0.0004     /* ratio per second of fill error, per second */
#define DRIFT_MAX        0.005      /* +-0.5 % */
#define DRIFT_SLEW       0.0002     /* the ratio moves at most 200 ppm a second */
#define DRIFT_SETTLE_MS  5000       /* after playing starts: let the queues fill, then take the target */
#define DRIFT_LOG_MS     60000
static double rs_ratio = 1.0, rs_frac, rs_fill, rs_target, rs_integ, rs_ppm_sum; static unsigned rs_ppm_n;
static int rs_have, rs_primed, rs_locked;
static int16_t rs_h[4][2];           /* Catmull-Rom window: h[1] and h[2] are the frames around the position */
static long long rs_t, rs_play_t, rs_log_t;
static unsigned long long out_bytes;  /* bytes written to the current music stream */
static uint64_t pos_frames; static uint32_t pos_queued; static int pos_seen;   /* the last MUSIC_POS */
static unsigned char pend[8192]; static size_t pend_len, pend_off;   /* resampled audio not written yet */
static unsigned rs_underruns, rs_cuts;

/* the reading position and the fill measurement start again (the ring was cleared, cut or started again); the ratio
 * learnt so far is kept: the clocks' difference is the same after a pause or a track change */
static void rs_reset(void)
{
    rs_frac = 0; rs_fill = rs_target = 0; rs_have = rs_primed = rs_locked = 0; rs_t = rs_play_t = 0; pend_len = pend_off = 0;
}
static void ring_clear(void) { r_head = r_len = 0; prebuffering = 1; prebuf_again = 0; rs_reset(); }

static size_t fbytes(void) { return (size_t)chans * 2; }
static int16_t ring_at(size_t frame, unsigned c)
{
    size_t o = (r_head + frame * fbytes() + (size_t)c * 2) % RING_BYTES; int16_t v;
    v = (int16_t)(ring[o] | ring[(o + 1) % RING_BYTES] << 8); return v;
}
/* audio written to the stream and not yet played: in the socket, in hassmic, in the mixer.  MUSIC_POS gives the frames
 * that reached the speaker and what hassmic has queued (the mixer's model, latency not in it): written - played -
 * queued is what sits in the socket plus the output latency, a constant.  Without MUSIC_POS: the ring alone */
static double downstream_ms(void)
{
    if (!pos_seen) return 0;
    double played = (double)pos_frames * fbytes(), q = (double)pos_queued * bps() / 1e6;
    double d = (double)out_bytes - played - q;
    return d > 0 ? d * 1000.0 / bps() : 0;
}
static double fill_ms(void) { return r_len * 1000.0 / bps() + downstream_ms(); }

static void drift_update(long long t)
{
    if (!rs_t) { rs_t = t; rs_fill = fill_ms(); return; }
    double dt = (t - rs_t) / 1000.0;
    if (dt < 0.05) return;
    rs_t = t;
    if (dt > 2) dt = 2;
    double f = fill_ms();
    rs_fill += (dt / (DRIFT_TAU_MS / 1000.0 + dt)) * (f - rs_fill);
    if (!rs_locked) {
        if (!rs_play_t) rs_play_t = t;
        if (t - rs_play_t < DRIFT_SETTLE_MS) return;
        rs_target = rs_fill; rs_locked = 1; rs_integ = 0;
    }
    double err = (rs_fill - rs_target) / 1000.0;          /* seconds: too much held -> read faster */
    rs_integ += err * dt;
    double lim = DRIFT_MAX / DRIFT_KI;
    if (rs_integ > lim) rs_integ = lim; else if (rs_integ < -lim) rs_integ = -lim;
    double want = DRIFT_KP * err + DRIFT_KI * rs_integ;
    if (want > DRIFT_MAX) want = DRIFT_MAX; else if (want < -DRIFT_MAX) want = -DRIFT_MAX;
    want += 1.0;
    double step = DRIFT_SLEW * dt, d = want - rs_ratio;
    if (d > step) d = step; else if (d < -step) d = -step;
    rs_ratio += d;
    rs_ppm_sum += (rs_ratio - 1.0) * 1e6; rs_ppm_n++;
    if (t - rs_log_t >= DRIFT_LOG_MS) {
        rs_log_t = t;
        hm_log("drift: ratio %+.0f ppm (mean %+.0f), fill %.0f ms (ring %.0f, downstream %.0f), target %.0f ms, underruns %u, cuts %u",
               (rs_ratio - 1.0) * 1e6, rs_ppm_n ? rs_ppm_sum / rs_ppm_n : 0.0, rs_fill, r_len * 1000.0 / bps(), downstream_ms(),
               rs_target, rs_underruns, rs_cuts);
    }
}

/* one output frame at the current position; 0: not enough input ahead */
static int rs_frame(int16_t *o)
{
    unsigned c, nc = chans;
    size_t avail = r_len / fbytes();
    if (!rs_primed) {
        if (avail < 3) return 0;
        for (c = 0; c < nc; c++) { rs_h[0][c] = rs_h[1][c] = ring_at(0, c); rs_h[2][c] = ring_at(1, c); rs_h[3][c] = ring_at(2, c); }
        rs_have = 3; rs_primed = 1; rs_frac = 0;
    }
    while (rs_frac >= 1.0) {
        if (avail <= rs_have) return 0;
        size_t fb = fbytes();
        r_head = (r_head + fb) % RING_BYTES; r_len -= fb; avail--;
        rs_have--;
        for (c = 0; c < nc; c++) { rs_h[0][c] = rs_h[1][c]; rs_h[1][c] = rs_h[2][c]; rs_h[2][c] = rs_h[3][c]; rs_h[3][c] = ring_at(rs_have, c); }
        rs_have++;
        rs_frac -= 1.0;
    }
    double x = rs_frac;
    for (c = 0; c < nc; c++) {
        double y0 = rs_h[0][c], y1 = rs_h[1][c], y2 = rs_h[2][c], y3 = rs_h[3][c];
        double a = 0.5 * (-y0 + 3 * y1 - 3 * y2 + y3), b = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3, cc = 0.5 * (y2 - y0);
        double y = ((a * x + b) * x + cc) * x + y1;
        long v = (long)(y < 0 ? y - 0.5 : y + 0.5);
        o[c] = v > 32767 ? 32767 : v < -32768 ? -32768 : (int16_t)v;
    }
    rs_frac += rs_ratio;
    return 1;
}

static void ring_put(const unsigned char *p, size_t n)
{
    if (n > RING_BYTES) { p += n - RING_BYTES; n = RING_BYTES; }
    if (r_len + n > RING_BYTES) { size_t drop = r_len + n - RING_BYTES; r_head = (r_head + drop) % RING_BYTES; r_len -= drop; }
    size_t tail = (r_head + r_len) % RING_BYTES, first = RING_BYTES - tail < n ? RING_BYTES - tail : n;
    memcpy(ring + tail, p, first); memcpy(ring, p + first, n - first);
    r_len += n;
    /* the tap runs on the system clock, the speaker on its own: past 1.2 s held, catch up to 0.3 s */
    if (r_len > bps() * 12 / 10) { size_t keep = (bps() * 3 / 10) & ~(size_t)3, drop = (r_len - keep) & ~(size_t)3; r_head = (r_head + drop) % RING_BYTES; r_len -= drop; rs_reset(); rs_cuts++; }
}

static void open_stream(void)
{
    static long long next_try;
    int why = 0;
    if (music >= 0 && (opened_rate != (int)rate || opened_ch != (int)chans)) { hm_music_close(); music = -1; }
    if (music >= 0) return;
    if (now_ms() < next_try) return;
    music = hm_music_open(rate, (int)chans, &why);
    if (music < 0) { hm_log("music stream refused (%d)", why); next_try = now_ms() + 300; return; }
    opened_rate = (int)rate; opened_ch = (int)chans;
    out_bytes = 0; pos_seen = 0; rs_reset();
}

/* A write to the stream.  hassmic ends our stream when another plugin (AirPlay) opens its own, and it does not give
 * it back when that one stops: every write then fails for good while this plugin still thinks it has a stream, and
 * the Echo stays silent.  So a failed write (not "full") closes our end and says paused; the next sound opens a new
 * stream, which hassmic takes as a new play (the newest source wins).  -2: the stream was dead */
static ssize_t stream_write(int fd, const void *p, size_t n)
{
    ssize_t w = send(fd, p, n, MSG_NOSIGNAL);
    if (w > 0) out_bytes += (unsigned long long)w;
    if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR && errno != ENOBUFS) {
        hm_log("the music stream was ended by hassmic (errno %d): a new one opens with the next sound", errno);
        hm_music_close(); music = -1; ring_clear(); say(HM_MUSIC_PAUSED);
        return -2;
    }
    return w;
}

static void start_playing(void)
{
    if (held) return;
    open_stream();
    if (music >= 0) say(HM_MUSIC_PLAYING);
}

/* A prebuffer keeps the speaker fed when Soloist's packets come in bursts or the Echo is loaded: the stream starts
 * (and starts again after an underrun) only once this much audio is in the ring, or when Soloist stopped sending.
 * Until then the stream gets silence, at its pace, instead of tiny silences between packets */
#define PREBUF_START_MS   750
#define PREBUF_AGAIN_MS   300
#define ZERO_CHUNK        1764          /* 20 ms of 44.1 kHz stereo; whole frames */

static void on_writable(void *ctx, int fd)
{
    static const unsigned char zero[ZERO_CHUNK];
    (void)ctx;
    if (mstate != HM_MUSIC_PLAYING) return;
    long long t = now_ms();
    if (tcp_in) {
        /* over TCP: the ring as it is, no resampling; the shim follows what we read.  No silence while Soloist sends
         * (it would only add latency): with nothing to write yet, a 2 ms nap and look again; silence only once
         * Soloist sent nothing for 100 ms (an underrun), then TCP_AGAIN_MS gathered before playing on */
        if (tcpfd >= 0) on_tcp(NULL, tcpfd);
        if (prebuffering) {
            int want = prebuf_again ? TCP_AGAIN_MS : TCP_PREBUF_MS;
            if (r_len < bps() * want / 1000 && t - last_pcm_ms < 300) {
                if (t - last_pcm_ms < 100) { poll(NULL, 0, 2); return; }
                stream_write(fd, zero, sizeof zero);
                return;
            }
            prebuffering = 0; prebuf_again = 0;
        }
        for (int k = 0; k < 16; k++) {
            size_t fb = fbytes(), n = r_len, first = RING_BYTES - r_head;
            if (n > first) n = first;
            if (n > 4096) n = 4096;
            if (!n) {
                if (k) break;
                if (t - last_pcm_ms < 100) { poll(NULL, 0, 2); break; }
                if (stream_write(fd, zero, sizeof zero) < 0) return;    /* an underrun: silence at the stream's pace */
                if (t - last_pcm_ms < 1000) { prebuffering = 1; prebuf_again = 1; pc_underruns++; }
                break;
            }
            if (n >= fb) n -= n % fb;
            ssize_t w = stream_write(fd, ring + r_head, n);
            if (w <= 0) break;
            r_head = (r_head + (size_t)w) % RING_BYTES; r_len -= (size_t)w;
        }
        if (tcpfd >= 0) on_tcp(NULL, tcpfd);   /* room now: take what waits */
        credit_send(0);
        return;
    }
    if (prebuffering) {
        int want = prebuf_again ? PREBUF_AGAIN_MS : PREBUF_START_MS;
        if (r_len < bps() * want / 1000 && t - last_pcm_ms < 300) {
            if (stream_write(fd, zero, sizeof zero) < 0) return;
            return;
        }
        prebuffering = 0; prebuf_again = 0;
    }
    drift_update(t);
    for (int k = 0; k < 16; k++) {
        if (pend_off >= pend_len) {
            /* resampled output, in pieces of 20 ms (whole frames) */
            size_t fb = fbytes(), want = (size_t)rate / 50, got = 0;
            pend_len = pend_off = 0;
            while (got < want && rs_frame((int16_t *)(void *)(pend + got * fb))) got++;
            pend_len = got * fb;
            if (!pend_len) {
                if (t - last_pcm_ms <= 300 && r_len) return;      /* a frame or two short of the lookahead: wait for the next packet */
                if (stream_write(fd, zero, sizeof zero) < 0) return;    /* an underrun: silence at the stream's pace, */
                if (t - last_pcm_ms > 300 && !prebuffering) { prebuffering = 1; prebuf_again = 1; rs_underruns++; rs_reset(); }   /* then 300 ms gathered before playing on */
                return;
            }
        }
        ssize_t w = stream_write(fd, pend + pend_off, pend_len - pend_off);
        if (w <= 0) return;
        pend_off += (size_t)w;
    }
}

/* PCM from Soloist (s16le, R Hz, CH channels), over TCP or (timed) UDP */
static void pcm_in(const unsigned char *d, size_t n, uint32_t r, unsigned ch, int over_tcp)
{
    if (over_tcp != tcp_in) {
        tcp_in = over_tcp; rs_reset(); pc_modes++;
        hm_log("transport: %s", tcp_in ? "paced by the speaker (credit)" : "timed tap over UDP (drift resampler)");
    }
    if ((r == 44100 || r == 48000 || r == 32000 || r == 22050 || r == 16000) && (ch == 1 || ch == 2) && (r != rate || ch != chans)) { rate = r; chans = ch; ring_clear(); }
    {
        long long prev = last_pcm_ms, t = now_ms();
        last_pcm_ms = t;
        if (held) {
            /* hassmic paused us (another source started).  Sound that starts again after a gap, well after
             * that pause, is a new play from the Spotify app (a reconnect sends no play event): the last
             * one started wins, so take the speaker back */
            if (t - held_at > 3000 && t - prev > 1000) held = 0;
            else {
                /* still the stream we asked to pause: if it plays 8 s later, ask again */
                if (t - cmd_sent_ms > 8000) put_cmd("pause");
                return;
            }
        }
    }
    ring_put(d, n & ~(size_t)1);
    if (!soloist_playing) soloist_playing = 1;
    if (mstate != HM_MUSIC_PLAYING) start_playing();
}

static void tcp_close(const char *why)
{
    if (tcpfd < 0) return;
    if (watching) hm_unwatch(tcpfd);
    close(tcpfd); tcpfd = -1; watching = 0; ib_len = 0;
    hm_log("Soloist's TCP stream: %s", why);
}

/* the TCP stream: only as the ring has room while it plays (the backpressure) */
static void on_tcp(void *ctx, int fd)
{
    (void)ctx;
    for (;;) {
        /* (0.1.9) everything is read at once: the shim paces itself on our credit messages, not on TCP's window */
        ssize_t n = recv(fd, ib + ib_len, sizeof ib - ib_len, MSG_DONTWAIT);
        if (n == 0) { tcp_close("ended"); return; }
        if (n < 0) { if (errno == EINTR) continue; if (errno == EAGAIN || errno == EWOULDBLOCK) break; tcp_close("broken"); return; }
        ib_len += (size_t)n;
        size_t k = 0;
        while (ib_len - k >= 12) {
            unsigned char *h = ib + k; size_t len = (size_t)(h[10] | h[11] << 8);
            if (h[0] != 'S' || h[1] != 'T' || 12 + len > TCP_MSG_MAX) { tcp_close("bad framing"); return; }
            if (ib_len - k < 12 + len) break;
            if (h[2] == 'A') {
                rx_pcm += (uint32_t)len;
                uint16_t e = (uint16_t)(h[8] | h[9] << 8); uint32_t r; memcpy(&r, h + 4, 4);
                int ok = 1;
                if (!epoch_known) { cur_epoch = e; epoch_known = 1; }
                else if (e != cur_epoch) {
                    if ((uint16_t)(e - cur_epoch) < 0x8000) { cur_epoch = e; ring_clear(); }    /* newer: a flush we missed */
                    else { ok = 0; pc_stale++; }                                             /* older: before the flush */
                }
                if (ok) pcm_in(h + 12, len, r, h[3], 1);
            }
            k += 12 + len;
        }
        if (k) { memmove(ib, ib + k, ib_len - k); ib_len -= k; }
    }
    if (tcpfd >= 0 && !watching) { hm_watch(fd, on_tcp); watching = 1; }
    credit_send(0);
}

/* (0.1.9) tell the shim how many PCM bytes of this connection left the ring (played, cleared, dropped) */
static void credit_send(int force)
{
    if (tcpfd < 0) return;
    uint32_t q = tcp_in ? (uint32_t)r_len : 0; if (q > rx_pcm) q = rx_pcm;
    uint32_t f = rx_pcm - q;
    if (!force && f - credit_sent < 1024) return;
    unsigned char b[4] = { (unsigned char)f, (unsigned char)(f >> 8), (unsigned char)(f >> 16), (unsigned char)(f >> 24) };
    if (send(tcpfd, b, 4, MSG_DONTWAIT | MSG_NOSIGNAL) == 4) credit_sent = f;
}

static void on_accepted(void *ctx, int entry, int fd, uint32_t address, int port)
{
    (void)ctx; (void)entry; (void)port;
    if (!me || address != me) { close(fd); dropped_foreign++; return; }    /* only the Echo itself (the shim) */
    if (tcpfd >= 0) tcp_close("replaced by a new connection");
    int rb = TCP_RCVBUF; setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb);
    { int ms = 1448; setsockopt(fd, IPPROTO_TCP, TCP_MAXSEG, &ms, sizeof ms); }     /* (0.1.8) small segments: see shim/tcpout.h TO_MSS */
    tcpfd = fd; ib_len = 0; epoch_known = 0; pc_conns++; rx_pcm = credit_sent = 0;
    hm_watch(fd, on_tcp); watching = 1;
    credit_send(1);     /* the first credit: the shim paces on credit from now on */
    hm_log("Soloist connected over TCP (connection %u)", pc_conns);
}

static void on_udp(void *ctx, int fd)
{
    unsigned char b[12 + 8192 + 16]; struct sockaddr_in a; socklen_t al = sizeof a; ssize_t n;
    (void)ctx;
    for (;;) {
        if ((n = recvfrom(fd, b, sizeof b, MSG_DONTWAIT, (struct sockaddr *)&a, &al)) <= 0) break;
        al = sizeof a;
        if (!me || ntohl(a.sin_addr.s_addr) != me) { dropped_foreign++; continue; }     /* only the Echo itself */
        if (n < 12 || b[0] != 'S' || b[1] != 'O') continue;
        uint32_t r; memcpy(&r, b + 4, 4);
        unsigned ch = b[3];
        {   /* the shim numbers every datagram: a gap is a loss, a jump back or far ahead a new Soloist (shim) */
            uint32_t sq; memcpy(&sq, b + 8, 4);
            if (seq_known && sq != last_seq + 1) { uint32_t d = sq - last_seq - 1; if (d < 1000) { pc_lost += d; rx_pcm += d * last_q_len; } else pc_restarts++; }   /* (0.1.10) a lost datagram counts as received: the shim's window never shuts for good */
            last_seq = sq; seq_known = 1;
        }
        switch (b[2]) {
        case 'P':
            pcm_in(b + 12, (size_t)(n - 12), r, ch, 0);
            break;
        case 'Q':   /* (0.1.10) PCM paced by our credit (sent back over the TCP connection): the ring as it is, no resampling */
            last_q_len = (uint32_t)(n - 12) & ~1u; rx_pcm += last_q_len;
            pcm_in(b + 12, (size_t)(n - 12), r, ch, 1);
            break;
        case 'C':
            if (n >= 13 && b[12]) {                      /* Soloist plays (again): a play from the Spotify app */
                if (held && now_ms() - held_at > 1500) held = 0;
                soloist_playing = 1;
            } else {
                soloist_playing = 0; held = 0;
                if (mstate == HM_MUSIC_PLAYING) say(HM_MUSIC_PAUSED);
                /* over TCP, the ring is what Soloist wrote last and plays on after the pause (no sound lost, at once);
                 * the timed tap's ring is cleared as before */
                if (!tcp_in) ring_clear();
            }
            break;
        case 'X':
            ring_clear();
            if (n >= 14) { cur_epoch = (uint16_t)(b[12] | b[13] << 8); epoch_known = 1; }    /* older audio in the TCP stream: dropped */
            break;
        case 'D':
            soloist_playing = 0; held = 0; ring_clear();
            if (mstate == HM_MUSIC_PLAYING) say(HM_MUSIC_PAUSED);
            break;
        case 'V':
            if (n >= 13 && sync_volume) {
                int v = b[12];
                if (v > 100) v = 100;
                /* Spotify's slider: the Echo's volume follows, unless it is where the Echo is already (or where we
                 * just put Spotify from the Echo) */
                if (n >= 14 && b[13] && echo_vol >= 0) {
                    /* Soloist's start volume: Spotify is put where the Echo is, not the other way round */
                    if (abs(v - echo_vol) > 1) { char m[32]; int why = 0, k = snprintf(m, sizeof m, "%u %d\n", ++cmd_seq, echo_vol); hm_store_put("vol", m, (size_t)k, &why); }
                } else if (echo_vol < 0 || abs(v - echo_vol) > 1) { if (!hm_volume_set(v)) { last_volset = v; last_volset_ms = now_ms(); } }
            }
            break;
        }
    }
    credit_send(0);     /* (0.1.10) a flush or a cut frees the ring at once: tell the shim */
}

static void on_music_pos(void *ctx, uint64_t frames, uint64_t at_us, uint32_t queued_us)
{
    (void)ctx; (void)at_us;
    pos_frames = frames; pos_queued = queued_us; pos_seen = 1;
}

static void on_cmd(void *ctx, int cmd, int why)
{
    (void)ctx; (void)why;
    switch (cmd) {
    case HM_MCMD_PAUSE:
        held = 1; held_at = now_ms(); ring_clear();
        say(HM_MUSIC_PAUSED); put_cmd("pause"); break;
    case HM_MCMD_STOP:
        held = 1; held_at = now_ms(); ring_clear();
        say(HM_MUSIC_STOPPED); put_cmd("pause");
        if (music >= 0) { hm_music_close(); music = -1; }
        break;
    case HM_MCMD_RESUME:
        held = 0; put_cmd("play"); break;
    case HM_MCMD_NEXT: put_cmd("next"); break;
    case HM_MCMD_PREVIOUS: put_cmd("prev"); break;
    }
}

static void on_volume(void *ctx, int v)
{
    (void)ctx;
    int was = echo_vol;
    echo_vol = v;
    if (!vol_known) { vol_known = 1; return; }               /* the first one is where the Echo is, not a change */
    if (!sync_volume || v == was) return;
    if (last_volset >= 0 && abs(v - last_volset) <= 1 && now_ms() - last_volset_ms < 3000) return;   /* our own, from Spotify */
    char b[32]; int why = 0, n = snprintf(b, sizeof b, "%u %d\n", ++cmd_seq, v);
    hm_store_put("vol", b, (size_t)n, &why);
}

static void on_net(void *ctx, uint32_t a, uint32_t m, int up) { (void)ctx; (void)m; me = up ? a : 0; }

static void on_config(void *ctx, const struct hm_setting *s, int n)
{
    (void)ctx;
    for (int i = 0; i < n; i++) if (!strcmp(s[i].name, "volume_sync")) sync_volume = strcmp(s[i].value, "0") != 0;
}

static void kv(const char *buf, const char *key, char *out, size_t cap)
{
    size_t kl = strlen(key); const char *p = buf;
    out[0] = 0;
    while (p && *p) {
        if (!strncmp(p, key, kl) && p[kl] == '=') {
            const char *e = strchr(p + kl + 1, '\n'); size_t l = e ? (size_t)(e - p - kl - 1) : strlen(p + kl + 1);
            if (l >= cap) l = cap - 1;
            memcpy(out, p + kl + 1, l); out[l] = 0; return;
        }
        p = strchr(p, '\n'); if (p) p++;
    }
}

static void read_status(void)
{
    char buf[2048], v[256], t[128], a[128]; size_t len = 0;
    if (hm_store_get("status", buf, sizeof buf - 1, &len) != 0) {
        if (strcmp(st_line, "service not running")) { snprintf(st_line, sizeof st_line, "service not running"); hm_entity_state("status", st_line); }
        return;
    }
    if (len > sizeof buf - 1) len = sizeof buf - 1;
    buf[len] = 0;
    kv(buf, "line", v, sizeof v);
    if (strcmp(v, st_line)) { snprintf(st_line, sizeof st_line, "%s", v); hm_entity_state("status", v[0] ? v : "unknown"); }
    kv(buf, "title", t, sizeof t); kv(buf, "artist", a, sizeof a);
    snprintf(v, sizeof v, "%s%s%s", t, t[0] && a[0] ? " - " : "", a);
    if (strcmp(v, st_track)) { snprintf(st_track, sizeof st_track, "%s", v); hm_entity_state("now_playing", v[0] ? v : "-"); }
    if (strcmp(t, title) || strcmp(a, artist)) {
        snprintf(title, sizeof title, "%s", t); snprintf(artist, sizeof artist, "%s", a);
        if (mstate == HM_MUSIC_PLAYING || mstate == HM_MUSIC_PAUSED) hm_music_state(mstate, title[0] ? title : "Spotify", artist[0] ? artist : "Spotify Connect");
    }
    kv(buf, "days", v, sizeof v);
    if (strcmp(v, st_days)) { snprintf(st_days, sizeof st_days, "%s", v); if (v[0]) hm_entity_state("days_left", v); }
    kv(buf, "version", v, sizeof v);
    if (strcmp(v, st_version)) { snprintf(st_version, sizeof st_version, "%s", v); if (v[0]) hm_entity_state("version", v); }
}

static void on_action(void *ctx, const char *name, int from, const struct hm_arg *a, int n)
{
    (void)ctx; (void)from; (void)a; (void)n;
    if (!strcmp(name, "update")) { put_cmd("update"); hm_entity_state("status", "update asked: downloading the newest Soloist build"); }
    else if (!strcmp(name, "restart")) { put_cmd("restart"); hm_entity_state("status", "restart asked"); }
}

static void on_tick(void *ctx)
{
    int why = 0;
    (void)ctx;
    if (udp < 0) {
        udp = hm_udp_open(HM_CAP_NET_UDP, 0, &udp_h, &udp_port, &why);
        if (udp >= 0) { int rb = 512 * 1024; setsockopt(udp, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb); hm_watch(udp, on_udp); hm_log("listening for Soloist's audio on UDP %d", udp_port); }
        else hm_log("no UDP port (%d)", why);
    }
    long long t = now_ms();
    if (!lis_port && t - lis_try_ms >= 30000) {
        lis_try_ms = t;
        if (hm_listen(0, &lis_port, &why) < 0) { lis_port = 0; hm_log("no TCP port (%d): the timed tap over UDP only", why); }
        else hm_log("listening for Soloist's audio on TCP %d", lis_port);
    }
    /* Soloist stopped writing without saying so (an underrun, a crash): free the speaker after 2 s */
    if (mstate == HM_MUSIC_PLAYING && !r_len && t - last_pcm_ms > 2000) { say(HM_MUSIC_PAUSED); soloist_playing = 0; }
    if (t - last_status_ms >= 2000) { last_status_ms = t; read_status(); }
    /* (0.1.8) read again whenever the ring has room, playing or not: never left unwatched while the shim waits */
    if (tcpfd >= 0) on_tcp(NULL, tcpfd);
    credit_send(1);
    if (tcp_in && t - pc_log_t >= DRIFT_LOG_MS) {
        pc_log_t = t;
        hm_log("audio: credit-paced, ring %.0f ms (target %d), downstream %.0f ms, underruns %u, waits %u, connections %u%s, stale dropped %u, udp lost %u, shim restarts %u, mode changes %u",
               r_len * 1000.0 / bps(), TCP_TARGET_MS, downstream_ms(), pc_underruns, pc_lazy, pc_conns, tcpfd >= 0 ? " (up)" : " (down)", pc_stale, pc_lost, pc_restarts, pc_modes);
    }
}

static void on_ready(void *ctx)
{
    (void)ctx;
    unsigned r = 0; hm_random(&r, sizeof r); cmd_seq = r & 0xffffff;
    hm_entity_state("status", "starting");
}

int main(void)
{
    static const struct hm_callbacks cb = { .config = on_config, .ready = on_ready, .tick = on_tick, .music_writable = on_writable,
                                            .music_cmd = on_cmd, .music_pos = on_music_pos, .volume = on_volume, .net = on_net, .action = on_action,
                                            .accepted = on_accepted };
    return hm_run(&cb, NULL) ? 1 : 0;
}
