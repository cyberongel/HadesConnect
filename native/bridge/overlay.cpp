// overlay.cpp - native Win32 overlay window for HadesConnect (beta 1.1).
// A topmost layered tool window on its own thread. GDI-drawn (no ImGui dependency).
// Thread model: the window/UI state is touched only by the overlay thread; status and
// config cross threads under g_mu; UI commands cross back through g_queue.
#include "overlay.h"
#include "bridge_paths.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

enum : UINT {
    WM_APP_CONFIG = WM_APP + 1,
    WM_APP_SHOW = WM_APP + 2,
    WM_APP_REFRESH = WM_APP + 3,
};

struct Status {
    std::wstring state = L"idle";
    std::wstring role = L"off";
    int players = 0;
    double rttMs = -1.0;
    bool rttValid = false;
    std::wstring remote;
    std::wstring logLine;
    int localPort = 0;
};

struct Config {
    std::wstring host = L"127.0.0.1";
    int port = 27015;
    std::wstring name = L"player";
};

std::mutex g_mu;
Status g_status;
Config g_cfg;
std::deque<OverlayCommand> g_queue;

std::mutex g_lifeMu;
std::condition_variable g_lifeCv;
std::thread g_thread;
HWND g_hwnd = nullptr;
bool g_ready = false;
std::atomic<bool> g_running{false};
std::atomic<bool> g_visible{false};
int g_pendingDpi = 96;

std::wstring fromUtf8(const std::string &s) {
    if (s.empty())
        return std::wstring();
    int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (len <= 0)
        return std::wstring(s.begin(), s.end());
    std::wstring out(static_cast<size_t>(len), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &out[0], len);
    return out;
}

std::string toUtf8(const std::wstring &s) {
    if (s.empty())
        return std::string();
    int len = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0, nullptr, nullptr);
    if (len <= 0)
        return std::string();
    std::string out(static_cast<size_t>(len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &out[0], len, nullptr, nullptr);
    return out;
}

std::wstring trimWs(const std::wstring &s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == L' ' || s[a] == L'\t' || s[a] == L'\r' || s[a] == L'\n'))
        ++a;
    while (b > a && (s[b - 1] == L' ' || s[b - 1] == L'\t' || s[b - 1] == L'\r' || s[b - 1] == L'\n'))
        --b;
    return s.substr(a, b - a);
}

// ---------------------------------------------------------------- UI-thread state

struct WinState {
    HWND hwnd = nullptr;
    int dpi = 96;
    HFONT fTitle = nullptr;
    HFONT fSmall = nullptr;
    HFONT fBig = nullptr;
    HFONT fBtn = nullptr;
    HFONT fInput = nullptr;
    std::wstring hostEdit;
    std::wstring portEdit;
    int activeField = 0; // 0 none, 1 host, 2 port
    bool caretOn = true;
    int hover = -1;
    int pressed = -1;
    bool tracking = false;
    bool minimized = false;
};
WinState g_win;

int Sc(int v) { return MulDiv(v, g_win.dpi, 96); }

const COLORREF COL_BG = RGB(20, 22, 28);
const COLORREF COL_PANEL = RGB(32, 36, 46);
const COLORREF COL_BORDER = RGB(58, 64, 80);
const COLORREF COL_ACCENT = RGB(224, 164, 88);
const COLORREF COL_TEXT = RGB(232, 230, 225);
const COLORREF COL_MUTED = RGB(150, 156, 168);
const COLORREF COL_OK = RGB(111, 207, 151);
const COLORREF COL_WARN = RGB(235, 183, 87);
const COLORREF COL_ERR = RGB(235, 87, 87);
const COLORREF COL_BTN = RGB(44, 50, 64);
const COLORREF COL_BTN_HOVER = RGB(62, 70, 88);
const COLORREF COL_BTN_DOWN = RGB(36, 40, 52);
const COLORREF COL_FIELD = RGB(24, 27, 35);
const COLORREF COL_FIELD_ACTIVE = RGB(30, 34, 44);

const int L_W = 430;
const int L_H = 252;
const int TITLE_H = 32;

