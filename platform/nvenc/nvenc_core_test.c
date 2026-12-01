/* `zig build test-nvenc-core`: the shared NVENC core against a fake NVENC function list,
 * so its long-term-reference choices and rate changes are checked without NVIDIA
 * hardware (none is planned). Exits 0 on success. */
#include <stdio.h>
#include <string.h>

#include "nvenc_core.h"

static NV_ENC_PIC_PARAMS last_pic;
static int encodes, reconfigs, reconfig_idr, registered, unregistered;
static NV_ENC_CONFIG last_reconfig, last_init;
static GUID last_codec;
static uint8_t payload[4] = {0, 0, 1, 0x65};

static NVENCSTATUS NVENCAPI f_open(NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS *p, void **enc) {
    (void)p;
    *enc = (void *)1;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_guid_count(void *e, uint32_t *n) {
    (void)e;
    *n = 3;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_guids(void *e, GUID *g, uint32_t size, uint32_t *n) {
    (void)e;
    (void)size;
    g[0] = NV_ENC_CODEC_H264_GUID;
    g[1] = NV_ENC_CODEC_HEVC_GUID;
    g[2] = NV_ENC_CODEC_AV1_GUID;
    *n = 3;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_caps(void *e, GUID g, NV_ENC_CAPS_PARAM *p, int *v) {
    (void)e;
    (void)g;
    *v = p->capsToQuery == NV_ENC_CAPS_NUM_MAX_LTR_FRAMES ? 2 : 1;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_preset(void *e, GUID c, GUID p, NV_ENC_TUNING_INFO t, NV_ENC_PRESET_CONFIG *cfg) {
    (void)e;
    (void)c;
    (void)p;
    (void)t;
    (void)cfg;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_init(void *e, NV_ENC_INITIALIZE_PARAMS *p) {
    (void)e;
    last_init = *p->encodeConfig;
    last_codec = p->encodeGUID;
    const int av1 = memcmp(&p->encodeGUID, &NV_ENC_CODEC_AV1_GUID, sizeof(GUID)) == 0;
    if (p->encodeConfig->rcParams.qpMapMode != (av1 ? NV_ENC_QP_MAP_DISABLED : NV_ENC_QP_MAP_DELTA)) return NV_ENC_ERR_INVALID_PARAM;
    return p->encodeConfig->frameIntervalP == 1 && p->encodeConfig->rcParams.rateControlMode == NV_ENC_PARAMS_RC_CBR
               ? NV_ENC_SUCCESS
               : NV_ENC_ERR_INVALID_PARAM;
}
static NVENCSTATUS NVENCAPI f_create_bs(void *e, NV_ENC_CREATE_BITSTREAM_BUFFER *b) {
    (void)e;
    b->bitstreamBuffer = (void *)2;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_destroy_bs(void *e, NV_ENC_OUTPUT_PTR b) {
    (void)e;
    (void)b;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_register(void *e, NV_ENC_REGISTER_RESOURCE *r) {
    (void)e;
    registered++;
    r->registeredResource = (void *)3;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_unregister(void *e, NV_ENC_REGISTERED_PTR r) {
    (void)e;
    (void)r;
    unregistered++;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_map(void *e, NV_ENC_MAP_INPUT_RESOURCE *m) {
    (void)e;
    m->mappedResource = (void *)4;
    m->mappedBufferFmt = NV_ENC_BUFFER_FORMAT_ARGB;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_unmap(void *e, NV_ENC_INPUT_PTR m) {
    (void)e;
    (void)m;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_encode(void *e, NV_ENC_PIC_PARAMS *p) {
    (void)e;
    last_pic = *p;
    encodes++;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_lock(void *e, NV_ENC_LOCK_BITSTREAM *l) {
    (void)e;
    l->bitstreamBufferPtr = payload;
    l->bitstreamSizeInBytes = sizeof payload;
    l->pictureType = (last_pic.encodePicFlags & NV_ENC_PIC_FLAG_FORCEIDR) ? NV_ENC_PIC_TYPE_IDR : NV_ENC_PIC_TYPE_P;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_unlock(void *e, NV_ENC_OUTPUT_PTR b) {
    (void)e;
    (void)b;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_reconfig(void *e, NV_ENC_RECONFIGURE_PARAMS *r) {
    (void)e;
    reconfigs++;
    reconfig_idr += r->forceIDR + r->resetEncoder;
    last_reconfig = *r->reInitEncodeParams.encodeConfig;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI f_destroy(void *e) {
    (void)e;
    return NV_ENC_SUCCESS;
}

static NVENCSTATUS NVENCAPI fake_max_version(uint32_t *v) {
    *v = (NVENCAPI_MAJOR_VERSION << 4) | NVENCAPI_MINOR_VERSION;
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI old_max_version(uint32_t *v) {
    *v = (11 << 4);
    return NV_ENC_SUCCESS;
}
static NVENCSTATUS NVENCAPI fake_create(NV_ENCODE_API_FUNCTION_LIST *f) {
    f->nvEncOpenEncodeSessionEx = f_open;
    f->nvEncGetEncodeGUIDCount = f_guid_count;
    f->nvEncGetEncodeGUIDs = f_guids;
    f->nvEncGetEncodeCaps = f_caps;
    f->nvEncGetEncodePresetConfigEx = f_preset;
    f->nvEncInitializeEncoder = f_init;
    f->nvEncCreateBitstreamBuffer = f_create_bs;
    f->nvEncDestroyBitstreamBuffer = f_destroy_bs;
    f->nvEncRegisterResource = f_register;
    f->nvEncUnregisterResource = f_unregister;
    f->nvEncMapInputResource = f_map;
    f->nvEncUnmapInputResource = f_unmap;
    f->nvEncEncodePicture = f_encode;
    f->nvEncLockBitstream = f_lock;
    f->nvEncUnlockBitstream = f_unlock;
    f->nvEncReconfigureEncoder = f_reconfig;
    f->nvEncDestroyEncoder = f_destroy;
    return NV_ENC_SUCCESS;
}

static int failures;
#define CHECK(cond)                                                                                                    \
    do {                                                                                                               \
        if (!(cond)) {                                                                                                 \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond);                                  \
            failures++;                                                                                                \
        }                                                                                                              \
    } while (0)

static int sink(void *ctx, const void *d, size_t n) {
    (void)d;
    *(size_t *)ctx += n;
    return 0;
}

static nvc_output frame_with(nvc *n, uint32_t force, const uint64_t *acked, uint32_t nacked, uint64_t bitrate,
                             uint32_t refine_qp, uint32_t force_ltr) {
    NV_ENC_REGISTERED_PTR reg;
    CHECK(nvc_register(n, NV_ENC_INPUT_RESOURCE_TYPE_CUDADEVICEPTR, (void *)0x1000, 0, 1024, NV_ENC_BUFFER_FORMAT_ARGB, &reg) == NV_ENC_SUCCESS);
    nvc_params p = {.force = force, .bitrate_bps = bitrate, .acked_ltr_tokens = acked, .acked_ltr_count = nacked,
                    .refine_qp = refine_qp, .force_ltr = force_ltr};
    nvc_output o;
    size_t bytes = 0;
    CHECK(nvc_encode(n, reg, 0, &p, sink, &bytes, &o) == NV_ENC_SUCCESS);
    CHECK(bytes == sizeof payload);
    return o;
}

static nvc_output frame(nvc *n, uint32_t force, const uint64_t *acked, uint32_t nacked, uint64_t bitrate) {
    return frame_with(n, force, acked, nacked, bitrate, 0, 0);
}

int main(void) {
    nvc n;
    CHECK(nvc_open(&n, old_max_version, fake_create, NULL, NV_ENC_DEVICE_TYPE_CUDA) == NV_ENC_ERR_INVALID_VERSION);
    CHECK(nvc_open(&n, fake_max_version, fake_create, NULL, NV_ENC_DEVICE_TYPE_CUDA) == NV_ENC_SUCCESS);
    CHECK(n.h264 && n.hevc && n.ltr_supported);
    const nvc_config cfg = {.codec = NVC_CODEC_H264, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .slices = 2, .ltr = 1};
    CHECK(nvc_configure(&n, &cfg) == NV_ENC_SUCCESS);

    /* Frame 0: IDR, marked into slot 0 (token 1). */
    nvc_output o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    CHECK(o.keyframe && o.has_ltr_token && o.ltr_token == 1);
    CHECK(last_pic.codecPicParams.h264PicParams.ltrMarkFrame && last_pic.codecPicParams.h264PicParams.ltrMarkFrameIdx == 0);
    /* Frames 1-14 unmarked; frame 15 marked into slot 1 (token 16). */
    for (int i = 1; i < 15; i++) {
        o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
        CHECK(!o.keyframe && !o.has_ltr_token);
    }
    const uint64_t ack1 = 1;
    o = frame(&n, NVC_FORCE_NONE, &ack1, 1, 0);
    CHECK(o.has_ltr_token && o.ltr_token == 16 && last_pic.codecPicParams.h264PicParams.ltrMarkFrameIdx == 1);
    /* A bitrate change reconfigures without an IDR. */
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 500000);
    CHECK(reconfigs == 1 && reconfig_idr == 0 && !o.keyframe);
    /* Idle refinement: two capped steps reconfigure without an IDR or reset; the last is
     * marked long-term on request (frame 17, 12 frames before the next interval mark);
     * the next normal frame goes back to plain CBR. */
    const int before = reconfigs;
    o = frame_with(&n, NVC_FORCE_NONE, NULL, 0, 0, 24, 0);
    CHECK(reconfigs == before + 1 && reconfig_idr == 0 && !o.keyframe && !o.has_ltr_token);
    CHECK(last_reconfig.rcParams.enableMaxQP && last_reconfig.rcParams.maxQP.qpInterP == 24);
    CHECK(last_reconfig.rcParams.vbvBufferSize == 500000 / 60 * NVC_REFINE_VBV_FRAMES);
    o = frame_with(&n, NVC_FORCE_NONE, NULL, 0, 0, 8, 1);
    CHECK(reconfigs == before + 2 && !o.keyframe && o.has_ltr_token && o.ltr_token == 19);
    CHECK(last_reconfig.rcParams.maxQP.qpInterP == 8);
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    CHECK(reconfigs == before + 3 && !last_reconfig.rcParams.enableMaxQP && !o.has_ltr_token);
    CHECK(last_reconfig.rcParams.vbvBufferSize == 500000 / 60);
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    CHECK(reconfigs == before + 3); /* nothing changed: no reconfigure */
    CHECK(reconfig_idr == 0);
    /* Refresh with only token 1 acked: predicts from slot 0, marks slot 1 (not the acked one). */
    o = frame(&n, NVC_FORCE_LTR_REFRESH, NULL, 0, 0);
    CHECK(!o.keyframe && o.ltr_refresh);
    CHECK(last_pic.codecPicParams.h264PicParams.ltrUseFrames && last_pic.codecPicParams.h264PicParams.ltrUseFrameBitmap == 1);
    CHECK(last_pic.codecPicParams.h264PicParams.ltrMarkFrame && last_pic.codecPicParams.h264PicParams.ltrMarkFrameIdx == 1);
    /* An IDR forgets the acks: a refresh right after it is an IDR too. */
    o = frame(&n, NVC_FORCE_IDR, NULL, 0, 0);
    CHECK(o.keyframe && !o.ltr_refresh);
    o = frame(&n, NVC_FORCE_LTR_REFRESH, NULL, 0, 0);
    CHECK(o.keyframe && !o.ltr_refresh);
    CHECK(last_pic.qpDeltaMap == NULL);
    /* Regional refine: a QP delta map of 4x4 macroblocks goes with the picture; one of the
     * wrong size is left out. */
    {
        NV_ENC_REGISTERED_PTR reg;
        CHECK(nvc_register(&n, NV_ENC_INPUT_RESOURCE_TYPE_CUDADEVICEPTR, (void *)0x1000, 0, 1024, NV_ENC_BUFFER_FORMAT_ARGB, &reg) == NV_ENC_SUCCESS);
        int8_t map[16] = {0};
        map[5] = -6;
        CHECK(nvc_qp_map_block(NVC_CODEC_H264) == 16 && nvc_qp_map_block(NVC_CODEC_HEVC) == 32);
        nvc_params p = {.qp_map = map, .qp_map_cols = 4, .qp_map_rows = 4};
        size_t bytes = 0;
        CHECK(nvc_encode(&n, reg, 0, &p, sink, &bytes, &o) == NV_ENC_SUCCESS);
        CHECK(last_pic.qpDeltaMap == map && last_pic.qpDeltaMapSize == 16 && !o.keyframe);
        p.qp_map_rows = 3;
        CHECK(nvc_encode(&n, reg, 0, &p, sink, &bytes, &o) == NV_ENC_SUCCESS);
        CHECK(last_pic.qpDeltaMap == NULL);
    }
    /* Without long-term references every refresh is an IDR and nothing is marked. */
    const nvc_config no_ltr = {.codec = NVC_CODEC_HEVC, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .slices = 1, .ltr = 0};
    CHECK(nvc_configure(&n, &no_ltr) == NV_ENC_SUCCESS);
    CHECK(unregistered >= 1); /* reconfigure drops registrations */
    frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    o = frame(&n, NVC_FORCE_LTR_REFRESH, NULL, 0, 0);
    CHECK(o.keyframe && !o.has_ltr_token && !o.ltr_refresh);

    /* Formats: the fake says yes to every cap, so H.264 gets 4:4:4 8-bit only, HEVC every
     * format, AV1 4:2:0 8/10-bit and HDR10; AV1 has no long-term references. */
    CHECK(n.av1);
    CHECK(n.formats[NVC_CODEC_H264] == (NVC_FMT_420_8 | NVC_FMT_444_8));
    CHECK(n.formats[NVC_CODEC_HEVC] == 0x1f);
    CHECK(n.formats[NVC_CODEC_AV1] == (NVC_FMT_420_8 | NVC_FMT_420_10 | NVC_FMT_HDR10));
    CHECK(n.ltr_codec[NVC_CODEC_H264] && n.ltr_codec[NVC_CODEC_HEVC] && !n.ltr_codec[NVC_CODEC_AV1]);
    /* H.264 10-bit and AV1 4:4:4 are refused; HDR10 needs 10-bit. */
    const nvc_config h264_10 = {.codec = NVC_CODEC_H264, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .bit_depth = 10};
    CHECK(nvc_configure(&n, &h264_10) == NV_ENC_ERR_UNSUPPORTED_PARAM);
    const nvc_config av1_444 = {.codec = NVC_CODEC_AV1, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .yuv444 = 1};
    CHECK(nvc_configure(&n, &av1_444) == NV_ENC_ERR_UNSUPPORTED_PARAM);
    const nvc_config hdr8 = {.codec = NVC_CODEC_HEVC, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .hdr10 = 1};
    CHECK(nvc_configure(&n, &hdr8) == NV_ENC_ERR_INVALID_PARAM);

    /* H.264 High 4:4:4. */
    const nvc_config h444 = {.codec = NVC_CODEC_H264, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .yuv444 = 1, .ltr = 1};
    CHECK(nvc_configure(&n, &h444) == NV_ENC_SUCCESS);
    CHECK(memcmp(&last_init.profileGUID, &NV_ENC_H264_PROFILE_HIGH_444_GUID, sizeof(GUID)) == 0);
    CHECK(last_init.encodeCodecConfig.h264Config.chromaFormatIDC == 3);
    CHECK(nvc_input_format(&h444) == NV_ENC_BUFFER_FORMAT_ARGB);

    /* HEVC Main 4:4:4 10 with HDR10: FREXT, BT.2020/PQ VUI, ABGR10 input, and on the IDR
     * the mastering display (G, B, R order, as given) and light level SEI. */
    nvc_config hevc_hdr = {.codec = NVC_CODEC_HEVC, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .ltr = 1,
                           .yuv444 = 1, .bit_depth = 10, .hdr10 = 1, .has_hdr_metadata = 1};
    hevc_hdr.hdr = (nvc_hdr_metadata){.primaries = {{35400, 14600}, {8500, 39850}, {6550, 2300}}, .white = {15635, 16450},
                                      .max_luminance = 10000000, .min_luminance = 50, .max_cll = 1000, .max_fall = 400};
    CHECK(nvc_configure(&n, &hevc_hdr) == NV_ENC_SUCCESS);
    CHECK(memcmp(&last_init.profileGUID, &NV_ENC_HEVC_PROFILE_FREXT_GUID, sizeof(GUID)) == 0);
    CHECK(last_init.encodeCodecConfig.hevcConfig.chromaFormatIDC == 3 && last_init.encodeCodecConfig.hevcConfig.pixelBitDepthMinus8 == 2);
    CHECK(last_init.encodeCodecConfig.hevcConfig.hevcVUIParameters.transferCharacteristics == NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084);
    CHECK(last_init.encodeCodecConfig.hevcConfig.hevcVUIParameters.colourPrimaries == NV_ENC_VUI_COLOR_PRIMARIES_BT2020);
    CHECK(nvc_input_format(&hevc_hdr) == NV_ENC_BUFFER_FORMAT_ABGR10);
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    {
        const NV_ENC_PIC_PARAMS_HEVC *h = &last_pic.codecPicParams.hevcPicParams;
        CHECK(o.keyframe && h->seiPayloadArrayCnt == 2);
        CHECK(h->seiPayloadArray[0].payloadType == 137 && h->seiPayloadArray[0].payloadSize == 24);
        const uint8_t *m = h->seiPayloadArray[0].payload;
        CHECK(m[0] == (8500 >> 8) && m[1] == (8500 & 0xff)); /* green x first */
        CHECK(m[8] == (35400 >> 8) && m[9] == (35400 & 0xff)); /* red x third */
        CHECK(m[16] == 0x00 && m[17] == 0x98 && m[18] == 0x96 && m[19] == 0x80); /* 10,000,000 */
        CHECK(h->seiPayloadArray[1].payloadType == 144 && h->seiPayloadArray[1].payload[0] == (1000 >> 8));
    }
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    CHECK(!o.keyframe && last_pic.codecPicParams.hevcPicParams.seiPayloadArrayCnt == 0);

    /* AV1 10-bit HDR10: Main profile, 10-bit from 10-bit input, one tile, metadata OBUs
     * (HDR_MDCV 2, HDR_CLL 1) on the IDR; no QP maps, and a refresh is an IDR. */
    nvc_config av1 = hevc_hdr;
    av1.codec = NVC_CODEC_AV1;
    av1.yuv444 = 0;
    CHECK(nvc_configure(&n, &av1) == NV_ENC_SUCCESS);
    CHECK(memcmp(&last_codec, &NV_ENC_CODEC_AV1_GUID, sizeof(GUID)) == 0);
    CHECK(memcmp(&last_init.profileGUID, &NV_ENC_AV1_PROFILE_MAIN_GUID, sizeof(GUID)) == 0);
    CHECK(last_init.encodeCodecConfig.av1Config.pixelBitDepthMinus8 == 2 && last_init.encodeCodecConfig.av1Config.inputPixelBitDepthMinus8 == 2);
    CHECK(last_init.encodeCodecConfig.av1Config.numTileColumns == 1 && last_init.encodeCodecConfig.av1Config.repeatSeqHdr == 1);
    CHECK(nvc_qp_map_block(NVC_CODEC_AV1) == 0);
    o = frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    {
        const NV_ENC_PIC_PARAMS_AV1 *a = &last_pic.codecPicParams.av1PicParams;
        CHECK(o.keyframe && !o.has_ltr_token && a->obuPayloadArrayCnt == 2);
        CHECK(a->obuPayloadArray[0].payloadType == 2 && a->obuPayloadArray[1].payloadType == 1);
        const uint8_t *m = a->obuPayloadArray[0].payload;
        const uint32_t rx = (uint32_t)(35400 * 1.31072 + 0.5); /* red x first, 0.16 */
        CHECK(m[0] == (rx >> 8) && m[1] == (rx & 0xff));
    }
    frame(&n, NVC_FORCE_NONE, NULL, 0, 0);
    o = frame(&n, NVC_FORCE_LTR_REFRESH, NULL, 0, 0);
    CHECK(o.keyframe && !o.ltr_refresh);
    /* Idle refinement on AV1 caps the qindex: QP 24 is qindex 120. */
    o = frame_with(&n, NVC_FORCE_NONE, NULL, 0, 0, 24, 0);
    CHECK(last_reconfig.rcParams.enableMaxQP && last_reconfig.rcParams.maxQP.qpInterP == 120);
    /* 8-bit AV1 from 8-bit input; 10-bit AV1 SDR converts 8-bit input itself. */
    const nvc_config av1_10_sdr = {.codec = NVC_CODEC_AV1, .width = 64, .height = 64, .fps = 60, .bitrate_bps = 1000000, .bit_depth = 10};
    CHECK(nvc_configure(&n, &av1_10_sdr) == NV_ENC_SUCCESS);
    CHECK(last_init.encodeCodecConfig.av1Config.pixelBitDepthMinus8 == 2 && last_init.encodeCodecConfig.av1Config.inputPixelBitDepthMinus8 == 0);
    CHECK(nvc_input_format(&av1_10_sdr) == NV_ENC_BUFFER_FORMAT_ARGB);
    nvc_close(&n);
    if (failures) return 1;
    printf("nvenc core: %d encodes, all checks passed\n", encodes);
    return 0;
}
