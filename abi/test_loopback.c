/* The C ABI end to end over the in-process sim (telecons_loopback), in virtual time:
 * a host and a client on the synthetic backend stream for a few seconds; the test checks
 * events, frames through the frame callback, input (keys, buttons, scroll, motion,
 * gamepads) from the client's app to the host's app, clipboard both ways, telemetry,
 * the struct_size rules, error codes, and a clean close on each side. */
#include <telecons.h>

#include <stdio.h>
#include <stdlib.h>
#include <stddef.h>
#include <string.h>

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

typedef struct {
    int frames;
    int with_pixels;
    uint32_t last_id;
    uint32_t width, height;
} frame_counter;

static void on_frame(void *ctx, const telecons_frame *f) {
    frame_counter *fc = (frame_counter *)ctx;
    fc->frames++;
    if (f->pixels != NULL && f->stride >= f->width * 4) fc->with_pixels++;
    fc->last_id = f->frame_id;
    fc->width = f->width;
    fc->height = f->height;
}

static int notified = 0;
static void on_notify(void *ctx) {
    (void)ctx;
    notified++;
}

/* Drains `n` events of any type into `out`; returns how many it got. */
static int drain_host(telecons_host *h, telecons_event *out, int cap) {
    int n = 0;
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    while (telecons_host_poll_event(h, &ev, 0) == 1) {
        if (n < cap) out[n] = ev;
        n++;
    }
    return n;
}

static int drain_client(telecons_client *c, telecons_event *out, int cap) {
    int n = 0;
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    while (telecons_client_poll_event(c, &ev, 0) == 1) {
        if (n < cap) out[n] = ev;
        n++;
    }
    return n;
}

static int count_type(const telecons_event *evs, int n, uint32_t type) {
    int k = 0;
    for (int i = 0; i < n; i++)
        if (evs[i].type == type) k++;
    return k;
}

static const telecons_event *find_type(const telecons_event *evs, int n, uint32_t type) {
    for (int i = 0; i < n; i++)
        if (evs[i].type == type) return &evs[i];
    return NULL;
}

static void test_basics(void) {
    CHECK(telecons_version() == TELECONS_ABI_VERSION);
    CHECK((telecons_version() >> 16) == TELECONS_ABI_MAJOR);
    CHECK(strncmp(telecons_version_string(), "1.0.0", 5) == 0);
    CHECK(telecons_features() & TELECONS_FEATURE_LOOPBACK);
    CHECK(strcmp(telecons_status_string(TELECONS_ERR_TIMEOUT), "TELECONS_ERR_TIMEOUT") == 0);
    CHECK(strcmp(telecons_status_string(12345), "TELECONS_ERR_UNKNOWN") == 0);

    /* NULLs and bad sizes are errors, not crashes. */
    telecons_host *h = (telecons_host *)1;
    CHECK(telecons_host_create(NULL, &h) == TELECONS_ERR_INVALID);
    CHECK(h == NULL);
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = 8; /* older than 1.0: refused */
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_INVALID);
    char err[256];
    size_t len = 0;
    OK(telecons_last_error(err, sizeof err, &len));
    CHECK(len > 0 && strlen(err) == len);
    /* Size query: no buffer gives the length. */
    size_t need = 0;
    CHECK(telecons_last_error(NULL, 0, &need) == TELECONS_ERR_BUFFER_TOO_SMALL);
    CHECK(need == len);
    CHECK(telecons_last_error(err, len, &need) == TELECONS_ERR_BUFFER_TOO_SMALL); /* no room for the NUL */

    telecons_host_destroy(NULL);
    telecons_client_destroy(NULL);
    telecons_session_release(NULL);
    CHECK(telecons_session_state(NULL) == TELECONS_ERR_INVALID);
    CHECK(telecons_session_close(NULL) == TELECONS_ERR_INVALID);
    CHECK(telecons_loopback_advance(NULL, 1000) == TELECONS_ERR_INVALID);
    /* A client handle is not a host handle. */
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    CHECK(telecons_host_listen((telecons_host *)c) == TELECONS_ERR_INVALID);
    char id[80];
    OK(telecons_client_id(c, id, sizeof id, &len));
    CHECK(len == 64);
    telecons_client_destroy(c);

    /* What this build does not do. */
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.backend = TELECONS_BACKEND_SYSTEM;
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_UNSUPPORTED);
    hc.backend = TELECONS_BACKEND_SYNTHETIC;
    hc.max_clients = 2; /* multi-user hosts run over iroh only */
    if (telecons_features() & TELECONS_FEATURE_MULTI_USER) {
        OK(telecons_host_create(&hc, &h));
        telecons_host_destroy(h);
    } else
        CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_UNSUPPORTED);
    hc.max_clients = 0;
    hc.relay_mode = TELECONS_RELAY_CUSTOM; /* without relay_url */
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_INVALID);
    hc.relay_mode = TELECONS_RELAY_DISABLED;
    OK(telecons_host_create(&hc, &h));
    if (!(telecons_features() & TELECONS_FEATURE_IROH)) CHECK(telecons_host_listen(h) == TELECONS_ERR_UNSUPPORTED);
    CHECK(telecons_host_give_input(h, NULL) == TELECONS_ERR_UNSUPPORTED);
    telecons_host_destroy(h);

    /* Displays: the synthetic backend's one display, at the configured size; the count
     * alone with cap 0. */
    CHECK(telecons_features() & TELECONS_FEATURE_DISPLAYS);
    hc.width = 320;
    hc.height = 180;
    OK(telecons_host_create(&hc, &h));
    size_t nd = 99;
    OK(telecons_host_displays(h, NULL, 0, &nd));
    CHECK(nd == 1);
    telecons_display_info di[4];
    memset(di, 0xff, sizeof di);
    OK(telecons_host_displays(h, di, 4, &nd));
    CHECK(nd == 1 && di[0].index == 0 && di[0].width == 320 && di[0].height == 180);
    CHECK(di[0].primary == 1 && di[0].refresh_mhz == 60000 && di[0].hdr == 0 && strcmp(di[0].name, "Synthetic 1") == 0);
    CHECK(telecons_host_displays(h, NULL, 4, &nd) == TELECONS_ERR_INVALID);
    /* Windows: the synthetic backend shares its display only. */
    size_t nw = 99;
    CHECK(telecons_host_windows(h, NULL, 0, &nw) == TELECONS_ERR_UNSUPPORTED && nw == 0);
    telecons_host_destroy(h);
    hc.window = 42;
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_UNSUPPORTED);
    hc.window = TELECONS_WINDOW_PICK;
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_UNSUPPORTED);
    hc.window = 0;
    /* A 1.0-sized config (no `window`) is still taken. */
    hc.struct_size = (uint32_t)offsetof(telecons_host_config, window);
    OK(telecons_host_create(&hc, &h));
    telecons_host_destroy(h);
    hc.struct_size = sizeof hc;
}

