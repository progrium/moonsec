/* The C ABI over iroh on loopback, wall clock, the library's own threads: a host that
 * admits only paired clients turns an unpaired client away; pairing with a wrong PIN
 * fails and with the QR ticket succeeds; the paired client connects, streams, sends
 * input and clipboard text, and closes; both devices keep their keys and lists in their
 * state directories, so a second run of each pairs nothing and still connects. A
 * one-client host lets a second device take over: the first device's session ends with a
 * REPLACED bye and the second streams. */
#define _POSIX_C_SOURCE 200809L
#include <telecons.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <process.h>
#include <windows.h>
#define getpid _getpid
#else
#include <unistd.h>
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

/* Wait up to `ms` for an event of `type` (others are skipped, and counted in `seen`). */
static int seen[16];

static int wait_host(telecons_host *h, uint32_t type, uint32_t ms, telecons_event *out) {
    telecons_event ev;
    memset(&ev, 0, sizeof ev);
    ev.struct_size = sizeof ev;
    for (uint32_t waited = 0; waited < ms; waited += 50) {
        while (telecons_host_poll_event(h, &ev, 50) == 1) {
            if (ev.type < 16) seen[ev.type]++;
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

static telecons_host *new_host(const char *dir) {
    telecons_host_config hc;
    memset(&hc, 0, sizeof hc);
    hc.struct_size = sizeof hc;
    hc.state_dir = dir;
    hc.name = "abi test host";
    hc.flags = TELECONS_HOST_APP_INPUT; /* pairing required: the default */
    hc.clipboard = TELECONS_CLIPBOARD_APP;
    hc.width = 320;
    hc.height = 180;
    hc.relay_mode = TELECONS_RELAY_DISABLED; /* loopback only */
    telecons_host *h = NULL;
    OK(telecons_host_create(&hc, &h));
    return h;
}

static telecons_client *new_client(const char *dir, uint32_t flags) {
    telecons_client_config cc;
    memset(&cc, 0, sizeof cc);
    cc.struct_size = sizeof cc;
    cc.state_dir = dir;
    cc.name = "abi test client";
    cc.flags = flags;
    cc.clipboard = TELECONS_CLIPBOARD_APP;
    telecons_client *c = NULL;
    OK(telecons_client_create(&cc, &c));
    return c;
}

int main(void) {
    if (!(telecons_features() & TELECONS_FEATURE_IROH)) {
        fprintf(stderr, "abi iroh test: this library has no iroh transport\n");
        return 1;
    }
    char host_dir[512], client_dir[512];
    const char *tmp = getenv("TMPDIR");
#ifdef _WIN32
    if (!tmp) tmp = getenv("TEMP");
#endif
    if (!tmp) tmp = "/tmp";
    snprintf(host_dir, sizeof host_dir, "%s/telecons-abi-host-%d-%ld", tmp, (int)getpid(), (long)time(NULL));
    snprintf(client_dir, sizeof client_dir, "%s/telecons-abi-client-%d-%ld", tmp, (int)getpid(), (long)time(NULL));

    telecons_host *h = new_host(host_dir);
    /* Insecure on the client side only, so it dials the unpaired host and the host's
     * refusal is what gets tested. */
    telecons_client *c = new_client(client_dir, TELECONS_CLIENT_INSECURE_NO_PAIRING);
    if (!h || !c) return 1;
    char host_id[80], client_id[80];
    size_t len = 0;
    OK(telecons_host_id(h, host_id, sizeof host_id, &len));
    OK(telecons_client_id(c, client_id, sizeof client_id, &len));
    CHECK(telecons_host_ticket(h, host_id, sizeof host_id, &len) == TELECONS_ERR_STATE); /* not listening */
    OK(telecons_host_id(h, host_id, sizeof host_id, &len));

    OK(telecons_host_listen(h));
    CHECK(telecons_host_listen(h) == TELECONS_ERR_STATE);
    char ticket[1024];
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));
    CHECK(strncmp(ticket, "TELECONS", 7) == 0);

    /* Not paired yet: the host turns the client away. */
    telecons_session *cs = NULL;
    CHECK(telecons_client_connect(c, ticket, 10000, &cs) == TELECONS_ERR_REFUSED);
    CHECK(cs == NULL);
    telecons_event ev;
    CHECK(wait_host(h, TELECONS_EVENT_REFUSED, 5000, &ev));
    CHECK(strcmp(ev.peer_id, client_id) == 0);

    /* Pairing: a wrong PIN fails, the QR ticket pairs. */
    telecons_pair_config pc;
    memset(&pc, 0, sizeof pc);
    pc.struct_size = sizeof pc;
    pc.seconds = 60;
    telecons_pair_info pi;
    memset(&pi, 0, sizeof pi);
    pi.struct_size = sizeof pi;
    OK(telecons_host_pair_begin(h, &pc, &pi));
    CHECK(strlen(pi.pin) == 6);
    CHECK(strncmp(pi.qr_ticket, "TELECONS", 7) == 0 && strncmp(pi.addr_ticket, "TELECONS", 7) == 0);
    char wrong[8];
    strcpy(wrong, pi.pin);
    wrong[0] = wrong[0] == '0' ? '1' : '0';
    CHECK(telecons_client_pair(c, pi.addr_ticket, wrong) == TELECONS_ERR_REFUSED);
    CHECK(wait_host(h, TELECONS_EVENT_PAIR_FAILED, 5000, &ev));
    CHECK(ev.code == TELECONS_PAIR_FAIL_BAD_PROOF);
    CHECK(telecons_client_pair(c, pi.addr_ticket, NULL) == TELECONS_ERR_INVALID); /* no secret, no PIN */
    OK(telecons_client_pair(c, pi.qr_ticket, NULL));
    CHECK(wait_host(h, TELECONS_EVENT_PAIRED, 5000, &ev));
    CHECK(strcmp(ev.peer_id, client_id) == 0);
    CHECK(strcmp(ev.peer_name, "abi test client") == 0);
    CHECK(wait_host(h, TELECONS_EVENT_PAIR_CLOSED, 5000, &ev)); /* one pairing used it up */
    CHECK(ev.code == 1);
    OK(telecons_host_pair_end(h));

    /* The client's list of paired hosts: this host, its name and an address ticket. */
    telecons_paired_host ph[2];
    size_t n_hosts = 99;
    OK(telecons_client_paired_hosts(c, NULL, 0, &n_hosts));
    CHECK(n_hosts == 1);
    OK(telecons_client_paired_hosts(c, ph, 2, &n_hosts));
    CHECK(n_hosts == 1);
    CHECK(strcmp(ph[0].id, host_id) == 0);
    CHECK(strcmp(ph[0].name, "abi test host") == 0);
    CHECK(ph[0].paired_unix_s > 0);
    CHECK(strncmp(ph[0].ticket, "TELECONS", 8) == 0);
    CHECK(telecons_client_paired_hosts(c, NULL, 1, &n_hosts) == TELECONS_ERR_INVALID);

    /* Permissions: only for paired clients, only known bits. */
    CHECK(telecons_host_set_permissions(h, client_id, TELECONS_PERM_INPUT) == TELECONS_OK);
    CHECK(telecons_host_set_permissions(h, client_id, 0x80) == TELECONS_ERR_INVALID);
    CHECK(telecons_host_set_permissions(h, "not an id", TELECONS_PERM_ALL) == TELECONS_ERR_INVALID);
    CHECK(telecons_host_set_permissions(h, host_id, TELECONS_PERM_ALL) == TELECONS_ERR_REFUSED);
    CHECK(telecons_host_set_permissions(h, client_id, TELECONS_PERM_ALL) == TELECONS_OK);

    /* Paired: connect and stream. */
    OK(telecons_client_connect(c, ticket, 10000, &cs));
    CHECK(cs != NULL);
    CHECK(wait_client(c, TELECONS_EVENT_SESSION_STARTED, 10000, &ev));
    CHECK(ev.session == cs && ev.width == 320 && ev.format.codec == TELECONS_CODEC_PASSTHROUGH);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 5000, &ev));
    telecons_session *hs = ev.session;
    CHECK(hs != NULL);
    telecons_input key;
    memset(&key, 0, sizeof key);
    key.kind = TELECONS_INPUT_KEY;
    key.code = 0x2c; /* space */
    key.down = 1;
    OK(telecons_session_send_input(cs, &key));
    key.down = 0;
    OK(telecons_session_send_input(cs, &key));
    const char *text = "over iroh";
    OK(telecons_session_clipboard_set(cs, text, strlen(text)));
    CHECK(wait_host(h, TELECONS_EVENT_CLIPBOARD, 5000, &ev));
    char got[64];
    OK(telecons_session_clipboard_get(hs, got, sizeof got, &len));
    CHECK(strcmp(got, text) == 0);
    sleep_ms(1500);
    CHECK(seen[TELECONS_EVENT_INPUT] >= 2);

    telecons_telemetry t;
    memset(&t, 0, sizeof t);
    t.struct_size = sizeof t;
    OK(telecons_session_telemetry(cs, &t));
    CHECK(t.state == TELECONS_STATE_STREAMING);
    CHECK(t.frames > 60);
    CHECK(t.rtt_us > 0);
    CHECK(t.stages[TELECONS_STAGE_TOTAL].count > 0);
    printf("iroh: client presented %llu frames (lost %llu, freezes %llu), rtt %.2f ms, glass-to-glass p50 %.2f ms p99 %.2f ms\n",
           (unsigned long long)t.frames, (unsigned long long)t.frames_lost, (unsigned long long)t.freezes, t.rtt_us / 1000.0,
           t.stages[TELECONS_STAGE_TOTAL].p50_us / 1000.0, t.stages[TELECONS_STAGE_TOTAL].p99_us / 1000.0);

    OK(telecons_session_close(cs));
    CHECK(wait_client(c, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(ev.code == TELECONS_END_CLOSED);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(ev.code == TELECONS_END_PEER_CLOSED);
    telecons_session_release(cs);
    telecons_client_destroy(c);
    telecons_host_destroy(h);

    /* Both state directories kept the keys and the pairing: same IDs, connects at once. */
    h = new_host(host_dir);
    c = new_client(client_dir, 0);
    char id2[80];
    OK(telecons_host_id(h, id2, sizeof id2, &len));
    CHECK(strcmp(id2, host_id) == 0);
    OK(telecons_client_id(c, id2, sizeof id2, &len));
    CHECK(strcmp(id2, client_id) == 0);
    OK(telecons_host_listen(h));
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));
    OK(telecons_client_connect(c, ticket, 10000, &cs));
    CHECK(wait_client(c, TELECONS_EVENT_SESSION_STARTED, 10000, NULL));
    /* The restarted host's new address was saved with the pairing. */
    OK(telecons_client_paired_hosts(c, ph, 2, &n_hosts));
    CHECK(n_hosts == 1 && strcmp(ph[0].ticket, ticket) == 0);
    /* Destroying the client closes its session; the host hears the bye. */
    telecons_client_destroy(c);
    CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
    CHECK(ev.code == TELECONS_END_PEER_CLOSED);
    telecons_host_destroy(h);

    /* A client refuses a host it never paired with. */
    char other_dir[600];
    snprintf(other_dir, sizeof other_dir, "%s-other", host_dir);
    h = new_host(other_dir);
    c = new_client(client_dir, 0);
    OK(telecons_host_listen(h));
    OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));
    CHECK(telecons_client_connect(c, ticket, 10000, &cs) == TELECONS_ERR_REFUSED);
    /* Forgetting the paired host: gone from the list, and from the state directory. */
    CHECK(telecons_client_forget_host(c, "not an id") == TELECONS_ERR_INVALID);
    OK(telecons_client_forget_host(c, host_id));
    CHECK(telecons_client_forget_host(c, host_id) == TELECONS_ERR_REFUSED);
    OK(telecons_client_paired_hosts(c, ph, 2, &n_hosts));
    CHECK(n_hosts == 0);
    telecons_client_destroy(c);
    c = new_client(client_dir, 0);
    OK(telecons_client_paired_hosts(c, ph, 2, &n_hosts));
    CHECK(n_hosts == 0);
    telecons_client_destroy(c);
    telecons_host_destroy(h);

    /* Takeover: a one-client host (max_clients 0 = 1) busy with one device admits a
     * second; the first's session ends with a REPLACED bye, the second streams. */
    {
        telecons_host_config hc;
        memset(&hc, 0, sizeof hc);
        hc.struct_size = sizeof hc;
        hc.state_dir = "";
        hc.name = "abi takeover host";
        hc.flags = TELECONS_HOST_INSECURE_NO_PAIRING;
        hc.width = 320;
        hc.height = 180;
        hc.relay_mode = TELECONS_RELAY_DISABLED;
        h = NULL;
        OK(telecons_host_create(&hc, &h));
        telecons_client *c1 = new_client("", TELECONS_CLIENT_INSECURE_NO_PAIRING);
        telecons_client *c2 = new_client("", TELECONS_CLIENT_INSECURE_NO_PAIRING);
        if (!h || !c1 || !c2) return 1;
        OK(telecons_host_listen(h));
        OK(telecons_host_ticket(h, ticket, sizeof ticket, &len));
        telecons_session *s1 = NULL, *s2 = NULL;
        OK(telecons_client_connect(c1, ticket, 10000, &s1));
        CHECK(wait_client(c1, TELECONS_EVENT_SESSION_STARTED, 10000, NULL));
        CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 5000, &ev));
        telecons_session *h1 = ev.session;
        OK(telecons_client_connect(c2, ticket, 10000, &s2));
        CHECK(s2 != NULL);
        CHECK(wait_client(c1, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
        CHECK(ev.session == s1 && ev.code == TELECONS_END_PEER_CLOSED && ev.end_detail == TELECONS_BYE_REPLACED);
        CHECK(wait_host(h, TELECONS_EVENT_SESSION_ENDED, 5000, &ev));
        CHECK(ev.session == h1 && ev.code == TELECONS_END_CLOSED && ev.end_detail == TELECONS_BYE_REPLACED);
        CHECK(wait_client(c2, TELECONS_EVENT_SESSION_STARTED, 10000, NULL));
        CHECK(wait_host(h, TELECONS_EVENT_SESSION_STARTED, 5000, &ev));
        CHECK(ev.session != NULL && ev.session != h1);
        sleep_ms(500);
        memset(&t, 0, sizeof t);
        t.struct_size = sizeof t;
        OK(telecons_session_telemetry(s2, &t));
        CHECK(t.state == TELECONS_STATE_STREAMING && t.frames > 0);
        telecons_session_release(s1);
        telecons_session_release(s2);
        telecons_client_destroy(c1);
        telecons_client_destroy(c2);
        telecons_host_destroy(h);
    }

    if (failures) {
        fprintf(stderr, "abi iroh test: %d failures (state in %s and %s)\n", failures, host_dir, client_dir);
        return 1;
    }
    printf("abi iroh test: ok\n");
    return 0;
}
