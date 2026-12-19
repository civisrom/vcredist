#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define _WIN32_WINNT 0x0601
#include <windows.h>
#include <msi.h>
#include <wincrypt.h>
#include <shellapi.h>
#include <shlobj.h>
#include <algorithm>
#include <vector>
#include <set>
#include <map>
#include <memory>
#include "Policy.h"

using std::to_wstring;
struct Package {
    wstring id, component, name, arch, available, path, product, upgrade, additional, patch;
};
struct FileHash { const wchar_t *path, *hash; };
struct Approval { unsigned build; const wchar_t *component; };
#include "catalog.h"

static wstring root, windows, logDir, mode = L"install";
static bool os64, quiet, choose, showPlan, reboot;
static unsigned build;
static std::set<wstring> selected;
static HWND progress;
static wstring quote(const wstring& s) { return L"\"" + s + L"\""; }
static void require(bool ok, const wstring& message) { if (!ok) throw message; }

static Platform detect() {
    OSVERSIONINFOEXW os{};
    os.dwOSVersionInfoSize = sizeof(os);
    using RtlVersion = LONG (WINAPI*)(OSVERSIONINFOW*);
    auto address = GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetVersion");
    RtlVersion getVersion;
    memcpy(&getVersion, &address, sizeof(getVersion));
    require(getVersion && getVersion(reinterpret_cast<OSVERSIONINFOW*>(&os)) == 0,
            L"Не удалось определить версию Windows.");
    SYSTEM_INFO cpu{};
    GetNativeSystemInfo(&cpu);
    os64 = cpu.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64;
    build = os.dwBuildNumber;
    return platform(os.dwMajorVersion, os.dwMinorVersion, build, os.wServicePackMajor,
                    os.wProductType == VER_NT_WORKSTATION, os64 || cpu.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_INTEL);
}

static wstring systemDir(bool native) {
    return windows + (os64 && native ? L"\\Sysnative\\" : L"\\System32\\");
}

static void parse(int count, wchar_t** args) {
    for (int i = 1; i < count; ++i) {
        wstring key = args[i];
        CharLowerBuffW(&key[0], static_cast<DWORD>(key.size()));
        if (key == L"-quiet") quiet = true;
        else if (key == L"-selectpackages") choose = true;
        else if (key == L"-showplan") showPlan = true;
        else if (key == L"-mode" && ++i < count) {
            mode = args[i];
            CharLowerBuffW(&mode[0], static_cast<DWORD>(mode.size()));
        } else if (key == L"-components" && ++i < count) {
            wstring list = args[i];
            CharLowerBuffW(&list[0], static_cast<DWORD>(list.size()));
            size_t start = 0, end;
            do {
                end = list.find(L',', start);
                auto token = list.substr(start, end - start);
                require(token.find_first_not_of(L" \t") != wstring::npos, L"Пустое имя компонента.");
                token.erase(0, token.find_first_not_of(L" \t"));
                selected.insert(token.substr(0, token.find_last_not_of(L" \t") + 1));
                start = end + 1;
            } while (end != wstring::npos);
        } else throw wstring(L"Неизвестный параметр: ") + key;
    }
    require(mode == L"install" || mode == L"update" || mode == L"repair" || mode == L"check", L"Неизвестный режим.");
    require(!choose || (!quiet && selected.empty() && mode == L"install"), L"Неверные параметры выбора.");
    require(!showPlan || (!quiet && mode == L"check"), L"Неверные параметры проверки.");
}

static bool exists(const wstring& path) { return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES; }
static bool hashMatches(const wstring& path, const wchar_t* expected) {
    auto file = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    HCRYPTPROV provider = 0;
    HCRYPTHASH hash = 0;
    bool ok = CryptAcquireContextW(&provider, nullptr, nullptr, PROV_RSA_AES, CRYPT_VERIFYCONTEXT) &&
              CryptCreateHash(provider, CALG_SHA_256, 0, 0, &hash);
    std::vector<BYTE> buffer(256 * 1024);
    while (ok) {
        DWORD n = 0;
        ok = ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size()), &n, nullptr) != FALSE;
        if (!n) break;
        ok = ok && CryptHashData(hash, buffer.data(), n, 0);
    }
    BYTE digest[32];
    DWORD length = sizeof(digest);
    ok = ok && CryptGetHashParam(hash, HP_HASHVAL, digest, &length, 0) && length == sizeof(digest);
    if (hash) CryptDestroyHash(hash);
    if (provider) CryptReleaseContext(provider, 0);
    CloseHandle(file);
    static const wchar_t hex[] = L"0123456789abcdef";
    for (unsigned i = 0; ok && i < length; ++i)
        ok = expected[i*2] == hex[digest[i] >> 4] && expected[i*2+1] == hex[digest[i] & 15];
    return ok;
}

