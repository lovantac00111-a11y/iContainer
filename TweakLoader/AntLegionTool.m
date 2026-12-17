//
//  AntLegionTool.m
//  TweakLoader (iContainer built-in tool, modelled on AutoClicker)
//
//  Floating "ANT" button + menu inside Ant Legion, 8085 packet hooks via
//  fishhook-style symbol-pointer rebinding (MSHookFunction inline hook
//  returned orig NULL live), daily-task auto (NV10/11/12/19/20/21/35/37/41, no
//  crystals), end-of-run point/box claim including after Stop.
//  Enabled per-app by guestAppInfo[@"enableAntLegion"]; started from
//  UIKit+GuestHooks constructor like the other built-in tools.
//
#import "AntLegionTool.h"
#import "../LiveContainer/utils.h"
#import <QuartzCore/QuartzCore.h>
#include "AntPacket.h"
#include "QuizAnswers.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <os/lock.h>

#define NSSTR(s) [NSString stringWithUTF8String:(s)]

// ---- global state ----
static BOOL g_logEnabled = YES;
static BOOL g_hookInstalled = NO;
static char g_hookStatus[256] = "CHUA gan (bam Gan hook)";
static BOOL g_hookAttempted = NO;
static long g_txCount = 0, g_rxCount = 0;
static int g_lastDest = -1, g_lastCmd = -1;
static char g_logPath[1024] = {0};
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;      // log file + resp queue
static os_unfair_lock g_sendLock = OS_UNFAIR_LOCK_INIT;  // serialize socket sends
static int g_gameFd = -1;
static unsigned int g_injectCounter = 0;
static BOOL g_autoRunning = NO;
static BOOL g_autoStop = NO;
static char g_autoStatus[256] = "Auto NV ngay: chua chay";

// RX responses captured for the auto engine (ring buffer).
typedef struct { long seq; int dest, cmd; char *json; int len; } AntResp;
static AntResp g_resps[256];
static long g_respSeq = 0;

static void ant_log_line(const char *fmt, ...) {
    char msg[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    NSLog(NSSTR("[AntTweak] %s"), msg);
    if (!g_logPath[0]) return;
    os_unfair_lock_lock(&g_lock);
    FILE *f = fopen(g_logPath, "a");
    if (f) { fprintf(f, "%s\n", msg); fclose(f); }
    os_unfair_lock_unlock(&g_lock);
}
static void ant_auto_status(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    vsnprintf(g_autoStatus, sizeof(g_autoStatus), fmt, ap);
    va_end(ap);
}

static void ant_setup_log_path(void) {
    const char *home = getenv("HOME");
    if (!home) home = "/tmp";
    char dir[900];
    snprintf(dir, sizeof(dir), "%s/Documents", home);
    mkdir(dir, 0755);
    snprintf(dir, sizeof(dir), "%s/Documents/AntTweak", home);
    mkdir(dir, 0755);
    snprintf(g_logPath, sizeof(g_logPath), "%s/ant8085.log", dir);
}

// Record each manual hook step in status + log + a small file, so if the
// game exits mid-step the next launch shows exactly which step died.
static void ant_hook_step(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    vsnprintf(g_hookStatus, sizeof(g_hookStatus), fmt, ap);
    va_end(ap);
    ant_log_line("[HOOK] %s", g_hookStatus);
    if (!g_logPath[0]) ant_setup_log_path();
    char path[1100];
    snprintf(path, sizeof(path), "%s", g_logPath);
    char *slash = strrchr(path, '/');
    if (slash) strcpy(slash + 1, "hook-status.txt");
    FILE *f = fopen(path, "w");
    if (f) { fprintf(f, "%s\n", g_hookStatus); fclose(f); }
}
static void ant_hook_load_last_step(void) {
    if (!g_logPath[0]) ant_setup_log_path();
    char path[1100];
    snprintf(path, sizeof(path), "%s", g_logPath);
    char *slash = strrchr(path, '/');
    if (slash) strcpy(slash + 1, "hook-status.txt");
    FILE *f = fopen(path, "r");
    if (!f) return;
    char buf[256] = {0};
    if (fgets(buf, sizeof(buf), f)) {
        buf[strcspn(buf, "\r\n")] = 0;
        if (buf[0] && strcmp(buf, "da gan") != 0)
            snprintf(g_hookStatus, sizeof(g_hookStatus),
                     "CHUA gan (bam Gan hook; lan truoc dung o: %.150s)", buf);
    }
    fclose(f);
}

static int contains_ci(const char *hay, int hayLen, const char *needle) {
    int nlen = (int)strlen(needle);
    for (int i = 0; i + nlen <= hayLen; i++) {
        int ok = 1;
        for (int j = 0; j < nlen; j++) {
            char a = hay[i + j], b = needle[j];
            if (a >= 'A' && a <= 'Z') a += 32;
            if (b >= 'A' && b <= 'Z') b += 32;
            if (a != b) { ok = 0; break; }
        }
        if (ok) return 1;
    }
    return 0;
}

typedef struct { const char *dir; } LogCtx;
static void ant_on_packet(void *ctx, const AntPacket *p) {
    const char *dir = ((LogCtx *)ctx)->dir;
    if (dir[0] == 'T') g_txCount++; else g_rxCount++;
    g_lastDest = p->dest; g_lastCmd = p->cmd;
    if (dir[0] == 'R' && (g_autoRunning || p->dest == 102) &&
        p->payload_len > 0 && p->payload_len < 512 * 1024) {
        // caller holds g_lock
        long seq = ++g_respSeq;
        AntResp *slot = &g_resps[seq & 255];
        free(slot->json);
        slot->json = (char *)malloc(p->payload_len + 1);
        if (slot->json) {
            memcpy(slot->json, p->payload, p->payload_len);
            slot->json[p->payload_len] = 0;
            slot->seq = seq; slot->dest = p->dest; slot->cmd = p->cmd;
            slot->len = p->payload_len;
        }
    }
    if (!g_logEnabled || !g_logPath[0]) return;
    FILE *f = fopen(g_logPath, "a+");
    if (!f) return;
    fseek(f, 0, 2); // SEEK_END
    if (ftell(f) > 5 * 1024 * 1024) { fclose(f); f = fopen(g_logPath, "w"); if (!f) return; }
    long now = time(0);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&now));
    char payload[420];
    if (p->dest == 3 || contains_ci((const char *)p->payload, p->payload_len, "token") ||
        contains_ci((const char *)p->payload, p->payload_len, "password")) {
        snprintf(payload, sizeof(payload), "<redacted %d bytes>", p->payload_len);
    } else {
        int n = p->payload_len < 400 ? p->payload_len : 400;
        for (int i = 0; i < n; i++) {
            unsigned char c = p->payload[i];
            payload[i] = (c >= 32 && c < 127) ? (char)c : '.';
        }
        payload[n] = 0;
    }
    fprintf(f, "%s %s dest=%d cmd=%d %s\n", ts, dir, p->dest, p->cmd, payload);
    fclose(f);
}

