/* soloshim: loaded into Spotify Soloist (glibc, armhf) in place of libpulse.so.0, forwarding everything to the real
 * libpulse.  It does two things and nothing else:
 *   1. bind(): the first TCP listener Soloist opens on port 0 of "any address" (its Spotify Connect / zeroconf HTTP
 *      server) gets the fixed port in $SOLOIST_ZC_PORT, so the firewall can admit exactly that port.
 *   2. a tap: every PCM buffer Soloist hands to PulseAudio (pa_stream_write, before PulseAudio applies the volume) is
 *      also sent as UDP datagrams to the hassmic plugin "soloist" on this Echo's own address (address and port read
 *      from $SOLOIST_TAP_FILE, "a.b.c.d port", re-read when it changes); cork/flush/disconnect and the volume Soloist
 *      sets go along as small control datagrams.  PulseAudio itself plays into a null sink: the plugin is what plays.
 *   3. (1.0.0) credit-paced audio: when the tap file names the plugin's TCP port (a fourth word), the shim keeps a TCP
 *      connection to it that carries only the plugin's credit back, and sends the PCM over UDP as datagrams of type
 *      'Q', straight into the plugin's ring (tcpout.h).  pa_stream_writable_size says how much fits in the credit
 *      window (at most 600 ms of audio in flight beyond the last credit), so Soloist is paced by what the plugin plays
 *      (at the speaker's clock), not by the null sink (the system clock).  The null sink is fed exactly what it asks
 *      for (the PCM, or silence where Soloist wrote less), so PulseAudio neither underruns nor overflows and Soloist's
 *      own timing and underrun logic keep working.  Control (cork, flush, volume) stays on UDP, at once.  No TCP port,
 *      no connection, or a plugin that gives no credit: the old timed tap (type 'P').
 * Datagram: "SO" type(1) channels(1) rate(u32 le) seq(u32 le), then the payload (type 'P' timed tap, 'Q' paced by credit: s16le interleaved; 'X':
 * the new epoch, u16 le).
 * MIT licence. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <pulse/pulseaudio.h>
#include "tcpout.h"

#define SHIM_LOG(...) do { if (dbg) { fprintf(stderr, "soloshim: " __VA_ARGS__); fputc('\n', stderr); } } while (0)
static int dbg = -1;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

/* ---------- 1. the fixed zeroconf port ---------- */
typedef int (*bind_f)(int, const struct sockaddr *, socklen_t);
static int zc_done4, zc_done6;
int bind(int fd, const struct sockaddr *a, socklen_t len)
{
    static bind_f real;
    if (!real) real = (bind_f)dlsym(RTLD_NEXT, "bind");
    const char *p = getenv("SOLOIST_ZC_PORT");
    int type = 0; socklen_t tl = sizeof type;
    if (p && *p && a && getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl) == 0 && type == SOCK_STREAM) {
        int port = atoi(p);
        if (port > 0 && port < 65536) {
            if (a->sa_family == AF_INET && len >= sizeof(struct sockaddr_in) && !zc_done4) {
                const struct sockaddr_in *s = (const struct sockaddr_in *)a;
                if (s->sin_port == 0 && s->sin_addr.s_addr == htonl(INADDR_ANY)) {
                    struct sockaddr_in c = *s; c.sin_port = htons((uint16_t)port);
                    int one = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
                    if (real(fd, (struct sockaddr *)&c, sizeof c) == 0) { zc_done4 = 1; fprintf(stderr, "soloshim: zeroconf listener on fixed port %d\n", port); return 0; }
                    fprintf(stderr, "soloshim: fixed port %d not free (%s), left to the kernel\n", port, strerror(errno));
                }
            } else if (a->sa_family == AF_INET6 && len >= sizeof(struct sockaddr_in6) && !zc_done6) {
                const struct sockaddr_in6 *s = (const struct sockaddr_in6 *)a;
                if (s->sin6_port == 0 && !memcmp(&s->sin6_addr, &in6addr_any, sizeof in6addr_any)) {
                    struct sockaddr_in6 c = *s; c.sin6_port = htons((uint16_t)port);
                    int one = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
                    if (real(fd, (struct sockaddr *)&c, sizeof c) == 0) { zc_done6 = 1; fprintf(stderr, "soloshim: zeroconf listener (v6) on fixed port %d\n", port); return 0; }
                }
            }
        }
    }
    return real(fd, a, len);
}

