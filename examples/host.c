/* A small telecons host on the public C API.
 *
 *   telecons-example-host [--system [--windows | --window ID|pick [--focus]]]
 *                        [--relay | --relay-url URL [--relay-ca PEM-FILE]] [--pair]
 *                        [--seconds N] [--state-dir DIR] [--web BASE]
 *
 * Listens over iroh, prints the ticket clients connect with, and with --pair opens a
 * pairing window and prints the QR ticket and PIN; then only paired clients get in.
 * Prints events as they come and the session's telemetry every two seconds. It streams
 * the synthetic test pattern (TELECONS_BACKEND_SYNTHETIC), or with --system the screen,
 * through the OS's capture and encoder (TELECONS_BACKEND_SYSTEM, in libraries built with
 * it: TELECONS_FEATURE_SYSTEM_BACKEND). --windows lists the windows it can share instead
 * (macOS), and --window shares one of them, by its id, or with `pick` the one the user
 * picks in the OS's dialog (Linux: the ScreenCast portal) (TELECONS_FEATURE_WINDOWS);
 * --focus brings it to the front when a session starts (macOS).
 *
 * --relay-url uses one self-hosted relay instead of n0's (TELECONS_RELAY_CUSTOM), such as
 * `iroh-relay --dev` on http://127.0.0.1:3340, which browsers reach too: then the tickets
 * are also printed as web client links under --web (default http://127.0.0.1:8790, what
 * `npm run local` in web/ serves; see web/README.md, "A native host in the browser"). */
#define _POSIX_C_SOURCE 200809L
#include <telecons.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static char *read_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        exit(2);
    }
    static char buf[64 * 1024];
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = 0;
    return buf;
}

static void web_link(const char *web, const char *what, const char *ticket, const char *relay) {
    printf("  %s: %s/client.html?ticket=%s&relay=%s\n", what, web, ticket, relay);
}

static void die(const char *what, telecons_status st) {
    char err[512];
    size_t len = 0;
    telecons_last_error(err, sizeof err, &len);
    fprintf(stderr, "%s: %s: %s\n", what, telecons_status_string(st), len < sizeof err ? err : "");
    exit(1);
}

static const char *event_name(uint32_t type) {
    switch (type) {
    case TELECONS_EVENT_SESSION_STARTED: return "session started";
    case TELECONS_EVENT_SESSION_ENDED: return "session ended";
    case TELECONS_EVENT_FORMAT_CHANGED: return "format changed";
    case TELECONS_EVENT_INPUT: return "input";
    case TELECONS_EVENT_CLIPBOARD: return "clipboard";
    case TELECONS_EVENT_PATH_CHANGED: return "path changed";
    case TELECONS_EVENT_PAIRED: return "paired";
    case TELECONS_EVENT_PAIR_FAILED: return "pairing failed";
    case TELECONS_EVENT_PAIR_CLOSED: return "pairing window closed";
    case TELECONS_EVENT_REFUSED: return "refused an unpaired client";
    default: return "event";
    }
}