// ---- socket hooks ----

static long (*orig_send)(int, const void *, size_t, int);
static long (*orig_sendto)(int, const void *, size_t, int,
                           const struct sockaddr *, socklen_t);
static long (*orig_write)(int, const void *, size_t);
static long (*orig_recv)(int, void *, size_t, int);
static long (*orig_recvfrom)(int, void *, size_t, int,
                             struct sockaddr *, socklen_t *);
static long (*orig_read)(int, void *, size_t);
static long (*orig_recvmsg)(int, struct msghdr *, int);
static int (*orig_connect)(int, const struct sockaddr *, socklen_t);

#define MAX_FD 64
static AntStream g_txStreams[MAX_FD];
static AntStream g_rxStreams[MAX_FD];
// First RX/TX entry point that delivers game bytes owns that fd, so the
// same bytes are never fed twice if several hooked functions see them.
static int g_txSource[MAX_FD];
static int g_rxSource[MAX_FD];

static int peer_port(int fd) {
    struct sockaddr_in addr; socklen_t len = sizeof(addr);
    if (getpeername(fd, (struct sockaddr *)&addr, &len) != 0) return -1;
    if (addr.sin_family != 2) return -1; // AF_INET
    return (addr.sin_port >> 8) | ((addr.sin_port & 0xff) << 8);
}

static int ant_feed_tx(int fd, const void *buf, size_t n, int source) {
    if (!buf || n == 0 || peer_port(fd) != 8085) return 0;
    g_gameFd = fd;
    int slot = fd & (MAX_FD - 1);
    if (g_txSource[slot] == 0) g_txSource[slot] = source;
    if (g_txSource[slot] != source) return 1;
    if (!g_logEnabled) return 1;
    os_unfair_lock_lock(&g_lock);
    LogCtx ctx = {"TX"};
    ant_stream_feed(&g_txStreams[slot], buf, n, ant_on_packet, &ctx);
    os_unfair_lock_unlock(&g_lock);
    return 1;
}
static int ant_feed_rx(int fd, const void *buf, size_t n, int source) {
    if (!buf || n == 0 || peer_port(fd) != 8085) return 0;
    g_gameFd = fd;
    int slot = fd & (MAX_FD - 1);
    if (g_rxSource[slot] == 0) g_rxSource[slot] = source;
    if (g_rxSource[slot] != source) return 1;
    if (!g_logEnabled && !g_autoRunning) return 1;
    os_unfair_lock_lock(&g_lock);
    LogCtx ctx = {"RX"};
    ant_stream_feed(&g_rxStreams[slot], buf, n, ant_on_packet, &ctx);
    os_unfair_lock_unlock(&g_lock);
    return 1;
}

static long hook_send(int fd, const void *buf, size_t n, int flags) {
    int isGame = (peer_port(fd) == 8085);
    if (isGame) { g_gameFd = fd; os_unfair_lock_lock(&g_sendLock); }
    long r = orig_send(fd, buf, n, flags);
    if (isGame) os_unfair_lock_unlock(&g_sendLock);
    if (r > 0) ant_feed_tx(fd, buf, (size_t)r, 1);
    return r;
}
static long hook_sendto(int fd, const void *buf, size_t n, int flags,
                        const struct sockaddr *addr, socklen_t len) {
    long r = orig_sendto(fd, buf, n, flags, addr, len);
    if (r > 0) ant_feed_tx(fd, buf, (size_t)r, 2);
    return r;
}
static long hook_write(int fd, const void *buf, size_t n) {
    long r = orig_write(fd, buf, n);
    if (r > 0) ant_feed_tx(fd, buf, (size_t)r, 3);
    return r;
}
static long hook_recv(int fd, void *buf, size_t n, int flags) {
    long r = orig_recv(fd, buf, n, flags);
    if (r > 0) ant_feed_rx(fd, buf, (size_t)r, 1);
    return r;
}
static long hook_recvfrom(int fd, void *buf, size_t n, int flags,
                          struct sockaddr *addr, socklen_t *len) {
    long r = orig_recvfrom(fd, buf, n, flags, addr, len);
    if (r > 0) ant_feed_rx(fd, buf, (size_t)r, 2);
    return r;
}
static long hook_read(int fd, void *buf, size_t n) {
    long r = orig_read(fd, buf, n);
    if (r > 0) ant_feed_rx(fd, buf, (size_t)r, 3);
    return r;
}
static long hook_recvmsg(int fd, struct msghdr *msg, int flags) {
    long r = orig_recvmsg(fd, msg, flags);
    if (r > 0 && msg && peer_port(fd) == 8085) {
        // Gather the iovecs into one buffer for the stream parser.
        uint8_t *flat = (uint8_t *)malloc((size_t)r);
        if (flat) {
            size_t done = 0;
            for (int i = 0; i < msg->msg_iovlen && done < (size_t)r; i++) {
                size_t take = msg->msg_iov[i].iov_len;
                if (take > (size_t)r - done) take = (size_t)r - done;
                memcpy(flat + done, msg->msg_iov[i].iov_base, take);
                done += take;
            }
            ant_feed_rx(fd, flat, done, 4);
            free(flat);
        }
    }
    return r;
}
static int hook_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    int r = orig_connect(fd, addr, len);
    if (addr && addr->sa_family == 2) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        int port = (in->sin_port >> 8) | ((in->sin_port & 0xff) << 8);
        if (port == 8085) g_gameFd = fd;
        if (port == 8085 && g_logPath[0]) {
            char ip[64] = {0};
            inet_ntop(2, &in->sin_addr, ip, sizeof(ip));
            os_unfair_lock_lock(&g_lock);
            FILE *f = fopen(g_logPath, "a");
            if (f) { fprintf(f, "CONNECT %s:8085 rc=%d\n", ip, r); fclose(f); }
            os_unfair_lock_unlock(&g_lock);
        }
    }
    return r;
}

