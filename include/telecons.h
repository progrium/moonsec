/*
 * telecons.h: the public C ABI of the telecons streaming library.
 *
 * Version 1.0 DRAFT. Not frozen: names and layouts may still change until the
 * header is marked 1.0 (see spec/c-abi-v1.md, "Freeze"). After the freeze,
 * 1.x releases only add: new functions, new constants, and new fields at the
 * end of structs that start with `struct_size`.
 *
 * Rules (spec/c-abi-v1.md has the full text):
 *   - Handles are opaque. Every function takes NULL safely and returns
 *     TELECONS_ERR_INVALID (or does nothing, for destroy).
 *   - Every struct the caller passes in or gets filled starts with
 *     `uint32_t struct_size`, set by the caller to sizeof(that struct). The
 *     library reads and writes only the first struct_size bytes, so a caller
 *     built against an older 1.x header keeps working with a newer library.
 *     Zero-initialise config structs: zero means "default" for every field.
 *   - Buffers are the caller's. String outputs take (buf, cap, &len): len is
 *     set to the full length without the NUL; if cap <= len the call returns
 *     TELECONS_ERR_BUFFER_TOO_SMALL and writes nothing.
 *   - Strings are UTF-8 and NUL-terminated. Input strings are copied; the
 *     caller may free them when the call returns.
 *   - Every function is thread-safe. Callbacks run on library threads (or
 *     inside telecons_loopback_advance) and must not call telecons functions.
 *   - Errors: a negative telecons_status. telecons_last_error() gives the detail
 *     for the calling thread's last failed call.
 */
#ifndef TELECONS_H
#define TELECONS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32) && defined(TELECONS_SHARED)
#define TELECONS_API __declspec(dllimport)
#else
#define TELECONS_API
#endif

/* ------------------------------------------------------------------------- */
/* Version                                                                   */

#define TELECONS_ABI_MAJOR 1
#define TELECONS_ABI_MINOR 0
#define TELECONS_ABI_PATCH 0
/* (major << 16) | (minor << 8) | patch */
#define TELECONS_ABI_VERSION ((TELECONS_ABI_MAJOR << 16) | (TELECONS_ABI_MINOR << 8) | TELECONS_ABI_PATCH)

/* The ABI version of the library actually loaded, as TELECONS_ABI_VERSION. A
 * caller built against major M works with any loaded library of major M. */
TELECONS_API uint32_t telecons_version(void);
/* "1.0.0-draft" and build details. Static storage; never NULL. */
TELECONS_API const char *telecons_version_string(void);

/* What this build of the library can do (TELECONS_FEATURE_*). */
#define TELECONS_FEATURE_LOOPBACK 0x0001u       /* in-process simulated network */
#define TELECONS_FEATURE_IROH 0x0002u           /* the iroh transport: tickets, relays, pairing */
#define TELECONS_FEATURE_SYSTEM_BACKEND 0x0004u /* the OS capture/encode/decode/present backend */
#define TELECONS_FEATURE_MULTI_USER 0x0008u     /* more than one client per host */
#define TELECONS_FEATURE_DISPLAYS 0x0010u       /* display listing and switching */
#define TELECONS_FEATURE_WINDOWS 0x0020u        /* sharing one window (telecons_host_config.window) */
#define TELECONS_FEATURE_APP_BACKEND 0x0040u    /* TELECONS_BACKEND_APP clients: the app decodes and shows the video */
#define TELECONS_FEATURE_APP_AUDIO 0x0080u      /* TELECONS_CLIENT_APP_AUDIO and telecons_session_read_audio */
#define TELECONS_FEATURE_APP_HOST 0x0100u       /* TELECONS_BACKEND_APP hosts: the app captures and encodes (telecons_host_submit_frame) */
TELECONS_API uint32_t telecons_features(void);

/* ------------------------------------------------------------------------- */
/* Status codes                                                              */

typedef int32_t telecons_status;

#define TELECONS_OK 0
#define TELECONS_ERR_INVALID (-1)          /* bad argument, NULL handle, struct_size too small */
#define TELECONS_ERR_UNSUPPORTED (-2)      /* not in this build, on this platform, or by this backend */
#define TELECONS_ERR_NO_MEMORY (-3)
#define TELECONS_ERR_STATE (-4)            /* not callable now (listening twice, session ended, ...) */
#define TELECONS_ERR_BUFFER_TOO_SMALL (-5) /* len holds the size needed */
#define TELECONS_ERR_TIMEOUT (-6)
#define TELECONS_ERR_TRANSPORT (-7) /* bind, connect or accept failed */
#define TELECONS_ERR_REFUSED (-8)   /* pairing failed, not paired, admission refused */
#define TELECONS_ERR_BACKEND (-9)   /* capture, encoder, decoder or presenter failed */
#define TELECONS_ERR_IO (-10)       /* the state directory could not be read or written */
#define TELECONS_ERR_INTERNAL (-99)

/* A short constant name ("TELECONS_ERR_TIMEOUT"); never NULL. */
TELECONS_API const char *telecons_status_string(telecons_status status);
/* The detail of the calling thread's last failed call ("" if none). */
TELECONS_API telecons_status telecons_last_error(char *buf, size_t cap, size_t *len);

/* ------------------------------------------------------------------------- */
/* Handles                                                                   */

typedef struct telecons_host telecons_host;         /* a device that streams its screen */
typedef struct telecons_client telecons_client;     /* a device that shows a host's screen */
typedef struct telecons_session telecons_session;   /* one host <-> client stream */
typedef struct telecons_loopback telecons_loopback; /* an in-process simulated network */

