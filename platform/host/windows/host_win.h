/* Windows host backends: the C ABI that host.zig sees. No <windows.h> here.
 * Every function returns an HRESULT (msw_hr) unless noted. */
#ifndef HOST_WIN_H
#define HOST_WIN_H

#include "msw.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---- Desktop Duplication (capture.c) --------------------------------------- */

typedef struct msw_dup msw_dup;

typedef struct msw_dup_frame {
    /* ID3D11Texture2D* owned by the msw_dup: a copy of the desktop image, valid until
     * the next acquire. BGRA, or with `hdr` R10G10B10A2 holding PQ-coded BT.2020. */
    void *texture;
    uint32_t hdr;
    uint32_t width, height;
    /* QPC time (ns) of the most recent present in this frame; 0 when only the
     * pointer moved. */
    uint64_t present_ns;
    /* Presents folded into this frame since the previous acquire. */
    uint32_t accumulated_frames;
    /* Pointer position on the desktop image and whether it is visible. */
    int32_t pointer_x, pointer_y;
    uint32_t pointer_visible;
    /* A new pointer shape is available (msw_dup_pointer_shape). */
    uint32_t pointer_shape_changed;
    /* Frames with a present: 1 when the rectangles below say what changed since the
     * previous frame (0: unknown, e.g. the first frame of a duplication). Owned by the
     * msw_dup, valid until the next acquire. move_rects: n_moves DXGI_OUTDUPL_MOVE_RECTs
     * (source x, y; destination left, top, right, bottom); dirty_rects: n_dirty RECTs
     * (left, top, right, bottom); in the desktop image's pixels. */
    uint32_t damage_known;
    const int32_t *move_rects;
    uint32_t n_moves;
    const int32_t *dirty_rects;
    uint32_t n_dirty;
} msw_dup_frame;

/* Duplicates output `output_index` of the device's adapter. The device must be a
 * hardware device on the adapter that owns the output (WARP has no outputs:
 * MSW_DXGI_ERROR_NOT_FOUND). */
msw_hr msw_dup_create(msw_d3d *d, uint32_t output_index, msw_dup **out);
/* The output's HDR mode: SMPTE ST 2086 primaries and white in 0.00002, luminances in
 * 0.0001 cd/m2 and the frame-average light level in cd/m2 (IDXGIOutput6::GetDesc1). */
typedef struct msw_hdr_info {
    uint16_t primaries[3][2]; /* R, G, B */
    uint16_t white[2];
    uint32_t max_luminance, min_luminance;
    uint16_t max_fall;
    uint32_t has_metadata;
} msw_hdr_info;
/* With `hdr`, an output in an HDR mode is captured in HDR (frames are R10G10B10A2, PQ
 * BT.2020; see capture.c); otherwise, or when that fails, as msw_dup_create. */
msw_hr msw_dup_create_hdr(msw_d3d *d, uint32_t output_index, int hdr, msw_dup **out);
/* 1 and the output's HDR info when this duplication captures in HDR. */
int msw_dup_hdr(const msw_dup *dup, msw_hdr_info *out);
void msw_dup_destroy(msw_dup *dup);
void msw_dup_size(const msw_dup *dup, uint32_t *w, uint32_t *h);
/* The output's rectangle in virtual-desktop pixels. */
void msw_dup_desktop_rect(const msw_dup *dup, int32_t *left, int32_t *top, int32_t *width, int32_t *height);
/* One output of an adapter, for the host's display list. */
typedef struct msw_display_info {
    /* The output's index on its adapter: msw_dup_create's output_index. */
    uint32_t index;
    /* The current mode in pixels and its refresh rate in millihertz (0 = unknown). */
    uint32_t width, height;
    uint32_t refresh_mhz;
    /* Top-left corner on the virtual desktop. */
    int32_t x, y;
    uint32_t primary;
    /* The monitor's name (EDID), UTF-8; "Built-in Display" for a laptop panel, the GDI
     * device name ("DISPLAY2") when Windows has none. */
    char name[64];
} msw_display_info;

/* The outputs of the device's adapter that are attached to the desktop, in output index
 * order; with `d` NULL, those of adapter `adapter_index` (no device is created). Fills up
 * to `cap` entries; *count is how many there are. A WARP device has none. */