// ---- fishhook-style rebinding (no inline patching) ----
// MSHookFunction(send) returned orig NULL live and the game exited, so we
// never patch libSystem code. Instead rewrite the _send/_recv/_connect
// symbol pointers (lazy/non-lazy) in guest images to our hooks; orig_*
// stay the real libSystem functions, so auto injection never recurses.
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>

typedef struct {
    const char *name;   // symbol name in image, e.g. "_send"
    void *replacement;
    int count;          // pointers rewritten
} AntRebind;

static AntRebind g_rebinds[8];
#define ANT_REBIND_COUNT 8
static BOOL g_rebindCallbackRegistered = NO;

static BOOL ant_image_is_guest(const char *path, const void *header) {
    if (!path) return NO;
    // Skip system images and dyld cache.
    if (strncmp(path, "/System/", 8) == 0 || strncmp(path, "/usr/lib/", 9) == 0)
        return NO;
    // Skip our own image (TweakLoader) and CydiaSubstrate.
    Dl_info info;
    if (dladdr((void *)hook_send, &info) && info.dli_fbase == header) return NO;
    if (strstr(path, "CydiaSubstrate")) return NO;
    if (strstr(path, "TweakLoader")) return NO;
    return YES;
}

static void ant_rebind_image(const struct mach_header *mh, intptr_t slide,
                             const char *path) {
    if (!mh || mh->magic != MH_MAGIC_64) return;
    if (!ant_image_is_guest(path, mh)) return;
    const struct mach_header_64 *header = (const struct mach_header_64 *)mh;
    const uint8_t *cmds = (const uint8_t *)(header + 1);
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    // First pass: locate linkedit/symtab/dysymtab.
    const uint8_t *p = cmds;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg =
                (const struct segment_command_64 *)p;
            if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
        } else if (lc->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)p;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtab = (const struct dysymtab_command *)p;
        }
        p += lc->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab) return;
    uintptr_t linkeditBase =
        (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *syms =
        (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strs = (const char *)(linkeditBase + symtab->stroff);
    const uint32_t *indirect =
        (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);
    // Second pass: symbol-pointer sections in __DATA/__DATA_CONST.
    p = cmds;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg =
                (const struct segment_command_64 *)p;
            if (strcmp(seg->segname, "__DATA") == 0 ||
                strcmp(seg->segname, "__DATA_CONST") == 0) {
                const struct section_64 *secs =
                    (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    const struct section_64 *sec = &secs[s];
                    uint32_t type = sec->flags & SECTION_TYPE;
                    if (type != S_LAZY_SYMBOL_POINTERS &&
                        type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                    if (sec->reserved1 >= dysymtab->nindirectsyms) continue;
                    void **pointers =
                        (void **)((uintptr_t)slide + sec->addr);
                    size_t n = (size_t)(sec->size / sizeof(void *));
                    for (size_t j = 0; j < n; j++) {
                        uint32_t symIndex = indirect[sec->reserved1 + j];
                        if (symIndex == INDIRECT_SYMBOL_ABS ||
                            symIndex == INDIRECT_SYMBOL_LOCAL ||
                            symIndex >= symtab->nsyms) continue;
                        const char *name = strs + syms[symIndex].n_un.n_strx;
                        for (int r = 0; r < ANT_REBIND_COUNT; r++) {
                            if (strcmp(name, g_rebinds[r].name) != 0) continue;
                            if (pointers[j] == g_rebinds[r].replacement)
                                continue;
                            // Make the page writable, rewrite, restore.
                            uintptr_t page = (uintptr_t)&pointers[j] &
                                             ~((uintptr_t)PAGE_SIZE - 1);
                            kern_return_t kr = vm_protect(
                                mach_task_self(), page, PAGE_SIZE, FALSE,
                                VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                            if (kr != KERN_SUCCESS) continue;
                            pointers[j] = g_rebinds[r].replacement;
                            vm_protect(mach_task_self(), page, PAGE_SIZE,
                                       FALSE, seg->initprot);
                            g_rebinds[r].count++;
                        }
                    }
                }
            }
        }
        p += lc->cmdsize;
    }
}

static void ant_rebind_new_image(const struct mach_header *mh,
                                 intptr_t slide) {
    if (!g_hookInstalled) return;
    // Find path by matching header among loaded images.
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == mh) {
            ant_rebind_image(mh, slide, _dyld_get_image_name(i));
            return;
        }
    }
}