/* ------------------------------------------------------------------------- */
/* Shared constants                                                          */

#define TELECONS_BACKEND_SYNTHETIC 0 /* test pattern, passthrough codec, scripted input */
#define TELECONS_BACKEND_SYSTEM 1    /* the OS backend (TELECONS_FEATURE_SYSTEM_BACKEND) */
#define TELECONS_BACKEND_APP 2       /* client: the app decodes and shows the video (telecons_client_config.on_video);
                                      * host: the app captures and encodes it (telecons_host_config.on_encode) */

#define TELECONS_CODEC_H264 1
#define TELECONS_CODEC_HEVC 2
#define TELECONS_CODEC_AV1 3
#define TELECONS_CODEC_PASSTHROUGH 250 /* the synthetic backend's codec */

/* Bitmask of codecs, for telecons_client_config.codecs. */
#define TELECONS_CODECS_H264 0x01u
#define TELECONS_CODECS_HEVC 0x02u
#define TELECONS_CODECS_AV1 0x04u
#define TELECONS_CODECS_PASSTHROUGH 0x08u

#define TELECONS_CHROMA_420 0
#define TELECONS_CHROMA_444 1

#define TELECONS_COLOR_SDR_BT709 0
#define TELECONS_COLOR_HDR10 1 /* BT.2020, PQ, 10-bit */

#define TELECONS_RELAY_DISABLED 0 /* direct paths only; binds on loopback unless bind_addr says otherwise */
#define TELECONS_RELAY_DEFAULT 1  /* the public n0 relays and discovery; binds on all interfaces */
#define TELECONS_RELAY_CUSTOM 2   /* relay_url only (a self-hosted relay); no n0 relays or discovery */

#define TELECONS_CLIPBOARD_OFF 0
#define TELECONS_CLIPBOARD_SYSTEM 1 /* sync the OS clipboard */
#define TELECONS_CLIPBOARD_APP 2    /* the app's: telecons_session_clipboard_set/get, TELECONS_EVENT_CLIPBOARD */

/* The coded video format of a stream. Frozen layout. */
typedef struct telecons_video_format {
    uint32_t codec;     /* TELECONS_CODEC_* */
    uint32_t chroma;    /* TELECONS_CHROMA_* */
    uint32_t bit_depth; /* 8 or 10 */
    uint32_t color;     /* TELECONS_COLOR_* */
} telecons_video_format;

/* ------------------------------------------------------------------------- */
/* Input                                                                     */

#define TELECONS_INPUT_KEY 1      /* code: USB HID keyboard usage; down */
#define TELECONS_INPUT_BUTTON 2   /* code: mouse button, 1-based; down */
#define TELECONS_INPUT_SCROLL 3   /* x, y: 120 per wheel notch */
#define TELECONS_INPUT_MOVE_REL 4 /* x, y: relative motion */
#define TELECONS_INPUT_MOVE_ABS 5 /* x, y: 0..65535 across the streamed display */
#define TELECONS_INPUT_GAMEPAD 6  /* code: pad index 0..3; down: connected; pad_* fields */

/* One input event. Frozen layout; new kinds may be added. */
typedef struct telecons_input {
    uint32_t kind; /* TELECONS_INPUT_* */
    uint32_t code;
    int32_t down; /* 1 pressed / connected, 0 released / disconnected */
    int32_t x;
    int32_t y;
    uint32_t pad_buttons; /* XInput button order */
    int16_t pad_lx, pad_ly, pad_rx, pad_ry;
    uint16_t pad_lt, pad_rt;
    uint32_t reserved;
    /* Client: when it happened, on the client's monotonic clock (0 = now).
     * Host: when the client says it happened, on the host's clock. */
    int64_t time_us;
} telecons_input;

/* ------------------------------------------------------------------------- */
/* Host                                                                      */

#define TELECONS_HOST_YUV444 0x0001u        /* prefer 4:4:4 when the client decodes it */
#define TELECONS_HOST_TEN_BIT 0x0002u       /* prefer 10-bit when the client decodes it */
#define TELECONS_HOST_NO_HDR 0x0004u        /* never send HDR10, even from an HDR display */
#define TELECONS_HOST_RATE_CONTROL 0x0008u  /* adapt bitrate, resolution and frame rate to the link */
#define TELECONS_HOST_LOSS_POLICY 0x0010u   /* choose NACK, FEC or relay mode per path */
#define TELECONS_HOST_NO_AUDIO 0x0020u      /* don't stream the backend's audio */
#define TELECONS_HOST_APP_INPUT 0x0040u     /* deliver client input as TELECONS_EVENT_INPUT instead of injecting it */
#define TELECONS_HOST_REQUIRE_PAIRED 0x0080u /* iroh: admit only paired clients; the default now, kept for source compatibility */
#define TELECONS_HOST_INSECURE_NO_PAIRING 0x0100u /* iroh: admit any client that reaches the endpoint (tests and labs only) */
#define TELECONS_HOST_FOCUS_WINDOW 0x0200u  /* with `window`: bring that window to the front when a session starts (macOS) */
#define TELECONS_HOST_TILES 0x0400u         /* send lossless tiles of still screen areas (sharp text) to clients that ask, in spare bandwidth */
#define TELECONS_HOST_GAME 0x0800u          /* latency first: with RATE_CONTROL the encoder sends 70% of the rate target, for ~40% less frame delay */

struct telecons_encode_request; /* TELECONS_BACKEND_APP hosts, below */
struct telecons_encoded;