RECT btnRect(int i) {
    int x = 14 + i * 102;
    RECT r = {Sc(x), Sc(156), Sc(x + 94), Sc(188)};
    return r;
}
RECT hostRect() {
    RECT r = {Sc(50), Sc(116), Sc(286), Sc(146)};
    return r;
}
RECT portRect() {
    RECT r = {Sc(330), Sc(116), Sc(416), Sc(146)};
    return r;
}
// Title-bar buttons: i=0 minimize/collapse, i=1 close (hide; F8 reopens).
RECT titleBtnRect(int i) {
    int x = (i == 0) ? (L_W - 14 - 24 - 4 - 24) : (L_W - 14 - 24);
    RECT r = {Sc(x), Sc(5), Sc(x + 24), Sc(27)};
    return r;
}
RECT panelRect() {
    RECT r = {Sc(10), Sc(36), Sc(420), Sc(108)};
    return r;
}

const wchar_t *kBtnLabels[4] = {L"开房", L"加入", L"断开", L"隐藏"};

void fillRound(HDC dc, RECT r, int radius, COLORREF fill, COLORREF border, int borderW) {
    HBRUSH br = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, borderW, border);
    HGDIOBJ ob = SelectObject(dc, br);
    HGDIOBJ op = SelectObject(dc, pen);
    RoundRect(dc, r.left, r.top, r.right, r.bottom, radius * 2, radius * 2);
    SelectObject(dc, ob);
    SelectObject(dc, op);
    DeleteObject(br);
    DeleteObject(pen);
}

void drawTextIn(HDC dc, HFONT font, COLORREF color, RECT r, const std::wstring &text, UINT fmt) {
    HGDIOBJ old = SelectObject(dc, font);
    SetTextColor(dc, color);
    SetBkMode(dc, TRANSPARENT);
    RECT rr = r;
    DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &rr, fmt);
    SelectObject(dc, old);
}

int textWidth(HDC dc, HFONT font, const std::wstring &text) {
    HGDIOBJ old = SelectObject(dc, font);
    SIZE sz = {0, 0};
    GetTextExtentPoint32W(dc, text.c_str(), static_cast<int>(text.size()), &sz);
    SelectObject(dc, old);
    return sz.cx;
}

COLORREF stateColor(const std::wstring &state) {
    if (state == L"connected" || state == L"hosting")
        return COL_OK;
    if (state == L"connecting" || state == L"reconnecting")
        return COL_WARN;
    if (state == L"closed" || state == L"error")
        return COL_ERR;
    return COL_TEXT;
}

void snapshotStatus(Status &out) {
    std::lock_guard<std::mutex> lk(g_mu);
    out = g_status;
}

void snapshotConfig(Config &out) {
    std::lock_guard<std::mutex> lk(g_mu);
    out = g_cfg;
}

void loadConfigIntoEdits(bool force) {
    Config cfg;
    snapshotConfig(cfg);
    if (force || g_win.activeField == 0) {
        g_win.hostEdit = cfg.host;
        wchar_t buf[16];
        std::swprintf(buf, 16, L"%d", cfg.port);
        g_win.portEdit = buf;
    }
}

int parsePort() {
    if (g_win.portEdit.empty())
        return 27015;
    int v = 0;
    for (wchar_t c : g_win.portEdit) {
        if (c < L'0' || c > L'9')
            return -1;
        v = v * 10 + static_cast<int>(c - L'0');
        if (v > 65535)
            return -1;
    }
    if (v < 1)
        return -1;
    return v;
}

void pushCommand(const char *cmd, const std::wstring &host, int port) {
    OverlayCommand c;
    c.cmd = cmd;
    c.host = toUtf8(host);
    c.port = port;
    std::lock_guard<std::mutex> lk(g_mu);
    g_queue.push_back(c);
    if (g_queue.size() > 32)
        g_queue.pop_front();
}

void hideWindow() {
    g_win.activeField = 0;
    g_win.hover = -1;
    g_win.pressed = -1;
    g_visible = false;
    if (g_win.hwnd)
        ShowWindow(g_win.hwnd, SW_HIDE);
}

