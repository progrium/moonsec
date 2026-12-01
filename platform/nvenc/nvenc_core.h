/* The OS-independent half of the NVENC encoders: session setup, the low-latency
 * configuration, long-term-reference bookkeeping, resource registration and the encode
 * call. The Windows host (platform/host/windows/enc_nvenc.c: nvEncodeAPI64.dll, D3D11
 * textures) and the Linux host (platform/host/linux/enc_nvenc.c: libnvidia-encode.so.1,
 * CUDA device memory) each add loading the library, the device, input resources and
 * error mapping.
 *
 * Settings: P1 preset with the ultra-low-latency tuning, CBR with a one-frame VBV, infinite
 * GOP, no B-frames, no lookahead, `slices` slices, parameter sets on every IDR, long-term
 * references in "per picture" mode (two slots, a mark every NVC_LTR_INTERVAL frames, on
 * IDRs and on refreshes, into the slot that doesn't hold the newest acked one), bitrate
 * changes through nvEncReconfigureEncoder without an IDR. Synchronous mode.
 *
 * Regional refine: the rate control runs with qpMapMode = NV_ENC_QP_MAP_DELTA, so a frame
 * may carry a QP delta map (one signed byte per macroblock for H.264, per 32x32 CTB for
 * HEVC) that is added to the QP rate control picks. A frame without one codes as usual.
 *
 * Idle refinement: a frame with refine_qp set is encoded under a reconfigure with
 * maxQP = refine_qp and a VBV of NVC_REFINE_VBV_FRAMES frame budgets (no IDR, no reset);
 * the next normal frame reconfigures back. force_ltr marks the frame long-term.
 *
 * Formats (platform/format.zig), by what the GPU reports through nvEncGetEncodeCaps:
 * H.264 High 4:4:4 (chromaFormatIDC 3); HEVC Main10, Main 4:4:4 and 4:4:4 10 (FREXT);
 * AV1 Main 8/10-bit (RTX 40 and later; SDK 12.0 has no AV1 4:4:4 and no AV1 long-term
 * references, so AV1 recovers with IDRs, and no QP maps here). 10-bit HEVC and HDR10 take
 * 10-bit input (ABGR10); AV1 converts 8-bit input to a 10-bit encode itself. HDR10 writes
 * BT.2020/PQ in the VUI or sequence header, and the mastering display and content light
 * level as SEI (HEVC) or metadata OBUs (AV1) on every IDR. */
#ifndef NVENC_CORE_H
#define NVENC_CORE_H

#include <stddef.h>
#include <stdint.h>

#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wunused-const-variable"
#endif
#include "nvEncodeAPI.h"
#if defined(__clang__)
#pragma clang diagnostic pop
#endif

#define NVC_LTR_SLOTS 2
#define NVC_LTR_INTERVAL 15
#define NVC_MAX_REGS 8
#define NVC_REFINE_VBV_FRAMES 4

enum { NVC_CODEC_H264 = 1, NVC_CODEC_HEVC = 2, NVC_CODEC_AV1 = 3 };
/* Coded formats, as platform/format.zig's Formats bits. */
enum { NVC_FMT_420_8 = 0x01, NVC_FMT_420_10 = 0x02, NVC_FMT_444_8 = 0x04, NVC_FMT_444_10 = 0x08, NVC_FMT_HDR10 = 0x10 };
enum { NVC_FORCE_NONE = 0, NVC_FORCE_LTR_REFRESH = 1, NVC_FORCE_IDR = 2 };

typedef NVENCSTATUS(NVENCAPI *nvc_pfn_create_instance)(NV_ENCODE_API_FUNCTION_LIST *);
typedef NVENCSTATUS(NVENCAPI *nvc_pfn_max_version)(uint32_t *);

/* SMPTE ST 2086 + CTA-861.3, in the units of HEVC's SEI (platform/format.zig HdrMetadata). */
typedef struct nvc_hdr_metadata {
    uint16_t primaries[3][2]; /* R, G, B (x, y), 0.00002 */
    uint16_t white[2];
    uint32_t max_luminance, min_luminance; /* 0.0001 cd/m2 */
    uint16_t max_cll, max_fall;           /* cd/m2 */
} nvc_hdr_metadata;

typedef struct nvc_config {
    uint32_t codec;
    uint32_t width, height, fps;
    uint64_t bitrate_bps;
    uint32_t slices;
    uint32_t ltr;
    /* Coded format (api.VideoFormat): 4:4:4, 10-bit, HDR10 (BT.2020 + PQ), its metadata.
     * Zero: 8-bit 4:2:0 BT.709. */
    uint32_t yuv444;
    uint32_t bit_depth; /* 0 or 8: 8-bit */
    uint32_t hdr10;
    uint32_t has_hdr_metadata;
    nvc_hdr_metadata hdr;
} nvc_config;

