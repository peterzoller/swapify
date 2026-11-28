// Spike 07, step 1: what an injected library may do in a Debug macOS app.
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

__attribute__((constructor)) static void probe(void) {
    fprintf(stderr, "[probe] loaded into pid %d\n", getpid());
    const char *file = getenv("PROBE_FILE");
    FILE *f = file ? fopen(file, "r") : NULL;
    fprintf(stderr, "[probe] read %s: %s\n", file ? file : "(none)", f ? "yes" : "no");
    if (f) fclose(f);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(47811)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    fprintf(stderr, "[probe] listen on 127.0.0.1: %s\n", fd >= 0 && !bind(fd, (void *)&a, sizeof a) && !listen(fd, 1) ? "yes" : "no");
    close(fd);
}
