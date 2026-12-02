/* Virtual gamepads through the ViGEmBus driver (https://github.com/nefarius/ViGEmBus).
 *
 * ViGEmBus is a signed kernel bus driver the user installs once; it is not shipped with
 * telecons. This file speaks its IOCTL protocol directly (the XUSB and DS4 subsets)
 * instead of linking the C++ ViGEmClient library. The IOCTL codes and request layouts
 * follow ViGEmClient's include/ViGEm/km/BusShared.h and Common.h:
 *   MIT License, Copyright (c) 2016-2019 Nefarius Software Solutions e.U. and Contributors.
 *
 * Pads show up as wired Xbox 360 controllers (045E:028E), which XInput, DirectInput,
 * Windows.Gaming.Input and SDL all read. Where the Xbox 360 pad cannot install (Windows
 * Server has no xusb22 driver) they fall back to DualShock 4 pads (054C:05C4), which are
 * plain HID devices.
 *
 * The bus is a kernel driver and can stall: a pad whose driver fails to install can leave
 * an IOCTL pending for good. So every IOCTL here has a deadline, and the host talks to the
 * bus only from its own worker thread (msw_pads below), never from the thread that
 * captures, encodes and sends. */
#include "msw_internal.h"
#include "host_win.h"

#include <setupapi.h>
#include <string.h>
#include <winioctl.h>

/* {96E42B22-F5E9-42F8-B043-ED0F932F014F} */
static const GUID kVigemBusInterface = {0x96E42B22, 0xF5E9, 0x42F8, {0xB0, 0x43, 0xED, 0x0F, 0x93, 0x2F, 0x01, 0x4F}};

#define VIGEM_COMMON_VERSION 0x0001
#define VIGEM_IOCTL_BASE 0x801
#define VIGEM_W(i) CTL_CODE(FILE_DEVICE_BUS_EXTENDER, VIGEM_IOCTL_BASE + (i), METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_VIGEM_PLUGIN_TARGET VIGEM_W(0x000)
#define IOCTL_VIGEM_UNPLUG_TARGET VIGEM_W(0x001)
#define IOCTL_VIGEM_CHECK_VERSION VIGEM_W(0x002)
#define IOCTL_VIGEM_WAIT_DEVICE_READY VIGEM_W(0x003)
#define IOCTL_XUSB_SUBMIT_REPORT VIGEM_W(0x201)
#define IOCTL_DS4_SUBMIT_REPORT VIGEM_W(0x202)

/* The bus numbers its children 1..VIGEM_TARGETS_MAX; a free number is found by trying. */
#define VIGEM_TARGETS_MAX 16

/* Deadlines, in ms. A healthy bus answers in well under a millisecond; WAIT_DEVICE_READY
 * covers the pad's driver installing, which takes seconds the first time on a machine. */
#define VIGEM_IOCTL_MS 2000
#define VIGEM_READY_MS 15000
#define VIGEM_REPORT_MS 500
/* After a deadline passes the request is cancelled; how long to wait for the cancel. */
#define VIGEM_CANCEL_MS 1000

typedef struct {
    ULONG Size, SerialNo;
    ULONG TargetType; /* VIGEM_TARGET_TYPE: MSW_PAD_XBOX360 or MSW_PAD_DS4 */
    USHORT VendorId, ProductId;
} vigem_plugin;

typedef struct {
    ULONG Size, SerialNo;
} vigem_serial; /* VIGEM_UNPLUG_TARGET, VIGEM_WAIT_DEVICE_READY */

typedef struct {
    ULONG Size, Version;
} vigem_check_version;

typedef struct {
    USHORT wButtons;
    BYTE bLeftTrigger, bRightTrigger;
    SHORT sThumbLX, sThumbLY, sThumbRX, sThumbRY;
} xusb_report;

typedef struct {
    ULONG Size, SerialNo;
    xusb_report Report;
} xusb_submit_report;

typedef struct {
    BYTE bThumbLX, bThumbLY, bThumbRX, bThumbRY; /* 0..255, 0x80 centered, Y down */
    USHORT wButtons;                             /* d-pad hat in the low 4 bits */
    BYTE bSpecial;                               /* PS, touchpad click */
    BYTE bTriggerL, bTriggerR;
} ds4_report;

