/* Encoder dispatch: one msw_enc API over the NVENC and Media Foundation backends. */
#include "enc_internal.h"

#include <string.h>

msw_hr msw_enc_create(msw_d3d *d, msw_enc_kind kind, msw_enc **out) {
    *out = NULL;
    switch (kind) {
    case MSW_ENC_NVENC: return msw_enc_nvenc_create(d, out);
    case MSW_ENC_MF_SOFTWARE: return msw_enc_mf_create(d, out);
    default: return E_INVALIDARG;
    }
}

void msw_enc_caps_get(const msw_enc *e, msw_enc_caps *out) {
    memset(out, 0, sizeof *out);
    e->ops->caps(e, out);
    const uint32_t has[4] = {0, out->h264, out->hevc, out->av1};
    for (int c = 1; c < 4; c++) {
        if (!has[c]) out->formats[c] = 0, out->ltr_codec[c] = 0;
        else if (!out->formats[c]) out->formats[c] = MSW_FMT_420_8;
    }
    /* Backends without per-codec flags: the global LTR flag for H.264 and HEVC. */
    if (out->ltr && !out->ltr_codec[1] && !out->ltr_codec[2]) out->ltr_codec[1] = out->h264, out->ltr_codec[2] = out->hevc;
}

/* The MSW_FMT_* bits a config needs. */
static uint32_t format_bits(const msw_enc_config *cfg) {
    const int ten = cfg->bit_depth == 10;
    uint32_t f = cfg->yuv444 ? (ten ? MSW_FMT_444_10 : MSW_FMT_444_8) : (ten ? MSW_FMT_420_10 : MSW_FMT_420_8);
    if (cfg->hdr10) f |= MSW_FMT_HDR10;
    return f;
}

msw_hr msw_enc_configure(msw_enc *e, const msw_enc_config *cfg) {
    if (cfg->width == 0 || cfg->height == 0 || cfg->fps == 0 || cfg->bitrate_bps == 0) return E_INVALIDARG;
    if (cfg->bit_depth != 0 && cfg->bit_depth != 8 && cfg->bit_depth != 10) return E_INVALIDARG;
    if (cfg->hdr10 && cfg->bit_depth != 10) return E_INVALIDARG;
    if (cfg->codec < 1 || cfg->codec > 3) return MSW_DXGI_ERROR_UNSUPPORTED;
    msw_enc_caps caps;
    msw_enc_caps_get(e, &caps);
    const uint32_t need = format_bits(cfg);
    if ((caps.formats[cfg->codec] & need) != need) return MSW_DXGI_ERROR_UNSUPPORTED;
    HRESULT hr = e->ops->configure(e, cfg);
    if (SUCCEEDED(hr)) {
        e->cfg = *cfg;
        e->configured = 1;
    }
    return hr;
}

msw_hr msw_enc_encode(msw_enc *e, void *texture, uint32_t index, uint64_t time_us, const msw_enc_params *p,
                      msw_enc_output *out) {
    memset(out, 0, sizeof *out);
    if (!e->configured) return E_UNEXPECTED;
    e->out_len = 0;
    HRESULT hr = e->ops->encode(e, (ID3D11Texture2D *)texture, index, time_us, p, out);
    if (SUCCEEDED(hr)) {
        out->data = e->out;
        out->len = e->out_len;
        if (out->len == 0) out->dropped = 1;
    }
    return hr;
}

void msw_enc_destroy(msw_enc *e) {
    if (!e) return;
    uint8_t *buf = e->out;
    e->ops->destroy(e); /* frees the backend struct, which embeds *e */
    free(buf);
}

HRESULT msw_enc_append(msw_enc *e, const void *data, size_t len) {
    if (e->out_len + len > e->out_cap) {
        size_t cap = e->out_cap ? e->out_cap : 256 * 1024;
        while (cap < e->out_len + len) cap *= 2;
        uint8_t *n = (uint8_t *)realloc(e->out, cap);
        if (!n) return E_OUTOFMEMORY;
        e->out = n;
        e->out_cap = cap;
    }
    memcpy(e->out + e->out_len, data, len);
    e->out_len += len;
    return S_OK;
}
