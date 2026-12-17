/* soloist-fetch: download one URL over HTTPS to a file, with the certificate checked against a CA bundle.
 * The Echo has no curl program, but FireOS ships libcurl (with its TLS): this opens it at run time, so the helper is
 * a few kilobytes and links nothing of its own.   soloist-fetch URL OUTFILE CA_BUNDLE   (exit 0 = HTTP 2xx, whole file)
 * MIT licence. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef void CURL;
#define CURLOPT_WRITEDATA 10001
#define CURLOPT_URL 10002
#define CURLOPT_USERAGENT 10018
#define CURLOPT_CAINFO 10065
#define CURLOPT_FAILONERROR 45
#define CURLOPT_FOLLOWLOCATION 52
#define CURLOPT_MAXREDIRS 68
#define CURLOPT_SSL_VERIFYPEER 64
#define CURLOPT_SSL_VERIFYHOST 81
#define CURLOPT_CONNECTTIMEOUT 78
#define CURLOPT_LOW_SPEED_LIMIT 19
#define CURLOPT_LOW_SPEED_TIME 20
#define CURLOPT_NOSIGNAL 99
#define CURLOPT_WRITEFUNCTION 20011
#define CURLOPT_PROTOCOLS 181
#define CURLOPT_REDIR_PROTOCOLS 182
#define CURLINFO_RESPONSE_CODE 0x200002
#define CURLPROTO_HTTPS 2

static size_t sink(char *p, size_t s, size_t n, void *f) { return fwrite(p, s, n, (FILE *)f); }

int main(int argc, char **argv)
{
    if (argc != 4) { fprintf(stderr, "usage: %s URL OUTFILE CA_BUNDLE\n", argv[0]); return 2; }
    if (strncmp(argv[1], "https://", 8)) { fprintf(stderr, "https:// only\n"); return 2; }
    const char *libs[] = { "libcurl.so", "libcurl_nghttp2.so", "/system/lib/libcurl.so", NULL };
    void *h = NULL;
    for (int i = 0; libs[i] && !h; i++) h = dlopen(libs[i], RTLD_NOW);
    if (!h) { fprintf(stderr, "no libcurl: %s\n", dlerror()); return 3; }
    int (*g_init)(long) = dlsym(h, "curl_global_init");
    CURL *(*e_init)(void) = dlsym(h, "curl_easy_init");
    int (*e_setopt)(CURL *, int, ...) = dlsym(h, "curl_easy_setopt");
    int (*e_perform)(CURL *) = dlsym(h, "curl_easy_perform");
    int (*e_getinfo)(CURL *, int, ...) = dlsym(h, "curl_easy_getinfo");
    const char *(*e_strerror)(int) = dlsym(h, "curl_easy_strerror");
    void (*e_cleanup)(CURL *) = dlsym(h, "curl_easy_cleanup");
    if (!g_init || !e_init || !e_setopt || !e_perform || !e_getinfo || !e_cleanup) { fprintf(stderr, "libcurl lacks a function\n"); return 3; }
    if (access(argv[3], R_OK)) { fprintf(stderr, "no CA bundle %s\n", argv[3]); return 3; }
    g_init(3);
    CURL *c = e_init();
    if (!c) return 3;
    FILE *f = fopen(argv[2], "wb");
    if (!f) { perror(argv[2]); return 4; }
    e_setopt(c, CURLOPT_URL, argv[1]);
    e_setopt(c, CURLOPT_WRITEFUNCTION, sink);
    e_setopt(c, CURLOPT_WRITEDATA, f);
    e_setopt(c, CURLOPT_CAINFO, argv[3]);
    e_setopt(c, CURLOPT_SSL_VERIFYPEER, 1L);
    e_setopt(c, CURLOPT_SSL_VERIFYHOST, 2L);
    e_setopt(c, CURLOPT_FOLLOWLOCATION, 1L);
    e_setopt(c, CURLOPT_MAXREDIRS, 5L);
    e_setopt(c, CURLOPT_PROTOCOLS, (long)CURLPROTO_HTTPS);
    e_setopt(c, CURLOPT_REDIR_PROTOCOLS, (long)CURLPROTO_HTTPS);
    e_setopt(c, CURLOPT_FAILONERROR, 1L);
    e_setopt(c, CURLOPT_CONNECTTIMEOUT, 30L);
    e_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1024L);
    e_setopt(c, CURLOPT_LOW_SPEED_TIME, 60L);
    e_setopt(c, CURLOPT_NOSIGNAL, 1L);
    e_setopt(c, CURLOPT_USERAGENT, "hassmic-plugin-soloist/0.1");
    int rc = e_perform(c);
    long code = 0; e_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
    if (fclose(f)) rc = rc ? rc : 23;
    e_cleanup(c);
    if (rc || code < 200 || code > 299) { fprintf(stderr, "download failed: %s (HTTP %ld)\n", e_strerror ? e_strerror(rc) : "?", code); unlink(argv[2]); return 1; }
    fprintf(stderr, "downloaded (HTTP %ld)\n", code);
    return 0;
}
