#define _GNU_SOURCE
#include "../../shim/tcpout.h"
#include <stdlib.h>
/* Host smoke test of the shim's credit channel (tcpout.h, 1.0.0: TCP carries only the plugin's credit, the PCM goes
 * over UDP as 'Q').  A model plugin listens on loopback and answers as the plugin does: u32 le, the PCM bytes of this
 * connection that have left its ring.  Checks: no room before the first credit; the 600 ms window; credit split over
 * two reads; a credit message split over two reads; the plugin closing (reconnect after TO_RETRY_MS); a plugin that
 * sends no credit (dropped after TO_CREDIT_MS, tried again after a minute); a window shut with no credit for
 * TO_STALL_MS (dropped, retried after TO_RETRY_MS); the plugin's port gone. */
#define BPS 176400                              /* 44.1 kHz, stereo, s16 */
static int fails;
#define CHECK(c, ...) do { if (c) printf("ok   " __VA_ARGS__); else { printf("FAIL " __VA_ARGS__); fails++; } printf("\n"); } while (0)
static void nap(int ms) { usleep(ms * 1000); }

static int listener(int *port)
{
    int ls = socket(AF_INET, SOCK_STREAM, 0), one = 1; setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, 4);
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(0x7f000001);
    bind(ls, (void *)&a, sizeof a); listen(ls, 4);
    socklen_t al = sizeof a; getsockname(ls, (void *)&a, &al); *port = ntohs(a.sin_port);
    return ls;
}
/* the shim's side, as soloshim.c drives it: 1 while the credit channel is up */
static int service(struct tcpout *t, int port) { return to_service(t, htonl(0x7f000001), port, to_now_ms()); }
static int up_within(struct tcpout *t, int port, int ms)
{
    for (int i = 0; i <= ms; i += 10) { if (service(t, port)) return 1; nap(10); }
    return 0;
}
static int accept_within(int ls, int ms)
{
    fcntl(ls, F_SETFL, O_NONBLOCK);
    for (int i = 0; i <= ms; i += 10) { int fd = accept(ls, 0, 0); if (fd >= 0) return fd; nap(10); }
    return -1;
}
static void credit(int fd, uint32_t v, size_t from, size_t n)   /* bytes [from, from+n) of the u32 le message */
{
    unsigned char b[4] = { (unsigned char)v, (unsigned char)(v >> 8), (unsigned char)(v >> 16), (unsigned char)(v >> 24) };
    if (send(fd, b + from, n, 0) != (ssize_t)n) { printf("FAIL send credit\n"); fails++; }
}
/* the shim sends n PCM bytes as 'Q' datagrams and counts them, as soloshim.c does */
static void sent(struct tcpout *t, size_t n) { t->pcm_sent += (uint32_t)n; }
/* poll until the channel is down or ms pass: 1 if it went down */
static int down_within(struct tcpout *t, int port, int ms)
{
    for (int i = 0; i <= ms; i += 20) { if (!service(t, port)) return 1; nap(20); }
    return 0;
}

