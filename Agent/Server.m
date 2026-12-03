#import "Agent.h"
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>

// Wire protocol: one command per line on $SWAPIFY_PORT, one JSON object per line back.
// See docs/protocol.md. Each connection must first send `auth $SWAPIFY_TOKEN`: any process
// on the Mac, and any web page through a browser, can reach 127.0.0.1. A simulator or
// macOS app listens on 127.0.0.1, a device app on every interface.

double SWPNowMs(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec * 1e3 + now.tv_nsec / 1e6;
}

static NSString *json(NSDictionary *object) {
    // dataWithJSONObject: raises on an object that is not valid JSON instead of returning nil.
    NSData *data = [NSJSONSerialization isValidJSONObject:object]
        ? [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] : nil;
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                : @"{\"ok\":false,\"error\":\"reply is not JSON\"}";
}

// device: P_TRACED, so the CLI can show that no debugger is attached.
static BOOL traced(void) {
    struct kinfo_proc info;
    size_t size = sizeof info;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && (info.kp_proc.p_flag & P_TRACED);
}

// device: `put <name> <size>` followed by <size> raw bytes stores a file in the app's tmp/, because
// the app cannot read the Mac's files. `load` then takes the returned path.
static NSDictionary *receiveFile(FILE *io, NSString *arguments) {
    NSArray<NSString *> *parts = [arguments componentsSeparatedByString:@" "];
    long long size = parts.count == 2 ? parts[1].longLongValue : 0;
    if (size <= 0 || size > (64 << 20)) return @{@"ok" : @NO, @"error" : @"usage: put <name> <size>"};
    double start = SWPNowMs();
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)size];
    if (fread(data.mutableBytes, 1, (size_t)size, io) != (size_t)size)
        return @{@"ok" : @NO, @"error" : @"connection closed before all bytes arrived"};
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:parts[0].lastPathComponent];
    if (![data writeToFile:path atomically:YES]) return @{@"ok" : @NO, @"error" : @"cannot write the file"};
    return @{@"ok" : @YES, @"path" : path, @"bytes" : @(size), @"ms" : @(SWPNowMs() - start)};
}

static NSDictionary *onMain(NSDictionary * (^block)(void)) {
    __block NSDictionary *result;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = block(); });
    return result;
}

