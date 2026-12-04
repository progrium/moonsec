/* A multi-user host through the C ABI over iroh on loopback (spec/multi-user-v0.md): one
 * host with max_clients 2 streams to two clients at once; a third is refused while both
 * are in. Input follows the owner policy: the first member holds it, the second's input
 * is dropped until the host gives it input; INPUT_OWNER says who holds it on both
 * sides. One member leaving keeps the other streaming and frees a slot. Then a
 * TELECONS_BACKEND_APP host (the app hands in pictures and encodes them) streams its one
 * encode to two app-backend clients, as the iOS screen share does. */
#define _POSIX_C_SOURCE 200809L
#include <telecons.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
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

/* Host events: input per session, and the last input owner, are recorded as they pass. */
static telecons_session *input_from[64];
static int n_inputs = 0;
static telecons_session *host_owner = NULL;
static int host_owner_events = 0;

static void note_host(const telecons_event *ev) {
    if (ev->type == TELECONS_EVENT_INPUT && n_inputs < 64) input_from[n_inputs++] = ev->session;
    if (ev->type == TELECONS_EVENT_INPUT_OWNER) {
        host_owner = ev->session;
        host_owner_events++;
    }
}

static int wait_host(telecons_host *h, uint32_t type, uint32_t ms, telecons_event *out) {
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    for (uint32_t waited = 0; waited < ms; waited += 50) {
        while (telecons_host_poll_event(h, &ev, 50) == 1) {
            note_host(&ev);
            if (ev.type == type) {
                if (out) *out = ev;
                return 1;
            }
        }
    }
    return 0;
}

static void drain_host(telecons_host *h, uint32_t ms) { wait_host(h, 0xffff, ms, NULL); }

/* Client events: the last INPUT_OWNER per client. */
typedef struct {
    telecons_client *c;
    telecons_session *s;
    int owner_events;
    telecons_session *owner; /* this client's session when it holds input, else NULL */
} client;

static int wait_client(client *cl, uint32_t type, uint32_t ms, telecons_event *out) {
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    for (uint32_t waited = 0; waited < ms; waited += 50) {
        while (telecons_client_poll_event(cl->c, &ev, 50) == 1) {
            if (ev.type == TELECONS_EVENT_INPUT_OWNER) {
                cl->owner_events++;
                cl->owner = ev.session;
            }
            if (ev.type == type) {
                if (out) *out = ev;
                return 1;
            }
        }
    }
    return 0;
}

static void new_client(client *cl, const char *name) {
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = "";
    cc.name = name;
    cc.flags = TELECONS_CLIENT_INSECURE_NO_PAIRING;
    cc.clipboard = TELECONS_CLIPBOARD_APP;
    memset(cl, 0, sizeof *cl);
    OK(telecons_client_create(&cc, &cl->c));
}

static void key(telecons_session *s, uint32_t code) {
    telecons_input in;
    memset(&in, 0, sizeof in);
    in.kind = TELECONS_INPUT_KEY;
    in.code = code;
    in.down = 1;
    OK(telecons_session_send_input(s, &in));
    in.down = 0;
    OK(telecons_session_send_input(s, &in));
}

static int inputs_from(telecons_session *s) {
    int n = 0;
    for (int i = 0; i < n_inputs; i++) n += input_from[i] == s;
    return n;
}

/* TELECONS_BACKEND_APP: a fake encoder (a start code and a counter) and pictures that are
 * plain numbers; every picture handed in must come back once through release_image. */
typedef struct {
    int encodes, keyframes, bad, submitted, released, twice;
    unsigned char live[8192];
    unsigned char buf[32];
} app_host;

static int32_t app_encode(void *ctx, const telecons_encode_request *rq, telecons_encoded *out) {
    app_host *ah = (app_host *)ctx;
    uintptr_t id = (uintptr_t)rq->image;
    if (id == 0 || id >= 8192 || !ah->live[id]) ah->bad++;
    ah->encodes++;
    if (rq->keyframe) ah->keyframes++;
    memset(ah->buf, 0, sizeof ah->buf);
    ah->buf[3] = 1;
    ah->buf[4] = rq->keyframe ? 0x65 : 0x41;
    memcpy(ah->buf + 8, &id, sizeof id);
    out->data = ah->buf;
    out->len = sizeof ah->buf;
    out->keyframe = rq->keyframe;
    return TELECONS_ENCODE_OK;
}

static void app_release(void *ctx, void *image) {
    app_host *ah = (app_host *)ctx;
    uintptr_t id = (uintptr_t)image;
    if (id == 0 || id >= 8192) return;
    if (!ah->live[id]) ah->twice++;
    ah->live[id] = 0;
    ah->released++;
}