static void test_stream(uint32_t profile) {
    telecons_loopback_config lc;
    memset(&lc, 0, sizeof lc);
    lc.struct_size = sizeof lc;
    lc.profile = profile;
    lc.seed = 7;
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));

    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = ""; /* a fresh key in memory */
    hc.name = "test host";
    hc.flags = TELECONS_HOST_APP_INPUT;
    hc.clipboard = TELECONS_CLIPBOARD_APP;
    hc.width = 320;
    hc.height = 180;
    hc.notify = on_notify;
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));

    frame_counter fc;
    memset(&fc, 0, sizeof fc);
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.clipboard = TELECONS_CLIPBOARD_APP;
    cc.on_frame = on_frame;
    cc.frame_ctx = &fc;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));

    telecons_session *hs = NULL, *cs = NULL;
    OK(telecons_host_listen_loopback(h, lb, &hs));
    CHECK(hs != NULL);
    CHECK(telecons_host_listen_loopback(h, lb, NULL) == TELECONS_ERR_STATE);
    OK(telecons_client_connect_loopback(c, lb, &cs));
    CHECK(cs != NULL);
    CHECK(telecons_session_state(hs) == TELECONS_STATE_CONNECTING);
    /* Not streaming yet: no input, no format. */
    telecons_input key;
    memset(&key, 0, sizeof key);
    key.kind = TELECONS_INPUT_KEY;
    key.code = 4;
    key.down = 1;
    CHECK(telecons_session_send_input(cs, &key) == TELECONS_ERR_STATE);
    telecons_video_format vf;
    CHECK(telecons_session_format(cs, &vf, NULL, NULL) == TELECONS_ERR_STATE);

    OK(telecons_loopback_advance(lb, 2000000));
    CHECK(telecons_loopback_now(lb) == 2000000);
    CHECK(telecons_session_state(hs) == TELECONS_STATE_STREAMING);
    CHECK(telecons_session_state(cs) == TELECONS_STATE_STREAMING);
    {
        /* While streaming, the list the session got from its capture. */
        telecons_display_info d;
        size_t nd = 0;
        OK(telecons_host_displays(h, &d, 1, &nd));
        CHECK(nd == 1 && d.width == 320 && d.primary == 1);
    }
    CHECK(notified > 0);

    telecons_event hev[256], cev[256];
    int nh = drain_host(h, hev, 256);
    int nc = drain_client(c, cev, 256);
    CHECK(count_type(hev, nh, TELECONS_EVENT_SESSION_STARTED) == 1);
    CHECK(count_type(cev, nc, TELECONS_EVENT_SESSION_STARTED) == 1);
    const telecons_event *st = find_type(cev, nc, TELECONS_EVENT_SESSION_STARTED);
    if (st) {
        CHECK(st->session == cs);
        CHECK(st->format.codec == TELECONS_CODEC_PASSTHROUGH);
        CHECK(st->width == 320 && st->height == 180);
        CHECK(st->struct_size == sizeof(telecons_event));
    }
    uint32_t w = 0, hgt = 0;
    OK(telecons_session_format(cs, &vf, &w, &hgt));
    CHECK(vf.codec == TELECONS_CODEC_PASSTHROUGH && vf.bit_depth == 8 && w == 320 && hgt == 180);

    /* Frames reached the app with pixels. */
    CHECK(fc.frames > 60);
    CHECK(fc.with_pixels == fc.frames);
    CHECK(fc.width == 320 && fc.height == 180);

    /* Input: the client app sends, the host app receives (TELECONS_HOST_APP_INPUT). */
    telecons_input in[6];
    memset(in, 0, sizeof in);
    in[0].kind = TELECONS_INPUT_KEY, in[0].code = 4, in[0].down = 1;     /* 'a' down */
    in[1].kind = TELECONS_INPUT_KEY, in[1].code = 4, in[1].down = 0;     /* 'a' up */
    in[2].kind = TELECONS_INPUT_BUTTON, in[2].code = 1, in[2].down = 1;  /* left button */
    in[3].kind = TELECONS_INPUT_SCROLL, in[3].y = -120;
    in[4].kind = TELECONS_INPUT_MOVE_ABS, in[4].x = 32768, in[4].y = 100;
    in[5].kind = TELECONS_INPUT_GAMEPAD, in[5].code = 1, in[5].down = 1;
    in[5].pad_buttons = 0x1000, in[5].pad_lx = -12000, in[5].pad_rt = 255;
    for (int i = 0; i < 6; i++) OK(telecons_session_send_input(cs, &in[i]));
    telecons_input bad = in[0];
    bad.kind = 99;
    CHECK(telecons_session_send_input(cs, &bad) == TELECONS_ERR_INVALID);
    CHECK(telecons_session_send_input(hs, &in[0]) == TELECONS_ERR_STATE); /* input goes client to host */

    /* Clipboard both ways. */
    const char *from_client = "copied in the client app \xe2\x9c\x93";
    OK(telecons_session_clipboard_set(cs, from_client, strlen(from_client)));
    CHECK(telecons_session_clipboard_set(cs, "\xff\xfe", 2) == TELECONS_ERR_INVALID);
    OK(telecons_loopback_advance(lb, 500000));
    nh = drain_host(h, hev, 256);
    int keys_down = 0, keys_up = 0, buttons = 0, scrolls = 0, abs_moves = 0, pads = 0;
    for (int i = 0; i < nh; i++) {
        if (hev[i].type != TELECONS_EVENT_INPUT) continue;
        CHECK(hev[i].session == hs);
        const telecons_input *x = &hev[i].input;
        if (x->kind == TELECONS_INPUT_KEY && x->code == 4) x->down ? keys_down++ : keys_up++;
        if (x->kind == TELECONS_INPUT_BUTTON && x->code == 1 && x->down) buttons++;
        if (x->kind == TELECONS_INPUT_SCROLL && x->y == -120) scrolls++;
        if (x->kind == TELECONS_INPUT_MOVE_ABS && x->x == 32768 && x->y == 100) abs_moves++;
        if (x->kind == TELECONS_INPUT_GAMEPAD && x->code == 1 && x->down && x->pad_buttons == 0x1000 && x->pad_lx == -12000 && x->pad_rt == 255) pads++;
    }
    CHECK(keys_down == 1 && keys_up == 1);
    CHECK(buttons == 1);
    CHECK(scrolls == 1);
    CHECK(abs_moves == 1);
    CHECK(pads >= 1);
    CHECK(count_type(hev, nh, TELECONS_EVENT_CLIPBOARD) == 1);
    char text[256];
    size_t len = 0;
    OK(telecons_session_clipboard_get(hs, text, sizeof text, &len));
    CHECK(len == strlen(from_client) && strcmp(text, from_client) == 0);
    CHECK(telecons_session_clipboard_get(hs, text, 4, &len) == TELECONS_ERR_BUFFER_TOO_SMALL);

    const char *from_host = "copied on the host";
    OK(telecons_session_clipboard_set(hs, from_host, strlen(from_host)));
    OK(telecons_loopback_advance(lb, 500000));
    nc = drain_client(c, cev, 256);
    CHECK(count_type(cev, nc, TELECONS_EVENT_CLIPBOARD) == 1);
    OK(telecons_session_clipboard_get(cs, text, sizeof text, &len));
    CHECK(strcmp(text, from_host) == 0);

    /* Gamepad as mouse: pad 1 (A still held from above) drives the host's pointer. */
    CHECK(telecons_session_gamepad_mode(cs) == TELECONS_GAMEPAD_PASSTHROUGH);
    CHECK(telecons_session_gamepad_mode(hs) == TELECONS_ERR_STATE);
    CHECK(telecons_session_set_gamepad_mode(cs, 7) == TELECONS_ERR_INVALID);
    OK(telecons_session_set_gamepad_mode(cs, TELECONS_GAMEPAD_MOUSE));
    CHECK(telecons_session_gamepad_mode(cs) == TELECONS_GAMEPAD_MOUSE);
    telecons_input gp = in[5]; /* A held across the switch: ignored until released */
    gp.pad_lx = 0;
    OK(telecons_session_send_input(cs, &gp));
    OK(telecons_loopback_advance(lb, 100000));
    gp.pad_buttons = 0;
    OK(telecons_session_send_input(cs, &gp));
    OK(telecons_loopback_advance(lb, 50000));
    gp.pad_buttons = 0x1000, gp.pad_lx = 32767; /* A pressed anew, stick full right */
    OK(telecons_session_send_input(cs, &gp));
    OK(telecons_loopback_advance(lb, 500000));
    nh = drain_host(h, hev, 256);
    int clicks = 0, idle_pads = 0, pressed_pads = 0;
    long moved_x = 0, moved_y = 0;
    int abs_x = -1, abs_y = -1;
    for (int i = 0; i < nh; i++) {
        if (hev[i].type != TELECONS_EVENT_INPUT) continue;
        const telecons_input *x = &hev[i].input;
        if (x->kind == TELECONS_INPUT_BUTTON && x->code == 1 && x->down) clicks++;
        if (x->kind == TELECONS_INPUT_MOVE_REL) moved_x += x->x, moved_y += x->y;
        if (x->kind == TELECONS_INPUT_MOVE_ABS) abs_x = x->x, abs_y = x->y;
        if (x->kind == TELECONS_INPUT_GAMEPAD && x->code == 1) {
            if (x->down && x->pad_buttons == 0 && x->pad_lx == 0) idle_pads++;
            else pressed_pads++;
        }
    }
    CHECK(clicks == 1);
    /* Absolute moves (the stream's size is known), from where the client's MOVE_ABS left it. */
    CHECK(moved_x == 0 && moved_y == 0);
    CHECK(abs_x > 40000 && abs_y == 100);
    int32_t px = -1, py = -1;
    uint32_t idle = 0;
    OK(telecons_session_pointer(cs, &px, &py, &idle));
    CHECK(px == abs_x && py == abs_y && idle < 1000);
    CHECK(telecons_session_pointer(hs, &px, &py, &idle) == TELECONS_ERR_STATE);
    OK(telecons_session_pointer(cs, NULL, NULL, NULL));
    CHECK(idle_pads >= 1 && pressed_pads == 0);
    nc = drain_client(c, cev, 256);
    const telecons_event *gm = find_type(cev, nc, TELECONS_EVENT_GAMEPAD_MODE);
    CHECK(gm && gm->session == cs && gm->code == TELECONS_GAMEPAD_MOUSE);
    CHECK(count_type(cev, nc, TELECONS_EVENT_GAMEPAD_MODE) == 1);
    /* Holding Start + Back switches back to passthrough. */
    gp.pad_buttons = 0x0030, gp.pad_lx = 0;
    OK(telecons_session_send_input(cs, &gp));
    OK(telecons_loopback_advance(lb, 700000));
    CHECK(telecons_session_gamepad_mode(cs) == TELECONS_GAMEPAD_PASSTHROUGH);
    nc = drain_client(c, cev, 256);
    gm = find_type(cev, nc, TELECONS_EVENT_GAMEPAD_MODE);
    CHECK(gm && gm->code == TELECONS_GAMEPAD_PASSTHROUGH);
    nh = drain_host(h, hev, 256);
    int released = 0;
    for (int i = 0; i < nh; i++)
        if (hev[i].type == TELECONS_EVENT_INPUT && hev[i].input.kind == TELECONS_INPUT_BUTTON && hev[i].input.code == 1 && !hev[i].input.down) released++;
    CHECK(released == 1);
    gp.pad_buttons = 0;
    OK(telecons_session_send_input(cs, &gp));

    /* Telemetry, full size. */
    telecons_telemetry t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.struct_size == sizeof t);
    CHECK(t.state == TELECONS_STATE_STREAMING);
    CHECK(t.stage_count == 7);
    CHECK(t.frames > 100);
    CHECK(t.width == 320 && t.fps == 60);
    CHECK(t.bitrate_bps > 0);
    CHECK(t.flags & TELECONS_TELEMETRY_CLOCK_SYNCED);
    CHECK(t.stages[TELECONS_STAGE_DECODE].count > 0);
    CHECK(t.stages[TELECONS_STAGE_TOTAL].count > 0);
    CHECK(t.stages[TELECONS_STAGE_TOTAL].p50_us > 0 && t.stages[TELECONS_STAGE_TOTAL].p50_us < 200000);
    CHECK(t.stages[TELECONS_STAGE_TOTAL].min_us <= t.stages[TELECONS_STAGE_TOTAL].max_us);
    CHECK(t.input_events >= 6);
    telecons_telemetry ht;
    memset(&ht, 0, sizeof ht);
    ht.struct_size = sizeof ht;
    OK(telecons_session_telemetry(hs, &ht));
    CHECK(ht.frames > 100);
    CHECK(ht.keyframes >= 1);
    CHECK(ht.stages[TELECONS_STAGE_ENCODE].count > 0);
    CHECK(ht.input_events >= 6);
    if (profile == TELECONS_PROFILE_CLEAN) CHECK(t.frames_lost == 0 && t.freezes == 0);

    /* An older caller's smaller struct: only its bytes are written. */
    unsigned char raw[sizeof(telecons_telemetry) + 16];
    memset(raw, 0xAB, sizeof raw);
    telecons_telemetry *small = (telecons_telemetry *)raw;
    small->struct_size = (uint32_t)offsetof(telecons_telemetry, stages);
    OK(telecons_session_telemetry(cs, small));
    CHECK(small->struct_size == offsetof(telecons_telemetry, stages));
    CHECK(small->frames > 100);
    CHECK(raw[offsetof(telecons_telemetry, stages)] == 0xAB);
    CHECK(raw[sizeof(telecons_telemetry) - 1] == 0xAB);
    small->struct_size = 4;
    CHECK(telecons_session_telemetry(cs, small) == TELECONS_ERR_INVALID);

    /* The client closes: both ends see the session end. */
    OK(telecons_session_close(cs));
    OK(telecons_loopback_advance(lb, 500000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_ENDED);
    CHECK(telecons_session_state(hs) == TELECONS_STATE_ENDED);
    nh = drain_host(h, hev, 256);
    nc = drain_client(c, cev, 256);
    const telecons_event *he = find_type(hev, nh, TELECONS_EVENT_SESSION_ENDED);
    const telecons_event *ce = find_type(cev, nc, TELECONS_EVENT_SESSION_ENDED);
    CHECK(he != NULL && he->code == TELECONS_END_PEER_CLOSED);
    CHECK(ce != NULL && ce->code == TELECONS_END_CLOSED);
    CHECK(telecons_session_send_input(cs, &in[0]) == TELECONS_ERR_STATE);
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t)); /* still readable after the end */
    CHECK(t.state == TELECONS_STATE_ENDED && t.end_reason == TELECONS_END_CLOSED);

    printf("profile %u: client presented %llu frames (lost %llu, freezes %llu), glass-to-glass p50 %.2f ms p99 %.2f ms; host sent %llu, input %llu\n",
           profile, (unsigned long long)t.frames, (unsigned long long)t.frames_lost, (unsigned long long)t.freezes,
           t.stages[TELECONS_STAGE_TOTAL].p50_us / 1000.0, t.stages[TELECONS_STAGE_TOTAL].p99_us / 1000.0,
           (unsigned long long)ht.frames, (unsigned long long)ht.input_events);

    /* Another session on the same loopback after releasing the old ones. */
    telecons_session_release(cs);
    telecons_session_release(hs);
    OK(telecons_host_listen_loopback(h, lb, &hs));
    OK(telecons_client_connect_loopback(c, lb, &cs));
    OK(telecons_loopback_advance(lb, 1000000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_STREAMING);
    /* Destroying the host ends the client's session (the host says bye). */
    telecons_host_destroy(h);
    OK(telecons_loopback_advance(lb, 500000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_ENDED);
    nc = drain_client(c, cev, 256);
    ce = find_type(cev, nc, TELECONS_EVENT_SESSION_ENDED);
    CHECK(ce != NULL && ce->code == TELECONS_END_PEER_CLOSED);
    telecons_client_destroy(c);
    telecons_loopback_destroy(lb);
}

/* A client that offers only H.264 cannot decode the synthetic host's passthrough: the
 * host turns it away and both sessions end as failed or timed out, never streaming. */
static void test_no_common_codec(void) {
    telecons_loopback_config lc = {sizeof lc, TELECONS_PROFILE_CLEAN, 1};
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.codecs = TELECONS_CODECS_H264;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    telecons_session *cs = NULL;
    OK(telecons_host_listen_loopback(h, lb, NULL));
    OK(telecons_client_connect_loopback(c, lb, &cs));
    OK(telecons_loopback_advance(lb, 12000000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_ENDED);
    telecons_event cev[64];
    int nc = drain_client(c, cev, 64);
    CHECK(count_type(cev, nc, TELECONS_EVENT_SESSION_STARTED) == 0);
    const telecons_event *ce = find_type(cev, nc, TELECONS_EVENT_SESSION_ENDED);
    CHECK(ce != NULL && ce->code != TELECONS_END_CLOSED);
    telecons_client_destroy(c);
    telecons_host_destroy(h);
    telecons_loopback_destroy(lb);
}

/* TELECONS_BACKEND_APP: the app's on_video gets every frame's bitstream in order, and a
 * frame it fails to decode is recovered from (the stream goes on). */
typedef struct {
    int calls;
    int shown;
    int keyframes;
    int out_of_order;
    int bad;
    int fail_at; /* return TELECONS_VIDEO_FAILED on this call (0: never) */
    uint32_t last_id;
    uint32_t width, height, codec;
} video_counter;

static int32_t on_video(void *ctx, const telecons_access_unit *au) {
    video_counter *vc = (video_counter *)ctx;
    vc->calls++;
    if (au->struct_size != sizeof(telecons_access_unit) || au->data == NULL || au->len == 0) vc->bad++;
    if (vc->calls > 1 && au->frame_id <= vc->last_id) vc->out_of_order++;
    vc->last_id = au->frame_id;
    vc->width = au->width;
    vc->height = au->height;
    vc->codec = au->codec;
    if (au->keyframe) vc->keyframes++;
    if (vc->calls == vc->fail_at) return TELECONS_VIDEO_FAILED;
    vc->shown++;
    return TELECONS_VIDEO_SHOWN;
}

static void test_app_backend(void) {
    CHECK(telecons_features() & TELECONS_FEATURE_APP_BACKEND);
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.backend = TELECONS_BACKEND_APP;
    telecons_client *c = NULL;
    CHECK(telecons_client_create(&cc, &c) == TELECONS_ERR_INVALID); /* no on_video */
    /* A 1.0-sized config (ends before on_video) is still taken. */
    cc.backend = TELECONS_BACKEND_SYNTHETIC;
    cc.struct_size = offsetof(telecons_client_config, on_video);
    OK(telecons_client_create(&cc, &c));
    telecons_client_destroy(c);
    c = NULL;
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.backend = TELECONS_BACKEND_APP;
    telecons_host *h = NULL;
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_INVALID); /* clients only */

    telecons_loopback_config lc;
    memset(&lc, 0, sizeof lc);
    lc.struct_size = sizeof lc;
    lc.profile = TELECONS_PROFILE_LAN;
    lc.seed = 11;
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));
    hc.backend = TELECONS_BACKEND_SYNTHETIC;
    hc.width = 320;
    hc.height = 180;
    OK(telecons_host_create(&hc, &h));
    video_counter vc;
    memset(&vc, 0, sizeof vc);
    vc.fail_at = 30;
    frame_counter fc;
    memset(&fc, 0, sizeof fc);
    cc.struct_size = sizeof cc;
    cc.backend = TELECONS_BACKEND_APP;
    cc.on_video = on_video;
    cc.video_ctx = &vc;
    cc.on_frame = on_frame; /* still called, after on_video, without pixels */
    cc.frame_ctx = &fc;
    OK(telecons_client_create(&cc, &c));
    telecons_session *hs = NULL, *cs = NULL;
    OK(telecons_host_listen_loopback(h, lb, &hs));
    OK(telecons_client_connect_loopback(c, lb, &cs));
    OK(telecons_loopback_advance(lb, 3000000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_STREAMING);
    CHECK(vc.calls > 120);
    CHECK(vc.bad == 0);
    CHECK(vc.out_of_order == 0);
    CHECK(vc.keyframes >= 1);
    CHECK(vc.codec == TELECONS_CODEC_PASSTHROUGH);
    CHECK(vc.width == 320 && vc.height == 180);
    CHECK(vc.shown == vc.calls - 1);
    CHECK(fc.frames == vc.shown);
    CHECK(fc.with_pixels == 0);
    telecons_telemetry t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.frames == (uint64_t)vc.shown);
    CHECK(t.freezes == 0);
    /* The failed frame was recovered: frames kept being shown well after it. */
    CHECK(vc.shown > vc.fail_at + 60);
    OK(telecons_session_close(cs));
    OK(telecons_loopback_advance(lb, 200000));
    telecons_client_destroy(c);
    telecons_host_destroy(h);
    telecons_loopback_destroy(lb);
}