msw_hr msw_displays(msw_d3d *d, uint32_t adapter_index, msw_display_info *out, uint32_t cap, uint32_t *count);
/* Waits up to timeout_ms for a desktop update. MSW_DXGI_ERROR_WAIT_TIMEOUT when nothing
 * changed. On S_OK `out` is filled; out->present_ns == 0 means only the pointer changed
 * and out->texture holds the previous image. MSW_DXGI_ERROR_ACCESS_LOST (mode change,
 * secure desktop) means destroy and create again. */
msw_hr msw_dup_acquire(msw_dup *dup, uint32_t timeout_ms, msw_dup_frame *out);
/* The last copied image (null before the first frame). */
void *msw_dup_last_texture(const msw_dup *dup);
/* Copies the w x h rectangle at x, y of the last copied image as B, G, R, A rows
 * `out_stride` bytes apart, through a staging texture of at least that size (kept for the
 * next call). Capture thread (it uses the device's immediate context). */
msw_hr msw_dup_read_rect(msw_dup *dup, uint32_t x, uint32_t y, uint32_t w, uint32_t h, void *out, uint32_t out_stride);
/* Copies the current pointer shape (DXGI_OUTDUPL_POINTER_SHAPE_INFO type, size, pitch,
 * hotspot) into buf; *needed gets the size required. */
msw_hr msw_dup_pointer_shape(msw_dup *dup, void *buf, uint32_t len, uint32_t *needed, uint32_t *type,
                             uint32_t *width, uint32_t *height, uint32_t *pitch, int32_t *hot_x, int32_t *hot_y);

/* ---- Video encoders (enc_mf.c, enc_nvenc.c) -------------------------------- */

typedef enum msw_enc_kind {
    /* NVENC through nvEncodeAPI64.dll, loaded at run time; takes the BGRA texture. */
    MSW_ENC_NVENC = 1,
    /* Media Foundation's software H.264 encoder (sync MFT); converts to NV12 on the CPU.
     * The CI path, and the last fallback on any machine. */
    MSW_ENC_MF_SOFTWARE = 2,
} msw_enc_kind;

enum { MSW_CODEC_H264 = 1, MSW_CODEC_HEVC = 2, MSW_CODEC_AV1 = 3 };
/* Coded formats, as platform/format.zig's Formats bits. */
enum { MSW_FMT_420_8 = 0x01, MSW_FMT_420_10 = 0x02, MSW_FMT_444_8 = 0x04, MSW_FMT_444_10 = 0x08, MSW_FMT_HDR10 = 0x10 };
enum { MSW_FORCE_NONE = 0, MSW_FORCE_LTR_REFRESH = 1, MSW_FORCE_IDR = 2 };

typedef struct msw_enc_caps {
    uint32_t h264, hevc;
    uint32_t ltr;
    uint32_t max_slices;
    uint32_t gpu_input, cpu_input;
    /* Regional refine: the QP map block edge for the configured codec; 0 = no QP maps. */
    uint32_t qp_map_block;
    uint32_t refine; /* takes msw_enc_params.refine_qp (idle refinement) */
    uint32_t av1;
    /* MSW_FMT_* per codec, indexed by MSW_CODEC_*; 0 for a supported codec means 8-bit
     * 4:2:0 only (msw_enc_caps_get fills that in). */
    uint32_t formats[4];
    /* Long-term references per codec (NVENC 12.0 has none for AV1). */
    uint32_t ltr_codec[4];
} msw_enc_caps;

/* SMPTE ST 2086 + CTA-861.3, in the units of HEVC's SEI (platform/format.zig HdrMetadata). */
typedef struct msw_hdr_metadata {
    uint16_t primaries[3][2]; /* R, G, B (x, y), 0.00002 */
    uint16_t white[2];
    uint32_t max_luminance, min_luminance; /* 0.0001 cd/m2 */
    uint16_t max_cll, max_fall;           /* cd/m2 */
} msw_hdr_metadata;

typedef struct msw_enc_config {
    uint32_t codec;
    uint32_t width, height, fps;
    uint64_t bitrate_bps;
    uint32_t slices;
    uint32_t ltr;
    /* Coded format (api.VideoFormat): 4:4:4, 10-bit, HDR10 (BT.2020 + PQ), its metadata. */
    uint32_t yuv444;
    uint32_t bit_depth; /* 0 or 8: 8-bit */
    uint32_t hdr10;
    uint32_t has_hdr_metadata;
    msw_hdr_metadata hdr;
} msw_enc_config;