static wstring binaryVersion(const wstring& path) {
    DWORD ignored;
    std::vector<BYTE> data(GetFileVersionInfoSizeW(path.c_str(), &ignored));
    VS_FIXEDFILEINFO* v = nullptr;
    UINT size;
    if (data.empty() || !GetFileVersionInfoW(path.c_str(), 0, static_cast<DWORD>(data.size()), data.data()) ||
        !VerQueryValueW(data.data(), L"\\", reinterpret_cast<void**>(&v), &size) || size < sizeof(*v)) return L"0.0";
    return to_wstring(HIWORD(v->dwFileVersionMS)) + L"." + to_wstring(LOWORD(v->dwFileVersionMS)) + L"." +
           to_wstring(HIWORD(v->dwFileVersionLS)) + L"." + to_wstring(LOWORD(v->dwFileVersionLS));
}

static wstring msiVersion(const wstring& upgrade, const wstring& product = L"") {
    wstring best;
    auto inspect = [&](const wchar_t* code) {
        if (MsiQueryProductStateW(code) != INSTALLSTATE_DEFAULT) return;
        wchar_t value[64];
        DWORD length = _countof(value);
        require(MsiGetProductInfoW(code, INSTALLPROPERTY_VERSIONSTRING, value, &length) == ERROR_SUCCESS,
                wstring(L"Не удалось прочитать версию MSI ") + code);
        if (best.empty() || version(value) > version(best)) best = value;
    };
    if (!product.empty()) inspect(product.c_str());
    for (DWORD i = 0; ; ++i) {
        wchar_t code[39];
        auto status = MsiEnumRelatedProductsW(upgrade.c_str(), 0, i, code);
        if (status == ERROR_NO_MORE_ITEMS) break;
        require(status == ERROR_SUCCESS, L"Ошибка поиска MSI: " + to_wstring(status));
        inspect(code);
    }
    return best;
}

static wstring minimum(const wstring& a, const wstring& b) {
    if (a.empty() && b.empty()) return {};
    if (a.empty() || b.empty()) return L"0.0";
    return version(a) < version(b) ? a : b;
}

static wstring desktop(const Package& p) {
    wchar_t folder[MAX_PATH];
    const auto n = GetEnvironmentVariableW(os64 && p.arch == L"x64" ? L"ProgramW6432" : L"ProgramFiles", folder, MAX_PATH);
    require(n && n < MAX_PATH, L"Не найден каталог Program Files.");
    const wstring base = wstring(folder) + L"\\dotnet\\";
    auto latest = [&](const wstring& framework, const wstring& probe) {
        wstring best, dir = base + L"shared\\" + framework + L"\\";
        WIN32_FIND_DATAW item{};
        auto handle = FindFirstFileW((dir + L"6.0.*").c_str(), &item);
        if (handle == INVALID_HANDLE_VALUE) return best;
        do {
            wstring s = item.cFileName;
            if (s.size() <= 4 || s.find_first_not_of(L"0123456789", 4) != wstring::npos) continue;
            if (exists(dir + s + L"\\" + probe) && (best.empty() || version(s) > version(best))) best = s;
        } while (FindNextFileW(handle, &item));
        FindClose(handle);
        return best;
    };
    const auto v = minimum(latest(L"Microsoft.NETCore.App", L"coreclr.dll"),
                           latest(L"Microsoft.WindowsDesktop.App", L"PresentationFramework.dll"));
    return !v.empty() && !exists(base + L"dotnet.exe") ? L"0.0" : v;
}

