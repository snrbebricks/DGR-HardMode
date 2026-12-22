// Standalone Dear ImGui Developer Console Overlay for DGR-HardMode
// Talks to DGRHardMode Lua mod via non-blocking file IPC (debug/dgr_ipc_cmd.txt & debug/dgr_ipc_log.txt).
// Zero hooks into game D3D12 or UConsole; zero input conflicts with game Enter/UINav/EnhancedInput.

#include <windows.h>
#include <dwmapi.h>
#include <GL/gl.h>

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "imgui.h"
#include "imgui_impl_win32.h"
#include "imgui_impl_opengl3.h"

extern IMGUI_IMPL_API LRESULT ImGui_ImplWin32_WndProcHandler(HWND hWnd, UINT msg, WPARAM wParam, LPARAM lParam);

static const wchar_t* kWindowClass = L"DGRHardModeConsoleWnd";
static const wchar_t* kWindowTitle = L"DGR-HardMode Dev Console (ImGui)";
static const char* kIpcCmdPath = "C:\\Users\\SeniorBebricks\\source\\DGR-HardMode\\debug\\dgr_ipc_cmd.txt";
static const char* kIpcLogPath = "C:\\Users\\SeniorBebricks\\source\\DGR-HardMode\\debug\\dgr_ipc_log.txt";
static const UINT WM_DGR_TOGGLE = WM_APP + 1;

static HWND g_hwnd = nullptr;
static HWND g_game_hwnd = nullptr;
static HDC g_hdc = nullptr;
static HGLRC g_hglrc = nullptr;
static HHOOK g_kb_hook = nullptr;

static bool g_visible = false;
static bool g_running = true;
static bool g_focus_input = false;
static bool g_auto_scroll = true;
static bool g_scroll_to_bottom = false;
static bool g_only_fam_tricks = false;

static char g_input_buf[512] = {};
static std::vector<std::string> g_log_lines;
static std::vector<std::string> g_history;
static int g_history_pos = -1;
static std::streamoff g_last_log_size = 0;

static int g_alc_player = 0;
static int g_alc_fam = 0;
static int g_coins = 1000;
static int g_level = 1;
static bool g_game_running = false;
static ULONGLONG g_last_poll_ms = 0;

static bool IsTargetGameWindow(HWND hwnd) {
    if (!hwnd) return false;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (!pid) return false;
    HANDLE proc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!proc) return false;
    wchar_t path[MAX_PATH] = {};
    DWORD sz = MAX_PATH;
    bool match = false;
    if (QueryFullProcessImageNameW(proc, 0, path, &sz)) {
        std::wstring ws(path);
        std::transform(ws.begin(), ws.end(), ws.begin(), ::towlower);
        if (ws.find(L"pukey_goddess_shot_trick") != std::wstring::npos) {
            match = true;
        }
    }
    CloseHandle(proc);
    return match;
}

static BOOL CALLBACK FindGameWindowProc(HWND hwnd, LPARAM lParam) {
    if (!IsWindowVisible(hwnd)) return TRUE;
    if (IsTargetGameWindow(hwnd)) {
        *reinterpret_cast<HWND*>(lParam) = hwnd;
        return FALSE;
    }
    return TRUE;
}

static HWND FindGameWindow() {
    HWND found = nullptr;
    EnumWindows(FindGameWindowProc, reinterpret_cast<LPARAM>(&found));
    return found;
}

