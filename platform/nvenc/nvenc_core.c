/* The OS-independent half of the NVENC encoders (see nvenc_core.h). */
#include "nvenc_core.h"

#include <string.h>

static int guid_eq(const GUID *a, const GUID *b) { return memcmp(a, b, sizeof *a) == 0; }

static int has_guid(nvc *n, const GUID *g) {
    uint32_t count = 0, got = 0;
    if (n->fn.nvEncGetEncodeGUIDCount(n->enc, &count) != NV_ENC_SUCCESS || count == 0) return 0;
    GUID guids[16];
    if (count > 16) count = 16;
    if (n->fn.nvEncGetEncodeGUIDs(n->enc, guids, count, &got) != NV_ENC_SUCCESS) return 0;
    for (uint32_t i = 0; i < got; i++)
        if (guid_eq(&guids[i], g)) return 1;
    return 0;
}

static int cap(nvc *n, const GUID *codec, NV_ENC_CAPS which) {
    NV_ENC_CAPS_PARAM p;
    memset(&p, 0, sizeof p);
    p.version = NV_ENC_CAPS_PARAM_VER;
    p.capsToQuery = which;
    int v = 0;
    if (n->fn.nvEncGetEncodeCaps(n->enc, *codec, &p, &v) != NV_ENC_SUCCESS) return 0;
    return v;
}

static NVENCSTATUS open_session(nvc *n) {
    NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS op;
    memset(&op, 0, sizeof op);
    op.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
    op.device = n->device;
    op.deviceType = n->device_type;
    op.apiVersion = NVENCAPI_VERSION;
    return n->fn.nvEncOpenEncodeSessionEx(&op, &n->enc);
}

static const GUID *codec_guid(uint32_t codec) {
    return codec == NVC_CODEC_AV1    ? &NV_ENC_CODEC_AV1_GUID
           : codec == NVC_CODEC_HEVC ? &NV_ENC_CODEC_HEVC_GUID
                                     : &NV_ENC_CODEC_H264_GUID;
}

/* What the GPU encodes per codec (NVC_FMT_*), and long-term references, from its caps.
 * 10-bit implies HDR10 is possible (the metadata is ours to write). */
static void probe_formats(nvc *n) {
    const int has[4] = {0, n->h264, n->hevc, n->av1};
    for (uint32_t c = 1; c < 4; c++) {
        if (!has[c]) continue;
        const GUID *g = codec_guid(c);
        const int yuv444 = c != NVC_CODEC_AV1 && cap(n, g, NV_ENC_CAPS_SUPPORT_YUV444_ENCODE);
        const int ten = c != NVC_CODEC_H264 && cap(n, g, NV_ENC_CAPS_SUPPORT_10BIT_ENCODE);
        uint32_t f = NVC_FMT_420_8;
        if (yuv444) f |= NVC_FMT_444_8;
        if (ten) f |= NVC_FMT_420_10 | NVC_FMT_HDR10;
        if (ten && yuv444) f |= NVC_FMT_444_10;
        n->formats[c] = f;
        n->ltr_codec[c] = c != NVC_CODEC_AV1 && cap(n, g, NV_ENC_CAPS_NUM_MAX_LTR_FRAMES) >= NVC_LTR_SLOTS;
    }
}

uint32_t nvc_format_bits(const nvc_config *cfg) {
    const int ten = cfg->bit_depth == 10;
    uint32_t f = cfg->yuv444 ? (ten ? NVC_FMT_444_10 : NVC_FMT_444_8) : (ten ? NVC_FMT_420_10 : NVC_FMT_420_8);
    if (cfg->hdr10) f |= NVC_FMT_HDR10;
    return f;
}

NV_ENC_BUFFER_FORMAT nvc_input_format(const nvc_config *cfg) {
    const int ten_in = cfg->hdr10 || (cfg->codec == NVC_CODEC_HEVC && cfg->bit_depth == 10);
    return ten_in ? NV_ENC_BUFFER_FORMAT_ABGR10 : NV_ENC_BUFFER_FORMAT_ARGB;
}