static wstring installed(const Package& p) {
    if (p.component == L"dotnet-6.0") return desktop(p);
    auto found = msiVersion(p.upgrade, p.product);
    const auto dir = systemDir(p.arch == L"x64");
    if (p.component == L"vc14") {
        auto extra = msiVersion(p.additional);
        // A more recent half takes precedence over an incomplete installation.
        for (const auto& v : {found, extra}) if (!v.empty() && version(v) > version(p.available)) return v;
        auto both = minimum(found, extra);
        if (!both.empty() && (version(binaryVersion(dir + L"ucrtbase.dll")) < version(L"10.0.10240") ||
            !exists(dir + L"vcruntime140.dll") || !exists(dir + L"msvcp140.dll"))) return L"0.0";
        return both;
    }
    if (p.component != L"vc2010" || found.empty() || version(found) > version(p.available)) return found;
    const auto prefix = p.path.substr(0, p.path.rfind(L'/') + 1) + L"Win/System" + (p.arch == L"x64" ? L"64/" : L"/");
    wstring lowest;
    for (const auto& file : files) {
        wstring path = file.path;
        if (path.find(prefix) != 0 || path.substr(path.size()-4) != L".dll") continue;
        const auto v = binaryVersion(dir + path.substr(prefix.size()));
        if (lowest.empty() || version(v) < version(lowest)) lowest = v;
    }
    require(!lowest.empty(), L"Отсутствует список DLL VC++ 2010.");
    return lowest;
}

static bool damaged(const Package& p) {
    const auto prefix = p.path.substr(0, p.path.rfind(L'/') + 1);
    for (const auto& file : files) {
        const wstring path = file.path;
        if (path.find(prefix) != 0) continue;
        const auto pos = path.rfind(L'/');
        auto subdir = path.substr(0, pos);
        subdir = subdir.substr(subdir.rfind(L'/') + 1);
        if (_wcsicmp(subdir.c_str(), L"System") && subdir != L"System64") continue;
        const auto target = systemDir(p.arch == L"x64") + path.substr(pos + 1);
        if (exists(target) && !hashMatches(target, file.hash) && binaryVersion(target) == binaryVersion(root + path)) return true;
    }
    return false;
}
struct Result {
    const Package& p;
    wstring before, after, status = L"not-run", reason, code = L"null";
    explicit Result(const Package& package) : p(package), before(installed(package)), after(before) {}
};
static std::vector<Result> results;
static std::vector<wstring> choices;

static wstring label(const wstring& key) {
    if (key == L"vbc") return L"Классические библиотеки VB/C";
    if (key == L"vstor") return L"Среда VSTO для Microsoft Office";
    if (key == L"dotnet-6.0") return L".NET Desktop Runtime 6";
    if (key == L"vc14") return L"Visual C++ 2015–2022";
    return L"Visual C++ " + key.substr(2);
}

static INT_PTR CALLBACK dialog(HWND window, UINT msg, WPARAM w, LPARAM) {
    if (msg == WM_INITDIALOG) {
        for (size_t i = 0; i < choices.size(); ++i) {
            const auto& key = choices[i];
            bool present = false, current = true;
            for (auto& r : results) if (r.p.component == key) {
                present |= !r.before.empty();
                current &= !r.before.empty() && version(r.before) >= version(r.p.available);
            }
            auto title = label(key) + (current ? L" — установлено" : present ? L" — доступно обновление" : L" — нет в системе");
            const int id = 100 + static_cast<int>(i);
            SetDlgItemTextW(window, id, title.c_str());
            CheckDlgButton(window, id, BST_CHECKED);
            ShowWindow(GetDlgItem(window, id), SW_SHOW);
        }
        return TRUE;
    }
    if (msg == WM_COMMAND && LOWORD(w) == IDOK) {
        selected.clear();
        for (size_t i = 0; i < choices.size(); ++i)
            if (IsDlgButtonChecked(window, 100 + static_cast<int>(i)) == BST_CHECKED) selected.insert(choices[i]);
        if (selected.empty()) {
            MessageBoxW(window, L"Выберите хотя бы один компонент.", L"Runtimes AIO", MB_ICONINFORMATION);
            return TRUE;
        }
        EndDialog(window, IDOK);
        return TRUE;
    }
    if (msg == WM_CLOSE || (msg == WM_COMMAND && LOWORD(w) == IDCANCEL)) {
        EndDialog(window, IDCANCEL);
        return TRUE;
    }
    return FALSE;
}