typedef struct telecons_host_config {
    uint32_t struct_size; /* sizeof(telecons_host_config) */
    uint32_t backend;     /* TELECONS_BACKEND_* */
    /* The device key and paired-device lists. NULL: the per-user default
     * directory; "": a fresh key in memory, nothing saved. */
    const char *state_dir;
    const char *name; /* shown to devices that pair; NULL: the computer's name */
    uint32_t flags;   /* TELECONS_HOST_* */
    uint32_t codec;   /* preferred TELECONS_CODEC_*; 0: the backend's best */
    uint32_t fps;     /* 0: 60 */
    uint32_t display; /* display: an index from telecons_host_displays (0: the first listed) */
    uint32_t width;   /* capture size hint; 0: the display's own */
    uint32_t height;
    uint64_t bitrate_bps; /* start bitrate; 0: 10 Mbit/s */
    uint32_t clipboard;   /* TELECONS_CLIPBOARD_* */
    uint32_t max_clients; /* 0: 1; up to 32 at once over iroh (TELECONS_FEATURE_MULTI_USER) */
    uint32_t relay_mode;  /* TELECONS_RELAY_* */
    uint32_t reserved0;
    const char *relay_url;    /* TELECONS_RELAY_CUSTOM */
    const char *relay_ca_pem; /* extra CA (PEM text) for a self-hosted relay; NULL: none */
    const char *bind_addr;    /* "IP:PORT"; NULL: by relay_mode */
    /* Called (on a library thread) when the event queue goes from empty to
     * non-empty; drain it with telecons_host_poll_event. May be NULL. */
    void (*notify)(void *ctx);
    void *notify_ctx;
    /* Share one window instead of a display (TELECONS_FEATURE_WINDOWS): an id from
     * telecons_host_windows, or TELECONS_WINDOW_PICK to let the OS's own picker choose.
     * 0: share `display`. Added after 1.0: a 1.0-sized struct leaves it 0. */
    uint64_t window;
    /* TELECONS_BACKEND_APP (TELECONS_FEATURE_APP_HOST; required there, ignored
     * otherwise): the app captures its own pictures and hands each one in with
     * telecons_host_submit_frame, and the library calls on_encode on its encode thread
     * with the picture it picked, to encode it. Synchronous: return once the frame is
     * encoded (or dropped). release_image(encode_ctx, image) is called (on any thread
     * that calls into the library) when the library lets go of a submitted picture; it
     * may be NULL. encode_codecs:
     * TELECONS_CODECS_* the app can encode (0: H.264 and HEVC). The library injects no
     * input for this backend: client input arrives as TELECONS_EVENT_INPUT with
     * TELECONS_HOST_APP_INPUT and is dropped otherwise. Audio, unless
     * TELECONS_HOST_NO_AUDIO, is what the app hands in with telecons_host_submit_audio.
     * Added after 1.0. */
    int32_t (*on_encode)(void *ctx, const struct telecons_encode_request *request, struct telecons_encoded *out);
    void *encode_ctx;
    void (*release_image)(void *ctx, void *image);
    uint32_t encode_codecs;
    uint32_t reserved1;
} telecons_host_config;

/* TELECONS_BACKEND_APP hosts: one picture to encode, for telecons_host_config.on_encode.
 * Valid during the callback only. */
typedef struct telecons_encode_request {
    uint32_t struct_size;
    uint32_t codec;     /* TELECONS_CODEC_H264 or _HEVC: what to encode in */
    uint32_t width;     /* the stream's size: scale the picture to it when it differs */
    uint32_t height;
    uint32_t fps;       /* the stream's frame rate */
    uint32_t keyframe;  /* 1: make this an IDR, with the parameter sets in band */
    uint64_t bitrate_bps; /* the rate controller's target; follow it from this frame on */
    /* 1 on the first call and whenever the codec, size or frame rate changed since the
     * previous call: start a new encoder session (its first frame is an IDR). */
    uint32_t reconfigure;
    uint32_t reserved;
    void *image;           /* the app's picture, as given to telecons_host_submit_frame */
    uint32_t image_width;  /* its size, as submitted */
    uint32_t image_height;
    int64_t capture_us;    /* when it was submitted, on the library's clock */
} telecons_encode_request;

/* What on_encode fills in. */
typedef struct telecons_encoded {
    /* The access unit: Annex B (parameter sets in band on keyframes). The app owns the
     * bytes; they must stay valid until on_encode is called again or the host is
     * destroyed. */
    const uint8_t *data;
    size_t len;
    uint32_t keyframe; /* 1: an IDR */
    uint32_t reserved;
} telecons_encoded;

/* What telecons_host_config.on_encode returns. */
#define TELECONS_ENCODE_OK 0      /* `out` holds the frame */
#define TELECONS_ENCODE_DROPPED 1 /* no frame this time, and not an error (the library recovers) */
#define TELECONS_ENCODE_FAILED (-1) /* any negative: the encoder failed; the next request asks for an IDR */

/* A picture for a TELECONS_BACKEND_APP host. */
typedef struct telecons_app_image {
    uint32_t struct_size;
    uint32_t width;  /* in pixels, as it should be shown (rotated upright) */
    uint32_t height;
    uint32_t reserved;
    /* The app's handle for the picture (a retained CVPixelBufferRef, say). The library
     * passes it back in on_encode, and to release_image once it is done with it. */
    void *image;
} telecons_app_image;

/* telecons_host_config.window: ask the user in the OS's picker (Linux: the ScreenCast
 * portal's dialog, offering windows instead of monitors). */
#define TELECONS_WINDOW_PICK 0xFFFFFFFFFFFFFFFFull