typedef struct {
    ULONG Size, SerialNo;
    ds4_report Report;
} ds4_submit_report;

_Static_assert(sizeof(vigem_plugin) == 16, "VIGEM_PLUGIN_TARGET layout");
_Static_assert(sizeof(xusb_submit_report) == 20, "XUSB_SUBMIT_REPORT layout");
_Static_assert(sizeof(ds4_report) == 10, "DS4_REPORT layout");
_Static_assert(sizeof(ds4_submit_report) == 20, "DS4_SUBMIT_REPORT layout");

struct msw_vigem {
    HANDLE bus;
    HANDLE event; /* manual reset, for the overlapped IOCTLs; the bus handle is opened overlapped */
    /* On the heap, not the stack: a request the bus never finishes still owns it. */
    OVERLAPPED ov;
    /* A request outlived its deadline and its cancel: the bus still owns `ov`, so nothing
     * more goes to it and the handle is never closed or freed. */
    BOOL wedged;
};

/* One IOCTL, waited for at most `ms`. FALSE with GetLastError() set on failure, and
 * ERROR_TIMEOUT when the bus did not answer in time. */
static BOOL vigem_ioctl(msw_vigem *v, DWORD code, void *in, DWORD in_len, DWORD ms) {
    if (v->wedged) {
        SetLastError(ERROR_TIMEOUT);
        return FALSE;
    }
    memset(&v->ov, 0, sizeof(v->ov));
    v->ov.hEvent = v->event;
    DWORD n = 0;
    if (DeviceIoControl(v->bus, code, in, in_len, NULL, 0, &n, &v->ov)) return TRUE;
    if (GetLastError() != ERROR_IO_PENDING) return FALSE;
    if (WaitForSingleObject(v->event, ms) != WAIT_OBJECT_0) {
        CancelIoEx(v->bus, &v->ov);
        if (WaitForSingleObject(v->event, VIGEM_CANCEL_MS) != WAIT_OBJECT_0) v->wedged = TRUE;
        SetLastError(ERROR_TIMEOUT);
        return FALSE;
    }
    return GetOverlappedResult(v->bus, &v->ov, &n, FALSE);
}

static HRESULT last_hr(void) {
    DWORD e = GetLastError();
    return e ? HRESULT_FROM_WIN32(e) : E_FAIL;
}

