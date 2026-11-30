#import "Agent.h"
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>

// Simulator and macOS Debug processes are ad-hoc signed and not hardened, so a private
// copy of a read-only or code page (VM_PROT_COPY) can be written.

// Writes `length` bytes at `at`. A page that is not writable gets a private writable copy
// for the write and its protection back afterwards, so a constant page does not stay
// writable, and a code page stays executable. Returns NO, with nothing written to the
// page that failed, if the page cannot be made writable.
static BOOL writeBytes(uintptr_t at, const void *bytes, size_t length) {
    while (length > 0) {
        vm_address_t page = at & ~(vm_address_t)(vm_page_size - 1), region = page;
        size_t part = MIN(length, (size_t)(page + vm_page_size - at));
        vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                         &count, &object) != KERN_SUCCESS || region > page)
            return NO;
        BOOL writable = (info.protection & VM_PROT_WRITE) != 0;
        if (!writable && vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                                    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
            return NO;
        memcpy((void *)at, bytes, part);
        if (!writable) vm_protect(mach_task_self(), page, vm_page_size, FALSE, info.protection);
        if (info.protection & VM_PROT_EXECUTE) sys_icache_invalidate((void *)at, part);
        at += part, bytes = (const char *)bytes + part, length -= part;
    }
    return YES;
}

BOOL SWPWriteJump(uintptr_t at, size_t size, uintptr_t to) {
    if (size >= 16) {
        uint32_t code[4] = {0x58000050, 0xd61f0200, 0, 0};  // ldr x16, #8; br x16; .quad to
        memcpy(&code[2], &to, sizeof to);
        return writeBytes(at, code, sizeof code);
    }
    // Three instructions reach 4 GB either way, which is where a patch loads from the app.
    intptr_t pages = (intptr_t)(to >> 12) - (intptr_t)(at >> 12);
    if (size < 12 || pages < -(1 << 20) || pages >= (1 << 20)) return NO;
    uint32_t immediate = (uint32_t)pages & 0x1FFFFF;
    uint32_t code[3] = {
        0x90000010 | ((immediate & 3) << 29) | ((immediate >> 2) << 5),  // adrp x16, to@PAGE
        0x91000210 | ((uint32_t)(to & 0xFFF) << 10),                     // add x16, x16, to@PAGEOFF
        0xd61f0200,                                                      // br x16
    };
    return writeBytes(at, code, sizeof code);
}

BOOL SWPWriteWord(uintptr_t at, uint64_t value) {
    if (*(const uint64_t *)at == value) return YES;
    return writeBytes(at, &value, sizeof value);
}
