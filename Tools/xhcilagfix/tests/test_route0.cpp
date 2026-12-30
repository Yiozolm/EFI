#include "route0.hpp"
#include <array>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>

namespace R = XhciLagFix::AllRoute0;

struct TRB { uint32_t word[4]; };
struct TD { uintptr_t array; uint32_t capacity, reserved; uint64_t dma; uintptr_t next; };
static_assert(offsetof(TD, next) == R::TDNext, "TD ABI");

enum Kind { Control, Isochronous, Bulk, Interrupt };

template <typename T>
static void put(void *base, size_t off, T val) {
    std::memcpy(reinterpret_cast<uint8_t *>(base) + off, &val, sizeof(val));
}

struct Node {
    alignas(16) std::array<TRB, 16> trbs{};
    alignas(16) TD td{};
};

struct Fixture {
    alignas(16) std::array<uint8_t, 0x100> request{};
    alignas(16) std::array<uintptr_t, 2> queue{};
    std::vector<Node> nodes;

    explicit Fixture(size_t segments = 1, Kind kind = Bulk) : nodes(segments) {
        for (size_t s = 0; s < segments; s++) {
            nodes[s].td.array = reinterpret_cast<uintptr_t>(nodes[s].trbs.data());
            nodes[s].td.capacity = 16;
            nodes[s].td.dma = 0x100000 + s * 0x100;
            nodes[s].td.next = (s + 1 < segments) ? reinterpret_cast<uintptr_t>(&nodes[s + 1].td) : 0;
            if (kind == Control) {
                set(s, 0, 2, 1, 8, 1);
                set(s, 1, 3, 1, 64, 1);
                set(s, 2, 4, 1, 0, 1);
                set(s, 3, 6, 1, 0, 1);
            } else if (kind == Isochronous) {
                for (size_t i = 0; i < 8; i++) set(s, i, 5, 2, 192, 1);
                set(s, 8, 6, 2, 0, 1);
            } else if (kind == Interrupt) {
                set(s, 0, 1, 1, 16, 1);
                set(s, 1, 7, 1, 0, 1);
                set(s, 2, 8, 1, 0, 1);
                set(s, 3, 6, 1, 0, 1);
            } else {
                set(s, 0, 1, 1, 512, 1);
                set(s, 1, 1, 1, 512, 1);
                set(s, 2, 7, 1, 0, 1);
                set(s, 3, 6, 1, 0, 1);
            }
        }
        queue[0] = reinterpret_cast<uintptr_t>(&nodes[0].td);
        put(request.data(), R::RequestQueue, reinterpret_cast<uintptr_t>(queue.data()));
    }

    void set(size_t seg, size_t idx, uint32_t type, uint32_t target, uint32_t low, uint32_t cycle) {
        nodes[seg].trbs[idx].word[0] = 0xdead0000U + static_cast<uint32_t>(idx);
        nodes[seg].trbs[idx].word[1] = 0xbeef0000U + static_cast<uint32_t>(seg);
        nodes[seg].trbs[idx].word[2] = (target << 22) | (low & ~R::TargetMask);
        nodes[seg].trbs[idx].word[3] = (type << 10) | (cycle & 1U) | 0x20U;
    }

    bool route() { return R::rewritePreparedQueue(request.data()); }
};

static unsigned cases = 0;

static void unchanged(const Fixture &f, const std::vector<Node> &before) {
    assert(f.nodes.size() == before.size());
    for (size_t i = 0; i < f.nodes.size(); i++) {
        assert(!std::memcmp(&f.nodes[i].td, &before[i].td, sizeof(TD)));
        assert(!std::memcmp(f.nodes[i].trbs.data(), before[i].trbs.data(), sizeof(f.nodes[i].trbs)));
    }
}

static void routed(const Fixture &f, const std::vector<Node> &before, bool ok) {
    assert(ok);
    for (size_t i = 0; i < f.nodes.size(); i++) {
        assert(!std::memcmp(&f.nodes[i].td, &before[i].td, sizeof(TD)));
        for (size_t t = 0; t < 16; t++) {
            const auto &old = before[i].trbs[t], &now = f.nodes[i].trbs[t];
            assert(old.word[0] == now.word[0] && old.word[1] == now.word[1] && old.word[3] == now.word[3]);
            assert(now.word[2] == (old.word[2] & ~R::TargetMask));
        }
    }
}

template <class Mutate>
static void rejected(const char *name, Mutate mutate) {
    Fixture f(2);
    mutate(f);
    const auto before = f.nodes;
    const auto out = f.route();
    assert(!out);
    unchanged(f, before);
    ++cases;
    std::printf("PASS reject without partial mutation: %s\n", name);
}