TELECONS_API telecons_status telecons_host_create(const telecons_host_config *config, telecons_host **out);
/* Ends every session (the clients are told), stops the threads, frees the
 * host and its sessions. */
TELECONS_API void telecons_host_destroy(telecons_host *host);

/* This device's ID: 64 hex digits (the iroh endpoint ID). */
TELECONS_API telecons_status telecons_host_id(telecons_host *host, char *buf, size_t cap, size_t *len);

/* iroh: bind and accept clients in the background. Each admitted client
 * becomes a session (TELECONS_EVENT_SESSION_STARTED). */
TELECONS_API telecons_status telecons_host_listen(telecons_host *host);
/* The address ticket clients connect with (after telecons_host_listen). */
TELECONS_API telecons_status telecons_host_ticket(telecons_host *host, char *buf, size_t cap, size_t *len);

/* Pairing (iroh, state_dir): open a pairing window. */
typedef struct telecons_pair_config {
    uint32_t struct_size;
    uint32_t seconds;  /* window length; 0: 120 */
    uint32_t pairings; /* devices it may pair; 0: 1 */
    uint32_t method;   /* TELECONS_PAIR_QR_AND_PIN (0), _QR_ONLY, _PIN_ONLY */
} telecons_pair_config;
#define TELECONS_PAIR_QR_AND_PIN 0
#define TELECONS_PAIR_QR_ONLY 1
#define TELECONS_PAIR_PIN_ONLY 2

typedef struct telecons_pair_info {
    uint32_t struct_size;
    uint32_t seconds;
    char qr_ticket[512];   /* "TELECONS1:..." with the one-time secret; "" when PIN only */
    char addr_ticket[512]; /* "TELECONS1:..." without a secret, used with the PIN */
    char pin[8];           /* six digits, NUL-terminated; "" when QR only */
} telecons_pair_info;

/* Opens the window and returns the tickets and PIN to show. The window runs
 * in the background next to the session accept loop; outcomes arrive as
 * TELECONS_EVENT_PAIRED and TELECONS_EVENT_PAIR_FAILED, and
 * TELECONS_EVENT_PAIR_CLOSED when it closes. Requires telecons_host_listen. */
TELECONS_API telecons_status telecons_host_pair_begin(telecons_host *host, const telecons_pair_config *config, telecons_pair_info *info);
TELECONS_API telecons_status telecons_host_pair_end(telecons_host *host);

/* What a paired client may do besides watching and listening. New pairings
 * get TELECONS_PERM_ALL. */
#define TELECONS_PERM_INPUT 0x0001u     /* its keyboard, mouse and gamepad input is applied */
#define TELECONS_PERM_CLIPBOARD 0x0002u /* the clipboard syncs with it */
#define TELECONS_PERM_ALL 0x0003u

/* Sets a paired client's permissions (peer_id: its 64 hex digit ID, as in
 * events) and saves them with the allowlist. Applies at once to its session, if
 * it has one. TELECONS_ERR_REFUSED if it is not paired. */
TELECONS_API telecons_status telecons_host_set_permissions(telecons_host *host, const char *peer_id, uint32_t perms);

/* Loopback: serve one client over `loopback`, in virtual time. The session
 * exists at once (`*session`, may be NULL) and starts streaming when the
 * client says hello. */
TELECONS_API telecons_status telecons_host_listen_loopback(telecons_host *host, telecons_loopback *loopback, telecons_session **session);

/* Multi-user (TELECONS_FEATURE_MULTI_USER): hand input control to the client
 * of `session`, or back to the host's own user with NULL. */
TELECONS_API telecons_status telecons_host_give_input(telecons_host *host, telecons_session *session);

/* Displays (TELECONS_FEATURE_DISPLAYS). Frozen layout. */
typedef struct telecons_display_info {
    uint32_t index;       /* the backend's display id: the value telecons_host_config.display takes */
    uint32_t width;
    uint32_t height;
    uint32_t refresh_mhz; /* refresh rate in millihertz; 0 unknown */
    uint32_t primary;     /* 1 for the primary display */
    uint32_t hdr;         /* 1 when in an HDR mode now */
    char name[64];
} telecons_display_info;
/* Fills up to `cap` entries; `*count` is the number of displays. While a session
 * streams: its capture's list; otherwise the backend's, if it can list without
 * streaming (TELECONS_ERR_UNSUPPORTED if not). */
TELECONS_API telecons_status telecons_host_displays(telecons_host *host, telecons_display_info *out, size_t cap, size_t *count);

/* Windows (TELECONS_FEATURE_WINDOWS). Frozen layout. */
typedef struct telecons_window_info {
    uint64_t id;     /* the value telecons_host_config.window takes (macOS: the CGWindowID) */
    uint32_t pid;    /* the owning process */
    int32_t x;       /* frame in the desktop's coordinates (macOS: points, top-left origin) */
    int32_t y;
    uint32_t width;
    uint32_t height;
    uint32_t on_screen; /* 1 when visible now */
    char app[64];       /* the owning application's name, UTF-8 */
    char title[128];    /* the window's title, UTF-8; "" when the OS does not say */
} telecons_window_info;
/* The windows a host can share, front to back: fills up to `cap` entries; `*count` is
 * the number of windows. The system backend on macOS lists the shareable on-screen
 * windows (it needs Screen Recording permission). TELECONS_ERR_UNSUPPORTED elsewhere:
 * Linux picks the window in the portal's dialog (TELECONS_WINDOW_PICK), and Windows and
 * the synthetic backend share displays only. */