static int app_frames[2];
static int32_t app_video(void *ctx, const telecons_access_unit *au) {
    (void)au;
    (*(int *)ctx)++;
    return TELECONS_VIDEO_SHOWN;
}

/* Hands in a picture every 20 ms for `ms`. */
static void pump(telecons_host *h, app_host *ah, int ms) {
    for (int t = 0; t < ms; t += 20) {
        if (ah->submitted + 1 >= 8192) return;
        uintptr_t id = (uintptr_t)++ah->submitted;
        telecons_app_image im;
        memset(&im, 0, sizeof im);
        im.struct_size = sizeof im;
        im.width = 640;
        im.height = 360;
        im.image = (void *)id;
        ah->live[id] = 1;
        OK(telecons_host_submit_frame(h, &im));
        sleep_ms(20);
    }
}

static void test_app_host(void) {
    app_host ah;
    memset(&ah, 0, sizeof ah);
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.max_clients = 2;
    hc.backend = TELECONS_BACKEND_APP;
    hc.flags = TELECONS_HOST_INSECURE_NO_PAIRING | TELECONS_HOST_NO_AUDIO | TELECONS_HOST_RATE_CONTROL;
    hc.relay_mode = TELECONS_RELAY_DISABLED;
    hc.on_encode = app_encode;
    hc.encode_ctx = &ah;
    hc.release_image = app_release;
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));
    if (!h) return;
    OK(telecons_host_listen(h));
    char ticket[1024];
    size_t len = 0;
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));
    pump(h, &ah, 100); /* a picture before anyone joins */
    client cl[2];
    for (int i = 0; i < 2; i++) {
        telecons_client_config cc;
        memset(&cc, 0, sizeof cc);
        cc.struct_size = sizeof cc;
        cc.state_dir = "";
        cc.backend = TELECONS_BACKEND_APP;
        cc.flags = TELECONS_CLIENT_INSECURE_NO_PAIRING;
        cc.on_video = app_video;
        cc.video_ctx = &app_frames[i];
        memset(&cl[i], 0, sizeof cl[i]);
        OK(telecons_client_create(&cc, &cl[i].c));
        OK(telecons_client_connect(cl[i].c, ticket, 10000, &cl[i].s));
        telecons_event ev;
        int started = 0;
        for (int t = 0; t < 50 && !started; t++) {
            pump(h, &ah, 100);
            started = wait_client(&cl[i], TELECONS_EVENT_SESSION_STARTED, 50, &ev);
        }
        CHECK(started);
        if (i == 0) printf("app host, multi-user: codec %u, %ux%u\n", ev.format.codec, ev.width, ev.height);
        CHECK(ev.format.codec == TELECONS_CODEC_HEVC); /* preferred when encode_codecs is 0 (both) */
        CHECK(ev.width == 640 && ev.height == 360);
        CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 2000, &ev));
        CHECK(strlen(ev.peer_id) == 64); /* the client's ID on the host's session events */
    }
    int before0 = app_frames[0], before1 = app_frames[1];
    pump(h, &ah, 1500);
    printf("app host, multi-user: %d encodes (%d keyframes), clients got %d and %d frames in 1.5 s\n",
           ah.encodes, ah.keyframes, app_frames[0] - before0, app_frames[1] - before1);
    CHECK(app_frames[0] - before0 > 30 && app_frames[1] - before1 > 30);
    CHECK(ah.bad == 0 && ah.twice == 0);
    for (int i = 0; i < 2; i++) telecons_client_destroy(cl[i].c);
    drain_host(h, 500);
    telecons_host_destroy(h);
    CHECK(ah.released == ah.submitted && ah.twice == 0);
}

