// Writes a 64-bit Windows console program or DLL from generated code and data.

#include <string.h>

#include <algorithm>

#include "image.hpp"

namespace {

constexpr uint32_t kSectionAlign = 0x1000;
constexpr uint32_t kFileAlign = 0x200;
constexpr uint32_t kHeaderSize = 0x400;
constexpr uint64_t kImageBase = 0x140000000ull;

const char* const kImportNames[kImportCount] = {
    "GetStdHandle", "WriteFile", "ExitProcess", "GetProcessHeap", "HeapAlloc", "HeapFree", "SetConsoleOutputCP",
    "ReadFile", "Sleep", "GetTickCount64", "GetNumberOfConsoleInputEvents", "ReadConsoleInputW", "GetConsoleMode", "SetConsoleMode",
    "AcquireSRWLockExclusive", "ReleaseSRWLockExclusive", "GetCurrentThreadStackLimits", "HeapCreate", "HeapDestroy",
    "ReadConsoleW", "GetCommandLineW", "WideCharToMultiByte", "LocalFree", "QueryPerformanceCounter",
};

uint32_t align_up(uint32_t v, uint32_t a) { return (v + a - 1) / a * a; }

void put(Bytes& b, uint64_t v, int size) {
    for (int i = 0; i < size; i++) b.push_back(static_cast<uint8_t>(v >> (8 * i)));
}
void u16(Bytes& b, uint64_t v) { put(b, v, 2); }
void u32(Bytes& b, uint64_t v) { put(b, v, 4); }
void u64(Bytes& b, uint64_t v) { put(b, v, 8); }

void patch32(Bytes& b, size_t at, uint32_t v) {
    for (int i = 0; i < 4; i++) b[at + i] = static_cast<uint8_t>(v >> (8 * i));
}
void patch64(Bytes& b, size_t at, uint64_t v) {
    for (int i = 0; i < 8; i++) b[at + i] = static_cast<uint8_t>(v >> (8 * i));
}
void pad(Bytes& b, size_t a) {
    while (b.size() % a) b.push_back(0);
}

struct Imports {
    uint32_t directory = 0, directory_size = 0, iat = 0, iat_size = 0;
};

// The import tables go at the end of the read-only data, at `rva`. All address
// tables come first and side by side: an import is found by its place among them.
Imports add_imports(Bytes& rdata, uint32_t rva, const std::vector<Library>& others) {
    std::vector<Library> libraries{{"KERNEL32.dll", {kImportNames, kImportNames + kImportCount}}};
    libraries.insert(libraries.end(), others.begin(), others.end());

    Imports r;
    pad(rdata, 16);
    auto table = [&](const Library& l) { return (l.functions.size() + 1) * 8; };
    auto reserve = [&](std::vector<size_t>& at) {
        for (const Library& l : libraries) {
            at.push_back(rdata.size());
            rdata.resize(rdata.size() + table(l), 0);
        }
    };
    std::vector<size_t> iat, lookup;
    reserve(iat);
    r.iat = rva + static_cast<uint32_t>(iat[0]);
    r.iat_size = static_cast<uint32_t>(rdata.size() - iat[0]);
    reserve(lookup);

    std::vector<uint32_t> names;
    for (size_t n = 0; n < libraries.size(); n++) {
        for (size_t i = 0; i < libraries[n].functions.size(); i++) {
            pad(rdata, 2);
            uint32_t entry = rva + static_cast<uint32_t>(rdata.size());
            u16(rdata, 0);  // hint
            const std::string& f = libraries[n].functions[i];
            rdata.insert(rdata.end(), f.begin(), f.end());
            rdata.push_back(0);
            patch64(rdata, iat[n] + 8 * i, entry);
            patch64(rdata, lookup[n] + 8 * i, entry);
        }
        names.push_back(rva + static_cast<uint32_t>(rdata.size()));
        const std::string& l = libraries[n].name;
        rdata.insert(rdata.end(), l.begin(), l.end());
        rdata.push_back(0);
    }

    pad(rdata, 4);
    r.directory = rva + static_cast<uint32_t>(rdata.size());
    for (size_t n = 0; n < libraries.size(); n++) {
        u32(rdata, rva + lookup[n]);
        u32(rdata, 0);
        u32(rdata, 0);
        u32(rdata, names[n]);
        u32(rdata, rva + iat[n]);
    }
    rdata.resize(rdata.size() + 20, 0);  // end of the list
    r.directory_size = static_cast<uint32_t>(20 * (libraries.size() + 1));
    return r;
}

// The table of what a DLL offers. Windows searches the names by halving, so they
// must be in byte order.
void add_exports(Bytes& rdata, uint32_t rva, uint32_t text_rva, Image& image, uint32_t& at, uint32_t& size) {
    std::sort(image.exports.begin(), image.exports.end());
    const uint32_t n = static_cast<uint32_t>(image.exports.size());
    pad(rdata, 4);
    const uint32_t start = static_cast<uint32_t>(rdata.size());
    at = rva + start;
    const uint32_t functions = 40, names = functions + 4 * n, ordinals = names + 4 * n;
    uint32_t strings = ordinals + 2 * n;

    u32(rdata, 0);
    u32(rdata, 0);
    u32(rdata, 0);
    u32(rdata, at + strings);  // the DLL's own name
    u32(rdata, 1);             // first ordinal
    u32(rdata, n);
    u32(rdata, n);
    u32(rdata, at + functions);
    u32(rdata, at + names);
    u32(rdata, at + ordinals);
    for (const auto& e : image.exports) u32(rdata, text_rva + e.second);
    strings += static_cast<uint32_t>(image.name.size() + 1);
    for (const auto& e : image.exports) {
        u32(rdata, at + strings);
        strings += static_cast<uint32_t>(e.first.size() + 1);
    }
    for (uint32_t i = 0; i < n; i++) u16(rdata, i);
    auto put_string = [&](const std::string& s) {
        rdata.insert(rdata.end(), s.begin(), s.end());
        rdata.push_back(0);
    };
    put_string(image.name);
    for (const auto& e : image.exports) put_string(e.first);
    size = static_cast<uint32_t>(rdata.size()) - start;
}

struct Section {
    const char* name;
    uint32_t rva;
    uint32_t virtual_size;
    uint32_t file_offset;
    uint32_t file_size;
    uint32_t flags;
};

}  // namespace