TELECONS_API telecons_status telecons_host_windows(telecons_host *host, telecons_window_info *out, size_t cap, size_t *count);

/* TELECONS_BACKEND_APP hosts (TELECONS_FEATURE_APP_HOST). Callable from any thread, at
 * any time after telecons_host_create, streaming or not.
 *
 * submit_frame hands in the newest picture. The library encodes the newest one it has
 * when the encoder is ready, so pictures that arrive faster are released unencoded, and it
 * keeps the last one to repeat while the screen is still and to start the next client
 * with. Once this call returns TELECONS_OK the library owns the picture and ends with
 * release_image(encode_ctx, image); when it fails, the app still owns it. The first picture's
 * size is the stream's; a picture of another size (a rotation) changes it. Before the
 * first picture the stream starts at telecons_host_config.width x height, or 1280x720. */
TELECONS_API telecons_status telecons_host_submit_frame(telecons_host *host, const telecons_app_image *image);
/* submit_audio: 48 kHz stereo float, interleaved, `frames` frames. Ignored (TELECONS_OK)
 * when no client listens or with TELECONS_HOST_NO_AUDIO; about 340 ms is held, and the
 * oldest goes when the app writes faster than the stream takes it. */
TELECONS_API telecons_status telecons_host_submit_audio(telecons_host *host, const float *pcm, size_t frames);

/* ------------------------------------------------------------------------- */
/* Client                                                                    */

#define TELECONS_CLIENT_NO_AUDIO 0x0001u    /* don't play the stream's audio */
#define TELECONS_CLIENT_NO_OS_INPUT 0x0002u /* don't read the backend's input; send with telecons_session_send_input only */
#define TELECONS_CLIENT_FULLSCREEN 0x0004u
#define TELECONS_CLIENT_REQUIRE_PAIRED 0x0008u /* iroh: connect only to paired hosts; the default now, kept for source compatibility */
#define TELECONS_CLIENT_INSECURE_NO_PAIRING 0x0010u /* iroh: connect to any host the ticket names (tests and labs only) */
#define TELECONS_CLIENT_TILES 0x0020u       /* ask for lossless tiles and draw them over the video (backends whose presenter has a tile layer); on_frame pictures never include them */
#define TELECONS_CLIENT_NO_GAMEPAD_CHORD 0x0040u /* holding Start + Back does not switch the gamepad mode; only telecons_session_set_gamepad_mode does */
#define TELECONS_CLIENT_APP_AUDIO 0x0080u   /* TELECONS_BACKEND_APP: ask for the host's audio and hold it for telecons_session_read_audio (TELECONS_FEATURE_APP_AUDIO) */

/* A presented picture, for telecons_client_config.on_frame. Valid during the
 * callback only. */
typedef struct telecons_frame {
    uint32_t struct_size;
    uint32_t frame_id;
    uint32_t width;
    uint32_t height;
    telecons_video_format format;
    const void *pixels; /* CPU copy (BGRA8) when the backend has one, else NULL */
    uint32_t stride;
    uint32_t reserved;
    void *gpu_texture; /* the backend's GPU image (ID3D11Texture2D*, CVPixelBufferRef, ...), or NULL */
    int64_t presented_us; /* client monotonic clock */
} telecons_frame;

/* One reassembled video frame, for telecons_client_config.on_video
 * (TELECONS_BACKEND_APP). Valid during the callback only. */
typedef struct telecons_access_unit {
    uint32_t struct_size;
    uint32_t frame_id;
    uint32_t codec;    /* TELECONS_CODEC_* */
    uint32_t keyframe; /* 1: an IDR, with the parameter sets in band */
    /* The whole frame's bitstream: Annex B for H.264 and HEVC (parameter sets in band
     * on keyframes), a temporal unit of OBUs for AV1. */
    const uint8_t *data;
    size_t len;
    uint32_t width; /* the stream's size */
    uint32_t height;
    telecons_video_format format;
    uint64_t capture_us; /* host clock: when the host captured it */
    int64_t received_us; /* client monotonic clock: when its last packet arrived */
} telecons_access_unit;

/* What telecons_client_config.on_video returns. */
#define TELECONS_VIDEO_SHOWN 0    /* decoded and handed to the screen */
#define TELECONS_VIDEO_SKIPPED 1  /* no picture from this one, and not an error */
#define TELECONS_VIDEO_FAILED (-1) /* any negative: it did not decode; the library recovers (asks the host for a refresh) */

typedef struct telecons_client_config {
    uint32_t struct_size; /* sizeof(telecons_client_config) */
    uint32_t backend;     /* TELECONS_BACKEND_* */
    const char *state_dir; /* as telecons_host_config.state_dir */
    const char *name;      /* shown to the host when pairing */
    uint32_t flags;        /* TELECONS_CLIENT_* */
    uint32_t codecs;       /* TELECONS_CODECS_* to offer; 0: all the decoder has */
    uint32_t max_width;    /* 0: no limit */
    uint32_t max_height;
    uint32_t clipboard;  /* TELECONS_CLIPBOARD_* */
    uint32_t relay_mode; /* TELECONS_RELAY_* */
    const char *relay_url;
    const char *relay_ca_pem;
    const char *bind_addr;
    void (*notify)(void *ctx); /* as telecons_host_config.notify */
    void *notify_ctx;
    /* Called on the present thread after each picture is shown. May be NULL. */
    void (*on_frame)(void *ctx, const telecons_frame *frame);
    void *frame_ctx;
    /* TELECONS_BACKEND_APP (required there, ignored otherwise): called on the library's
     * decode thread with each frame, in order, to decode and show it, and returns
     * TELECONS_VIDEO_*. Synchronous: return once the picture is decoded and queued for the
     * screen, so the library's decode and loss recovery stay exact. The library reads no
     * OS input for this backend: send input with telecons_session_send_input. It plays
     * no audio itself: with TELECONS_CLIENT_APP_AUDIO the app pulls it with
     * telecons_session_read_audio. Added after 1.0: a 1.0-sized struct leaves it NULL. */
    int32_t (*on_video)(void *ctx, const telecons_access_unit *au);
    void *video_ctx;
} telecons_client_config;