static void ant_install_hooks(void) {
    // Manual only (menu button, after entering the city).
    if (g_hookInstalled || g_hookAttempted) return;
    g_hookAttempted = YES;
    ant_hook_step("dang tim ham socket goc...");
    orig_send = (void *)dlsym(RTLD_DEFAULT, "send");
    orig_sendto = (void *)dlsym(RTLD_DEFAULT, "sendto");
    orig_write = (void *)dlsym(RTLD_DEFAULT, "write");
    orig_recv = (void *)dlsym(RTLD_DEFAULT, "recv");
    orig_recvfrom = (void *)dlsym(RTLD_DEFAULT, "recvfrom");
    orig_read = (void *)dlsym(RTLD_DEFAULT, "read");
    orig_recvmsg = (void *)dlsym(RTLD_DEFAULT, "recvmsg");
    orig_connect = (void *)dlsym(RTLD_DEFAULT, "connect");
    if (!orig_send || !orig_connect ||
        (!orig_recv && !orig_recvfrom && !orig_read && !orig_recvmsg)) {
        ant_hook_step("CHUA gan (khong tim thay ham socket goc)");
        g_hookAttempted = NO;
        return;
    }
    // Game RX on Android arrives via recvfrom (read/recvmsg fallback),
    // not recv; live iOS TX rose while RX stayed 0 with recv only.
    g_rebinds[0] = (AntRebind){"_send", (void *)hook_send, 0};
    g_rebinds[1] = (AntRebind){"_sendto", (void *)hook_sendto, 0};
    g_rebinds[2] = (AntRebind){"_write", (void *)hook_write, 0};
    g_rebinds[3] = (AntRebind){"_recv", (void *)hook_recv, 0};
    g_rebinds[4] = (AntRebind){"_recvfrom", (void *)hook_recvfrom, 0};
    g_rebinds[5] = (AntRebind){"_read", (void *)hook_read, 0};
    g_rebinds[6] = (AntRebind){"_recvmsg", (void *)hook_recvmsg, 0};
    g_rebinds[7] = (AntRebind){"_connect", (void *)hook_connect, 0};
    ant_hook_step("dang rebind symbol pointer trong image game...");
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        ant_rebind_image(_dyld_get_image_header(i),
                         _dyld_get_image_vmaddr_slide(i),
                         _dyld_get_image_name(i));
    }
    int txPtrs = g_rebinds[0].count + g_rebinds[1].count + g_rebinds[2].count;
    int rxPtrs = g_rebinds[3].count + g_rebinds[4].count +
                 g_rebinds[5].count + g_rebinds[6].count;
    if (txPtrs == 0 || rxPtrs == 0) {
        ant_hook_step("CHUA gan (rebind TX:%d RX:%d)", txPtrs, rxPtrs);
        g_hookAttempted = NO;
        return;
    }
    g_hookInstalled = YES;
    if (!g_rebindCallbackRegistered) {
        g_rebindCallbackRegistered = YES;
        _dyld_register_func_for_add_image(ant_rebind_new_image);
    }
    ant_hook_step("da gan (send:%d sendto:%d write:%d recv:%d "
                  "recvfrom:%d read:%d recvmsg:%d connect:%d)",
                  g_rebinds[0].count, g_rebinds[1].count,
                  g_rebinds[2].count, g_rebinds[3].count,
                  g_rebinds[4].count, g_rebinds[5].count,
                  g_rebinds[6].count, g_rebinds[7].count);
}

// ---- auto daily-task engine (socket injection into the game connection) ----
// Injected packets use sn in a high range (0x40000000+) so they never collide
// with the game's own sn counter / clientData table. Responses are matched
// by (dest,cmd) like the Headless client. No crystals are ever spent here:
// no (99,3), no paid pub draws, no quiz reset, no shop buys.

static id ant_json_parse(const char *bytes, int len) {
    if (!bytes || len <= 0) return nil;
    id data = [NSData dataWithBytes:bytes length:(NSUInteger)len];
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}
static id dict_get(id d, const char *key) {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    return [d objectForKey:NSSTR(key)];
}
static int obj_int(id o, int def) {
    if ([o isKindOfClass:[NSNumber class]] || [o isKindOfClass:[NSString class]])
        return [o intValue];
    return def;
}
static int dict_int(id d, const char *key, int def) {
    return obj_int(dict_get(d, key), def);
}
// first value for key found in any nested dict
static id walk_find(id obj, const char *key) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        id v = dict_get(obj, key);
        if (v) return v;
        for (id child in [obj allValues]) {
            id r = walk_find(child, key);
            if (r) return r;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < [obj count]; i++) {
            id r = walk_find([obj objectAtIndex:i], key);
            if (r) return r;
        }
    }
    return nil;
}
static int result_of(id resp) {
    if (!resp) return -999;
    return dict_int(resp, "result", 0);
}

static BOOL ant_inject(int dest, int cmd, const char *payload) {
    if (g_gameFd < 0 || !orig_send) return NO;
    size_t plen = strlen(payload);
    uint8_t *pkt = (uint8_t *)malloc(29 + plen);
    if (!pkt) return NO;
    uint32_t sn = 0x40000000u + (++g_injectCounter & 0xFFFFFu);
    size_t total = ant_build_packet(pkt, sn, dest, cmd,
                                    (const uint8_t *)payload, plen);
    os_unfair_lock_lock(&g_sendLock);
    size_t sent = 0;
    while (sent < total) {
        long r = orig_send(g_gameFd, pkt + sent, total - sent, 0);
        if (r <= 0) break;
        sent += (size_t)r;
    }
    os_unfair_lock_unlock(&g_sendLock);
    if (sent == total) {
        os_unfair_lock_lock(&g_lock);
        LogCtx ctx = {"TX"};
        AntPacket p = {dest, cmd, sn, (const uint8_t *)payload, (int32_t)plen};
        ant_on_packet(&ctx, &p);
        os_unfair_lock_unlock(&g_lock);
    }
    free(pkt);
    return sent == total;
}

// Send one command and wait for its (dest,cmd) response. nil on timeout.
static id ant_query(int dest, int cmd, const char *payload) {
    os_unfair_lock_lock(&g_lock);
    long startSeq = g_respSeq;
    os_unfair_lock_unlock(&g_lock);
    if (!ant_inject(dest, cmd, payload)) {
        ant_log_line("[AUTO] khong gui duoc (%d,%d): chua thay socket game", dest, cmd);
        return nil;
    }
    for (int i = 0; i < 150; i++) { // 15s
        usleep(100000);
        char *copy = NULL; int len = 0;
        os_unfair_lock_lock(&g_lock);
        for (int s = 0; s < 256; s++) {
            AntResp *r = &g_resps[s];
            if (r->seq > startSeq && r->dest == dest && r->cmd == cmd && r->json) {
                copy = (char *)malloc(r->len + 1);
                memcpy(copy, r->json, r->len + 1);
                len = r->len;
                break;
            }
        }
        os_unfair_lock_unlock(&g_lock);
        if (copy) {
            id obj = ant_json_parse(copy, len);
            free(copy);
            return obj;
        }
    }
    ant_log_line("[AUTO] timeout cho phan hoi (%d,%d)", dest, cmd);
    return nil;
}

static int ant_step(int taskId, int dest, int cmd, const char *payload) {
    id resp = ant_query(dest, cmd, payload);
    int res = result_of(resp);
    ant_log_line("[AUTO] NV%d gui (%d,%d) %s -> result=%d",
                 taskId, dest, cmd, payload, res);
    return res;
}

