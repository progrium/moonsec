/* TELECONS_BACKEND_SYSTEM through the C ABI over iroh on loopback: a host on the OS's
 * screen capture and encoder streams to a client on the OS's decoder and presenter.
 * Input goes to the host app (TELECONS_HOST_APP_INPUT), so no input device is needed.
 *
 * On Linux it runs under platform/host/linux/headless.sh (Weston on PipeWire, the
 * test's ScreenCast portal backend, which this program serves when TELECONS_TEST_PORTAL
 * is set); on a desktop it uses the desktop's portal, which may ask first. */
#define _POSIX_C_SOURCE 200809L
#include <telecons.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#endif

#ifdef TELECONS_TEST_PORTAL_BACKEND
#include "testportal.h"
#endif

static int failures = 0;

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            char err_[512];                                                      \
            size_t n_ = 0;                                                       \
            telecons_last_error(err_, sizeof err_, &n_);                          \
            fprintf(stderr, "%s:%d: CHECK(%s) failed (last error: %s)\n",        \
                    __FILE__, __LINE__, #cond, n_ < sizeof err_ ? err_ : "?");   \
            failures++;                                                          \
        }                                                                        \
    } while (0)

#define OK(call) CHECK((call) == TELECONS_OK)

static void sleep_ms(int ms) {
#ifdef _WIN32
    Sleep(ms);
#else
    struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
#endif
}

static int host_inputs = 0;

static int wait_host(telecons_host *h, uint32_t type, uint32_t ms, telecons_event *out) {
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    for (uint32_t waited = 0; waited < ms; waited += 50) {
        while (telecons_host_poll_event(h, &ev, 50) == 1) {
            if (ev.type == TELECONS_EVENT_INPUT) host_inputs++;
            if (ev.type == type) {
                if (out) *out = ev;
                return 1;
            }
        }
    }
    return 0;
}

static int wait_client(telecons_client *c, uint32_t type, uint32_t ms, telecons_event *out) {
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    for (uint32_t waited = 0; waited < ms; waited += 50) {
        while (telecons_client_poll_event(c, &ev, 50) == 1) {
            if (ev.type == type) {
                if (out) *out = ev;
                return 1;
            }
        }
    }
    return 0;
}

/* The frame callback: count pictures, and that they came with pixels or a GPU image. */
static volatile int frames_seen = 0, frames_with_image = 0;
static volatile uint32_t frame_w = 0, frame_h = 0;

static void on_frame(void *ctx, const telecons_frame *f) {
    (void)ctx;
    frames_seen++;
    if (f->pixels || f->gpu_texture) frames_with_image++;
    frame_w = f->width;
    frame_h = f->height;
}

static uint32_t env_u32(const char *name) {
    const char *v = getenv(name);
    return v ? (uint32_t)strtoul(v, NULL, 10) : 0;
}