TELECONS_API telecons_status telecons_client_create(const telecons_client_config *config, telecons_client **out);
TELECONS_API void telecons_client_destroy(telecons_client *client);
TELECONS_API telecons_status telecons_client_id(telecons_client *client, char *buf, size_t cap, size_t *len);

/* iroh: connect to the host in `ticket` (telecons_host_ticket, or a paired
 * host's saved address) and start a session. Returns once connected (or
 * after `timeout_ms`, 0: 30 s); the session streams after the host's config
 * (TELECONS_EVENT_SESSION_STARTED). One session at a time. */
TELECONS_API telecons_status telecons_client_connect(telecons_client *client, const char *ticket, uint32_t timeout_ms, telecons_session **session);
/* Pair with a host: `ticket` is its QR ticket, or its address ticket and
 * `pin` its PIN (NULL otherwise). Blocks until done; TELECONS_ERR_REFUSED on a
 * wrong PIN or an expired ticket. */
TELECONS_API telecons_status telecons_client_pair(telecons_client *client, const char *ticket, const char *pin);

/* A host this client paired with (telecons_client_paired_hosts). Frozen layout. */
typedef struct telecons_paired_host {
    uint64_t paired_unix_s; /* when it was paired, Unix seconds */
    char id[72];            /* the host's ID, 64 hex digits */
    char name[64];          /* the name the host gave when pairing, UTF-8 */
    char ticket[2048];      /* an address ticket ("TELECONS1:...") for telecons_client_connect,
                             * from the host's saved address; "" when none is saved */
} telecons_paired_host;
/* iroh: the hosts this client paired with, in the order they were first paired. Fills
 * up to `cap` entries; `*count` is the number of hosts. A connect with a ticket for a
 * paired host saves that ticket's address as the host's (a host whose address changed
 * needs its new ticket once). */
TELECONS_API telecons_status telecons_client_paired_hosts(telecons_client *client, telecons_paired_host *out, size_t cap, size_t *count);
/* Removes a paired host (host_id: 64 hex digits, as in telecons_paired_host.id) from the
 * saved list: connecting to it needs pairing again. TELECONS_ERR_REFUSED if it is not
 * paired. The host keeps this client on its own list until removed there. */
TELECONS_API telecons_status telecons_client_forget_host(telecons_client *client, const char *host_id);
/* Loopback: connect to the host listening on `loopback`. */
TELECONS_API telecons_status telecons_client_connect_loopback(telecons_client *client, telecons_loopback *loopback, telecons_session **session);

/* ------------------------------------------------------------------------- */
/* Sessions                                                                  */

#define TELECONS_STATE_CONNECTING 0 /* host: waiting for hello; client: waiting for config */
#define TELECONS_STATE_STREAMING 1
#define TELECONS_STATE_ENDED 2

#define TELECONS_END_NONE 0
#define TELECONS_END_CLOSED 1       /* this side closed it */
#define TELECONS_END_PEER_CLOSED 2  /* the other side said bye */
#define TELECONS_END_TIMEOUT 3      /* nothing heard for too long */
#define TELECONS_END_TRANSPORT 4    /* the connection closed */
#define TELECONS_END_FAILED 5       /* no common codec, backend failure, ... */

/* Why a side said bye (telecons_event.end_detail with TELECONS_EVENT_SESSION_ENDED). */
#define TELECONS_BYE_DONE 0          /* closed, no particular reason */
#define TELECONS_BYE_QUIT 1          /* its user quit */
#define TELECONS_BYE_ERROR 2         /* it failed */
#define TELECONS_BYE_SOURCE_CLOSED 3 /* host: the window it shared closed, so the session ended */

TELECONS_API int32_t telecons_session_state(telecons_session *session); /* TELECONS_STATE_*, or <0 */
/* Close: say bye and end. The handle stays valid until released. */
TELECONS_API telecons_status telecons_session_close(telecons_session *session);
/* TELECONS_CLIENT_APP_AUDIO: copy up to `frames` frames of the stream's audio into
 * `out`, 48 kHz stereo interleaved float (frames * 2 floats), and return how many were
 * audio; the rest of `out` is filled with silence. Call it from the app's audio output
 * callback, `frames` being the device's period: it takes no lock and never blocks, and
 * the library keeps about 10 ms of audio queued beyond one period. Returns 0 (silence)
 * before streaming, for a session without TELECONS_CLIENT_APP_AUDIO, and for a host's
 * session. Stop calling it before telecons_session_release. */
TELECONS_API size_t telecons_session_read_audio(telecons_session *session, float *out, size_t frames);
/* Free an ended session's handle. Sessions still open are closed first.
 * Parents free any sessions left when destroyed. */
TELECONS_API void telecons_session_release(telecons_session *session);

/* Client: send an input event to the host. */
TELECONS_API telecons_status telecons_session_send_input(telecons_session *session, const telecons_input *input);
/* Multi-user client: ask the host's input owner for control. */
TELECONS_API telecons_status telecons_session_request_input(telecons_session *session);