static int task_goal(int taskId) {
    switch (taskId) {
        case 3: case 4: case 5: case 6: return 250;
        case 8: return 60; case 10: return 5; case 12: return 3;
        case 19: return 5; case 20: case 21: return 10;
        case 24: case 25: return 30000; case 26: return 6000;
        case 27: return 1500; case 32: case 40: return 3;
        case 36: return 30; case 42: return 10;
        default: return 1;
    }
}

// Parse (102,1) into score/castle + per-task status/progress arrays (id<64).
static BOOL ant_daily_state(int *score, int *castle, int status[64], int progress[64]) {
    id resp = ant_query(102, 1, "{}");
    if (!resp) return NO;
    id content = dict_get(resp, "content");
    if (![content isKindOfClass:[NSDictionary class]]) content = resp;
    *score = dict_int(content, "score", -1);
    *castle = dict_int(content, "castleLevel", -1);
    id dtos = dict_get(resp, "taskDtos");
    if (!dtos) dtos = dict_get(content, "taskDtos");
    for (int i = 0; i < 64; i++) { status[i] = -1; progress[i] = 0; }
    if ([dtos isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < [dtos count]; i++) {
            id dto = [dtos objectAtIndex:i];
            int tid = dict_int(dto, "taskId", -1);
            if (tid < 0 || tid >= 64) continue;
            status[tid] = dict_int(dto, "taskStatus", -1);
            id tc = dict_get(dto, "taskContent");
            if ([tc isKindOfClass:[NSString class]]) {
                id parsed = ant_json_parse([tc UTF8String],
                                           (int)strlen([tc UTF8String]));
                id node = dict_get(parsed, "0");
                progress[tid] = dict_int(node, "value", 0);
            }
        }
    }
    return YES;
}

static void ant_claim_end(void) {
    // Claim points + milestone boxes once, at end of run (also after Stop).
    int score, castle, status[64], progress[64];
    if (!ant_daily_state(&score, &castle, status, progress)) {
        ant_log_line("[AUTO] linh diem: khong doc duoc (102,1)");
        return;
    }
    char ids[512] = {0}; int n = 0;
    for (int tid = 1; tid < 64; tid++) {
        if (status[tid] == 3) {
            char tmp[16];
            snprintf(tmp, sizeof(tmp), "%s%d", n ? "," : "", tid);
            size_t cur = strlen(ids);
            snprintf(ids + cur, sizeof(ids) - cur, "%s", tmp);
            n++;
        }
    }
    if (n > 0) {
        char payload[600];
        snprintf(payload, sizeof(payload), "{\"taskIds\":[%s]}", ids);
        ant_step(0, 102, 4, payload);
    }
    // milestone boxes from castle band + fresh score
    if (!ant_daily_state(&score, &castle, status, progress)) return;
    static const int bands[][3] = {{1,9,1},{10,14,6},{15,19,11},{20,24,16},
                                   {25,29,21},{30,34,26},{35,45,31}};
    static const int needs[5] = {30, 60, 90, 120, 150};
    int first = -1;
    for (int i = 0; i < 7; i++)
        if (castle >= bands[i][0] && castle <= bands[i][1]) first = bands[i][2];
    if (first > 0 && score >= 0) {
        for (int i = 0; i < 5; i++) {
            if (score >= needs[i]) {
                char payload[64];
                snprintf(payload, sizeof(payload), "{\"boxId\":%d}", first + i);
                // already-claimed boxes just return an error; harmless
                ant_step(0, 102, 3, payload);
            }
        }
    }
    if (ant_daily_state(&score, &castle, status, progress))
        ant_log_line("[AUTO] diem sau linh: %d (thanh lv%d)", score, castle);
}