typedef struct nvc_params {
    uint32_t force;
    uint64_t bitrate_bps; /* 0 = unchanged */
    const uint64_t *acked_ltr_tokens;
    uint32_t acked_ltr_count;
    /* Regional refine: QP deltas over nvc_qp_map_block()-pixel blocks, cols x rows in
     * raster order; NULL = none. Ignored when the size doesn't match the picture's. */
    const int8_t *qp_map;
    uint32_t qp_map_cols, qp_map_rows;
    /* Idle refinement: cap the QP of this P-frame (H.264/HEVC scale); 0 = normal. */
    uint32_t refine_qp;
    /* Mark this frame a long-term reference (when long-term references are on). */
    uint32_t force_ltr;
} nvc_params;

typedef struct nvc_output {
    uint32_t keyframe;
    uint32_t dropped;
    uint32_t has_ltr_token;
    uint64_t ltr_token;
    uint32_t ltr_refresh;
} nvc_output;

/* Appends encoded bytes; returns 0, or nonzero when out of memory. */
typedef int (*nvc_append_fn)(void *ctx, const void *data, size_t len);

typedef struct nvc_ltr {
    uint64_t token; /* 0 = empty */
    int acked;
} nvc_ltr;

typedef struct nvc_reg {
    void *resource;
    uint32_t index;
    NV_ENC_REGISTERED_PTR reg;
    uint64_t last_use;
} nvc_reg;

typedef struct nvc {
    NV_ENCODE_API_FUNCTION_LIST fn;
    void *enc;
    void *device;
    NV_ENC_DEVICE_TYPE device_type;
    int h264, hevc, av1, ltr_supported;
    /* NVC_FMT_* and long-term references per codec, indexed by NVC_CODEC_*. */
    uint32_t formats[4], ltr_codec[4];
    /* HDR10 metadata as SEI payloads (HEVC) or metadata OBU payloads (AV1), sent on IDRs. */
    uint8_t mdcv[24], cll[4];
    uint32_t mdcv_len, cll_len;
    int initialized;
    nvc_config cfg;
    NV_ENC_INITIALIZE_PARAMS init;
    NV_ENC_CONFIG config;
    NV_ENC_OUTPUT_PTR bitstream;
    nvc_reg regs[NVC_MAX_REGS];
    uint64_t frame;
    nvc_ltr ltr[NVC_LTR_SLOTS];
    uint64_t since_mark;
    /* The QP cap the encoder is reconfigured with (0: none, normal rate control). */
    uint32_t refine_qp;
} nvc;

/* Fills the function list (checking the driver's API version against the header's: too
 * old is NV_ENC_ERR_INVALID_VERSION), opens a session on `device` and probes codecs,
 * formats (nvc.formats) and long-term references (nvc.ltr_codec). With no H.264 or HEVC: NV_ENC_ERR_UNSUPPORTED_DEVICE. */
NVENCSTATUS nvc_open(nvc *n, nvc_pfn_max_version maxver, nvc_pfn_create_instance create, void *device,
                     NV_ENC_DEVICE_TYPE type);
/* A new encoder for every configure (sizes and codecs may change). A format the GPU
 * doesn't report (nvc.formats) is NV_ENC_ERR_UNSUPPORTED_PARAM. */
NVENCSTATUS nvc_configure(nvc *n, const nvc_config *cfg);
/* The registration of (resource, index), registering it on first use (least recently
 * used of NVC_MAX_REGS goes). `pitch` 0 lets NVENC take it from the resource. */
NVENCSTATUS nvc_register(nvc *n, NV_ENC_INPUT_RESOURCE_TYPE type, void *resource, uint32_t index, uint32_t pitch,
                         NV_ENC_BUFFER_FORMAT format, NV_ENC_REGISTERED_PTR *out);
/* The input buffer format for `cfg`: ABGR10 (DXGI R10G10B10A2) for HDR10 and 10-bit HEVC,
 * else ARGB (BGRA bytes). */
NV_ENC_BUFFER_FORMAT nvc_input_format(const nvc_config *cfg);
/* The NVC_FMT_* bits `cfg` needs. */
uint32_t nvc_format_bits(const nvc_config *cfg);
/* Drops every registration of `resource` (before the caller frees it). */
void nvc_forget(nvc *n, void *resource);
/* Maps, encodes and unmaps one registered input; the access unit goes to `append`.
 * NV_ENC_ERR_NEED_MORE_INPUT is reported as out->dropped. */
NVENCSTATUS nvc_encode(nvc *n, NV_ENC_REGISTERED_PTR reg, uint64_t time_us, const nvc_params *p, nvc_append_fn append,
                       void *ctx, nvc_output *out);
void nvc_close(nvc *n);
/* The QP map block edge for `codec`: 16 (H.264 macroblocks), 32 (HEVC CTBs) or 0 (AV1:
 * no maps). */
uint32_t nvc_qp_map_block(uint32_t codec);

#endif