static NSDictionary *handle(NSString *line) {
    if ([line isEqualToString:@"ping"])
        return @{
            @"ok" : @YES, @"protocol" : @SWP_PROTOCOL_VERSION, @"generation" : @(SWPPatcherGeneration()),
            @"bundleID" : NSBundle.mainBundle.bundleIdentifier ?: @"",
            @"swiftUIRefresh" : @((BOOL)(!SWPSwiftUILoaded() || SWPSwiftUIRefreshAvailable())),
            @"device" : @((BOOL)!SWP_ON_MAC), @"traced" : @(traced()),  // device: no debugger check
        };
    if ([line hasPrefix:@"load "]) return SWPPatcherLoad([line substringFromIndex:5], nil);
    if ([line hasPrefix:@"call "]) return SWPPatcherCall([line substringFromIndex:5]);
    if ([line hasPrefix:@"load-side "]) {  // load-side <$s…Mn,…> <path>: the path may contain spaces
        NSString *rest = [line substringFromIndex:10];
        NSRange space = [rest rangeOfString:@" "];
        if (space.location == NSNotFound) return @{@"ok" : @NO, @"error" : @"usage: load-side <types> <path>"};
        NSArray *types = [[rest substringToIndex:space.location] componentsSeparatedByString:@","];
        return SWPPatcherLoad([rest substringFromIndex:space.location + 1], [NSSet setWithArray:types]);
    }
    if ([line isEqualToString:@"refresh"])
        return onMain(^{
            NSMutableDictionary *reply = [SWPSwiftUIRefresh() mutableCopy];
            NSDictionary *controllers = SWPRefreshViewControllers();
            reply[TARGET_OS_OSX ? @"appkit" : @"uikit"] = controllers;
            reply[@"ms"] = @([reply[@"ms"] doubleValue] + [controllers[@"ms"] doubleValue]);
            return reply;
        });
    // device: with no path the PNG comes back in the reply, because the app cannot write Mac paths.
    if ([line isEqualToString:@"snapshot"]) return onMain(^{ return SWPSnapshot(nil, 1, CGRectNull); });
    if ([line hasPrefix:@"snapshot "]) {
        NSString *path = [line substringFromIndex:9];
        return onMain(^{ return SWPSnapshot(path, 1, CGRectNull); });
    }
    // Point and ask (Point/Point.m): `swapify listen` asks for the person's request, and
    // reports how it goes: point-status <id> <working|done|failed> <text>.
    if ([line isEqualToString:@"point-next"]) return onMain(^{ return SWPPointNext(); });
    if ([line hasPrefix:@"point-status "]) {
        NSArray<NSString *> *parts = [[line substringFromIndex:13] componentsSeparatedByString:@" "];
        if (parts.count < 2) return @{@"ok" : @NO, @"error" : @"usage: point-status <id> <state> <text>"};
        NSString *text = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@" "];
        return onMain(^{ return SWPPointStatus(parts[0].integerValue, parts[1], text); });
    }
    if ([line isEqualToString:@"ui"] || [line hasPrefix:@"tap "]) {
        if ([onMain(^{ return @{@"enabled" : @(SWPEnableAccessibility())}; })[@"enabled"] boolValue])
            usleep(500 * 1000);  // SwiftUI builds its accessibility tree on the next update
        if ([line isEqualToString:@"ui"]) return onMain(^{ return SWPDescribeUI(); });
        NSString *query = [line substringFromIndex:4];
        return onMain(^{ return SWPTap(query); });
    }
    return @{@"ok" : @NO, @"error" : [@"unknown command: " stringByAppendingString:line]};
}

// SWAPIFY_TOKEN from the launch. Without it the agent does not listen.
static char *token;

// The first line, read byte by byte so nothing after it is consumed, within 2 s in
// total. A client that sends nothing, or sends slowly, cannot hold the accept loop.
static BOOL readFirstLine(int fd, char *line, size_t size) {
    double deadline = SWPNowMs() + 2000;
    size_t length = 0;
    while (length + 1 < size) {
        int left = (int)(deadline - SWPNowMs());
        struct pollfd ready = {.fd = fd, .events = POLLIN};
        char byte;
        if (left <= 0 || poll(&ready, 1, left) != 1 || read(fd, &byte, 1) != 1) return NO;
        if (byte == '\n') break;
        line[length++] = byte;
    }
    line[length] = 0;
    return YES;
}

// Compares in time that depends only on the expected token's length.
static BOOL isToken(const char *given) {
    size_t length = strcspn(given, "\r"), expected = strlen(token);
    unsigned char difference = length != expected;
    for (size_t i = 0; i < expected; i++)
        difference |= (unsigned char)(i < length ? given[i] : 0) ^ (unsigned char)token[i];
    return difference == 0;
}

// A connection must start with `auth <token>`. Anything else closes it, so the lines of
// an HTTP request never reach `handle`.
static BOOL authorize(int client) {
    char line[256];
    BOOL ok = readFirstLine(client, line, sizeof line) && strncmp(line, "auth ", 5) == 0 && isToken(line + 5);
    const char *reply = ok ? "{\"ok\":true}\n" : "{\"ok\":false,\"error\":\"not authorized\"}\n";
    write(client, reply, strlen(reply));
    if (!ok) SWP_LOG("refused a connection without the session token\n");
    return ok;
}