NVENCSTATUS nvc_open(nvc *n, nvc_pfn_max_version maxver, nvc_pfn_create_instance create, void *device,
                     NV_ENC_DEVICE_TYPE type) {
    memset(n, 0, sizeof *n);
    n->device = device;
    n->device_type = type;
    uint32_t v = 0;
    if (maxver(&v) != NV_ENC_SUCCESS || v < ((NVENCAPI_MAJOR_VERSION << 4) | NVENCAPI_MINOR_VERSION))
        return NV_ENC_ERR_INVALID_VERSION; /* driver older than the header (522.25 on Windows, 520.56.06 on Linux) */
    n->fn.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    NVENCSTATUS s = create(&n->fn);
    if (s != NV_ENC_SUCCESS) return s;
    s = open_session(n);
    if (s != NV_ENC_SUCCESS) {
        n->enc = NULL;
        return s;
    }
    n->h264 = has_guid(n, &NV_ENC_CODEC_H264_GUID);
    n->hevc = has_guid(n, &NV_ENC_CODEC_HEVC_GUID);
    n->av1 = has_guid(n, &NV_ENC_CODEC_AV1_GUID);
    if (!n->h264 && !n->hevc) return NV_ENC_ERR_UNSUPPORTED_DEVICE;
    probe_formats(n);
    n->ltr_supported =
        cap(n, n->h264 ? &NV_ENC_CODEC_H264_GUID : &NV_ENC_CODEC_HEVC_GUID, NV_ENC_CAPS_NUM_MAX_LTR_FRAMES) >= NVC_LTR_SLOTS;
    return NV_ENC_SUCCESS;
}

static void unregister_all(nvc *n) {
    for (int i = 0; i < NVC_MAX_REGS; i++) {
        if (n->regs[i].reg) n->fn.nvEncUnregisterResource(n->enc, n->regs[i].reg);
        memset(&n->regs[i], 0, sizeof n->regs[i]);
    }
}

static void put16be(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}
static void put32be(uint8_t *p, uint32_t v) {
    put16be(p, v >> 16);
    put16be(p + 2, v);
}

/* HDR10 static metadata in each codec's syntax:
 *   HEVC SEI 137 mastering_display_colour_volume: primaries in G, B, R order, units of
 *   0.00002 and 0.0001 cd/m2 (ours as they are); SEI 144 content_light_level_info.
 *   AV1 metadata OBUs, metadata_type 2 (HDR_MDCV: R, G, B in 0.16 fixed point, max
 *   luminance 24.8, min 18.14) and 1 (HDR_CLL). The payload type is the metadata_type and
 *   NVENC writes the OBU header and size (as FFmpeg's nvenc reads the SDK; untested on
 *   hardware). */
static void build_hdr(nvc *n, const nvc_config *cfg) {
    n->mdcv_len = n->cll_len = 0;
    if (!cfg->hdr10 || !cfg->has_hdr_metadata) return;
    const nvc_hdr_metadata *m = &cfg->hdr;
    uint8_t *p = n->mdcv;
    if (cfg->codec == NVC_CODEC_HEVC) {
        const int order[3] = {1, 2, 0}; /* G, B, R */
        for (int i = 0; i < 3; i++, p += 4) {
            put16be(p, m->primaries[order[i]][0]);
            put16be(p + 2, m->primaries[order[i]][1]);
        }
        put16be(p, m->white[0]);
        put16be(p + 2, m->white[1]);
        put32be(p + 4, m->max_luminance);
        put32be(p + 8, m->min_luminance);
    } else if (cfg->codec == NVC_CODEC_AV1) {
        for (int i = 0; i < 3; i++, p += 4) {
            put16be(p, (uint32_t)(m->primaries[i][0] * 1.31072 + 0.5)); /* 0.00002 -> 1/65536 */
            put16be(p + 2, (uint32_t)(m->primaries[i][1] * 1.31072 + 0.5));
        }
        put16be(p, (uint32_t)(m->white[0] * 1.31072 + 0.5));
        put16be(p + 2, (uint32_t)(m->white[1] * 1.31072 + 0.5));
        put32be(p + 4, (uint32_t)(m->max_luminance * 0.0256 + 0.5)); /* 0.0001 cd/m2 -> 1/256 */
        put32be(p + 8, (uint32_t)(m->min_luminance * 1.6384 + 0.5)); /* -> 1/16384 */
    } else {
        return; /* H.264: no HDR10 here */
    }
    n->mdcv_len = 24;
    put16be(n->cll, m->max_cll);
    put16be(n->cll + 2, m->max_fall);
    n->cll_len = 4;
}