static void SendCommand(const std::string& cmd) {
    std::string trimmed = cmd;
    while (!trimmed.empty() && std::isspace(static_cast<unsigned char>(trimmed.front()))) trimmed.erase(trimmed.begin());
    while (!trimmed.empty() && std::isspace(static_cast<unsigned char>(trimmed.back()))) trimmed.pop_back();
    if (trimmed.empty()) return;

    // Push to command history (avoid duplicate consecutive entries)
    if (g_history.empty() || g_history.back() != trimmed) {
        g_history.push_back(trimmed);
    }
    g_history_pos = -1;

    // Local clear handles UI immediately AND tells Lua to clear IPC log
    if (trimmed == "clear" || trimmed == "dgr clear") {
        g_log_lines.clear();
        g_last_log_size = 0;
        std::ofstream clr(kIpcLogPath, std::ios::trunc);
    }

    // Write to IPC command queue (append so rapid clicks don't overwrite)
    std::ofstream ofs(kIpcCmdPath, std::ios::app);
    if (ofs.is_open()) {
        ofs << trimmed << "\n";
        ofs.flush();
    } else {
        g_log_lines.push_back("ERR: Failed to write IPC command file.");
        g_scroll_to_bottom = true;
    }
}

static void PollIpcLog() {
    std::ifstream ifs(kIpcLogPath, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
        return;
    }
    std::streamoff size = ifs.tellg();
    if (size < g_last_log_size) {
        // Log file was truncated/cleared
        g_log_lines.clear();
        g_last_log_size = 0;
    }
    if (size == g_last_log_size) return;

    ifs.seekg(g_last_log_size, std::ios::beg);
    std::string chunk(static_cast<size_t>(size - g_last_log_size), '\0');
    ifs.read(&chunk[0], static_cast<std::streamsize>(chunk.size()));
    g_last_log_size = size;

    std::istringstream iss(chunk);
    std::string line;
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        g_log_lines.push_back(line);
    }
    // Cap memory to last 2000 lines
    if (g_log_lines.size() > 2000) {
        g_log_lines.erase(g_log_lines.begin(), g_log_lines.begin() + (g_log_lines.size() - 2000));
    }
    if (g_auto_scroll) g_scroll_to_bottom = true;
}

static void SetConsoleVisible(bool show) {
    if (show == g_visible) return;
    g_visible = show;
    if (show) {
        HWND fg = GetForegroundWindow();
        if (fg && fg != g_hwnd && IsTargetGameWindow(fg)) {
            g_game_hwnd = fg;
        } else if (!g_game_hwnd || !IsWindow(g_game_hwnd)) {
            g_game_hwnd = FindGameWindow();
        }

        // Center horizontally near top-center of game window (or primary monitor)
        RECT target_rc = {};
        if (g_game_hwnd && GetWindowRect(g_game_hwnd, &target_rc)) {
            int gw = target_rc.right - target_rc.left;
            int w = std::min(920, std::max(640, gw - 80));
            int h = 520;
            int x = target_rc.left + (gw - w) / 2;
            int y = target_rc.top + 60;
            SetWindowPos(g_hwnd, HWND_TOPMOST, x, y, w, h, SWP_SHOWWINDOW);
        } else {
            ShowWindow(g_hwnd, SW_SHOW);
            SetWindowPos(g_hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
        }

        // Force foreground focus cleanly onto our console window
        DWORD fg_tid = GetWindowThreadProcessId(GetForegroundWindow(), nullptr);
        DWORD cur_tid = GetCurrentThreadId();
        if (fg_tid != cur_tid) AttachThreadInput(fg_tid, cur_tid, TRUE);
        SetForegroundWindow(g_hwnd);
        SetActiveWindow(g_hwnd);
        SetFocus(g_hwnd);
        if (fg_tid != cur_tid) AttachThreadInput(fg_tid, cur_tid, FALSE);

        g_focus_input = true;
    } else {
        ShowWindow(g_hwnd, SW_HIDE);
        if (g_game_hwnd && IsWindow(g_game_hwnd)) {
            SetForegroundWindow(g_game_hwnd);
        }
    }
}

static LRESULT CALLBACK LowLevelKeyboardProc(int nCode, WPARAM wParam, LPARAM lParam) {
    if (nCode == HC_ACTION && (wParam == WM_KEYDOWN || wParam == WM_SYSKEYDOWN)) {
        const auto* kb = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lParam);
        // Physical ` / ё key (VK_OEM_3)
        if (kb->vkCode == VK_OEM_3 && (kb->flags & LLKHF_INJECTED) == 0) {
            HWND fg = GetForegroundWindow();
            if (fg == g_hwnd || IsTargetGameWindow(fg)) {
                PostMessageW(g_hwnd, WM_DGR_TOGGLE, 0, 0);
                return 1; // Swallow ` so UConsole / game never sees it
            }
        }
    }
    return CallNextHookEx(g_kb_hook, nCode, wParam, lParam);
}