/* ---------- 2. the tap ---------- */
static void *real_pulse(void)
{
    static void *h;
    if (!h) h = dlopen("/lib/libpulse.so.0", RTLD_NOW | RTLD_NOLOAD);
    if (!h) h = dlopen("/lib/libpulse.so.0", RTLD_NOW);
    return h;
}

static int tap_fd = -1;
static struct sockaddr_in tap_to;
static int tap_ok;
static time_t tap_checked;
static uint32_t seq;
static pa_stream *tap_stream;            /* the stream we tap: the latest one connected for playback */
static pa_sample_spec tap_ss;
static int last_pct = -1, corked = 1;
static int paced;                         /* the tap stream goes over TCP, paced by the plugin; else as before */
static struct tcpout tc;
static int tc_port, tc_inited;
static int volmap_cubic = -1;             /* -1: SOLOIST_VOLMAP's; the tap file's third word ("linear"/"cubic") wins */

static void tap_refresh(void)
{
    /* re-read at most every 2 s: the service rewrites the file when the Echo's address or the plugin's port changes */
    time_t now = time(NULL);
    if (tap_checked && now - tap_checked < 2 && now >= tap_checked) return;
    tap_checked = now;
    const char *f = getenv("SOLOIST_TAP_FILE");
    char ip[64] = "", vm[16] = ""; int port = 0, tport = 0; struct sockaddr_in to;
    FILE *fp = f ? fopen(f, "r") : NULL;
    if (!fp) { if (tap_ok) SHIM_LOG("tap off (no %s)", f ? f : "SOLOIST_TAP_FILE"); tap_ok = 0; return; }
    if (fscanf(fp, "%63s %d %15s %d", ip, &port, vm, &tport) < 2) port = 0;
    if (vm[0]) volmap_cubic = !strcmp(vm, "cubic");
    fclose(fp);
    memset(&to, 0, sizeof to); to.sin_family = AF_INET; to.sin_port = htons((uint16_t)port);
    int ok = port > 0 && port < 65536 && inet_pton(AF_INET, ip, &to.sin_addr) == 1;
    if (ok != tap_ok || memcmp(&to, &tap_to, sizeof to)) SHIM_LOG("tap -> %s:%d (%s)", ip, port, ok ? "on" : "off");
    if (!ok || tport <= 0 || tport > 65535) tport = 0;
    if (tport != tc_port) SHIM_LOG("tcp -> %s:%d", ip, tport);
    tap_to = to; tap_ok = ok; tc_port = tport;
    if (tap_fd < 0) {
        tap_fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
        if (tap_fd >= 0) { int sz = 1 << 20; setsockopt(tap_fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof sz); }
    }
}

static int tap_send(char type, const void *payload, size_t n)
{
    unsigned char b[12 + 8192];
    tap_refresh();
    if (!tap_ok || tap_fd < 0 || n > 8192) return -1;
    uint32_t rate = tap_ss.rate, s = seq++;
    b[0] = 'S'; b[1] = 'O'; b[2] = (unsigned char)type; b[3] = tap_ss.channels;
    memcpy(b + 4, &rate, 4); memcpy(b + 8, &s, 4);
    if (n) memcpy(b + 12, payload, n);
    return (int)sendto(tap_fd, b, 12 + n, MSG_DONTWAIT, (struct sockaddr *)&tap_to, sizeof tap_to);
}

static int16_t to16f(float f) { if (f >= 1.0f) return 32767; if (f <= -1.0f) return -32768; return (int16_t)lrintf(f * 32767.0f); }

static void emit(const void *p, size_t n)
{
    if (paced) { if (tap_send('Q', p, n) > 0) tc.pcm_sent += (uint32_t)n; }
    else tap_send('P', p, n);
}