void showWindow(bool activate) {
    (void)activate;
    if (!g_win.hwnd)
        return;
    g_visible = true;
    // Never steal foreground/focus on show: Hades may be running fullscreen.
    // The window only activates when the user explicitly clicks a text field
    // (see WM_MOUSEACTIVATE below).
    ShowWindow(g_win.hwnd, SW_SHOWNOACTIVATE);
    SetWindowPos(g_win.hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    InvalidateRect(g_win.hwnd, nullptr, FALSE);
}

void toggleWindow() {
    if (g_visible)
        hideWindow();
    else
        showWindow(true);
}

void applyWindowShape() {
    if (!g_win.hwnd)
        return;
    RECT wr;
    GetWindowRect(g_win.hwnd, &wr);
    int w = wr.right - wr.left;
    int h = Sc(g_win.minimized ? TITLE_H : L_H);
    SetWindowPos(g_win.hwnd, nullptr, 0, 0, w, h, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    HRGN rgn = CreateRoundRectRgn(0, 0, w + 1, h + 1, Sc(12), Sc(12));
    SetWindowRgn(g_win.hwnd, rgn, TRUE);
    InvalidateRect(g_win.hwnd, nullptr, FALSE);
}

void setMinimized(bool min) {
    if (g_win.minimized == min)
        return;
    g_win.minimized = min;
    g_win.activeField = 0;
    g_win.hover = -1;
    g_win.pressed = -1;
    applyWindowShape();
}

void activateButton(int idx) {
    if (idx == 0) {
        pushCommand("host", L"", parsePort());
    } else if (idx == 1) {
        pushCommand("join", trimWs(g_win.hostEdit), parsePort());
    } else if (idx == 2) {
        pushCommand("close", L"", 0);
    } else if (idx == 3) {
        hideWindow();
    } else if (idx == 4) {
        setMinimized(!g_win.minimized);
    } else if (idx == 5) {
        setMinimized(false);
        hideWindow();
    }
}

int hitButton(POINT pt) {
    for (int i = 0; i < 4; ++i) {
        RECT r = btnRect(i);
        if (PtInRect(&r, pt))
            return i;
    }
    for (int i = 0; i < 2; ++i) {
        RECT r = titleBtnRect(i);
        if (PtInRect(&r, pt))
            return 4 + i;
    }
    return -1;
}

int hitField(POINT pt) {
    RECT h = hostRect();
    if (PtInRect(&h, pt))
        return 1;
    RECT p = portRect();
    if (PtInRect(&p, pt))
        return 2;
    return 0;
}

void appendInput(const std::wstring &src) {
    if (g_win.activeField == 1) {
        for (wchar_t c : src) {
            if (c < 32 || c == 127)
                continue;
            if (g_win.hostEdit.size() < 120)
                g_win.hostEdit.push_back(c);
        }
    } else if (g_win.activeField == 2) {
        for (wchar_t c : src) {
            if (c >= L'0' && c <= L'9' && g_win.portEdit.size() < 5)
                g_win.portEdit.push_back(c);
        }
    }
}

void pasteClipboard() {
    if (g_win.activeField == 0)
        return;
    if (!OpenClipboard(g_win.hwnd))
        return;
    HANDLE h = GetClipboardData(CF_UNICODETEXT);
    if (h) {
        const wchar_t *p = static_cast<const wchar_t *>(GlobalLock(h));
        if (p) {
            appendInput(std::wstring(p));
            GlobalUnlock(h);
        }
    }
    CloseClipboard();
    InvalidateRect(g_win.hwnd, nullptr, FALSE);
}

void backspaceInput() {
    std::wstring *target = nullptr;
    if (g_win.activeField == 1)
        target = &g_win.hostEdit;
    else if (g_win.activeField == 2)
        target = &g_win.portEdit;
    if (target && !target->empty())
        target->pop_back();
}

void paintWindow(HWND hwnd, HDC hdc) {
    RECT rc;
    GetClientRect(hwnd, &rc);
    HDC mem = CreateCompatibleDC(hdc);
    HBITMAP bmp = CreateCompatibleBitmap(hdc, rc.right, rc.bottom);
    HGDIOBJ oldBmp = SelectObject(mem, bmp);

    HBRUSH bg = CreateSolidBrush(COL_BG);
    FillRect(mem, &rc, bg);
    DeleteObject(bg);

    Status st;
    snapshotStatus(st);

    const UINT fmtL = DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX;
    const UINT fmtR = DT_RIGHT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX;
    const UINT fmtC = DT_CENTER | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX;

    // Title bar
    RECT titleRc = {Sc(14), 0, Sc(200), Sc(TITLE_H)};
    drawTextIn(mem, g_win.fTitle, COL_ACCENT, titleRc, L"HadesConnect", fmtL);
    RECT hintRc = {Sc(190), 0, Sc(358), Sc(TITLE_H)};
    if (g_win.minimized) {
        std::wstring compact = L"● " + st.state + L" · 玩家 " + std::to_wstring(st.players);
        drawTextIn(mem, g_win.fSmall, stateColor(st.state), hintRc, compact, fmtR);
    } else {
        drawTextIn(mem, g_win.fSmall, COL_MUTED, hintRc, L"F8 显示/隐藏", fmtR);
    }
    // Title buttons: minimize/collapse and close (hide; F8 reopens)
    for (int i = 0; i < 2; ++i) {
        int idx = 4 + i;
        RECT br = titleBtnRect(i);
        COLORREF fill = RGB(36, 40, 50);
        COLORREF border = COL_BORDER;
        COLORREF textCol = COL_MUTED;
        if (idx == 5) {
            if (g_win.pressed == idx) {
                fill = RGB(150, 52, 52);
                border = RGB(200, 90, 90);
            } else if (g_win.hover == idx) {
                fill = RGB(170, 60, 60);
                border = RGB(200, 90, 90);
                textCol = COL_TEXT;
            }
        } else {
            if (g_win.pressed == idx) {
                fill = COL_BTN_DOWN;
                border = COL_ACCENT;
            } else if (g_win.hover == idx) {
                fill = COL_BTN_HOVER;
                border = COL_ACCENT;
                textCol = COL_ACCENT;
            }
        }
        fillRound(mem, br, Sc(4), fill, border, 1);
        drawTextIn(mem, g_win.fSmall, textCol, br, (i == 0) ? (g_win.minimized ? L"□" : L"—") : L"×", fmtC);
    }

    if (!g_win.minimized) {
    // Status panel
    RECT pr = panelRect();
    fillRound(mem, pr, Sc(8), COL_PANEL, COL_BORDER, 1);

    // Row 1: segmented status line
    {
        int x = Sc(20);
        int y = Sc(41);
        int h = Sc(20);
        auto seg = [&](const std::wstring &text, COLORREF color, HFONT font) {
            RECT r = {x, y, Sc(420), y + h};
            drawTextIn(mem, font, color, r, text, fmtL);
            x += textWidth(mem, font, text);
        };
        seg(L"状态 ", COL_MUTED, g_win.fSmall);
        seg(st.state, stateColor(st.state), g_win.fSmall);
        x += Sc(14);
        seg(L"角色 ", COL_MUTED, g_win.fSmall);
        seg(st.role, COL_TEXT, g_win.fSmall);
        x += Sc(14);
        seg(L"端口 ", COL_MUTED, g_win.fSmall);
        seg(st.localPort > 0 ? std::to_wstring(st.localPort) : std::wstring(L"--"), COL_TEXT, g_win.fSmall);
        x += Sc(14);
        seg(L"RTT ", COL_MUTED, g_win.fSmall);
        wchar_t rttBuf[32];
        if (st.rttValid && st.rttMs >= 0) {
            std::swprintf(rttBuf, 32, L"%.0fms", st.rttMs);
        } else {
            std::swprintf(rttBuf, 32, L"--");
        }
        seg(rttBuf, COL_TEXT, g_win.fSmall);
    }

    // Row 2: player count + remote names
    {
        std::wstring pcount = L"玩家 " + std::to_wstring(st.players);
        RECT pcRc = {Sc(20), Sc(66), Sc(150), Sc(100)};
        drawTextIn(mem, g_win.fBig, COL_ACCENT, pcRc, pcount, fmtL);
        int px = Sc(20) + textWidth(mem, g_win.fBig, pcount) + Sc(14);
        std::wstring rem = st.remote;
        COLORREF rcColor = COL_TEXT;
        if (rem.empty()) {
            rem = (st.role == L"host") ? L"等待玩家加入…" : L"暂无其他玩家";
            rcColor = COL_MUTED;
        }
        RECT remRc = {px, Sc(66), Sc(412), Sc(100)};
        drawTextIn(mem, g_win.fSmall, rcColor, remRc, rem, fmtL | DT_END_ELLIPSIS);
    }

    // Input labels + fields
    RECT lh = {Sc(14), Sc(116), Sc(48), Sc(146)};
    drawTextIn(mem, g_win.fSmall, COL_MUTED, lh, L"地址", fmtL);
    RECT lp = {Sc(292), Sc(116), Sc(328), Sc(146)};
    drawTextIn(mem, g_win.fSmall, COL_MUTED, lp, L"端口", fmtL);

    auto drawField = [&](RECT r, const std::wstring &value, const wchar_t *placeholder, bool active, bool caret) {
        fillRound(mem, r, Sc(6), active ? COL_FIELD_ACTIVE : COL_FIELD, active ? COL_ACCENT : COL_BORDER, 1);
        RECT tr = {r.left + Sc(8), r.top, r.right - Sc(6), r.bottom};
        bool empty = value.empty();
        drawTextIn(mem, g_win.fInput, empty ? COL_MUTED : COL_TEXT, tr, empty ? std::wstring(placeholder) : value,
                   fmtL | DT_END_ELLIPSIS);
        if (active && caret) {
            int w = empty ? 0 : textWidth(mem, g_win.fInput, value);
            int cx = r.left + Sc(8) + w;
            if (cx > r.right - Sc(4))
                cx = r.right - Sc(4);
            RECT cr = {cx, r.top + Sc(6), cx + Sc(2), r.bottom - Sc(6)};
            HBRUSH cb = CreateSolidBrush(COL_TEXT);
            FillRect(mem, &cr, cb);
            DeleteObject(cb);
        }
    };
    drawField(hostRect(), g_win.hostEdit, L"隧道域名 / IP", g_win.activeField == 1, g_win.caretOn);
    drawField(portRect(), g_win.portEdit, L"27015", g_win.activeField == 2, g_win.caretOn);

    // Buttons
    for (int i = 0; i < 4; ++i) {
        RECT br = btnRect(i);
        COLORREF fill = COL_BTN;
        COLORREF border = COL_BORDER;
        COLORREF textCol = COL_TEXT;
        if (i == 3) {
            fill = RGB(36, 40, 50);
        }
        if (g_win.pressed == i) {
            fill = COL_BTN_DOWN;
            border = COL_ACCENT;
        } else if (g_win.hover == i) {
            fill = COL_BTN_HOVER;
            border = COL_ACCENT;
            textCol = COL_ACCENT;
        }
        fillRound(mem, br, Sc(6), fill, border, 1);
        drawTextIn(mem, g_win.fBtn, textCol, br, kBtnLabels[i], fmtC);
    }

    // Log line
    {
        int x = Sc(14);
        int y = Sc(196);
        int h = Sc(22);
        RECT lr = {x, y, x + Sc(38), y + h};
        drawTextIn(mem, g_win.fSmall, COL_MUTED, lr, L"日志", fmtL);
        RECT vr = {x + Sc(36), y, Sc(416), y + h};
        drawTextIn(mem, g_win.fSmall, COL_MUTED, vr, st.logLine, fmtL | DT_END_ELLIPSIS);
    }

    // Footer
    RECT fr = {Sc(14), Sc(226), Sc(416), Sc(246)};
    drawTextIn(mem, g_win.fSmall, COL_MUTED, fr, L"F8 呼出/隐藏 · 拖动标题栏移动 · Enter 加入 · Esc 隐藏", fmtL);
    }

    BitBlt(hdc, 0, 0, rc.right, rc.bottom, mem, 0, 0, SRCCOPY);
    SelectObject(mem, oldBmp);
    DeleteObject(bmp);
    DeleteDC(mem);
}

LRESULT CALLBACK wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_CREATE: {
        g_win.hwnd = hwnd;
        g_win.dpi = g_pendingDpi;
        auto makeFont = [](int px, int weight) {
            return CreateFontW(-Sc(px), 0, 0, 0, weight, FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                               CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS,
                               L"Microsoft YaHei UI");
        };
        g_win.fTitle = makeFont(15, FW_BOLD);
        g_win.fSmall = makeFont(12, FW_NORMAL);
        g_win.fBig = makeFont(19, FW_BOLD);
        g_win.fBtn = makeFont(13, FW_NORMAL);
        g_win.fInput = makeFont(13, FW_NORMAL);
        loadConfigIntoEdits(true);
        SetTimer(hwnd, 1, 500, nullptr);
        return 0;
    }
    case WM_DESTROY: {
        KillTimer(hwnd, 1);
        UnregisterHotKey(hwnd, 1);
        HFONT fonts[] = {g_win.fTitle, g_win.fSmall, g_win.fBig, g_win.fBtn, g_win.fInput};
        for (HFONT f : fonts) {
            if (f)
                DeleteObject(f);
        }
        g_win.fTitle = g_win.fSmall = g_win.fBig = g_win.fBtn = g_win.fInput = nullptr;
        g_win.hwnd = nullptr;
        PostQuitMessage(0);
        return 0;
    }
    case WM_CLOSE:
        DestroyWindow(hwnd);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC hdc = BeginPaint(hwnd, &ps);
        paintWindow(hwnd, hdc);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_TIMER:
        if (wp == 1) {
            if (g_win.activeField != 0)
                g_win.caretOn = !g_win.caretOn;
            // Always repaint: overlay status is pushed from Lua on the game
            // thread and the window gets no mouse messages while idle.
            InvalidateRect(hwnd, nullptr, FALSE);
            // The game window is topmost too and can climb above us when it is
            // re-activated; re-assert our place at the top of the topmost band.
            static int topTicks = 0;
            if (++topTicks >= 10) {
                topTicks = 0;
                SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                             SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
            }
        }
        return 0;
    case WM_APP_REFRESH:
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case WM_HOTKEY:
        if (wp == 1)
            toggleWindow();
        return 0;
    case WM_APP_CONFIG:
        loadConfigIntoEdits(false);
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    case WM_APP_SHOW:
        if (wp)
            showWindow(true);
        else
            hideWindow();
        return 0;
    case WM_MOUSEACTIVATE: {
        // Clicks on buttons/background must not pull focus away from the game.
        // Clicking the address/port edit boxes is an explicit request to type.
        POINT pt;
        if (GetCursorPos(&pt)) {
            ScreenToClient(hwnd, &pt);
            if (hitField(pt) > 0)
                return MA_ACTIVATE;
        }
        return MA_NOACTIVATE;
    }
    case WM_NCHITTEST: {
        POINT pt = {static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp))};
        ScreenToClient(hwnd, &pt);
        if (hitButton(pt) >= 4)
            return HTCLIENT;
        if (pt.y < Sc(TITLE_H))
            return HTCAPTION;
        return HTCLIENT;
    }
    case WM_SETCURSOR:
        if (LOWORD(lp) == HTCLIENT) {
            POINT pt;
            GetCursorPos(&pt);
            ScreenToClient(hwnd, &pt);
            if (hitButton(pt) >= 0 || hitField(pt) > 0)
                SetCursor(LoadCursorW(nullptr, MAKEINTRESOURCEW(32649))); // IDC_HAND
            else
                SetCursor(LoadCursorW(nullptr, MAKEINTRESOURCEW(32512))); // IDC_ARROW
            return TRUE;
        }
        break;
    case WM_MOUSEMOVE: {
        POINT pt = {static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp))};
        int h = hitButton(pt);
        if (h != g_win.hover) {
            g_win.hover = h;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        if (!g_win.tracking) {
            TRACKMOUSEEVENT tme = {sizeof(tme), TME_LEAVE, hwnd, 0};
            TrackMouseEvent(&tme);
            g_win.tracking = true;
        }
        return 0;
    }
    case WM_MOUSELEAVE:
        g_win.tracking = false;
        if (g_win.hover != -1) {
            g_win.hover = -1;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    case WM_LBUTTONDOWN: {
        POINT pt = {static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp))};
        int b = hitButton(pt);
        if (b >= 0) {
            g_win.pressed = b;
            SetCapture(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        }
        int f = hitField(pt);
        if (f > 0) {
            g_win.activeField = f;
            g_win.caretOn = true;
            SetFocus(hwnd);
            InvalidateRect(hwnd, nullptr, FALSE);
        } else if (g_win.activeField != 0) {
            g_win.activeField = 0;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_LBUTTONUP: {
        if (g_win.pressed >= 0) {
            POINT pt = {static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp))};
            int b = hitButton(pt);
            int p = g_win.pressed;
            g_win.pressed = -1;
            ReleaseCapture();
            if (p == b)
                activateButton(p);
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_CHAR: {
        wchar_t ch = static_cast<wchar_t>(wp);
        if (ch >= 32 && ch != 127 && g_win.activeField != 0) {
            std::wstring one(1, ch);
            appendInput(one);
            g_win.caretOn = true;
            InvalidateRect(hwnd, nullptr, FALSE);
        }
        return 0;
    }
    case WM_KEYDOWN: {
        if (g_win.activeField != 0) {
            if (wp == VK_BACK) {
                backspaceInput();
                g_win.caretOn = true;
                InvalidateRect(hwnd, nullptr, FALSE);
                return 0;
            }
            if (wp == VK_TAB) {
                g_win.activeField = (g_win.activeField == 1) ? 2 : 1;
                g_win.caretOn = true;
                InvalidateRect(hwnd, nullptr, FALSE);
                return 0;
            }
            if (wp == 'V' && (GetKeyState(VK_CONTROL) & 0x8000)) {
                pasteClipboard();
                return 0;
            }
        }
        if (wp == VK_RETURN) {
            activateButton(1);
            return 0;
        }
        if (wp == VK_ESCAPE) {
            hideWindow();
            return 0;
        }
        return 0;
    }
    case WM_KILLFOCUS:
        g_win.activeField = 0;
        InvalidateRect(hwnd, nullptr, FALSE);
        return 0;
    default:
        break;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

void threadMain(bool startVisible) {
    HINSTANCE inst = GetModuleHandleW(nullptr);
    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = wndProc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512)); // IDC_ARROW
    wc.lpszClassName = L"HadesConnectOverlay";
    RegisterClassExW(&wc);

    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    int dpi = 96;
    if (user32) {
        typedef UINT(WINAPI * GetDpiForSystemFn)();
        GetDpiForSystemFn fn =
            reinterpret_cast<GetDpiForSystemFn>(reinterpret_cast<uintptr_t>(GetProcAddress(user32, "GetDpiForSystem")));
        if (fn) {
            UINT d = fn();
            if (d >= 72 && d <= 480)
                dpi = static_cast<int>(d);
        }
    }
    if (dpi == 96) {
        HDC sdc = GetDC(nullptr);
        if (sdc) {
            int d = GetDeviceCaps(sdc, LOGPIXELSX);
            ReleaseDC(nullptr, sdc);
            if (d >= 72 && d <= 480)
                dpi = d;
        }
    }
    g_pendingDpi = dpi;

    RECT wa = {0, 0, 1920, 1080};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &wa, 0);
    int w = MulDiv(L_W, dpi, 96);
    int h = MulDiv(L_H, dpi, 96);
    int margin = MulDiv(16, dpi, 96);
    int x = wa.right - w - margin;
    int y = wa.top + margin;

    HWND hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED, L"HadesConnectOverlay", L"HadesConnect",
                                WS_POPUP, x, y, w, h, nullptr, nullptr, inst, nullptr);
    if (!hwnd) {
        BridgeLog("overlay: CreateWindowExW failed err=" + std::to_string(GetLastError()));
        std::lock_guard<std::mutex> lk(g_lifeMu);
        g_ready = true;
        g_hwnd = nullptr;
        g_running = false;
        g_lifeCv.notify_all();
        return;
    }
    SetLayeredWindowAttributes(hwnd, 0, 242, LWA_ALPHA);
    HRGN rgn = CreateRoundRectRgn(0, 0, w + 1, h + 1, MulDiv(12, dpi, 96), MulDiv(12, dpi, 96));
    SetWindowRgn(hwnd, rgn, TRUE);

    BOOL hkOk = RegisterHotKey(hwnd, 1, MOD_NOREPEAT, VK_F8);
    BridgeLog(std::string("overlay: window created hwnd=") + std::to_string(reinterpret_cast<uintptr_t>(hwnd)) +
              " dpi=" + std::to_string(dpi) + " hotkeyF8=" + (hkOk ? "ok" : "failed"));

    if (startVisible)
        showWindow(false);

    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        g_hwnd = hwnd;
        g_ready = true;
        g_lifeCv.notify_all();
    }

    MSG msg;
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        g_hwnd = nullptr;
        g_ready = false;
        g_running = false;
        g_visible = false;
        g_lifeCv.notify_all();
    }
    BridgeLog("overlay: thread exit");
}

} // namespace

