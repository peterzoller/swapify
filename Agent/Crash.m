#import "Agent.h"
#include <dlfcn.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <unistd.h>

// When the app crashes, the agent writes the signal and the crashed thread's frames to
// standard error, which the launch sends to .swapify/console.log. The CLI reads them to
// say where the app crashed. Then the handler that was there before takes over, which is
// the default one unless the app installed its own: the app crashes as it would have.
//
// The handler makes only async-signal-safe calls, and dladdr, which backtrace_symbols_fd
// uses for the same purpose.

static const int crashSignals[] = {SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE};
static struct sigaction previous[NSIG];

static void put(const char *text) {
    if (text) write(STDERR_FILENO, text, strlen(text));
}

static void putHex(uintptr_t value) {
    char text[19] = "0x";
    for (int i = 0; i < 16; i++) text[2 + i] = "0123456789abcdef"[(value >> (60 - 4 * i)) & 0xf];
    text[18] = 0;
    put(text);
}

static const char *signalName(int signal) {
    switch (signal) {
    case SIGTRAP: return "SIGTRAP";
    case SIGABRT: return "SIGABRT";
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGILL: return "SIGILL";
    default: return "SIGFPE";
    }
}

#if defined(__arm64__)
// A return address without its pointer authentication code: system code signs the return
// addresses it saves, also those into the app. XPACLRI, which is a no-op on a CPU without
// pointer authentication.
static uintptr_t stripped(uintptr_t address) {
    register uintptr_t lr __asm__("x30") = address;
    __asm__("hint #7" : "+r"(lr));
    return lr;
}
#endif

// One line for each frame: its address, the base of its image, the nearest symbol, and the
// image's path last, because a path can have spaces.
static void putFrame(uintptr_t address) {
    Dl_info info;
    put("[swapify] frame ");
    putHex(address);
    if (dladdr((void *)address, &info) && info.dli_fname) {
        put(" ");
        putHex((uintptr_t)info.dli_fbase);
        put(" ");
        put(info.dli_sname ? info.dli_sname : "-");
        put(" ");
        put(info.dli_fname);
    }
    put("\n");
}

static void crashed(int signal, siginfo_t *info, void *context) {
    put("[swapify] crash: ");
    put(signalName(signal));
    put("\n");
#if defined(__arm64__)
    // The crashed thread's program counter, then the return address of each frame record,
    // following the frame pointers up the stack.
    _STRUCT_ARM_THREAD_STATE64 *state = &((ucontext_t *)context)->uc_mcontext->__ss;
    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(*state);
    putFrame(stripped((uintptr_t)__darwin_arm_thread_state64_get_pc(*state)));
    for (int depth = 0; depth < 64 && fp && !(fp & 0xf); depth++) {
        uintptr_t *record = (uintptr_t *)fp, next = record[0], returnAddress = stripped(record[1]);
        if (!returnAddress) break;
        putFrame(returnAddress);
        if (next <= fp) break;  // a frame record above this one, or the end of the stack
        fp = next;
    }
#endif
    // A fault runs its instruction again when this returns, and abort() raises SIGABRT
    // again: either way it now goes to the handler from before.
    sigaction(signal, &previous[signal], NULL);
}

void SWPCrashStart(void) {
    // A stack of its own for the main thread, so a stack overflow there is reported too.
    stack_t stack = {.ss_sp = malloc(64 * 1024), .ss_size = 64 * 1024};
    if (stack.ss_sp) sigaltstack(&stack, NULL);
    for (size_t i = 0; i < sizeof crashSignals / sizeof crashSignals[0]; i++) {
        struct sigaction action = {.sa_sigaction = crashed, .sa_flags = SA_SIGINFO | SA_ONSTACK};
        sigemptyset(&action.sa_mask);
        sigaction(crashSignals[i], &action, &previous[crashSignals[i]]);
    }
}