int main(void)
{
    setvbuf(stdout, 0, _IONBF, 0);
    int port, ls = listener(&port);
    static struct tcpout t; to_init(&t); to_format(&t, 44100, 2);
    size_t win = (size_t)BPS * TO_WIN_MS / 1000;
    CHECK(to_room(&t) == 0, "no connection: no room");

    /* connect, first credit */
    CHECK(up_within(&t, port, 1000) && t.connects == 1, "connected to the model plugin");
    int fd = accept_within(ls, 1000);
    CHECK(fd >= 0, "the model plugin accepted it");
    CHECK(service(&t, port) && !t.credit && to_room(&t) == 0, "connected, no credit yet: no room");
    credit(fd, 0, 0, 4); nap(50);
    CHECK(service(&t, port) && t.credit && to_room(&t) == win, "first credit: room = the %d ms window (%zu B)", TO_WIN_MS, win);

    /* the window: send all of it, then credit frees part of it */
    sent(&t, win);
    CHECK(to_inflight(&t) == (int32_t)win && to_room(&t) == 0, "window full: no room (inflight %d)", to_inflight(&t));
    credit(fd, 40000, 0, 4); nap(50); service(&t, port);
    CHECK(t.freed == 40000 && to_room(&t) == 40000, "credit 40000: room 40000 (%zu)", to_room(&t));
    sent(&t, 10000);
    credit(fd, 45000, 0, 2); nap(50); service(&t, port);          /* half a message */
    CHECK(t.freed == 40000 && to_room(&t) == 30000, "half a credit message: not taken yet (room %zu)", to_room(&t));
    credit(fd, 45000, 2, 2); nap(50); service(&t, port);
    CHECK(t.freed == 45000 && to_room(&t) == 35000, "its other half: credit 45000 (room %zu)", to_room(&t));
    unsigned char two[8]; uint32_t a = 50000, b = 60000;          /* two messages in one read */
    for (int i = 0; i < 4; i++) { two[i] = (unsigned char)(a >> (8 * i)); two[4 + i] = (unsigned char)(b >> (8 * i)); }
    send(fd, two, 8, 0); nap(50); service(&t, port);
    CHECK(t.freed == 60000 && to_room(&t) == 50000, "two credit messages in one read: the last counts (room %zu)", to_room(&t));
    credit(fd, t.pcm_sent, 0, 4); nap(50); service(&t, port);     /* everything sent has left the ring */
    CHECK(to_inflight(&t) == 0 && to_room(&t) == win, "credit = pcm_sent: in flight 0, full window");
    to_flush(&t);
    CHECK(t.epoch == 1, "flush counts an epoch");

    /* the plugin closes: dropped, reconnected after TO_RETRY_MS, counters start again */
    close(fd);
    CHECK(down_within(&t, port, 1000) && t.drops == 1 && to_room(&t) == 0, "plugin closed: channel down (%s)", t.why);
    long long t0 = to_now_ms();
    CHECK(!service(&t, port), "not reconnected at once");
    CHECK(up_within(&t, port, 3000), "reconnected after %lld ms", to_now_ms() - t0);
    fd = accept_within(ls, 1000);
    CHECK(fd >= 0 && t.pcm_sent == 0 && t.freed == 0 && !t.credit, "new connection: counts start again, no credit yet");
    credit(fd, 0, 0, 4); nap(50);
    CHECK(service(&t, port) && to_room(&t) == win, "credit on the new connection: room again");

    /* a plugin that sends no credit (before 0.1.9): dropped after TO_CREDIT_MS, next try after a minute */
    close(fd);
    down_within(&t, port, 1000);
    up_within(&t, port, 3000); fd = accept_within(ls, 1000);
    t0 = to_now_ms();
    CHECK(down_within(&t, port, TO_CREDIT_MS + 1000) && to_now_ms() - t0 >= TO_CREDIT_MS - 50, "no credit: dropped after %lld ms (%s)", to_now_ms() - t0, t.why);
    close(fd);
    CHECK(t.next_try - to_now_ms() > 50000, "and tried again only after a minute");
    t.next_try = to_now_ms();                                    /* do not wait the minute */

    /* window shut and no credit for TO_STALL_MS: dropped, retried after TO_RETRY_MS */
    CHECK(up_within(&t, port, 1000), "connected again");
    fd = accept_within(ls, 1000);
    credit(fd, 0, 0, 4); nap(50); service(&t, port);
    sent(&t, win);
    nap(300); CHECK(service(&t, port) && to_room(&t) == 0, "window shut, credit recent: still up");
    t0 = to_now_ms();
    CHECK(down_within(&t, port, TO_STALL_MS + 2000) && t.stalls == 1, "window shut, no credit: dropped after %lld ms (%s)", to_now_ms() - t0, t.why);
    CHECK(t.next_try - to_now_ms() <= TO_RETRY_MS, "retried after TO_RETRY_MS");
    close(fd);

    /* the plugin's port gone */
    CHECK(!to_service(&t, htonl(0x7f000001), 0, to_now_ms()) && t.state == 0 && to_room(&t) == 0, "no TCP port: down");

    close(ls);
    printf(fails ? "\n%d FAILED\n" : "\nALL OK\n", fails);
    return fails ? 1 : 0;
}
