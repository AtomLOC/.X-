// What code generation hands to the .exe writer.
#pragma once
#include <stdint.h>
#include <string>
#include <utility>
#include <vector>

using Bytes = std::vector<uint8_t>;

// Windows functions the runtime calls, all from kernel32.dll.
enum Import {
    kGetStdHandle,
    kWriteFile,
    kExitProcess,
    kGetProcessHeap,
    kHeapAlloc,
    kHeapFree,
    kSetConsoleOutputCP,
    kReadFile,
    kSleep,
    kGetTickCount64,
    kGetNumberOfConsoleInputEvents,
    kReadConsoleInputW,
    kGetConsoleMode,
    kSetConsoleMode,
    kAcquireLock,
    kReleaseLock,
    kStackLimits,
    kHeapCreate,
    kHeapDestroy,
    kReadConsoleW,
    kGetCommandLineW,
    kWideCharToMultiByte,
    kLocalFree,
    kQueryPerformanceCounter,
    kImportCount,
};

// A 32-bit, instruction-relative reference that can only be filled in once the
// sections have addresses. The reference always ends its instruction.
struct Fixup {
    enum Target { RData, Data, Iat };
    Target target;
    uint32_t at;      // offset of the 4 bytes within the code
    uint32_t offset;  // offset within the target, or the import number
};

// Another library the program calls into.
struct Library {
    std::string name;
    std::vector<std::string> functions;
};

struct Image {
    Bytes text;
    Bytes rdata;
    uint32_t data_size = 0;
    uint32_t entry = 0;  // offset of the first instruction within text
    uint32_t stack_reserve = 0;
    std::vector<Fixup> fixups;
    std::vector<Library> libraries;  // besides kernel32; their slots follow its
    bool dll = false;
    std::string name;  // a DLL's own file name
    std::vector<std::pair<std::string, uint32_t>> exports;  // name, offset in text
};

Bytes write_pe(Image image);