static void tap_pcm(const void *data, size_t nbytes)
{
    int16_t out[4096]; size_t k = 0;
    const unsigned char *p = data;
    size_t fb = (size_t)tap_ss.channels * 2, cap = fb ? 8192 / fb * fb : 8192, ks = cap / 2;
    switch (tap_ss.format) {
    case PA_SAMPLE_S16LE:
        while (nbytes) { size_t n = nbytes > cap ? cap : nbytes; emit(p, n & ~(size_t)1); p += n; nbytes -= n; }
        return;
    case PA_SAMPLE_FLOAT32LE: {
        const float *f = data; size_t n = nbytes / 4;
        for (size_t i = 0; i < n; i++) { out[k++] = to16f(f[i]); if (k == ks) { emit(out, k * 2); k = 0; } }
        break; }
    case PA_SAMPLE_S32LE: {
        const int32_t *f = data; size_t n = nbytes / 4;
        for (size_t i = 0; i < n; i++) { out[k++] = (int16_t)(f[i] >> 16); if (k == ks) { emit(out, k * 2); k = 0; } }
        break; }
    default: return;
    }
    if (k) emit(out, k * 2);
}

static size_t frame_bytes(const pa_sample_spec *ss)
{
    size_t b = ss->format == PA_SAMPLE_S16LE ? 2 : (ss->format == PA_SAMPLE_FLOAT32LE || ss->format == PA_SAMPLE_S32LE) ? 4 : 0;
    return b * ss->channels;
}

/* (with mu) the TCP stream's upkeep: the frames it can take now, or -1 while there is none (then the timed tap) */
static long tcp_check(void)
{
    tap_refresh();
    if (!tc_inited) {
        to_init(&tc); tc_inited = 1;
    }
    if (!frame_bytes(&tap_ss)) return -1;
    if (tc.rate != tap_ss.rate || tc.ch != tap_ss.channels) to_format(&tc, tap_ss.rate, tap_ss.channels);
    int up = to_service(&tc, tap_ok ? tap_to.sin_addr.s_addr : 0, tc_port, to_now_ms());
    if (tc.changed) { tc.changed = 0; fprintf(stderr, "soloshim: %s (port %d, connects %llu, drops %llu, stalls %llu)\n", tc.why, tc_port, tc.connects, tc.drops, tc.stalls); }
    return up ? (long)(to_room(&tc) / ((size_t)tap_ss.channels * 2)) : -1;
}

static void tap_volume(const pa_cvolume *v)
{
    static pa_volume_t (*avg)(const pa_cvolume *);
    if (!v) return;
    if (!avg) avg = (pa_volume_t (*)(const pa_cvolume *))dlsym(real_pulse(), "pa_cvolume_avg");
    if (!avg) return;
    double x = (double)avg(v) / PA_VOLUME_NORM; int pct;
    const char *m = getenv("SOLOIST_VOLMAP");
    tap_refresh();
    if (volmap_cubic == 1 || (volmap_cubic < 0 && m && !strcmp(m, "cubic"))) x = x * x * x;
    pct = (int)lround(x * 100.0); if (pct < 0) pct = 0; if (pct > 100) pct = 100;
    fprintf(stderr, "soloshim: volume raw %u -> %d%%\n", (unsigned)avg(v), pct);
    /* the second byte: 1 for the first report since Soloist started (its start volume, not a move of the slider:
     * the plugin answers it with the Echo's volume instead of following it) */
    static int reported;
    if (pct != last_pct || !reported) {
        unsigned char b[2] = { (unsigned char)pct, (unsigned char)!reported };
        last_pct = pct; tap_send('V', b, 2);
        if (tap_ok) reported = 1;
    }
}

#define REAL(name) static __typeof__(&name) real_##name; if (!real_##name) real_##name = (__typeof__(&name))dlsym(real_pulse(), #name)

static pthread_mutex_t ssmu = PTHREAD_MUTEX_INITIALIZER;
static struct { pa_stream *s; pa_sample_spec ss; } streams[8];
static void remember(pa_stream *s, const pa_sample_spec *ss)
{
    if (!s || !ss) return;
    pthread_mutex_lock(&ssmu);
    for (int i = 0; i < 8; i++) if (!streams[i].s || streams[i].s == s) { streams[i].s = s; streams[i].ss = *ss; break; }
    pthread_mutex_unlock(&ssmu);
}
static int recall(pa_stream *s, pa_sample_spec *ss)
{
    int r = -1;
    pthread_mutex_lock(&ssmu);
    for (int i = 0; i < 8; i++) if (streams[i].s == s) { *ss = streams[i].ss; r = 0; break; }
    pthread_mutex_unlock(&ssmu);
    return r;
}
static void forget(pa_stream *s)
{
    pthread_mutex_lock(&ssmu);
    for (int i = 0; i < 8; i++) if (streams[i].s == s) streams[i].s = NULL;
    pthread_mutex_unlock(&ssmu);
}