/* Client: what the session does with gamepads (its own and telecons_session_send_input's).
 * PASSTHROUGH (the default): the host gets a gamepad, for games and apps that read one.
 * MOUSE: the host's pad stays connected but idle, and the pad drives the mouse instead:
 * left stick moves the pointer, right stick scrolls (left trigger: both slower), A / B / X
 * click left / right / middle, LB / RB are back / forward, the d-pad sends arrow keys.
 * Hosts need nothing new. Holding Start + Back for half a second also switches it
 * (unless TELECONS_CLIENT_NO_GAMEPAD_CHORD); every change, by either, is a
 * TELECONS_EVENT_GAMEPAD_MODE. Buttons held across a change are ignored until released. */
#define TELECONS_GAMEPAD_PASSTHROUGH 0
#define TELECONS_GAMEPAD_MOUSE 1
TELECONS_API telecons_status telecons_session_set_gamepad_mode(telecons_session *session, uint32_t mode);
/* TELECONS_GAMEPAD_*, or <0 (a telecons_status) */
TELECONS_API int32_t telecons_session_gamepad_mode(telecons_session *session);
/* Client: where this client last put the host's pointer, for an app that draws a cursor
 * (the video from some hosts, macOS among them, has none). In MOUSE mode, once streaming,
 * the gamepad moves the pointer as absolute positions from wherever the app's own absolute
 * moves (touches) left it, so this follows it. x, y: 0..65535 across the stream, as
 * TELECONS_INPUT_MOVE_ABS. gamepad_idle_ms: since a gamepad last moved it, clicked or
 * scrolled (UINT32_MAX: never). Any pointer may be NULL. TELECONS_ERR_STATE before any
 * absolute position was sent. */
TELECONS_API telecons_status telecons_session_pointer(telecons_session *session, int32_t *x, int32_t *y, uint32_t *gamepad_idle_ms);

/* Clipboard (TELECONS_CLIPBOARD_APP): set this side's text (sent to the peer),
 * get the peer's latest text. */
TELECONS_API telecons_status telecons_session_clipboard_set(telecons_session *session, const char *text, size_t len);
TELECONS_API telecons_status telecons_session_clipboard_get(telecons_session *session, char *buf, size_t cap, size_t *len);

/* The stream's coded format and size, once streaming. */
TELECONS_API telecons_status telecons_session_format(telecons_session *session, telecons_video_format *format, uint32_t *width, uint32_t *height);

/* ------------------------------------------------------------------------- */
/* Telemetry                                                                 */

#define TELECONS_STAGE_CAPTURE 0 /* host: capture API latency */
#define TELECONS_STAGE_ENCODE 1  /* host: frame to encoded */
#define TELECONS_STAGE_NETWORK 2 /* encoded to received (cross-clock) */
#define TELECONS_STAGE_DECODE 3  /* client: received to decoded */
#define TELECONS_STAGE_PRESENT 4 /* client: decoded to presented */
#define TELECONS_STAGE_TOTAL 5   /* capture to present: glass to glass (cross-clock) */
#define TELECONS_STAGE_INPUT 6   /* client input to host injection (cross-clock) */
#define TELECONS_STAGE_MAX 8     /* slots in telecons_telemetry.stages */

/* Over the recent window of frames. Frozen layout. */
typedef struct telecons_stage_stats {
    uint32_t count; /* samples; 0 = no data, the rest are 0 */
    uint32_t reserved;
    int64_t min_us;
    int64_t mean_us;
    int64_t p50_us;
    int64_t p95_us;
    int64_t p99_us;
    int64_t max_us;
} telecons_stage_stats;

#define TELECONS_TELEMETRY_RELAYED 0x01u      /* the selected path goes through a relay */
#define TELECONS_TELEMETRY_CLOCK_SYNCED 0x02u /* cross-clock stages are valid */
#define TELECONS_TELEMETRY_STALLED 0x04u      /* the path has stopped acking */

typedef struct telecons_telemetry {
    uint32_t struct_size;
    int32_t state;      /* TELECONS_STATE_* */
    int32_t end_reason; /* TELECONS_END_* */
    uint32_t flags;     /* TELECONS_TELEMETRY_* */
    telecons_video_format format;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    uint32_t stage_count; /* stages filled: 7 in 1.0 */
    uint64_t bitrate_bps; /* encoder bitrate */
    uint64_t pacing_bps;  /* transport pacing rate */
    int64_t rtt_us;
    uint64_t frames;      /* host: sent; client: presented */
    uint64_t frames_lost; /* client */
    uint64_t keyframes;   /* host */
    uint64_t refreshes;   /* host: LTR refreshes */
    uint64_t freezes;     /* client: no new picture for 200 ms */
    int64_t longest_gap_us; /* client */
    uint64_t retransmits; /* host */
    uint64_t parity_shards; /* host: FEC */
    uint64_t input_events;  /* host: applied; client: sent */
    uint64_t path_changes;
    uint64_t reconnects;    /* iroh: new connections under this session (spec: Reconnect) */
    telecons_stage_stats stages[TELECONS_STAGE_MAX]; /* by TELECONS_STAGE_* */
    /* Audio. Added after 1.0: a 1.0-sized struct ends before these. */
    uint32_t audio;          /* 1: this side has an audio stage (host: a capture source; client: a sink) */
    uint32_t audio_reserved;
    uint64_t audio_frames;   /* host: Opus frames sent; client: frames decoded into the sink */
    uint64_t audio_packets;  /* host: datagrams sent; client: datagrams received */
    uint64_t audio_errors;   /* host: capture or encode errors; client: decode or sink errors */
    uint64_t audio_played;   /* client with TELECONS_CLIENT_APP_AUDIO: frames telecons_session_read_audio returned as audio */
    uint64_t audio_underruns; /* client with TELECONS_CLIENT_APP_AUDIO: reads that came up short after audio started */
    uint64_t audio_concealed; /* client: frames the decoder concealed (lost, not recovered by FEC) */
    uint64_t audio_late;     /* client: frames that arrived after their slot played */
    int64_t audio_buffer_us; /* client: audio buffering now: the adaptive jitter target, plus the app ring's cushion */
    /* Added after the audio fields. */
    uint64_t encoder_drops; /* host: captured frames the encoder dropped instead of sending (low-latency rate control that could not fit them) */
} telecons_telemetry;