static void ant_run_task(int tid, int remaining) {
    char payload[256];
    switch (tid) {
    case 11: // Quy Le
        ant_step(tid, 83, 2, "{\"rank\":1,\"type\":1}");
        break;
    case 20: // help all allies
        ant_step(tid, 17, 3, "{\"pluginsType\":0}");
        break;
    case 19: { // wishing, free turns only
        id r = ant_query(1005, 1, "{}");
        int freeCount = obj_int(walk_find(r, "freeCount"), 0);
        id freeMap = walk_find(r, "freeRewardCountMap");
        int bestType = 1, bestFree = freeCount;
        if ([freeMap isKindOfClass:[NSDictionary class]]) {
            const char *keys[4] = {"1", "2", "4", "5"};
            for (int i = 0; i < 4; i++) {
                int v = dict_int(freeMap, keys[i], 0);
                if (v > bestFree || (bestFree == freeCount && v > 0 && i == 0)) {
                    if (v > 0) { bestFree = v; bestType = keys[i][0] - '0'; }
                }
            }
        }
        if (bestFree <= 0) {
            ant_log_line("[AUTO] NV19 het luot hien te mien phi, bo qua");
            break;
        }
        int count = remaining < bestFree ? remaining : bestFree;
        snprintf(payload, sizeof(payload),
                 "{\"rewardType\":%d,\"count\":%d}", bestType, count);
        ant_step(tid, 1005, 2, payload);
        break;
    }
    case 21: { // union tech donate, normal resource only, batches of 4
        id r = ant_query(99, 1, "{}");
        id content = dict_get(r, "content");
        if (![content isKindOfClass:[NSDictionary class]]) content = r;
        int hot = dict_int(content, "recommendTechId", 0);
        int avail = dict_int(content, "contributeAmount", -1);
        if (avail < 0) avail = dict_int(content, "contributeAmoutn", -1);
        if (!hot) { ant_log_line("[AUTO] NV21 khong co recommendTechId"); break; }
        int need = remaining;
        if (avail >= 0 && avail < need) need = avail;
        while (need > 0 && !g_autoStop) {
            int n = need > 4 ? 4 : need;
            snprintf(payload, sizeof(payload),
                     "{\"techId\":%d,\"count\":%d}", hot, n);
            if (ant_step(tid, 99, 9, payload) != 0) break;
            need -= n;
        }
        break;
    }
    case 37: { // flower harvest when ready
        id r = ant_query(1503, 1, "{}");
        id info = nil;
        // find dict with status+count+level via walk on "status" parents:
        // simplest: check content and nested "flowerInfo"-like dicts
        id content = dict_get(r, "content");
        if ([content isKindOfClass:[NSDictionary class]] &&
            dict_get(content, "status") && dict_get(content, "level"))
            info = content;
        if (!info) {
            // search all nested dicts
            id st = walk_find(r, "status");
            if (st && obj_int(st, -1) == 1) {
                ant_step(tid, 1503, 5, "{}");
                break;
            }
            ant_log_line("[AUTO] NV37 cay chua san sang thu hoach");
            break;
        }
        if (dict_int(info, "status", 0) == 1) ant_step(tid, 1503, 5, "{}");
        else ant_log_line("[AUTO] NV37 cay chua san sang (status=%d)",
                          dict_int(info, "status", -1));
        break;
    }
    case 41: { // insect farm: claim finished farm tasks
        id r = ant_query(1522, 2, "{}");
        int claimed = 0;
        // walk arrays recursively via a small explicit stack in ObjC objects
        id stack = [NSMutableArray arrayWithObject:r ?: NSSTR("")];
        while ([stack count] > 0 && claimed < remaining && !g_autoStop) {
            id obj = [stack lastObject];
            [stack removeLastObject];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                if (dict_int(obj, "taskStatus", -1) == 3 &&
                    dict_get(obj, "taskId")) {
                    long long ftid = [dict_get(obj, "taskId") longLongValue];
                    snprintf(payload, sizeof(payload),
                             "{\"taskId\":%lld}", ftid);
                    if (ant_step(tid, 1522, 3, payload) == 0) claimed++;
                }
                for (id child in [obj allValues]) [stack addObject:child];
            } else if ([obj isKindOfClass:[NSArray class]]) {
                for (NSUInteger i = 0; i < [obj count]; i++)
                    [stack addObject:[obj objectAtIndex:i]];
            }
        }
        if (!claimed) ant_log_line("[AUTO] NV41 chua co NV trai xong de linh");
        break;
    }
    case 35: { // quiz from embedded answer table
        id r = ant_query(1028, 1, "{}");
        int subject = obj_int(walk_find(r, "subjectId"), 0);
        int answer = 0;
        for (unsigned i = 0; i < sizeof(kQuizAnswers) / sizeof(kQuizAnswers[0]); i++)
            if (kQuizAnswers[i].subject == subject) answer = kQuizAnswers[i].answer;
        if (!subject || !answer) {
            ant_log_line("[AUTO] NV35 subjectId=%d chua co dap an, bo qua", subject);
            break;
        }
        snprintf(payload, sizeof(payload), "{\"answer\":%d}", answer);
        ant_step(tid, 1028, 2, payload);
        break;
    }
    case 10: { // pub draw, free ways only (no tickets, no crystals)
        static const int ways[3] = {1001, 1005, 1008};
        int done = 0;
        for (int cycle = 0; cycle < remaining + 1 && done < remaining && !g_autoStop; cycle++) {
            int before = done;
            for (int i = 0; i < 3 && done < remaining; i++) {
                snprintf(payload, sizeof(payload), "{\"way\":%d}", ways[i]);
                if (ant_step(tid, 1002, 1, payload) == 0) done++;
            }
            if (done == before) break;
        }
        ant_log_line("[AUTO] NV10 ap mien phi duoc %d/%d", done, remaining);
        break;
    }
    case 12: { // upgrade Red Head ant xN, never reset (no crystals)
        id r = ant_query(1001, 1, "{}");
        long long heroId = 0;
        id stack = [NSMutableArray arrayWithObject:r ?: NSSTR("")];
        while ([stack count] > 0 && !heroId) {
            id obj = [stack lastObject];
            [stack removeLastObject];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                if (dict_int(obj, "heroBaseId", -1) == 10006) {
                    id hid = dict_get(obj, "heroId");
                    if (!hid) hid = dict_get(obj, "id");
                    if (hid) heroId = [hid longLongValue];
                }
                for (id child in [obj allValues]) [stack addObject:child];
            } else if ([obj isKindOfClass:[NSArray class]]) {
                for (NSUInteger i = 0; i < [obj count]; i++)
                    [stack addObject:[obj objectAtIndex:i]];
            }
        }
        if (!heroId) {
            ant_log_line("[AUTO] NV12 khong tim thay Kien Dau Do (10006), bo qua");
            break;
        }
        for (int i = 0; i < remaining && !g_autoStop; i++) {
            snprintf(payload, sizeof(payload), "{\"heroId\":%lld}", heroId);
            if (ant_step(tid, 1001, 3, payload) != 0) break;
        }
        break;
    }
    default:
        ant_log_line("[AUTO] NV%d chua ho tro trong tweak v0.2", tid);
        break;
    }
}

static BOOL ant_task_supported(int tid) {
    switch (tid) {
        case 10: case 11: case 12: case 19: case 20:
        case 21: case 35: case 37: case 41:
            return YES;
        default: return NO;
    }
}

static void ant_daily_run(void) {
    if (g_gameFd < 0) {
        ant_auto_status("Auto: chua thay socket game, vao thanh truoc");
        ant_log_line("[AUTO] chua thay socket 8085, hay vao thanh truoc");
        return;
    }
    int score, castle, status[64], progress[64];
    ant_auto_status("Auto: dang doc danh sach NV ngay...");
    if (!ant_daily_state(&score, &castle, status, progress)) {
        ant_auto_status("Auto: khong doc duoc (102,1), xem log");
        return;
    }
    ant_log_line("[AUTO] bat dau: diem=%d thanh lv%d", score, castle);
    for (int tid = 1; tid < 64 && !g_autoStop; tid++) {
        if (status[tid] < 0 || status[tid] == 3 || status[tid] == 4) continue;
        int remaining = task_goal(tid) - progress[tid];
        if (remaining <= 0) continue;
        if (!ant_task_supported(tid)) {
            ant_log_line("[AUTO] NV%d (%d/%d) chua ho tro v0.2, bo qua",
                         tid, progress[tid], task_goal(tid));
            continue;
        }
        ant_auto_status("Auto: dang lam NV%d (%d/%d)...",
                        tid, progress[tid], task_goal(tid));
        ant_run_task(tid, remaining);
        usleep(500000);
    }
    ant_auto_status("Auto: dang linh diem + ruong cuoi luot...");
    ant_claim_end();
    ant_auto_status(g_autoStop ? "Auto: da dung, da linh diem cuoi luot"
                               : "Auto: xong luot NV ngay v0.2");
    ant_log_line("[AUTO] ket thuc luot (stop=%d)", g_autoStop);
}