static void set_vui(NV_ENC_CONFIG_H264_VUI_PARAMETERS *v, int hdr10) {
    v->videoSignalTypePresentFlag = 1;
    v->videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED;
    v->videoFullRangeFlag = 0;
    v->colourDescriptionPresentFlag = 1;
    v->colourPrimaries = hdr10 ? NV_ENC_VUI_COLOR_PRIMARIES_BT2020 : NV_ENC_VUI_COLOR_PRIMARIES_BT709;
    v->transferCharacteristics = hdr10 ? NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084 : NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
    v->colourMatrix = hdr10 ? NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL : NV_ENC_VUI_MATRIX_COEFFS_BT709;
}

NVENCSTATUS nvc_configure(nvc *n, const nvc_config *cfg) {
    const int has[4] = {0, n->h264, n->hevc, n->av1};
    if (cfg->codec < NVC_CODEC_H264 || cfg->codec > NVC_CODEC_AV1 || !has[cfg->codec]) return NV_ENC_ERR_UNSUPPORTED_PARAM;
    if (cfg->bit_depth != 0 && cfg->bit_depth != 8 && cfg->bit_depth != 10) return NV_ENC_ERR_INVALID_PARAM;
    if (cfg->hdr10 && cfg->bit_depth != 10) return NV_ENC_ERR_INVALID_PARAM;
    const uint32_t need = nvc_format_bits(cfg);
    if ((n->formats[cfg->codec] & need) != need) return NV_ENC_ERR_UNSUPPORTED_PARAM;
    const GUID *codec = codec_guid(cfg->codec);
    const int ten = cfg->bit_depth == 10, yuv444 = cfg->yuv444 != 0, hdr10 = cfg->hdr10 != 0;

    if (n->initialized) {
        unregister_all(n);
        if (n->bitstream) n->fn.nvEncDestroyBitstreamBuffer(n->enc, n->bitstream);
        n->bitstream = NULL;
        n->fn.nvEncDestroyEncoder(n->enc);
        n->enc = NULL;
        n->initialized = 0;
        NVENCSTATUS s = open_session(n);
        if (s != NV_ENC_SUCCESS) {
            n->enc = NULL;
            return s;
        }
    }

    NV_ENC_PRESET_CONFIG pc;
    memset(&pc, 0, sizeof pc);
    pc.version = NV_ENC_PRESET_CONFIG_VER;
    pc.presetCfg.version = NV_ENC_CONFIG_VER;
    NVENCSTATUS s = n->fn.nvEncGetEncodePresetConfigEx(n->enc, *codec, NV_ENC_PRESET_P1_GUID,
                                                        NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY, &pc);
    if (s != NV_ENC_SUCCESS) return s;
    n->config = pc.presetCfg;
    NV_ENC_CONFIG *c = &n->config;
    c->gopLength = NVENC_INFINITE_GOPLENGTH;
    c->frameIntervalP = 1; /* no B-frames */
    c->rcParams.rateControlMode = NV_ENC_PARAMS_RC_CBR;
    c->rcParams.averageBitRate = (uint32_t)cfg->bitrate_bps;
    c->rcParams.maxBitRate = (uint32_t)cfg->bitrate_bps;
    c->rcParams.vbvBufferSize = (uint32_t)(cfg->bitrate_bps / cfg->fps);
    c->rcParams.vbvInitialDelay = c->rcParams.vbvBufferSize;
    c->rcParams.enableLookahead = 0;
    /* Regional refine (nvc_params.qp_map); not for AV1, whose map would be per superblock. */
    c->rcParams.qpMapMode = cfg->codec == NVC_CODEC_AV1 ? NV_ENC_QP_MAP_DISABLED : NV_ENC_QP_MAP_DELTA;
    const int ltr = cfg->ltr && n->ltr_codec[cfg->codec];
    const uint32_t slices = cfg->slices ? cfg->slices : 1;
    if (cfg->codec == NVC_CODEC_AV1) {
        /* One tile: AV1 tiles are not separately decodable slices, so the temporal unit
         * goes out whole. */
        NV_ENC_CONFIG_AV1 *a = &c->encodeCodecConfig.av1Config;
        c->profileGUID = NV_ENC_AV1_PROFILE_MAIN_GUID;
        a->idrPeriod = NVENC_INFINITE_GOPLENGTH;
        a->repeatSeqHdr = 1;
        a->enableIntraRefresh = 0;
        a->chromaFormatIDC = 1;
        /* 8-bit BGRA in, 10-bit out: NVENC converts. 10-bit ABGR10 input with HDR capture. */
        a->inputPixelBitDepthMinus8 = hdr10 ? 2 : 0;
        a->pixelBitDepthMinus8 = ten ? 2 : 0;
        a->numTileColumns = a->numTileRows = 1;
        a->colorPrimaries = hdr10 ? NV_ENC_VUI_COLOR_PRIMARIES_BT2020 : NV_ENC_VUI_COLOR_PRIMARIES_BT709;
        a->transferCharacteristics = hdr10 ? NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084 : NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709;
        a->matrixCoefficients = hdr10 ? NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL : NV_ENC_VUI_MATRIX_COEFFS_BT709;
        a->colorRange = 0;
    } else if (cfg->codec == NVC_CODEC_HEVC) {
        NV_ENC_CONFIG_HEVC *h = &c->encodeCodecConfig.hevcConfig;
        c->profileGUID = yuv444 ? NV_ENC_HEVC_PROFILE_FREXT_GUID : ten ? NV_ENC_HEVC_PROFILE_MAIN10_GUID : NV_ENC_HEVC_PROFILE_MAIN_GUID;
        h->chromaFormatIDC = yuv444 ? 3 : 1;
        h->pixelBitDepthMinus8 = ten ? 2 : 0;
        set_vui(&h->hevcVUIParameters, hdr10);
        h->idrPeriod = NVENC_INFINITE_GOPLENGTH;
        h->repeatSPSPPS = 1;
        h->sliceMode = 3;
        h->sliceModeData = slices;
        h->enableLTR = ltr;
        h->ltrNumFrames = ltr ? NVC_LTR_SLOTS : 0;
        h->ltrTrustMode = 0;
        h->enableIntraRefresh = 0;
    } else {
        NV_ENC_CONFIG_H264 *h = &c->encodeCodecConfig.h264Config;
        if (yuv444) c->profileGUID = NV_ENC_H264_PROFILE_HIGH_444_GUID;
        h->chromaFormatIDC = yuv444 ? 3 : 1;
        set_vui(&h->h264VUIParameters, 0);
        h->idrPeriod = NVENC_INFINITE_GOPLENGTH;
        h->repeatSPSPPS = 1;
        h->sliceMode = 3;
        h->sliceModeData = slices;
        h->enableLTR = ltr;
        h->ltrNumFrames = ltr ? NVC_LTR_SLOTS : 0;
        h->ltrTrustMode = 0;
        h->enableIntraRefresh = 0;
    }
    build_hdr(n, cfg);

    memset(&n->init, 0, sizeof n->init);
    n->init.version = NV_ENC_INITIALIZE_PARAMS_VER;
    n->init.encodeGUID = *codec;
    n->init.presetGUID = NV_ENC_PRESET_P1_GUID;
    n->init.tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
    n->init.encodeWidth = n->init.darWidth = n->init.maxEncodeWidth = cfg->width;
    n->init.encodeHeight = n->init.darHeight = n->init.maxEncodeHeight = cfg->height;
    n->init.frameRateNum = cfg->fps;
    n->init.frameRateDen = 1;
    n->init.enablePTD = 1;
    n->init.enableEncodeAsync = 0;
    n->init.encodeConfig = &n->config;
    s = n->fn.nvEncInitializeEncoder(n->enc, &n->init);
    if (s != NV_ENC_SUCCESS) return s;
    n->initialized = 1;
    n->cfg = *cfg;

    NV_ENC_CREATE_BITSTREAM_BUFFER bb;
    memset(&bb, 0, sizeof bb);
    bb.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
    s = n->fn.nvEncCreateBitstreamBuffer(n->enc, &bb);
    if (s != NV_ENC_SUCCESS) return s;
    n->bitstream = bb.bitstreamBuffer;
    n->frame = 0;
    n->since_mark = 0;
    n->refine_qp = 0;
    memset(n->ltr, 0, sizeof n->ltr);
    return NV_ENC_SUCCESS;
}