Bytes write_pe(Image image) {
    // Guard the 32-bit arithmetic below.
    if (image.text.size() > (1u << 28) || image.rdata.size() > (1u << 28)) return {};

    const uint32_t text_rva = kSectionAlign;
    const uint32_t text_size = static_cast<uint32_t>(image.text.size());
    const uint32_t rdata_rva = text_rva + align_up(text_size, kSectionAlign);
    Imports imports = add_imports(image.rdata, rdata_rva, image.libraries);
    uint32_t exports_at = 0, exports_size = 0;
    if (image.dll) add_exports(image.rdata, rdata_rva, text_rva, image, exports_at, exports_size);
    const uint32_t rdata_size = static_cast<uint32_t>(image.rdata.size());
    const uint32_t data_rva = rdata_rva + align_up(rdata_size, kSectionAlign);
    const uint32_t reloc_rva = data_rva + align_up(image.data_size, kSectionAlign);

    for (const Fixup& f : image.fixups) {
        uint32_t target = f.target == Fixup::RData ? rdata_rva + f.offset
                          : f.target == Fixup::Data ? data_rva + f.offset
                                                    : imports.iat + 8 * f.offset;
        patch32(image.text, f.at, target - (text_rva + f.at + 4));
    }

    // The code refers to everything relative to itself, so there is nothing to
    // relocate. An empty block still lets Windows load it at a random address.
    Bytes reloc;
    u32(reloc, text_rva);
    u32(reloc, 12);
    u16(reloc, 0);
    u16(reloc, 0);

    Section sections[] = {
        {".text", text_rva, text_size, 0, align_up(text_size, kFileAlign), 0x60000020},
        {".rdata", rdata_rva, rdata_size, 0, align_up(rdata_size, kFileAlign), 0x40000040},
        {".data", data_rva, image.data_size, 0, 0, 0xC0000040},
        {".reloc", reloc_rva, static_cast<uint32_t>(reloc.size()), 0, align_up(static_cast<uint32_t>(reloc.size()), kFileAlign), 0x42000040},
    };
    uint32_t offset = kHeaderSize;
    for (Section& s : sections) {
        if (s.file_size) s.file_offset = offset;
        offset += s.file_size;
    }
    const uint32_t image_size = reloc_rva + align_up(static_cast<uint32_t>(reloc.size()), kSectionAlign);

    Bytes out;
    out.reserve(offset);
    // DOS header: only the signature and the offset of the real header matter.
    out.resize(64, 0);
    out[0] = 'M';
    out[1] = 'Z';
    patch32(out, 0x3C, 64);

    u32(out, 0x00004550);  // "PE"
    u16(out, 0x8664);      // x86-64
    u16(out, 4);           // sections
    u32(out, 0);           // no timestamp, so the same source gives the same file
    u32(out, 0);
    u32(out, 0);
    u16(out, 240);     // optional header size
    u16(out, image.dll ? 0x2022 : 0x0022);  // executable, large address aware, DLL

    u16(out, 0x20B);  // PE32+
    put(out, 1, 1);
    put(out, 0, 1);
    u32(out, sections[0].file_size);
    u32(out, sections[1].file_size + sections[3].file_size);
    u32(out, 0);
    u32(out, text_rva + image.entry);
    u32(out, text_rva);
    u64(out, image.dll ? kImageBase + 0x40000000 : kImageBase);
    u32(out, kSectionAlign);
    u32(out, kFileAlign);
    u16(out, 6);  // Windows 8 or later
    u16(out, 2);
    u16(out, 0);
    u16(out, 0);
    u16(out, 6);
    u16(out, 2);
    u32(out, 0);
    u32(out, image_size);
    u32(out, kHeaderSize);
    u32(out, 0);       // checksum
    u16(out, 3);       // console
    u16(out, 0x8160);  // high-entropy ASLR, ASLR, no-execute data, terminal aware
    u64(out, image.stack_reserve);
    u64(out, 0x10000);
    u64(out, 0x100000);
    u64(out, 0x1000);
    u32(out, 0);
    u32(out, 16);
    for (int i = 0; i < 16; i++) {
        uint32_t rva = 0, size = 0;
        if (i == 0) rva = exports_at, size = exports_size;
        if (i == 1) rva = imports.directory, size = imports.directory_size;
        if (i == 5) rva = reloc_rva, size = static_cast<uint32_t>(reloc.size());
        if (i == 12) rva = imports.iat, size = imports.iat_size;
        u32(out, rva);
        u32(out, size);
    }

    for (const Section& s : sections) {
        char name[8] = {0};
        memcpy(name, s.name, strlen(s.name));
        out.insert(out.end(), name, name + 8);
        u32(out, s.virtual_size);
        u32(out, s.rva);
        u32(out, s.file_size);
        u32(out, s.file_offset);
        u32(out, 0);
        u32(out, 0);
        u16(out, 0);
        u16(out, 0);
        u32(out, s.flags);
    }
    out.resize(kHeaderSize, 0);

    const Bytes* bodies[] = {&image.text, &image.rdata, nullptr, &reloc};
    for (int i = 0; i < 4; i++) {
        if (!bodies[i]) continue;
        size_t end = out.size() + sections[i].file_size;
        out.insert(out.end(), bodies[i]->begin(), bodies[i]->end());
        out.resize(end, 0);
    }
    return out;
}