static INT_PTR CALLBACK waitDialog(HWND, UINT msg, WPARAM, LPARAM) { return msg == WM_CLOSE || msg == WM_COMMAND; }
static void update(const wstring& text) {
    if (!progress) return;
    SetDlgItemTextW(progress, 10, text.c_str());
    MSG msg;
    while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageW(&msg); }
}

static void execute(Result& item, const wstring& exe, const wstring& arguments) {
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION process{};
    auto cmd = quote(exe) + L" " + arguments;
    require(CreateProcessW(exe.c_str(), &cmd[0], nullptr, nullptr, FALSE, CREATE_NO_WINDOW, nullptr,
                           root.c_str(), &si, &process) != FALSE, L"Ошибка запуска " + exe);
    CloseHandle(process.hThread);
    DWORD status;
    do {
        status = MsgWaitForMultipleObjects(1, &process.hProcess, FALSE, INFINITE, QS_ALLINPUT);
        if (status == WAIT_OBJECT_0 + 1) update(item.p.name + L" (" + item.p.arch + L")");
    } while (status == WAIT_OBJECT_0 + 1);
    DWORD code = 1;
    const bool done = status == WAIT_OBJECT_0 && GetExitCodeProcess(process.hProcess, &code);
    CloseHandle(process.hProcess);
    require(done, L"Ошибка ожидания установщика.");
    if (item.code == L"null" || code) item.code = to_wstring(code);
    require(code == 0 || code == ERROR_SUCCESS_REBOOT_REQUIRED, item.p.id + L", код " + item.code);
    if (code == ERROR_SUCCESS_REBOOT_REQUIRED) reboot = true;
}

static bool hasPatch(const Package& p) {
    if (p.patch.empty()) return false;
    for (DWORD i = 0; ; ++i) {
        wchar_t code[39];
        auto status = MsiEnumPatchesExW(p.product.c_str(), nullptr, MSIINSTALLCONTEXT_MACHINE,
                                       MSIPATCHSTATE_APPLIED, i, code, nullptr, nullptr, nullptr, nullptr);
        if (status == ERROR_NO_MORE_ITEMS) return false;
        require(status == ERROR_SUCCESS, L"Ошибка проверки исправлений " + p.id);
        if (!_wcsicmp(p.patch.c_str(), code)) return true;
    }
}

static void apply(Result& item) {
    const auto& p = item.p;
    if (!selected.count(p.component)) {
        item.status = L"not-selected"; item.reason = L"Компонент не выбран."; return;
    }
    item.before = item.after = installed(p);
    bool exact = p.product.empty() || MsiQueryProductStateW(p.product.c_str()) == INSTALLSTATE_DEFAULT;
    auto action = decide(mode, p.available, item.before, exact);
    if (action == Action::Missing || action == Action::Newer || action == Action::Current) {
        item.status = L"skipped";
        item.reason = action == Action::Newer ? L"Установлена более новая версия." :
                      action == Action::Missing ? L"Нет установленной версии для обновления." : L"Версия совпадает.";
        return;
    }
    if (mode == L"check") {
        item.status = action == Action::Install ? L"planned-install" : L"planned-update";
        item.reason = action == Action::Install ? L"Будет установлен." : L"Будет обновлён.";
        return;
    }
    update(p.name + L" (" + p.arch + L")");
    auto log = quote(logDir + p.id + L".log");
    auto path = root + p.path;
    std::replace(path.begin(), path.end(), L'/', L'\\');
    item.after.clear();
    if (p.product.empty()) {
        if (p.component == L"dotnet-6.0") {
            const auto dir = systemDir(p.arch == L"x64");
            require(exists(dir + L"vcruntime140.dll") && exists(dir + L"ucrtbase.dll"),
                    L"Сначала установите VC++ v14 и Universal CRT для " + p.arch);
        }
        execute(item, path, (action == Action::Repair ? L"/repair" : L"/install") + wstring(L" /quiet /norestart /log ") + log);
    } else {
        const auto exe = systemDir(true) + L"msiexec.exe";
        auto args = L"/i " + quote(path) + L" /qn /norestart /L*v " + log;
        if (exact) {
            if (hasPatch(p)) execute(item, exe, L"/i " + p.product + L" /qn /norestart /L*v " +
                quote(logDir + p.id + L"-patch.log") + L" MSIPATCHREMOVE=" + p.patch);
            args += mode == L"repair" && damaged(p) ? L" REINSTALL=ALL REINSTALLMODE=vemus" : L" REINSTALL=ALL REINSTALLMODE=vomus";
        }
        execute(item, exe, args);
    }
    item.after = installed(p);
    if (item.after.empty() || version(item.after) < version(p.available)) {
        require(item.code == L"3010", L"Не подтверждена установка " + p.id);
        item.status = L"pending-reboot";
        item.reason = L"После перезагрузки повторите проверку.";
    } else {
        item.status = action == Action::Install ? L"installed" : action == Action::Update ? L"updated" : L"repaired";
        item.reason = action == Action::Install ? L"Установлено." : action == Action::Update ? L"Обновлено." : L"Восстановлено.";
    }
}