NVENCSTATUS nvc_register(nvc *n, NV_ENC_INPUT_RESOURCE_TYPE type, void *resource, uint32_t index, uint32_t pitch,
                         NV_ENC_BUFFER_FORMAT format, NV_ENC_REGISTERED_PTR *out) {
    int victim = 0;
    for (int i = 0; i < NVC_MAX_REGS; i++) {
        if (n->regs[i].reg && n->regs[i].resource == resource && n->regs[i].index == index) {
            n->regs[i].last_use = n->frame;
            *out = n->regs[i].reg;
            return NV_ENC_SUCCESS;
        }
        if (!n->regs[i].reg || n->regs[i].last_use < n->regs[victim].last_use) victim = i;
        if (!n->regs[victim].reg) break;
    }
    if (n->regs[victim].reg) n->fn.nvEncUnregisterResource(n->enc, n->regs[victim].reg);
    memset(&n->regs[victim], 0, sizeof n->regs[victim]);
    NV_ENC_REGISTER_RESOURCE r;
    memset(&r, 0, sizeof r);
    r.version = NV_ENC_REGISTER_RESOURCE_VER;
    r.resourceType = type;
    r.width = n->cfg.width;
    r.height = n->cfg.height;
    r.pitch = pitch;
    r.subResourceIndex = index;
    r.resourceToRegister = resource;
    r.bufferFormat = format;
    r.bufferUsage = NV_ENC_INPUT_IMAGE;
    NVENCSTATUS s = n->fn.nvEncRegisterResource(n->enc, &r);
    if (s != NV_ENC_SUCCESS) return s;
    n->regs[victim].resource = resource;
    n->regs[victim].index = index;
    n->regs[victim].reg = r.registeredResource;
    n->regs[victim].last_use = n->frame;
    *out = r.registeredResource;
    return NV_ENC_SUCCESS;
}