msw_hr msw_vigem_open(msw_vigem **out) {
    *out = NULL;
    HDEVINFO set = SetupDiGetClassDevsW(&kVigemBusInterface, NULL, NULL, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (set == INVALID_HANDLE_VALUE) return last_hr();
    msw_vigem *v = calloc(1, sizeof(*v));
    if (!v) {
        SetupDiDestroyDeviceInfoList(set);
        return E_OUTOFMEMORY;
    }
    v->bus = INVALID_HANDLE_VALUE;
    v->event = CreateEventW(NULL, TRUE, FALSE, NULL);
    HRESULT hr = v->event ? MSW_E_VIGEM_NOT_INSTALLED : last_hr();
    SP_DEVICE_INTERFACE_DATA iface = {.cbSize = sizeof(iface)};
    for (DWORD i = 0; v->event && !v->wedged && SetupDiEnumDeviceInterfaces(set, NULL, &kVigemBusInterface, i, &iface); i++) {
        DWORD need = 0;
        SetupDiGetDeviceInterfaceDetailW(set, &iface, NULL, 0, &need, NULL);
        SP_DEVICE_INTERFACE_DETAIL_DATA_W *detail = need ? malloc(need) : NULL;
        if (!detail) continue;
        detail->cbSize = sizeof(*detail);
        if (SetupDiGetDeviceInterfaceDetailW(set, &iface, detail, need, &need, NULL)) {
            v->bus = CreateFileW(detail->DevicePath, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                                 OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_NO_BUFFERING | FILE_FLAG_WRITE_THROUGH | FILE_FLAG_OVERLAPPED,
                                 NULL);
        }
        free(detail);
        if (v->bus == INVALID_HANDLE_VALUE) {
            hr = last_hr();
            continue;
        }
        vigem_check_version cv = {.Size = sizeof(cv), .Version = VIGEM_COMMON_VERSION};
        if (vigem_ioctl(v, IOCTL_VIGEM_CHECK_VERSION, &cv, sizeof(cv), VIGEM_IOCTL_MS)) {
            hr = S_OK;
            break;
        }
        hr = GetLastError() == ERROR_TIMEOUT ? MSW_E_VIGEM_TIMEOUT : MSW_E_VIGEM_VERSION;
        if (v->wedged) break;
        CloseHandle(v->bus);
        v->bus = INVALID_HANDLE_VALUE;
    }
    SetupDiDestroyDeviceInfoList(set);
    if (FAILED(hr)) {
        msw_vigem_close(v);
        return hr;
    }
    *out = v;
    return S_OK;
}

void msw_vigem_close(msw_vigem *v) {
    if (!v) return;
    if (v->wedged) return; /* the bus still owns v->ov: leak it rather than free it under the driver */
    /* Closing the bus handle unplugs every pad this handle plugged in. */
    if (v->bus != INVALID_HANDLE_VALUE) CloseHandle(v->bus);
    if (v->event) CloseHandle(v->event);
    free(v);
}

msw_hr msw_vigem_plug(msw_vigem *v, int type, uint32_t *serial) {
    *serial = 0;
    USHORT vid = type == MSW_PAD_DS4 ? 0x054C : 0x045E;
    USHORT pid = type == MSW_PAD_DS4 ? 0x05C4 : 0x028E;
    HRESULT hr = HRESULT_FROM_WIN32(ERROR_NO_MORE_ITEMS);
    for (ULONG s = 1; s <= VIGEM_TARGETS_MAX; s++) {
        vigem_plugin p = {.Size = sizeof(p), .SerialNo = s, .TargetType = (ULONG)type, .VendorId = vid, .ProductId = pid};
        if (!vigem_ioctl(v, IOCTL_VIGEM_PLUGIN_TARGET, &p, sizeof(p), VIGEM_IOCTL_MS)) {
            if (GetLastError() == ERROR_TIMEOUT) return MSW_E_VIGEM_TIMEOUT;
            continue; /* serial taken: try the next */
        }
        /* Bus v1.17+ holds this until the pad accepts reports; older buses reject it. */
        vigem_serial w = {.Size = sizeof(w), .SerialNo = s};
        if (vigem_ioctl(v, IOCTL_VIGEM_WAIT_DEVICE_READY, &w, sizeof(w), VIGEM_READY_MS) || GetLastError() == ERROR_INVALID_PARAMETER) {
            *serial = s;
            return S_OK;
        }
        hr = GetLastError() == ERROR_TIMEOUT ? MSW_E_VIGEM_TIMEOUT : last_hr();
        msw_vigem_unplug(v, s);
        break;
    }
    return hr;
}

msw_hr msw_vigem_unplug(msw_vigem *v, uint32_t serial) {
    vigem_serial u = {.Size = sizeof(u), .SerialNo = serial};
    if (vigem_ioctl(v, IOCTL_VIGEM_UNPLUG_TARGET, &u, sizeof(u), VIGEM_IOCTL_MS)) return S_OK;
    return GetLastError() == ERROR_TIMEOUT ? MSW_E_VIGEM_TIMEOUT : last_hr();
}

/* -32768..32767 to 0..255, 0x80 centered; `flip` for the DS4's downward Y. */
static BYTE ds4_axis(SHORT a, BOOL flip) {
    int b = (a >> 8) + 128;
    return (BYTE)(flip ? 255 - b : b);
}

/* An XInput report as a DS4 one: face buttons by position, Back/Start as Share/Options,
 * Guide as PS, the d-pad as the hat. */
static ds4_report ds4_from_xusb(const msw_xusb_report *r) {
    /* Hat by (up, down, left, right): 0 = N clockwise to 7 = NW, 8 = released. */
    static const BYTE hat[16] = {8, 0, 4, 8, 6, 7, 5, 6, 2, 1, 3, 2, 8, 0, 4, 8};
    uint16_t b = r->buttons;
    ds4_report d = {0};
    d.bThumbLX = ds4_axis(r->lx, FALSE);
    d.bThumbLY = ds4_axis(r->ly, TRUE);
    d.bThumbRX = ds4_axis(r->rx, FALSE);
    d.bThumbRY = ds4_axis(r->ry, TRUE);
    USHORT w = hat[(b & 0x1 ? 1 : 0) | (b & 0x2 ? 2 : 0) | (b & 0x4 ? 4 : 0) | (b & 0x8 ? 8 : 0)];
    if (b & 0x4000) w |= 1 << 4;      /* X: square */
    if (b & 0x1000) w |= 1 << 5;      /* A: cross */
    if (b & 0x2000) w |= 1 << 6;      /* B: circle */
    if (b & 0x8000) w |= 1 << 7;      /* Y: triangle */
    if (b & 0x0100) w |= 1 << 8;      /* LB: L1 */
    if (b & 0x0200) w |= 1 << 9;      /* RB: R1 */
    if (r->left_trigger) w |= 1 << 10;  /* L2 */
    if (r->right_trigger) w |= 1 << 11; /* R2 */
    if (b & 0x0020) w |= 1 << 12;     /* Back: share */
    if (b & 0x0010) w |= 1 << 13;     /* Start: options */
    if (b & 0x0040) w |= 1 << 14;     /* L3 */
    if (b & 0x0080) w |= 1 << 15;     /* R3 */
    d.wButtons = w;
    d.bSpecial = (b & 0x0400) ? 1 : 0; /* Guide: PS */
    d.bTriggerL = r->left_trigger;
    d.bTriggerR = r->right_trigger;
    return d;
}

msw_hr msw_vigem_update(msw_vigem *v, int type, uint32_t serial, const msw_xusb_report *r) {
    BOOL ok;
    if (type == MSW_PAD_DS4) {
        ds4_submit_report x = {.Size = sizeof(x), .SerialNo = serial, .Report = ds4_from_xusb(r)};
        ok = vigem_ioctl(v, IOCTL_DS4_SUBMIT_REPORT, &x, sizeof(x), VIGEM_REPORT_MS);
    } else {
        xusb_submit_report x = {.Size = sizeof(x), .SerialNo = serial};
        x.Report.wButtons = r->buttons;
        x.Report.bLeftTrigger = r->left_trigger;
        x.Report.bRightTrigger = r->right_trigger;
        x.Report.sThumbLX = r->lx;
        x.Report.sThumbLY = r->ly;
        x.Report.sThumbRX = r->rx;
        x.Report.sThumbRY = r->ry;
        ok = vigem_ioctl(v, IOCTL_XUSB_SUBMIT_REPORT, &x, sizeof(x), VIGEM_REPORT_MS);
    }
    if (ok) return S_OK;
    return GetLastError() == ERROR_TIMEOUT ? MSW_E_VIGEM_TIMEOUT : last_hr();
}

/* ---- The pad worker ---------------------------------------------------------- */

#define PADS_SLOTS 16
#define PADS_EVENTS 32
/* How long a failed bus open is remembered before a connect tries again, so installing
 * the driver mid-session works. */
#define PADS_REOPEN_MS 10000
/* How long msw_pads_destroy waits for the worker. */
#define PADS_JOIN_MS 5000

struct msw_pads {
    HANDLE thread;
    HANDLE wake; /* auto reset */
    CRITICAL_SECTION lock;
    /* Under `lock`: what the host wants, and what the worker reports back. */
    BOOL stop;
    BOOL want[PADS_SLOTS];
    msw_xusb_report want_r[PADS_SLOTS];
    int type_now[PADS_SLOTS]; /* MSW_PAD_* plugged in, or -1 */
    msw_pads_event events[PADS_EVENTS];
    unsigned ev_head, ev_len;
    /* The worker's own. */
    msw_vigem *bus;
    ULONGLONG open_failed_at; /* 0: never */
    int type;                 /* MSW_PAD_* once one plugged in, else -1 */
    BOOL disabled;
    uint32_t serial[PADS_SLOTS];
    msw_xusb_report last[PADS_SLOTS];
};

static void pads_emit(msw_pads *p, int kind, uint32_t slot, int type, msw_hr hr) {
    EnterCriticalSection(&p->lock);
    if (p->ev_len == PADS_EVENTS) { /* full: drop the oldest */
        p->ev_head = (p->ev_head + 1) % PADS_EVENTS;
        p->ev_len--;
    }
    p->events[(p->ev_head + p->ev_len++) % PADS_EVENTS] = (msw_pads_event){.kind = kind, .slot = slot, .type = type, .hr = hr};
    LeaveCriticalSection(&p->lock);
}

static void pads_set_now(msw_pads *p, uint32_t slot, int type) {
    EnterCriticalSection(&p->lock);
    p->type_now[slot] = type;
    LeaveCriticalSection(&p->lock);
}

/* Gives up on virtual pads for the rest of the session: closes the bus (which unplugs
 * every pad) unless it is wedged, and ignores pad input from here on. */
static void pads_disable(msw_pads *p, int type, msw_hr hr) {
    p->disabled = TRUE;
    msw_vigem_close(p->bus); /* leaks a wedged bus instead of touching it */
    p->bus = NULL;
    for (uint32_t i = 0; i < PADS_SLOTS; i++) {
        p->serial[i] = 0;
        pads_set_now(p, i, -1);
    }
    pads_emit(p, MSW_PADS_EV_DISABLED, 0, type, hr);
}

static BOOL pads_open(msw_pads *p) {
    if (p->bus) return TRUE;
    ULONGLONG now = GetTickCount64();
    if (p->open_failed_at && now - p->open_failed_at < PADS_REOPEN_MS) return FALSE;
    msw_hr hr = msw_vigem_open(&p->bus);
    if (FAILED(hr)) {
        p->bus = NULL;
        if (hr == MSW_E_VIGEM_TIMEOUT) {
            pads_disable(p, -1, hr);
            return FALSE;
        }
        /* One event per failure streak: the host logs it once. */
        if (!p->open_failed_at) pads_emit(p, MSW_PADS_EV_OPEN_FAILED, 0, -1, hr);
        p->open_failed_at = now ? now : 1;
        return FALSE;
    }
    p->open_failed_at = 0;
    pads_emit(p, MSW_PADS_EV_OPENED, 0, -1, S_OK);
    return TRUE;
}

/* Plugs in a pad for `slot`: the type that worked before, else Xbox 360 then DS4. */
static void pads_plug(msw_pads *p, uint32_t slot) {
    if (!pads_open(p)) return;
    int type = p->type < 0 ? MSW_PAD_XBOX360 : p->type;
    uint32_t serial = 0;
    msw_hr hr = msw_vigem_plug(p->bus, type, &serial);
    if (FAILED(hr) && p->type < 0 && hr != MSW_E_VIGEM_TIMEOUT) {
        pads_emit(p, MSW_PADS_EV_FALLBACK, slot, MSW_PAD_XBOX360, hr);
        type = MSW_PAD_DS4;
        hr = msw_vigem_plug(p->bus, type, &serial);
    }
    if (FAILED(hr)) {
        pads_disable(p, type, hr);
        return;
    }
    p->type = type;
    p->serial[slot] = serial;
    memset(&p->last[slot], 0, sizeof(p->last[slot])); /* a new pad starts at rest */
    pads_set_now(p, slot, type);
    pads_emit(p, MSW_PADS_EV_CONNECTED, slot, type, S_OK);
}

static void pads_unplug(msw_pads *p, uint32_t slot) {
    if (!p->serial[slot]) return;
    msw_hr hr = msw_vigem_unplug(p->bus, p->serial[slot]);
    p->serial[slot] = 0;
    pads_set_now(p, slot, -1);
    if (hr == MSW_E_VIGEM_TIMEOUT) {
        pads_disable(p, p->type, hr);
        return;
    }
    pads_emit(p, MSW_PADS_EV_DISCONNECTED, slot, p->type, S_OK);
}

static DWORD WINAPI pads_thread(void *arg) {
    msw_pads *p = arg;
    BOOL want[PADS_SLOTS];
    msw_xusb_report r[PADS_SLOTS];
    for (;;) {
        WaitForSingleObject(p->wake, INFINITE);
        EnterCriticalSection(&p->lock);
        BOOL stop = p->stop;
        memcpy(want, p->want, sizeof(want));
        memcpy(r, p->want_r, sizeof(r));
        LeaveCriticalSection(&p->lock);
        if (stop) break;
        for (uint32_t i = 0; i < PADS_SLOTS && !p->disabled; i++) {
            if (!want[i]) {
                pads_unplug(p, i);
                continue;
            }
            if (!p->serial[i]) pads_plug(p, i);
            if (p->disabled || !p->serial[i] || !memcmp(&r[i], &p->last[i], sizeof(r[i]))) continue;
            msw_hr hr = msw_vigem_update(p->bus, p->type, p->serial[i], &r[i]);
            if (hr == MSW_E_VIGEM_TIMEOUT) {
                pads_disable(p, p->type, hr);
            } else if (FAILED(hr)) {
                /* The pad went away under us (removed in Device Manager): plug in a new one next time. */
                pads_emit(p, MSW_PADS_EV_REFUSED, i, p->type, hr);
                msw_vigem_unplug(p->bus, p->serial[i]);
                p->serial[i] = 0;
                pads_set_now(p, i, -1);
            } else {
                p->last[i] = r[i];
            }
        }
    }
    msw_vigem_close(p->bus); /* unplugs every pad; leaks a wedged bus */
    p->bus = NULL;
    return 0;
}

msw_hr msw_pads_create(msw_pads **out) {
    *out = NULL;
    msw_pads *p = calloc(1, sizeof(*p));
    if (!p) return E_OUTOFMEMORY;
    InitializeCriticalSection(&p->lock);
    p->type = -1;
    for (uint32_t i = 0; i < PADS_SLOTS; i++) p->type_now[i] = -1;
    p->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (p->wake) p->thread = CreateThread(NULL, 0, pads_thread, p, 0, NULL);
    if (!p->thread) {
        msw_hr hr = last_hr();
        if (p->wake) CloseHandle(p->wake);
        DeleteCriticalSection(&p->lock);
        free(p);
        return hr;
    }
    *out = p;
    return S_OK;
}

void msw_pads_destroy(msw_pads *p) {
    if (!p) return;
    EnterCriticalSection(&p->lock);
    p->stop = TRUE;
    LeaveCriticalSection(&p->lock);
    SetEvent(p->wake);
    if (WaitForSingleObject(p->thread, PADS_JOIN_MS) != WAIT_OBJECT_0) {
        /* The worker is stuck inside the driver: leave it and its state be. */
        return;
    }
    CloseHandle(p->thread);
    CloseHandle(p->wake);
    DeleteCriticalSection(&p->lock);
    free(p);
}

void msw_pads_set(msw_pads *p, uint32_t slot, const msw_xusb_report *r) {
    if (slot >= PADS_SLOTS) return;
    EnterCriticalSection(&p->lock);
    p->want[slot] = r != NULL;
    if (r) p->want_r[slot] = *r;
    LeaveCriticalSection(&p->lock);
    SetEvent(p->wake);
}

int msw_pads_poll_event(msw_pads *p, msw_pads_event *ev) {
    EnterCriticalSection(&p->lock);
    int got = p->ev_len > 0;
    if (got) {
        *ev = p->events[p->ev_head];
        p->ev_head = (p->ev_head + 1) % PADS_EVENTS;
        p->ev_len--;
    }
    LeaveCriticalSection(&p->lock);
    return got;
}

int msw_pads_type(msw_pads *p, uint32_t slot) {
    if (slot >= PADS_SLOTS) return -1;
    EnterCriticalSection(&p->lock);
    int t = p->type_now[slot];
    LeaveCriticalSection(&p->lock);
    return t;
}
