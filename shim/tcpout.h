/* tcpout.h: the shim's credit channel to the hassmic plugin (0.1.10), shared by the shim and the host tests.
 *
 * 0.1.7 to 0.1.9 sent Soloist's PCM over a TCP stream on the Echo's own address (lo).  On the device that stream
 * stalled again and again: the plugin's receive window shut with its rx_queue at 0 (the sender sat in the zero-window
 * probe with 30 to 64 kB queued), the shim gave the stream up after TO_STALL_MS and went back to the timed tap, so the
 * plugin flipped between its two paths every 10 to 30 s, each flip audible.  The other direction always worked.
 *
 * So (0.1.10) the PCM goes over UDP again (datagram type 'Q', sent by the shim, see soloshim.c) and this TCP connection
 * carries only what the plugin tells back: u32 le, the PCM bytes of this connection that have left its ring.  The shim
 * keeps at most TO_WIN_MS of audio beyond that in flight, so Soloist is paced by the speaker's clock (the plugin drains
 * the ring at the DAC's pace), with no queue of the kernel's to guess at and no TCP window in the way.  UDP on lo does
 * not lose datagrams while at most TO_WIN_MS is in the socket (the receive buffer is 512 kB); the plugin counts a
 * gap in the datagram numbers as received, so a loss never shuts the window for good.
 *
 * The connection is never written to by the shim.  Never blocks: a non-blocking socket, connect() polled.  A
 * connection whose credit does not come within TO_CREDIT_MS after connecting (a plugin from before 0.1.9) is dropped
 * and tried again after a minute; one whose window stays shut with no credit for TO_STALL_MS (a hung plugin) is
 * dropped and tried again after TO_RETRY_MS.  While there is none, the caller does as before (the timed tap, 'P').
 * MIT licence. */
#ifndef SOLOSHIM_TCPOUT_H
#define SOLOSHIM_TCPOUT_H
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define TO_WIN_MS       600         /* audio in flight beyond what the plugin played: above its 200 ms prebuffer, under its 1.2 s cut */
#define TO_STALL_MS     20000       /* window shut and no credit this long: the plugin is hung or gone */
#define TO_CREDIT_MS    1500        /* the first credit comes at once from a 0.1.9 plugin */
#define TO_RETRY_MS     1000
#define TO_CONNECT_MS   2000

struct tcpout {
    int fd, state;                  /* state 0 none, 1 connecting, 2 up */
    struct sockaddr_in to;
    long long next_try, conn_t, credit_t;
    unsigned rate, ch;
    uint16_t epoch;
    unsigned long long connects, drops, stalls;
    uint32_t pcm_sent, freed;       /* PCM bytes sent (as datagrams) on this connection; the plugin's last credit */
    int credit;                     /* the plugin has sent credit: paced on it */
    unsigned char cb[4]; int cb_len;
    char why[96];                   /* the last change of state, for the caller's log */
    int changed;
};

static long long to_now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000; }

static void to_init(struct tcpout *t) { memset(t, 0, sizeof *t); t->fd = -1; }
static void to_say(struct tcpout *t, const char *w) { snprintf(t->why, sizeof t->why, "%s", w); t->changed = 1; }
static void to_close(struct tcpout *t, long long now, long long retry, const char *w)
{
    if (t->fd >= 0) close(t->fd);
    if (t->state == 2) t->drops++;
    t->fd = -1; t->state = 0; t->credit = 0; t->cb_len = 0; t->next_try = now + retry;
    to_say(t, w);
}
static void to_format(struct tcpout *t, unsigned rate, unsigned ch) { t->rate = rate; t->ch = ch; }

static int32_t to_inflight(const struct tcpout *t) { int32_t d = (int32_t)(t->pcm_sent - t->freed); return d < 0 ? 0 : d; }
static size_t to_window(const struct tcpout *t) { return (size_t)t->rate * t->ch * 2 * TO_WIN_MS / 1000; }