pa_stream *pa_stream_new(pa_context *c, const char *name, const pa_sample_spec *ss, const pa_channel_map *map)
{
    REAL(pa_stream_new);
    pa_stream *s = real_pa_stream_new(c, name, ss, map);
    remember(s, ss);
    return s;
}

pa_stream *pa_stream_new_with_proplist(pa_context *c, const char *name, const pa_sample_spec *ss, const pa_channel_map *map, pa_proplist *p)
{
    REAL(pa_stream_new_with_proplist);
    pa_stream *s = real_pa_stream_new_with_proplist(c, name, ss, map, p);
    remember(s, ss);
    return s;
}

int pa_stream_connect_playback(pa_stream *s, const char *dev, const pa_buffer_attr *attr, pa_stream_flags_t flags, const pa_cvolume *volume, pa_stream *sync)
{
    REAL(pa_stream_connect_playback);
    pa_buffer_attr a; pa_sample_spec ss;
    if (dbg < 0) dbg = getenv("SOLOSHIM_DEBUG") != NULL;
    pthread_mutex_lock(&mu);
    if (!recall(s, &ss)) { tap_stream = s; tap_ss = ss; }
    corked = (flags & PA_STREAM_START_CORKED) != 0;
    pthread_mutex_unlock(&mu);
    /* a short server-side buffer: what Soloist writes then reaches the tap at about playback pace, not in seconds-long
     * bursts the plugin's socket would drop (env SOLOSHIM_TLENGTH_MS, default 400; 0 leaves Soloist's own) */
    const char *t = getenv("SOLOSHIM_TLENGTH_MS"); int ms = t ? atoi(t) : 400;
    /* paced, PulseAudio's buffer is no longer on the audio's way (the null sink only keeps Soloist's clock and
     * underrun logic going): short, about what really sits between Soloist and the speaker, so the latency Soloist
     * reads from it is about the true one (env SOLOSHIM_PACED_TLENGTH_MS, default 300) */
    pthread_mutex_lock(&mu);
    if (s == tap_stream && (to_flush(&tc), tcp_check() >= 0)) { const char *pt = getenv("SOLOSHIM_PACED_TLENGTH_MS"); ms = pt ? atoi(pt) : 300; paced = 1; }
    else paced = 0;
    pthread_mutex_unlock(&mu);
    if (ms > 0 && ss.rate) {
        uint32_t want = (uint32_t)(ss.rate / 10 * (uint32_t)ms / 100) * (uint32_t)(ss.channels * (ss.format == PA_SAMPLE_S16LE ? 2 : 4));
        if (attr) a = *attr; else { a.maxlength = (uint32_t)-1; a.tlength = (uint32_t)-1; a.prebuf = (uint32_t)-1; a.minreq = (uint32_t)-1; a.fragsize = (uint32_t)-1; }
        if (a.tlength == (uint32_t)-1 || a.tlength > want) a.tlength = want;
        if (a.prebuf != (uint32_t)-1 && a.prebuf > a.tlength) a.prebuf = (uint32_t)-1;
        attr = &a; flags |= PA_STREAM_ADJUST_LATENCY;
    }
    SHIM_LOG("connect_playback rate %u ch %u fmt %d tlength %u", ss.rate, ss.channels, ss.format, attr ? attr->tlength : 0);
    tap_volume(volume);
    if (!corked) { unsigned char on = 1; tap_send('C', &on, 1); }
    return real_pa_stream_connect_playback(s, dev, attr, flags, volume, sync);
}