static void *ant_daily_thread(void *arg) {
    (void)arg;
    @autoreleasepool {
        g_autoRunning = YES;
        ant_daily_run();
        g_autoRunning = NO;
    }
    return NULL;
}


// ---- UI controller ----
// Overlay window above the Unity window; touches outside button/panel pass
// through to the game.
@interface LCAntLegionWindow : UIWindow
@end
@implementation LCAntLegionWindow
- (id)hitTest:(CGPoint)p withEvent:(id)e {
    id hit = [super hitTest:p withEvent:e];
    if (hit == [[self rootViewController] view]) return nil;
    return hit;
}
@end

@interface LCAntLegionTool ()
- (void)ensureUI;
- (void)refreshStatus;
@end

static LCAntLegionTool *g_controller = nil;

static id ant_color(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}
static UIButton *ant_menu_button(id target, SEL action, const char *title, CGFloat y, CGFloat w) {
    UIButton *b = [UIButton buttonWithType:1];
    b.frame = (CGRect){{16, y}, {w - 32, 40}};
    b.backgroundColor = ant_color(0.16, 0.42, 0.24, 1);
    [[b layer] setCornerRadius:8];
    [b setTitle:NSSTR(title) forState:0];
    [b setTitleColor:[UIColor whiteColor] forState:0];
    [[b titleLabel] setFont:[UIFont boldSystemFontOfSize:15]];
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static void ant_delayed_init(void);
@implementation LCAntLegionTool {
    UIWindow *_overlay;
    UIViewController *_rootVC;
    UIButton *_button;
    UIView *_panel;
    UILabel *_status;
    UIButton *_logBtn;
    UIButton *_awakeBtn;
    double _lastDragEnd;
    BOOL _dragged;
}
- (void)appBecameActive { ant_delayed_init(); }

- (id)keyWindow {
    id app = [UIApplication sharedApplication];
    id w = [app keyWindow];
    if (!w) w = [[app windows] firstObject];
    return w;
}

- (id)overlayRoot {
    // Mirror iContainer's AutoClicker overlay: create the window bound to the
    // active window scene, controls added to the window itself.
    if (!_overlay) {
        id scene = [[[UIApplication sharedApplication] connectedScenes] anyObject];
        if (!scene) return nil;  // watchdog retries every 3s
        _overlay = [[LCAntLegionWindow alloc] initWithWindowScene:scene];
        [_overlay setWindowLevel:UIWindowLevelAlert + 100];
        _overlay.backgroundColor = ant_color(0, 0, 0, 0);
        _rootVC = [[UIViewController alloc] init];
        [[_rootVC view] setBackgroundColor:ant_color(0, 0, 0, 0)];
        [_overlay setRootViewController:_rootVC];
        ant_log_line("[UI] overlay window created with scene");
    }
    [_overlay setHidden:NO];
    return _overlay;
}

- (void)ensureUI {
    id root = [self overlayRoot];
    if (!_button) {
        _button = [UIButton buttonWithType:1];
        _button.frame = (CGRect){{16, 120}, {60, 60}};
        _button.backgroundColor = ant_color(0.10, 0.35, 0.18, 0.95);
        [[_button layer] setCornerRadius:30];
        [[_button layer] setBorderWidth:2];
        [[_button layer] setBorderColor:[ant_color(1, 1, 1, 0.9) CGColor]];
        [_button setTitle:NSSTR("ANT") forState:0];
        [_button setTitleColor:[UIColor whiteColor] forState:0];
        [[_button titleLabel] setFont:[UIFont boldSystemFontOfSize:16]];
        [_button addTarget:self action:@selector(toggleMenu)
          forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [_button addGestureRecognizer:pan];
        ant_log_line("[UI] ANT button created");
    }
    if (root) {
        if ([_button superview] != root) {
            [_button removeFromSuperview];
            [root addSubview:_button];
        }
        [root bringSubviewToFront:_button];
        if (_panel && ![_panel isHidden] && [_panel superview] == root)
            [root bringSubviewToFront:_panel];
    }

}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIView *v = [g view];
    CGPoint t = [g translationInView:[v superview]];
    if (t.x * t.x + t.y * t.y > 16) _dragged = YES;
    CGPoint c = [v center];
    [v setCenter:(CGPoint){c.x + t.x, c.y + t.y}];
    [g setTranslation:(CGPoint){0, 0} inView:[v superview]];
    _lastDragEnd = [[NSDate date] timeIntervalSince1970];
}

- (void)buildPanel:(id)window {
    CGRect screen = [[UIScreen mainScreen] bounds];
    CGFloat w = 320, h = 604;
    CGFloat x = (screen.size.width - w) / 2, y = (screen.size.height - h) / 2;
    if (x < 8) x = 8; if (y < 8) y = 8;
    _panel = [[UIView alloc] initWithFrame:(CGRect){{x, y}, {w, h}}];
    _panel.backgroundColor = ant_color(0.05, 0.08, 0.06, 0.96);
    [[_panel layer] setCornerRadius:14];
    _panel.clipsToBounds = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:(CGRect){{16, 12}, {w - 32, 28}}];
    title.text = NSSTR("Ant Legion Tool v1.0 (iContainer)");
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:18];
    title.textAlignment = 1;
    [_panel addSubview:title];

    id bundle = [NSBundle mainBundle];
    UILabel *info = [[UILabel alloc] initWithFrame:(CGRect){{16, 42}, {w - 32, 44}}];
    info.text = [NSString stringWithFormat:NSSTR("%@\nVersion %@ (%@)"),
                 [bundle bundleIdentifier],
                 [bundle objectForInfoDictionaryKey:NSSTR("CFBundleShortVersionString")],
                 [bundle objectForInfoDictionaryKey:NSSTR("CFBundleVersion")]];
    info.textColor = ant_color(0.8, 0.9, 0.8, 1);
    info.font = [UIFont systemFontOfSize:13];
    info.textAlignment = 1;
    info.numberOfLines = 0;
    [_panel addSubview:info];

    _status = [[UILabel alloc] initWithFrame:(CGRect){{16, 90}, {w - 32, 92}}];
    _status.textColor = [UIColor whiteColor];
    _status.font = [UIFont systemFontOfSize:13];
    _status.numberOfLines = 0;
    [_panel addSubview:_status];

    UIButton *hookBtn = ant_menu_button(self, @selector(installHooks),
                                        "Gan hook 8085", 188, w);
    hookBtn.backgroundColor = ant_color(0.10, 0.30, 0.45, 1);
    [_panel addSubview:hookBtn];
    UIButton *runBtn = ant_menu_button(self, @selector(runDaily),
                                       "CHAY NV NGAY", 236, w);
    runBtn.backgroundColor = ant_color(0.55, 0.32, 0.05, 1);
    [_panel addSubview:runBtn];
    UIButton *stopBtn = ant_menu_button(self, @selector(stopDaily),
                                        "Dung auto (van linh diem)", 284, w);
    stopBtn.backgroundColor = ant_color(0.45, 0.16, 0.16, 1);
    [_panel addSubview:stopBtn];
    _logBtn = ant_menu_button(self, @selector(toggleLog), "", 332, w);
    [_panel addSubview:_logBtn];
    _awakeBtn = ant_menu_button(self, @selector(toggleAwake), "", 380, w);
    [_panel addSubview:_awakeBtn];
    [_panel addSubview:ant_menu_button(self, @selector(copyLogPath),
                                       "Copy duong dan file log", 428, w)];
    [_panel addSubview:ant_menu_button(self, @selector(clearLog),
                                       "Xoa log", 476, w)];
    UIButton *close = ant_menu_button(self, @selector(toggleMenu), "Dong", 524, w);
    close.backgroundColor = ant_color(0.45, 0.16, 0.16, 1);
    [_panel addSubview:close];

    [window addSubview:_panel];
}