static int InputHistoryCallback(ImGuiInputTextCallbackData* data) {
    if (data->EventFlag == ImGuiInputTextFlags_CallbackHistory) {
        int prev_pos = g_history_pos;
        if (data->EventKey == ImGuiKey_UpArrow) {
            if (g_history_pos == -1 && !g_history.empty())
                g_history_pos = static_cast<int>(g_history.size()) - 1;
            else if (g_history_pos > 0)
                g_history_pos--;
        } else if (data->EventKey == ImGuiKey_DownArrow) {
            if (g_history_pos != -1) {
                g_history_pos++;
                if (g_history_pos >= static_cast<int>(g_history.size()))
                    g_history_pos = -1;
            }
        }
        if (prev_pos != g_history_pos) {
            const char* text = (g_history_pos >= 0) ? g_history[g_history_pos].c_str() : "";
            data->DeleteChars(0, data->BufTextLen);
            data->InsertChars(0, text);
        }
    }
    return 0;
}

static bool InitOpenGL(HWND hwnd) {
    g_hdc = GetDC(hwnd);
    if (!g_hdc) return false;

    PIXELFORMATDESCRIPTOR pfd = {};
    pfd.nSize = sizeof(pfd);
    pfd.nVersion = 1;
    pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
    pfd.iPixelType = PFD_TYPE_RGBA;
    pfd.cColorBits = 32;
    pfd.cAlphaBits = 8;
    pfd.cDepthBits = 24;
    pfd.iLayerType = PFD_MAIN_PLANE;

    int pf = ChoosePixelFormat(g_hdc, &pfd);
    if (!pf || !SetPixelFormat(g_hdc, pf, &pfd)) return false;

    g_hglrc = wglCreateContext(g_hdc);
    if (!g_hglrc || !wglMakeCurrent(g_hdc, g_hglrc)) return false;
    return true;
}

static void CleanupOpenGL() {
    if (g_hglrc) {
        wglMakeCurrent(nullptr, nullptr);
        wglDeleteContext(g_hglrc);
        g_hglrc = nullptr;
    }
    if (g_hdc && g_hwnd) {
        ReleaseDC(g_hwnd, g_hdc);
        g_hdc = nullptr;
    }
}