bool OverlayStart(bool visible) {
    std::unique_lock<std::mutex> lk(g_lifeMu);
    if (g_thread.joinable()) {
        bool ok = g_hwnd != nullptr;
        lk.unlock();
        if (visible)
            OverlayShow(true);
        return ok;
    }
    g_ready = false;
    g_hwnd = nullptr;
    g_running = true;
    g_thread = std::thread(threadMain, visible);
    g_lifeCv.wait_for(lk, std::chrono::seconds(3), [] { return g_ready; });
    bool ok = g_ready && g_hwnd != nullptr;
    if (!ok) {
        BridgeLog("overlay: start timed out or window creation failed");
    }
    return ok;
}

void OverlayStop() {
    std::thread th;
    HWND hwnd = nullptr;
    {
        std::unique_lock<std::mutex> lk(g_lifeMu);
        if (!g_thread.joinable())
            return;
        th = std::move(g_thread);
        g_lifeCv.wait_for(lk, std::chrono::seconds(2), [] { return g_ready || !g_running.load(); });
        hwnd = g_hwnd;
    }
    if (hwnd) {
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
    } else if (th.joinable()) {
        DWORD tid = GetThreadId(reinterpret_cast<HANDLE>(static_cast<uintptr_t>(th.native_handle())));
        if (tid)
            PostThreadMessageW(tid, WM_QUIT, 0, 0);
    }
    if (th.joinable())
        th.join();
    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        g_hwnd = nullptr;
        g_ready = false;
        g_running = false;
        g_visible = false;
    }
}