- (void)refreshStatus {
    if (!_status) return;
    _status.text = [NSString stringWithFormat:
        NSSTR("Hook 8085: %@  Socket game: %@\nTX: %ld goi   RX: %ld goi\nGoi cuoi: dest=%d cmd=%d\n%s"),
        NSSTR(g_hookStatus),
        g_gameFd >= 0 ? NSSTR("da thay") : NSSTR("chua thay"),
        g_txCount, g_rxCount, g_lastDest, g_lastCmd, g_autoStatus];
    [_logBtn setTitle:g_logEnabled ? NSSTR("Log 8085: BAT (bam de tat)")
                                   : NSSTR("Log 8085: TAT (bam de bat)") forState:0];
    BOOL awake = [[UIApplication sharedApplication] isIdleTimerDisabled];
    [_awakeBtn setTitle:awake ? NSSTR("Giu man hinh sang: BAT")
                              : NSSTR("Giu man hinh sang: TAT") forState:0];
}

- (void)toggleMenu {
    double now = [[NSDate date] timeIntervalSince1970];
    if (_dragged && now - _lastDragEnd < 0.35) { _dragged = NO; return; }
    _dragged = NO;
    id window = [self overlayRoot];
    if (!window) return;
    if (!_panel) [self buildPanel:window];
    if ([_panel superview] != window) {
        [_panel removeFromSuperview];
        [window addSubview:_panel];
    }
    [_panel setHidden:![_panel isHidden]];
    if (![_panel isHidden]) {
        [window bringSubviewToFront:_panel];
        [self refreshStatus];
    }
}

- (void)installHooks {
    ant_install_hooks();
    [self refreshStatus];
}
- (void)runDaily {
    if (g_autoRunning) return;
    g_autoStop = NO;
    pthread_t thread;
    pthread_create(&thread, NULL, ant_daily_thread, NULL);
    pthread_detach(thread);
    [self refreshStatus];
}
- (void)stopDaily {
    g_autoStop = YES;
    ant_auto_status("Auto: dang dung, se linh diem cuoi luot...");
    [self refreshStatus];
}
- (void)toggleLog { g_logEnabled = !g_logEnabled; [self refreshStatus]; }
- (void)toggleAwake {
    id app = [UIApplication sharedApplication];
    [app setIdleTimerDisabled:![app isIdleTimerDisabled]];
    [self refreshStatus];
}
- (void)clearLog {
    os_unfair_lock_lock(&g_lock);
    FILE *f = fopen(g_logPath, "w");
    if (f) fclose(f);
    g_txCount = g_rxCount = 0; g_lastDest = g_lastCmd = -1;
    os_unfair_lock_unlock(&g_lock);
    [self refreshStatus];
}
- (void)copyLogPath {
    [[UIPasteboard generalPasteboard] setString:NSSTR(g_logPath)];
}

+ (void)startAntLegionTool {
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ant_delayed_init(); });
        }];
    // Fallback if DidFinishLaunching already fired before registration.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ ant_delayed_init(); });
}
@end

static void ant_watchdog(void) {
    // No auto hook here: manual menu button only (startup hook crashed).
    [g_controller ensureUI];
    if (g_controller) [g_controller refreshStatus];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3LL * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ ant_watchdog(); });
}

static BOOL g_initDone = NO;
static void ant_delayed_init(void) {
    if (g_initDone) return;
    g_initDone = YES;
    ant_setup_log_path();
    id bundleId = [[NSBundle mainBundle] bundleIdentifier];
    const char *bid = bundleId ? [bundleId UTF8String] : "";
    // No bundle-id gate: inside LiveContainer mainBundle may report the host
    // app, which silently disabled v0.2.2's UI. The tweak folder assignment
    // already scopes this to Ant Legion.
    ant_log_line("[AntTweak] init v1.0 (iContainer) bundle=%s log=%s", bid, g_logPath);
    if (!g_controller) g_controller = [[LCAntLegionTool alloc] init];
    [g_controller ensureUI];
    ant_hook_load_last_step();
    ant_watchdog();
}