/* TELECONS_CLIENT_APP_AUDIO: the app pulls the host's audio a period at a time. */
static void test_app_audio(void) {
    CHECK(telecons_features() & TELECONS_FEATURE_APP_AUDIO);
    telecons_loopback_config lc;
    memset(&lc, 0, sizeof lc);
    lc.struct_size = sizeof lc;
    lc.profile = TELECONS_PROFILE_LAN;
    lc.seed = 12;
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.backend = TELECONS_BACKEND_SYNTHETIC;
    hc.width = 320;
    hc.height = 180;
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));
    video_counter vc;
    memset(&vc, 0, sizeof vc);
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.backend = TELECONS_BACKEND_APP;
    cc.flags = TELECONS_CLIENT_APP_AUDIO;
    cc.on_video = on_video;
    cc.video_ctx = &vc;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    telecons_session *hs = NULL, *cs = NULL;
    OK(telecons_host_listen_loopback(h, lb, &hs));
    float buf[240 * 2];
    CHECK(telecons_session_read_audio(hs, buf, 240) == 0); /* a host's session: silence */
    OK(telecons_client_connect_loopback(c, lb, &cs));
    OK(telecons_loopback_advance(lb, 1000000));
    CHECK(telecons_session_state(cs) == TELECONS_STATE_STREAMING);
    /* 2 s more, a 5 ms period at a time: after it warms up, every period is audio. */
    size_t got = 0, short_reads = 0, loud = 0;
    for (int i = 0; i < 400; i++) {
        OK(telecons_loopback_advance(lb, 5000));
        size_t n = telecons_session_read_audio(cs, buf, 240);
        got += n;
        if (i >= 100 && n < 240) short_reads++;
        for (size_t k = 0; k < n * 2; k++)
            if (buf[k] > 0.1f || buf[k] < -0.1f) loud++;
    }
    printf("app audio: %zu frames, %zu short, %zu loud\n", got, short_reads, loud);
    CHECK(got > 400 * 240 * 9 / 10);
    CHECK(short_reads < 10);
    CHECK(loud > 1000);
    /* The audio counters, both sides; a 1.0-sized telemetry struct is still filled. */
    telecons_telemetry t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.audio == 1);
    CHECK(t.audio_packets > 100 && t.audio_frames > 100 && t.audio_errors == 0);
    CHECK(t.audio_played == got);
    CHECK(t.audio_underruns < 3);
    CHECK(t.audio_buffer_us >= 20000 && t.audio_buffer_us < 40000);

    /* An uneven reader (5 ms, then 25 ms): the first long reads come up short, the
     * cushion grows, and then every read is full. */
    uint64_t under0 = t.audio_underruns;
    float big[1200 * 2];
    short_reads = 0;
    for (int i = 0; i < 200; i++) {
        int n = (i % 2) ? 1200 : 240;
        OK(telecons_loopback_advance(lb, (i % 2) ? 25000 : 5000));
        size_t r = telecons_session_read_audio(cs, big, n);
        if (i >= 100 && r < (size_t)n) short_reads++;
    }
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    printf("uneven reader: %llu underruns, %zu short at the end, buffer %lld us\n", (unsigned long long)(t.audio_underruns - under0), short_reads, (long long)t.audio_buffer_us);
    CHECK(t.audio_underruns > under0 && t.audio_underruns - under0 < 20);
    CHECK(short_reads == 0);
    CHECK(t.audio_buffer_us >= 25000); /* 20 ms jitter target + at least one 5 ms cushion step */
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(hs, &t));
    CHECK(t.audio == 1 && t.audio_frames > 100 && t.audio_packets >= t.audio_frames);
    memset(&t, 0, sizeof t);
    t.struct_size = offsetof(telecons_telemetry, audio);
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.audio == 0 && t.frames > 0);
    OK(telecons_session_close(cs));
    OK(telecons_loopback_advance(lb, 200000));
    telecons_client_destroy(c);
    telecons_host_destroy(h);
    telecons_loopback_destroy(lb);
}

