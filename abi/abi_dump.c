/* The ABI dump: every struct's size and field offsets, every constant, every function.
 * `abi-dump --check abi/abi-v1.txt` fails when the build's ABI differs from the frozen
 * one (the dump is for 64-bit targets); `abi-dump --write FILE` regenerates it. Taking
 * each function's address also checks that the library exports it.
 *
 * Keep it complete: abi/header_test.zig fails when the header has a struct, field,
 * constant or function this file does not list. */
#include <telecons.h>

#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char out[1 << 16];
static size_t used = 0;

static void put(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

#include <stdarg.h>
static void put(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(out + used, sizeof out - used, fmt, ap);
    va_end(ap);
    if (n < 0 || (size_t)n >= sizeof out - used) {
        fprintf(stderr, "abi-dump: buffer full\n");
        exit(2);
    }
    used += (size_t)n;
}

#define S(T) put("struct %s size %zu align %zu\n", #T, sizeof(T), _Alignof(T))
#define F(T, f) put("  %s.%s offset %zu size %zu\n", #T, #f, offsetof(T, f), sizeof(((T *)0)->f))
#define K(name) put("const %s %lld\n", #name, (long long)(name))
/* The address goes through a volatile so the linker must resolve every function. */
static void (*volatile sink)(void);
#define FN(name) (sink = (void (*)(void))(void *)&name, put("fn %s\n", #name))

static void dump(void) {
    S(telecons_video_format);
    F(telecons_video_format, codec);
    F(telecons_video_format, chroma);
    F(telecons_video_format, bit_depth);
    F(telecons_video_format, color);
    S(telecons_input);
    F(telecons_input, kind);
    F(telecons_input, code);
    F(telecons_input, down);
    F(telecons_input, x);
    F(telecons_input, y);
    F(telecons_input, pad_buttons);
    F(telecons_input, pad_lx);
    F(telecons_input, pad_ly);
    F(telecons_input, pad_rx);
    F(telecons_input, pad_ry);
    F(telecons_input, pad_lt);
    F(telecons_input, pad_rt);
    F(telecons_input, reserved);
    F(telecons_input, time_us);
    S(telecons_host_config);
    F(telecons_host_config, struct_size);
    F(telecons_host_config, backend);
    F(telecons_host_config, state_dir);
    F(telecons_host_config, name);
    F(telecons_host_config, flags);
    F(telecons_host_config, codec);
    F(telecons_host_config, fps);
    F(telecons_host_config, display);
    F(telecons_host_config, width);
    F(telecons_host_config, height);
    F(telecons_host_config, bitrate_bps);
    F(telecons_host_config, clipboard);
    F(telecons_host_config, max_clients);
    F(telecons_host_config, relay_mode);
    F(telecons_host_config, reserved0);
    F(telecons_host_config, relay_url);
    F(telecons_host_config, relay_ca_pem);
    F(telecons_host_config, bind_addr);
    F(telecons_host_config, notify);
    F(telecons_host_config, notify_ctx);
    F(telecons_host_config, window);
    F(telecons_host_config, on_encode);
    F(telecons_host_config, encode_ctx);
    F(telecons_host_config, release_image);
    F(telecons_host_config, encode_codecs);
    F(telecons_host_config, reserved1);
    S(telecons_encode_request);
    F(telecons_encode_request, struct_size);
    F(telecons_encode_request, codec);
    F(telecons_encode_request, width);
    F(telecons_encode_request, height);
    F(telecons_encode_request, fps);
    F(telecons_encode_request, keyframe);
    F(telecons_encode_request, bitrate_bps);
    F(telecons_encode_request, reconfigure);
    F(telecons_encode_request, reserved);
    F(telecons_encode_request, image);
    F(telecons_encode_request, image_width);
    F(telecons_encode_request, image_height);
    F(telecons_encode_request, capture_us);
    S(telecons_encoded);
    F(telecons_encoded, data);
    F(telecons_encoded, len);
    F(telecons_encoded, keyframe);
    F(telecons_encoded, reserved);
    S(telecons_app_image);
    F(telecons_app_image, struct_size);
    F(telecons_app_image, width);
    F(telecons_app_image, height);
    F(telecons_app_image, reserved);
    F(telecons_app_image, image);
    S(telecons_pair_config);
    F(telecons_pair_config, struct_size);
    F(telecons_pair_config, seconds);
    F(telecons_pair_config, pairings);
    F(telecons_pair_config, method);
    S(telecons_pair_info);
    F(telecons_pair_info, struct_size);
    F(telecons_pair_info, seconds);
    F(telecons_pair_info, qr_ticket);
    F(telecons_pair_info, addr_ticket);
    F(telecons_pair_info, pin);
    S(telecons_display_info);
    F(telecons_display_info, index);
    F(telecons_display_info, width);
    F(telecons_display_info, height);
    F(telecons_display_info, refresh_mhz);
    F(telecons_display_info, primary);
    F(telecons_display_info, hdr);
    F(telecons_display_info, name);

    S(telecons_paired_host);
    F(telecons_paired_host, paired_unix_s);
    F(telecons_paired_host, id);
    F(telecons_paired_host, name);
    F(telecons_paired_host, ticket);

    S(telecons_window_info);
    F(telecons_window_info, id);
    F(telecons_window_info, pid);
    F(telecons_window_info, x);
    F(telecons_window_info, y);
    F(telecons_window_info, width);
    F(telecons_window_info, height);
    F(telecons_window_info, on_screen);
    F(telecons_window_info, app);
    F(telecons_window_info, title);
    S(telecons_frame);
    F(telecons_frame, struct_size);
    F(telecons_frame, frame_id);
    F(telecons_frame, width);
    F(telecons_frame, height);
    F(telecons_frame, format);
    F(telecons_frame, pixels);
    F(telecons_frame, stride);
    F(telecons_frame, reserved);
    F(telecons_frame, gpu_texture);
    F(telecons_frame, presented_us);
    S(telecons_client_config);
    F(telecons_client_config, struct_size);
    F(telecons_client_config, backend);
    F(telecons_client_config, state_dir);
    F(telecons_client_config, name);
    F(telecons_client_config, flags);
    F(telecons_client_config, codecs);
    F(telecons_client_config, max_width);
    F(telecons_client_config, max_height);
    F(telecons_client_config, clipboard);
    F(telecons_client_config, relay_mode);
    F(telecons_client_config, relay_url);
    F(telecons_client_config, relay_ca_pem);
    F(telecons_client_config, bind_addr);
    F(telecons_client_config, notify);
    F(telecons_client_config, notify_ctx);
    F(telecons_client_config, on_frame);
    F(telecons_client_config, frame_ctx);
    F(telecons_client_config, on_video);
    F(telecons_client_config, video_ctx);
    S(telecons_access_unit);
    F(telecons_access_unit, struct_size);
    F(telecons_access_unit, frame_id);
    F(telecons_access_unit, codec);
    F(telecons_access_unit, keyframe);
    F(telecons_access_unit, data);
    F(telecons_access_unit, len);
    F(telecons_access_unit, width);
    F(telecons_access_unit, height);
    F(telecons_access_unit, format);
    F(telecons_access_unit, capture_us);
    F(telecons_access_unit, received_us);
    S(telecons_stage_stats);
    F(telecons_stage_stats, count);
    F(telecons_stage_stats, reserved);
    F(telecons_stage_stats, min_us);
    F(telecons_stage_stats, mean_us);
    F(telecons_stage_stats, p50_us);
    F(telecons_stage_stats, p95_us);
    F(telecons_stage_stats, p99_us);
    F(telecons_stage_stats, max_us);
    S(telecons_telemetry);
    F(telecons_telemetry, struct_size);
    F(telecons_telemetry, state);
    F(telecons_telemetry, end_reason);
    F(telecons_telemetry, flags);
    F(telecons_telemetry, format);
    F(telecons_telemetry, width);
    F(telecons_telemetry, height);
    F(telecons_telemetry, fps);
    F(telecons_telemetry, stage_count);
    F(telecons_telemetry, bitrate_bps);
    F(telecons_telemetry, pacing_bps);
    F(telecons_telemetry, rtt_us);
    F(telecons_telemetry, frames);
    F(telecons_telemetry, frames_lost);
    F(telecons_telemetry, keyframes);
    F(telecons_telemetry, refreshes);
    F(telecons_telemetry, freezes);
    F(telecons_telemetry, longest_gap_us);
    F(telecons_telemetry, retransmits);
    F(telecons_telemetry, parity_shards);
    F(telecons_telemetry, input_events);
    F(telecons_telemetry, path_changes);
    F(telecons_telemetry, reconnects);
    F(telecons_telemetry, stages);
    F(telecons_telemetry, audio);
    F(telecons_telemetry, audio_reserved);
    F(telecons_telemetry, audio_frames);
    F(telecons_telemetry, audio_packets);
    F(telecons_telemetry, audio_errors);
    F(telecons_telemetry, audio_played);
    F(telecons_telemetry, audio_underruns);
    F(telecons_telemetry, audio_concealed);
    F(telecons_telemetry, audio_late);
    F(telecons_telemetry, audio_buffer_us);
    F(telecons_telemetry, encoder_drops);
    S(telecons_event);
    F(telecons_event, struct_size);
    F(telecons_event, type);
    F(telecons_event, session);
    F(telecons_event, time_us);
    F(telecons_event, code);
    F(telecons_event, width);
    F(telecons_event, height);
    F(telecons_event, reserved);
    F(telecons_event, format);
    F(telecons_event, input);
    F(telecons_event, peer_id);
    F(telecons_event, peer_name);
    F(telecons_event, end_detail);
    F(telecons_event, end_detail_reserved);
    S(telecons_loopback_config);
    F(telecons_loopback_config, struct_size);
    F(telecons_loopback_config, profile);
    F(telecons_loopback_config, seed);

    K(TELECONS_ABI_MAJOR);
    K(TELECONS_ABI_MINOR);
    K(TELECONS_ABI_PATCH);
    K(TELECONS_ABI_VERSION);
    K(TELECONS_FEATURE_LOOPBACK);
    K(TELECONS_FEATURE_IROH);
    K(TELECONS_FEATURE_SYSTEM_BACKEND);
    K(TELECONS_FEATURE_MULTI_USER);
    K(TELECONS_FEATURE_DISPLAYS);
    K(TELECONS_FEATURE_WINDOWS);
    K(TELECONS_FEATURE_APP_BACKEND);
    K(TELECONS_FEATURE_APP_AUDIO);
    K(TELECONS_FEATURE_APP_HOST);
    K(TELECONS_WINDOW_PICK);
    K(TELECONS_OK);
    K(TELECONS_ERR_INVALID);
    K(TELECONS_ERR_UNSUPPORTED);
    K(TELECONS_ERR_NO_MEMORY);
    K(TELECONS_ERR_STATE);
    K(TELECONS_ERR_BUFFER_TOO_SMALL);
    K(TELECONS_ERR_TIMEOUT);
    K(TELECONS_ERR_TRANSPORT);
    K(TELECONS_ERR_REFUSED);
    K(TELECONS_ERR_BACKEND);
    K(TELECONS_ERR_IO);
    K(TELECONS_ERR_INTERNAL);
    K(TELECONS_BACKEND_SYNTHETIC);
    K(TELECONS_BACKEND_SYSTEM);
    K(TELECONS_BACKEND_APP);
    K(TELECONS_CODEC_H264);
    K(TELECONS_CODEC_HEVC);
    K(TELECONS_CODEC_AV1);
    K(TELECONS_CODEC_PASSTHROUGH);
    K(TELECONS_VIDEO_SHOWN);
    K(TELECONS_VIDEO_SKIPPED);
    K(TELECONS_VIDEO_FAILED);
    K(TELECONS_ENCODE_OK);
    K(TELECONS_ENCODE_DROPPED);
    K(TELECONS_ENCODE_FAILED);
    K(TELECONS_CODECS_H264);
    K(TELECONS_CODECS_HEVC);
    K(TELECONS_CODECS_AV1);
    K(TELECONS_CODECS_PASSTHROUGH);
    K(TELECONS_CHROMA_420);
    K(TELECONS_CHROMA_444);
    K(TELECONS_COLOR_SDR_BT709);
    K(TELECONS_COLOR_HDR10);
    K(TELECONS_RELAY_DISABLED);
    K(TELECONS_RELAY_DEFAULT);
    K(TELECONS_RELAY_CUSTOM);
    K(TELECONS_CLIPBOARD_OFF);
    K(TELECONS_CLIPBOARD_SYSTEM);
    K(TELECONS_CLIPBOARD_APP);
    K(TELECONS_INPUT_KEY);
    K(TELECONS_INPUT_BUTTON);
    K(TELECONS_INPUT_SCROLL);
    K(TELECONS_INPUT_MOVE_REL);
    K(TELECONS_INPUT_MOVE_ABS);
    K(TELECONS_INPUT_GAMEPAD);
    K(TELECONS_HOST_YUV444);
    K(TELECONS_HOST_TEN_BIT);
    K(TELECONS_HOST_NO_HDR);
    K(TELECONS_HOST_RATE_CONTROL);
    K(TELECONS_HOST_LOSS_POLICY);
    K(TELECONS_HOST_NO_AUDIO);
    K(TELECONS_HOST_APP_INPUT);
    K(TELECONS_HOST_REQUIRE_PAIRED);
    K(TELECONS_HOST_INSECURE_NO_PAIRING);
    K(TELECONS_HOST_FOCUS_WINDOW);
    K(TELECONS_HOST_TILES);
    K(TELECONS_HOST_GAME);
    K(TELECONS_PERM_INPUT);
    K(TELECONS_PERM_CLIPBOARD);
    K(TELECONS_PERM_ALL);
    K(TELECONS_PAIR_QR_AND_PIN);
    K(TELECONS_PAIR_QR_ONLY);
    K(TELECONS_PAIR_PIN_ONLY);
    K(TELECONS_CLIENT_NO_AUDIO);
    K(TELECONS_CLIENT_NO_OS_INPUT);
    K(TELECONS_CLIENT_FULLSCREEN);
    K(TELECONS_CLIENT_REQUIRE_PAIRED);
    K(TELECONS_CLIENT_INSECURE_NO_PAIRING);
    K(TELECONS_CLIENT_TILES);
    K(TELECONS_CLIENT_NO_GAMEPAD_CHORD);
    K(TELECONS_CLIENT_APP_AUDIO);
    K(TELECONS_GAMEPAD_PASSTHROUGH);
    K(TELECONS_GAMEPAD_MOUSE);
    K(TELECONS_STATE_CONNECTING);
    K(TELECONS_STATE_STREAMING);
    K(TELECONS_STATE_ENDED);
    K(TELECONS_END_NONE);
    K(TELECONS_END_CLOSED);
    K(TELECONS_END_PEER_CLOSED);
    K(TELECONS_END_TIMEOUT);
    K(TELECONS_END_TRANSPORT);
    K(TELECONS_END_FAILED);
    K(TELECONS_BYE_DONE);
    K(TELECONS_BYE_QUIT);
    K(TELECONS_BYE_ERROR);
    K(TELECONS_BYE_SOURCE_CLOSED);
    K(TELECONS_STAGE_CAPTURE);
    K(TELECONS_STAGE_ENCODE);
    K(TELECONS_STAGE_NETWORK);
    K(TELECONS_STAGE_DECODE);
    K(TELECONS_STAGE_PRESENT);
    K(TELECONS_STAGE_TOTAL);
    K(TELECONS_STAGE_INPUT);
    K(TELECONS_STAGE_MAX);
    K(TELECONS_TELEMETRY_RELAYED);
    K(TELECONS_TELEMETRY_CLOCK_SYNCED);
    K(TELECONS_TELEMETRY_STALLED);
    K(TELECONS_EVENT_SESSION_STARTED);
    K(TELECONS_EVENT_SESSION_ENDED);
    K(TELECONS_EVENT_FORMAT_CHANGED);
    K(TELECONS_EVENT_INPUT);
    K(TELECONS_EVENT_CLIPBOARD);
    K(TELECONS_EVENT_PATH_CHANGED);
    K(TELECONS_EVENT_PAIRED);
    K(TELECONS_EVENT_PAIR_FAILED);
    K(TELECONS_EVENT_PAIR_CLOSED);
    K(TELECONS_EVENT_INPUT_OWNER);
    K(TELECONS_EVENT_REFUSED);
    K(TELECONS_EVENT_GAMEPAD_MODE);
    K(TELECONS_PAIR_FAIL_BAD_PROOF);
    K(TELECONS_PAIR_FAIL_EXPIRED);
    K(TELECONS_PAIR_FAIL_OTHER);
    K(TELECONS_PROFILE_CLEAN);
    K(TELECONS_PROFILE_LAN);
    K(TELECONS_PROFILE_WAN);

    FN(telecons_version);
    FN(telecons_version_string);
    FN(telecons_features);
    FN(telecons_status_string);
    FN(telecons_last_error);
    FN(telecons_host_create);
    FN(telecons_host_destroy);
    FN(telecons_host_id);
    FN(telecons_host_listen);
    FN(telecons_host_ticket);
    FN(telecons_host_pair_begin);
    FN(telecons_host_pair_end);
    FN(telecons_host_set_permissions);
    FN(telecons_host_listen_loopback);
    FN(telecons_host_give_input);
    FN(telecons_host_displays);
    FN(telecons_host_windows);
    FN(telecons_host_submit_frame);
    FN(telecons_host_submit_audio);
    FN(telecons_client_create);
    FN(telecons_client_destroy);
    FN(telecons_client_id);
    FN(telecons_client_connect);
    FN(telecons_client_pair);
    FN(telecons_client_paired_hosts);
    FN(telecons_client_forget_host);
    FN(telecons_client_connect_loopback);
    FN(telecons_session_state);
    FN(telecons_session_close);
    FN(telecons_session_read_audio);
    FN(telecons_session_release);
    FN(telecons_session_send_input);
    FN(telecons_session_request_input);
    FN(telecons_session_set_gamepad_mode);
    FN(telecons_session_gamepad_mode);
    FN(telecons_session_pointer);
    FN(telecons_session_clipboard_set);
    FN(telecons_session_clipboard_get);
    FN(telecons_session_format);
    FN(telecons_session_telemetry);
    FN(telecons_host_poll_event);
    FN(telecons_client_poll_event);
    FN(telecons_loopback_create);
    FN(telecons_loopback_destroy);
    FN(telecons_loopback_advance);
    FN(telecons_loopback_now);

}

static char *readAll(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    static char buf[1 << 16];
    *len = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[*len] = 0;
    return buf;
}

int main(int argc, char **argv) {
    if (sizeof(void *) != 8) {
        printf("abi-dump: the frozen dump is for 64-bit targets; skipped\n");
        return 0;
    }
    dump();
    if (argc == 3 && strcmp(argv[1], "--write") == 0) {
        FILE *f = fopen(argv[2], "wb");
        if (!f || fwrite(out, 1, used, f) != used) {
            fprintf(stderr, "abi-dump: cannot write %s\n", argv[2]);
            return 1;
        }
        fclose(f);
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "--check") == 0) {
        size_t len = 0;
        const char *want = readAll(argv[2], &len);
        if (!want) {
            fprintf(stderr, "abi-dump: cannot read %s\n", argv[2]);
            return 1;
        }
        if (len == used && memcmp(want, out, used) == 0) {
            printf("abi-dump: matches %s\n", argv[2]);
            return 0;
        }
        /* Show the first line that differs. */
        size_t i = 0, line = 1, start = 0;
        while (i < len && i < used && want[i] == out[i]) {
            if (out[i] == '\n') line++, start = i + 1;
            i++;
        }
        const char *a = want + start, *b = out + start;
        fprintf(stderr, "abi-dump: the ABI differs from %s at line %zu\n  frozen: %.*s\n  build:  %.*s\n",
                argv[2], line, (int)strcspn(a, "\n"), a, (int)strcspn(b, "\n"), b);
        fprintf(stderr, "A 1.x change may only add at the end; if this change is meant, regenerate with\n  zig build abi-dump -- --write abi/abi-v1.txt\n");
        return 1;
    }
    fwrite(out, 1, used, stdout);
    return 0;
}