typedef struct msw_enc_params {
    uint32_t force;
    uint64_t bitrate_bps; /* 0 = unchanged */
    const uint64_t *acked_ltr_tokens;
    uint32_t acked_ltr_count;
    /* Regional refine: QP offsets per caps.qp_map_block block, cols x rows; NULL = none. */
    const int8_t *qp_map;
    uint32_t qp_map_cols, qp_map_rows;
    /* Idle refinement: cap this P-frame's QP (H.264/HEVC scale); 0 = normal. */
    uint32_t refine_qp;
    /* Mark this frame a long-term reference (when the encoder has them). */
    uint32_t force_ltr;
} msw_enc_params;

typedef struct msw_enc_output {
    /* Annex B access unit, owned by the encoder, valid until the next encode. */
    const uint8_t *data;
    size_t len;
    uint32_t keyframe;
    uint32_t dropped;
    uint32_t has_ltr_token;
    uint64_t ltr_token;
    uint32_t ltr_refresh;
} msw_enc_output;

typedef struct msw_enc msw_enc;

/* MSW_E_NOTFOUND when the backend is not on this machine (no NVIDIA driver, no Media
 * Foundation, no software H.264 MFT). */
msw_hr msw_enc_create(msw_d3d *d, msw_enc_kind kind, msw_enc **out);
void msw_enc_caps_get(const msw_enc *e, msw_enc_caps *out);
msw_hr msw_enc_configure(msw_enc *e, const msw_enc_config *cfg);
/* Encodes subresource `index` of a BGRA texture (ID3D11Texture2D* on the encoder's
 * device). Blocks until the access unit is out. */
msw_hr msw_enc_encode(msw_enc *e, void *texture, uint32_t index, uint64_t time_us, const msw_enc_params *p,
                      msw_enc_output *out);
void msw_enc_destroy(msw_enc *e);

/* ---- WASAPI loopback (audio.c) ---------------------------------------------- */

typedef struct msw_loopback msw_loopback;

/* Opens the default render endpoint in loopback mode, 48 kHz float, `channels` channels
 * (the audio engine converts with AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM). MSW_E_NOTFOUND
 * when there is no render device. */
msw_hr msw_loopback_create(uint32_t channels, msw_loopback **out);
msw_hr msw_loopback_start(msw_loopback *l);
/* Fills up to max_frames interleaved frames, waiting up to timeout_ms for the first.
 * *frames = 0 on timeout. *time_ns is the QPC time of the first frame. Silence the
 * engine flags is written as zeros. */
msw_hr msw_loopback_read(msw_loopback *l, float *out, uint32_t max_frames, uint32_t timeout_ms, uint32_t *frames,
                         uint64_t *time_ns);
void msw_loopback_stop(msw_loopback *l);
void msw_loopback_destroy(msw_loopback *l);

/* ---- SendInput (input.c) ---------------------------------------------------- */

/* USB HID usage (keyboard page) to a PC/AT set-1 scan code, with bit 8 set for E0
 * extended keys. 0 when unmapped. */
uint32_t msw_hid_to_scancode(uint16_t usage);
/* Each returns HRESULT_FROM_WIN32(GetLastError()) when SendInput injected nothing
 * (UIPI, secure desktop). */
msw_hr msw_input_key(uint16_t hid_usage, uint32_t down);
/* button: 1 left, 2 right, 3 middle, 4 back (X1), 5 forward (X2). */
msw_hr msw_input_button(uint32_t button, uint32_t down);
/* 120 per notch; positive dy scrolls up, positive dx right. */
msw_hr msw_input_scroll(int32_t dx, int32_t dy);
msw_hr msw_input_move_rel(int32_t dx, int32_t dy);
/* x, y in 0..65535 across the display rectangle (virtual-desktop pixels: left, top,
 * width, height), e.g. msw_dup_desktop_rect of the captured output. */
msw_hr msw_input_move_abs(uint16_t x, uint16_t y, int32_t left, int32_t top, int32_t width, int32_t height);
/* The primary display's rectangle in virtual-desktop pixels. */
void msw_input_primary_rect(int32_t *left, int32_t *top, int32_t *width, int32_t *height);