void nvc_forget(nvc *n, void *resource) {
    for (int i = 0; i < NVC_MAX_REGS; i++)
        if (n->regs[i].reg && n->regs[i].resource == resource) {
            n->fn.nvEncUnregisterResource(n->enc, n->regs[i].reg);
            memset(&n->regs[i], 0, sizeof n->regs[i]);
        }
}

uint32_t nvc_qp_map_block(uint32_t codec) { return codec == NVC_CODEC_AV1 ? 0 : codec == NVC_CODEC_HEVC ? 32 : 16; }

/* Regional refine: the frame's QP delta map, when it covers the picture block for block. */
static void apply_qp_map(const nvc *n, const nvc_params *p, NV_ENC_PIC_PARAMS *pp) {
    const uint32_t b = nvc_qp_map_block(n->cfg.codec);
    if (!p->qp_map || b == 0) return;
    const uint32_t cols = (n->cfg.width + b - 1) / b, rows = (n->cfg.height + b - 1) / b;
    if (p->qp_map_cols != cols || p->qp_map_rows != rows) return;
    pp->qpDeltaMap = (int8_t *)p->qp_map; /* read during the (synchronous) encode call */
    pp->qpDeltaMapSize = cols * rows;
}

static NVENCSTATUS reconfigure(nvc *n) {
    NV_ENC_RECONFIGURE_PARAMS rp;
    memset(&rp, 0, sizeof rp);
    rp.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    rp.reInitEncodeParams = n->init;
    rp.reInitEncodeParams.encodeConfig = &n->config;
    rp.resetEncoder = 0;
    rp.forceIDR = 0;
    return n->fn.nvEncReconfigureEncoder(n->enc, &rp);
}

/* Idle refinement: reconfigure to the QP cap `qp` (0: back to normal CBR), with a VBV of a
 * few frame budgets while capped so the refine frame has room. Only when it changes. */
static NVENCSTATUS apply_refine(nvc *n, uint32_t qp) {
    const uint32_t want = qp;
    if (qp == n->refine_qp) return NV_ENC_SUCCESS;
    NV_ENC_RC_PARAMS *rc = &n->config.rcParams;
    const uint32_t budget = rc->averageBitRate / (n->cfg.fps ? n->cfg.fps : 60);
    if (qp) {
        /* AV1 caps the qindex (0-255), about 5x the H.264/HEVC QP scale. */
        if (n->cfg.codec == NVC_CODEC_AV1) qp = qp * 5 > 255 ? 255 : qp * 5;
        rc->enableMaxQP = 1;
        rc->maxQP.qpInterP = rc->maxQP.qpInterB = rc->maxQP.qpIntra = qp;
        rc->vbvBufferSize = budget * NVC_REFINE_VBV_FRAMES;
    } else {
        rc->enableMaxQP = 0;
        memset(&rc->maxQP, 0, sizeof rc->maxQP);
        rc->vbvBufferSize = budget;
    }
    rc->vbvInitialDelay = rc->vbvBufferSize;
    NVENCSTATUS s = reconfigure(n);
    if (s == NV_ENC_SUCCESS) n->refine_qp = want;
    return s;
}