/* TELECONS_BACKEND_APP hosts: the app hands in pictures and encodes the one the library
 * picks; the client's app sees the app's bitstream, in order. A rotated picture changes
 * the stream's size; a failed encode is followed by a keyframe request; every picture
 * handed in is released exactly once. */
typedef struct {
    int calls;
    int keyframes_asked;
    int reconfigures;
    int bad;
    int fail_at;
    int asked_after_fail; /* the call after fail_at asked for a keyframe */
    uint32_t width, height, codec;
    uint64_t bitrate;
    uint8_t buf[64];
    int submitted;
    int released;
    int released_twice;
    unsigned char live[4096]; /* 1 while the library holds picture i */
} app_encoder;

static int32_t on_encode(void *ctx, const telecons_encode_request *rq, telecons_encoded *out) {
    app_encoder *ae = (app_encoder *)ctx;
    ae->calls++;
    uintptr_t id = (uintptr_t)rq->image;
    if (rq->struct_size != sizeof(telecons_encode_request) || id == 0 || id >= 4096 || !ae->live[id]) ae->bad++;
    if (rq->keyframe) ae->keyframes_asked++;
    if (rq->reconfigure) ae->reconfigures++;
    if (ae->fail_at && ae->calls == ae->fail_at + 1 && rq->keyframe) ae->asked_after_fail = 1;
    ae->width = rq->width;
    ae->height = rq->height;
    ae->codec = rq->codec;
    ae->bitrate = rq->bitrate_bps;
    if (ae->calls == ae->fail_at) return TELECONS_ENCODE_FAILED;
    /* A fake access unit: a start code, the picture's id and the keyframe flag. */
    memset(ae->buf, 0, sizeof ae->buf);
    ae->buf[3] = 1;
    ae->buf[4] = rq->keyframe ? 0x65 : 0x41;
    memcpy(ae->buf + 8, &id, sizeof id);
    out->data = ae->buf;
    out->len = 40;
    out->keyframe = rq->keyframe;
    return TELECONS_ENCODE_OK;
}

