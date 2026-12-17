/* pace-sim: a Soloist-like writer for the host test of the paced tap (shim/pace.h), against the real plugin under
 * tests/paced/broker.py.  Every 10 ms it asks how much it may write (as Soloist's PulseAudio driver asks
 * pa_stream_writable_size), writes at most 100 ms of a 997 Hz sine as the shim's datagrams, and prints what happened.
 *   pace-sim PORTFILE SECS [PAUSE_AT PAUSE_LEN FLUSH_AT]
 * PORTFILE holds the plugin's UDP port (re-read every second, as the shim re-reads the tap file).  After FLUSH_AT the
 * sine is twice as loud: the analysis finds when the new audio reaches the speaker. */
#define _GNU_SOURCE
#include "../../shim/pace.h"
#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <sys/socket.h>

static int fd; static struct sockaddr_in to; static uint32_t seq;
static double mono(void) { return pace_now_us() / 1e6; }
static void dg(char ty, const void *p, size_t n)
{
    unsigned char b[12 + 8192]; uint32_t r = 44100, s = seq++;
    b[0] = 'S'; b[1] = 'O'; b[2] = (unsigned char)ty; b[3] = 2; memcpy(b + 4, &r, 4); memcpy(b + 8, &s, 4);
    if (n) memcpy(b + 12, p, n);
    sendto(fd, b, 12 + n, MSG_DONTWAIT, (struct sockaddr *)&to, sizeof to);
}
static int readport(const char *f) { int p = 0; FILE *x = fopen(f, "r"); if (x) { if (fscanf(x, "%d", &p) != 1) p = 0; fclose(x); } return p; }

int main(int argc, char **argv)
{
    const char *pfile = argv[1]; double secs = atof(argv[2]);
    double pause_at = argc > 5 ? atof(argv[3]) : -1, pause_len = argc > 5 ? atof(argv[4]) : 0, flush_at = argc > 5 ? atof(argv[5]) : -1;
    struct pace pc; memset(&pc, 0, sizeof pc); pc.fd4 = pc.fd6 = -1;
    fd = socket(AF_INET, SOCK_DGRAM, 0);
    memset(&to, 0, sizeof to); to.sin_family = AF_INET; to.sin_addr.s_addr = htonl(0x7F000001);
    double t0 = mono(), last_port = -10, last_ok = t0, longest = 0, last_log = t0, legacy_tok = 0.4 * 44100, tl = t0;
    unsigned long long pos = 0, total = 0; int port = 0, paused = 0, flushed = 0, mode = -2; double amp = 8000;
    printf("EV start %.6f\n", t0);
    unsigned char on = 1; 
    while (mono() - t0 < secs) {
        double t = mono();
        if (t - last_port >= 1) { last_port = t; int p = readport(pfile); if (p != port) { port = p; to.sin_port = htons((uint16_t)p); pace_init(&pc, p, 44100, 4); printf("EV port %d %.6f\n", p, t); } }
        if (pause_at >= 0 && !paused && t - t0 >= pause_at && t - t0 < pause_at + pause_len) { on = 0; dg('C', &on, 1); paused = 1; printf("EV pause %.6f\n", t); }
        if (paused == 1 && t - t0 >= pause_at + pause_len) { on = 1; dg('C', &on, 1); paused = 2; printf("EV resume %.6f\n", t); last_ok = t; }
        if (flush_at >= 0 && !flushed && t - t0 >= flush_at) { dg('X', NULL, 0); pace_reset(&pc); amp = 16000; flushed = 1; printf("EV flush %.6f\n", t); }
        long room = pace_room(&pc);
        legacy_tok += (t - tl) * 44100; if (legacy_tok > 0.4 * 44100) legacy_tok = 0.4 * 44100; tl = t;
        int m = room >= 0 ? (pc.stalled ? 1 : 2) : 0;
        if (m != mode) { printf("EV mode %s %.6f\n", m == 2 ? "paced" : m == 1 ? "stalled" : "timed", t); mode = m; }
        if (room < 0) room = (long)legacy_tok;
        if (paused == 1) room = 0;
        if (room > 4410) room = 4410;
        if (room > 0) {
            static int16_t buf[4410 * 2];
            for (long i = 0; i < room; i++) { int16_t v = (int16_t)lrint(amp * sin(2 * M_PI * 997 * (double)(pos + i) / 44100)); buf[2 * i] = buf[2 * i + 1] = v; }
            unsigned dgf = PACE_DG_BYTES / 4;
            for (long i = 0; i < room; i += dgf) { long n = room - i < dgf ? room - i : dgf; dg(m ? 'B' : 'P', buf + 2 * i, (size_t)n * 4); }
            if (m) pace_wrote(&pc, (unsigned long)room); else legacy_tok -= room;
            pos += (unsigned long long)room; total += (unsigned long long)room;
            if (!total || room) { if (t - last_ok > longest && paused != 1) longest = t - last_ok; last_ok = t; }
        }
        if (t - last_log >= 1) { last_log = t; printf("S %.3f sent %.3f s rxq %ld room %ld stalled %d stalls %llu longest_wait %.3f\n", t - t0, total / 44100.0, pc.real_rq, room, pc.stalled, pc.stalls, longest); fflush(stdout); }
        struct timespec ts = { 0, 10000000 }; nanosleep(&ts, NULL);
    }
    printf("END sent %.3f s in %.3f s, longest wait between writes %.3f s, stalls %llu\n", total / 44100.0, mono() - t0, longest, pc.stalls);
    return 0;
}