static wstring json(const wstring& value) {
    wstring s;
    for (auto c : value) {
        if (c == L'\\' || c == L'"') s += L'\\';
        s += c < L' ' ? L' ' : c;
    }
    return quote(s);
}

static void save(const wchar_t* name, const wstring& text) {
    auto n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.c_str(), -1, nullptr, 0, nullptr, nullptr);
    require(n > 0, L"Ошибка кодировки отчёта.");
    std::vector<char> bytes(n);
    WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.c_str(), -1, bytes.data(), n, nullptr, nullptr);
    HANDLE f = CreateFileW((logDir + name).c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    require(f != INVALID_HANDLE_VALUE, L"Не удалось создать отчёт.");
    DWORD written;
    const bool ok = WriteFile(f, bytes.data(), n - 1, &written, nullptr) && written == static_cast<DWORD>(n - 1);
    CloseHandle(f);
    require(ok, L"Не удалось сохранить отчёт.");
}

static wstring report(const wstring& error) {
    wstring data = L"{\"schema\":1,\"build\":" + to_wstring(build) + L",\"mode\":" + json(mode) +
        L",\"success\":" + (error.empty() ? L"true" : L"false") + L",\"rebootRequired\":" + (reboot ? L"true" : L"false") +
        L",\"error\":" + json(error) + L",\"removedBundles\":[],\"packages\":[";
    wstring summary = mode == L"check" ? L"Проверка состава" : L"Результат установки";
    for (const auto& r : results) {
        const auto& p = r.p;
        if (data.back() != L'[') data += L",";
        data += L"{\"id\":" + json(p.id) + L",\"name\":" + json(p.name) + L",\"arch\":" + json(p.arch) +
                L",\"available\":" + json(p.available) + L",\"before\":" + json(r.before) + L",\"after\":" + json(r.after) +
                L",\"status\":" + json(r.status) + L",\"reason\":" + json(r.reason) + L",\"exitCode\":" + r.code + L"}";
        if (r.status != L"not-selected") summary += L"\r\n" + label(p.component) + L" " + p.arch + L" " + p.available + L" — " + r.reason;
    }
    if (!error.empty()) summary += L"\r\nОшибка: " + error;
    if (reboot) summary += L"\r\nТребуется перезагрузка Windows.";
    save(L"report.json", data + L"]}");
    save(L"report.txt", L"\ufeff" + summary);
    return summary;
}

static void createLog() {
    wchar_t dir[MAX_PATH];
    require(SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr, SHGFP_TYPE_CURRENT, dir)), L"Не найден ProgramData.");
    auto base = wstring(dir) + L"\\civisrom\\VisualCppRedist\\logs";
    SHCreateDirectoryExW(nullptr, base.c_str(), nullptr);
    SYSTEMTIME t;
    GetLocalTime(&t);
    wchar_t name[80];
    swprintf_s(name, L"\\%04u%02u%02u-%02u%02u%02u-%03u-%lu", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute,
               t.wSecond, t.wMilliseconds, GetCurrentProcessId());
    require(CreateDirectoryW((base + name).c_str(), nullptr) != FALSE, L"Не удалось создать журнал установки.");
    logDir = base + name + L"\\";
}

static bool approved(const wstring& key) {
    if (key != L"vc14" && key != L"vstor" && key != L"dotnet-6.0") return true;
    for (const auto& entry : validated) if (build == entry.build && entry.component == key) return true;
    return false;
}