// The CLI writes a backslash as `\\`, a line feed as `\n` and a carriage return as `\r`,
// so a command is one line whatever its text, such as a label of two lines.
static NSString *unescaped(const char *line) {
    NSMutableData *bytes = [NSMutableData dataWithCapacity:strlen(line)];
    for (const char *p = line; *p; p++) {
        char c = *p;
        if (c == '\\' && p[1]) {
            p++;
            c = *p == 'n' ? '\n' : *p == 'r' ? '\r' : *p;
        }
        [bytes appendBytes:&c length:1];
    }
    return [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] ?: @"";
}

static void serve(int client) {
    // A peer that closed must not end the app with SIGPIPE, and one that stops sending or
    // reading must not hold the accept loop: the agent serves one connection at a time.
    int yes = 1;
    struct timeval idle = {.tv_sec = 30}, slow = {.tv_sec = 10};
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &idle, sizeof idle);
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &slow, sizeof slow);
    if (!authorize(client)) {
        close(client);
        return;
    }
    FILE *io = fdopen(client, "r+");
    char *line = NULL;
    size_t capacity = 0;
    while (getline(&line, &capacity, io) > 0) {  // a line of any length, such as `load-side` with many types
        line[strcspn(line, "\r\n")] = 0;
        @autoreleasepool {
            NSString *command = unescaped(line);
            NSString *reply = json([command hasPrefix:@"put "] ? receiveFile(io, [command substringFromIndex:4])
                                                                : handle(command));
            // A listener asks twice a second: only a request is worth a line.
            if (![command isEqualToString:@"point-next"] || [reply containsString:@"\"request\""])
                SWP_LOG("%.400s -> %.240s\n", line, reply.UTF8String);
            fprintf(io, "%s\n", reply.UTF8String);
            fflush(io);
        }
    }
    free(line);
    fclose(io);
}

static void *listenLoop(void *unused) {
    const char *portValue = getenv("SWAPIFY_PORT");
    int port = portValue ? atoi(portValue) : 0;
    int yes = 1;
#if SWP_ON_MAC
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    const char *where = "127.0.0.1";
#else
    // device: the Mac connects over the CoreDevice tunnel or Wi-Fi, so listen on every interface,
    // IPv6 and IPv4.
    int fd = socket(AF_INET6, SOCK_STREAM, 0), no = 0;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof no);
    struct sockaddr_in6 address = {.sin6_len = sizeof address, .sin6_family = AF_INET6, .sin6_port = htons(port),
                                   .sin6_addr = IN6ADDR_ANY_INIT};
    const char *where = "[::]";
#endif
    const char *value = getenv("SWAPIFY_TOKEN");
    if (!value || !*value) {
        SWP_LOG("no SWAPIFY_TOKEN, so not listening\n");
        return NULL;
    }
    token = strdup(value);
    if (port <= 0 || bind(fd, (void *)&address, sizeof address) || listen(fd, 4)) {
        SWP_LOG("cannot listen on port %d (set SWAPIFY_PORT)\n", port);
        return NULL;
    }
    SWP_LOG("listening on %s:%d\n", where, port);
    for (;;) {
        int client = accept(fd, NULL, NULL);
        if (client >= 0) serve(client);
        else usleep(100 * 1000);  // out of file descriptors, for example: do not spin
    }
}

__attribute__((constructor)) static void start(void) {
    // The app's output goes to a file or a pipe, which C buffers in blocks: a `print`
    // would reach the console log only when the buffer fills. A line at a time, as in a
    // terminal, so the CLI can show each line after the reload or eval that printed it.
    setvbuf(stdout, NULL, _IOLBF, 0);
    SWPCrashStart();
    SWPPatcherStart();
    pthread_t thread;
    pthread_create(&thread, NULL, listenLoop, NULL);
    pthread_detach(thread);
#if !SWP_ON_MAC
    // device: keep the screen on while the swapify-launched app runs. A dark screen
    // suspends the app, so reloads would fail after the Auto-Lock delay. Locking the
    // phone by hand still works.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    }];
#endif
}