static void on_release(void *ctx, void *image) {
    app_encoder *ae = (app_encoder *)ctx;
    uintptr_t id = (uintptr_t)image;
    if (id == 0 || id >= 4096) { ae->bad++; return; }
    if (!ae->live[id]) ae->released_twice++;
    ae->live[id] = 0;
    ae->released++;
}

static void submit(telecons_host *h, app_encoder *ae, uint32_t w, uint32_t hgt) {
    uintptr_t id = (uintptr_t)(ae->submitted + 1);
    telecons_app_image im;
    memset(&im, 0, sizeof im);
    im.struct_size = sizeof im;
    im.width = w;
    im.height = hgt;
    im.image = (void *)id;
    ae->live[id] = 1;
    ae->submitted++;
    OK(telecons_host_submit_frame(h, &im));
}

static void test_app_host(void) {
    CHECK(telecons_features() & TELECONS_FEATURE_APP_HOST);
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.backend = TELECONS_BACKEND_APP;
    hc.flags = TELECONS_HOST_NO_AUDIO;
    telecons_host *h = NULL;
    CHECK(telecons_host_create(&hc, &h) == TELECONS_ERR_INVALID); /* no on_encode */
    app_encoder ae;
    memset(&ae, 0, sizeof ae);
    ae.fail_at = 40;
    hc.on_encode = on_encode;
    hc.encode_ctx = &ae;
    hc.release_image = on_release;
    hc.encode_codecs = TELECONS_CODECS_H264;
    OK(telecons_host_create(&hc, &h));
    /* Not an app host: refused, the picture stays the caller's. */
    telecons_host_config sc;
    memset(&sc, 0, sizeof sc);
    sc.struct_size = sizeof sc;
    sc.state_dir = "";
    telecons_host *syn = NULL;
    OK(telecons_host_create(&sc, &syn));
    telecons_app_image im;
    memset(&im, 0, sizeof im);
    im.struct_size = sizeof im;
    im.width = 16;
    im.height = 16;
    CHECK(telecons_host_submit_frame(syn, &im) == TELECONS_ERR_STATE);
    telecons_host_destroy(syn);
    im.width = 0;
    CHECK(telecons_host_submit_frame(h, &im) == TELECONS_ERR_INVALID);

    /* A picture before any client: it is what the first client sees. */
    submit(h, &ae, 1180, 820);
    submit(h, &ae, 1180, 820); /* replaces the first, which is released unencoded */
    CHECK(ae.released == 1);

    telecons_loopback_config lc;
    memset(&lc, 0, sizeof lc);
    lc.struct_size = sizeof lc;
    lc.profile = TELECONS_PROFILE_LAN;
    lc.seed = 13;
    telecons_loopback *lb = NULL;
    OK(telecons_loopback_create(&lc, &lb));
    video_counter vc;
    memset(&vc, 0, sizeof vc);
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.backend = TELECONS_BACKEND_APP;
    cc.on_video = on_video;
    cc.video_ctx = &vc;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    telecons_session *hs = NULL, *cs = NULL;
    OK(telecons_host_listen_loopback(h, lb, &hs));
    OK(telecons_client_connect_loopback(c, lb, &cs));
    /* 2 s at 30 pictures a second, then a still screen for 1 s, then rotated. */
    for (int i = 0; i < 60; i++) {
        OK(telecons_loopback_advance(lb, 33333));
        submit(h, &ae, 1180, 820);
    }
    CHECK(telecons_session_state(cs) == TELECONS_STATE_STREAMING);
    int calls_moving = ae.calls;
    OK(telecons_loopback_advance(lb, 1000000));
    int still = ae.calls - calls_moving;
    for (int i = 0; i < 30; i++) {
        submit(h, &ae, 820, 1180);
        OK(telecons_loopback_advance(lb, 33333));
    }
    printf("app host: %d encodes (%d while still), %d keyframes asked, %d reconfigures, client got %d (%d keyframes), %ux%u\n",
           ae.calls, still, ae.keyframes_asked, ae.reconfigures, vc.calls, vc.keyframes, ae.width, ae.height);
    CHECK(ae.bad == 0);
    CHECK(ae.calls > 80);
    CHECK(ae.codec == TELECONS_CODEC_H264);
    CHECK(ae.bitrate > 0);
    CHECK(ae.reconfigures >= 2); /* the first frame and the rotation */
    CHECK(ae.asked_after_fail);
    CHECK(ae.width == 820 && ae.height == 1180);
    CHECK(vc.width == 820 && vc.height == 1180);
    CHECK(vc.codec == TELECONS_CODEC_H264);
    CHECK(vc.bad == 0 && vc.out_of_order == 0);
    CHECK(vc.calls > 70);
    CHECK(vc.keyframes >= 2);
    CHECK(ae.released_twice == 0);
    OK(telecons_session_close(cs));
    OK(telecons_loopback_advance(lb, 200000));
    telecons_client_destroy(c);
    /* The last picture is held until the host goes; then every one is released once. */
    CHECK(ae.released < ae.submitted);
    telecons_host_destroy(h);
    CHECK(ae.released == ae.submitted);
    CHECK(ae.released_twice == 0);
    telecons_loopback_destroy(lb);
}

int main(void) {
    test_basics();
    test_stream(TELECONS_PROFILE_CLEAN);
    test_stream(TELECONS_PROFILE_LAN);
    test_stream(TELECONS_PROFILE_WAN);
    test_no_common_codec();
    test_app_backend();
    test_app_audio();
    test_app_host();
    if (failures) {
        fprintf(stderr, "abi loopback test: %d failures\n", failures);
        return 1;
    }
    printf("abi loopback test: ok\n");
    return 0;
}
