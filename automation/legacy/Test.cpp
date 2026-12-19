#include "Policy.h"
#include <cassert>
#include <cstdio>

int main() {
    using P = Platform;
    assert(platform(6, 1, 7600, 0, true, true) == P::Unsupported);
    assert(platform(6, 1, 7601, 0, true, true) == P::Unsupported);
    assert(platform(6, 1, 7601, 1, true, true) == P::Legacy);
    assert(platform(6, 2, 9200, 0, true, true) == P::Legacy);
    assert(platform(6, 3, 9600, 0, true, true) == P::Legacy);
    assert(platform(6, 3, 9600, 0, false, true) == P::Unsupported);
    assert(platform(10, 0, 19045, 0, true, false) == P::Unsupported);
    for (unsigned build : {19045u, 22631u, 20348u, 26100u})
        assert(platform(10, 0, build, 0, build < 20000 || build == 22631, true) == P::Modern);
    for (unsigned build : {7601u, 9200u, 9600u}) {
        assert(readyByDefault(L"vc2010", build, false));
        assert(readyByDefault(L"vstor", build, false));
        for (const auto* key : {L"vc14", L"dotnet-6.0"}) {
            assert(readyByDefault(key, build, true));
            assert(readyByDefault(key, build, false) == (build != 7601));
        }
        for (bool os64 : {false, true}) {
            assert(applicable(L"vc2005", false, os64, build, false, false));
            assert(applicable(L"vc14", true, os64, build, false, false) == os64);
            assert(!applicable(L"vstor", !os64, os64, build, true, true));
            assert(!applicable(L"vstor", os64, os64, build, false, true));
            assert(applicable(L"vstor", os64, os64, build, true, true) == (build != 9200));
            assert(applicable(L"dotnet-6.0", false, os64, build, true, false) == (build == 9600));
            assert(applicable(L"dotnet-6.0", false, os64, build, true, true) == (build != 9200));
        }
    }
    for (auto mode : {L"install", L"update", L"repair", L"check"}) {
        assert(decide(mode, L"14.44.35211", L"14.52.37029", true) == Action::Newer);
        assert(decide(mode, L"10.0.40219.473", L"10.0.40219.325", true) == Action::Update);
        assert(decide(mode, L"6.0.36", L"6.0.9", false) == Action::Update);
        assert(decide(mode, L"14.44.35211", L"14.44.35211.0", false) == Action::Current);
    }
    assert(decide(L"update", L"14.44.35211", L"", false) == Action::Missing);
    assert(decide(L"update", L"14.44.35211", L"0.0", false) == Action::Update);
    assert(decide(L"repair", L"6.0.36", L"6.0.36", true) == Action::Repair);
    assert(decide(L"repair", L"6.0.36", L"", false) == Action::Install);
    try { version(L"6.0.x"); return 1; } catch (const std::invalid_argument&) {}
    std::puts("Platform and package policy OK");
}