/* ---- Virtual gamepads through ViGEmBus (vigem.c) ----------------------------- */

typedef struct msw_vigem msw_vigem;

/* No ViGEmBus device: the driver is not installed. HRESULT_FROM_WIN32(ERROR_DEV_NOT_EXIST). */
#define MSW_E_VIGEM_NOT_INSTALLED ((msw_hr)0x80070037u)
/* The bus refused this client's protocol version. HRESULT_FROM_WIN32(ERROR_REVISION_MISMATCH). */
#define MSW_E_VIGEM_VERSION ((msw_hr)0x8007051Au)
/* The bus did not answer a request in time. HRESULT_FROM_WIN32(ERROR_TIMEOUT). */
#define MSW_E_VIGEM_TIMEOUT ((msw_hr)0x800705B4u)

/* Virtual pad types: ViGEm's VIGEM_TARGET_TYPE values. */
#define MSW_PAD_XBOX360 0
#define MSW_PAD_DS4 2

/* One XInput report: XINPUT_GAMEPAD's fields. */
typedef struct msw_xusb_report {
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly, rx, ry;
} msw_xusb_report;

/* The bus, called directly. Each call waits for the driver, with a deadline
 * (MSW_E_VIGEM_TIMEOUT), so call them off the capture/encode/send path: msw_pads does. */

/* Opens the ViGEmBus device. MSW_E_VIGEM_NOT_INSTALLED when there is none. */
msw_hr msw_vigem_open(msw_vigem **out);
/* Unplugs every pad plugged through this handle. */
void msw_vigem_close(msw_vigem *v);
/* Plugs in a wired pad of `type` (MSW_PAD_*) and waits until it takes reports. *serial names it. */
msw_hr msw_vigem_plug(msw_vigem *v, int type, uint32_t *serial);
msw_hr msw_vigem_unplug(msw_vigem *v, uint32_t serial);
/* Sends an XInput report to a pad of `type`, converted for a DS4. */
msw_hr msw_vigem_update(msw_vigem *v, int type, uint32_t serial, const msw_xusb_report *r);

/* The pad worker: a thread that owns the bus. The host only posts the wanted state of
 * each slot (never waiting on the driver) and reads back events to log.
 *
 * The bus is opened on the first connect; while it is missing a connect at least 10 s
 * later tries again. Each slot plugs in on its first report: an Xbox 360 pad, or a DS4
 * when the Xbox 360 pad fails (Windows Server has no xusb22 driver); whichever works is
 * used for every later pad. When neither plugs in, or the bus misses a deadline, pads are
 * off for the rest of the session (MSW_PADS_EV_DISABLED). */
typedef struct msw_pads msw_pads;

#define MSW_PADS_EV_OPENED 1       /* the bus opened */
#define MSW_PADS_EV_OPEN_FAILED 2  /* hr: why (MSW_E_VIGEM_NOT_INSTALLED: no driver); once per failure streak */
#define MSW_PADS_EV_CONNECTED 3    /* slot plugged in as `type` */
#define MSW_PADS_EV_DISCONNECTED 4 /* slot unplugged */
#define MSW_PADS_EV_REFUSED 5      /* slot's report refused (hr); it plugs in again on the next report */
#define MSW_PADS_EV_FALLBACK 6     /* the Xbox 360 pad failed (hr); trying a DS4 */
#define MSW_PADS_EV_DISABLED 7     /* `type` (-1: the bus itself) failed (hr); pads are off for the session */

typedef struct msw_pads_event {
    int kind;
    uint32_t slot;
    int type;
    msw_hr hr;
} msw_pads_event;

msw_hr msw_pads_create(msw_pads **out);
/* Stops the worker, which unplugs every pad. Waits for it at most a few seconds. */
void msw_pads_destroy(msw_pads *p);
/* The wanted state of `slot`: a report, or NULL when the client pad disconnected. Takes
 * a lock the worker holds only to copy, never across a driver call. */
void msw_pads_set(msw_pads *p, uint32_t slot, const msw_xusb_report *r);
/* Pops the oldest event into *ev: 1, or 0 when there is none. */
int msw_pads_poll_event(msw_pads *p, msw_pads_event *ev);
/* The type plugged in for `slot` now, or -1. */
int msw_pads_type(msw_pads *p, uint32_t slot);

#ifdef __cplusplus
}
#endif

#endif