TELECONS_API telecons_status telecons_session_telemetry(telecons_session *session, telecons_telemetry *out);

/* ------------------------------------------------------------------------- */
/* Events                                                                    */

#define TELECONS_EVENT_SESSION_STARTED 1 /* session: streaming; format, width, height */
#define TELECONS_EVENT_SESSION_ENDED 2   /* session; code: TELECONS_END_* */
#define TELECONS_EVENT_FORMAT_CHANGED 3  /* session; format, width, height */
#define TELECONS_EVENT_INPUT 4           /* host with TELECONS_HOST_APP_INPUT; session, input */
#define TELECONS_EVENT_CLIPBOARD 5       /* session: the peer's text arrived (telecons_session_clipboard_get) */
#define TELECONS_EVENT_PATH_CHANGED 6    /* session; code: 1 relayed, 0 direct */
#define TELECONS_EVENT_PAIRED 7          /* host; peer_id, peer_name */
#define TELECONS_EVENT_PAIR_FAILED 8     /* host; peer_id; code: TELECONS_PAIR_FAIL_* */
#define TELECONS_EVENT_PAIR_CLOSED 9     /* host; code: devices paired in the window */
#define TELECONS_EVENT_INPUT_OWNER 10    /* multi-user; session holding input (host: that member's; client: its own session, NULL when someone else holds it); code: holder's member id, 0 = host's user */
#define TELECONS_EVENT_REFUSED 11        /* host: a client that is not paired was turned away; peer_id */
#define TELECONS_EVENT_GAMEPAD_MODE 12   /* client session; code: TELECONS_GAMEPAD_* now (the chord or telecons_session_set_gamepad_mode) */

#define TELECONS_PAIR_FAIL_BAD_PROOF 1 /* wrong PIN or secret */
#define TELECONS_PAIR_FAIL_EXPIRED 2
#define TELECONS_PAIR_FAIL_OTHER 3

typedef struct telecons_event {
    uint32_t struct_size;
    uint32_t type;            /* TELECONS_EVENT_* */
    telecons_session *session; /* the session it is about, or NULL */
    int64_t time_us;          /* local monotonic clock */
    int32_t code;
    uint32_t width;
    uint32_t height;
    uint32_t reserved;
    telecons_video_format format;
    telecons_input input;
    char peer_id[72]; /* 64 hex digits; also on an iroh host's session events: the client */
    char peer_name[64]; /* the name it paired with (host: also on session events) */
    /* Added after 1.0: a 1.0-sized struct ends before these. */
    int32_t end_detail; /* TELECONS_EVENT_SESSION_ENDED: TELECONS_BYE_*, the peer's bye with
                           TELECONS_END_PEER_CLOSED or this side's with TELECONS_END_CLOSED; 0 otherwise */
    uint32_t end_detail_reserved;
} telecons_event;

/* Take the oldest event: 1 if `*event` was filled, 0 if the queue is empty,
 * <0 on error. `timeout_ms` > 0 waits that long for one (not in loopback
 * mode, where events come only from telecons_loopback_advance). On macOS, a
 * call on the main thread handles AppKit's events while it waits, so a
 * TELECONS_BACKEND_SYSTEM client's window shows and draws without [NSApp run]. */
TELECONS_API int32_t telecons_host_poll_event(telecons_host *host, telecons_event *event, uint32_t timeout_ms);
TELECONS_API int32_t telecons_client_poll_event(telecons_client *client, telecons_event *event, uint32_t timeout_ms);

/* ------------------------------------------------------------------------- */
/* Loopback: an in-process simulated network, in virtual time                */

#define TELECONS_PROFILE_CLEAN 0 /* no delay, no loss */
#define TELECONS_PROFILE_LAN 1   /* 1 ms, small jitter, rare loss */
#define TELECONS_PROFILE_WAN 2   /* 25 ms, jitter, 1% loss */

typedef struct telecons_loopback_config {
    uint32_t struct_size;
    uint32_t profile; /* TELECONS_PROFILE_* */
    uint64_t seed;    /* 0: 1 */
} telecons_loopback_config;

TELECONS_API telecons_status telecons_loopback_create(const telecons_loopback_config *config, telecons_loopback **out);
/* Destroy after the host and client using it. */
TELECONS_API void telecons_loopback_destroy(telecons_loopback *loopback);
/* Run the network, then the host and client attached to it, for `us`
 * microseconds of virtual time, on the calling thread. */
TELECONS_API telecons_status telecons_loopback_advance(telecons_loopback *loopback, int64_t us);
/* Virtual time, us since creation. */
TELECONS_API int64_t telecons_loopback_now(telecons_loopback *loopback);

#ifdef __cplusplus
}
#endif

#endif /* TELECONS_H */