static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (ImGui_ImplWin32_WndProcHandler(hwnd, msg, wParam, lParam))
        return true;

    switch (msg) {
    case WM_DGR_TOGGLE:
        SetConsoleVisible(!g_visible);
        return 0;
    case WM_SIZE:
        if (g_hglrc && wParam != SIZE_MINIMIZED) {
            glViewport(0, 0, LOWORD(lParam), HIWORD(lParam));
        }
        return 0;
    case WM_KEYDOWN:
        if (wParam == VK_ESCAPE) {
            SetConsoleVisible(false);
            return 0;
        }
        break;
    case WM_CLOSE:
        // Clicking X hides overlay instead of killing daemon process
        SetConsoleVisible(false);
        return 0;
    case WM_DESTROY:
        g_running = false;
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

static void RenderOverlayUI() {
    const ImGuiViewport* vp = ImGui::GetMainViewport();
    ImGui::SetNextWindowPos(vp->Pos);
    ImGui::SetNextWindowSize(vp->Size);

    ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove |
                             ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoBringToFrontOnFocus;

    ImGui::Begin("DGRConsoleRoot", nullptr, flags);

    // Header bar
    ImGui::TextColored(ImVec4(0.95f, 0.78f, 0.30f, 1.0f), "DGR-HardMode Dev Console");
    ImGui::SameLine();
    if (g_game_running) {
        ImGui::TextColored(ImVec4(0.35f, 0.90f, 0.45f, 1.0f), "[GAME RUNNING]");
    } else {
        ImGui::TextColored(ImVec4(0.85f, 0.40f, 0.35f, 1.0f), "[GAME NOT FOUND]");
    }
    ImGui::SameLine(ImGui::GetWindowWidth() - 150.0f);
    if (ImGui::SmallButton("Hide (`)")) {
        SetConsoleVisible(false);
    }
    ImGui::SameLine();
    if (ImGui::SmallButton("Quit")) {
        g_running = false;
    }
    ImGui::Separator();

    // Quick action buttons
    if (ImGui::Button("State")) SendCommand("state");
    ImGui::SameLine();
    if (ImGui::Button("Dump")) SendCommand("dump");
    ImGui::SameLine();
    if (ImGui::Button("Reveal Glasses")) SendCommand("glass");
    ImGui::SameLine();
    if (ImGui::Button("Help")) SendCommand("help");
    ImGui::SameLine();
    if (ImGui::Button("Clear Log")) SendCommand("clear");
    ImGui::SameLine();
    ImGui::Checkbox("Auto-scroll", &g_auto_scroll);
    ImGui::SameLine();
    ImGui::Checkbox("Fam tricks only", &g_only_fam_tricks);

    // Quick value setters
    ImGui::PushItemWidth(70.0f);
    ImGui::InputInt("##alcP", &g_alc_player, 0, 0);
    ImGui::SameLine();
    if (ImGui::Button("Set P.Alc")) SendCommand("alc player " + std::to_string(g_alc_player));
    ImGui::SameLine();

    ImGui::InputInt("##alcF", &g_alc_fam, 0, 0);
    ImGui::SameLine();
    if (ImGui::Button("Set Fam.Alc")) SendCommand("alc fam " + std::to_string(g_alc_fam));
    ImGui::SameLine();

    ImGui::InputInt("##coins", &g_coins, 0, 0);
    ImGui::SameLine();
    if (ImGui::Button("Coins")) SendCommand("coin " + std::to_string(g_coins));
    ImGui::SameLine();

    ImGui::InputInt("##lvl", &g_level, 0, 0);
    if (g_level < 1) g_level = 1;
    if (g_level > 5) g_level = 5;
    ImGui::SameLine();
    if (ImGui::Button("Level")) SendCommand("level " + std::to_string(g_level));
    ImGui::PopItemWidth();

    ImGui::Separator();

    // Scrollable EN output log
    const float footer_height = ImGui::GetStyle().ItemSpacing.y + ImGui::GetFrameHeightWithSpacing() + 20.0f;
    ImGui::BeginChild("LogRegion", ImVec2(0, -footer_height), true, ImGuiWindowFlags_HorizontalScrollbar);
    ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(4, 2));

    ImDrawList* dl = ImGui::GetWindowDrawList();
    for (const auto& line : g_log_lines) {
        const bool is_fam_trick =
            (line.find("[FAM-AI-TRICK]") != std::string::npos) ||
            (line.find("[FAM-AI] PLAY ") != std::string::npos);

        if (g_only_fam_tricks && !is_fam_trick && line.rfind("> ", 0) != 0) {
            continue;
        }

        ImVec4 col(0.88f, 0.89f, 0.92f, 1.0f);
        ImU32 bg_col = 0;

        if (is_fam_trick) {
            // Vivid magenta highlight bar + bright white-pink text so Fam's tricks pop immediately
            col = ImVec4(1.00f, 0.45f, 0.78f, 1.0f);
            bg_col = IM_COL32(150, 20, 75, 115);
        } else if (line.rfind("> ", 0) == 0) {
            col = ImVec4(0.45f, 0.85f, 1.00f, 1.0f);
        } else if (line.find("ERR:") != std::string::npos || line.find("ERROR:") != std::string::npos) {
            col = ImVec4(1.00f, 0.38f, 0.35f, 1.0f);
            bg_col = IM_COL32(120, 24, 24, 80);
        } else if (line.find("[PLAYER-RULES] USED ") != std::string::npos) {
            col = ImVec4(0.45f, 0.95f, 0.72f, 1.0f);
        } else if (line.find("[CHEER RESULT]") != std::string::npos || line.find("[PLAYER DRINK]") != std::string::npos) {
            col = ImVec4(1.00f, 0.82f, 0.36f, 1.0f);
        } else if (line.find("REJECT ") != std::string::npos || line.find("DESELECT ") != std::string::npos || line.find("SKIP ") != std::string::npos) {
            col = ImVec4(1.00f, 0.62f, 0.30f, 1.0f);
        } else if (line.find("[TURN-MGR] FAM LEADER") != std::string::npos || line.find("[TURN-MGR] LOCK ") != std::string::npos) {
            col = ImVec4(0.76f, 0.68f, 1.00f, 1.0f);
        } else if (line.rfind("---", 0) == 0 || line.rfind("===", 0) == 0 || line.rfind("[DGR-HardMode", 0) == 0) {
            col = ImVec4(0.95f, 0.80f, 0.32f, 1.0f);
        }

        if (bg_col != 0) {
            ImVec2 pos = ImGui::GetCursorScreenPos();
            float line_h = ImGui::GetTextLineHeight() + 2.0f;
            float avail_w = ImGui::GetContentRegionAvail().x;
            float text_w = ImGui::CalcTextSize(line.c_str()).x;
            float bar_w = (avail_w > text_w) ? avail_w : text_w;
            dl->AddRectFilled(
                ImVec2(pos.x - 2.0f, pos.y - 1.0f),
                ImVec2(pos.x + bar_w + 4.0f, pos.y + line_h - 1.0f),
                bg_col, 2.0f
            );
        }

        ImGui::PushStyleColor(ImGuiCol_Text, col);
        ImGui::TextUnformatted(line.c_str());
        ImGui::PopStyleColor();
    }

    if (g_scroll_to_bottom || (g_auto_scroll && ImGui::GetScrollY() >= ImGui::GetScrollMaxY() - 5.0f)) {
        ImGui::SetScrollHereY(1.0f);
    }
    g_scroll_to_bottom = false;

    ImGui::PopStyleVar();
    ImGui::EndChild();

    ImGui::Separator();

    // Command input bar
    bool reclaim_focus = g_focus_input;
    g_focus_input = false;

    ImGui::PushItemWidth(-70.0f);
    ImGuiInputTextFlags input_flags = ImGuiInputTextFlags_EnterReturnsTrue | ImGuiInputTextFlags_CallbackHistory;
    if (ImGui::InputText("##CommandInput", g_input_buf, sizeof(g_input_buf), input_flags, InputHistoryCallback)) {
        std::string cmd(g_input_buf);
        g_input_buf[0] = '\0';
        SendCommand(cmd);
        reclaim_focus = true;
    }
    ImGui::PopItemWidth();

    ImGui::SameLine();
    if (ImGui::Button("Send", ImVec2(60.0f, 0.0f))) {
        std::string cmd(g_input_buf);
        g_input_buf[0] = '\0';
        SendCommand(cmd);
        reclaim_focus = true;
    }

    if (reclaim_focus) {
        ImGui::SetKeyboardFocusHere(-1);
    }

    // Status line
    ImGui::TextDisabled("` or Esc: Hide | Up/Down: History | Type 'help' | IPC: debug/dgr_ipc_log.txt | Ctrl+R in game reloads Lua");

    ImGui::End();
}

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, LPWSTR lpCmdLine, int) {
    HANDLE mutex = CreateMutexW(nullptr, TRUE, L"Local\\DGRHardModeConsoleMutex");
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        if (HWND existing = FindWindowW(kWindowClass, kWindowTitle)) {
            PostMessageW(existing, WM_DGR_TOGGLE, 0, 0);
        }
        if (mutex) CloseHandle(mutex);
        return 0;
    }

    WNDCLASSEXW wc = {};
    wc.cbSize = sizeof(wc);
    wc.style = CS_CLASSDC;
    wc.lpfnWndProc = WndProc;
    wc.hInstance = hInstance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kWindowClass;
    RegisterClassExW(&wc);

    g_hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        kWindowClass,
        kWindowTitle,
        WS_POPUP | WS_THICKFRAME,
        120, 80, 920, 520,
        nullptr, nullptr, hInstance, nullptr
    );
    if (!g_hwnd || !InitOpenGL(g_hwnd)) {
        CleanupOpenGL();
        UnregisterClassW(kWindowClass, hInstance);
        if (mutex) CloseHandle(mutex);
        return 1;
    }

    // Dark title/border accent on Windows 11
    BOOL dark = TRUE;
    DwmSetWindowAttribute(g_hwnd, 20 /*DWMWA_USE_IMMERSIVE_DARK_MODE*/, &dark, sizeof(dark));

    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.IniFilename = nullptr;
    ImGui::StyleColorsDark();
    ImGuiStyle& style = ImGui::GetStyle();
    style.WindowRounding = 0.0f;
    style.FrameRounding = 3.0f;
    style.WindowPadding = ImVec2(10.0f, 8.0f);
    style.Colors[ImGuiCol_WindowBg] = ImVec4(0.08f, 0.09f, 0.11f, 0.96f);
    style.Colors[ImGuiCol_ChildBg] = ImVec4(0.05f, 0.06f, 0.08f, 0.98f);

    ImGui_ImplWin32_Init(g_hwnd);
    ImGui_ImplOpenGL3_Init("#version 130");

    // Global low-level hook: swallows ` ONLY when game or DGRConsole is foreground
    g_kb_hook = SetWindowsHookExW(WH_KEYBOARD_LL, LowLevelKeyboardProc, GetModuleHandleW(nullptr), 0);

    // Seed initial log contents
    g_log_lines.push_back("[DGRConsole] ImGui overlay started. Press ` (Tilde) in DGR to toggle.");
    PollIpcLog();

    // Show immediately on launch unless started with --hidden
    bool start_hidden = (lpCmdLine && wcsstr(lpCmdLine, L"--hidden") != nullptr);
    if (!start_hidden) {
        SetConsoleVisible(true);
    }

    MSG msg;
    while (g_running) {
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
            if (msg.message == WM_QUIT) g_running = false;
        }
        if (!g_running) break;

        ULONGLONG now = GetTickCount64();
        if (now - g_last_poll_ms >= 80) {
            g_last_poll_ms = now;
            PollIpcLog();
            g_game_running = (FindGameWindow() != nullptr);
        }

        if (!g_visible) {
            Sleep(16);
            continue;
        }

        ImGui_ImplOpenGL3_NewFrame();
        ImGui_ImplWin32_NewFrame();
        ImGui::NewFrame();

        RenderOverlayUI();

        ImGui::Render();
        int w = 0, h = 0;
        RECT rc;
        GetClientRect(g_hwnd, &rc);
        w = rc.right - rc.left;
        h = rc.bottom - rc.top;
        glViewport(0, 0, w, h);
        glClearColor(0.08f, 0.09f, 0.11f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        ImGui_ImplOpenGL3_RenderDrawData(ImGui::GetDrawData());
        SwapBuffers(g_hdc);

        Sleep(16);
    }

    if (g_kb_hook) UnhookWindowsHookEx(g_kb_hook);
    ImGui_ImplOpenGL3_Shutdown();
    ImGui_ImplWin32_Shutdown();
    ImGui::DestroyContext();
    CleanupOpenGL();
    DestroyWindow(g_hwnd);
    UnregisterClassW(kWindowClass, hInstance);
    if (mutex) CloseHandle(mutex);
    return 0;
}