/* the connection's upkeep: connect, finish connecting, take the plugin's credit, notice its end.  IP: network order;
 * PORT 0: none.  1 while it is up */
static int to_service(struct tcpout *t, uint32_t ip, int port, long long now)
{
    if (!port || !ip) { if (t->state) to_close(t, now, 0, "no TCP port for the plugin"); return 0; }
    if (t->state && (t->to.sin_addr.s_addr != ip || t->to.sin_port != htons((uint16_t)port))) to_close(t, now, 0, "the plugin's address changed");
    if (t->state == 0) {
        if (now < t->next_try) return 0;
        memset(&t->to, 0, sizeof t->to); t->to.sin_family = AF_INET; t->to.sin_addr.s_addr = ip; t->to.sin_port = htons((uint16_t)port);
        t->fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (t->fd < 0) { t->next_try = now + TO_RETRY_MS; return 0; }
        int one = 1; setsockopt(t->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        t->conn_t = now; t->state = 1;
        if (connect(t->fd, (struct sockaddr *)&t->to, sizeof t->to) && errno != EINPROGRESS) { to_close(t, now, TO_RETRY_MS, "no TCP connection to the plugin"); return 0; }
    }
    if (t->state == 1) {
        struct pollfd p = { t->fd, POLLOUT, 0 }; int err = 0; socklen_t el = sizeof err;
        if (poll(&p, 1, 0) == 1) {
            if (getsockopt(t->fd, SOL_SOCKET, SO_ERROR, &err, &el) || err) { to_close(t, now, TO_RETRY_MS, "the plugin refused the TCP connection"); return 0; }
            t->state = 2; t->conn_t = t->credit_t = now; t->connects++;
            t->pcm_sent = t->freed = 0; t->credit = 0; t->cb_len = 0;
            to_say(t, "connected to the plugin over TCP");
        } else if (now - t->conn_t > TO_CONNECT_MS) { to_close(t, now, TO_RETRY_MS, "the TCP connection to the plugin timed out"); return 0; }
        else return 0;
    }
    for (;;) {   /* the plugin's credit messages (u32 le); EOF or an error: its end */
        unsigned char rb[256];
        ssize_t n = recv(t->fd, rb, sizeof rb, MSG_DONTWAIT);
        if (n > 0) {
            for (ssize_t i = 0; i < n; i++) {
                t->cb[t->cb_len++] = rb[i];
                if (t->cb_len == 4) {
                    t->freed = (uint32_t)t->cb[0] | (uint32_t)t->cb[1] << 8 | (uint32_t)t->cb[2] << 16 | (uint32_t)t->cb[3] << 24;
                    t->cb_len = 0; t->credit_t = now;
                    if (!t->credit) { t->credit = 1; to_say(t, "tcp: credit from the plugin (it reads everything)"); }
                }
            }
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) { to_close(t, now, TO_RETRY_MS, "the plugin closed the TCP connection"); return 0; }
        break;
    }
    if (t->state == 2 && !t->credit && now - t->conn_t > TO_CREDIT_MS) {
        to_close(t, now, 60000, "the plugin sends no credit (an old plugin): the timed tap");
        return 0;
    }
    if (t->state == 2 && t->credit && (size_t)to_inflight(t) >= to_window(t) && now - t->credit_t > TO_STALL_MS) {
        t->stalls++;
        to_close(t, now, TO_RETRY_MS, "the plugin gives no credit: back to the timed tap");
        return 0;
    }
    return t->state == 2;
}

/* PCM bytes (s16) Soloist may write now: the window, less what is in flight */
static size_t to_room(const struct tcpout *t)
{
    if (t->state != 2 || !t->credit) return 0;
    size_t win = to_window(t), in = (size_t)to_inflight(t);
    return in >= win ? 0 : win - in;
}

/* a flush: the plugin clears its ring (and counts all of it as played), our count of what is in flight stays right */
static void to_flush(struct tcpout *t) { t->epoch++; }
#endif
