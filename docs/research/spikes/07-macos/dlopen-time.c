// Spike 07: how long dlopen of a fresh library takes in a process without AppKit.
#include <dlfcn.h>
#include <stdio.h>
#include <time.h>
int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        struct timespec a, b;
        clock_gettime(CLOCK_MONOTONIC, &a);
        void *h = dlopen(argv[i], RTLD_NOW);
        clock_gettime(CLOCK_MONOTONIC, &b);
        printf("%s %s %.1f ms\n", argv[i], h ? "ok" : dlerror(), (b.tv_sec - a.tv_sec) * 1e3 + (b.tv_nsec - a.tv_nsec) / 1e6);
    }
}