int main() {
    for (auto type : {Control, Isochronous, Bulk, Interrupt}) {
        for (size_t segments : {size_t(1), size_t(3), size_t(R::MaxTDs)}) {
            Fixture f(segments, type);
            const auto before = f.nodes;
            const auto reqBefore = f.request;
            const auto queueBefore = f.queue;
            const auto out = f.route();
            routed(f, before, out);
            assert(f.request == reqBefore && f.queue == queueBefore);
            const auto zero = f.nodes;
            const auto twice = f.route();
            assert(twice);
            unchanged(f, zero);
            ++cases;
        }
    }
    assert(!R::rewritePreparedQueue(reinterpret_cast<void *>(1)));
    ++cases;
    rejected("zero capacity in later TD", [](Fixture &f) { f.nodes[1].td.capacity = 0; });
    rejected("over-capacity later TD", [](Fixture &f) { f.nodes[1].td.capacity = R::MaximumCapacity + 1; });
    rejected("unexpected reserved TRB", [](Fixture &f) { f.set(1, 0, 9, 1, 0x123, 1); });
    rejected("command TRB in transfer queue", [](Fixture &f) { f.set(1, 0, 23, 1, 0x123, 1); });
    rejected("missing final Link", [](Fixture &f) { f.nodes[1].trbs[3] = {}; });
    rejected("valid entry following terminal Link", [](Fixture &f) { f.set(1, 4, 1, 1, 0x123, 1); });
    rejected("duplicate Link", [](Fixture &f) { f.set(1, 4, 6, 1, 0, 0); });
    rejected("nonzero supposedly unused TRB", [](Fixture &f) { f.nodes[1].trbs[15].word[0] = 123; });
    rejected("zero TRB type but live control bits", [](Fixture &f) { f.nodes[1].trbs[15].word[3] = 1; });
    rejected("misaligned later TRB array", [](Fixture &f) { f.nodes[1].td.array++; });
    rejected("null later TRB array", [](Fixture &f) { f.nodes[1].td.array = 0; });
    rejected("misaligned next TD", [](Fixture &f) { f.nodes[0].td.next++; });
    rejected("self cycle", [](Fixture &f) { f.nodes[1].td.next = reinterpret_cast<uintptr_t>(&f.nodes[1].td); });
    rejected("backward queue cycle", [](Fixture &f) { f.nodes[1].td.next = reinterpret_cast<uintptr_t>(&f.nodes[0].td); });
    rejected("null queue", [](Fixture &f) { put<uintptr_t>(f.request.data(), R::RequestQueue, 0); });
    rejected("misaligned queue", [](Fixture &f) { put(f.request.data(), R::RequestQueue, reinterpret_cast<uintptr_t>(f.queue.data()) + 1); });
    rejected("empty queue head", [](Fixture &f) { f.queue[0] = 0; });
    {
        Fixture f(R::MaxTDs + 1);
        const auto before = f.nodes;
        assert(!f.route());
        unchanged(f, before);
        ++cases;
    }
    {
        Fixture f;
        put<uintptr_t>(f.request.data(), R::RequestPreviousTD, 0x1234);
        const auto before = f.nodes;
        assert(!f.route());
        unchanged(f, before);
        ++cases;
    }
    {
        assert(!R::rewritePreparedQueue(nullptr));
        ++cases;
    }
    {
        Fixture f;
        f.nodes[0].trbs[0].word[2] &= ~R::TargetMask;
        const auto before = f.nodes;
        routed(f, before, f.route());
        ++cases;
    }
    for (uint32_t capacity : {8U, 32U, 256U}) {
        alignas(16) std::array<uint8_t, 0x100> request{};
        alignas(16) std::array<TRB, 256> array{};
        TD td{reinterpret_cast<uintptr_t>(array.data()), capacity, 0, 0, 0};
        alignas(16) uintptr_t queue = reinterpret_cast<uintptr_t>(&td);
        put(request.data(), R::RequestQueue, reinterpret_cast<uintptr_t>(&queue));
        const uint32_t types[] = {2, 3, 4, 5, 1, 7, 8, 6};
        for (unsigned i = 0; i < 8; i++) {
            put(&array[i], 8, uint32_t((2U << 22) | 123));
            put(&array[i], 12, uint32_t(types[i] << 10));
        }
        assert(R::rewritePreparedQueue(request.data()));
        for (unsigned i = 0; i < 8; i++) {
            assert(XhciLagFix::loadField<uint32_t>(&array[i], 8) == 123);
            assert(XhciLagFix::loadField<uint32_t>(&array[i], 12) == (types[i] << 10));
        }
        ++cases;
    }
    std::printf("PASS route0: %u cases\n", cases);
    return 0;
}