size_t pa_stream_writable_size(const pa_stream *s)
{
    REAL(pa_stream_writable_size);
    REAL(pa_stream_write);
    size_t rw = real_pa_stream_writable_size(s);
    if (s != tap_stream || rw == (size_t)-1) return rw;
    pthread_mutex_lock(&mu);
    long room = tcp_check();
    size_t fb = frame_bytes(&tap_ss);
    int was = paced;
    paced = room >= 0;
    if (was != paced) fprintf(stderr, "soloshim: %s\n", paced ? "tcp: paced by the plugin (backpressure)" : "timed tap: no TCP stream, the null sink's clock");
    pthread_mutex_unlock(&mu);
    if (!paced) return rw;
    size_t want = (size_t)room * fb;
    /* the null sink gets what it asks for: what Soloist will write now, and silence for the rest */
    if (!corked && rw > want) {
        static const unsigned char zero[16384];
        size_t z = (rw - want) / fb * fb;
        while (z) { size_t n = z > sizeof zero ? sizeof zero / fb * fb : z; if (real_pa_stream_write((pa_stream *)s, zero, n, NULL, 0, PA_SEEK_RELATIVE) < 0) break; z -= n; }
    }
    return want;
}

int pa_stream_write(pa_stream *s, const void *data, size_t nbytes, pa_free_cb_t free_cb, int64_t offset, pa_seek_mode_t seek)
{
    REAL(pa_stream_write);
    REAL(pa_stream_writable_size);
    int p = 0;
    if (s == tap_stream && data && nbytes) {
        pthread_mutex_lock(&mu);
        if (corked) { unsigned char on = 1; corked = 0; tap_send('C', &on, 1); }
        if (paced && (offset != 0 || seek != PA_SEEK_RELATIVE || tc.state != 2)) paced = 0;
        p = paced;
        tap_pcm(data, nbytes);
        pthread_mutex_unlock(&mu);
    }
    if (p) {
        /* paced: the plugin has it; PulseAudio (the null sink, nobody hears it) only what it asked for, so its buffer
         * never overflows when the speaker runs faster than the system clock */
        size_t fb = frame_bytes(&tap_ss), rw = real_pa_stream_writable_size(s), n = nbytes;
        if (rw != (size_t)-1 && n > rw) n = fb ? rw / fb * fb : rw;
        if (!n) { if (free_cb) free_cb((void *)data); return 0; }
        return real_pa_stream_write(s, data, n, free_cb, 0, PA_SEEK_RELATIVE);
    }
    return real_pa_stream_write(s, data, nbytes, free_cb, offset, seek);
}

pa_operation *pa_stream_cork(pa_stream *s, int b, pa_stream_success_cb_t cb, void *userdata)
{
    REAL(pa_stream_cork);
    if (s == tap_stream) {
        pthread_mutex_lock(&mu);
        unsigned char on = b ? 0 : 1; corked = !!b; tap_send('C', &on, 1);
        pthread_mutex_unlock(&mu);
    }
    return real_pa_stream_cork(s, b, cb, userdata);
}

pa_operation *pa_stream_flush(pa_stream *s, pa_stream_success_cb_t cb, void *userdata)
{
    REAL(pa_stream_flush);
    if (s == tap_stream) {
        pthread_mutex_lock(&mu);
        to_flush(&tc); unsigned char ep[2] = { (unsigned char)tc.epoch, (unsigned char)(tc.epoch >> 8) }; tap_send('X', ep, 2);
        pthread_mutex_unlock(&mu);
    }
    return real_pa_stream_flush(s, cb, userdata);
}

int pa_stream_disconnect(pa_stream *s)
{
    REAL(pa_stream_disconnect);
    pthread_mutex_lock(&mu);
    if (s == tap_stream) { tap_send('D', NULL, 0); to_flush(&tc); tap_stream = NULL; corked = 1; }
    pthread_mutex_unlock(&mu);
    forget(s);
    return real_pa_stream_disconnect(s);
}

pa_operation *pa_context_set_sink_input_volume(pa_context *c, uint32_t idx, const pa_cvolume *volume, pa_context_success_cb_t cb, void *userdata)
{
    REAL(pa_context_set_sink_input_volume);
    pthread_mutex_lock(&mu); tap_volume(volume); pthread_mutex_unlock(&mu);
    return real_pa_context_set_sink_input_volume(c, idx, volume, cb, userdata);
}

#if defined(__arm__)
/* Soloist's glibc runtime has no libgcc_s, so the int64->double helper the compiler emits for
 * (double)long long would be an unresolved symbol at load time. Provide it here, using only
 * 32-bit conversions that VFP does in hardware. */
__attribute__((visibility("hidden"))) double __aeabi_l2d(long long v)
{
    return (double)(int)(v >> 32) * 4294967296.0 + (double)(unsigned)(v & 0xffffffffu);
}
#endif
