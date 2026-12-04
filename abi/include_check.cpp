// The header compiles as C++17 (extern "C", no C-only constructs), and every function
// has its frozen 1.0 signature: a change to a parameter or return type fails to compile.
// Keep it complete: abi/header_test.zig fails when a function is missing here.
#include <telecons.h>

#include <cstdio>
#include <type_traits>

#define SIG(name, ret, args) \
    static_assert(std::is_same<decltype(&name), ret(*) args>::value, #name " changed signature")

SIG(telecons_version, uint32_t, (void));
SIG(telecons_version_string, const char*, (void));
SIG(telecons_features, uint32_t, (void));
SIG(telecons_status_string, const char*, (telecons_status));
SIG(telecons_last_error, telecons_status, (char*, size_t, size_t*));
SIG(telecons_host_create, telecons_status, (const telecons_host_config*, telecons_host**));
SIG(telecons_host_destroy, void, (telecons_host*));
SIG(telecons_host_id, telecons_status, (telecons_host*, char*, size_t, size_t*));
SIG(telecons_host_listen, telecons_status, (telecons_host*));
SIG(telecons_host_ticket, telecons_status, (telecons_host*, char*, size_t, size_t*));
SIG(telecons_host_pair_begin, telecons_status, (telecons_host*, const telecons_pair_config*, telecons_pair_info*));
SIG(telecons_host_pair_end, telecons_status, (telecons_host*));
SIG(telecons_host_set_permissions, telecons_status, (telecons_host*, const char*, uint32_t));
SIG(telecons_host_listen_loopback, telecons_status, (telecons_host*, telecons_loopback*, telecons_session**));
SIG(telecons_host_give_input, telecons_status, (telecons_host*, telecons_session*));
SIG(telecons_host_displays, telecons_status, (telecons_host*, telecons_display_info*, size_t, size_t*));
SIG(telecons_host_windows, telecons_status, (telecons_host*, telecons_window_info*, size_t, size_t*));
SIG(telecons_host_submit_frame, telecons_status, (telecons_host*, const telecons_app_image*));
SIG(telecons_host_submit_audio, telecons_status, (telecons_host*, const float*, size_t));
SIG(telecons_client_create, telecons_status, (const telecons_client_config*, telecons_client**));
SIG(telecons_client_destroy, void, (telecons_client*));
SIG(telecons_client_id, telecons_status, (telecons_client*, char*, size_t, size_t*));
SIG(telecons_client_connect, telecons_status, (telecons_client*, const char*, uint32_t, telecons_session**));
SIG(telecons_client_pair, telecons_status, (telecons_client*, const char*, const char*));
SIG(telecons_client_paired_hosts, telecons_status, (telecons_client*, telecons_paired_host*, size_t, size_t*));
SIG(telecons_client_forget_host, telecons_status, (telecons_client*, const char*));
SIG(telecons_client_connect_loopback, telecons_status, (telecons_client*, telecons_loopback*, telecons_session**));
SIG(telecons_session_state, int32_t, (telecons_session*));
SIG(telecons_session_close, telecons_status, (telecons_session*));
SIG(telecons_session_read_audio, size_t, (telecons_session*, float*, size_t));
SIG(telecons_session_release, void, (telecons_session*));
SIG(telecons_session_send_input, telecons_status, (telecons_session*, const telecons_input*));
SIG(telecons_session_request_input, telecons_status, (telecons_session*));
SIG(telecons_session_set_gamepad_mode, telecons_status, (telecons_session*, uint32_t));
SIG(telecons_session_gamepad_mode, int32_t, (telecons_session*));
SIG(telecons_session_pointer, telecons_status, (telecons_session*, int32_t*, int32_t*, uint32_t*));
SIG(telecons_session_clipboard_set, telecons_status, (telecons_session*, const char*, size_t));
SIG(telecons_session_clipboard_get, telecons_status, (telecons_session*, char*, size_t, size_t*));
SIG(telecons_session_format, telecons_status, (telecons_session*, telecons_video_format*, uint32_t*, uint32_t*));
SIG(telecons_session_telemetry, telecons_status, (telecons_session*, telecons_telemetry*));
SIG(telecons_host_poll_event, int32_t, (telecons_host*, telecons_event*, uint32_t));
SIG(telecons_client_poll_event, int32_t, (telecons_client*, telecons_event*, uint32_t));
SIG(telecons_loopback_create, telecons_status, (const telecons_loopback_config*, telecons_loopback**));
SIG(telecons_loopback_destroy, void, (telecons_loopback*));
SIG(telecons_loopback_advance, telecons_status, (telecons_loopback*, int64_t));
SIG(telecons_loopback_now, int64_t, (telecons_loopback*));

static_assert(sizeof(telecons_video_format) == 16, "telecons_video_format is frozen");
static_assert(sizeof(telecons_input) == 48, "telecons_input is frozen");
static_assert(sizeof(telecons_stage_stats) == 56, "telecons_stage_stats is frozen");
static_assert(std::is_trivially_copyable<telecons_event>::value, "events are plain data");

int main() {
    // Linked against the library: the C++ caller can call it.
    telecons_host_config cfg{};
    cfg.struct_size = sizeof cfg;
    cfg.state_dir = "";
    telecons_host *h = nullptr;
    if (telecons_host_create(&cfg, &h) != TELECONS_OK || telecons_version() != TELECONS_ABI_VERSION) {
        std::fprintf(stderr, "abi include check: the library does not work from C++\n");
        return 1;
    }
    telecons_host_destroy(h);
    std::printf("abi include check: ok (%s)\n", telecons_version_string());
    return 0;
}
