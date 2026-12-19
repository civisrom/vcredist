#pragma once
#include <array>
#include <string>
#include <stdexcept>

using std::wstring;

// RtlGetVersion returns the real system version even without a compatibility manifest.
enum class Platform { Unsupported, Legacy, Modern };
inline Platform platform(unsigned major, unsigned minor, unsigned build, unsigned sp,
                         bool workstation, bool x86OrAmd64) {
    if (!x86OrAmd64) return Platform::Unsupported;
    if (major >= 10) return Platform::Modern;
    if (major == 6 && workstation &&
        ((minor == 1 && build == 7601 && sp >= 1) || (minor == 2 && build == 9200) ||
         (minor == 3 && build == 9600))) return Platform::Legacy;
    return Platform::Unsupported;
}

inline bool applicable(const wstring& component, bool package64, bool os64, unsigned build,
                       bool framework4, bool dllSearchApi) {
    if (package64 && !os64) return false;
    if (component == L"vstor") return build != 9200 && os64 == package64 && framework4;
    if (component == L"dotnet-6.0") return build == 9600 || (build == 7601 && dllSearchApi);
    return true;
}

// Keep the automatic Windows 7 installation independent of Windows Update.
inline bool readyByDefault(const wstring& component, unsigned build, bool ucrt) {
    return build != 7601 || ucrt || (component != L"vc14" && component != L"dotnet-6.0");
}

// Normalize three- and four-part MSI/DLL versions. Missing is distinct from
// an installed, incomplete set (0.0), particularly in update-only mode.
using Version = std::array<unsigned, 4>;
inline Version version(const wstring& text) {
    Version result{};
    size_t index = 0;
    bool digits = false;
    for (auto c : text) {
        if (c == L'.' && digits && index < 3) { ++index; digits = false; }
        else if (c >= L'0' && c <= L'9' && result[index] <= 6553) {
            result[index] = 10 * result[index] + (c - L'0');
            digits = true;
        } else throw std::invalid_argument("version");
    }
    if (!digits || !index) throw std::invalid_argument("version");
    return result;
}

enum class Action { Missing, Newer, Current, Install, Update, Repair };
inline Action decide(const wstring& mode, const wstring& available, const wstring& installed, bool exact) {
    if (installed.empty()) return mode == L"update" ? Action::Missing : Action::Install;
    const auto have = version(installed), want = version(available);
    if (have > want) return Action::Newer;
    if (have < want) return Action::Update;
    return mode == L"repair" && exact ? Action::Repair : Action::Current;
}