int main(int argc, char **argv) {
    int relay = 0, pair = 0, sys = 0, seconds = 60, list_windows = 0, focus = 0;
    uint64_t window = 0;
    const char *state_dir = NULL; /* the per-user default */
    const char *relay_url = NULL, *relay_ca = NULL, *web = "http://127.0.0.1:8790";
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--relay") == 0) relay = 1;
        else if (strcmp(argv[i], "--system") == 0) sys = 1;
        else if (strcmp(argv[i], "--pair") == 0) pair = 1;
        else if (strcmp(argv[i], "--seconds") == 0 && i + 1 < argc) seconds = atoi(argv[++i]);
        else if (strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc) state_dir = argv[++i];
        else if (strcmp(argv[i], "--relay-url") == 0 && i + 1 < argc) relay_url = argv[++i];
        else if (strcmp(argv[i], "--relay-ca") == 0 && i + 1 < argc) relay_ca = read_file(argv[++i]);
        else if (strcmp(argv[i], "--web") == 0 && i + 1 < argc) web = argv[++i];
        else if (strcmp(argv[i], "--windows") == 0) list_windows = 1;
        else if (strcmp(argv[i], "--focus") == 0) focus = 1;
        else if (strcmp(argv[i], "--window") == 0 && i + 1 < argc) {
            i++;
            window = strcmp(argv[i], "pick") == 0 ? TELECONS_WINDOW_PICK : strtoull(argv[i], NULL, 10);
        } else {
            fprintf(stderr, "usage: %s [--system [--windows | --window ID|pick [--focus]]] [--relay | --relay-url URL [--relay-ca PEM-FILE]] [--pair] [--seconds N] [--state-dir DIR] [--web BASE]\n", argv[0]);
            return 2;
        }
    }
    printf("telecons %s\n", telecons_version_string());

    telecons_host_config cfg;
    memset(&cfg, 0, sizeof cfg); /* zero is the default for every field */
    cfg.struct_size = sizeof cfg;
    cfg.backend = sys ? TELECONS_BACKEND_SYSTEM : TELECONS_BACKEND_SYNTHETIC;
    cfg.state_dir = state_dir;
    cfg.relay_mode = relay_url ? TELECONS_RELAY_CUSTOM : relay ? TELECONS_RELAY_DEFAULT : TELECONS_RELAY_DISABLED;
    cfg.relay_url = relay_url;
    cfg.relay_ca_pem = relay_ca;
    cfg.flags = TELECONS_HOST_RATE_CONTROL | TELECONS_HOST_LOSS_POLICY;
    cfg.window = window;
    if (focus) cfg.flags |= TELECONS_HOST_FOCUS_WINDOW;
    telecons_host *host = NULL;
    telecons_status st = telecons_host_create(&cfg, &host);
    if (st != TELECONS_OK) die("create", st);
    if (list_windows) {
        telecons_window_info wi[64];
        size_t n = 0;
        if ((st = telecons_host_windows(host, wi, 64, &n)) != TELECONS_OK) die("windows", st);
        for (size_t i = 0; i < n && i < 64; i++)
            printf("%llu\t%s\t%s\t%ux%u\n", (unsigned long long)wi[i].id, wi[i].app, wi[i].title, wi[i].width, wi[i].height);
        telecons_host_destroy(host);
        return 0;
    }
    if ((st = telecons_host_listen(host)) != TELECONS_OK) die("listen", st);

    char id[80], ticket[1024];
    size_t len = 0;
    telecons_host_id(host, id, sizeof id, &len);
    if ((st = telecons_host_ticket(host, ticket, sizeof ticket, &len)) != TELECONS_OK) die("ticket", st);
    printf("host %.16s...\nconnect with:\n  telecons-example-client connect %s\n", id, ticket);
    if (relay_url) web_link(web, "in a browser (once paired)", ticket, relay_url);
    if (pair) {
        telecons_pair_config pc = {sizeof pc, 120, 1, TELECONS_PAIR_QR_AND_PIN};
        telecons_pair_info pi;
        memset(&pi, 0, sizeof pi);
        pi.struct_size = sizeof pi;
        if ((st = telecons_host_pair_begin(host, &pc, &pi)) != TELECONS_OK) die("pair", st);
        printf("pair within %u s:\n  telecons-example-client pair %s\nor with the PIN %s:\n  telecons-example-client pair %s %s\n",
               pi.seconds, pi.qr_ticket, pi.pin, pi.addr_ticket, pi.pin);
        if (relay_url) web_link(web, "in a browser (pairs, then connects)", pi.qr_ticket, relay_url);
    }
    fflush(stdout);

    telecons_session *session = NULL;
    time_t end = time(NULL) + seconds, next_report = time(NULL) + 2;
    while (time(NULL) < end) {
        telecons_event ev;
        memset(&ev, 0, sizeof ev);
        ev.struct_size = sizeof ev;
        while (telecons_host_poll_event(host, &ev, 100) == 1) {
            printf("%s", event_name(ev.type));
            if (ev.type == TELECONS_EVENT_SESSION_STARTED) {
                session = ev.session;
                printf(": codec %u, %ux%u", ev.format.codec, ev.width, ev.height);
            } else if (ev.type == TELECONS_EVENT_SESSION_ENDED) {
                printf(" (reason %d)", ev.code);
                telecons_session_release(ev.session);
                if (ev.session == session) session = NULL;
            } else if (ev.type == TELECONS_EVENT_PAIRED) {
                printf(": %s (%.16s...)", ev.peer_name, ev.peer_id);
            } else if (ev.type == TELECONS_EVENT_INPUT) {
                printf(": kind %u code %u down %d", ev.input.kind, ev.input.code, ev.input.down);
            }
            printf("\n");
        }
        if (session && time(NULL) >= next_report) {
            telecons_telemetry t;
            memset(&t, 0, sizeof t);
            t.struct_size = sizeof t;
            if (telecons_session_telemetry(session, &t) == TELECONS_OK)
                printf("  sent %llu frames at %llu kbit/s, rtt %.1f ms, encode p50 %.2f ms%s\n",
                       (unsigned long long)t.frames, (unsigned long long)(t.bitrate_bps / 1000), t.rtt_us / 1000.0,
                       t.stages[TELECONS_STAGE_ENCODE].p50_us / 1000.0, (t.flags & TELECONS_TELEMETRY_RELAYED) ? ", relayed" : "");
            next_report = time(NULL) + 2;
        }
        fflush(stdout);
    }
    telecons_host_destroy(host); /* tells the client goodbye */
    return 0;
}