int main(void) {
    if (!(telecons_features() & TELECONS_FEATURE_MULTI_USER)) {
        fprintf(stderr, "abi multi test: this library has no multi-user sessions\n");
        return 1;
    }
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = "";
    hc.name = "abi multi host";
    hc.max_clients = 2;
    hc.flags = TELECONS_HOST_APP_INPUT | TELECONS_HOST_INSECURE_NO_PAIRING; /* no pairing in this test */
    hc.clipboard = TELECONS_CLIPBOARD_APP;
    hc.width = 320;
    hc.height = 180;
    hc.relay_mode = TELECONS_RELAY_DISABLED;
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));
    hc.max_clients = 33;
    telecons_host *bad = NULL;
    CHECK(telecons_host_create(&hc, &bad) == TELECONS_ERR_INVALID);
    if (!h) return 1;
    CHECK(telecons_host_give_input(h, NULL) == TELECONS_ERR_STATE); /* nobody yet */
    OK(telecons_host_listen(h));
    char ticket[1024];
    size_t len = 0;
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));

    client a, b, c;
    new_client(&a, "alice");
    new_client(&b, "bob");
    new_client(&c, "carol");
    telecons_event ev;

    /* Two members join and both stream the one encode. */
    OK(telecons_client_connect(a.c, ticket, 10000, &a.s));
    CHECK(wait_client(&a, TELECONS_EVENT_SESSION_STARTED, 10000, &ev));
    CHECK(ev.width == 320 && ev.format.codec == TELECONS_CODEC_PASSTHROUGH);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 5000, &ev));
    telecons_session *ha = ev.session;
    OK(telecons_client_connect(b.c, ticket, 10000, &b.s));
    CHECK(wait_client(&b, TELECONS_EVENT_SESSION_STARTED, 10000, &ev));
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 5000, &ev));
    telecons_session *hb = ev.session;
    CHECK(ha && hb && ha != hb);

    /* Full: the third is refused as busy. */
    CHECK(telecons_client_connect(c.c, ticket, 10000, &c.s) == TELECONS_ERR_REFUSED);
    CHECK(wait_host(h, TELECONS_EVENT_REFUSED, 5000, &ev));
    CHECK(ev.code == 1);

    /* The first member holds input (owner policy, auto owner); the second's is dropped. */
    wait_client(&a, 0xffff, 1500, NULL);
    wait_client(&b, 0xffff, 500, NULL);
    CHECK(a.owner_events >= 1 && a.owner == a.s);
    CHECK(b.owner_events >= 1 && b.owner == NULL);
    drain_host(h, 200);
    CHECK(host_owner == ha);
    key(a.s, 0x04);
    key(b.s, 0x05);
    sleep_ms(1000);
    drain_host(h, 300);
    CHECK(inputs_from(ha) >= 2);
    CHECK(inputs_from(hb) == 0);

    /* The host's user gives input to the second member. */
    OK(telecons_session_request_input(b.s));
    CHECK(telecons_session_request_input(ha) == TELECONS_ERR_STATE); /* from the client side only */
    OK(telecons_host_give_input(h, hb));
    CHECK(wait_client(&b, TELECONS_EVENT_INPUT_OWNER, 5000, &ev));
    CHECK(b.owner == b.s);
    wait_client(&a, 0xffff, 500, NULL);
    CHECK(a.owner == NULL);
    drain_host(h, 200);
    CHECK(host_owner == hb);
    int before = inputs_from(hb);
    key(b.s, 0x06);
    sleep_ms(1000);
    drain_host(h, 300);
    CHECK(inputs_from(hb) >= before + 2);

    /* Clipboard per member. */
    const char *text = "from bob";
    OK(telecons_session_clipboard_set(b.s, text, strlen(text)));
    CHECK(wait_host(h, TELECONS_EVENT_CLIPBOARD, 5000, &ev));
    CHECK(ev.session == hb);
    char got[64];
    OK(telecons_session_clipboard_get(hb, got, sizeof got, &len));
    CHECK(strcmp(got, text) == 0);

    /* The first leaves: the second keeps streaming, and the slot is free again. */
    OK(telecons_session_close(a.s));
    CHECK(wait_client(&a, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(ev.session == ha && ev.code == TELECONS_END_PEER_CLOSED);
    telecons_session_release(ha);
    telecons_telemetry t0, t1;
    memset(&t0, 0, sizeof t0);
    t0.struct_size = sizeof t0;
    t1 = t0;
    OK(telecons_session_telemetry(b.s, &t0));
    sleep_ms(1000);
    OK(telecons_session_telemetry(b.s, &t1));
    CHECK(t1.state == TELECONS_STATE_STREAMING && t1.frames > t0.frames + 30);
    OK(telecons_client_connect(c.c, ticket, 10000, &c.s));
    CHECK(wait_client(&c, TELECONS_EVENT_SESSION_STARTED, 10000, &ev));
    OK(telecons_session_telemetry(hb, &t1));
    printf("multi: second member got %llu frames (host side), rtt %.2f ms; third joined after the first left\n",
           (unsigned long long)t1.frames, t1.rtt_us / 1000.0);

    telecons_client_destroy(a.c);
    telecons_client_destroy(b.c);
    telecons_client_destroy(c.c);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, NULL));
    telecons_host_destroy(h);

    test_app_host();

    if (failures) {
        fprintf(stderr, "abi multi test: %d failures\n", failures);
        return 1;
    }
    printf("abi multi test: ok\n");
    return 0;
}