void OverlayShow(bool show) {
    HWND h = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        h = g_hwnd;
    }
    if (h)
        PostMessageW(h, WM_APP_SHOW, show ? 1 : 0, 0);
}

bool OverlayIsRunning() { return g_running.load(); }
bool OverlayIsVisible() { return g_visible.load(); }

bool OverlayPollCommand(OverlayCommand &out) {
    std::lock_guard<std::mutex> lk(g_mu);
    if (g_queue.empty())
        return false;
    out = g_queue.front();
    g_queue.pop_front();
    return true;
}

void OverlaySetStatus(const std::string &state, const std::string &role, int players, double rttMs, bool rttValid,
                      const std::string &remote, const std::string &logLine, int localPort) {
    std::wstring wState = fromUtf8(state);
    std::wstring wRole = fromUtf8(role);
    std::wstring wRemote = fromUtf8(remote);
    std::wstring wLog = fromUtf8(logLine);
    if (wState.size() > 32)
        wState.resize(32);
    if (wRole.size() > 16)
        wRole.resize(16);
    if (wRemote.size() > 240)
        wRemote.resize(240);
    if (wLog.size() > 300)
        wLog.resize(300);
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_status.state = wState;
        g_status.role = wRole;
        g_status.players = players;
        g_status.rttMs = rttMs;
        g_status.rttValid = rttValid;
        g_status.remote = wRemote;
        g_status.logLine = wLog;
        g_status.localPort = localPort;
    }
    HWND h = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        h = g_hwnd;
    }
    if (h)
        PostMessageW(h, WM_APP_REFRESH, 0, 0);
}

void OverlaySetConfig(const std::string &host, int port, const std::string &name) {
    std::wstring wHost = fromUtf8(host);
    std::wstring wName = fromUtf8(name);
    {
        std::lock_guard<std::mutex> lk(g_mu);
        g_cfg.host = wHost.empty() ? std::wstring(L"127.0.0.1") : wHost;
        g_cfg.port = (port >= 1 && port <= 65535) ? port : 27015;
        g_cfg.name = wName;
    }
    HWND h = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_lifeMu);
        h = g_hwnd;
    }
    if (h)
        PostMessageW(h, WM_APP_CONFIG, 0, 0);
}