NVENCSTATUS nvc_encode(nvc *n, NV_ENC_REGISTERED_PTR reg, uint64_t time_us, const nvc_params *p, nvc_append_fn append,
                       void *ctx, nvc_output *out) {
    memset(out, 0, sizeof *out);
    NVENCSTATUS s;
    const int hevc = n->cfg.codec == NVC_CODEC_HEVC;
    const int av1 = n->cfg.codec == NVC_CODEC_AV1;
    const int ltr = n->cfg.ltr && n->ltr_codec[n->cfg.codec];

    if (p->bitrate_bps && p->bitrate_bps != n->config.rcParams.averageBitRate) {
        n->config.rcParams.averageBitRate = (uint32_t)p->bitrate_bps;
        n->config.rcParams.maxBitRate = (uint32_t)p->bitrate_bps;
        n->config.rcParams.vbvBufferSize = (uint32_t)(p->bitrate_bps / n->cfg.fps);
        n->config.rcParams.vbvInitialDelay = n->config.rcParams.vbvBufferSize;
        n->refine_qp = 0; /* the plain one-frame VBV again; apply_refine redoes the cap */
        n->config.rcParams.enableMaxQP = 0;
        memset(&n->config.rcParams.maxQP, 0, sizeof n->config.rcParams.maxQP);
        s = reconfigure(n);
        if (s != NV_ENC_SUCCESS) return s;
    }
    s = apply_refine(n, p->force == NVC_FORCE_NONE ? p->refine_qp : 0);
    if (s != NV_ENC_SUCCESS) return s;
    for (uint32_t i = 0; i < p->acked_ltr_count; i++)
        for (int k = 0; k < NVC_LTR_SLOTS; k++)
            if (n->ltr[k].token && n->ltr[k].token == p->acked_ltr_tokens[i]) n->ltr[k].acked = 1;

    NV_ENC_MAP_INPUT_RESOURCE map;
    memset(&map, 0, sizeof map);
    map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
    map.registeredResource = reg;
    s = n->fn.nvEncMapInputResource(n->enc, &map);
    if (s != NV_ENC_SUCCESS) return s;

    NV_ENC_PIC_PARAMS pp;
    memset(&pp, 0, sizeof pp);
    pp.version = NV_ENC_PIC_PARAMS_VER;
    pp.inputWidth = n->cfg.width;
    pp.inputHeight = n->cfg.height;
    pp.inputBuffer = map.mappedResource;
    pp.bufferFmt = map.mappedBufferFmt;
    pp.outputBitstream = n->bitstream;
    pp.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
    pp.inputTimeStamp = time_us;
    pp.frameIdx = (uint32_t)n->frame;

    uint32_t force = p->force;
    int use_slot = -1;
    if (force == NVC_FORCE_LTR_REFRESH) {
        uint64_t best = 0;
        for (int k = 0; k < NVC_LTR_SLOTS; k++)
            if (n->ltr[k].acked && n->ltr[k].token > best) {
                best = n->ltr[k].token;
                use_slot = k;
            }
        if (!ltr || use_slot < 0) force = NVC_FORCE_IDR;
    }
    const int idr = force == NVC_FORCE_IDR || n->frame == 0;
    if (idr) {
        pp.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
        memset(n->ltr, 0, sizeof n->ltr); /* an IDR empties the DPB */
        use_slot = -1;
    }
    /* Mark this frame a long-term reference on IDRs, refreshes and every NVC_LTR_INTERVAL
     * frames, into the slot that is not the newest acked one. */
    int mark_slot = -1;
    if (ltr && (idr || use_slot >= 0 || p->force_ltr || n->since_mark + 1 >= NVC_LTR_INTERVAL)) {
        int keep = -1;
        uint64_t best = 0;
        for (int k = 0; k < NVC_LTR_SLOTS; k++)
            if (n->ltr[k].acked && n->ltr[k].token > best) {
                best = n->ltr[k].token;
                keep = k;
            }
        mark_slot = 0;
        for (int k = 0; k < NVC_LTR_SLOTS; k++) {
            if (k == keep) continue;
            if (mark_slot == keep || n->ltr[k].token < n->ltr[mark_slot].token) mark_slot = k;
        }
        if (mark_slot == keep) mark_slot = -1;
    }
    NV_ENC_SEI_PAYLOAD hdr_payloads[2];
    uint32_t n_hdr = 0;
    if (idr && n->mdcv_len) {
        /* HEVC SEI payload types; AV1 metadata types (HDR_MDCV 2, HDR_CLL 1). */
        hdr_payloads[n_hdr].payloadSize = n->mdcv_len;
        hdr_payloads[n_hdr].payloadType = hevc ? 137 : 2;
        hdr_payloads[n_hdr++].payload = n->mdcv;
        hdr_payloads[n_hdr].payloadSize = n->cll_len;
        hdr_payloads[n_hdr].payloadType = hevc ? 144 : 1;
        hdr_payloads[n_hdr++].payload = n->cll;
    }
    if (av1) {
        /* No long-term references in SDK 12.0's AV1 (ltr is off): recovery is an IDR. */
        NV_ENC_PIC_PARAMS_AV1 *a = &pp.codecPicParams.av1PicParams;
        if (n_hdr) {
            a->obuPayloadArrayCnt = n_hdr;
            a->obuPayloadArray = hdr_payloads;
        }
    } else if (hevc) {
        NV_ENC_PIC_PARAMS_HEVC *h = &pp.codecPicParams.hevcPicParams;
        if (n_hdr) {
            h->seiPayloadArrayCnt = n_hdr;
            h->seiPayloadArray = hdr_payloads;
        }
        if (mark_slot >= 0) {
            h->ltrMarkFrame = 1;
            h->ltrMarkFrameIdx = (uint32_t)mark_slot;
        }
        if (use_slot >= 0) {
            h->ltrUseFrames = 1;
            h->ltrUseFrameBitmap = 1u << use_slot;
        }
    } else {
        NV_ENC_PIC_PARAMS_H264 *h = &pp.codecPicParams.h264PicParams;
        if (mark_slot >= 0) {
            h->ltrMarkFrame = 1;
            h->ltrMarkFrameIdx = (uint32_t)mark_slot;
        }
        if (use_slot >= 0) {
            h->ltrUseFrames = 1;
            h->ltrUseFrameBitmap = 1u << use_slot;
        }
    }

    apply_qp_map(n, p, &pp);

    NVENCSTATUS st = n->fn.nvEncEncodePicture(n->enc, &pp);
    if (st == NV_ENC_SUCCESS) {
        NV_ENC_LOCK_BITSTREAM lb;
        memset(&lb, 0, sizeof lb);
        lb.version = NV_ENC_LOCK_BITSTREAM_VER;
        lb.outputBitstream = n->bitstream;
        s = n->fn.nvEncLockBitstream(n->enc, &lb);
        if (s == NV_ENC_SUCCESS) {
            if (append(ctx, lb.bitstreamBufferPtr, lb.bitstreamSizeInBytes)) s = NV_ENC_ERR_OUT_OF_MEMORY;
            out->keyframe = lb.pictureType == NV_ENC_PIC_TYPE_IDR || (av1 && idr);
            n->fn.nvEncUnlockBitstream(n->enc, n->bitstream);
        }
    } else if (st == NV_ENC_ERR_NEED_MORE_INPUT) {
        s = NV_ENC_SUCCESS; /* buffered: reported as a drop */
        out->dropped = 1;
    } else {
        s = st;
    }
    n->fn.nvEncUnmapInputResource(n->enc, map.mappedResource);
    if (s != NV_ENC_SUCCESS) return s;

    n->frame++;
    n->since_mark++;
    if (mark_slot >= 0) {
        n->ltr[mark_slot].token = n->frame; /* frame number, from 1 */
        n->ltr[mark_slot].acked = 0;
        n->since_mark = 0;
        out->has_ltr_token = 1;
        out->ltr_token = n->frame;
    }
    out->ltr_refresh = use_slot >= 0;
    return NV_ENC_SUCCESS;
}

void nvc_close(nvc *n) {
    if (n->enc) {
        unregister_all(n);
        if (n->bitstream) n->fn.nvEncDestroyBitstreamBuffer(n->enc, n->bitstream);
        n->fn.nvEncDestroyEncoder(n->enc);
    }
    n->enc = NULL;
    n->bitstream = NULL;
    n->initialized = 0;
}
