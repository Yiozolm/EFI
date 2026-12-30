#include "iso_ring0.hpp"
#include <cassert>
#include <cstdio>

using namespace XhciLagFix::IsoRing0;

int main() {
    // 1. IrqTimeTable: record, update, freshness, expiry, backwards clock, erase, reuse
    IrqTimeTable tbl;
    void *c0 = reinterpret_cast<void *>(0x1000);
    void *c1 = reinterpret_cast<void *>(0x2000);

    assert(tbl.loadFresh(c0, 1000, 500) == 0);
    tbl.record(c0, 1000);
    tbl.record(c1, 2000);
    assert(tbl.loadFresh(c0, 1200, 500) == 1000);
    assert(tbl.loadFresh(c0, 1500, 500) == 1000);
    assert(tbl.loadFresh(c0, 1501, 500) == 0); // stale
    assert(tbl.loadFresh(c0, 999, 500) == 0);  // clock < ts
    assert(tbl.loadFresh(c1, 2100, 500) == 2000);

    tbl.record(c0, 1800); // update existing slot in-place
    assert(tbl.loadFresh(c0, 1900, 500) == 1800);

    tbl.erase(c0);
    assert(tbl.loadFresh(c0, 1900, 500) == 0);
    assert(tbl.loadFresh(c1, 2100, 500) == 2000);

    // Fill all MaxControllers slots and verify reuse after erase
    for (size_t i = 0; i < MaxControllers + 4; i++) {
        tbl.record(reinterpret_cast<void *>(0x10000 + i * 0x10), 5000 + i);
    }
    tbl.erase(c1);
    void *cNew = reinterpret_cast<void *>(0x99990);
    tbl.record(cNew, 7777);
    assert(tbl.loadFresh(cNew, 7800, 500) == 7777);

    // 2. PrimaryFrame dirty deduplication & overflow
    PrimaryFrame f;
    bool dup = false;
    void *r0 = reinterpret_cast<void *>(0x3000);
    assert(f.markDirty(r0, dup) && !dup && f.dirtyCount == 1);
    assert(!f.markDirty(r0, dup) && dup && f.dirtyCount == 1);
    for (uint32_t i = 1; i < MaxDirtyRings; i++) {
        assert(f.markDirty(reinterpret_cast<void *>(0x3000 + i * 0x10), dup) && !dup);
    }
    assert(f.dirtyCount == MaxDirtyRings && !f.overflow);
    assert(!f.markDirty(reinterpret_cast<void *>(0x9999), dup) && !dup && f.overflow);

    // 3. PrimaryFrameTable: concurrent threads + nested frames on same thread
    PrimaryFrameTable ft;
    PrimaryFrame fA, fB, fNested;
    fA.thread = 0x1111; fA.xhci = c0;
    fB.thread = 0x2222; fB.xhci = c1;
    fNested.thread = 0x1111; fNested.xhci = c1;

    int sA = ft.push(&fA);
    int sB = ft.push(&fB);
    assert(sA >= 0 && sB >= 0 && sA != sB);
    assert(ft.find(0x1111) == &fA);
    assert(ft.find(0x2222) == &fB);

    int sN = ft.push(&fNested);
    assert(sN == sA);
    assert(ft.find(0x1111) == &fNested);
    ft.pop(sN, &fNested);
    assert(ft.find(0x1111) == &fA);
    ft.pop(sA, &fA);
    assert(ft.find(0x1111) == nullptr);
    assert(ft.find(0x2222) == &fB);
    ft.pop(sB, &fB);
    assert(ft.find(0x2222) == nullptr);

    std::printf("PASS iso_ring0: IrqTimeTable, PrimaryFrame dedup/overflow, PrimaryFrameTable concurrency & nesting\n");
    return 0;
}