int main(int argc, char **argv) {
    /* "multi": the same on a multi-user host (max_clients 2), the shared capture and
     * encode. One capture per run: headless.sh's Weston does not survive a capture after a
     * finished session, so each mode runs under its own. */
    int multi = argc > 1 && strcmp(argv[1], "multi") == 0;
    /* "window": share one window instead of the display (Linux: the portal's dialog
     * offers windows, which the test portal answers with its node as a window; macOS: the
     * first window in telecons_host_windows). */
    int window = argc > 1 && strcmp(argv[1], "window") == 0;
    const char *mode = multi ? " (multi-user host)" : window ? " (one window)" : "";
    uint32_t f = telecons_features();
    if (!(f & TELECONS_FEATURE_SYSTEM_BACKEND) || !(f & TELECONS_FEATURE_IROH)) {
        fprintf(stderr, "abi system test: this library has no system backend or no iroh (build with -Dabi-system=true)\n");
        return 1;
    }
#ifdef TELECONS_TEST_PORTAL_BACKEND
    if (getenv("TELECONS_TEST_PORTAL")) {
        uint32_t w = 0, h = 0;
        const char *size = getenv("TELECONS_HEADLESS_SIZE");
        if (!size || sscanf(size, "%ux%u", &w, &h) != 2 || mlh_testportal_start(env_u32("TELECONS_HEADLESS_NODE"), w, h, 7) != 0) {
            fprintf(stderr, "abi system test: cannot serve the test portal (run under platform/host/linux/headless.sh)\n");
            return 1;
        }
    }
#endif
    (void)env_u32;

    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.backend = TELECONS_BACKEND_SYSTEM;
    hc.state_dir = ""; /* key in memory */
    hc.name = "abi system host";
    hc.flags = TELECONS_HOST_APP_INPUT | TELECONS_HOST_INSECURE_NO_PAIRING; /* no pairing in this test */
    hc.relay_mode = TELECONS_RELAY_DISABLED;
    hc.fps = 30;
    hc.bitrate_bps = 4000000;
    hc.max_clients = multi ? 2 : 0;
    telecons_host *h = NULL;
    if (window) {
        if (!(f & TELECONS_FEATURE_WINDOWS)) {
            hc.window = TELECONS_WINDOW_PICK;
            CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_UNSUPPORTED);
            printf("abi system test (one window): this OS shares displays only\n");
            return failures ? 1 : 0;
        }
        hc.flags |= TELECONS_HOST_FOCUS_WINDOW; /* macOS raises it; Linux logs that it cannot */
        OK(telecons_host_create(&hc, &h));
        telecons_window_info wi[16];
        size_t nw = 0;
        telecons_status st = telecons_host_windows(h, wi, 16, &nw);
#ifdef __APPLE__
        OK(st);
        if (nw == 0) {
            printf("abi system test (one window): no shareable window, skipped\n");
            return failures ? 1 : 0;
        }
        printf("window: %s \"%s\" %ux%u\n", wi[0].app, wi[0].title, wi[0].width, wi[0].height);
        hc.window = wi[0].id;
        CHECK(wi[0].id != 0 && wi[0].width > 0);
#else
        /* No list: the user picks in the portal's dialog. */
        CHECK(st == TELECONS_ERR_UNSUPPORTED && nw == 0);
        hc.window = TELECONS_WINDOW_PICK;
#endif
        telecons_host_destroy(h);
        h = NULL;
    }
    OK(telecons_host_create(&hc, &h));

    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.backend = TELECONS_BACKEND_SYSTEM;
    cc.state_dir = "";
    cc.name = "abi system client";
    cc.flags = TELECONS_CLIENT_NO_OS_INPUT | TELECONS_CLIENT_INSECURE_NO_PAIRING;
    cc.on_frame = on_frame;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    if (!h || !c) return 1;

    /* System backends run in real time: not on the loopback. */
    telecons_loopback_config lc;
    memset(&lc, 0, sizeof lc);
    lc.struct_size = sizeof lc;
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));
    telecons_session *ls = NULL;
    CHECK(telecons_host_listen_loopback(h, lb, &ls) == TELECONS_ERR_UNSUPPORTED);
    telecons_loopback_destroy(lb);

    OK(telecons_host_listen(h));
    char ticket[1024];
    size_t len = 0;
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));

    telecons_session *cs = NULL;
    OK(telecons_client_connect(c, ticket, 20000, &cs));
    if (!cs) return 1;
    telecons_event ev;
    CHECK(wait_client(c, TELECONS_EVENT_SESSION_STARTED, 30000, &ev));
    CHECK(ev.format.codec == TELECONS_CODEC_H264 || ev.format.codec == TELECONS_CODEC_HEVC || ev.format.codec == TELECONS_CODEC_AV1);
    uint32_t w = ev.width, hgt = ev.height, codec = ev.format.codec;
    CHECK(w > 0 && hgt > 0);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 10000, &ev));

    telecons_input key;
    memset(&key, 0, sizeof key);
    key.kind = TELECONS_INPUT_KEY;
    key.code = 0x04; /* A */
    key.down = 1;
    OK(telecons_session_send_input(cs, &key));
    key.down = 0;
    OK(telecons_session_send_input(cs, &key));
    sleep_ms(3000);
    wait_host(h, 0xffff, 500, NULL); /* drain */
    CHECK(host_inputs >= 2);

    telecons_telemetry t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.state == TELECONS_STATE_STREAMING);
    CHECK(t.frames > 20);
    CHECK(t.stages[TELECONS_STAGE_DECODE].count > 0);
    CHECK(frames_seen > 20 && frames_with_image == frames_seen);
    CHECK(frame_w == w && frame_h == hgt);
    printf("system%s: %ux%u codec %u, client presented %llu frames (lost %llu, freezes %llu), decode p50 %.2f ms, glass-to-glass p50 %.2f ms p99 %.2f ms\n",
           mode, w, hgt, codec, (unsigned long long)t.frames, (unsigned long long)t.frames_lost, (unsigned long long)t.freezes,
           t.stages[TELECONS_STAGE_DECODE].p50_us / 1000.0, t.stages[TELECONS_STAGE_TOTAL].p50_us / 1000.0,
           t.stages[TELECONS_STAGE_TOTAL].p99_us / 1000.0);

    OK(telecons_session_close(cs));
    CHECK(wait_client(c, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    telecons_session_release(cs);
    telecons_client_destroy(c);
    telecons_host_destroy(h);

    if (failures) {
        fprintf(stderr, "abi system test: %d failures\n", failures);
        return 1;
    }
    printf("abi system test%s: ok\n", mode);
    return 0;
}