static int run(int argc, wchar_t** argv) {
    for (int i = 1; i < argc; ++i) if (!_wcsicmp(argv[i], L"-Quiet")) quiet = true;
    auto os = detect();
    if (os == Platform::Modern) return 80; // Installer.cmd continues with the original, native-bitness PowerShell entry.
    parse(argc, argv);
    createLog();
    require(os == Platform::Legacy, L"Нужна Windows 7 SP1, 8, 8.1 или Windows 10 и новее (x86/x64).");
    require(mode == L"check" || IsUserAnAdmin(), L"Запустите установщик от имени администратора.");
    wchar_t dir[MAX_PATH];
    auto n = GetModuleFileNameW(nullptr, dir, MAX_PATH);
    require(n > 0 && n < MAX_PATH, L"Не найден каталог установщика.");
    root = wstring(dir).substr(0, wstring(dir).rfind(L'\\') + 1);
    n = GetWindowsDirectoryW(dir, MAX_PATH);
    require(n > 0 && n < MAX_PATH, L"Не найден каталог Windows.");
    windows = dir;
    const bool interactive = !quiet && (mode != L"check" || showPlan);
    if (interactive) progress = CreateDialogW(nullptr, MAKEINTRESOURCEW(2), nullptr, waitDialog);
    update(L"Проверка целостности файлов…");
    for (const auto& file : files) {
        require(hashMatches(root + file.path, file.hash), wstring(L"Повреждён файл ") + file.path);
        update(L"Проверка целостности файлов…");
    }
    DWORD full = 0, bytes = sizeof(full);
    const bool framework = RegGetValueW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\NET Framework Setup\\NDP\\v4\\Full",
        L"Install", RRF_RT_REG_DWORD, nullptr, &full, &bytes) == ERROR_SUCCESS && full == 1;
    const bool dllSearch = GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "AddDllDirectory") != nullptr;
    const bool ucrt = build != 7601 || (exists(systemDir(false) + L"ucrtbase.dll") &&
        (!os64 || exists(systemDir(true) + L"ucrtbase.dll")));
    for (const auto& p : packages) {
        if (!applicable(p.component, p.arch == L"x64", os64, build, framework, dllSearch)) continue;
        if ((!approved(p.component) || !readyByDefault(p.component, build, ucrt)) && !selected.count(p.component)) continue;
        results.emplace_back(p);
        if (std::find(choices.begin(), choices.end(), p.component) == choices.end()) choices.push_back(p.component);
    }
    for (const auto& key : selected)
        require(std::find(choices.begin(), choices.end(), key) != choices.end(), L"Компонент недоступен: " + key);
    if (choose) {
        ShowWindow(progress, SW_HIDE);
        auto answer = DialogBoxW(nullptr, MAKEINTRESOURCEW(1), nullptr, dialog);
        require(answer != -1, L"Не удалось открыть окно выбора компонентов.");
        if (answer == IDCANCEL) return 0;
        ShowWindow(progress, SW_SHOW);
    } else if (selected.empty()) selected.insert(choices.begin(), choices.end());
    for (auto& item : results) {
        try { apply(item); }
        catch (const wstring& message) { item.status = L"failed"; item.reason = message; throw; }
        if (item.status == L"pending-reboot") break;
    }
    if (progress) DestroyWindow(progress);
    auto text = report(L"");
    if (interactive) MessageBoxW(nullptr, (text + L"\r\n\r\n" + logDir).c_str(), L"Runtimes AIO", MB_ICONINFORMATION);
    return reboot ? 3010 : 0;
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    int count = 0;
    auto args = CommandLineToArgvW(GetCommandLineW(), &count);
    wstring error;
    try {
        require(args != nullptr, L"Не удалось прочитать параметры.");
        return run(count, args);
    } catch (const wstring& message) { error = message; }
      catch (const std::exception&) { error = L"Ошибка чтения данных о пакетах."; }
    if (progress) DestroyWindow(progress);
    if (!logDir.empty()) { try { report(error); } catch (...) {} }
    if (!quiet && (mode != L"check" || showPlan))
        MessageBoxW(nullptr, (error + L"\r\n" + logDir).c_str(), L"Runtimes AIO", MB_ICONERROR);
    return 1;
}
