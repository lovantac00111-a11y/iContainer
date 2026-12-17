//
//  AntLegionTool.m
//  TweakLoader (iContainer built-in tool, modelled on AutoClicker)
//
//  Floating "ANT" button + VMOS-style 3-tab panel (Nhiem vu ngay / Nhiem vu
//  khac / Su kien) inside Ant Legion, 8085 packet hooks via fishhook-style
//  symbol-pointer rebinding (MSHookFunction inline hook returned orig NULL
//  live), auto ported from Lua/Headless per PORT_CONTRACT plus dot 1 Lua
//  UI press (runner + NV37/11/20/19/35/10 + gain_harvest/union_gift +
//  end-of-run claim by pressing the real NV button; rest socket, events
//  socket), hard crystal block in the send path, crystal measured
//  before/after every Lua item. Opening the panel installs hooks (rebinding is
//  live-safe) and reads live state for all 3 tabs.
//  Enabled per-app by guestAppInfo[@"enableAntLegion"]; started from
//  UIKit+GuestHooks constructor like the other built-in tools.
//
#import "AntLegionTool.h"
#import "../LiveContainer/utils.h"
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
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
static char g_autoStatus[256] = "Chưa chạy";
static char g_playerId[64] = {0};
static long long g_crystalBalance = -1;
static int g_castleLevel = -1, g_dailyScore = -1;
static BOOL g_liveValid = NO;
static char g_liveError[256] = "chưa đọc live";
static long long g_liveReadAt = 0;
static char g_liveSource[32] = "";
static volatile BOOL g_luaDangerAbort = NO;
static void ant_ui_log_push(const char *msg);
static BOOL ant_blocked_send(int dest, int cmd);
static id ant_query(int dest, int cmd, const char *payload);
static int ant_step(int taskId, int dest, int cmd, const char *payload);

// Lua snippet runner API (dot 1 Lua an UI, RESEARCH_IOS_RUNNER).
typedef enum {
    ANT_LUA_OK = 0,
    ANT_LUA_ERR_LOAD,
    ANT_LUA_ERR_RUNTIME,
    ANT_LUA_ERR_NO_STATE,
    ANT_LUA_ERR_TIMEOUT_QUEUE,
    ANT_LUA_CANCELLED,
    ANT_LUA_BUSY
} AntLuaRc;
typedef struct {
    AntLuaRc rc;
    int luaRc;
    char result[1024];
    int queueMs;
    int execMs;
} AntLuaResult;
enum { ANT_MODE_SOCKET = 0, ANT_MODE_LUA = 1 };
enum { ANT_TASK_OK = 0, ANT_TASK_NOT_READY = 1, ANT_TASK_PARTIAL = 2,
       ANT_TASK_STOPPED = 3, ANT_TASK_DANGER = 4 };
static BOOL ant_lua_exec(const char *tag, NSString *snippet,
                         int queueTimeoutMs, AntLuaResult *out);
static void ant_lua_exec_here(const char *tag, NSString *snippet,
                              AntLuaResult *out);
static void ant_lua_cancel_pending(void);
static BOOL ant_lua_wait_ms(int ms);
static long long ant_lua_crystal(void);
static volatile BOOL g_luaCacheStale = YES;

// RX responses captured for the auto engine (ring buffer).
typedef struct { long seq; int dest, cmd; char *json; int len; } AntResp;
static AntResp g_resps[256];
static long g_respSeq = 0;

static void ant_log_line(const char *fmt, ...) {
    char msg[4096];
    va_list ap; va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    NSLog(@"[AntTweak] %@", NSSTR(msg));
    ant_ui_log_push(msg);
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


// ---- Auto-update script rieng (khong can IPA moi) ----
// Ken may chu luu: https://ant.autoantlegion.online/lua-update/
// ios-manifest.json (+ .sig ECDSA P-256 khoa rieng iOS) -> bundle
// ios-script-<version>.json {version,name,snippets:{ten:lua},defaults:{}}.
// Snippet ghi de theo ten kSnip*/ant_snip_* (template {0},{1}...);
// ban nhung trong IPA la fallback. Tai xong chi nap tu luot chay ke
// tiep (pending -> active o dau luot), nap loi quay ban cu + danh dau
// ban loi. Rao kim cuong/guard shop nam native: snippet guard/probe
// khong ghi de duoc, bundle chua lenh kim cuong bi chan bi tu choi.
static int g_scriptVersion = 0; // 0 = ban nhung trong IPA
static NSDictionary *g_scriptSnippets = nil;
static NSDictionary *g_scriptDefaults = nil;
static char g_scriptStatus[160] = "chua kiem tra";
static long long g_scriptCheckedAt = 0;
static BOOL g_scriptChecking = NO;
static NSString *const kScriptBaseURL =
    @"https://ant.autoantlegion.online/lua-update/";
static NSString *const kScriptPublicKeyB64 =
    @"MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE9gRpHxlaB1B+dj6Cz4jTGupAtHBAMenUTf7SJ50OAcu6WOfNcjoN15uoY9yTMiqRjbcsFeDDGnZ13Gf24dMGEg==";

static NSString *ant_script_path(NSString *name) {
    if (!g_logPath[0]) ant_setup_log_path();
    NSString *dir = [NSSTR(g_logPath) stringByDeletingLastPathComponent];
    return [dir stringByAppendingPathComponent:name];
}
static BOOL ant_script_validate(NSData *data, int *versionOut,
                                NSDictionary **snipsOut,
                                NSDictionary **defaultsOut) {
    if (!data || [data length] == 0 || [data length] > 512 * 1024)
        return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0
                                               error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    int version = [[obj objectForKey:@"version"] intValue];
    if (version <= 0) return NO;
    NSDictionary *snips = [obj objectForKey:@"snippets"];
    if (snips && ![snips isKindOfClass:[NSDictionary class]]) return NO;
    static NSArray *nativeOnly = nil;
    static NSArray *banned = nil;
    if (!nativeOnly) {
        nativeOnly = @[@"UiSnapshot", @"Probe", @"MainCheck", @"NavScene",
                       @"Back", @"GotoCity", @"VipCheck", @"VipClose"];
        banned = @[@"(99,3", @"(1043,4", @"(1043,8", @"(1043,12",
                   @"(135,7", @"(1001,6", @"(1522,4", @"(1504,8",
                   @"(1029,25", @"(1029,6"];
    }
    for (id name in snips) {
        id code = [snips objectForKey:name];
        if (![name isKindOfClass:[NSString class]] ||
            ![code isKindOfClass:[NSString class]] ||
            [code length] > 65536 ||
            [nativeOnly containsObject:name])
            return NO;
        NSString *flat = [code stringByReplacingOccurrencesOfString:@" "
                                                         withString:@""];
        for (NSString *bad in banned)
            if ([flat rangeOfString:bad].location != NSNotFound) return NO;
    }
    NSDictionary *defs = [obj objectForKey:@"defaults"];
    if (defs && ![defs isKindOfClass:[NSDictionary class]]) return NO;
    if (versionOut) *versionOut = version;
    if (snipsOut) *snipsOut = snips ?: @{};
    if (defaultsOut) *defaultsOut = defs ?: @{};
    return YES;
}
static BOOL ant_script_load_data(NSData *data) {
    int version = 0;
    NSDictionary *snips = nil, *defs = nil;
    if (!ant_script_validate(data, &version, &snips, &defs)) return NO;
    g_scriptVersion = version;
    g_scriptSnippets = snips;
    g_scriptDefaults = defs;
    return YES;
}
// Nap ban active; pending moi hon (chua bi danh dau loi) chi kich hoat
// o day = dau luot chay / mo panel, khong bao gio giua luot.
static void ant_script_load_active(void) {
    if (g_autoRunning) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *active = ant_script_path(@"script_active.json");
    NSString *pending = ant_script_path(@"script_pending.json");
    NSString *prev = ant_script_path(@"script_prev.json");
    NSString *badPath = ant_script_path(@"script_bad.txt");
    int badVersion = [[NSString stringWithContentsOfFile:badPath
        encoding:NSUTF8StringEncoding error:nil] intValue];
    NSData *pendData = [NSData dataWithContentsOfFile:pending];
    int pendVersion = 0;
    if (pendData &&
        ant_script_validate(pendData, &pendVersion, nil, nil) &&
        pendVersion > g_scriptVersion && pendVersion != badVersion) {
        [fm removeItemAtPath:prev error:nil];
        [fm moveItemAtPath:active toPath:prev error:nil];
        [fm moveItemAtPath:pending toPath:active error:nil];
        ant_log_line("[SCRIPT] kich hoat script v%d tu luot nay",
                     pendVersion);
    } else if (pendData && pendVersion == badVersion) {
        [fm removeItemAtPath:pending error:nil];
    }
    NSData *data = [NSData dataWithContentsOfFile:active];
    if (!data) return; // chua co ban tai ve: dung ban nhung v0
    if (ant_script_load_data(data)) return;
    // Nap loi: danh dau ban loi, quay ban cu.
    int badV = [[[NSJSONSerialization JSONObjectWithData:data options:0
        error:nil] objectForKey:@"version"] intValue];
    if (badV > 0)
        [[NSString stringWithFormat:@"%d", badV]
            writeToFile:badPath atomically:YES
               encoding:NSUTF8StringEncoding error:nil];
    [fm removeItemAtPath:active error:nil];
    [fm moveItemAtPath:prev toPath:active error:nil];
    NSData *prevData = [NSData dataWithContentsOfFile:active];
    if (!prevData || !ant_script_load_data(prevData)) {
        g_scriptVersion = 0;
        g_scriptSnippets = nil;
        g_scriptDefaults = nil;
    }
    ant_log_line("[SCRIPT] ban v%d nap loi, da quay script v%d",
                 badV, g_scriptVersion);
    snprintf(g_scriptStatus, sizeof(g_scriptStatus),
             "ban v%d loi, da quay v%d", badV, g_scriptVersion);
}
static NSString *ant_snip_named(NSString *name, NSString *builtin) {
    NSString *over = [g_scriptSnippets objectForKey:name];
    return over ?: builtin;
}
static NSString *ant_snip_template(NSString *name, NSArray *args) {
    NSString *tpl = [g_scriptSnippets objectForKey:name];
    if (!tpl) return nil;
    NSString *out = tpl;
    for (NSUInteger i = 0; i < [args count]; i++)
        out = [out stringByReplacingOccurrencesOfString:
            [NSString stringWithFormat:@"{%lu}", (unsigned long)i]
            withString:[args objectAtIndex:i]];
    return out;
}
static NSString *ant_sha256_hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256([data bytes], (CC_LONG)[data length], digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
static BOOL ant_script_verify_sig(NSData *manifest, NSData *sig) {
    NSData *spki = [[NSData alloc]
        initWithBase64EncodedString:kScriptPublicKeyB64 options:0];
    // iOS SecKeyCreateWithData can diem EC tho 04||X||Y (65 byte cuoi
    // cua X.509 SPKI), khong phai ca SPKI.
    NSData *keyData = [spki length] > 65
        ? [spki subdataWithRange:NSMakeRange([spki length] - 65, 65)]
        : spki;
    NSDictionary *attrs = @{
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
        (id)kSecAttrKeySizeInBits: @256};
    SecKeyRef key = SecKeyCreateWithData((CFDataRef)keyData,
                                         (CFDictionaryRef)attrs, nil);
    if (!key) return NO;
    BOOL ok = SecKeyVerifySignature(
        key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
        (CFDataRef)manifest, (CFDataRef)sig, nil);
    CFRelease(key);
    return ok;
}
static NSData *ant_script_fetch(NSString *url, NSUInteger maxLen) {
    NSURLRequest *req = [NSURLRequest
        requestWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
        timeoutInterval:15];
    __block NSData *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp,
                            NSError *err) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
            if (!err && http.statusCode == 200 && data &&
                [data length] <= maxLen)
                result = data;
            dispatch_semaphore_signal(sem);
        }] resume];
    dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    return result;
}
// Kiem tra cap nhat script ngam (toi da 30 phut/lan khi mo panel,
// manual=YES khi bam nut). Chi GET file tinh, khong gui token/thong so.
static void ant_script_check(BOOL manual) {
    if (g_scriptChecking) return;
    long long now = (long long)time(NULL);
    if (!manual && now - g_scriptCheckedAt < 1800) return;
    g_scriptCheckedAt = now;
    g_scriptChecking = YES;
    dispatch_async(dispatch_get_global_queue(
        DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        NSString *status = nil;
        NSData *manifestData = ant_script_fetch(
            [kScriptBaseURL stringByAppendingString:@"ios-manifest.json"],
            65536);
        NSData *sigData = ant_script_fetch(
            [kScriptBaseURL stringByAppendingString:
                @"ios-manifest.json.sig"], 10240);
        if (!manifestData || !sigData) {
            status = @"khong doc duoc manifest (mang/may chu)";
        } else if (!ant_script_verify_sig(manifestData, sigData)) {
            status = @"chu ky manifest khong dung, bo qua";
            ant_log_line("[SCRIPT] chu ky manifest SAI, khong tai");
        } else {
            id m = [NSJSONSerialization JSONObjectWithData:manifestData
                                                   options:0 error:nil];
            int version = [[m objectForKey:@"version"] intValue];
            NSString *bundle = [m objectForKey:@"bundle"];
            NSString *sha = [m objectForKey:@"bundleSha256"];
            if (![[m objectForKey:@"kind"] isEqual:@"ios-script"] ||
                version <= 0 ||
                ![bundle hasPrefix:@"ios-script-"] ||
                [bundle rangeOfString:@"/"].location != NSNotFound) {
                status = @"manifest khong dung dinh dang";
            } else if (version <= g_scriptVersion) {
                status = [NSString stringWithFormat:
                    @"da moi nhat (v%d)", g_scriptVersion];
            } else {
                NSData *data = ant_script_fetch(
                    [kScriptBaseURL stringByAppendingString:bundle],
                    512 * 1024);
                int bv = 0;
                if (!data ||
                    ![ant_sha256_hex(data) isEqualToString:sha] ||
                    !ant_script_validate(data, &bv, nil, nil) ||
                    bv != version) {
                    status = @"bundle loi hash/dinh dang, giu ban cu";
                    ant_log_line("[SCRIPT] bundle v%d loi, giu v%d",
                                 version, g_scriptVersion);
                } else {
                    [data writeToFile:ant_script_path(
                        @"script_pending.json") atomically:YES];
                    status = [NSString stringWithFormat:
                        @"da tai v%d, nap tu luot chay ke tiep", version];
                    ant_log_line("[SCRIPT] da tai script v%d (pending), "
                                 "nap tu luot ke tiep", version);
                }
            }
        }
        snprintf(g_scriptStatus, sizeof(g_scriptStatus), "%s",
                 [status UTF8String]);
        g_scriptChecking = NO;
    });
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
// Crash forensics for Lua snippets: synchronously record the exact step
// (tag + phase) before/after every snippet in last-lua-step.txt, fsync'd,
// so if the game dies mid-snippet the next panel open shows where.
static char g_prevLuaStep[1200] = "";
static char g_prevLuaStepPrev[1200] = "";
static BOOL g_prevLuaStepLoaded = NO;
static void ant_lua_step_write(const char *tag, const char *phase,
                               const char *detail) {
    if (tag && strcmp(tag, "ui-snapshot") == 0) return;
    if (!g_logPath[0]) ant_setup_log_path();
    char path[1100];
    snprintf(path, sizeof(path), "%s", g_logPath);
    char *slash = strrchr(path, '/');
    if (slash) strcpy(slash + 1, "last-lua-step.txt");
    struct stat st;
    BOOL rotate = stat(path, &st) == 0 && st.st_size > 131072;
    FILE *f = fopen(path, rotate ? "w" : "a");
    if (!f) return;
    if (rotate) fprintf(f, "history:rotate file>128KB\n");
    fprintf(f, "%s:%s %s\n", tag ? tag : "?", phase ? phase : "?",
            detail ? detail : "");
    fflush(f);
    fsync(fileno(f));
    fclose(f);
}
static void ant_lua_step_load_last(void) {
    if (g_prevLuaStepLoaded) return;
    g_prevLuaStepLoaded = YES;
    if (!g_logPath[0]) ant_setup_log_path();
    char path[1100];
    snprintf(path, sizeof(path), "%s", g_logPath);
    char *slash = strrchr(path, '/');
    if (slash) strcpy(slash + 1, "last-lua-step.txt");
    FILE *f = fopen(path, "r");
    if (!f) return;
    char buf[1200] = {0};
    char lastDone[1200] = {0}, prevDone[1200] = {0};
    while (fgets(buf, sizeof(buf), f)) {
        buf[strcspn(buf, "\r\n")] = 0;
        if (!buf[0]) continue;
        snprintf(g_prevLuaStep, sizeof(g_prevLuaStep), "%s", buf);
        if (strstr(buf, ":done ")) {
            snprintf(prevDone, sizeof(prevDone), "%s", lastDone);
            snprintf(lastDone, sizeof(lastDone), "%s", buf);
        }
    }
    fclose(f);
    // If the last line is a completed step, show the completed step
    // before it; if we died mid-step, show the last completed step.
    const char *prev = strstr(g_prevLuaStep, ":done ") ? prevDone : lastDone;
    snprintf(g_prevLuaStepPrev, sizeof(g_prevLuaStepPrev), "%s", prev);
    if (g_prevLuaStep[0])
        ant_log_line("[LUA] lan truoc dung o: %s", g_prevLuaStep);
    if (g_prevLuaStepPrev[0])
        ant_log_line("[LUA] buoc truoc do: %s", g_prevLuaStepPrev);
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


// Capture own playerId + crystal balance from RX without logging payloads.
static id ant_json_parse(const char *bytes, int len);
static void ant_capture_walk(id obj) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        id pid = [obj objectForKey:@"playerId"];
        if (pid && ([pid isKindOfClass:[NSNumber class]] ||
                    [pid isKindOfClass:[NSString class]])) {
            const char *s = [[pid description] UTF8String];
            if (s && strlen(s) > 6 && !g_playerId[0])
                snprintf(g_playerId, sizeof(g_playerId), "%s", s);
        }
        id crystal = [obj objectForKey:@"crystal"];
        if ([crystal isKindOfClass:[NSNumber class]]) {
            long long total = [crystal longLongValue];
            id voucher = [obj objectForKey:@"crystalVoucher"];
            if ([voucher isKindOfClass:[NSNumber class]])
                total += [voucher longLongValue];
            id rmb = [obj objectForKey:@"rmb"];
            if ([rmb isKindOfClass:[NSNumber class]])
                total += [rmb longLongValue];
            if (total >= 0) g_crystalBalance = total;
        }
        if ([[obj objectForKey:@"type"] intValue] == 6) {
            id current = [obj objectForKey:@"current"];
            if ([current isKindOfClass:[NSDictionary class]]) {
                id value = [current objectForKey:@"currentValue"];
                if ([value isKindOfClass:[NSNumber class]])
                    g_crystalBalance = [value longLongValue];
            }
        }
        for (id child in [obj allValues]) ant_capture_walk(child);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < [obj count]; i++)
            ant_capture_walk([obj objectAtIndex:i]);
    }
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
    if (dir[0] == 'R' && p->payload_len > 0 && p->payload_len < 512 * 1024 &&
        (p->dest == 3 || contains_ci((const char *)p->payload, p->payload_len,
                                     "valueResultSet") ||
         contains_ci((const char *)p->payload, p->payload_len, "\"crystal\""))) {
        id parsed = ant_json_parse((const char *)p->payload, p->payload_len);
        if (parsed) ant_capture_walk(parsed);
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
    // Quan sat TX: lenh bi chan cung ma khong phai do ant_inject gui
    // (sn ngoai dai 0x40000000+ cua minh, vd game tu gui khi an nut Lua
    // UI) -> canh bao ngay. Chi log, khong nuot goi (vo stream/UI treo).
    if (dir[0] == 'T' && ant_blocked_send(p->dest, p->cmd) &&
        !(p->sn >= 0x40000000u && p->sn < 0x40100000u)) {
        fprintf(f, "%s CANH BAO TX lenh kim cuong bi chan (%d,%d) sn=%u "
                   "khong phai auto gui\n", ts, p->dest, p->cmd, p->sn);
    }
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
    struct sockaddr_storage addr; socklen_t len = sizeof(addr);
    if (getpeername(fd, (struct sockaddr *)&addr, &len) != 0) return -1;
    unsigned short port = 0;
    if (addr.ss_family == 2)        // AF_INET
        port = ((struct sockaddr_in *)&addr)->sin_port;
    else if (addr.ss_family == 30)  // AF_INET6 (iOS)
        port = ((struct sockaddr_in6 *)&addr)->sin6_port;
    else return -1;
    return (port >> 8) | ((port & 0xff) << 8);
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
    if (addr && (addr->sa_family == 2 || addr->sa_family == 30)) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        unsigned short rawPort = addr->sa_family == 2
            ? in->sin_port
            : ((const struct sockaddr_in6 *)addr)->sin6_port;
        int port = (rawPort >> 8) | ((rawPort & 0xff) << 8);
        if (port == 8085) { g_gameFd = fd; g_luaCacheStale = YES; }
        if (port == 8085 && g_logPath[0]) {
            char ip[64] = {0};
            if (addr->sa_family == 2)
                inet_ntop(2, &in->sin_addr, ip, sizeof(ip));
            else
                inet_ntop(30,
                          &((const struct sockaddr_in6 *)addr)->sin6_addr,
                          ip, sizeof(ip));
            os_unfair_lock_lock(&g_lock);
            FILE *f = fopen(g_logPath, "a");
            if (f) { fprintf(f, "CONNECT %s:8085 rc=%d\n", ip, r); fclose(f); }
            os_unfair_lock_unlock(&g_lock);
        }
    }
    return r;
}


// ---- Lua bridge step 1 (read-only probe via IL2CPP) ----
// IPA analysis (IPA_ANALYSIS.md): LuaJIT 2.1 + SLua are statically linked
// into UnityFramework and export lua_*/il2cpp_* symbols, but the game
// calls lua_* internally in the same image (no import), so rebinding
// _lua_pcall cannot intercept game calls to capture lua_State. Instead
// fetch the state through the IL2CPP API: SLua.LuaSvr.mainState ->
// LuaState object -> field l_ (offset from il2cpp_field_get_offset,
// never hardcoded) -> lua_State*, then call luaL_loadstring/lua_pcall
// directly via dlsym. Snippet is read-only (type() checks only).
typedef int (*AntLuaPcall)(void *L, int nargs, int nresults, int errfunc);
typedef int (*AntLuaLoadString)(void *L, const char *str);
typedef int (*AntLuaGetTop)(void *L);
typedef void (*AntLuaSetTop)(void *L, int idx);
typedef const char *(*AntLuaToLString)(void *L, int idx, size_t *len);
typedef int (*AntLuaType)(void *L, int idx);
typedef void (*AntLuaPushCFunction)(void *L, int (*fn)(void *));
static AntLuaPcall fn_lua_pcall = NULL;
static AntLuaLoadString fn_luaL_loadstring = NULL;
static AntLuaGetTop fn_lua_gettop = NULL;
static AntLuaSetTop fn_lua_settop = NULL;
static AntLuaToLString fn_lua_tolstring = NULL;
static AntLuaType fn_lua_type = NULL;
static AntLuaPushCFunction fn_lua_pushcfunction = NULL;

typedef void *(*AntIl2cppDomainGet)(void);
typedef const void **(*AntIl2cppGetAssemblies)(void *domain, size_t *size);
typedef void *(*AntIl2cppAssemblyGetImage)(const void *assembly);
typedef void *(*AntIl2cppClassFromName)(void *image, const char *ns,
                                         const char *name);
typedef void *(*AntIl2cppGetField)(void *klass, const char *name);
typedef void (*AntIl2cppStaticGet)(void *field, void *out);
typedef size_t (*AntIl2cppFieldOffset)(void *field);
typedef void *(*AntIl2cppObjectGetClass)(void *obj);
typedef void *(*AntIl2cppThreadAttach)(void *domain);
static AntIl2cppDomainGet fn_il2cpp_domain_get = NULL;
static AntIl2cppGetAssemblies fn_il2cpp_domain_get_assemblies = NULL;
static AntIl2cppAssemblyGetImage fn_il2cpp_assembly_get_image = NULL;
static AntIl2cppClassFromName fn_il2cpp_class_from_name = NULL;
static AntIl2cppGetField fn_il2cpp_class_get_field_from_name = NULL;
static AntIl2cppStaticGet fn_il2cpp_field_static_get_value = NULL;
static AntIl2cppFieldOffset fn_il2cpp_field_get_offset = NULL;
static AntIl2cppObjectGetClass fn_il2cpp_object_get_class = NULL;
static AntIl2cppThreadAttach fn_il2cpp_thread_attach = NULL;

static BOOL ant_lua_resolve(void) {
    if (!fn_lua_pcall)
        fn_lua_pcall = (AntLuaPcall)dlsym(RTLD_DEFAULT, "lua_pcall");
    if (!fn_luaL_loadstring)
        fn_luaL_loadstring = (AntLuaLoadString)dlsym(RTLD_DEFAULT, "luaL_loadstring");
    if (!fn_lua_gettop)
        fn_lua_gettop = (AntLuaGetTop)dlsym(RTLD_DEFAULT, "lua_gettop");
    if (!fn_lua_settop)
        fn_lua_settop = (AntLuaSetTop)dlsym(RTLD_DEFAULT, "lua_settop");
    if (!fn_lua_tolstring)
        fn_lua_tolstring = (AntLuaToLString)dlsym(RTLD_DEFAULT, "lua_tolstring");
    if (!fn_lua_type)
        fn_lua_type = (AntLuaType)dlsym(RTLD_DEFAULT, "lua_type");
    if (!fn_lua_pushcfunction)
        fn_lua_pushcfunction = (AntLuaPushCFunction)dlsym(RTLD_DEFAULT, "lua_pushcfunction");
    if (!fn_il2cpp_domain_get)
        fn_il2cpp_domain_get = (AntIl2cppDomainGet)dlsym(RTLD_DEFAULT, "il2cpp_domain_get");
    if (!fn_il2cpp_domain_get_assemblies)
        fn_il2cpp_domain_get_assemblies = (AntIl2cppGetAssemblies)dlsym(RTLD_DEFAULT, "il2cpp_domain_get_assemblies");
    if (!fn_il2cpp_assembly_get_image)
        fn_il2cpp_assembly_get_image = (AntIl2cppAssemblyGetImage)dlsym(RTLD_DEFAULT, "il2cpp_assembly_get_image");
    if (!fn_il2cpp_class_from_name)
        fn_il2cpp_class_from_name = (AntIl2cppClassFromName)dlsym(RTLD_DEFAULT, "il2cpp_class_from_name");
    if (!fn_il2cpp_class_get_field_from_name)
        fn_il2cpp_class_get_field_from_name = (AntIl2cppGetField)dlsym(RTLD_DEFAULT, "il2cpp_class_get_field_from_name");
    if (!fn_il2cpp_field_static_get_value)
        fn_il2cpp_field_static_get_value = (AntIl2cppStaticGet)dlsym(RTLD_DEFAULT, "il2cpp_field_static_get_value");
    if (!fn_il2cpp_field_get_offset)
        fn_il2cpp_field_get_offset = (AntIl2cppFieldOffset)dlsym(RTLD_DEFAULT, "il2cpp_field_get_offset");
    if (!fn_il2cpp_object_get_class)
        fn_il2cpp_object_get_class = (AntIl2cppObjectGetClass)dlsym(RTLD_DEFAULT, "il2cpp_object_get_class");
    if (!fn_il2cpp_thread_attach)
        fn_il2cpp_thread_attach = (AntIl2cppThreadAttach)dlsym(RTLD_DEFAULT, "il2cpp_thread_attach");
    return fn_lua_pcall && fn_luaL_loadstring && fn_lua_gettop &&
           fn_lua_settop && fn_lua_tolstring && fn_lua_type &&
           fn_il2cpp_domain_get &&
           fn_il2cpp_domain_get_assemblies && fn_il2cpp_assembly_get_image &&
           fn_il2cpp_class_from_name && fn_il2cpp_class_get_field_from_name &&
           fn_il2cpp_field_static_get_value && fn_il2cpp_field_get_offset;
}

static void ant_lua_fail(const char *step);
static void *g_luaMainStateField = NULL;
static void *g_luaStateObj = NULL;
static size_t g_luaLFieldOffset = 0;
static void *g_luaState = NULL;
// Validate re truoc moi snippet (main thread): doc lai static mainState
// + l_ theo offset da cache, so voi cache. Khac -> Lua restart/doi acc,
// cap nhat cache. NULL -> xoa cache, fetch lai lan sau. Khong bao gio
// dung L cache ma khong validate (L cu sau relogin la con tro treo).
static void *ant_lua_state_cached(void);
static void *ant_lua_fetch_state(BOOL verbose);
// Walk domain -> assemblies -> SLua.LuaSvr.mainState -> LuaState.l_.
// Logs the exact step that fails; returns lua_State* or NULL.
static void *ant_lua_fetch_state(BOOL verbose) {
    void *domain = fn_il2cpp_domain_get();
    if (!domain) { ant_lua_fail("il2cpp_domain_get=NULL"); ant_log_line("[LUA] il2cpp_domain_get = NULL"); return NULL; }
    if (fn_il2cpp_thread_attach) fn_il2cpp_thread_attach(domain);
    size_t nAsm = 0;
    const void **asms = fn_il2cpp_domain_get_assemblies(domain, &nAsm);
    if (!asms || nAsm == 0) {
        ant_lua_fail("domain_get_assemblies rỗng"); ant_log_line("[LUA] il2cpp_domain_get_assemblies rong (%zu)", nAsm);
        return NULL;
    }
    void *luaSvr = NULL, *image = NULL;
    for (size_t i = 0; i < nAsm && !luaSvr; i++) {
        void *img = fn_il2cpp_assembly_get_image(asms[i]);
        if (!img) continue;
        luaSvr = fn_il2cpp_class_from_name(img, "SLua", "LuaSvr");
        if (luaSvr) image = img;
    }
    if (!luaSvr) {
        ant_lua_fail("không thấy class SLua.LuaSvr"); ant_log_line("[LUA] khong thay class SLua.LuaSvr trong %zu assembly", nAsm);
        return NULL;
    }
    void *field = fn_il2cpp_class_get_field_from_name(luaSvr, "mainState");
    if (!field) field = fn_il2cpp_class_get_field_from_name(luaSvr, "MainState");
    if (!field) {
        ant_lua_fail("LuaSvr không có field mainState"); ant_log_line("[LUA] LuaSvr khong co field mainState/MainState");
        return NULL;
    }
    void *stateObj = NULL;
    fn_il2cpp_field_static_get_value(field, &stateObj);
    if (!stateObj) {
        ant_lua_fail("LuaSvr.mainState=NULL"); ant_log_line("[LUA] LuaSvr.mainState = NULL (Lua chua khoi tao?)");
        return NULL;
    }
    void *stateClass = fn_il2cpp_object_get_class
        ? fn_il2cpp_object_get_class(stateObj) : NULL;
    if (!stateClass)
        stateClass = fn_il2cpp_class_from_name(image, "SLua", "LuaState");
    if (!stateClass) {
        ant_lua_fail("không lấy được class LuaState"); ant_log_line("[LUA] khong lay duoc class cua LuaState object %p", stateObj);
        return NULL;
    }
    void *lField = fn_il2cpp_class_get_field_from_name(stateClass, "l_");
    if (!lField) {
        ant_lua_fail("LuaState không có field l_"); ant_log_line("[LUA] LuaState khong co field l_");
        return NULL;
    }
    size_t offset = fn_il2cpp_field_get_offset(lField);
    void *L = *(void **)((char *)stateObj + offset);
    if (L) {
        g_luaMainStateField = field;
        g_luaStateObj = stateObj;
        g_luaLFieldOffset = offset;
        g_luaState = L;
        g_luaCacheStale = NO;
    }
    if (verbose || !L)
        ant_log_line("[LUA] il2cpp: %zu assembly, mainState obj=%p, l_ offset=%zu, L=%p",
                     nAsm, stateObj, offset, L);
    if (!L) { ant_lua_fail("LuaState.l_=NULL"); ant_log_line("[LUA] LuaState.l_ = NULL"); }
    return L;
}

static void *ant_lua_state_cached(void) {
    if (!g_luaCacheStale && g_luaMainStateField && g_luaState) {
        void *obj = NULL;
        fn_il2cpp_field_static_get_value(g_luaMainStateField, &obj);
        if (!obj) {
            ant_log_line("[LUA] mainState=NULL, xoa cache lua_State");
            g_luaMainStateField = NULL;
            g_luaStateObj = NULL;
            g_luaState = NULL;
            g_luaCacheStale = YES;
            return NULL;
        }
        void *L = *(void **)((char *)obj + g_luaLFieldOffset);
        if (!L) {
            ant_log_line("[LUA] LuaState.l_=NULL, xoa cache lua_State");
            g_luaState = NULL;
            g_luaCacheStale = YES;
            return NULL;
        }
        if (L != g_luaState || obj != g_luaStateObj) {
            ant_log_line("[LUA] lua_State doi: obj %p->%p L %p->%p "
                         "(restart/doi acc), cap nhat cache",
                         g_luaStateObj, obj, g_luaState, L);
            g_luaStateObj = obj;
            g_luaState = L;
        }
        return g_luaState;
    }
    return ant_lua_fetch_state(YES);
}

static BOOL g_luaProbeRunning = NO;
static char g_luaStatus[256] = "chưa thử";
static char g_luaFailStep[128] = "";
static void ant_lua_fail(const char *step) {
    snprintf(g_luaFailStep, sizeof(g_luaFailStep), "%s", step);
    snprintf(g_luaStatus, sizeof(g_luaStatus), "lỗi ở bước %s", step);
}
// Read-only probe snippet, shared verbatim by Thử Lua (main queue) and
// the runner self-test at the start of every auto run (worker -> runner),
// so a crash on the first runner snippet is isolated from task snippets.
static NSString *const kSnipProbe =
    @"local kc='-' local ok,v=pcall(function() return PlayerData:GetCrystal() end) "
    @"if ok and v then kc=tostring(v) end "
    @"return tostring(_VERSION)"
    @"..\" Wins=\"..type(WinsManager)"
    @"..\"/\"..(type(WinsManager)==\"table\" and type(WinsManager.instance) or \"-\")"
    @"..\" GameLuaMain=\"..type(GameLuaMain)"
    @"..\" PlayerData=\"..type(PlayerData)..\" KC=\"..kc";
static void ant_run_lua_probe(void) {
    if (g_luaProbeRunning) return;
    if (!ant_lua_resolve()) {
        ant_lua_fail("thiếu symbol lua_*/il2cpp_*");
        ant_log_line("[LUA] Thu Lua: thieu symbol lua_*/il2cpp_* (xem Tim Lua)");
        return;
    }
    g_luaProbeRunning = YES;
    ant_log_line("[LUA] Thu Lua tren main thread=%d", pthread_main_np());
    AntLuaResult r;
    ant_lua_exec_here("probe", kSnipProbe, &r);
    if (r.rc == ANT_LUA_OK) {
        ant_log_line("[LUA] Thu Lua OK: %s", r.result);
        snprintf(g_luaStatus, sizeof(g_luaStatus), "OK %s", r.result);
        const char *kc = strstr(r.result, "KC=");
        if (kc) {
            long long bal = strtoll(kc + 3, NULL, 10);
            if (bal > 0) g_crystalBalance = bal;
        }
    } else {
        ant_log_line("[LUA] Thu Lua loi rc=%d luaRc=%d: %s",
                     r.rc, r.luaRc, r.result);
        if (r.rc != ANT_LUA_ERR_NO_STATE)
            snprintf(g_luaStatus, sizeof(g_luaStatus), "lỗi rc=%d %s",
                     r.luaRc, r.result);
    }
    g_luaProbeRunning = NO;
}


// ---- Lua snippet runner (dot 1 Lua an UI) ----
// Worker thread (auto) ra quyet dinh tuan tu; moi buoc la 1 snippet ngan
// chay tren main thread qua hang doi job + semaphore, worker cho cat lat
// 50ms kiem Dừng/deadline. Generation chong job tre sau Dừng/timeout/
// background: job gen lech bi bo qua, khong bao gio an nut cu. Snippet
// chi tu hang so trong code da review, khong tu params/UI.
@interface AntLuaJob : NSObject
@property long gen;
@property (copy) NSString *tag;
@property (copy) NSString *snippet;
@property AntLuaResult result;
@property dispatch_semaphore_t done;
@property volatile int state; // 0 cho, 1 dang chay, 2 xong, 3 huy
@end
@implementation AntLuaJob
@end

static volatile long g_luaGen = 0;
static os_unfair_lock g_luaGenLock = OS_UNFAIR_LOCK_INIT;
static BOOL g_luaBusy = NO;              // chi main thread doc/ghi
static double g_luaLastStart = 0;        // nhip toi thieu 120ms, main only
static int g_luaRuntimeStreak = 0;       // main only
static volatile BOOL g_luaStopExempt = NO; // claim cuoi luot ke ca khi Dung
static volatile BOOL g_luaPressedInItem = NO;
static volatile double g_luaItemDeadline = 0; // 0 = khong deadline muc

static double ant_now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}
static long ant_lua_gen_current(void) {
    os_unfair_lock_lock(&g_luaGenLock);
    long g = g_luaGen;
    os_unfair_lock_unlock(&g_luaGenLock);
    return g;
}
static void ant_lua_cancel_pending(void) {
    os_unfair_lock_lock(&g_luaGenLock);
    g_luaGen++;
    os_unfair_lock_unlock(&g_luaGenLock);
    ant_log_line("[LUA-UI] huy job Lua dang cho (gen=%ld)", ant_lua_gen_current());
}

static int ant_lua_err_handler(void *L) {
    // Keep the error object as-is (usually a string); no logging or
    // allocation here, this runs inside lua_pcall error unwinding.
    (void)L;
    return 1;
}

// Main thread only: noi duy nhat cham Lua (pump + probe dung chung).
static void ant_lua_exec_here(const char *tag, NSString *snippet,
                              AntLuaResult *out) {
    memset(out, 0, sizeof(*out));
    out->rc = ANT_LUA_ERR_RUNTIME;
    {
        char detail[128];
        snprintf(detail, sizeof(detail), "len=%lu main=%d",
                 (unsigned long)[snippet length], pthread_main_np());
        ant_lua_step_write(tag, "begin", detail);
    }
    if (!pthread_main_np()) {
        ant_lua_step_write(tag, "done", "rc=no-state not-main-thread");
        ant_log_line("[LUA-UI] %s: LOI goi exec_here ngoai main thread", tag);
        out->rc = ANT_LUA_ERR_NO_STATE;
        snprintf(out->result, sizeof(out->result), "<not-main-thread>");
        return;
    }
    if (g_luaBusy) {
        ant_lua_step_write(tag, "done", "rc=busy");
        out->rc = ANT_LUA_BUSY;
        snprintf(out->result, sizeof(out->result), "<busy>");
        ant_log_line("[LUA-UI] %s: BUSY (snippet khac dang chay)", tag);
        return;
    }
    if (!snippet || [snippet length] == 0 || [snippet length] > 8192) {
        ant_lua_step_write(tag, "done", "rc=load snippet-length");
        out->rc = ANT_LUA_ERR_LOAD;
        snprintf(out->result, sizeof(out->result), "<snippet-length>");
        ant_log_line("[LUA-UI] %s: snippet rong/qua dai, khong chay", tag);
        return;
    }
    if (!ant_lua_resolve()) {
        ant_lua_step_write(tag, "done", "rc=no-state missing-symbol");
        out->rc = ANT_LUA_ERR_NO_STATE;
        snprintf(out->result, sizeof(out->result), "<missing-symbol>");
        ant_log_line("[LUA-UI] %s: thieu symbol lua_*/il2cpp_*", tag);
        return;
    }
    // Fresh lua_State through the full IL2CPP walk on every snippet,
    // exactly like the first Thử Lua probe; never trust a cached L
    // (a stale L after relogin/restart is a dangling pointer = crash).
    ant_lua_step_write(tag, "fetch-state", "il2cpp mainState->l_");
    void *L = ant_lua_fetch_state(NO);
    if (!L) {
        ant_lua_step_write(tag, "done", "rc=no-state fetch-state fail");
        out->rc = ANT_LUA_ERR_NO_STATE;
        snprintf(out->result, sizeof(out->result), "<no-state>");
        ant_log_line("[LUA-UI] %s: khong lay duoc lua_State", tag);
        return;
    }
    g_luaBusy = YES;
    double t0 = ant_now_sec();
    ant_lua_step_write(tag, "gettop", "stack guard");
    int top = fn_lua_gettop(L);
    if (top < 0 || top > 10000) {
        ant_lua_step_write(tag, "done", "rc=no-state bad-stack");
        ant_log_line("[LUA-UI] %s: stack la top=%d, khong tin L", tag, top);
        g_luaCacheStale = YES;
        out->rc = ANT_LUA_ERR_NO_STATE;
        snprintf(out->result, sizeof(out->result), "<bad-stack>");
        g_luaBusy = NO;
        return;
    }
    // pcall with a C error handler (keeps the Lua error message, never
    // throws through native frames). Handler sits below the chunk.
    int errFunc = 0;
    if (fn_lua_pushcfunction) {
        fn_lua_pushcfunction(L, ant_lua_err_handler);
        errFunc = top + 1;
    }
    ant_lua_step_write(tag, "loadstring", "compile snippet");
    int rc = fn_luaL_loadstring(L, [snippet UTF8String]);
    BOOL loadErr = (rc != 0);
    if (rc == 0) {
        ant_lua_step_write(tag, "pcall", "run snippet");
        rc = fn_lua_pcall(L, 0, 1, errFunc);
    }
    out->luaRc = rc;
    int type = fn_lua_type(L, -1);
    if (rc == 0 && type == 4) { // LUA_TSTRING
        size_t len = 0;
        const char *text = fn_lua_tolstring(L, -1, &len);
        if (text) {
            size_t copy = len < sizeof(out->result) - 1
                ? len : sizeof(out->result) - 1;
            memcpy(out->result, text, copy);
            out->result[copy] = 0;
        }
        out->rc = ANT_LUA_OK;
    } else if (rc == 0) {
        out->rc = ANT_LUA_ERR_RUNTIME;
        snprintf(out->result, sizeof(out->result), "<type %d>", type);
    } else {
        out->rc = loadErr ? ANT_LUA_ERR_LOAD : ANT_LUA_ERR_RUNTIME;
        if (type == 4) {
            size_t len = 0;
            const char *text = fn_lua_tolstring(L, -1, &len);
            if (text) {
                size_t copy = len < sizeof(out->result) - 1
                    ? len : sizeof(out->result) - 1;
                memcpy(out->result, text, copy);
                out->result[copy] = 0;
            }
        } else {
            snprintf(out->result, sizeof(out->result), "<type %d>", type);
        }
    }
    fn_lua_settop(L, top);
    int topAfter = fn_lua_gettop(L);
    if (topAfter != top) {
        ant_log_line("[LUA-UI] %s: stack lech %d -> %d, ep settop",
                     tag, top, topAfter);
        fn_lua_settop(L, top);
    }
    out->execMs = (int)((ant_now_sec() - t0) * 1000);
    g_luaBusy = NO;
    if (out->rc == ANT_LUA_ERR_RUNTIME) {
        if (++g_luaRuntimeStreak >= 3) {
            g_luaCacheStale = YES;
            g_luaRuntimeStreak = 0;
            ant_log_line("[LUA-UI] 3 loi runtime lien tiep, danh dau "
                         "lua_State stale de fetch lai");
        }
    } else if (out->rc == ANT_LUA_OK) {
        g_luaRuntimeStreak = 0;
    }
    {
        char clean[900];
        snprintf(clean, sizeof(clean), "%s", out->result);
        for (char *q = clean; *q; q++)
            if (*q == '\n' || *q == '\r' || *q == '\t') *q = ' ';
        char detail[1100];
        snprintf(detail, sizeof(detail),
                 "rc=%d luaRc=%d exec=%dms result=%s",
                 out->rc, out->luaRc, out->execMs, clean);
        ant_lua_step_write(tag, "done", detail);
    }
    char shown[950];
    snprintf(shown, sizeof(shown), "%.900s", out->result);
    ant_log_line("[LUA-UI] %s rc=%d luaRc=%d exec=%dms -> %s",
                 tag, out->rc, out->luaRc, out->execMs, shown);
    if (out->execMs > 200)
        ant_log_line("[LUA-UI] CANH BAO snippet %s cham %dms (>200ms)",
                     tag, out->execMs);
}

static void ant_lua_pump_job(AntLuaJob *job, double queuedAt) {
    // main queue
    if (job.gen != ant_lua_gen_current()) {
        AntLuaResult r;
        memset(&r, 0, sizeof(r));
        r.rc = ANT_LUA_CANCELLED;
        snprintf(r.result, sizeof(r.result), "<cancelled-gen>");
        job.result = r;
        job.state = 3;
        dispatch_semaphore_signal(job.done);
        ant_log_line("[LUA-UI] %s: bo job tre (gen lech), khong an",
                     [job.tag UTF8String]);
        return;
    }
    double now = ant_now_sec();
    double waitSec = (g_luaLastStart + 0.120) - now;
    if (waitSec > 0.005) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(waitSec * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ant_lua_pump_job(job, queuedAt);
        });
        return;
    }
    job.state = 1;
    g_luaLastStart = ant_now_sec();
    AntLuaResult r;
    ant_lua_exec_here([job.tag UTF8String], job.snippet, &r);
    r.queueMs = (int)((g_luaLastStart - queuedAt) * 1000);
    job.result = r;
    job.state = 2;
    dispatch_semaphore_signal(job.done);
}

// Worker thread: gui snippet, cho ket qua cat lat kiem Dung + deadline muc.
// CAM goi tu main thread (deadlock tu cho chinh minh).
static BOOL ant_lua_exec(const char *tag, NSString *snippet,
                         int queueTimeoutMs, AntLuaResult *out) {
    memset(out, 0, sizeof(*out));
    if (pthread_main_np()) {
        ant_log_line("[LUA-UI] %s: LOI goi ant_lua_exec sync tu main thread",
                     tag);
        out->rc = ANT_LUA_ERR_NO_STATE;
        snprintf(out->result, sizeof(out->result), "<sync-on-main>");
        return NO;
    }
    if (queueTimeoutMs <= 0) queueTimeoutMs = 8000;
    AntLuaJob *job = [[AntLuaJob alloc] init];
    job.gen = ant_lua_gen_current();
    job.tag = NSSTR(tag);
    job.snippet = snippet;
    job.done = dispatch_semaphore_create(0);
    job.state = 0;
    double queuedAt = ant_now_sec();
    double deadline = queuedAt + queueTimeoutMs / 1000.0;
    // Next runloop turn (+30ms): never run a snippet in the same turn
    // the worker queued it; the game gets a frame boundary first.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * 1000 * 1000),
                   dispatch_get_main_queue(), ^{
        ant_lua_pump_job(job, queuedAt);
    });
    for (;;) {
        long w = dispatch_semaphore_wait(
            job.done, dispatch_time(DISPATCH_TIME_NOW, 50 * 1000 * 1000));
        if (w == 0) {
            *out = job.result;
            return out->rc == ANT_LUA_OK;
        }
        if (g_autoStop && !g_luaStopExempt) {
            ant_lua_cancel_pending(); // job tre tu bo qua o pump
            out->rc = ANT_LUA_CANCELLED;
            snprintf(out->result, sizeof(out->result), "<stopped>");
            ant_log_line("[LUA-UI] %s: Dung, huy cho snippet", tag);
            return NO;
        }
        if (g_luaItemDeadline > 0 && ant_now_sec() > g_luaItemDeadline &&
            !g_luaStopExempt) {
            ant_lua_cancel_pending();
            out->rc = ANT_LUA_CANCELLED;
            snprintf(out->result, sizeof(out->result), "<item-deadline>");
            ant_log_line("[LUA-UI] %s: het deadline muc, huy cho snippet",
                         tag);
            return NO;
        }
        if (job.state == 0 && ant_now_sec() > deadline) {
            ant_lua_cancel_pending();
            out->rc = ANT_LUA_ERR_TIMEOUT_QUEUE;
            snprintf(out->result, sizeof(out->result), "<queue-timeout>");
            ant_log_line("[LUA-UI] %s: cho main qua %dms, huy job "
                         "(khong chay tre)", tag, queueTimeoutMs);
            return NO;
        }
        // state==1: snippet dang chay tren main, khong timeout thuc thi
        // duoc tu ngoai; cho tiep (snippet ngan theo ngan sach).
    }
}

// UI/main: khong cho, completion tren main queue.
__attribute__((unused)) static void ant_lua_exec_async(const char *tag, NSString *snippet,
                               void (^done)(AntLuaResult *res)) {
    NSString *tagStr = NSSTR(tag);
    dispatch_async(dispatch_get_main_queue(), ^{
        AntLuaResult r;
        ant_lua_exec_here([tagStr UTF8String], snippet, &r);
        if (done) done(&r);
    });
}

static BOOL ant_lua_wait_ms(int ms) {
    double end = ant_now_sec() + ms / 1000.0;
    for (;;) {
        if (g_autoStop && !g_luaStopExempt) return NO;
        if (g_luaItemDeadline > 0 && ant_now_sec() > g_luaItemDeadline &&
            !g_luaStopExempt)
            return NO;
        double left = end - ant_now_sec();
        if (left <= 0) return YES;
        usleep((useconds_t)((left < 0.05 ? left : 0.05) * 1000000));
    }
}

static volatile BOOL g_luaRunnerReady = YES;
// First Lua send of every run: the exact Thử Lua read-only snippet
// through the exact runner path (worker -> main queue -> fresh state).
// If this crashes, step file says runner-probe:<phase>; if it passes,
// a later crash is in a task snippet, not the runner. Worker only.
static BOOL ant_lua_runner_selftest(void) {
    AntLuaResult r;
    ant_log_line("[LUA-UI] runner-probe: snippet chi doc y het Thu Lua "
                 "qua duong runner");
    BOOL ok = ant_lua_exec("runner-probe", kSnipProbe, 0, &r);
    if (ok) {
        ant_log_line("[LUA-UI] runner-probe OK: %s", r.result);
        const char *kc = strstr(r.result, "KC=");
        if (kc) {
            long long bal = strtoll(kc + 3, NULL, 10);
            if (bal > 0) g_crystalBalance = bal;
        }
        snprintf(g_luaStatus, sizeof(g_luaStatus), "OK %.200s", r.result);
    } else {
        ant_log_line("[LUA-UI] runner-probe LOI rc=%d luaRc=%d: %s — "
                     "tat Lua UI luot nay, chay socket", r.rc, r.luaRc,
                     r.result);
    }
    g_luaRunnerReady = ok;
    return ok;
}

static BOOL ant_lua_result_is(const AntLuaResult *r, const char *prefix) {
    return r && strncmp(r->result, prefix, strlen(prefix)) == 0;
}
static NSString *ant_lua_result_field(const AntLuaResult *r, NSString *key) {
    if (!r) return nil;
    NSString *text = NSSTR(r->result);
    if (!text) return nil;
    NSString *needle = [NSString stringWithFormat:@"%@=", key];
    NSRange at = [text rangeOfString:needle];
    if (at.location == NSNotFound) return nil;
    NSString *rest = [text substringFromIndex:at.location + at.length];
    NSCharacterSet *stop = [NSCharacterSet
        characterSetWithCharactersInString:@" |;\n"];
    NSRange end = [rest rangeOfCharacterFromSet:stop];
    if (end.location != NSNotFound) rest = [rest substringToIndex:end.location];
    return rest;
}
static int ant_lua_result_int(const AntLuaResult *r, NSString *key, int def) {
    NSString *v = ant_lua_result_field(r, key);
    return v ? [v intValue] : def;
}

// Poll snippet toi khi result "OK|..." / "ERR|..." / timeout / Dung.
__attribute__((unused)) static BOOL ant_lua_poll(const char *tag, NSString *snippet,
                         int timeoutMs, int intervalMs, AntLuaResult *out) {
    double end = ant_now_sec() + timeoutMs / 1000.0;
    for (;;) {
        if (!ant_lua_exec(tag, snippet, 0, out)) return NO;
        if (ant_lua_result_is(out, "OK|")) return YES;
        if (ant_lua_result_is(out, "ERR|")) return NO;
        if (ant_now_sec() >= end) return NO;
        if (!ant_lua_wait_ms(intervalMs > 0 ? intervalMs : 300)) return NO;
    }
}

// Kim cuong qua Lua (PlayerData:GetCrystal, da verified o probe); -1 neu
// khong doc duoc. Worker thread only (di qua ant_lua_exec).
static long long ant_lua_crystal(void) {
    AntLuaResult r;
    static NSString *const snippet =
        @"local ok,v=pcall(function() return PlayerData:GetCrystal() end) "
        @"if ok and v then return 'KC='..tostring(v) end return 'KC=-'";
    if (!ant_lua_exec("crystal", snippet, 0, &r)) return -1;
    NSString *v = ant_lua_result_field(&r, @"KC");
    if (!v || [v isEqualToString:@"-"]) return -1;
    long long bal = [v longLongValue];
    if (bal >= 0) g_crystalBalance = bal;
    return bal;
}

__attribute__((unused)) static NSString *ant_lua_escape(NSString *s) {
    if (!s) return @"";
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\\"
                                                 withString:@"\\\\"];
    out = [out stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    out = [out stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    out = [out stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
    return out;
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
    if (ant_blocked_send(dest, cmd)) {
        ant_log_line("[AUTO] CHAN CUNG lenh kim cuong (%d,%d), khong gui", dest, cmd);
        return NO;
    }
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
static id ant_query_timeout(int dest, int cmd, const char *payload, int secs) {
    os_unfair_lock_lock(&g_lock);
    long startSeq = g_respSeq;
    os_unfair_lock_unlock(&g_lock);
    if (!ant_inject(dest, cmd, payload)) {
        ant_log_line("[AUTO] khong gui duoc (%d,%d): chua thay socket game", dest, cmd);
        return nil;
    }
    for (int i = 0; i < secs * 10; i++) {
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


// Doc live bang Lua khi socket chua bat duoc fd (hook gan sau dang
// nhap, chua co traffic 8085): gui (102,1) qua duong game
// (ActiverewardSend.RequireQuery, nhu PC read_daily_state) roi doc
// model ActiveRewardData + PlayerData. Worker thread only.
static BOOL ant_lua_daily_state(int *score, int *castle,
                                int status[64], int progress[64]) {
    AntLuaResult r;
    static NSString *const kSend =
        @"if ActiverewardSend and ActiverewardSend.RequireQuery then "
        @"local ok,err=pcall(function() ActiverewardSend.RequireQuery() end) "
        @"return 'SEND ok='..tostring(ok)..' err='..tostring(err) end "
        @"return 'SEND no-fn'";
    if (ant_lua_exec("live-send", kSend, 0, &r))
        ant_log_line("[AUTO] doc live Lua gui (102,1): %s", r.result);
    else
        ant_log_line("[AUTO] doc live Lua gui (102,1) loi: %s", r.result);
    usleep(1200000);
    static NSString *const kRead =
        @"local d=ActiveRewardData and ActiveRewardData.ActiveRewardDto "
        @"local acc='-' local ok,v=pcall(function() return PlayerData:GetPlayerId() end) "
        @"if ok and v then acc=tostring(v) end "
        @"if acc=='-' and PlayerData and PlayerData.playerId then acc=tostring(PlayerData.playerId) end "
        @"local kc='-' local ok2,v2=pcall(function() return PlayerData:GetCrystal() end) "
        @"if ok2 and v2 then kc=tostring(v2) end "
        @"local castle=d and tonumber(d.castleLevel) or -1 "
        @"if castle<0 then local ok3,v3=pcall(function() return BuildingData:GetBuildLevelForId(1001) end) "
        @"if ok3 and v3 then castle=tonumber(v3) or -1 end end "
        @"local out={'LIVE acc='..acc..' castle='..castle..' score='..tostring(d and d.score or -1)..' kc='..kc..' tasks='} "
        @"local tl=ActiveRewardData and ActiveRewardData.TaskList local n=0 "
        @"if tl then n=tonumber(tl.length) or #tl end "
        @"for i=0,n-1 do local t=(tl.GetItem and tl:GetItem(i)) or tl[i+1] "
        @"if t and t.taskId then local prog=0 "
        @"if t.taskContent then prog=tonumber(string.match(tostring(t.taskContent),'\"value\"%s*:%s*(%d+)')) or 0 end "
        @"out[#out+1]=tostring(t.taskId)..':'..tostring(t.taskStatus)..':'..prog..',' end end "
        @"return table.concat(out)";
    if (!ant_lua_exec("live-read", kRead, 0, &r)) {
        ant_log_line("[AUTO] doc live Lua that bai rc=%d: %s", r.rc, r.result);
        return NO;
    }
    char acc[64] = {0};
    int sc = -1, ca = -1;
    long long kc = -1;
    const char *a = strstr(r.result, "acc=");
    if (a) sscanf(a + 4, "%63s", acc);
    const char *c = strstr(r.result, "castle=");
    if (c) ca = atoi(c + 7);
    const char *q = strstr(r.result, "score=");
    if (q) sc = atoi(q + 6);
    const char *k = strstr(r.result, "kc=");
    if (k) kc = strtoll(k + 3, NULL, 10);
    if (strlen(acc) <= 6 || ca < 0 || sc < 0) {
        ant_log_line("[AUTO] doc live Lua thieu du lieu: %s", r.result);
        return NO;
    }
    snprintf(g_playerId, sizeof(g_playerId), "%s", acc);
    if (kc >= 0) g_crystalBalance = kc;
    *score = sc; *castle = ca;
    for (int i = 0; i < 64; i++) { status[i] = -1; progress[i] = 0; }
    const char *t = strstr(r.result, "tasks=");
    if (t) {
        t += 6;
        while (*t) {
            int tid, st, pr, used = 0;
            if (sscanf(t, "%d:%d:%d,%n", &tid, &st, &pr, &used) == 3 &&
                used > 0) {
                if (tid >= 0 && tid < 64) {
                    status[tid] = st; progress[tid] = pr;
                }
                t += used;
            } else break;
        }
    }
    g_dailyScore = sc; g_castleLevel = ca;
    g_liveValid = YES;
    g_liveReadAt = (long long)time(NULL);
    snprintf(g_liveSource, sizeof(g_liveSource), "Lua");
    snprintf(g_liveError, sizeof(g_liveError), "%s", "");
    ant_log_line("[AUTO] doc live bang Lua OK: acc=%s thanh lv%d diem %d kc=%lld",
                 g_playerId, ca, sc, kc);
    return YES;
}

// Parse (102,1) into score/castle + per-task status/progress arrays (id<64).
static BOOL ant_daily_state_timeout(int *score, int *castle,
                                    int status[64], int progress[64],
                                    int secs) {
    id resp = (g_gameFd >= 0) ? ant_query_timeout(102, 1, "{}", secs) : nil;
    if (!resp) {
        ant_log_line("[AUTO] (102,1) socket %s, thu doc bang Lua",
                     g_gameFd >= 0 ? "khong phan hoi" : "chua thay fd");
        if (ant_lua_daily_state(score, castle, status, progress))
            return YES;
        snprintf(g_liveError, sizeof(g_liveError),
                 "socket %s (TX=%ld RX=%ld), Lua cũng không đọc được acc/thành/điểm",
                 g_gameFd >= 0 ? "không phản hồi (102,1)" : "chưa thấy fd 8085",
                 g_txCount, g_rxCount);
        return NO;
    }
    id content = dict_get(resp, "content");
    if (![content isKindOfClass:[NSDictionary class]]) content = resp;
    *score = dict_int(content, "score", -1);
    *castle = dict_int(content, "castleLevel", -1);
    id pidVal = walk_find(resp, "playerId");
    if (pidVal) {
        const char *s = [[pidVal description] UTF8String];
        if (s && strlen(s) > 6) snprintf(g_playerId, sizeof(g_playerId), "%s", s);
    }
    if (*score < 0 || *castle < 0 || !g_playerId[0]) {
        snprintf(g_liveError, sizeof(g_liveError),
                 "(102,1) thiếu dữ liệu: acc=%s thành=%d điểm=%d",
                 g_playerId[0] ? g_playerId : "?", *castle, *score);
        return NO;
    }
    g_dailyScore = *score;
    g_castleLevel = *castle;
    g_liveValid = YES;
    g_liveReadAt = (long long)time(NULL);
    snprintf(g_liveSource, sizeof(g_liveSource), "socket");
    snprintf(g_liveError, sizeof(g_liveError), "%s", "");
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
static BOOL ant_daily_state(int *score, int *castle, int status[64],
                            int progress[64]) {
    return ant_daily_state_timeout(score, castle, status, progress, 15);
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


// ---- port engine: helpers, params, catalogs (VMOS panel parity effort) ----
// Socket final step like Headless for most items; dot 1 Lua UI items
// press real game UI via the snippet runner (see kLuaCaps).

static NSMutableArray *g_uiLogLines = nil;   // last log lines for panel
static NSMutableDictionary *g_gateCache = nil; // dest -> NSNumber 1 open / 0 closed / -1 unknown
static NSMutableSet *g_unopenedDests = nil;    // dests server said -10001

static void ant_ui_log_push(const char *msg) {
    NSString *line = NSSTR(msg);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_uiLogLines) g_uiLogLines = [[NSMutableArray alloc] init];
        [g_uiLogLines addObject:line];
        while ([g_uiLogLines count] > 200) [g_uiLogLines removeObjectAtIndex:0];
    });
}

// Hard crystal block in the send path (BLOCKED_SENDS from Headless).
// Sole exception: (1006,4) NV29 gain boost under its own conditions.
static BOOL ant_blocked_send(int dest, int cmd) {
    static const int blocked[][2] = {
        {99,3},{1043,4},{1043,8},{1043,12},{135,7},{1536,2},{1029,25},
        {1029,6},{1504,8},{1032,3},{1522,4},{1300,17},{503,2},
        {129,2},{129,3},{129,14},{129,15},{1246,2},{1246,3},{1246,14},
        {1246,15},{1001,6}
    };
    for (unsigned i = 0; i < sizeof(blocked)/sizeof(blocked[0]); i++)
        if (blocked[i][0] == dest && blocked[i][1] == cmd) return YES;
    return NO;
}

static id ant_query_timeout(int dest, int cmd, const char *payload, int secs);
static id ant_query(int dest, int cmd, const char *payload) {
    return ant_query_timeout(dest, cmd, payload, 15);
}
static int ant_step(int taskId, int dest, int cmd, const char *payload) {
    id resp = ant_query(dest, cmd, payload);
    int res = result_of(resp);
    if (res == -10001) {
        if (!g_unopenedDests) g_unopenedDests = [[NSMutableSet alloc] init];
        [g_unopenedDests addObject:[NSNumber numberWithInt:dest]];
    }
    ant_log_line("[AUTO] NV%d gui (%d,%d) %s -> result=%d",
                 taskId, dest, cmd, payload, res);
    return res;
}
// step returning the response too
static id ant_step_resp(int taskId, int dest, int cmd, const char *payload, int *resOut) {
    id resp = ant_query(dest, cmd, payload);
    int res = result_of(resp);
    if (res == -10001) {
        if (!g_unopenedDests) g_unopenedDests = [[NSMutableSet alloc] init];
        [g_unopenedDests addObject:[NSNumber numberWithInt:dest]];
    }
    ant_log_line("[AUTO] NV%d gui (%d,%d) %s -> result=%d",
                 taskId, dest, cmd, payload, res);
    if (resOut) *resOut = res;
    return resp;
}

// collect every nested dict (walk_dicts equivalent)
static void walk_all(id obj, NSMutableArray *out) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        [out addObject:obj];
        for (id child in [obj allValues]) walk_all(child, out);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < [obj count]; i++)
            walk_all([obj objectAtIndex:i], out);
    } else if ([obj isKindOfClass:[NSString class]]) {
        const char *s = [obj UTF8String];
        if (s && (s[0] == '{' || s[0] == '[')) {
            id parsed = ant_json_parse(s, (int)strlen(s));
            if (parsed) walk_all(parsed, out);
        }
    }
}
static NSMutableArray *all_dicts(id resp) {
    NSMutableArray *out = [NSMutableArray array];
    if (resp) walk_all(resp, out);
    return out;
}
static long long dict_ll(id d, const char *key, long long def) {
    id v = dict_get(d, key);
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]])
        return [v longLongValue];
    return def;
}
static BOOL dict_has(id d, const char *key) { return dict_get(d, key) != nil; }

// bag: itemId -> count, pages of 200 (stops on short page)
static NSMutableDictionary *ant_bag_counts(void) {
    NSMutableDictionary *bag = [NSMutableDictionary dictionary];
    for (int page = 1; page <= 5 && !g_autoStop; page++) {
        char payload[64];
        snprintf(payload, sizeof(payload), "{\"page\":%d,\"size\":200}", page);
        id resp = ant_query(5, 1, payload);
        if (!resp) break;
        int rows = 0;
        for (id d in all_dicts(resp)) {
            long long iid = dict_ll(d, "itemId", 0);
            if (iid > 0 && (dict_has(d, "amount") || dict_has(d, "count"))) {
                long long amt = dict_has(d, "amount") ? dict_ll(d, "amount", 0)
                                                      : dict_ll(d, "count", 0);
                NSNumber *k = [NSNumber numberWithLongLong:iid];
                long long cur = [[bag objectForKey:k] longLongValue];
                if (amt > cur) [bag setObject:[NSNumber numberWithLongLong:amt] forKey:k];
                rows++;
            }
        }
        if (rows < 200) break;
    }
    return bag;
}
static long long bag_get(NSDictionary *bag, long long itemId) {
    return [[bag objectForKey:[NSNumber numberWithLongLong:itemId]] longLongValue];
}

// top heroes by ability, unique heroBaseId; exclude set of NSNumber or nil
static NSMutableArray *ant_top_heroes(int n, NSSet *exclude) {
    id resp = ant_query(1001, 1, "{}");
    NSMutableArray *heroes = [NSMutableArray array];
    for (id d in all_dicts(resp)) {
        int base = dict_int(d, "heroBaseId", 0);
        if (base > 0 && dict_has(d, "ability"))
            [heroes addObject:[NSArray arrayWithObjects:
                [NSNumber numberWithInt:base],
                [NSNumber numberWithLongLong:dict_ll(d, "ability", 0)], nil]];
    }
    [heroes sortUsingComparator:^NSComparisonResult(id a, id b) {
        long long x = [[a objectAtIndex:1] longLongValue];
        long long y = [[b objectAtIndex:1] longLongValue];
        return x > y ? NSOrderedAscending : (x < y ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id pair in heroes) {
        NSNumber *base = [pair objectAtIndex:0];
        if ([seen containsObject:base]) continue;
        if (exclude && [exclude containsObject:base]) continue;
        [seen addObject:base];
        [out addObject:base];
        if ((int)[out count] >= n) break;
    }
    return out;
}
static NSString *heroes_underscore(NSArray *heroes, BOOL trailing) {
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < [heroes count]; i++) {
        if (i) [s appendString:@"_"];
        [s appendFormat:@"%d", [[heroes objectAtIndex:i] intValue]];
    }
    if (trailing && [heroes count]) [s appendString:@"_"];
    return s;
}
static NSString *heroes_json_array(NSArray *heroes) {
    NSMutableString *s = [NSMutableString stringWithString:@"["];
    for (NSUInteger i = 0; i < [heroes count]; i++) {
        if (i) [s appendString:@","];
        [s appendFormat:@"%d", [[heroes objectAtIndex:i] intValue]];
    }
    [s appendString:@"]"];
    return s;
}

// free troops fighterId -> count from (9,8)
static NSMutableDictionary *ant_free_troops(void) {
    id resp = ant_query(9, 8, "{}");
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (id d in all_dicts(resp)) {
        int fid = dict_int(d, "fighterId", 0);
        if (fid > 0 && dict_has(d, "freeCount")) {
            NSNumber *k = [NSNumber numberWithInt:fid];
            long long v = dict_ll(d, "freeCount", 0);
            if (v > [[out objectForKey:k] longLongValue])
                [out setObject:[NSNumber numberWithLongLong:v] forKey:k];
        }
    }
    return out;
}
// armies currently outside: list of dicts with playerArmyId
static NSMutableArray *ant_armies_outside(void) {
    id resp = ant_query(19, 7, "{}");
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id d in all_dicts(resp)) {
        long long pid = dict_ll(d, "playerArmyId", 0);
        if (pid > 0 && ![seen containsObject:[NSNumber numberWithLongLong:pid]]) {
            [seen addObject:[NSNumber numberWithLongLong:pid]];
            [out addObject:d];
        }
    }
    return out;
}
// subtract troops that are outside from a free-troops dict (in place)
static void subtract_outside_troops(NSMutableDictionary *freeTroops, NSArray *outside) {
    for (id army in outside) {
        for (id d in all_dicts(army)) {
            int fid = dict_int(d, "id", 0);
            if (fid >= 1000 && fid <= 4999 && dict_has(d, "alived")) {
                NSNumber *k = [NSNumber numberWithInt:fid];
                long long cur = [[freeTroops objectForKey:k] longLongValue];
                long long left = cur - dict_ll(d, "alived", 0);
                [freeTroops setObject:[NSNumber numberWithLongLong:left > 0 ? left : 0]
                               forKey:k];
            }
        }
    }
}

// ---- params + selection storage (NSUserDefaults, per playerId if known) ----
static NSString *ant_scope(void) {
    if (g_playerId[0]) return NSSTR(g_playerId);
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    return bid ? bid : NSSTR("unknown");
}
static NSMutableDictionary *ant_params(void) {
    NSString *key = [NSString stringWithFormat:@"ant_params_%@", ant_scope()];
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
}
static void ant_params_save(NSDictionary *params) {
    NSString *key = [NSString stringWithFormat:@"ant_params_%@", ant_scope()];
    [[NSUserDefaults standardUserDefaults] setObject:params forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static NSString *ant_param(NSString *itemId, NSString *key, NSString *def) {
    NSDictionary *all = ant_params();
    NSDictionary *item = [all objectForKey:itemId];
    id v = [item objectForKey:key];
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return def;
}
static int ant_param_int(NSString *itemId, NSString *key, int def) {
    NSString *v = ant_param(itemId, key, nil);
    return v ? [v intValue] : def;
}
static BOOL ant_param_bool(NSString *itemId, NSString *key, BOOL def) {
    NSString *v = ant_param(itemId, key, nil);
    if (!v) return def;
    return [v intValue] != 0 || [v isEqualToString:@"true"];
}
static void ant_param_set(NSString *itemId, NSString *key, NSString *value) {
    NSMutableDictionary *all = ant_params();
    NSMutableDictionary *item = [[all objectForKey:itemId] mutableCopy];
    if (!item) item = [[NSMutableDictionary alloc] init];
    [item setObject:value forKey:key];
    [all setObject:item forKey:itemId];
    ant_params_save(all);
}

// shop picks param: "row:count,row:count" -> array of [row,count]
static NSMutableArray *parse_shop_picks(NSString *raw) {
    NSMutableArray *out = [NSMutableArray array];
    if (!raw) return out;
    for (NSString *part in [raw componentsSeparatedByString:@","]) {
        NSArray *kv = [[part stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]] componentsSeparatedByString:@":"];
        if ([kv count] >= 1 && [[kv objectAtIndex:0] intValue] > 0) {
            int cnt = [kv count] > 1 ? [[kv objectAtIndex:1] intValue] : 1;
            if (cnt < 1) cnt = 1;
            [out addObject:[NSArray arrayWithObjects:
                [NSNumber numberWithInt:[[kv objectAtIndex:0] intValue]],
                [NSNumber numberWithInt:cnt], nil]];
        }
    }
    return out;
}

// ---- feature gate via (2,2) QUERY_OPENS, cached per session ----
// Returns 1 open, 0 known closed, -1 unknown (do not block).
static int ant_feature_gate(int dest) {
    if (dest == 89 || dest == 1008) return 1; // switch does not reflect shops
    if (g_unopenedDests && [g_unopenedDests containsObject:[NSNumber numberWithInt:dest]])
        return 0;
    if (!g_gateCache) g_gateCache = [[NSMutableDictionary alloc] init];
    NSNumber *cached = [g_gateCache objectForKey:[NSNumber numberWithInt:dest]];
    if (cached) return [cached intValue];
    static const char *suffixes[] = {"1001","101","1","01","10001","1002","102"};
    NSMutableString *ids = [NSMutableString string];
    for (int i = 0; i < 7; i++) {
        if (i) [ids appendString:@","];
        [ids appendFormat:@"\"%d_%s\"", dest, suffixes[i]];
    }
    NSString *payload = [NSString stringWithFormat:@"{\"openIds\":[%@]}", ids];
    id resp = ant_query_timeout(2, 2, [payload UTF8String], 8);
    int state = -1;
    if (resp) {
        BOOL anyRow = NO, anyOpen = NO;
        for (id d in all_dicts(resp)) {
            id oid = dict_get(d, "openId");
            if (![oid isKindOfClass:[NSString class]]) continue;
            if (![oid hasPrefix:[NSString stringWithFormat:@"%d_", dest]]) continue;
            anyRow = YES;
            id opened = dict_get(d, "opened");
            if (!opened) opened = dict_get(d, "isOpen");
            if (!opened) opened = dict_get(d, "open");
            if (opened && [opened boolValue]) anyOpen = YES;
        }
        if (anyOpen) state = 1;
        else if (anyRow) state = 0;
    }
    [g_gateCache setObject:[NSNumber numberWithInt:state]
                    forKey:[NSNumber numberWithInt:dest]];
    return state;
}
// batch gate for many dests in <=100 openIds per query; fills cache
static void ant_feature_gate_batch(NSArray *dests) {
    if (!g_gateCache) g_gateCache = [[NSMutableDictionary alloc] init];
    static const char *suffixes[] = {"1001","101","1","01","10001","1002","102"};
    NSMutableArray *todo = [NSMutableArray array];
    for (NSNumber *d in dests) {
        int dest = [d intValue];
        if (dest == 89 || dest == 1008) {
            [g_gateCache setObject:[NSNumber numberWithInt:1] forKey:d];
        } else if (![g_gateCache objectForKey:d] && ![todo containsObject:d]) {
            [todo addObject:d];
        }
    }
    for (NSUInteger base = 0; base < [todo count]; base += 14) {
        NSMutableString *ids = [NSMutableString string];
        NSUInteger end = base + 14 < [todo count] ? base + 14 : [todo count];
        for (NSUInteger i = base; i < end; i++) {
            int dest = [[todo objectAtIndex:i] intValue];
            for (int s = 0; s < 7; s++) {
                if ([ids length]) [ids appendString:@","];
                [ids appendFormat:@"\"%d_%s\"", dest, suffixes[s]];
            }
        }
        NSString *payload = [NSString stringWithFormat:@"{\"openIds\":[%@]}", ids];
        id resp = ant_query_timeout(2, 2, [payload UTF8String], 8);
        NSMutableDictionary *seen = [NSMutableDictionary dictionary];
        if (resp) {
            for (id d in all_dicts(resp)) {
                id oid = dict_get(d, "openId");
                if (![oid isKindOfClass:[NSString class]]) continue;
                int dest = [oid intValue];
                id opened = dict_get(d, "opened");
                if (!opened) opened = dict_get(d, "isOpen");
                if (!opened) opened = dict_get(d, "open");
                NSNumber *k = [NSNumber numberWithInt:dest];
                int cur = [[seen objectForKey:k] intValue];
                if (opened && [opened boolValue]) cur = 1;
                else if (cur == 0) cur = 2; // row seen, closed so far
                [seen setObject:[NSNumber numberWithInt:cur] forKey:k];
            }
        }
        for (NSUInteger i = base; i < end; i++) {
            NSNumber *d = [todo objectAtIndex:i];
            int v = [[seen objectForKey:d] intValue];
            int state = v == 1 ? 1 : (v == 2 ? 0 : -1);
            [g_gateCache setObject:[NSNumber numberWithInt:state] forKey:d];
        }
        if (!resp) break; // no signal; rest stay unknown
    }
}
static BOOL ant_gate_allows(int dest, const char *what) {
    int gate = ant_feature_gate(dest);
    if (gate == 0) {
        ant_log_line("[AUTO] %s: chuc nang dest %d chua mo, bo qua", what, dest);
        return NO;
    }
    return YES;
}

// Event catalog generated from PORT_OTHER_EVENTS.md tables A/B/C + Abyss + UnionMobilization.
// group: 0 direct claim, 1 query-then-claim, 2 unsupported, 3 Abyss, 4 runtime-only
typedef struct { const char *act; const char *name; int dest; int group; const char *spec; } AntEventDef;
static const AntEventDef kEvents[] = {
    {"CarnivalDraw", "Lễ Hội May Mắn", 1131, 0, "1131,5,actId;1131,6,actId"},
    {"BossChallenge", "Đại Chiến Kiến Đặc Chủng", 1509, 0, "1509,6,actId"},
    {"FestivalChallengeAct", "Thời Khắc Biểu Diễn Của Chú Hề / Thử Thách Lễ Hội", 1032, 0, "1032,7,actId"},
    {"ChallengeRoadAct", "Hành Động Xâm Lược", 125, 0, "125,5,actId;125,6,actId"},
    {"WeekLoopKillings", "Kiến Mạnh Nhất Toàn Cầu", 87, 0, "87,4,actId"},
    {"CrossWeekLoopKillings", "Kiến Mạnh Nhất Toàn Cầu (Liên Server)", 87, 0, "87,4,actId"},
    {"ExpeditionAct", "Tranh Đoạt Gốc Cây Toàn Cầu", 118, 0, "118,21,;118,23,;118,25,;118,27,"},
    {"PeakCompetition", "Đấu Đỉnh Cao", 1208, 0, "1208,11,;1208,20,"},
    {"PeakCompetition1", "Đấu Đỉnh Cao", 1208, 0, "1208,11,;1208,20,"},
    {"IceWar", "Náo Loạn Vườn Hoa", 1278, 2, ""},
    {"ShakeGame", "Trò Chơi Cú Mèo", 1255, 0, "1255,8,actId"},
    {"FestivalDecorate", "Trang Trí Lễ Hội", 1069, 0, "1069,6,actId"},
    {"UnionFestivalChallengeAct", "Thử Thách Lễ Hội Liên Minh", 1051, 0, "1051,14,actId"},
    {"LuckydrawAct1", "Bói May Mắn 1", 112, 0, "112,3,actId"},
    {"LuckydrawAct2", "Bói May Mắn 2", 112, 0, "112,3,actId"},
    {"NewLuckydrawAct1", "Bói May Mắn Mới 1", 117, 0, "117,3,actId"},
    {"NewLuckydrawAct2", "Bói May Mắn Mới 2", 117, 0, "117,3,actId"},
    {"NewLuckydrawAct4", "Bói May Mắn Mới 4", 117, 0, "117,3,actId"},
    {"LuckySeven1", "Lucky Seven 1", 1018, 0, "1018,5,actId"},
    {"LuckySeven2", "Lễ Tình Nhân Trắng (Lucky Seven 2)", 1018, 0, "1018,5,actId"},
    {"PenaltyShootOut", "Đá Luân Lưu", 1093, 0, "1093,2,actId"},
    {"WorldCupAct", "Dự Đoán World Cup", 1095, 0, "1095,4,"},
    {"NewPass", "Thẻ Thông Hành Mới", 1122, 0, "1122,5,actId"},
    {"TaskTrialActivity", "Thí Luyện Kiến Đặc Chủng", 1247, 0, "1247,4,actId"},
    {"Limitedlift", "Thăng Cấp Giới Hạn", 1254, 0, "1254,6,actId"},
    {"ActivityQueenAct", "Đua Cấp Kiến Chúa", 82, 0, "82,5,;82,7,"},
    {"PersonalAbilityRankAct", "Đua Top Lực Chiến", 82, 0, "82,5,;82,7,"},
    {"XiaoQiGuangAct1", "Tranh Đoạt Thực Vật 1", 95, 0, "95,3,actId"},
    {"XiaoQiGuangAct2", "Tranh Đoạt Thực Vật 2", 95, 0, "95,3,actId"},
    {"ArenaActivity", "Đấu Trường Kiến Chúa", 1008, 0, "1008,10,actId"},
    {"ArenaActivity2", "Đấu Trường Liên Server", 1009, 0, "1009,10,actId"},
    {"GeneralTrialAct", "Tai Họa Châu Chấu", 1541, 0, "1541,13,actId;1541,16,actId"},
    {"ConquerWarAct", "Chinh Phục", 1015, 0, "1015,8,"},
    {"BurialGroundsAct", "Bãi Nấm", 1036, 2, ""},
    {"SeasonWarAct", "Khúc Dạo Đầu Di Cư / Chiến Tranh Mùa Giải", 1214, 0, "1214,35,"},
    {"SeasonWarPreAct", "Đêm Trước Di Cư", 1214, 0, "1214,35,"},
    {"TrainAct", "Hộ Tống Vật Tư", 1123, 0, "1123,23,actId"},
    {"ArenaActivityShop", "Shop Lễ Hội", 1008, 2, ""},
    {"ChristmasBoxAct", "Hộp Quà Lịch Giáng Sinh", 1228, 1, "Q1228,1,actId;1228,2,boxId;1228,3,rewardId;1228,4,boxId"},
    {"AllianceActiveAct", "Đột Phá Vòng Vây / Sôi Nổi Liên Minh", 96, 1, "Q96,1,;96,4,;96,6,;96,104,;96,105,"},
    {"PointerDial", "Vòng Quay Kim Chỉ", 1145, 1, "Q1145,1,actId;1145,2,rewardId"},
    {"LuckyGoldenEgg", "Trứng Vàng May Mắn", 1543, 1, "Q1543,1,actId;1543,5,actId,id;1543,7,taskId"},
    {"FrozenTreasureAct", "Bí Bảo Vỏ Sò", 1236, 1, "Q1236,1,;1236,6,actId,rewardId"},
    {"CrystalTower", "Tháp Pha Lê", 1085, 1, "Q1085,1,;1085,5,rewardId"},
    {"UnionTreasure", "Kho Báu Chuột (Liên Minh)", 1091, 1, "Q1091,1,;1091,3,actId,rewardId;1091,4,actId,boxId"},
    {"TreasuerCollectionAct", "Sưu Tầm Bảo Vật", 1265, 1, "Q1265,1,actId;1265,2,id"},
    {"TreasureHideAct", "Tàng Bảo Các", 1251, 1, "Q1251,1,;1251,10,rewardId"},
    {"NanoWeaponTreasure", "Kho Báu Vũ Khí Nano", 1251, 1, "Q1251,1,;1251,10,rewardId"},
    {"FlyChessAct", "Vui Vẻ Vượt Ải (Cờ Cá Ngựa)", 1114, 1, "Q1114,1,actId;1114,4,actId,id"},
    {"Monopoly", "Cờ Tỷ Phú", 1287, 1, "Q1287,1,actId;1287,3,actId,taskId"},
    {"BingoFlipAct", "Lật Bài Bingo", 1257, 1, "Q1257,1,actId;1257,4,taskId"},
    {"FunBallAct", "Bắn Bóng Vui Vẻ", 1285, 1, "Q1285,1,;1285,3,actId,rewardId"},
    {"CrystalRiddle", "Câu Đố Pha Lê", 1074, 1, "Q1074,1,actId;1074,2,taskId;1074,4,rewardId"},
    {"QNAActivity", "Đấu Trí Trả Lời Câu Hỏi", 1501, 1, "Q1501,1,;1501,5,actId,goalId"},
    {"PotionSortAct", "Bậc Thầy Âm Nhạc / Phân Loại Bình Thuốc", 1116, 1, "Q1116,1,actId;1116,5,actId,id;1116,7,actId,id;1116,8,actId,id"},
    {"EightDayAct", "Vương Quốc Kiến (8 Ngày)", 86, 1, "Q86,1,;86,2,taskId;86,3,boxId"},
    {"OpenServerAct", "Sự Kiện Mở Server", 1030, 1, "Q1030,2,;1030,3,taskId"},
    {"HeroContract", "Khế Ước Kiến Đặc Chủng", 1207, 1, "Q1207,1,;1207,2,taskId"},
    {"ChargeActPersonal", "Nạp Vui Vẻ (Cá Nhân)", 91, 1, "Q91,1,;91,2,taskId;91,3,taskId"},
    {"ChargeActServer", "Hoàn Trả Open Beta / Nạp Toàn Server", 91, 1, "Q91,1,;91,2,taskId;91,3,taskId"},
    {"DailyChargeFiveAct", "Nạp Mỗi Ngày Nhận Quà (5 Ngày)", 1110, 1, "Q1110,1,;1110,2,actId,rewardId"},
    {"DailyChargeFiveActNew", "Quà Nạp 5 Ngày Xa Xỉ", 1110, 1, "Q1110,1,;1110,2,actId,rewardId"},
    {"DailyChargeSevenAct", "Nạp Mỗi Ngày Nhận Quà (7 Ngày)", 1110, 1, "Q1110,1,;1110,2,actId,rewardId"},
    {"NewChargeAct", "Hoàn Trả Open Beta (Mới)", 1537, 1, "Q1537,1,;1537,2,taskId"},
    {"SmelterRecycling", "Lò Luyện Tự Nhiên", 1290, 1, "Q1290,1,;1290,3,rewardId"},
    {"MutualPresent", "Tặng Quà Giao Hữu", 1528, 1, "Q1528,1,actId;1528,5,actId,rewardId;1528,7,actId,id"},
    {"QiGuangAct", "Kỳ Quang / Đua Mốc Thời Hạn", 1506, 1, "Q1506,1,;1506,3,id"},
    {"QiGuangGold", "Kỳ Quang Vàng", 1506, 1, "Q1506,1,;1506,3,id"},
    {"DragonInvadeAct", "Bảo Vệ Tổ Kiến", 98, 1, "Q98,1,;98,4,boxId"},
    {"GodWar", "Thần Chiến / Tranh Đoạt Kỳ Quan", 1035, 1, "Q1035,1,;1035,2,id;1035,4,id;1035,6,id"},
    {"CrossGodWar", "Thần Chiến Liên Server", 1035, 1, "Q1035,1,;1035,2,id;1035,4,id;1035,6,id"},
    {"WarMaster", "Bậc Thầy Chiến Tranh", 1035, 1, "Q1035,1,;1035,2,id;1035,4,id;1035,6,id"},
    {"SelfActPointExchange_Server", "Shop Sôi Nổi", 1528, 1, "Q1528,1,actId;1528,5,actId,rewardId;1528,7,actId,id"},
    {"BarbarianInvade", "Kẻ Săn Mồi Xâm Nhập", 120, 2, ""},
    {"DragonBossAct", "Tranh Đoạt Thực Phẩm (Boss Pizza)", 101, 2, ""},
    {"TurnTable", "Vòng Quay May Mắn", 1068, 2, ""},
    {"LuckySlot1", "Rút Thưởng May Mắn 1", 1053, 2, ""},
    {"LuckySlot2", "Rút Thưởng May Mắn 2", 1053, 2, ""},
    {"FlashbaractAct", "Thanh Sáng Chớp Nhoáng", 1212, 2, ""},
    {"SeasonPub", "Tửu Quán Mùa Giải", 1902, 2, ""},
    {"SecretTreasure", "Tìm Manh Mối Dấu Chân Kiến", 1049, 2, ""},
    {"UnderGroundTreasuryAct", "Kho Báu Lòng Đất", 1067, 2, ""},
    {"DiamondTreasureCaveAct", "Hang Động Kho Báu Tinh Thể", 21, 2, ""},
    {"CustomizedGiftAct", "Gói Quà Tùy Chỉnh", 0, 2, ""},
    {"BingoPartyAct", "Kiến Mắc Kẹt (Bingo Party)", 1243, 2, ""},
    {"FindTRex", "Đuổi Bọ Xít (Tìm Khủng Long)", 0, 2, ""},
    {"RedPacketRain", "Mưa Bao Lì Xì", 1523, 2, ""},
    {"ItTakesTwo", "Hợp Tác Thám Hiểm", 0, 2, ""},
    {"UnlimitedPlayAct", "Nhận Liên Tục", 1235, 2, ""},
    {"BlockMaster", "Khối Gạch · Trí Tuệ Tộc Kiến", 1217, 2, ""},
    {"EliminateMasterAct", "Vườn Hoa Mộng Mơ (Ghép 3)", 1209, 2, ""},
    {"MiniEliminatemasterAct", "Ghép 3 Mini", 1234, 2, ""},
    {"MiniCardMasterAct", "Tiêu Hủy Khối Gạch (Card Master)", 1535, 2, ""},
    {"MiniGemMasterAct", "Ngọc · Trí Tuệ Tộc Kiến", 1120, 2, ""},
    {"SolitaireMasterAct", "Kiến Cũng Nối Chữ (Solitaire)", 1272, 2, ""},
    {"WaterSortAct", "Đổ Nước Phân Màu", 1111, 2, ""},
    {"EliminateBattle", "Ải Đấu Ghép 3", 1903, 2, ""},
    {"CellCollect", "Thu Thập Tế Bào", 135, 2, ""},
    {"LinkageAct", "Sự Kiện Liên Kết", 1205, 2, ""},
    {"VIPGift", "Ưu Đãi VIP", 1020, 2, ""},
    {"FixedRechargeAct", "Quà Nạp Định Mức", 0, 2, ""},
    {"TrumpOutland", "Lật Ô Côn Trùng", 1061, 2, ""},
    {"ResidentEvilAct", "Thủy Triều Xác Sống", 1240, 2, ""},
    {"AllianceFlagCapture_1", "Đấu Đoạt Cờ Liên Minh", 1225, 2, ""},
    {"UnionScuffleAct", "Đại Chiến Đất Hoang", 1060, 2, ""},
    {"DragonIslandLeagueAct", "Liên Đấu Phấn Hoa", 0, 2, ""},
    {"DragonLslandBattleAct", "Tranh Đoạt Phấn Hoa", 0, 2, ""},
    {"OverlordWar", "Chiến Tranh Bá Đất Ngập", 1070, 2, ""},
    {"OverlordWarTemp", "Chiến Tranh Bá Đất Ngập (Tạm)", 1070, 2, ""},
    {"KingWarKingDom", "Vương Chiến — Vương Quốc", 62, 2, ""},
    {"KingWarPersonal", "Vương Chiến — Cá Nhân", 62, 2, ""},
    {"KingWarUnion", "Vương Chiến — Liên Minh", 62, 2, ""},
    {"FestivalEvents", "Cầu Cứu Thỏ Trắng (Sự Kiện Lễ Hội)", 0, 2, ""},
    {"ResidentEvilShop", "Shop Thủy Triều Xác Sống", 1536, 2, ""},
    {"ExchangeShopBase", "Shop Đổi Điểm Sự Kiện", 1047, 2, ""},
    {"EmptyActivity", "Sự Kiện Thông Báo", 46, 2, ""},
    {"AbyssAct", "Bẫy Săn Bắt", 129, 3, ""},
    {"UnionMobilization", "Tổng Động Viên (xử lý ở Runtime, không nhận ở tab Sự kiện)", 1029, 4, ""},
};
typedef struct { int row; const char *name; int price; int stock; int layer; int speedup; } AntShopItem;
static const AntShopItem kShopDragon[] = {
    {1, "vật phẩm 30105005", 50, 10, 0, 0},
    {2, "vật phẩm 40000007", 10, 200, 0, 0},
    {3, "Ng.Liệu Gen (item 40000003)", 50, 20, 0, 0},
    {4, "vật phẩm 40000000", 1, 500, 0, 0},
    {5, "vật phẩm 40000010", 4, 250, 0, 0},
    {6, "vật phẩm 40000011", 15, 100, 0, 0},
    {7, "EXP Ốc Sên 20.000", 16, 50, 0, 0},
    {8, "2.000 điểm kỹ năng hậu cần Ốc Sên", 8, 50, 0, 0},
    {9, "EXP Tướng Quân 10.000", 20, 50, 0, 0},
    {10, "Tăng tốc 60 phút", 12, 20, 0, 1},
    {11, "Tăng tốc nghiên cứu 60 phút", 12, 20, 0, 1},
    {12, "Tăng tốc huấn luyện 60 phút", 12, 20, 0, 1},
    {13, "Tăng tốc trị liệu 60 phút", 10, 20, 0, 1},
    {14, "Gen Kiến Lính Cận Chiến Bậc 3", 100, 6, 0, 0},
    {15, "Gen Kiến Lính Tầm Xa Bậc 3", 100, 6, 0, 0},
    {16, "Gen Kiến Lính Tốc Hành Bậc 3", 100, 6, 0, 0},
    {901, "Vật phẩm 40000301", 50, 100, 800, 0},
    {902, "Vật phẩm 13005002", 20, 200, 1000, 0},
};
static const AntShopItem kShopArena119[] = {
    {1190001, "Vật phẩm 30102003", 350000, 0, 0, 0},
    {1190002, "EXP Ốc Sên 20.000", 16000, 0, 0, 0},
    {1190003, "2.000 điểm kỹ năng hậu cần Ốc Sên", 8000, 0, 0, 0},
    {1190004, "EXP Tướng Quân 10.000", 20000, 0, 0, 0},
    {1190005, "Ng.Liệu C.Hóa Tế Bào Bậc 1", 800, 100, 0, 0},
    {1190006, "Ng.Liệu C.Hóa Tế Bào Bậc 2", 4000, 50, 0, 0},
    {1190007, "Ng.Liệu C.Hóa Tế Bào Bậc 3", 13800, 20, 0, 0},
    {1190008, "Ng.Liệu C.Hóa Tế Bào Bậc 4", 32000, 10, 0, 0},
    {1190009, "Vật phẩm Tế Bào 30500005", 8000, 100, 0, 0},
    {1190010, "Gen Kiến Lính (item 30201001)", 10000, 0, 0, 0},
    {1190011, "Vật phẩm 11001112", 5000, 0, 0, 0},
    {1190012, "Vật phẩm 11001313", 5000, 0, 0, 0},
    {1190013, "Vật phẩm 11001412", 5000, 0, 0, 0},
    {1190014, "Vật phẩm 11001504", 5000, 0, 0, 0},
    {1190015, "Vật phẩm 13005002", 50000, 100, 0, 0},
    {11900051, "Đá Long Hồn 40201", 100000, 1, 0, 0},
    {11900052, "Đá Long Hồn 40202", 100000, 1, 0, 0},
    {11900053, "Đá Long Hồn 40203", 100000, 1, 0, 0},
    {11900091, "Vật phẩm Tế Bào 30500003", 60000, 10, 0, 0},
    {11900092, "Vật phẩm 30500017", 40000, 100, 0, 0},
};

// ---- daily task definitions ----
typedef struct {
    int tid; const char *name; int goal; int castle; int dest; int supported;
    const char *note;
} AntDailyDef;
static const AntDailyDef kDaily[] = {
    {1,"Tăng cấp 1 tòa nhà bất kỳ",1,3,4,1,"Cần nhập building_id ở ⚙"},
    {2,"Nghiên cứu 1 công nghệ tại Học Viện",1,6,8,1,"Cần nhập tech_id ở ⚙"},
    {3,"Huấn luyện 250 Kiến Lính Cận Chiến",250,3,9,1,""},
    {4,"Huấn luyện 250 Kiến Lính Tốc Hành",250,3,9,1,""},
    {5,"Huấn luyện 250 Kiến Lính Tầm Xa",250,3,9,1,""},
    {6,"Huấn luyện 250 Kiến Lính Vận Chuyển",250,3,9,1,""},
    {8,"Tốn 60 điểm Thể Lực",60,3,0,0,"Chưa hỗ trợ: thể lực chỉ tiêu khi hành quân, không có lệnh riêng"},
    {10,"Ấp trứng Kiến Đặc Chủng 5 lần",5,3,1002,1,"Miễn phí trước, hết mới dùng vé trong túi"},
    {11,"Quỳ Lễ 1 lần",1,3,83,1,""},
    {12,"Tăng cấp Kiến Đặc Chủng 3 lần",3,3,1001,1,"Chỉ nâng Kiến Đầu Đỏ đã reset; không tự reset 10 kim cương"},
    {13,"Cường hóa Gen 1 lần",1,8,1013,1,""},
    {14,"Khiêu chiến Hang Tối 1 lần",1,8,89,1,""},
    {15,"Tấn công Hang Ổ Kẻ Săn Mồi, thắng 1 lần",1,3,0,0,"Chưa hỗ trợ: cần rally, chưa capture payload"},
    {19,"Hiến tế Hoa Đại 5 lần",5,8,1005,1,"Chỉ lượt miễn phí"},
    {20,"Giúp đỡ đồng minh 10 lần",10,3,17,1,""},
    {21,"Góp Công Nghệ Liên Minh 10 lần",10,6,99,1,"Góp nước, tuyệt đối không góp kim cương"},
    {23,"Mua 1 lần Rương Tiếp Tế",1,3,503,0,"Khóa: mua gói quà tốn tiền/kim cương"},
    {24,"Thu thập 30.000 Thực Phẩm",30000,3,19,1,"Phái quân tới ô đầy, tiến độ khi quân về"},
    {25,"Thu thập 30.000 Lá Cây",30000,3,19,1,"Phái quân tới ô đầy"},
    {26,"Thu thập 6.000 Nước",6000,10,19,1,"Phái quân tới ô đầy"},
    {27,"Thu thập 1.500 Nấm",1500,15,19,1,"Phái quân tới ô đầy"},
    {28,"Cường hóa Trang Bị 1 lần",1,8,1012,1,""},
    {29,"Tăng sản lượng 1 lần",1,5,1006,1,"Vật phẩm trước; kim cương chỉ khi ⚙ bật + hết vật phẩm + biết số dư"},
    {30,"Mua vật phẩm Shop Tối 1 lần",1,8,89,1,"Chưa chọn món ở ⚙ thì không mua"},
    {31,"Mua vật phẩm Shop Bộ Ngựa 1 lần",1,16,1008,1,"Chưa chọn món ở ⚙ thì không mua"},
    {32,"Kiến Đặc Chủng Quyết Đấu 3 lần",3,7,1009,1,"Chỉ lượt miễn phí"},
    {33,"Cường hóa Tế Bào/Đá Long Hồn 1 lần",1,16,1014,1,""},
    {34,"Mua vật phẩm Shop Liên Minh 1 lần",1,3,100,1,"Thứ tự mặc định, đúng 1 món"},
    {35,"Đáp đúng đề Bảng Tin 1 lần",1,6,1028,1,"Câu lạ thì bỏ qua, không đoán"},
    {36,"Tốn 30 điểm sức bền (Săn Kẻ Săn Mồi)",30,3,55,1,""},
    {37,"Thu hoạch quả Vườn Hoa 1 lần",1,8,1503,1,""},
    {39,"Khiêu chiến ải Viễn Chinh 1 lần",1,7,1520,1,"Thua vẫn tính, không đánh lại"},
    {40,"Kiến Chúa Đấu Quân Đoàn 3 lần",3,15,1504,1,"Chỉ lượt miễn phí, đánh đủ số trận nhiệm vụ"},
    {41,"Nhiệm vụ Trang Trại Côn Trùng 1 lần",1,12,1522,1,"Chỉ lĩnh nhiệm vụ đã xong; không roll kim cương"},
    {42,"Rèn Luyện 10 lần",10,31,1238,1,"Gặp mini-game thì dừng (cần UI game)"},
};
#define ANT_DAILY_COUNT (sizeof(kDaily)/sizeof(kDaily[0]))
static const AntDailyDef *daily_def(int tid) {
    for (unsigned i = 0; i < ANT_DAILY_COUNT; i++)
        if (kDaily[i].tid == tid) return &kDaily[i];
    return NULL;
}

// speedup item selection: returns "id:count_id:count" or nil if bag short
static NSString *speedup_items(NSDictionary *bag, int baseItem, long long needSecs) {
    static const int mins[14] = {1,3,5,10,15,30,60,180,480,900,1440,4320,10080,43200};
    long long needMin = (needSecs + 59) / 60;
    NSMutableDictionary *use = [NSMutableDictionary dictionary];
    for (int i = 13; i >= 0 && needMin > 0; i--) {
        long long have = bag_get(bag, baseItem + i + 1);
        if (have <= 0) continue;
        long long take = needMin / mins[i];
        if (take > have) take = have;
        if (take > 0) {
            [use setObject:[NSNumber numberWithLongLong:take]
                    forKey:[NSNumber numberWithInt:baseItem + i + 1]];
            needMin -= take * mins[i];
        }
    }
    if (needMin > 0) { // one smallest item to cover the remainder
        for (int i = 0; i < 14; i++) {
            long long have = bag_get(bag, baseItem + i + 1);
            long long used = [[use objectForKey:[NSNumber numberWithInt:baseItem + i + 1]] longLongValue];
            if (have > used && mins[i] >= needMin) {
                [use setObject:[NSNumber numberWithLongLong:used + 1]
                        forKey:[NSNumber numberWithInt:baseItem + i + 1]];
                needMin = 0;
                break;
            }
        }
    }
    if (needMin > 0) return nil;
    NSMutableString *s = [NSMutableString string];
    for (NSNumber *k in [[use allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        if ([s length]) [s appendString:@"_"];
        [s appendFormat:@"%d:%lld", [k intValue],
            [[use objectForKey:k] longLongValue]];
    }
    return [s length] ? s : nil;
}

// NV3-6 train
static void run_train_task(int tid, int remaining) {
    static const int typeOf[7] = {0,0,0,1,3,2,4};
    static const int houseOf[7] = {0,0,0,1020,1021,1022,1023};
    int type = typeOf[tid], houseBuilding = houseOf[tid];
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    NSString *strategy = ant_param(itemId, @"train_strategy", @"cycle_no_speedup");
    BOOL speedup = ![strategy isEqualToString:@"cycle_no_speedup"];
    int fighterLevel = ant_param_int(itemId, @"fighter_level", 0);

    id resp = ant_query(9, 1, "{}");
    if (!resp) { ant_log_line("[AUTO] NV%d khong doc duoc (9,1)", tid); return; }
    NSString *houseId = nil; long long endTime = 0; NSString *infor = nil;
    for (id d in all_dicts(resp)) {
        if (dict_int(d, "buildingId", -1) == houseBuilding && dict_has(d, "id")) {
            id hid = dict_get(d, "id");
            houseId = [hid isKindOfClass:[NSString class]] ? hid
                      : [NSString stringWithFormat:@"%lld", [hid longLongValue]];
            endTime = dict_ll(d, "endTime", 0);
            id inf = dict_get(d, "infor");
            if ([inf isKindOfClass:[NSString class]]) infor = inf;
        }
    }
    if (!houseId) { ant_log_line("[AUTO] NV%d khong tim thay nha linh %d", tid, houseBuilding); return; }
    long long now = (long long)time(NULL);
    BOOL hasBatch = infor && [infor length] > 2;
    if (hasBatch && endTime > now) {
        if (!speedup) {
            ant_log_line("[AUTO] NV%d nha dang huan luyen, con ~%lld phut, bo qua",
                         tid, (endTime - now) / 60);
            return;
        }
        NSDictionary *bag = ant_bag_counts();
        NSString *items = speedup_items(bag, 15005000, endTime - now);
        if (!items) { ant_log_line("[AUTO] NV%d thieu vat pham tang toc, khong dung cai nao", tid); return; }
        char payload[1024];
        snprintf(payload, sizeof(payload), "{\"items\":\"%s\",\"id\":\"%s\"}",
                 [items UTF8String], [houseId UTF8String]);
        if (ant_step(tid, 9, 4, payload) != 0) return;
        hasBatch = YES; endTime = 0;
    }
    if (hasBatch) {
        char payload[256];
        snprintf(payload, sizeof(payload), "{\"id\":\"%s\"}", [houseId UTF8String]);
        ant_step(tid, 9, 12, payload);
        int score, castle, status[64], progress[64];
        if (ant_daily_state(&score, &castle, status, progress) &&
            task_goal(tid) - progress[tid] <= 0) {
            ant_log_line("[AUTO] NV%d da du sau khi nhan me cu", tid);
            // still drop an idle batch below
            remaining = 0;
        }
    }
    // building levels -> tier + capacity
    id bresp = ant_query(4, 1, "{}");
    int houseLevel = 0; long long cap = 20;
    static const int tierReq[15] = {0,1,4,7,10,13,16,19,22,26,30,33,37,40,44};
    for (id d in all_dicts(bresp)) {
        int bid = dict_int(d, "buildingId", -1);
        if (bid >= 1020 && bid <= 1023) {
            int lv = dict_int(d, "buildingLevel", dict_int(d, "level", 0));
            if (bid == houseBuilding) houseLevel = lv;
            int pc = lv <= 5 ? lv * 5 : (lv == 6 ? 35 : 40 + (lv - 7) * 5);
            cap += pc;
        }
    }
    int maxTier = 1;
    for (int t = 1; t <= 13; t++) if (houseLevel >= tierReq[t]) maxTier = t;
    int tier = fighterLevel > 0 ? fighterLevel : maxTier;
    if (tier > maxTier) tier = maxTier;
    if ([strategy isEqualToString:@"t1_then_max"] && remaining > 0) tier = 1;
    int fighterId = type * 1000 + tier;
    long long count = cap;
    NSString *countParam = ant_param(itemId, @"train_count", nil);
    if (countParam && [countParam longLongValue] > 0) count = [countParam longLongValue];
    if ([strategy isEqualToString:@"t1_then_max"] && remaining > 0 && count > remaining)
        count = remaining;
    if (count > cap && !countParam) count = cap;
    if (count < 1) count = 1;
    for (int attempt = 0; attempt < 4 && !g_autoStop; attempt++) {
        char payload[512];
        snprintf(payload, sizeof(payload),
                 "{\"count\":%lld,\"fighterId\":%d,\"id\":\"%s\"}",
                 count, fighterId, [houseId UTF8String]);
        int res = ant_step(tid, 9, 2, payload);
        if (res == 0) break;
        if (res == -3 && count > 250) { count /= 2; if (count < 250) count = 250; continue; }
        ant_log_line("[AUTO] NV%d huan luyen loi result=%d, dung", tid, res);
        return;
    }
    if (!speedup) return;
    // speedup the new batch only after verifying it in (9,1)
    id resp2 = ant_query(9, 1, "{}");
    long long newEnd = 0; BOOL match = NO;
    for (id d in all_dicts(resp2)) {
        if (dict_int(d, "buildingId", -1) != houseBuilding) continue;
        id inf = dict_get(d, "infor");
        if ([inf isKindOfClass:[NSString class]] && [inf length] > 2) {
            id parsed = ant_json_parse([inf UTF8String], (int)strlen([inf UTF8String]));
            if (dict_int(parsed, "fighterId", -1) == fighterId) {
                match = YES;
                newEnd = dict_ll(d, "endTime", 0);
            }
        }
    }
    if (!match || newEnd <= (long long)time(NULL)) {
        ant_log_line("[AUTO] NV%d me moi khong khop de tang toc, de chay thuong", tid);
        return;
    }
    NSDictionary *bag = ant_bag_counts();
    NSString *items = speedup_items(bag, 15005000, newEnd - (long long)time(NULL));
    if (!items) { ant_log_line("[AUTO] NV%d thieu tang toc cho me moi", tid); return; }
    char payload[1024];
    snprintf(payload, sizeof(payload), "{\"items\":\"%s\",\"id\":\"%s\"}",
             [items UTF8String], [houseId UTF8String]);
    if (ant_step(tid, 9, 4, payload) == 0) {
        snprintf(payload, sizeof(payload), "{\"id\":\"%s\"}", [houseId UTF8String]);
        ant_step(tid, 9, 12, payload);
    }
}

// NV13/28/33 strength
static void run_strength_task(int tid) {
    int dest = tid == 13 ? 1013 : (tid == 28 ? 1012 : 1014);
    const char *idField = tid == 28 ? "equipId" : "gemId";
    const char *idsField = tid == 28 ? "equipIds" : "gemIds";
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    int wantType = ant_param_int(itemId, @"strength_type", 0);
    id resp = ant_query(dest, 3, "{}");
    if (!resp) { ant_log_line("[AUTO] NV%d khong doc duoc (%d,3)", tid, dest); return; }
    NSMutableArray *cands = [NSMutableArray array];
    for (id d in all_dicts(resp)) {
        if (!dict_has(d, "baseId") || !dict_has(d, "strengthLevel") || !dict_has(d, "id"))
            continue;
        long long baseId = dict_ll(d, "baseId", 0);
        int level = dict_int(d, "strengthLevel", 0);
        int type, star;
        if (tid == 13) { type = (int)(baseId % 100); star = (int)(baseId / 100) - 299; }
        else if (tid == 33) { type = (int)(baseId % 100); star = (int)(baseId / 100) - 399; }
        else if (baseId < 100000) { type = 1; star = (int)(baseId / 100) - 199; }
        else { type = (int)((baseId / 10000) % 10); if (baseId % 10 == 5) type -= 2; star = 0; }
        int maxLevel = (tid == 28 && baseId >= 100000) ? 1
                       : (star <= 5 ? 4 * star - 5 : 5 * star - 10);
        if (level >= maxLevel) continue;
        if (wantType > 0 && type != wantType) continue;
        [cands addObject:[NSArray arrayWithObjects:
            [NSNumber numberWithLongLong:dict_ll(d, "id", 0)],
            [NSNumber numberWithInt:level],
            [NSNumber numberWithInt:type], nil]];
    }
    if (![cands count]) { ant_log_line("[AUTO] NV%d khong co vat cuong hoa duoc", tid); return; }
    [cands sortUsingComparator:^NSComparisonResult(id a, id b) {
        int la = [[a objectAtIndex:1] intValue], lb = [[b objectAtIndex:1] intValue];
        if (la != lb) return la < lb ? NSOrderedAscending : NSOrderedDescending;
        long long ia = [[a objectAtIndex:0] longLongValue];
        long long ib = [[b objectAtIndex:0] longLongValue];
        return ia < ib ? NSOrderedAscending : NSOrderedDescending;
    }];
    long long targetId = [[cands objectAtIndex:0] objectAtIndex:0] ?
        [[[cands objectAtIndex:0] objectAtIndex:0] longLongValue] : 0;
    int type = [[[cands objectAtIndex:0] objectAtIndex:2] intValue];
    // material ladder
    static const long long gemMat[5] = {40000000,40000010,40000011,40000012,40000013};
    static const long long equipMat[7] = {40020003,40020004,40020005,40020006,40020007,40020001,40020008};
    static const long long dsgMat[5] = {30500000,30500010,30500011,30500012,30500013};
    NSDictionary *bag = ant_bag_counts();
    long long mat = 0;
    NSString *matParam = ant_param(itemId, @"cost_item_id", nil);
    if (matParam && [matParam longLongValue] > 0) mat = [matParam longLongValue];
    if (!mat) {
        if (tid == 13 && type == 4) { if (bag_get(bag, 40000004) > 0) mat = 40000004; }
        else {
            const long long *ladder = tid == 13 ? gemMat : (tid == 28 ? equipMat : dsgMat);
            int n = tid == 28 ? 7 : 5;
            for (int i = 0; i < n && !mat; i++)
                if (bag_get(bag, ladder[i]) > 0) mat = ladder[i];
        }
    }
    if (!mat) {
        // buy exactly 1 lv1 material for 10 expedition coins
        if (bag_get(bag, 11001038) < 10) {
            ant_log_line("[AUTO] NV%d het nguyen lieu va thieu tien Vien Chinh", tid);
            return;
        }
        int row = tid == 13 ? 160009 : (tid == 28 ? 160008 : 160010);
        long long boughtMat = tid == 13 ? 40000000 : (tid == 28 ? 40020004 : 30500000);
        id shop = ant_query(1008, 11, "{}");
        BOOL stockOk = NO;
        for (id d in all_dicts(shop)) {
            if (dict_ll(d, "shopItemId", dict_ll(d, "itemId", 0)) == row) {
                stockOk = (500 - dict_ll(d, "count", 0)) > 0;
            }
        }
        if (!stockOk) { ant_log_line("[AUTO] NV%d shop Vien Chinh het nguyen lieu mua bu", tid); return; }
        char payload[256];
        snprintf(payload, sizeof(payload), "{\"shopItemId\":%d,\"count\":1}", row);
        if (ant_step(tid, 1008, 13, payload) != 0) return;
        mat = boughtMat;
    }
    char payload[512];
    snprintf(payload, sizeof(payload),
             "{\"%s\":%lld,\"%s\":[],\"itemAmounts\":{\"%lld\":1}}",
             idField, targetId, idsField, mat);
    ant_step(tid, dest, 5, payload);
}

// NV14 dragon cave
static void run_dragon_cave(int tid) {
    id resp = ant_query(89, 1, "{}");
    if (!resp) { ant_log_line("[AUTO] NV14 khong doc duoc (89,1)"); return; }
    NSMutableArray *caves = [NSMutableArray array];
    for (id d in all_dicts(resp)) {
        if (dict_has(d, "layer") && dict_has(d, "maxLayer") &&
            (dict_has(d, "dragonLairId") || dict_has(d, "id")))
            [caves addObject:d];
        if (dict_has(d, "reward") && dict_has(d, "id") &&
            ![[dict_get(d, "reward") description] isEqualToString:@"1"] &&
            dict_int(d, "reward", -1) == 0) {
            char payload[128];
            snprintf(payload, sizeof(payload), "{\"dragonLairId\":%lld}",
                     dict_ll(d, "id", 0));
            ant_step(tid, 89, 6, payload);
        }
    }
    // open caves today via (2,2)
    NSMutableSet *openCaves = [NSMutableSet set];
    static const int caveOpen[16] = {0,1005,1000,1001,1006,1004,1003,1002,1004,1003,1005,0,1007,1002,1000,1000};
    NSMutableString *ids = [NSMutableString string];
    for (int i = 1000; i <= 1007; i++) {
        if ([ids length]) [ids appendString:@","];
        [ids appendFormat:@"\"89_%d\"", i];
    }
    NSString *payloadStr = [NSString stringWithFormat:@"{\"openIds\":[%@]}", ids];
    id openResp = ant_query_timeout(2, 2, [payloadStr UTF8String], 8);
    BOOL gotOpen = NO;
    if (openResp) {
        NSMutableSet *openIds = [NSMutableSet set];
        for (id d in all_dicts(openResp)) {
            id oid = dict_get(d, "openId");
            if (![oid isKindOfClass:[NSString class]]) continue;
            gotOpen = YES;
            id opened = dict_get(d, "opened");
            if (!opened) opened = dict_get(d, "isOpen");
            if (opened && [opened boolValue]) [openIds addObject:oid];
        }
        for (int cave = 1; cave <= 15; cave++) {
            if (caveOpen[cave] &&
                [openIds containsObject:[NSString stringWithFormat:@"89_%d", caveOpen[cave]]])
                [openCaves addObject:[NSNumber numberWithInt:cave]];
        }
    }
    if (!gotOpen) { // weekday fallback (local time)
        static const int byWeekday[16] = {0,1,3,5,2,7,4,6,7,4,1,0,8,6,3,3};
        time_t now = time(NULL);
        int wd = localtime(&now)->tm_wday; // 0 Sun
        int day = wd == 0 ? 7 : wd;
        for (int cave = 1; cave <= 15; cave++)
            if (byWeekday[cave] == day || byWeekday[cave] == 8)
                [openCaves addObject:[NSNumber numberWithInt:cave]];
    }
    // sweep maxed open cave first
    for (id d in caves) {
        long long caveId = dict_has(d, "dragonLairId") ? dict_ll(d, "dragonLairId", 0)
                                                       : dict_ll(d, "id", 0);
        if (![openCaves containsObject:[NSNumber numberWithLongLong:caveId]]) continue;
        int layer = dict_int(d, "layer", 0), maxLayer = dict_int(d, "maxLayer", 0);
        if ((maxLayer > 0 && layer >= maxLayer) || (caveId == 12 && layer >= 100)) {
            char payload[128];
            snprintf(payload, sizeof(payload), "{\"dragonLairId\":%lld}", caveId);
            if (ant_step(tid, 89, 9, payload) == 0) return;
        }
    }
    // attack next layer, prefer cave with saved heroes, avoid cave 12
    id best = nil; long long bestId = 0;
    for (int pass = 0; pass < 2 && !best; pass++) {
        for (id d in caves) {
            long long caveId = dict_has(d, "dragonLairId") ? dict_ll(d, "dragonLairId", 0)
                                                           : dict_ll(d, "id", 0);
            if (![openCaves containsObject:[NSNumber numberWithLongLong:caveId]]) continue;
            if (caveId == 12 && pass == 0) continue;
            int layer = dict_int(d, "layer", 0), maxLayer = dict_int(d, "maxLayer", 0);
            if (maxLayer > 0 && layer >= maxLayer) continue;
            id heros = dict_get(d, "heros");
            BOOL hasHeros = [heros isKindOfClass:[NSArray class]] && [heros count] > 0;
            if (pass == 0 && !hasHeros) continue;
            best = d; bestId = caveId; break;
        }
    }
    if (!best) { ant_log_line("[AUTO] NV14 khong co hang mo de danh hom nay"); return; }
    NSMutableArray *heroes = [NSMutableArray array];
    id saved = dict_get(best, "heros");
    if ([saved isKindOfClass:[NSArray class]]) {
        for (id h in saved) {
            int v = [h isKindOfClass:[NSDictionary class]]
                    ? dict_int(h, "heroBaseId", dict_int(h, "id", 0)) : [h intValue];
            if (v > 0) [heroes addObject:[NSNumber numberWithInt:v]];
        }
    }
    if (![heroes count]) heroes = ant_top_heroes(5, nil);
    if (![heroes count]) { ant_log_line("[AUTO] NV14 khong co doi hinh"); return; }
    char payload[1024];
    snprintf(payload, sizeof(payload),
             "{\"dragonLairId\":%lld,\"layer\":%d,\"heros\":%s,\"lineup\":0,\"reported\":false}",
             bestId, dict_int(best, "layer", 0) + 1,
             [heroes_json_array(heroes) UTF8String]);
    ant_step(tid, 89, 2, payload);
}

// NV29 gain boost: item first across all house types; crystal only when
// param on, no item anywhere, cheapest unboosted house, balance known.
static void run_gain_boost(int tid) {
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    id gainResp = ant_query(1006, 1, "{}");
    id buildResp = ant_query(4, 1, "{}");
    if (!gainResp || !buildResp) {
        ant_log_line("[AUTO] NV29 khong doc duoc (1006,1)/(4,1), khong doan");
        return;
    }
    NSMutableDictionary *houseType = [NSMutableDictionary dictionary];
    NSMutableDictionary *houseLevel = [NSMutableDictionary dictionary];
    for (id d in all_dicts(buildResp)) {
        if (dict_has(d, "buildingId") && dict_has(d, "id")) {
            NSNumber *k = [NSNumber numberWithLongLong:dict_ll(d, "id", 0)];
            [houseType setObject:[NSNumber numberWithInt:dict_int(d, "buildingId", 0)] forKey:k];
            [houseLevel setObject:[NSNumber numberWithInt:
                dict_int(d, "buildingLevel", dict_int(d, "level", 0))] forKey:k];
        }
    }
    static const int types[5] = {1017, 1016, 1019, 1015, 1027};
    static const long long items[5] = {14005001, 14003001, 14006001, 14007001, 14007050};
    static const int coef[5] = {3, 2, 3, 4, 3};
    long long now = (long long)time(NULL);
    NSMutableArray *houses = [NSMutableArray array]; // [id,type,level]
    NSMutableSet *seen = [NSMutableSet set];
    for (id d in all_dicts(gainResp)) {
        if (!dict_has(d, "id")) continue;
        NSNumber *k = [NSNumber numberWithLongLong:dict_ll(d, "id", 0)];
        NSNumber *typeNum = [houseType objectForKey:k];
        if (!typeNum || [seen containsObject:k]) continue;
        int type = [typeNum intValue];
        BOOL known = NO;
        for (int i = 0; i < 5; i++) if (types[i] == type) known = YES;
        if (!known) continue;
        [seen addObject:k];
        id up = dict_get(d, "up");
        long long upEnd = dict_ll(d, "upEndTime", 0);
        if (up && [up boolValue] && (upEnd == 0 || upEnd > now)) continue; // boosted
        [houses addObject:[NSArray arrayWithObjects:k, typeNum,
            [houseLevel objectForKey:k] ?: [NSNumber numberWithInt:0], nil]];
    }
    if (![houses count]) { ant_log_line("[AUTO] NV29 moi nha dang tang san luong"); return; }
    NSDictionary *bag = ant_bag_counts();
    for (int i = 0; i < 5; i++) {
        if (bag_get(bag, items[i]) <= 0) continue;
        // highest level house of this type
        id best = nil;
        for (id h in houses) {
            if ([[h objectAtIndex:1] intValue] != types[i]) continue;
            if (!best || [[h objectAtIndex:2] intValue] >
                         [[best objectAtIndex:2] intValue]) best = h;
        }
        if (!best) continue;
        char payload[256];
        snprintf(payload, sizeof(payload), "{\"id\":%lld,\"itemId\":%lld}",
                 [[best objectAtIndex:0] longLongValue], items[i]);
        ant_step(tid, 1006, 3, payload);
        return;
    }
    // no item anywhere
    if (!ant_param_bool(itemId, @"gain_use_diamond", YES)) {
        ant_log_line("[AUTO] NV29 het vat pham, gain_use_diamond tat -> bo qua");
        return;
    }
    id cheapest = nil; long long cheapestPrice = 0;
    for (id h in houses) {
        int type = [[h objectAtIndex:1] intValue];
        int level = [[h objectAtIndex:2] intValue];
        long long price = 0;
        for (int i = 0; i < 5; i++) if (types[i] == type) price = (long long)coef[i] * level;
        if (price <= 0) continue;
        if (!cheapest || price < cheapestPrice) { cheapest = h; cheapestPrice = price; }
    }
    if (!cheapest) { ant_log_line("[AUTO] NV29 khong tinh duoc gia kim cuong"); return; }
    if (g_crystalBalance < 0) {
        ant_log_line("[AUTO] NV29 het vat pham; nha re nhat gia %lld KC nhung chua "
                     "doc duoc so du kim cuong -> khong gui (1006,4)", cheapestPrice);
        return;
    }
    if (g_crystalBalance < cheapestPrice) {
        ant_log_line("[AUTO] NV29 so du %lld < gia %lld KC, bo qua",
                     g_crystalBalance, cheapestPrice);
        return;
    }
    ant_log_line("[AUTO] NV29 dung kim cuong: gia %lld, so du %lld -> %lld",
                 cheapestPrice, g_crystalBalance, g_crystalBalance - cheapestPrice);
    char payload[256];
    snprintf(payload, sizeof(payload), "{\"id\":%lld}",
             [[cheapest objectAtIndex:0] longLongValue]);
    ant_step(tid, 1006, 4, payload);
}

// shop picks runner shared by NV30/31 + other-tab shops.
// kind 0 = dragon (89,7/8), kind 1 = arena119 (1008,11/13)
static void run_shop_picks(int tid, NSString *paramItem, int kind) {
    NSArray *picks = parse_shop_picks(ant_param(paramItem, @"shop_picks", nil));
    if (![picks count]) {
        ant_log_line("[AUTO] NV%d shop: chua chon mon (⚙ shop_picks trong), khong mua", tid);
        return;
    }
    const AntShopItem *catalog = kind == 0 ? kShopDragon : kShopArena119;
    int catalogCount = kind == 0 ? (int)(sizeof(kShopDragon)/sizeof(kShopDragon[0]))
                                 : (int)(sizeof(kShopArena119)/sizeof(kShopArena119[0]));
    NSMutableDictionary *bought = [NSMutableDictionary dictionary];
    long long totalLayer = 0;
    if (kind == 0) {
        id shop = ant_query(89, 7, "{}");
        if (!shop) { ant_log_line("[AUTO] NV%d khong doc duoc shop (89,7)", tid); return; }
        for (id d in all_dicts(shop)) {
            long long row = dict_has(d, "shopId") ? dict_ll(d, "shopId", 0)
                                                  : dict_ll(d, "id", 0);
            if (row > 0 && dict_has(d, "count"))
                [bought setObject:[NSNumber numberWithLongLong:dict_ll(d, "count", 0)]
                           forKey:[NSNumber numberWithLongLong:row]];
        }
        id cave = ant_query(89, 1, "{}");
        NSMutableSet *seenCave = [NSMutableSet set];
        for (id d in all_dicts(cave)) {
            if (dict_has(d, "layer") && dict_has(d, "heros")) {
                long long cid = dict_has(d, "dragonLairId") ? dict_ll(d, "dragonLairId", 0)
                                                            : dict_ll(d, "id", 0);
                if (![seenCave containsObject:[NSNumber numberWithLongLong:cid]]) {
                    [seenCave addObject:[NSNumber numberWithLongLong:cid]];
                    totalLayer += dict_ll(d, "layer", 0);
                }
            }
        }
    } else {
        id shop = ant_query(1008, 11, "{}");
        if (!shop) { ant_log_line("[AUTO] NV%d khong doc duoc shop (1008,11)", tid); return; }
        BOOL shop119Open = NO;
        for (id d in all_dicts(shop)) {
            if (dict_ll(d, "id", 0) == 119 && dict_has(d, "itemDtos")) shop119Open = YES;
            long long row = dict_has(d, "shopItemId") ? dict_ll(d, "shopItemId", 0)
                                                      : dict_ll(d, "itemId", 0);
            if (row > 0 && dict_has(d, "count"))
                [bought setObject:[NSNumber numberWithLongLong:dict_ll(d, "count", 0)]
                           forKey:[NSNumber numberWithLongLong:row]];
        }
        if (!shop119Open && ![bought count])
            ant_log_line("[AUTO] NV%d canh bao: khong thay shop 119 trong (1008,11)", tid);
    }
    // speedup items first (dragon shop), then pick order
    NSMutableArray *ordered = [NSMutableArray array];
    for (int pass = 0; pass < 2; pass++) {
        for (id pick in picks) {
            int row = [[pick objectAtIndex:0] intValue];
            BOOL isSpeed = NO;
            for (int i = 0; i < catalogCount; i++)
                if (catalog[i].row == row) isSpeed = catalog[i].speedup;
            if ((pass == 0) == isSpeed) [ordered addObject:pick];
        }
    }
    for (id pick in ordered) {
        if (g_autoStop) break;
        int row = [[pick objectAtIndex:0] intValue];
        int want = [[pick objectAtIndex:1] intValue];
        const AntShopItem *item = NULL;
        for (int i = 0; i < catalogCount; i++)
            if (catalog[i].row == row) item = &catalog[i];
        if (!item) {
            ant_log_line("[AUTO] NV%d shop: row %d khong co trong catalog, bo qua", tid, row);
            continue;
        }
        if (kind == 0 && item->layer > 0 && totalLayer < item->layer) {
            ant_log_line("[AUTO] NV%d shop: row %d can tong tang %d (hien %lld), bo qua",
                         tid, row, item->layer, totalLayer);
            continue;
        }
        long long already = [[bought objectForKey:[NSNumber numberWithInt:row]] longLongValue];
        long long left = item->stock > 0 ? item->stock - already : want;
        if (left <= 0) {
            ant_log_line("[AUTO] NV%d shop: row %d het luot mua hom nay", tid, row);
            continue;
        }
        if (want > left) want = (int)left;
        char payload[256];
        int res;
        if (kind == 0) {
            snprintf(payload, sizeof(payload),
                     "{\"id\":%d,\"shopId\":%d,\"count\":%d}", row, row, want);
            res = ant_step(tid, 89, 8, payload);
        } else {
            snprintf(payload, sizeof(payload),
                     "{\"shopItemId\":%d,\"count\":%d}", row, want);
            res = ant_step(tid, 1008, 13, payload);
        }
        if (res != 0) {
            ant_log_line("[AUTO] NV%d shop: mua row %d loi result=%d, dung cac mon con lai",
                         tid, row, res);
            return;
        }
    }
}

// NV34 union shop default order
static void run_union_shop(int tid) {
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    int manual = ant_param_int(itemId, @"shop_item_id", 0);
    if (manual > 0) {
        char payload[128];
        snprintf(payload, sizeof(payload), "{\"id\":%d,\"count\":1}", manual);
        ant_step(tid, 100, 1, payload);
        return;
    }
    id resp = ant_query(100, 3, "{}");
    if (!resp) { ant_log_line("[AUTO] NV34 khong doc duoc (100,3)"); return; }
    NSDictionary *shops = nil;
    for (id d in all_dicts(resp)) {
        id us = dict_get(d, "unionShops");
        if ([us isKindOfClass:[NSDictionary class]]) shops = us;
    }
    if (!shops) { ant_log_line("[AUTO] NV34 khong thay unionShops"); return; }
    static const int order[5] = {23, 1, 2, 3, 4};
    for (int i = 0; i < 5; i++) {
        id entry = [shops objectForKey:[NSString stringWithFormat:@"%d", order[i]]];
        long long stock = [entry isKindOfClass:[NSDictionary class]]
                          ? dict_ll(entry, "count", 0) : 0;
        if (stock > 0) {
            char payload[128];
            snprintf(payload, sizeof(payload), "{\"id\":%d,\"count\":1}", order[i]);
            ant_step(tid, 100, 1, payload);
            return;
        }
    }
    ant_log_line("[AUTO] NV34 ca 5 mon mac dinh deu het kho, khong mua mon khac");
}

// NV24-27 world collect dispatch
static void run_world_collect(int tid, int remaining) {
    static const int resTypeOf[28] = {0};
    (void)resTypeOf;
    int resType = tid == 24 ? 1 : (tid == 25 ? 2 : (tid == 26 ? 4 : 5));
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    int startLevel = ant_param_int(itemId, @"res_level", 2);
    BOOL fast = ant_param_bool(itemId, @"fast_collect", NO);
    static const long long fullAmt[6][8] = {
        {0},{0,20000,40000,80000,135000,200000,280000,400000},
        {0,20000,40000,80000,135000,200000,280000,400000},{0},
        {0,4000,8000,16000,27000,40000,56000,80000},
        {0,1000,2000,4000,6750,10000,14000,20000}};
    static const int loadRatio[6] = {0,1,1,0,5,20};
    NSArray *outside = ant_armies_outside();
    if ((int)[outside count] >= 4) {
        ant_log_line("[AUTO] NV%d het hang cho hanh quan (%lu dao dang ngoai), bo qua",
                     tid, (unsigned long)[outside count]);
        return;
    }
    long long castleX = 0, castleY = 0;
    id posResp = ant_query(19, 28, "{}");
    castleX = dict_ll(walk_find(posResp, "castleX") ?
                      [NSDictionary dictionaryWithObject:walk_find(posResp, "castleX")
                                                  forKey:@"v"] : nil, "v", 0);
    castleY = dict_ll(walk_find(posResp, "castleY") ?
                      [NSDictionary dictionaryWithObject:walk_find(posResp, "castleY")
                                                  forKey:@"v"] : nil, "v", 0);
    static const int loadByTier[4][14] = {
        {10,12,14,16,18,18,20,22,24,26,28,30,34,42},
        {10,12,14,16,18,18,20,22,24,26,28,30,34,42},
        {8,8,10,12,12,14,14,16,16,18,20,22,25,28},
        {15,17,19,21,23,25,27,29,31,33,35,40,50,60}};
    for (int level = startLevel; level >= 1 && !g_autoStop; level--) {
        for (int fullPass = 0; fullPass < 2 && !g_autoStop; fullPass++) {
            char payload[256];
            snprintf(payload, sizeof(payload),
                     "{\"type\":1,\"baseId\":%d,\"fullRes\":%d}",
                     resType * 1000 + level, fullPass == 0 ? 1 : 0);
            id resp = ant_query(19, 24, payload);
            if (!resp || result_of(resp) != 0) continue;
            NSMutableArray *cells = [NSMutableArray array];
            for (id d in all_dicts(resp)) {
                if (dict_has(d, "elemId") && dict_has(d, "x") && dict_has(d, "y"))
                    [cells addObject:d];
            }
            [cells sortUsingComparator:^NSComparisonResult(id a, id b) {
                long long da = llabs(dict_ll(a, "x", 0) - castleX) +
                               llabs(dict_ll(a, "y", 0) - castleY);
                long long db = llabs(dict_ll(b, "x", 0) - castleX) +
                               llabs(dict_ll(b, "y", 0) - castleY);
                return da < db ? NSOrderedAscending : NSOrderedDescending;
            }];
            int tries = 0;
            for (id cell in cells) {
                if (tries >= 5 || g_autoStop) break;
                long long elemId = dict_ll(cell, "elemId", 0);
                id content = dict_get(cell, "content");
                long long owner = [content isKindOfClass:[NSDictionary class]]
                                  ? dict_ll(content, "playerId", 0) : 0;
                if (owner != 0) continue;
                tries++;
                // verify cell: amount + nobody marching to it
                char vp[256];
                long long k = (elemId / 1000) % 1000;
                snprintf(vp, sizeof(vp), "{\"resPointId\":%lld,\"k\":%lld}", elemId, k);
                id verify = ant_query(29, 5, vp);
                long long amount = dict_ll(walk_find(verify, "amount") ?
                    [NSDictionary dictionaryWithObject:walk_find(verify, "amount")
                                                forKey:@"v"] : nil, "v", -1);
                long long cellOwner = dict_ll(walk_find(verify, "playerId") ?
                    [NSDictionary dictionaryWithObject:walk_find(verify, "playerId")
                                                forKey:@"v"] : nil, "v", 0);
                if (cellOwner != 0) continue;
                if (amount >= 0 && amount < remaining) continue;
                snprintf(vp, sizeof(vp), "{\"resPointId\":%lld}", elemId);
                id marching = ant_query(29, 9, vp);
                id mContent = dict_get(marching, "content");
                if (mContent && ![mContent isKindOfClass:[NSNull class]] &&
                    (([mContent isKindOfClass:[NSArray class]] && [mContent count]) ||
                     ([mContent isKindOfClass:[NSDictionary class]] && [mContent count])))
                    continue;
                // troops: enough load in one trip, 3xxx -> 1xxx/2xxx, never 4xxx
                NSMutableDictionary *freeTroops = ant_free_troops();
                subtract_outside_troops(freeTroops, ant_armies_outside());
                long long needLoad = (amount > 0 && amount < remaining ? amount : remaining)
                                     * loadRatio[resType];
                if (fullPass == 0) {
                    long long fullLoad = fullAmt[resType][level] * loadRatio[resType];
                    if (fullLoad > needLoad) needLoad = fullLoad;
                    long long remLoad = (long long)remaining * loadRatio[resType];
                    if (needLoad > remLoad && remLoad > 0) needLoad = remLoad;
                }
                NSMutableDictionary *armys = [NSMutableDictionary dictionary];
                long long load = 0;
                static const int typeOrder[3] = {3, 1, 2};
                for (int ti = 0; ti < 3 && load < needLoad; ti++) {
                    for (int tier = 1; tier <= 14 && load < needLoad; tier++) {
                        int fid = typeOrder[ti] * 1000 + tier;
                        long long have = [[freeTroops objectForKey:
                            [NSNumber numberWithInt:fid]] longLongValue];
                        if (have <= 0) continue;
                        int per = loadByTier[typeOrder[ti] - 1][tier - 1];
                        long long take = (needLoad - load + per - 1) / per;
                        if (take > have) take = have;
                        [armys setObject:[NSNumber numberWithLongLong:take]
                                  forKey:[NSNumber numberWithInt:fid]];
                        load += take * per;
                    }
                }
                if (load < needLoad) {
                    ant_log_line("[AUTO] NV%d khong du linh tai (%lld/%lld), dung",
                                 tid, load, needLoad);
                    return;
                }
                NSMutableString *armyJson = [NSMutableString stringWithString:@"{"];
                BOOL first = YES;
                for (NSNumber *fid in [armys allKeys]) {
                    if (!first) [armyJson appendString:@","];
                    first = NO;
                    [armyJson appendFormat:@"\"%d\":%lld", [fid intValue],
                        [[armys objectForKey:fid] longLongValue]];
                }
                [armyJson appendString:@"}"];
                char dp[2048];
                snprintf(dp, sizeof(dp),
                    "{\"resPointId\":%lld,\"lord\":0,\"king\":0,\"heros\":[],"
                    "\"armys\":%s,\"plugins\":0,\"lineup\":0}",
                    elemId, [armyJson UTF8String]);
                int res = ant_step(tid, 29, 1, dp);
                if (res == 0) {
                    ant_log_line("[AUTO] NV%d da phai quan thu thap lv%d", tid, level);
                    if (fast) {
                        // poll until collect armies arrive, then talent if ready
                        for (int poll = 0; poll < 120 && !g_autoStop; poll++) {
                            BOOL allArrived = YES, anyCollect = NO;
                            for (id army in ant_armies_outside()) {
                                int biz = dict_int(army, "bizType", 0);
                                if (biz == 29001 || biz == 1222001) {
                                    anyCollect = YES;
                                    int st = dict_int(army, "status", 0);
                                    if (st != 29001 && st != 1222001) allArrived = NO;
                                }
                            }
                            if (anyCollect && allArrived) break;
                            if (!anyCollect) break;
                            for (int s = 0; s < 10 && !g_autoStop; s++) usleep(1000000);
                        }
                        id talent = ant_query(12, 1, "{}");
                        BOOL ready = NO;
                        for (id d in all_dicts(talent)) {
                            if (dict_int(d, "talentId", 0) == 2025 &&
                                dict_int(d, "level", 0) > 0) ready = YES;
                        }
                        long long cdEnd = dict_ll(walk_find(talent, "cdEndTime") ?
                            [NSDictionary dictionaryWithObject:walk_find(talent, "cdEndTime")
                                                        forKey:@"v"] : nil, "v", 0);
                        if (ready && (cdEnd == 0 || cdEnd <= (long long)time(NULL) * 1000 ||
                                      cdEnd <= (long long)time(NULL)))
                            ant_step(tid, 12, 16, "{}");
                        else
                            ant_log_line("[AUTO] NV%d Thien Phu thu thap chua san sang", tid);
                    }
                    return;
                }
                if (res == -27 || res == -22 || res == -55) {
                    ant_log_line("[AUTO] NV%d phai quan loi result=%d, dung", tid, res);
                    return;
                }
                // cell-specific error: try next candidate
            }
        }
    }
    ant_log_line("[AUTO] NV%d khong tim duoc o thu thap trong", tid);
}

// NV36 hunt predator
static void run_hunt(int tid, int remaining) {
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    int startLevel = ant_param_int(itemId, @"start_level", 50);
    int maxAttacks = ant_param_int(itemId, @"max_attacks", 5);
    BOOL useAll = [ant_param(itemId, @"hunt_mode", @"enough") isEqualToString:@"use_all"];
    NSArray *outside = ant_armies_outside();
    if ((int)[outside count] >= 3) {
        ant_log_line("[AUTO] NV36 hang cho hanh quan day, bo qua");
        return;
    }
    id presetResp = ant_query(51, 1, "{}");
    NSMutableArray *presets = [NSMutableArray array];
    for (id d in all_dicts(presetResp))
        if (dict_has(d, "pos") && dict_has(d, "armys")) [presets addObject:d];
    [presets sortUsingComparator:^NSComparisonResult(id a, id b) {
        int pa = dict_int(a, "pos", 0), pb = dict_int(b, "pos", 0);
        return pa < pb ? NSOrderedAscending : NSOrderedDescending;
    }];
    if (![presets count]) { ant_log_line("[AUTO] NV36 khong doc duoc preset (51,1)"); return; }
    id beatenResp = ant_query(55, 1, "{}");
    int maxBeaten = 0;
    id beatenContent = dict_get(beatenResp, "content");
    if ([beatenContent isKindOfClass:[NSNumber class]]) maxBeaten = [beatenContent intValue];
    int levelCap = maxBeaten > 0 ? maxBeaten + 1 : startLevel;
    int level = startLevel < levelCap ? startLevel : levelCap;
    long long castleX = 0, castleY = 0;
    id posResp = ant_query(19, 28, "{}");
    id cx = walk_find(posResp, "castleX"), cy = walk_find(posResp, "castleY");
    if (cx) castleX = [cx longLongValue];
    if (cy) castleY = [cy longLongValue];
    int attacks = 0, progress = task_goal(tid) - remaining;
    while (attacks < maxAttacks && !g_autoStop &&
           (useAll || progress < task_goal(tid))) {
        BOOL attacked = NO;
        for (int lvl = level; lvl >= 1 && lvl >= startLevel - 5 && !attacked && !g_autoStop; lvl--) {
            char payload[256];
            snprintf(payload, sizeof(payload), "{\"type\":10,\"baseId\":%d}", lvl);
            id resp = ant_query(19, 24, payload);
            NSMutableArray *targets = [NSMutableArray array];
            for (id d in all_dicts(resp))
                if (dict_has(d, "elemId") && dict_has(d, "x")) [targets addObject:d];
            [targets sortUsingComparator:^NSComparisonResult(id a, id b) {
                long long da = llabs(dict_ll(a, "x", 0) - castleX) +
                               llabs(dict_ll(a, "y", 0) - castleY);
                long long db = llabs(dict_ll(b, "x", 0) - castleX) +
                               llabs(dict_ll(b, "y", 0) - castleY);
                return da < db ? NSOrderedAscending : NSOrderedDescending;
            }];
            int tried = 0;
            for (id target in targets) {
                if (tried >= 3 || attacked || g_autoStop) break;
                tried++;
                long long elemId = dict_ll(target, "elemId", 0);
                for (id preset in presets) {
                    if (g_autoStop) break;
                    NSMutableArray *heroes = [NSMutableArray array];
                    id ph = dict_get(preset, "heros");
                    if ([ph isKindOfClass:[NSArray class]]) {
                        for (id h in ph) {
                            int v = [h isKindOfClass:[NSDictionary class]]
                                ? dict_int(h, "heroBaseId", dict_int(h, "id", 0))
                                : [h intValue];
                            if (v > 0) [heroes addObject:[NSNumber numberWithInt:v]];
                        }
                    }
                    id armys = dict_get(preset, "armys");
                    NSString *armyJson = @"{}";
                    if ([armys isKindOfClass:[NSDictionary class]]) {
                        NSData *data = [NSJSONSerialization dataWithJSONObject:armys
                                                                       options:0 error:NULL];
                        if (data) armyJson = [[NSString alloc] initWithData:data
                            encoding:NSUTF8StringEncoding];
                    }
                    int attackId = (!useAll && task_goal(tid) - progress <= 20) ? 1 : 1;
                    char ap[4096];
                    snprintf(ap, sizeof(ap),
                        "{\"id\":%lld,\"npcId\":%d,\"lord\":%d,\"king\":%d,"
                        "\"heros\":%s,\"armys\":%s,\"attackId\":%d,"
                        "\"armyTempId\":%d,\"lineup\":%d}",
                        elemId, lvl, dict_int(preset, "lord", 0),
                        dict_int(preset, "king", 0),
                        [heroes_json_array(heroes) UTF8String],
                        [armyJson UTF8String], attackId,
                        dict_int(preset, "pos", 1), dict_int(preset, "lineup", 0));
                    int res = ant_step(tid, 55, 3, ap);
                    if (res == 0) { attacked = YES; attacks++; break; }
                    // preset rejected (e.g. -83): try next preset on same target
                }
            }
            if (attacked) { level = lvl; break; }
        }
        if (!attacked) {
            ant_log_line("[AUTO] NV36 khong danh duoc quai nao, dung");
            return;
        }
        int score, castle, status[64], prog[64];
        if (ant_daily_state(&score, &castle, status, prog)) progress = prog[tid];
        if (!useAll && progress >= task_goal(tid)) break;
        if (attacks >= maxAttacks) break;
        // wait for hunt army to return before next attack (max 900s)
        for (int wait = 0; wait < 90 && !g_autoStop; wait++) {
            BOOL hunting = NO;
            for (id army in ant_armies_outside())
                if (dict_int(army, "bizType", 0) == 55001) hunting = YES;
            if (!hunting) break;
            for (int s = 0; s < 10 && !g_autoStop; s++) usleep(1000000);
        }
        if (ant_daily_state(&score, &castle, status, prog)) {
            if (prog[tid] == progress && level > 5) level -= 5; // likely lost
            progress = prog[tid];
        }
    }
    ant_log_line("[AUTO] NV36 da danh %d lan, tien do %d/%d",
                 attacks, progress, task_goal(tid));
}

// NV32 hero duel (act 8004), free turns only
static void run_hero_duel(int tid, int remaining) {
    ant_query(1009, 9, "{}");
    id resp = ant_query(1009, 1, "{\"actId\":8004}");
    if (!resp) { ant_log_line("[AUTO] NV32 khong doc duoc (1009,1)"); return; }
    int freeCount = dict_int(walk_find(resp, "freeCount") ?
        [NSDictionary dictionaryWithObject:walk_find(resp, "freeCount") forKey:@"v"] : nil,
        "v", 0);
    NSMutableArray *heroes = [NSMutableArray array];
    id heroList = walk_find(resp, "heroList");
    if ([heroList isKindOfClass:[NSArray class]]) {
        for (id h in heroList) {
            int v = [h isKindOfClass:[NSDictionary class]]
                    ? dict_int(h, "heroBaseId", dict_int(h, "id", 0)) : [h intValue];
            if (v > 0) [heroes addObject:[NSNumber numberWithInt:v]];
        }
    }
    if (![heroes count]) {
        heroes = ant_top_heroes(5, nil);
        if ([heroes count]) {
            char payload[512];
            snprintf(payload, sizeof(payload), "{\"actId\":8004,\"heros\":\"%s\"}",
                     [heroes_underscore(heroes, YES) UTF8String]);
            if (ant_step(tid, 1009, 31, payload) != 0) {
                ant_log_line("[AUTO] NV32 luu doi hinh bi tu choi, dung");
                return;
            }
        }
    }
    if (![heroes count]) { ant_log_line("[AUTO] NV32 khong co doi hinh"); return; }
    NSString *heroStr = heroes_underscore(heroes, YES);
    int want = remaining < freeCount ? remaining : freeCount;
    NSMutableSet *fought = [NSMutableSet set];
    for (int battle = 0; battle < want && !g_autoStop; battle++) {
        id match = ant_query(1009, 3, "{\"actId\":8004}");
        if (!match) break;
        id fc = walk_find(match, "freeCount");
        if (fc && [fc intValue] <= 0) break;
        id best = nil; long long bestAbility = 0;
        for (id d in all_dicts(match)) {
            if (!dict_has(d, "playerId") || !dict_has(d, "ability")) continue;
            NSNumber *pid = [NSNumber numberWithLongLong:dict_ll(d, "playerId", 0)];
            if ([fought containsObject:pid]) continue;
            long long ability = dict_ll(d, "ability", 0);
            if (!best || ability < bestAbility) { best = d; bestAbility = ability; }
        }
        if (!best) { ant_log_line("[AUTO] NV32 khong co doi thu"); break; }
        long long opponent = dict_ll(best, "playerId", 0);
        [fought addObject:[NSNumber numberWithLongLong:opponent]];
        char payload[1024];
        snprintf(payload, sizeof(payload),
                 "{\"actId\":8004,\"heros\":\"%s\",\"defendPlayerId\":%lld}",
                 [heroStr UTF8String], opponent);
        if (ant_step(tid, 1009, 32, payload) != 0) break;
        ant_query(1009, 1, "{\"actId\":8004}");
    }
    // rewards
    id after = ant_query(1009, 1, "{\"actId\":8004}");
    int receiveType = dict_int(walk_find(after, "receiveType") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "receiveType") forKey:@"v"] : nil,
        "v", -1);
    int dailyRank = dict_int(walk_find(after, "dailyRank") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "dailyRank") forKey:@"v"] : nil,
        "v", 0);
    if (receiveType == 0 && dailyRank > 0)
        ant_step(tid, 1009, 10, "{\"actId\":8004}");
    int useCount = dict_int(walk_find(after, "useCount") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "useCount") forKey:@"v"] : nil,
        "v", 0);
    NSMutableSet *claimed = [NSMutableSet set];
    id dailyRewards = walk_find(after, "dailyRewards");
    if ([dailyRewards isKindOfClass:[NSArray class]])
        for (id r in dailyRewards) [claimed addObject:[NSNumber numberWithInt:[r intValue]]];
    static const int milestones[10][2] = {{59,2},{60,4},{61,6},{62,8},{63,10},
                                          {64,12},{65,14},{66,16},{67,18},{68,20}};
    NSMutableString *ids = [NSMutableString string];
    for (int i = 0; i < 10; i++) {
        if (useCount >= milestones[i][1] &&
            ![claimed containsObject:[NSNumber numberWithInt:milestones[i][0]]]) {
            if ([ids length]) [ids appendString:@","];
            [ids appendFormat:@"%d", milestones[i][0]];
        }
    }
    if ([ids length]) {
        char payload[512];
        snprintf(payload, sizeof(payload), "{\"actId\":8004,\"rewardIds\":[%s]}",
                 [ids UTF8String]);
        ant_step(tid, 1009, 34, payload);
    }
}

// NV40 arena war, free turns, capped at task remaining (Headless plays all
// free turns; iOS caps at the daily goal and logs the difference).
static void run_arena_war(int tid, int remaining) {
    id actResp = ant_query(1504, 1, "{}");
    int actId = dict_int(walk_find(actResp, "actId") ?
        [NSDictionary dictionaryWithObject:walk_find(actResp, "actId") forKey:@"v"] : nil,
        "v", 1001);
    if (actId <= 0) actId = 1001;
    char payload[4096];
    snprintf(payload, sizeof(payload), "{\"actId\":%d}", actId);
    id resp = ant_query(1504, 2, payload);
    if (!resp) { ant_log_line("[AUTO] NV40 khong doc duoc (1504,2)"); return; }
    int freeCount = dict_int(walk_find(resp, "freeCount") ?
        [NSDictionary dictionaryWithObject:walk_find(resp, "freeCount") forKey:@"v"] : nil,
        "v", 0);
    NSString *heroStr = nil;
    id herosVal = walk_find(resp, "heros");
    if ([herosVal isKindOfClass:[NSString class]] && [herosVal length]) heroStr = herosVal;
    NSString *armyJson = nil;
    long long armyTotal = 0;
    for (id d in all_dicts(resp)) {
        id armys = dict_get(d, "armys");
        if ([armys isKindOfClass:[NSDictionary class]] && [armys count]) {
            NSData *data = [NSJSONSerialization dataWithJSONObject:armys options:0 error:NULL];
            if (data) armyJson = [[NSString alloc] initWithData:data
                                                       encoding:NSUTF8StringEncoding];
            for (id v in [armys allValues]) armyTotal += [v longLongValue];
            break;
        }
    }
    int lineup = dict_int(walk_find(resp, "lineup") ?
        [NSDictionary dictionaryWithObject:walk_find(resp, "lineup") forKey:@"v"] : nil,
        "v", 0);
    if (!heroStr || !armyJson) {
        long long soldierCount = dict_ll(walk_find(resp, "slgSoldierCount") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "slgSoldierCount")
                                        forKey:@"v"] : nil, "v", 0);
        NSMutableArray *heroes = ant_top_heroes(5, nil);
        if (![heroes count] || soldierCount <= 0) {
            ant_log_line("[AUTO] NV40 chua co doi hinh, hay xep doi trong game 1 lan");
            return;
        }
        heroStr = heroes_underscore(heroes, NO);
        NSMutableDictionary *freeTroops = ant_free_troops();
        long long perType[4] = {0,0,0,0};
        for (NSNumber *fid in [freeTroops allKeys]) {
            int type = [fid intValue] / 1000;
            if (type >= 1 && type <= 3)
                perType[type] += [[freeTroops objectForKey:fid] longLongValue];
        }
        NSMutableString *aj = [NSMutableString stringWithString:@"{"];
        BOOL first = YES;
        for (int type = 1; type <= 3; type++) {
            long long n = soldierCount / 3;
            if (n > perType[type]) n = perType[type];
            if (n <= 0) continue;
            if (!first) [aj appendString:@","];
            first = NO;
            [aj appendFormat:@"\"%d\":%lld", type, n];
            armyTotal += n;
        }
        [aj appendString:@"}"];
        armyJson = aj;
        snprintf(payload, sizeof(payload),
                 "{\"actId\":%d,\"heros\":\"%s\",\"armys\":%s,\"lineup\":0}",
                 actId, [heroStr UTF8String], [armyJson UTF8String]);
        if (ant_step(tid, 1504, 9, payload) != 0) {
            ant_log_line("[AUTO] NV40 luu doi hinh bi tu choi, dung");
            return;
        }
    }
    if (armyTotal > 553800) armyJson = @"{\"1\":553800}";
    int want = remaining < freeCount ? remaining : freeCount;
    NSMutableSet *fought = [NSMutableSet set];
    for (int battle = 0; battle < want && !g_autoStop; battle++) {
        snprintf(payload, sizeof(payload), "{\"actId\":%d}", actId);
        id match = ant_query(1504, 3, payload);
        if (!match) break;
        id fc = walk_find(match, "freeCount");
        if (fc && [fc intValue] <= 0) break;
        id best = nil; long long bestSoldiers = 0;
        for (id d in all_dicts(match)) {
            if (!dict_has(d, "rank") || !dict_has(d, "slgSoldierCount")) continue;
            NSNumber *rank = [NSNumber numberWithInt:dict_int(d, "rank", 0)];
            if ([fought containsObject:rank]) continue;
            long long soldiers = dict_ll(d, "slgSoldierCount", 0);
            if (!best || soldiers < bestSoldiers) { best = d; bestSoldiers = soldiers; }
        }
        if (!best) { ant_log_line("[AUTO] NV40 khong co doi thu"); break; }
        int rank = dict_int(best, "rank", 0);
        [fought addObject:[NSNumber numberWithInt:rank]];
        snprintf(payload, sizeof(payload),
                 "{\"actId\":%d,\"heros\":\"%s\",\"armys\":%s,\"rank\":%d,"
                 "\"lineup\":%d,\"reported\":true}",
                 actId, [heroStr UTF8String], [armyJson UTF8String], rank, lineup);
        if (ant_step(tid, 1504, 10, payload) != 0) break;
    }
    // rewards: challenge milestones + daily rank (rank-shop table not ported)
    snprintf(payload, sizeof(payload), "{\"actId\":%d}", actId);
    id after = ant_query(1504, 2, payload);
    int useCount = dict_int(walk_find(after, "useCount") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "useCount") forKey:@"v"] : nil,
        "v", 0);
    NSMutableSet *claimed = [NSMutableSet set];
    id dailyRewards = walk_find(after, "dailyRewards");
    if ([dailyRewards isKindOfClass:[NSArray class]])
        for (id r in dailyRewards) [claimed addObject:[NSNumber numberWithInt:[r intValue]]];
    static const int milestones[11][2] = {{1,1},{2,2},{3,4},{4,6},{5,8},{6,10},
                                          {7,12},{8,14},{9,16},{10,18},{11,20}};
    NSMutableString *ids = [NSMutableString string];
    if (actId == 1001) {
        for (int i = 0; i < 11; i++) {
            if (useCount >= milestones[i][1] &&
                ![claimed containsObject:[NSNumber numberWithInt:milestones[i][0]]]) {
                if ([ids length]) [ids appendString:@","];
                [ids appendFormat:@"%d", milestones[i][0]];
            }
        }
    }
    if ([ids length]) {
        snprintf(payload, sizeof(payload), "{\"actId\":%d,\"rewardIds\":[%s]}",
                 actId, [ids UTF8String]);
        ant_step(tid, 1504, 6, payload);
    }
    int receiveType = dict_int(walk_find(after, "receiveType") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "receiveType") forKey:@"v"] : nil,
        "v", -1);
    int dailyRank = dict_int(walk_find(after, "dailyRank") ?
        [NSDictionary dictionaryWithObject:walk_find(after, "dailyRank") forKey:@"v"] : nil,
        "v", 0);
    if (receiveType == 0 && dailyRank > 0) {
        snprintf(payload, sizeof(payload), "{\"actId\":%d}", actId);
        ant_step(tid, 1504, 14, payload);
    }
}

// NV39 mission attack
static void run_mission(int tid) {
    id resp = ant_query(1520, 1, "{}");
    id cur = walk_find(resp, "curPassId");
    if (!cur) { ant_log_line("[AUTO] NV39 khong doc duoc curPassId"); return; }
    NSMutableArray *heroes = ant_top_heroes(5, nil);
    if (![heroes count]) { ant_log_line("[AUTO] NV39 khong co doi hinh"); return; }
    char payload[1024];
    snprintf(payload, sizeof(payload), "{\"missionId\":%d,\"heros\":\"%s\"}",
             [cur intValue] + 1, [heroes_underscore(heroes, YES) UTF8String]);
    ant_step(tid, 1520, 2, payload);
    id daily = walk_find(resp, "dailyPassId");
    id reward = walk_find(resp, "rewardPassId");
    if (daily && reward && [daily intValue] < [reward intValue])
        ant_step(tid, 1520, 3, "{}");
}

// NV42 / adventure_auto socket loop; returns simulations done
static int run_adventure_loop(int tid, int maxRounds) {
    static const int type1[] = {1,7,13,19,25};
    static const int type2[] = {2,3,4,8,9,10,14,15,16,20,21,22,26,27,28};
    static const int type11[] = {5,11,17,23,29};
    static const int type4[] = {6,12,18,24,30};
    ant_query(1238, 1, "{}");
    NSString *heroStr = nil;
    int done = 0;
    for (int round = 0; round < maxRounds && !g_autoStop; round++) {
        int res = -999;
        id resp = ant_step_resp(tid, 1238, 2, "{}", &res);
        if (res != 0) {
            ant_log_line("[AUTO] NV%d ren luyen dung: result=%d (het the luc?)", tid, res);
            break;
        }
        id eventIdVal = walk_find(resp, "eventId");
        if (!eventIdVal) { ant_log_line("[AUTO] NV%d khong co eventId, dung", tid); break; }
        int eventId = [eventIdVal intValue];
        int type = 0;
        for (unsigned i = 0; i < sizeof(type1)/sizeof(int); i++) if (type1[i] == eventId) type = 1;
        for (unsigned i = 0; i < sizeof(type2)/sizeof(int); i++) if (type2[i] == eventId) type = 2;
        for (unsigned i = 0; i < sizeof(type11)/sizeof(int); i++) if (type11[i] == eventId) type = 11;
        for (unsigned i = 0; i < sizeof(type4)/sizeof(int); i++) if (type4[i] == eventId) type = 4;
        if (eventId >= 501 && eventId <= 505) type = 5;
        if (type == 5) {
            ant_log_line("[AUTO] NV%d gap mini-game %d: can UI game, dung sach", tid, eventId);
            break;
        }
        if (type == 0) {
            ant_log_line("[AUTO] NV%d eventId la %d, dung", tid, eventId);
            break;
        }
        if (type == 11) {
            if (!heroStr) {
                NSMutableArray *heroes = ant_top_heroes(5, nil);
                heroStr = heroes_underscore(heroes, YES);
            }
            char payload[512];
            snprintf(payload, sizeof(payload), "{\"heros\":\"%s\"}", [heroStr UTF8String]);
            if (ant_step(tid, 1238, 11, payload) != 0) break;
        } else if (type == 4) {
            for (int i = 0; i < 2; i++)
                if (ant_step(tid, 1238, 3, "{}") != 0) break;
            ant_step(tid, 1238, 4, "{}");
        }
        done++;
    }
    return done;
}

// ---- daily dispatch ----
// ---- Lua UI snippets: verbatim from PC top-level lua_send.py /
// daily_tasks.py builders (result-string contracts unchanged).
// Only parameter interpolation differs (NSString format).

static NSString *const kSnipBack =
    @"WinsOpenManager.hasBackUIWinList = false; local _ok, _err = pcall(function() WinsOpenManager:BackUIWinList() end); return 'BACK ok=' .. tostring(_ok) .. ' handled=' .. "
    @"tostring(WinsOpenManager.hasBackUIWinList)";

static NSString *const kSnipDailyBoxes =
    @"local d = ActiveRewardData and ActiveRewardData.ActiveRewardDto; if not d then return 'NO_DTO' end; local out = {'score=' .. tostring(d.score)}; local bl = "
    @"ActiveRewardData:GetBoxDataList(1); local function _box(i, b) out[#out+1] = 'BOX|' .. tostring(i) .. '|' .. tostring(b.id) .. '|' .. tostring(b.score) .. '|' .. "
    @"tostring(ActiveRewardData:IsBoxCanReceive(1, b)) .. '|' .. tostring(ActiveRewardData:IsBoxReceived(1, b.id)) end; if bl ~= nil and bl.length ~= nil and bl.GetItem ~= nil then for i "
    @"= 0, bl.length - 1 do _box(i, bl:GetItem(i)) end elseif type(bl) == 'table' then local _i = 0; for _, b in pairs(bl) do if type(b) == 'table' and b.id ~= nil then _box(_i, b); _i = "
    @"_i + 1 end end end; local fin, rew, fin_score = 0, 0, 0; local tl = ActiveRewardData.TaskList; if tl then for _, t in pairs(tl) do if t.taskStatus == 3 then fin = fin + 1; local "
    @"ok_lo, lo = pcall(function() return BaseDataManager:getSingleBaseDataByAttr('ActiveRewardTask', {id=t.taskId}) end); if ok_lo and lo and tonumber(lo.score) then fin_score = "
    @"fin_score + tonumber(lo.score) end elseif t.taskStatus == 4 then rew = rew + 1 end end end; out[#out+1] = 'finished=' .. fin; out[#out+1] = 'finished_score=' .. fin_score; "
    @"out[#out+1] = 'rewarded=' .. rew; return table.concat(out, '\\n')";

static NSString *const kSnipDailyCanReceive =
    @"local w = GameObject.Find('UI Root/Layer_UI/TaskPanel(Clone)'); if w == nil or w.activeInHierarchy ~= true then return 'NO_PANEL' end; local grid = "
    @"w.transform:Find('PanelAnchor/TabContents/PersonalActiveRewardSubPanel/mid/ScrollView/Anchor/GridList'); if grid == nil then return 'NO_GRID' end; local found = nil; local function "
    @"walk(tr) if found ~= nil then return end; if tr.name == 'btnCanReceive' and tr.gameObject.activeInHierarchy == true then found = tr.gameObject; return end; for i = 0, tr.childCount "
    @"- 1 do walk(tr:GetChild(i)) end end; walk(grid); if found == nil then return 'NO_CAN_RECEIVE' end; found:SendMessage('OnClick'); return 'CLICKED_CAN_RECEIVE'";

static NSString *const kSnipDailyClose =
    @"local w = GameObject.Find('UI Root/Layer_UI/TaskPanel(Clone)'); if w == nil then return 'NO_PANEL' end; local b = w.transform:Find('PanelAnchor/CommomBg/btnBack'); if b == nil then "
    @"return 'NO_BTN' end; b.gameObject:SendMessage('OnClick'); return 'CLICKED_BACK'";

static NSString *const kSnipDailyPersonal =
    @"local w = GameObject.Find('UI Root/Layer_UI/TaskPanel(Clone)'); if w == nil or w.activeInHierarchy ~= true then return 'NO_PANEL' end; local p = "
    @"w.transform:Find('PanelAnchor/TabContents/PersonalActiveRewardSubPanel'); if p ~= nil and p.gameObject.activeInHierarchy == true then return 'PERSONAL' end; return 'OTHER_TAB'";

static NSString *const kSnipDailyPersonalBtn =
    @"local w = GameObject.Find('UI Root/Layer_UI/TaskPanel(Clone)'); if w == nil or w.activeInHierarchy ~= true then return 'NO_PANEL' end; local b = "
    @"w.transform:Find('PanelAnchor/TabBtns/ToggleGroup/PersonalBtn'); if b == nil or b.gameObject.activeInHierarchy ~= true then return 'NO_PERSONALBTN' end; "
    @"b.gameObject:SendMessage('OnClick'); return 'CLICKED_PERSONALBTN'";

static NSString *const kSnipDailyTaskBtn =
    @"local b = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/Grid/TaskBtn'); if b == nil or b.activeInHierarchy ~= true then return 'NO_TASKBTN' "
    @"end; b:SendMessage('OnClick'); return 'CLICKED_TASKBTN'";

static NSString *const kSnipFlowerClick =
    @"local w = GameObject.Find('UI Root/Layer_UI/WaterFlowerWin(Clone)'); if w == nil or w.activeInHierarchy ~= true then return 'NO_WIN' end; local btn = "
    @"w.transform:Find('Anchor/GetFlowerBtn'); if btn == nil or btn.gameObject.activeInHierarchy ~= true then return 'NO_BTN' end; local d = WaterFlowerData and WaterFlowerData.selfInfo "
    @"or nil; local st = (d ~= nil and d.status ~= nil) and tonumber(d.status) or nil; local sp = btn.gameObject:GetComponent('UISprite'); local sp_name = sp and tostring(sp.spriteName "
    @"or '') or ''; local sp_low = string.lower(sp_name); local col_ok = true; if sp ~= nil and sp.color ~= nil then   col_ok = (tonumber(sp.color.r or 1) >= 0.7 and tonumber(sp.color.g "
    @"or 1) >= 0.7) end; local not_gray = (not sp_low:find('hui')) and (not sp_low:find('gray')) and (not sp_low:find('grey')); if st ~= 1 or not col_ok or not not_gray then   return "
    @"'NOT_READY|sp=' .. sp_name .. '|st=' .. tostring(st) end; local ok, err = pcall(function() btn.gameObject:SendMessage('OnClick') end); if not ok then return 'FAIL|err=' .. "
    @"tostring(err) end; return 'HARVESTED_BTN|sp=' .. sp_name .. '|st=' .. tostring(st)";

static NSString *const kSnipFlowerState =
    @"local _d = WaterFlowerData and WaterFlowerData.selfInfo or nil; if _d == nil or _d.status == nil then return 'FLOWER_STATE no-info' end; return 'FLOWER_STATE ok status=' .. "
    @"tostring(tonumber(_d.status) or 0) .. ' count=' .. tostring(tonumber(_d.count) or 0) .. ' level=' .. tostring(tonumber(_d.level) or 0)";

static NSString *const kSnipGainBubble =
    @"--OTHERD action=gain_bubble \nlocal _gain = {}; for _k, _v in pairs(GainData and GainData.allResourceInfoList or {}) do _gain[tostring(_v.id or _k)] = true end; local _found = nil; "
    @"local _status = nil; for _i, _b in ipairs(BuildingData and BuildingData.BuildingInfo or {}) do if _found == nil and _gain[tostring(_b.id)] and _b.positionId then local _go = "
    @"BuildController.GetBuildingPositionGameObject(_b.positionId); if _go then local function _w(_tr) if _found ~= nil then return end; local _c = _tr.gameObject:GetComponent(LuaItems); "
    @"local _lt = _c and _c.luaTable; if _lt and type(_lt.OnMouseClick) == 'function' and type(_lt.currStatus) == 'string' and string.sub(_lt.currStatus, 1, 9) == 'resource_' and "
    @"_tr.gameObject.activeInHierarchy == true then _found = _lt; _status = _lt.currStatus; return end; for _j = 0, _tr.childCount - 1 do _w(_tr:GetChild(_j)) end end; _w(_go.transform) "
    @"end end end; if _found == nil then return 'OTHERD_PRESS no-item' end; local _ok, _err = pcall(function() _found:OnMouseClick(nil) end); if not _ok then return 'OTHERD_PRESS fail "
    @"err=' .. tostring(_err) end; return 'OTHERD_PRESS ok bubble=' .. tostring(_status)";

static NSString *const kSnipGainState =
    @"local _now = (ServerTimeManager and ServerTimeManager.instance and tonumber(ServerTimeManager.instance.curTime)) or 0; local _vals = {}; local _tot = 0; local _pop = 0; local "
    @"_poptot = 0; local _below = 0; for _k, _v in pairs((GainData and GainData.allResourceInfoList) or {}) do local _val = 0; pcall(function() _val = GainData:GetCurrHasPopValue(_v.id "
    @"or _k) end); _val = tonumber(_val) or 0; if _val > 0 then _tot = _tot + _val; local _can = false; pcall(function() _can = GainData:CheckResCanPopTip(_v.id or _k) end); if _can == "
    @"true then _pop = _pop + 1; _poptot = _poptot + _val else _below = _below + 1 end; _vals[#_vals + 1] = tostring(_v.id or _k) .. ':' .. tostring(_val) .. ':' .. tostring(_can == true "
    @"and 1 or 0) end end; return 'OTHER_STATE kind=d_gain now=' .. tostring(_now) .. ' count=' .. tostring(#_vals) .. ' pop=' .. tostring(_pop) .. ' poptotal=' .. tostring(_poptot) .. ' "
    @"below=' .. tostring(_below) .. ' total=' .. tostring(_tot) .. ' values=' .. table.concat(_vals, ',')";

static NSString *const kSnipGotoCity =
    @"GameLevelManager:LoadLevel(SceneName.CITY_SCENE,nil,nil,false,nil,nil); return 'NAV_GOTO_CITY sent'";

static NSString *const kSnipMainCheck =
    @"local city = false; pcall(function() city = (GameLevelManager ~= nil and SceneName ~= nil and GameLevelManager.curScene == SceneName.CITY_SCENE) end); "
    @"local ok, res = pcall(function() local mp = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)'); local menu = (mp ~= nil and mp.activeSelf == true); "
    @"local function _active_kids(path, skip_set) local g = GameObject.Find(path); if g == nil then return '' end; local tr = g.transform; local names = {}; "
    @"for i = 0, tr.childCount - 1 do local c = tr:GetChild(i); if c ~= nil and c.gameObject.activeSelf and not (skip_set and skip_set[tostring(c.name)]) then "
    @"names[#names + 1] = tostring(c.name) end end; return table.concat(names, ',') end; "
    @"return 'MAIN_CHECK city=' .. tostring(city) .. ' menu=' .. tostring(menu) .. ' ui=' .. _active_kids('UI Root/Layer_UI', nil) .. ' top=' .. "
    @"_active_kids('UI Root/Layer_TOP_UI', nil) .. ' scene=' .. _active_kids('UI Root/Layer_SCENE', nil) .. ' tips=' .. "
    @"_active_kids('UI Root/Layer_TIPS', {['UIFlyWordPanel(Clone)']=true, ['ActStageTipsWin(Clone)']=true}) .. ' effect=' .. "
    @"_active_kids('UI Root/Layer_EFFECT', {['FlyRewardWin(Clone)']=true, ['RollNoticePanel(Clone)']=true}) end); "
    @"if ok and res then return res end; return 'MAIN_CHECK city=' .. tostring(city) .. ' menu=false ui=unknown top= scene= tips= effect='";

// Absolute UI safety snapshot: active panels in every layer, read-only.
// Checked immediately before and after every Lua press step. A paid-shop
// panel (GiftWin = "Shop Voucher" live) must never receive another press.
static NSString *const kSnipUiSnapshot =
    @"local city=false; pcall(function() city=(GameLevelManager~=nil and SceneName~=nil and GameLevelManager.curScene==SceneName.CITY_SCENE) end); "
    @"local ok,res=pcall(function() local mp=GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)'); local menu=(mp~=nil and mp.activeSelf==true); "
    @"local function kids(path) local g=GameObject.Find(path); if g==nil then return '' end; local tr=g.transform; local names={}; "
    @"for i=0,tr.childCount-1 do local c=tr:GetChild(i); if c~=nil and c.gameObject.activeSelf then names[#names+1]=tostring(c.name) end end; "
    @"return table.concat(names,',') end; return 'UI_SNAP city='..tostring(city)..' menu='..tostring(menu)..' ui='..kids('UI Root/Layer_UI')..' top='.."
    @"kids('UI Root/Layer_TOP_UI')..' scene='..kids('UI Root/Layer_SCENE')..' tips='..kids('UI Root/Layer_TIPS')..' effect='..kids('UI Root/Layer_EFFECT') end); "
    @"if ok and res then return res end; return 'UI_SNAP city='..tostring(city)..' menu=false ui=unknown top= scene= tips= effect='";

static NSString *const kSnipNavScene =
    @"local city = false; pcall(function() city = (GameLevelManager ~= nil and SceneName ~= nil and GameLevelManager.curScene == SceneName.CITY_SCENE) end); "
    @"return 'NAV_SCENE city=' .. tostring(city)";

static NSString *const kSnipPubRoom =
    @"local _r = GameObject.Find('UI Root/Layer_UI/PubMainView(Clone)') local _exists = (_r ~= nil) local _room = (_r ~= nil and _r.activeInHierarchy == true) local _ov = {} for _, ln in "
    @"ipairs({'UI Root/Layer_TOP_UI', 'UI Root/Layer_UI', 'UI Root/Layer_SCENE', 'UI Root/Layer_TIPS'}) do   local lay = GameObject.Find(ln)   if lay and lay.transform then     for i = "
    @"0, lay.transform.childCount - 1 do       local c = lay.transform:GetChild(i).gameObject       if c and c.activeSelf and c.name ~= 'PubMainView(Clone)'          and c.name ~= "
    @"'UIFlyWordPanel(Clone)' and c.name ~= 'ActStageTipsWin(Clone)'          and c.name ~= 'MainPanel(Clone)' then         table.insert(_ov, tostring(c.name))       end     end   end "
    @"end return 'PUB_ROOM exists=' .. tostring(_exists) .. ' room=' .. tostring(_room) .. ' overlays=' .. table.concat(_ov, ',')";

static NSString *const kSnipQuizOk =
    @"local _w = GameObject.Find('UI Root/Layer_UI/OnlineGiftFAQWin(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'QUIZ_OK no-win' end; local function _find_k(_t, _n) if "
    @"_t.name == _n then return _t end; for _i = 0, _t.childCount - 1 do local _r = _find_k(_t:GetChild(_i), _n); if _r ~= nil then return _r end end; return nil end; local _btn = "
    @"_find_k(_w.transform, 'BtnOk'); if _btn == nil or not _btn.gameObject.activeInHierarchy then return 'QUIZ_OK no-btn' end; local _ok, _err = pcall(function() "
    @"_btn.gameObject:SendMessage('OnClick') end); if not _ok then return 'QUIZ_OK fail err=' .. tostring(_err) end; return 'QUIZ_OK ok via=BtnOk'";

static NSString *const kSnipQuizQuestion =
    @"local _d = OnlineGiftData.playerAnswerInfoDto; if _d == nil then return 'QUIZ_Q no-info' end; return 'QUIZ_Q ok subjectId=' .. tostring(_d.subjectId) .. ' nextTime=' .. "
    @"tostring(_d.nextTime)";

static NSString *const kSnipUnionGiftClaim =
    @"local _g = GameObject.Find('UI Root/Layer_UI/UnionGift(Clone)'); if _g == nil or _g.activeInHierarchy ~= true then return 'UNION_CLAIM no-panel' end; local _found = nil; local "
    @"_fname = nil; local function _walk(_tr, _in_grid) if _found ~= nil then return end; local _grid = _in_grid or _tr.name == 'GridList'; if _grid and (_tr.name == 'BtnOpen' or "
    @"_tr.name == 'BtnReceive') and _tr.gameObject.activeInHierarchy == true then _found = _tr.gameObject; _fname = _tr.name; return end; for _i = 0, _tr.childCount - 1 do "
    @"_walk(_tr:GetChild(_i), _grid) end end; _walk(_g.transform, false); if _found == nil then return 'UNION_CLAIM none' end; local _ok, _err = pcall(function() "
    @"_found:SendMessage('OnClick') end); if not _ok then return 'UNION_CLAIM fail err=' .. tostring(_err) end; return 'UNION_CLAIM ok btn=' .. tostring(_fname)";

static NSString *const kSnipUnionGiftEntry =
    @"local _g = GameObject.Find('UI Root/Layer_UI/UnionMain(Clone)'); if _g == nil or _g.activeInHierarchy ~= true then return 'UNION_GIFT_ENTRY no-panel' end; local _found = nil; local "
    @"function _walk(_tr) if _found ~= nil then return end; if _tr.name == 'ImgType' and _tr.gameObject.activeInHierarchy == true then local _sp = _tr.gameObject:GetComponent(UISprite); "
    @"if _sp ~= nil and tostring(_sp.spriteName) == 'pic_lianmengliwu' then local _p = _tr.parent; while _p ~= nil and _p ~= _g.transform do local _bg = _p:Find('Bg'); if _bg ~= nil and "
    @"_bg.gameObject.activeInHierarchy == true then _found = _bg.gameObject; return end; _p = _p.parent end end end; for _i = 0, _tr.childCount - 1 do _walk(_tr:GetChild(_i)) end end; "
    @"_walk(_g.transform); if _found == nil then return 'UNION_GIFT_ENTRY not-found' end; local _ok, _err = pcall(function() _found:SendMessage('OnClick') end); if not _ok then return "
    @"'UNION_GIFT_ENTRY fail err=' .. tostring(_err) end; return 'UNION_GIFT_ENTRY ok icon=pic_lianmengliwu'";

static NSString *const kSnipUnionGiftState =
    @"local _unrec = 0; local _tot = 0; local _del = 0; local _now = (ServerTimeManager and ServerTimeManager.instance and tonumber(ServerTimeManager.instance.curTime)) or 0; if "
    @"UnionGiftData and type(UnionGiftData.dataInfo) == 'table' then for _k, _v in pairs(UnionGiftData.dataInfo) do if type(_v) == 'table' then _tot = _tot + 1; local _st = "
    @"tonumber(_v.status); if _st ~= 1 and (tonumber(_v.endTime) or 0) > _now then _unrec = _unrec + 1 end; if _st == 1 or (tonumber(_v.endTime) or 0) < _now then _del = _del + 1 end end "
    @"end end; return 'OTHER_STATE kind=union_gift tot=' .. tostring(_tot) .. ' unrec=' .. tostring(_unrec) .. ' canDelete=' .. tostring(_del)";

static NSString *const kSnipUnionHelpPress =
    @"local _w = GameObject.Find('UI Root/Layer_UI/UnionHelpBuilding(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'UNION_HELP no-win' end; local _n = 0; local _l = "
    @"UnionHelpData and UnionHelpData:GetUnionHelpDtos() or nil; if _l ~= nil then for _k, _v in pairs(_l) do _n = _n + 1 end end; local _kh = UnionHelpData and "
    @"UnionHelpData:GetDragonKingHelpDtos() or nil; if _kh ~= nil then for _k, _v in pairs(_kh) do _n = _n + 1 end end; if _n <= 0 then return 'UNION_HELP no-help helps=0' end; local "
    @"function _find_h(_t, _n) if _t.name == _n then return _t end; for _i = 0, _t.childCount - 1 do local _r = _find_h(_t:GetChild(_i), _n); if _r ~= nil then return _r end end; return "
    @"nil end; local _btn = _find_h(_w.transform, 'BtnHelpAll'); if _btn == nil or not _btn.gameObject.activeInHierarchy then return 'UNION_HELP no-btn helps=' .. _n end; local _ok, _err "
    @"= pcall(function() _btn.gameObject:SendMessage('OnClick') end); if not _ok then return 'UNION_HELP fail err=' .. tostring(_err) end; return 'UNION_HELP ok helps=' .. _n .. ' "
    @"via=BtnHelpAll'";

static NSString *const kSnipUnionMain =
    @"local um = GameObject.Find('UI Root/Layer_UI/UnionMain(Clone)'); if um ~= nil and um.activeSelf == true then return 'UNION_MAIN ok via=already-open' end; local btn = "
    @"GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/Grid/UnionBtn'); if btn == nil then return 'UNION_MAIN no-btn' end; local ok, err = "
    @"pcall(function() btn:SendMessage('OnClick') end); if not ok then return 'UNION_MAIN fail err=' .. tostring(err) end; return 'UNION_MAIN ok via=UnionBtn'";

static NSString *const kSnipVipCheck =
    @"local _press = false; local _panel = nil; for _li, _lp in ipairs({'UI Root/Layer_UI', 'UI Root/Layer_TOP_UI', 'UI Root/Layer_TIPS', 'UI Root/Layer_EFFECT', 'UI Root/Layer_SCENE'}) "
    @"do local _lay = GameObject.Find(_lp); if _lay ~= nil then for _i = 0, _lay.transform.childCount - 1 do local _c = _lay.transform:GetChild(_i); if _c ~= nil and tostring(_c.name) == "
    @"'VipLoginWin(Clone)' and _c.gameObject.activeInHierarchy == true then _panel = _c; break end end end if _panel ~= nil then break end end; if _panel == nil then return 'VIP_LOGIN "
    @"none' end; if not _press then return 'VIP_LOGIN still-open' end; local _btn = nil; local function _walk(_t) if _btn ~= nil then return end; if tostring(_t.name) == 'BtnClose' and "
    @"_t.gameObject.activeInHierarchy == true then _btn = _t.gameObject; return end; for _j = 0, _t.childCount - 1 do _walk(_t:GetChild(_j)) end end; _walk(_panel); if _btn == nil then "
    @"return 'VIP_LOGIN no-btn' end; local _ok, _err = pcall(function() _btn:SendMessage('OnClick') end); if not _ok then return 'VIP_LOGIN fail err=' .. tostring(_err) end; return "
    @"'VIP_LOGIN closed btn=BtnClose'";

static NSString *const kSnipVipClose =
    @"local _press = true; local _panel = nil; for _li, _lp in ipairs({'UI Root/Layer_UI', 'UI Root/Layer_TOP_UI', 'UI Root/Layer_TIPS', 'UI Root/Layer_EFFECT', 'UI Root/Layer_SCENE'}) "
    @"do local _lay = GameObject.Find(_lp); if _lay ~= nil then for _i = 0, _lay.transform.childCount - 1 do local _c = _lay.transform:GetChild(_i); if _c ~= nil and tostring(_c.name) == "
    @"'VipLoginWin(Clone)' and _c.gameObject.activeInHierarchy == true then _panel = _c; break end end end if _panel ~= nil then break end end; if _panel == nil then return 'VIP_LOGIN "
    @"none' end; if not _press then return 'VIP_LOGIN still-open' end; local _btn = nil; local function _walk(_t) if _btn ~= nil then return end; if tostring(_t.name) == 'BtnClose' and "
    @"_t.gameObject.activeInHierarchy == true then _btn = _t.gameObject; return end; for _j = 0, _t.childCount - 1 do _walk(_t:GetChild(_j)) end end; _walk(_panel); if _btn == nil then "
    @"return 'VIP_LOGIN no-btn' end; local _ok, _err = pcall(function() _btn:SendMessage('OnClick') end); if not _ok then return 'VIP_LOGIN fail err=' .. tostring(_err) end; return "
    @"'VIP_LOGIN closed btn=BtnClose'";

static NSString *const kSnipWishingFree =
    @"local _d = TreviFountainData and TreviFountainData.wishingDto or nil; if _d == nil or _d.freeCount == nil then return 'WISH_FREE no-info' end; return 'WISH_FREE ok free=' .. "
    @"tostring(tonumber(_d.freeCount) or 0)";

static NSString *const kSnipWorshipBxh =
    @"local btn = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/MoreSp/MoreGridList/RankBtn'); if btn == nil or btn.activeInHierarchy ~= true then "
    @"return 'WORSHIP_BXH no-btn' end; local ok, err = pcall(function() btn:SendMessage('OnClick') end); if not ok then return 'WORSHIP_BXH fail err=' .. tostring(err) end; return "
    @"'WORSHIP_BXH ok via=RankBtn'";

static NSString *const kSnipWorshipMore =
    @"local sp = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/MoreSp'); if sp ~= nil and sp.activeSelf == true then return 'WORSHIP_MORE ok "
    @"via=already-open' end; local btn = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/Grid/MoreBtn'); if btn == nil then return 'WORSHIP_MORE "
    @"no-btn' end; local ok, err = pcall(function() btn:SendMessage('OnClick') end); if not ok then return 'WORSHIP_MORE fail err=' .. tostring(err) end; local sp2 = GameObject.Find('UI "
    @"Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/MoreSp'); return 'WORSHIP_MORE ok via=MoreBtn open=' .. tostring(sp2 ~= nil and sp2.activeSelf == true)";

static NSString *const kSnipWorshipMoreOpen =
    @"local sp = GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/container/Bottom/MoreSp'); return (sp ~= nil and sp.activeSelf == true) and 'YES' or 'NO'";

static NSString *const kSnipWorshipPress =
    @"local _w = GameObject.Find('UI Root/Layer_UI/PersonalRankView(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'WORSHIP_PRESS no-win' end; local _btns = {}; local "
    @"_disabled = false; local function _in_grid(_t) local _c = _t.parent; while _c ~= nil do if _c.name == 'GridList' then return true end; _c = _c.parent end; return false end; local "
    @"function _walk(_t) if _t.name == 'BtnWorship' and _t.gameObject.activeInHierarchy and _in_grid(_t) then _btns[#_btns + 1] = _t.gameObject end; if _t.name == 'BtnWorshipDisabled' "
    @"and _t.gameObject.activeInHierarchy and _in_grid(_t) then _disabled = true end; for _i = 0, _t.childCount - 1 do _walk(_t:GetChild(_i)) end end; _walk(_w.transform); if #_btns == 0 "
    @"then if _disabled then return 'WORSHIP_PRESS disabled' end; return 'WORSHIP_PRESS no-btn' end; if #_btns > 1 then return 'WORSHIP_PRESS multi=' .. #_btns end; local _ok, _err = "
    @"pcall(function() _btns[1]:SendMessage('OnClick') end); if not _ok then return 'WORSHIP_PRESS fail err=' .. tostring(_err) end; return 'WORSHIP_PRESS ok via=BtnWorship'";

static NSString *ant_snip_check_panel(NSString *panel) {
    NSString *_tpl = ant_snip_template(@"check_panel", @[[NSString stringWithFormat:@"%@", panel]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local g = GameObject.Find('UI Root/Layer_UI/%@') or GameObject.Find('UI Root/Layer_SCENE/%@') or GameObject.Find('UI Root/Layer_TOP_UI/%@'); "
        @"local function kids(path) local root=GameObject.Find(path); if root==nil then return '' end; local tr=root.transform; local names={}; "
        @"for i=0,tr.childCount-1 do local c=tr:GetChild(i); if c~=nil and c.gameObject.activeSelf then names[#names+1]=tostring(c.name) end end; "
        @"return table.concat(names,',') end; local layers=' layer_ui='..kids('UI Root/Layer_UI')..' top='..kids('UI Root/Layer_TOP_UI').."
        @"' scene='..kids('UI Root/Layer_SCENE')..' tips='..kids('UI Root/Layer_TIPS')..' effect='..kids('UI Root/Layer_EFFECT'); "
        @"if g == nil then return 'TASKWIN panel=false active=false'..layers end; "
        @"return 'TASKWIN panel=true active=' .. tostring(g.activeSelf) .. layers",
        panel, panel, panel];
}

static NSString *ant_snip_press_path(NSString *path) {
    NSString *_tpl = ant_snip_template(@"press_path", @[path]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local btn = GameObject.Find('%@'); if btn == nil or btn.activeInHierarchy ~= true then return 'PRESS no-btn %@' end; local ok, err = pcall(function() "
        @"btn:SendMessage('OnClick') end); if not ok then return 'PRESS fail err=' .. tostring(err) end; return 'PRESS ok name=' .. tostring(btn.name)",
        path, path];
}

static NSString *ant_snip_press_root_name(NSString *root, NSString *name) {
    NSString *_tpl = ant_snip_template(@"press_root_name", @[root, name]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local root = GameObject.Find('%@'); if root == nil then return 'PRESS no-root %@' end; local btn = nil; local function walk(tr) if btn ~= nil then return end; if tr.name "
        @"== '%@' and tr.gameObject.activeInHierarchy == true then btn = tr.gameObject; return end; for i = 0, tr.childCount - 1 do walk(tr:GetChild(i)) end end; "
        @"walk(root.transform); if btn == nil or btn.activeInHierarchy ~= true then return 'PRESS no-btn %@' end; local ok, err = pcall(function() btn:SendMessage('OnClick') end); "
        @"if not ok then return 'PRESS fail err=' .. tostring(err) end; return 'PRESS ok name=' .. tostring(btn.name)",
        root, root, name, name];
}

static NSString *ant_snip_building_jump(int buildType) {
    NSString *_tpl = ant_snip_template(@"building_jump", @[[NSString stringWithFormat:@"%d", buildType]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _bd = BuildingData:GetTopLevelBuild(%d); if _bd == nil then _bd = BuildingData:GetBuildDataForId(%d) end; if _bd == nil then return 'BUILD_JUMP no_build type=%d' "
        @"end; local _posId = _bd.positionId; if _posId == nil then return 'BUILD_JUMP no_position type=%d' end; CityCameraManager:JumpBuildPos(_posId); return 'BUILD_JUMP ok pos=' "
        @".. tostring(_posId) .. ' type=%d'",
        buildType, buildType, buildType, buildType, buildType];
}

static NSString *ant_snip_building_click(int buildType) {
    NSString *_tpl = ant_snip_template(@"building_click", @[[NSString stringWithFormat:@"%d", buildType]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _bd = BuildingData:GetTopLevelBuild(%d); if _bd == nil then _bd = BuildingData:GetBuildDataForId(%d) end; if _bd == nil then return 'BUILD_PRESS no_build type=%d' "
        @"end; local _ok, _err = pcall(function() BuildTableData:OpenBuildWin(_bd) end); if not _ok then return 'BUILD_PRESS fail err=' .. tostring(_err) end; return 'BUILD_PRESS "
        @"ok via=OpenBuildWin type=%d'",
        buildType, buildType, buildType, buildType];
}

static NSString *ant_snip_building_click_item(int buildType) {
    NSString *_tpl = ant_snip_template(@"building_click_item", @[[NSString stringWithFormat:@"%d", buildType]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _bd = BuildingData:GetTopLevelBuild(%d); if _bd == nil then _bd = BuildingData:GetBuildDataForId(%d) end; if _bd == nil then return 'BUILD_PRESS no_build type=%d' "
        @"end; local _go = BuildController.GetBuildingPositionGameObject(_bd.positionId); local _h = nil; if _go ~= nil then local function _find(tr) if _h ~= nil then return end; "
        @"local _li = tr.gameObject:GetComponent(LuaItems); if _li ~= nil and _li.luaTable ~= nil and type(_li.luaTable.OnMouseClick) == 'function' and tostring(tr.name) == '%d' "
        @"then _h = _li.luaTable; return end; for _i = 0, tr.childCount - 1 do _find(tr:GetChild(_i)) end end; _find(_go.transform) end; if _h == nil then _h = BuildItem_%d end; if "
        @"_h == nil or type(_h.OnMouseClick) ~= 'function' then return 'BUILD_PRESS no_handler type=%d' end; local _ok, _err = pcall(function() "
        @"_h:OnMouseClick({gameObject={name='Building'}}) end); if not _ok then return 'BUILD_PRESS fail err=' .. tostring(_err) end; return 'BUILD_PRESS ok "
        @"via=BuildItem_%d.OnMouseClick'",
        buildType, buildType, buildType, buildType, buildType, buildType, buildType];
}

static NSString *ant_snip_wishing_press(int rewardType) {
    NSString *_tpl = ant_snip_template(@"wishing_press", @[[NSString stringWithFormat:@"%d", rewardType]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _type = %d; local _icons = {[1]='ico_liangshi', [2]='ico_mutou', [4]='ico_jinshu', [5]='ico_jinbi'}; local _want = _icons[_type]; if _want == nil then return "
        @"'WISH_PRESS no-item type=' .. _type end; local _w = GameObject.Find('UI Root/Layer_UI/TreviFountainWin(Clone)'); if _w == nil or not _w.activeInHierarchy then return "
        @"'WISH_PRESS no-win' end; local _d = TreviFountainData and TreviFountainData.wishingDto or nil; local _free = _d and tonumber(_d.freeCount) or 0; if _free <= 0 then return "
        @"'WISH_PRESS no-free free=' .. _free end; local _g = _w.transform:Find('CenterAnchor/TreviPanel/ScrollView/Grid'); if _g == nil then return 'WISH_PRESS no-grid' end; local "
        @"_node = nil; for _i = 0, _g.childCount - 1 do local _it = _g:GetChild(_i); if _it.gameObject.activeInHierarchy then local _nd = _it:Find('node'); local _icon = _nd and "
        @"_nd:Find('resIcon') or nil; local _spr = _icon and _icon.gameObject:GetComponent(UISprite) or nil; if _spr ~= nil and _spr.spriteName == _want then _node = _nd; break end "
        @"end end; if _node == nil then return 'WISH_PRESS no-item type=' .. _type end; local _lock = _node:Find('locked'); if _lock ~= nil and _lock.gameObject.activeInHierarchy "
        @"then return 'WISH_PRESS locked type=' .. _type end; local _free_go = _node:Find('free'); local _diam_go = _node:Find('diam'); if _free_go == nil or not "
        @"_free_go.gameObject.activeInHierarchy or (_diam_go ~= nil and _diam_go.gameObject.activeInHierarchy) then return 'WISH_PRESS cost-shown type=' .. _type end; local _btn = "
        @"_node:Find('bg'); if _btn == nil or not _btn.gameObject.activeInHierarchy then return 'WISH_PRESS no-btn' end; local _ok, _err = pcall(function() "
        @"_btn.gameObject:SendMessage('OnClick') end); if not _ok then return 'WISH_PRESS fail err=' .. tostring(_err) end; return 'WISH_PRESS ok type=' .. _type .. ' free_before=' "
        @".. _free .. ' via=bg'",
        rewardType];
}

static NSString *ant_snip_pub_select(int pool) {
    NSString *_tpl = ant_snip_template(@"pub_select", @[[NSString stringWithFormat:@"%d", pool]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _pool = %d; local _w = GameObject.Find('UI Root/Layer_UI/PubMainView(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'PUB_SELECT no-win' end; local "
        @"_c = _w:GetComponent(LuaWindows); local _win = _c and _c._luaInstance or nil; if _win == nil then local _li = _w:GetComponent(LuaItems); _win = _li and _li.luaTable or "
        @"nil end; if _win == nil or _win.heroPanel == nil then return 'PUB_SELECT no-panel' end; local _hp = _win.heroPanel; local _target = nil; if _hp.itemAry ~= nil then for _i "
        @"= 0, _hp.itemAry.length - 1 do local _go = _hp.itemAry[_i]; if _go ~= nil then local _li2 = _go:GetComponent(LuaItems); local _tab = _li2 and _li2.luaTable or nil; if "
        @"_tab ~= nil and _tab.GetPoolId ~= nil and tonumber(_tab:GetPoolId()) == _pool then _target = _tab; break end end end end; if _target == nil then return 'PUB_SELECT "
        @"no-item pool=' .. _pool end; local _bg = _target.BgSprite; local _btn = _bg and _bg.gameObject or nil; if _btn == nil or not _btn.activeInHierarchy then return "
        @"'PUB_SELECT no-btn pool=' .. _pool end; local _ok, _err = pcall(function() _btn:SendMessage('OnClick') end); if not _ok then return 'PUB_SELECT fail err=' .. "
        @"tostring(_err) end; local _cur = _hp.CurrentPoolLo; if _cur == nil or tonumber(_cur.id) ~= _pool then return 'PUB_SELECT wrong-pool=' .. tostring(_cur and _cur.id) end; "
        @"return 'PUB_SELECT ok pool=' .. _pool .. ' via=BgSprite'",
        pool];
}

static NSString *ant_snip_pub_draw(int way, BOOL free, long long ticket) {
    NSString *_tpl = ant_snip_template(@"pub_draw", @[[NSString stringWithFormat:@"%d", way], free ? @"true" : @"false", [NSString stringWithFormat:@"%lld", ticket]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _way = %d; local _free_want = %@; local _ticket = %lld; local _w = GameObject.Find('UI Root/Layer_UI/PubMainView(Clone)'); if _w == nil or not _w.activeInHierarchy "
        @"then return 'PUB_DRAW no-win' end; local _c = _w:GetComponent(LuaWindows); local _win = _c and _c._luaInstance or nil; if _win == nil then local _li = "
        @"_w:GetComponent(LuaItems); _win = _li and _li.luaTable or nil end; if _win == nil or _win.heroPanel == nil then return 'PUB_DRAW no-panel' end; local _hp = "
        @"_win.heroPanel; local _free = _hp.FreeLabel ~= nil and _hp.FreeLabel.gameObject.activeInHierarchy == true; local _free_id = _hp.freeDrawLo and tonumber(_hp.freeDrawLo.id) "
        @"or 0; local _once_id = _hp.drawOnceLo and tonumber(_hp.drawOnceLo.id) or 0; local _cost_id = _hp.costOnceLo and tonumber(_hp.costOnceLo.id) or 0; local _cost_n = "
        @"_hp.costOnceLo and math.abs(tonumber(_hp.costOnceLo.count) or 0) or 0; if _free_want then if not _free or _free_id ~= _way then return 'PUB_DRAW not-free way=' .. _way .. "
        @"' free=' .. tostring(_free) .. ' freeId=' .. _free_id .. ' onceId=' .. _once_id end else if _free or _once_id ~= _way or _cost_id ~= _ticket or _cost_n ~= 1 then return "
        @"'PUB_DRAW cost-mismatch way=' .. _way .. ' free=' .. tostring(_free) .. ' freeId=' .. _free_id .. ' onceId=' .. _once_id .. ' costId=' .. _cost_id .. ' costN=' .. _cost_n .. ' ticketWant=' .. _ticket end; local _have = 0; if ItemData and ItemData.GetItemCountByItemId then local _okh, _hv = pcall(function() return ItemData.GetItemCountByItemId(_ticket) end); if _okh then _have = tonumber(_hv) or 0 end end; if _have < 1 then return 'PUB_DRAW no-ticket way=' .. _way .. ' ticket=' .. _ticket .. ' have=' .. _have end; end; local _btn = "
        @"_hp.BtnOnce; if _btn == nil or not _btn.activeInHierarchy then return 'PUB_DRAW no-btn' end; local _ok, _err = pcall(function() _btn:SendMessage('OnClick') end); if not "
        @"_ok then return 'PUB_DRAW fail err=' .. tostring(_err) end; return 'PUB_DRAW ok way=' .. _way .. ' free=' .. tostring(_free) .. ' costId=' .. _cost_id .. ' have=' .. tostring(_have or 0) .. ' via=BtnOnce'",
        way, free ? @"true" : @"false", ticket];
}

// Chi doc trang thai bang ap trung: pool dang chon, luot mien phi/chi
// phi hien thi. Log truoc moi lan an de doi chieu PC.
static NSString *const kSnipPubInfo =
    @"local _w = GameObject.Find('UI Root/Layer_UI/PubMainView(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'PUB_INFO no-win' end; local "
    @"_c = _w:GetComponent(LuaWindows); local _win = _c and _c._luaInstance or nil; if _win == nil then local _li = _w:GetComponent(LuaItems); _win = _li and _li.luaTable or "
    @"nil end; if _win == nil or _win.heroPanel == nil then return 'PUB_INFO no-panel' end; local _hp = _win.heroPanel; local _cur = _hp.CurrentPoolLo; local _free = "
    @"_hp.FreeLabel ~= nil and _hp.FreeLabel.gameObject.activeInHierarchy == true; return 'PUB_INFO pool=' .. tostring(_cur and _cur.id) .. ' free=' .. tostring(_free) .. "
    @"' freeId=' .. tostring(_hp.freeDrawLo and _hp.freeDrawLo.id) .. ' onceId=' .. tostring(_hp.drawOnceLo and _hp.drawOnceLo.id) .. ' costId=' .. "
    @"tostring(_hp.costOnceLo and _hp.costOnceLo.id) .. ' costN=' .. tostring(_hp.costOnceLo and _hp.costOnceLo.count)";

static NSString *ant_snip_quiz_select(int answer) {
    NSString *_tpl = ant_snip_template(@"quiz_select", @[[NSString stringWithFormat:@"%d", answer]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _ans = %d; local _w = GameObject.Find('UI Root/Layer_UI/OnlineGiftFAQWin(Clone)'); if _w == nil or not _w.activeInHierarchy then return 'QUIZ_SELECT no-win' end; "
        @"local _d = OnlineGiftData and OnlineGiftData.playerAnswerInfoDto or nil; if _d == nil or _d.subjectId == nil then return 'QUIZ_SELECT no-info' end; if "
        @"tonumber(_d.nextTime or 0) > tonumber(ServerTimeManager.instance.curTime or 0) then return 'QUIZ_SELECT already subjectId=' .. tostring(_d.subjectId) end; local function "
        @"_find_q(_t, _n) if _t.name == _n then return _t end; for _i = 0, _t.childCount - 1 do local _r = _find_q(_t:GetChild(_i), _n); if _r ~= nil then return _r end end; return "
        @"nil end; local _btn = _find_q(_w.transform, 'FAQCheckBoxDi' .. _ans); if _btn == nil or not _btn.gameObject.activeInHierarchy then return 'QUIZ_SELECT no-btn answer=' .. "
        @"_ans end; local _ok, _err = pcall(function() _btn.gameObject:SendMessage('OnClick') end); if not _ok then return 'QUIZ_SELECT fail err=' .. tostring(_err) end; for _i = "
        @"1, 3 do local _g = _find_q(_w.transform, 'FAQGou' .. _i); local _on = _g ~= nil and _g.gameObject.activeInHierarchy == true; if (_i == _ans) ~= _on then return "
        @"'QUIZ_SELECT not-selected answer=' .. _ans .. ' gou' .. _i .. '=' .. tostring(_on) end end; return 'QUIZ_SELECT ok answer=' .. _ans .. ' subjectId=' .. "
        @"tostring(_d.subjectId)",
        answer];
}

static NSString *ant_snip_dismiss(NSString *excludePanel) {
    NSString *_tpl = ant_snip_template(@"dismiss", @[excludePanel]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _exclude = '%@'; local _keys = {'REWARD', 'CONGRAT', 'TRIGGER', 'POPGIFT', 'GIFTWIN', 'REWARDPOP', 'VIPLOGIN'}; local _closed = {}; local function _is_pop(_nm) "
        @"local _u = string.upper(tostring(_nm or '')); if _u == string.upper(_exclude) then return false end; for _i, _kw in ipairs(_keys) do if string.find(_u, _kw, 1, true) then "
        @"return true end end; return false end; local function _find_close(_t) local _nm = tostring(_t.name); if (_nm == 'BtnClose' or _nm == 'CloseBtn' or _nm == 'btnClose' or "
        @"_nm == 'CloseButton' or _nm == 'BtnX') and _t.gameObject.activeInHierarchy == true then return _t.gameObject end; for _j = 0, _t.childCount - 1 do local _f = "
        @"_find_close(_t:GetChild(_j)); if _f ~= nil then return _f end end; return nil end; for _li, _lp in ipairs({'UI Root/Layer_TOP_UI', 'UI Root/Layer_TIPS', 'UI "
        @"Root/Layer_EFFECT', 'UI Root/Layer_UI'}) do local _lay = GameObject.Find(_lp); if _lay ~= nil then for _i = _lay.transform.childCount - 1, 0, -1 do local _c = "
        @"_lay.transform:GetChild(_i); if _c ~= nil and _c.gameObject.activeSelf and _is_pop(_c.name) then local _cb = _find_close(_c); if _cb ~= nil then pcall(function() "
        @"_cb:SendMessage('OnClick') end); _closed[#_closed + 1] = tostring(_c.name) else local _comp = _c.gameObject:GetComponent(LuaWindows); local _inst = _comp and "
        @"_comp._luaInstance; if type(_inst) == 'table' and type(_inst.closeHandler) == 'function' then pcall(function() _inst:closeHandler() end); _closed[#_closed + 1] = "
        @"tostring(_c.name) end end end end end end; if #_closed == 0 then return 'OTHER_DISMISS none' end; return 'OTHER_DISMISS ok closed=' .. table.concat(_closed, ',')",
        excludePanel];
}

static NSString *ant_snip_other_press(NSString *panel, NSString *btn) {
    NSString *_tpl = ant_snip_template(@"other_press", @[panel, btn]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _g = GameObject.Find('UI Root/Layer_UI/%@') or GameObject.Find('UI Root/Layer_TOP_UI/%@') or GameObject.Find('UI Root/Layer_SCENE/%@'); if _g == nil or "
        @"_g.activeInHierarchy ~= true then return 'OTHER_PRESS no-panel panel=%@ btn=%@' end; local _btn = nil; local function _walk(_tr) if _btn ~= nil then return end; if "
        @"_tr.name == '%@' and _tr.gameObject.activeInHierarchy == true then _btn = _tr.gameObject; return end; for _i = 0, _tr.childCount - 1 do _walk(_tr:GetChild(_i)) end end; "
        @"_walk(_g.transform); if _btn == nil then return 'OTHER_PRESS no-btn panel=%@ btn=%@' end; local _ok, _err = pcall(function() _btn:SendMessage('OnClick') end); if not _ok "
        @"then return 'OTHER_PRESS fail btn=%@ err=' .. tostring(_err) end; return 'OTHER_PRESS ok btn=%@ panel=%@'",
        panel, panel, panel, panel, panel, panel, btn, btn, btn, btn, btn];
}

static NSString *ant_snip_union_scroll(double amount) {
    NSString *_tpl = ant_snip_template(@"union_scroll", @[[NSString stringWithFormat:@"%.2f", amount]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local _g = GameObject.Find('UI Root/Layer_UI/UnionGift(Clone)'); if _g == nil or _g.activeInHierarchy ~= true then return 'UNION_SCROLL no-panel' end; local _svt = "
        @"_g.transform:Find('ScrollView'); local _sv = _svt and _svt.gameObject:GetComponent(UIScrollView) or nil; if _sv == nil then return 'UNION_SCROLL no-sv' end; local _ok, "
        @"_err = pcall(function() _sv:InvalidateBounds(); _sv:SetDragAmount(1, %@, false) end); if not _ok then return 'UNION_SCROLL fail err=' .. tostring(_err) end; return "
        @"'UNION_SCROLL ok amount=%@'",
        [NSString stringWithFormat:@"%.2f", amount], [NSString stringWithFormat:@"%.2f", amount]];
}

static NSString *ant_snip_daily_box(int index) {
    NSString *_tpl = ant_snip_template(@"daily_box", @[[NSString stringWithFormat:@"%d", index]]); if (_tpl) return _tpl;
    return [NSString stringWithFormat:
        @"local w = GameObject.Find('UI Root/Layer_UI/TaskPanel(Clone)'); if w == nil or w.activeInHierarchy ~= true then return 'NO_PANEL' end; local grid = "
        @"w.transform:Find('PanelAnchor/TabContents/PersonalActiveRewardSubPanel/top/progress/ScrollView/BoxGrid'); if grid == nil then return 'NO_BOXGRID' end; local items = {}; "
        @"for i = 0, grid.childCount - 1 do local it = grid:GetChild(i); if it.gameObject.activeInHierarchy == true then items[#items + 1] = it end end; table.sort(items, "
        @"function(a, b) return a.name < b.name end); local tgt = items[%d]; if tgt == nil then return 'NO_BOX|cnt=' .. tostring(#items) end; local can = tgt:Find('canreceive'); if "
        @"can == nil then local function find_can(tr) if tr.name == 'canreceive' then return tr end; for i = 0, tr.childCount - 1 do local f = find_can(tr:GetChild(i)); if f ~= nil "
        @"then return f end end; return nil end; can = find_can(tgt) end; if can == nil or can.gameObject.activeInHierarchy ~= true then return 'NOT_CAN_RECEIVE' end; local btn = "
        @"nil; local function find_btn(tr) if btn ~= nil then return end; if tr.name == 'btn' then btn = tr.gameObject; return end; for i = 0, tr.childCount - 1 do "
        @"find_btn(tr:GetChild(i)) end end; find_btn(tgt); if btn == nil then btn = tgt.gameObject end; btn:SendMessage('OnClick'); return 'CLICKED_BOX|idx=%d'",
        index + 1, index];
}


// ---- Lua UI infra dung chung (port caller PC daily_tasks/lua_send) ----
// Quy tac: kiem dung man hinh truoc khi an; sai UI -> dong popup thuong
// bang X (OTHER_DISMISS, khong Nhan Ngay, khong NAV_CLOSE_POPUPS dong
// manh) -> kiem lai; van sai -> dung sach muc, log actual vs expected,
// khong fallback gui thang sau khi da an (PARTIAL).
enum { ANT_STEP_OK = 0, ANT_STEP_NO_PRESS = 1, ANT_STEP_FAIL = 2,
       ANT_STEP_BRIDGE = 3 };

// ---- Absolute paid-shop / wrong-panel guard ----
// Live 2026-12-17: after a Lua run the game was on "Shop Voucher"
// (GiftWin, $4.99 packs) and the last recorded step was check-panel.
// The old check only proved the expected panel existed somewhere under
// whatever was on top, and press snippets SendMessage underneath an
// overlay. Now every press is bracketed by a read-only snapshot of all
// active panels: paid-shop panel or wrong expected panel -> no press,
// Back only (never a close/buy/price button inside the shop), stop the
// item clean with no socket fallback, log the actual panels. A press
// that itself opens a paid shop is caught by the after-snapshot, which
// names the exact tag that opened it.
static BOOL ant_lua_snapshot(char *out, size_t outSize) {
    AntLuaResult r;
    if (out && outSize) out[0] = 0;
    if (!ant_lua_exec("ui-snapshot", kSnipUiSnapshot, 0, &r)) return NO;
    if (!ant_lua_result_is(&r, "UI_SNAP ")) return NO;
    if (strstr(r.result, "ui=unknown")) return NO;
    if (out && outSize) snprintf(out, outSize, "%s", r.result);
    return YES;
}
static void ant_snapshot_field(const char *snap, const char *key,
                               char *out, size_t outSize) {
    if (!out || !outSize) return;
    out[0] = 0;
    if (!snap || !key) return;
    char needle[32];
    snprintf(needle, sizeof(needle), " %s=", key);
    const char *at = strstr(snap, needle);
    if (!at) {
        snprintf(needle, sizeof(needle), "%s=", key);
        if (strncmp(snap, needle, strlen(needle)) != 0) return;
        at = snap - 1;
    }
    const char *v = at + strlen(needle) + (at == snap - 1 ? 0 : 0);
    if (at != snap - 1) v = at + strlen(needle);
    else v = snap + strlen(needle);
    size_t n = strcspn(v, " ");
    if (n >= outSize) n = outSize - 1;
    memcpy(out, v, n);
    out[n] = 0;
}
static BOOL ant_panel_name_dangerous(const char *name) {
    if (!name || !name[0]) return NO;
    char upper[160];
    size_t n = strlen(name);
    if (n >= sizeof(upper)) n = sizeof(upper) - 1;
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        upper[i] = (c >= 'a' && c <= 'z') ? (char)(c - 32) : c;
    }
    upper[n] = 0;
    static const char *keys[] = {
        "GIFTWIN", "BUYGIFT", "TRIGGERGIFT", "POPGIFT", "VOUCHER",
        "CHARGE", "RECHARGE", "FIRSTPAY", "PAYWIN", "SHOP", "MALL",
        "ONEKEYBUY", "BUYCONFIRM", "BUY_COMFIRM"};
    for (unsigned i = 0; i < sizeof(keys)/sizeof(keys[0]); i++)
        if (strstr(upper, keys[i])) return YES;
    return NO;
}
// Iterate active panel tokens in ui/top/scene/tips/effect fields.
static BOOL ant_snapshot_danger(const char *snap, char *danger,
                                size_t dangerSize) {
    static const char *fields[] = {"ui", "layer_ui", "top", "scene", "tips", "effect"};
    for (unsigned f = 0; f < sizeof(fields)/sizeof(fields[0]); f++) {
        char list[768];
        ant_snapshot_field(snap, fields[f], list, sizeof(list));
        char *save = NULL;
        for (char *tok = strtok_r(list, ",", &save); tok;
             tok = strtok_r(NULL, ",", &save)) {
            if (ant_panel_name_dangerous(tok)) {
                if (danger && dangerSize)
                    snprintf(danger, dangerSize, "%s", tok);
                return YES;
            }
        }
    }
    return NO;
}
static BOOL ant_snapshot_has_panel(const char *snap, const char *panel) {
    static const char *fields[] = {"ui", "top", "scene", "tips", "effect"};
    for (unsigned f = 0; f < sizeof(fields)/sizeof(fields[0]); f++) {
        char list[768];
        ant_snapshot_field(snap, fields[f], list, sizeof(list));
        char *save = NULL;
        for (char *tok = strtok_r(list, ",", &save); tok;
             tok = strtok_r(NULL, ",", &save))
            if (strcmp(tok, panel) == 0) return YES;
    }
    return NO;
}
static BOOL ant_snapshot_extra_panels(const char *snap,
                                      const char *expected,
                                      char *extra, size_t extraSize) {
    static const char *fields[] = {"ui", "top", "scene", "tips", "effect"};
    static const char *allowed[] = {
        "MainPanel(Clone)", "UIFlyWordPanel(Clone)",
        "ActStageTipsWin(Clone)",
        "FlyRewardWin(Clone)", "RollNoticePanel(Clone)"};
    BOOL found = NO;
    if (extra && extraSize) extra[0] = 0;
    for (unsigned f = 0; f < sizeof(fields)/sizeof(fields[0]); f++) {
        char list[768];
        ant_snapshot_field(snap, fields[f], list, sizeof(list));
        char *save = NULL;
        for (char *tok = strtok_r(list, ",", &save); tok;
             tok = strtok_r(NULL, ",", &save)) {
            if (expected && strcmp(tok, expected) == 0) continue;
            BOOL ok = NO;
            for (unsigned i = 0; i < sizeof(allowed)/sizeof(allowed[0]); i++)
                if (strcmp(tok, allowed[i]) == 0) ok = YES;
            if (ok) continue;
            found = YES;
            if (extra && extraSize) {
                size_t cur = strlen(extra);
                snprintf(extra + cur, extraSize - cur, "%s%s",
                         cur ? "," : "", tok);
            }
        }
    }
    return found;
}
static BOOL ant_snapshot_is_main_clean(const char *snap) {
    return strstr(snap, "city=true") && strstr(snap, "menu=true") &&
           !ant_snapshot_extra_panels(snap, NULL, NULL, 0);
}
// Back out of a paid-shop panel. Back only: never search for or press
// any button inside the shop. Sets the danger abort so the item stops
// clean even if Back succeeds.
static BOOL ant_lua_escape_danger(const char *why) {
    char snap[1024], danger[160] = {0};
    if (!ant_lua_snapshot(snap, sizeof(snap))) return NO;
    if (!ant_snapshot_danger(snap, danger, sizeof(danger))) return YES;
    g_luaDangerAbort = YES;
    ant_log_line("[LUA-UI] NGUY HIEM shop nap: bang %s dang mo (%s), "
                 "khong an tiep, chi Back ve man hinh chinh. %s",
                 danger, why ? why : "?", snap);
    for (int i = 0; i < 4; i++) {
        AntLuaResult r;
        BOOL ok = ant_lua_exec("back", kSnipBack, 0, &r);
        ant_log_line("[LUA-UI] Back khoi %s lan %d: ok=%d %s",
                     danger, i + 1, ok, r.result);
        if (!ant_lua_wait_ms(450)) break;
        if (!ant_lua_snapshot(snap, sizeof(snap))) return NO;
        if (!ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_log_line("[LUA-UI] da Back khoi shop nap, UI hien tai: %s",
                         snap);
            return YES;
        }
        if (!ok || !strstr(r.result, "handled=true")) break;
    }
    ant_log_line("[LUA-UI] Back chua thoat duoc shop nap %s, dung muc, "
                 "anh dong bang nay bang nut quay lai trong game. %s",
                 danger, snap);
    return NO;
}

// Chay 1 snippet; successSubstr (neu co) quyet dinh da an that chua:
// result chua success -> danh dau pressed. Loi bridge truoc khi chay
// (NO_STATE/TIMEOUT/CANCELLED/BUSY/LOAD) -> chua an. Runtime error giua
// chung -> coi nhu da an (than trong, khong fallback).
// expected: panel phai dang mo sach truoc khi an, @"__MAIN__" = man
// hinh chinh sach, nil = chi chan shop nap/bang nguy hiem.
static int ant_lua_step_expect(const char *tag, NSString *snippet,
                               const char *successSubstr, AntLuaResult *out,
                               NSString *expected) {
    memset(out, 0, sizeof(*out));
    BOOL isBack = tag && strcmp(tag, "back") == 0;
    if (g_luaDangerAbort && !isBack) {
        out->rc = ANT_LUA_ERR_RUNTIME;
        snprintf(out->result, sizeof(out->result),
                 "<danger-abort: khong an tiep sau shop nap>");
        ant_log_line("[LUA-UI] %s: da dung vi shop nap, khong an tiep", tag);
        return ANT_STEP_FAIL;
    }
    if (!isBack) {
        char snap[1024], danger[160] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            out->rc = ANT_LUA_ERR_NO_STATE;
            snprintf(out->result, sizeof(out->result),
                     "<ui-snapshot-fail: khong xac thuc duoc bang dang mo>");
            ant_log_line("[LUA-UI] %s: khong doc duoc bang dang mo, "
                         "khong an mu", tag);
            return ANT_STEP_BRIDGE;
        }
        ant_log_line("[LUA-UI] guard %s truoc khi an: %s", tag, snap);
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_lua_escape_danger(tag);
            out->rc = ANT_LUA_ERR_RUNTIME;
            snprintf(out->result, sizeof(out->result),
                     "<danger-panel:%s>", danger);
            return ANT_STEP_FAIL;
        }
        if (expected) {
            BOOL match = [expected isEqualToString:@"__MAIN__"]
                ? ant_snapshot_is_main_clean(snap)
                : ant_snapshot_has_panel(snap, [expected UTF8String]) &&
                  !ant_snapshot_extra_panels(snap, [expected UTF8String],
                                             NULL, 0);
            if (!match) {
                char extra[512] = {0};
                ant_snapshot_extra_panels(
                    snap,
                    [expected isEqualToString:@"__MAIN__"]
                        ? NULL : [expected UTF8String],
                    extra, sizeof(extra));
                g_luaDangerAbort = YES;
                out->rc = ANT_LUA_ERR_RUNTIME;
                snprintf(out->result, sizeof(out->result),
                         "<wrong-ui expected=%s actual-extra=%s>",
                         [expected UTF8String], extra);
                ant_log_line("[LUA-UI] %s: UI sai, mong doi %s, bang la "
                             "[%s], dung muc khong an. %s",
                             tag, [expected UTF8String], extra, snap);
                return ANT_STEP_FAIL;
            }
        }
    }
    BOOL ok = ant_lua_exec(tag, snippet, 0, out);
    int code;
    if (!ok) {
        if (out->rc == ANT_LUA_ERR_RUNTIME) {
            g_luaPressedInItem = YES;
            code = ANT_STEP_FAIL;
        } else {
            code = ANT_STEP_BRIDGE;
        }
    } else if (successSubstr && strstr(out->result, successSubstr)) {
        g_luaPressedInItem = YES;
        code = ANT_STEP_OK;
    } else {
        code = successSubstr ? ANT_STEP_NO_PRESS : ANT_STEP_OK;
    }
    if (!isBack && code != ANT_STEP_BRIDGE) {
        char snap[1024], danger[160] = {0};
        if (ant_lua_snapshot(snap, sizeof(snap))) {
            ant_log_line("[LUA-UI] guard %s sau khi an: %s", tag, snap);
            if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
                ant_log_line("[LUA-UI] %s vua mo bang shop nap %s, "
                             "dung muc ngay", tag, danger);
                ant_lua_escape_danger(tag);
                return ANT_STEP_FAIL;
            }
        } else {
            ant_log_line("[LUA-UI] %s: khong doc duoc UI sau khi an, "
                         "buoc an tiep theo se bi chan", tag);
        }
    }
    return code;
}
static int ant_lua_step(const char *tag, NSString *snippet,
                        const char *successSubstr, AntLuaResult *out) {
    return ant_lua_step_expect(tag, snippet, successSubstr, out, nil);
}
static BOOL ant_lua_read(const char *tag, NSString *snippet,
                         AntLuaResult *out) {
    return ant_lua_exec(tag, snippet, 0, out);
}
static int ant_task_code_for_fail(void) {
    if (g_luaDangerAbort) return ANT_TASK_DANGER;
    if (g_autoStop && !g_luaStopExempt) return ANT_TASK_STOPPED;
    return g_luaPressedInItem ? ANT_TASK_PARTIAL : ANT_TASK_NOT_READY;
}

static BOOL ant_lua_check_panel(NSString *panel) {
    AntLuaResult r;
    if (!ant_lua_read("check-panel", ant_snip_check_panel(panel), &r))
        return NO;
    // A paid-shop panel anywhere active means the expected panel is not
    // safely on top, even if it exists underneath.
    char danger[160] = {0};
    if (ant_snapshot_danger(r.result, danger, sizeof(danger))) {
        if (!g_luaDangerAbort)
            ant_log_line("[LUA-UI] check-panel %s: shop nap %s dang mo, "
                         "khong coi panel duoi la dung UI. %s",
                         [panel UTF8String], danger, r.result);
        g_luaDangerAbort = YES;
        return NO;
    }
    return strstr(r.result, "panel=true") &&
           strstr(r.result, "active=true");
}

// MAIN_CHECK parse: city/menu + blockers (ui/top/scene/tips/effect).
static BOOL ant_lua_main_state(BOOL *city, BOOL *menu,
                               char *blockers, size_t blockersSize,
                               char *uiList, size_t uiSize) {
    AntLuaResult r;
    if (city) *city = NO;
    if (menu) *menu = NO;
    if (blockers && blockersSize) blockers[0] = 0;
    if (uiList && uiSize) uiList[0] = 0;
    if (!ant_lua_read("main-check", kSnipMainCheck, &r)) return NO;
    if (!ant_lua_result_is(&r, "MAIN_CHECK ")) return NO;
    char danger[160] = {0};
    if (ant_snapshot_danger(r.result, danger, sizeof(danger))) {
        if (!g_luaDangerAbort)
            ant_log_line("[LUA-UI] main-check: shop nap %s dang mo. %s",
                         danger, r.result);
        g_luaDangerAbort = YES;
    }
    NSString *text = NSSTR(r.result);
    for (NSString *tok in [text componentsSeparatedByString:@" "]) {
        NSRange eq = [tok rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [tok substringToIndex:eq.location];
        NSString *v = [tok substringFromIndex:eq.location + 1];
        if ([k isEqualToString:@"city"] && city)
            *city = [v isEqualToString:@"true"];
        else if ([k isEqualToString:@"menu"] && menu)
            *menu = [v isEqualToString:@"true"];
        else if ([k isEqualToString:@"ui"] && uiList && uiSize)
            snprintf(uiList, uiSize, "%s", [v UTF8String]);
        else if (([k isEqualToString:@"ui"] || [k isEqualToString:@"top"] ||
                  [k isEqualToString:@"scene"] ||
                  [k isEqualToString:@"tips"] ||
                  [k isEqualToString:@"effect"]) &&
                 [v length] && blockers && blockersSize) {
            size_t cur = strlen(blockers);
            snprintf(blockers + cur, blockersSize - cur, "%s%s=[%s]",
                     cur ? " " : "", [k UTF8String], [v UTF8String]);
        }
    }
    return YES;
}
static BOOL ant_lua_on_main_clean(void) {
    BOOL city = NO, menu = NO;
    char blockers[512];
    if (!ant_lua_main_state(&city, &menu, blockers, sizeof(blockers),
                            NULL, 0))
        return NO;
    return city && menu && !blockers[0] && !g_luaDangerAbort;
}

// Dong popup thuong/quang cao bang X (OTHER_DISMISS + VIP BtnClose),
// khong Nhan Ngay. keepTaskPanel: giu TaskPanel. Tra YES khi het popup
// phat hien duoc theo MAIN_CHECK. Shop nap: chi Back, khong tim nut X
// trong shop, va dung muc (danger abort).
static BOOL ant_lua_dismiss_popups_ex(BOOL keepTaskPanel, int maxRounds,
                                      int waitBeforeMs,
                                      NSString *excludePanel) {
    {
        char snap[1024], danger[160] = {0};
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_lua_escape_danger("dismiss-popups");
            return NO;
        }
    }
    if (g_luaDangerAbort) return NO;
    // VIP login: an BtnClose that, poll bien mat 6x250ms (PC).
    AntLuaResult r;
    int vipStep = ant_lua_step("vip-close", kSnipVipClose, "closed", &r);
    if (vipStep == ANT_STEP_OK) {
        ant_log_line("[LUA-UI] da an Dong bang VIP dang nhap");
        for (int i = 0; i < 6; i++) {
            if (!ant_lua_wait_ms(250)) break;
            AntLuaResult r2;
            if (ant_lua_read("vip-check", kSnipVipCheck, &r2) &&
                strstr(r2.result, "none"))
                break;
        }
    }
    if (g_luaDangerAbort) return NO;
    static const char *keywords[] = {
        "POP","GIFT","TRIGGER","REWARD","CONGRAT","ALERT","CONFIRM","TIP",
        "NOTICE","DIALOG","PROMO","SIGN","CHECKIN","RANKUP","LEVELUP",
        "FIRSTCHARGE","WELFARE","BUY_GIFT","VIPLOGIN"};
    for (int round = 0; round < (maxRounds > 0 ? maxRounds : 1); round++) {
        if (waitBeforeMs > 0 && round == 0)
            if (!ant_lua_wait_ms(waitBeforeMs)) return NO;
        BOOL city = NO, menu = NO;
        char blockers[512], ui[512];
        if (!ant_lua_main_state(&city, &menu, blockers, sizeof(blockers),
                                ui, sizeof(ui)))
            return NO;
        if (g_luaDangerAbort) {
            ant_lua_escape_danger("dismiss-popups");
            return NO;
        }
        BOOL hasPop = NO;
        char detect[768];
        snprintf(detect, sizeof(detect), "%s", blockers);
        if (keepTaskPanel) {
            hasPop = strstr(detect, "top=[") || strstr(detect, "tips=[") ||
                     strstr(detect, "effect=[");
            if (!hasPop && ui[0]) {
                NSString *upper = [NSSTR(ui) uppercaseString];
                if (![upper isEqualToString:@"TASKPANEL(CLONE)"]) {
                    for (unsigned i = 0;
                         i < sizeof(keywords)/sizeof(keywords[0]); i++)
                        if ([upper rangeOfString:NSSTR(keywords[i])].location
                                != NSNotFound)
                            hasPop = YES;
                }
            }
        } else {
            hasPop = blockers[0] != 0;
        }
        if (!hasPop) return YES;
        ant_log_line("[LUA-UI] popup che man hinh (%s), dong bang X "
                     "(khong Nhan Ngay)", blockers);
        AntLuaResult dr;
        ant_lua_step("dismiss-x",
                     ant_snip_dismiss(excludePanel ?: @""),
                     "OTHER_DISMISS ok", &dr);
        if (g_luaDangerAbort) return NO;
        if (!ant_lua_wait_ms(250)) return NO;
    }
    BOOL city = NO, menu = NO;
    char blockers[512];
    if (!ant_lua_main_state(&city, &menu, blockers, sizeof(blockers),
                            NULL, 0))
        return NO;
    return !g_luaDangerAbort && !strstr(blockers, "top=[") &&
           !strstr(blockers, "tips=[") && !strstr(blockers, "effect=[");
}

static BOOL ant_lua_dismiss_popups(BOOL keepTaskPanel, int maxRounds,
                                   int waitBeforeMs) {
    return ant_lua_dismiss_popups_ex(keepTaskPanel, maxRounds, waitBeforeMs,
                                     keepTaskPanel
                                         ? @"TaskPanel(Clone)" : @"");
}

// expect_ui: dung panel sach (khong bang la/shop nap de len) -> ok;
// popup thuong -> dismiss X -> kiem lai; shop nap/bang la con lai ->
// Back/dung sach, log actual vs expected.
static BOOL ant_lua_expect_panel(NSString *panel, const char *label) {
    for (int attempt = 0; attempt < 2; attempt++) {
        char snap[1024], danger[160] = {0}, extra[512] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            ant_log_line("[LUA-UI] %s: khong doc duoc bang dang mo, "
                         "mong doi %s, dung sach", label,
                         [panel UTF8String]);
            return NO;
        }
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_lua_escape_danger(label);
            return NO;
        }
        BOOL has = ant_snapshot_has_panel(snap, [panel UTF8String]);
        BOOL hasExtra = ant_snapshot_extra_panels(
            snap, [panel UTF8String], extra, sizeof(extra));
        if (has && !hasExtra) return YES;
        if (attempt == 0) {
            ant_lua_dismiss_popups_ex(YES, 2, 150, panel);
            if (g_luaDangerAbort) return NO;
            continue;
        }
        ant_log_line("[LUA-UI] %s: UI hien tai khong sach, mong doi %s, "
                     "bang la [%s], dung sach khong bam tiep. %s",
                     label, [panel UTF8String], extra, snap);
        if (hasExtra) g_luaDangerAbort = YES;
        return NO;
    }
    return NO;
}

static BOOL ant_lua_press_back(BOOL *handled) {
    AntLuaResult r;
    if (handled) *handled = NO;
    int step = ant_lua_step("back", kSnipBack, "handled=true", &r);
    if (step == ANT_STEP_OK) {
        if (handled) *handled = YES;
        return YES;
    }
    return step == ANT_STEP_NO_PRESS && strstr(r.result, "ok=true");
}

static BOOL ant_lua_goto_city(void) {
    int isCity = -1;
    for (int i = 0; i < 5 && isCity < 0; i++) {
        AntLuaResult r;
        if (ant_lua_read("nav-scene", kSnipNavScene, &r) &&
            ant_lua_result_is(&r, "NAV_SCENE "))
            isCity = strstr(r.result, "city=true") ? 1 : 0;
        else if (i < 4 && !ant_lua_wait_ms(600))
            return NO;
    }
    if (isCity < 0) {
        ant_log_line("[LUA-UI] khong doc duoc scene hien tai");
        return NO;
    }
    if (isCity == 1) return YES;
    AntLuaResult r;
    if (ant_lua_step("goto-city", kSnipGotoCity, "sent", &r) != ANT_STEP_OK)
        return NO;
    for (int i = 0; i < 10; i++) {
        if (!ant_lua_wait_ms(2000)) return NO;
        AntLuaResult r2;
        if (ant_lua_read("nav-scene", kSnipNavScene, &r2) &&
            strstr(r2.result, "city=true"))
            return YES;
    }
    ant_log_line("[LUA-UI] ve thanh qua 20s van chua ve CITY_SCENE");
    return NO;
}

// back_to_main, ban X-only + shop nap chi Back. Dung de don dep ke ca
// sau danger abort; caller quyet dinh dung muc theo g_luaDangerAbort.
static BOOL ant_lua_back_to_main(void) {
    {
        char snap[1024], danger[160] = {0};
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_danger(snap, danger, sizeof(danger)))
            ant_lua_escape_danger("back-to-main");
    }
    // on_main_clean tra NO khi danger abort; o day chi can UI sach that.
    {
        char snap[1024];
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_is_main_clean(snap))
            return YES;
    }
    for (int i = 0; i < 6; i++) {
        BOOL handled = NO;
        BOOL ok = ant_lua_press_back(&handled);
        if (ok && handled && !ant_lua_wait_ms(250)) return NO;
        char snap[1024], danger[160] = {0};
        if (ant_lua_snapshot(snap, sizeof(snap))) {
            if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
                ant_lua_escape_danger("back-to-main");
                continue;
            }
            if (ant_snapshot_is_main_clean(snap)) return YES;
        }
        BOOL city = NO, menu = NO;
        char blockers[512];
        ant_lua_main_state(&city, &menu, blockers, sizeof(blockers),
                           NULL, 0);
        if (!g_luaDangerAbort &&
            (strstr(blockers, "top=[") || strstr(blockers, "tips=["))) {
            ant_lua_dismiss_popups(YES, 2, 100);
            continue;
        }
        if (!handled) break;
    }
    if (!ant_lua_goto_city()) {
        char snap[1024];
        return ant_lua_snapshot(snap, sizeof(snap)) &&
               ant_snapshot_is_main_clean(snap);
    }
    for (int i = 0; i < 3; i++) {
        char snap[1024], danger[160] = {0};
        if (ant_lua_snapshot(snap, sizeof(snap))) {
            if (ant_snapshot_danger(snap, danger, sizeof(danger)))
                ant_lua_escape_danger("back-to-main");
            else if (ant_snapshot_is_main_clean(snap))
                return YES;
        }
        if (!g_luaDangerAbort) ant_lua_dismiss_popups(NO, 2, 100);
        BOOL handled = NO;
        ant_lua_press_back(&handled);
        if (!ant_lua_wait_ms(350)) return NO;
    }
    char snap[1024];
    BOOL clean = ant_lua_snapshot(snap, sizeof(snap)) &&
                 ant_snapshot_is_main_clean(snap);
    if (!clean)
        ant_log_line("[LUA-UI] chua ve duoc man hinh chinh sach: %s", snap);
    return clean;
}

// Main-screen gate dau muc: shop nap xuat hien o gate = dung muc, ke
// ca khi Back ve main thanh cong.
static BOOL ant_lua_main_gate(const char *label) {
    char snap[1024], danger[160] = {0};
    if (ant_lua_snapshot(snap, sizeof(snap))) {
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_lua_escape_danger(label);
            return NO;
        }
        if (ant_snapshot_is_main_clean(snap)) return YES;
    }
    ant_log_line("[LUA-UI] %s: chua o man hinh chinh sach, Back ve truoc",
                 label);
    BOOL clean = ant_lua_back_to_main();
    if (g_luaDangerAbort) return NO;
    return clean;
}

typedef struct {
    const char *label;
    NSString *code;       // snippet an truc tiep, hoac nil dung path/root
    const char *path;
    const char *root;
    const char *name;
    const char *expect;   // panel sau khi an, NULL neu khong
    const char *fromPanel;
    BOOL fromMain;
    NSString *alreadyCode; // tra YES thi bo qua buoc
} AntPressStep;

// _open_task_window_press PC: tung buoc kiem UI truoc khi an, result
// phai chua " ok", poll expect panel 8s. Tra ANT_TASK_* (OK/NOT_READY/
// PARTIAL/STOPPED) theo pressed flag.
static int ant_lua_open_press_steps(const AntPressStep *steps, int count,
                                    NSString *finalPanel) {
    if (ant_lua_check_panel(finalPanel)) {
        ant_log_line("[LUA-UI] panel %s da mo san", [finalPanel UTF8String]);
        return ANT_TASK_OK;
    }
    for (int i = 0; i < count; i++) {
        const AntPressStep *step = &steps[i];
        if (g_autoStop && !g_luaStopExempt) return ANT_TASK_STOPPED;
        if (step->expect &&
            ant_lua_check_panel(NSSTR(step->expect)))
            continue;
        if (step->alreadyCode) {
            AntLuaResult r;
            if (ant_lua_read("press-already", step->alreadyCode, &r) &&
                strcmp(r.result, "YES") == 0)
                continue;
        }
        if (step->fromPanel) {
            if (!ant_lua_expect_panel(NSSTR(step->fromPanel), step->label)) {
                ant_log_line("[LUA-UI] chua dung UI de an %s", step->label);
                return ant_task_code_for_fail();
            }
        } else if (step->fromMain) {
            BOOL city = NO, menu = NO;
            char blockers[512];
            ant_lua_main_state(&city, &menu, blockers, sizeof(blockers),
                               NULL, 0);
            if (!menu) {
                ant_lua_dismiss_popups(YES, 2, 150);
                ant_lua_main_state(&city, &menu, blockers,
                                   sizeof(blockers), NULL, 0);
            }
            if (!menu) {
                ant_log_line("[LUA-UI] chua o man hinh chinh de an %s (%s)",
                             step->label, blockers);
                return ant_task_code_for_fail();
            }
        }
        ant_lua_dismiss_popups(YES, 2, 150);
        if (g_luaDangerAbort) return ANT_TASK_DANGER;
        NSString *code = step->code;
        if (!code && step->path)
            code = ant_snip_press_path(NSSTR(step->path));
        else if (!code)
            code = ant_snip_press_root_name(NSSTR(step->root),
                                            NSSTR(step->name));
        AntLuaResult r;
        NSString *expected = step->fromPanel
            ? NSSTR(step->fromPanel) : @"__MAIN__";
        int rc = ant_lua_step_expect("press-open", code, " ok", &r,
                                     expected);
        if (rc != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] an %s that bai: %s", step->label,
                         r.result);
            return ant_task_code_for_fail();
        }
        ant_log_line("[LUA-UI] da an %s (%s)", step->label, r.result);
        if (step->expect) {
            double end = ant_now_sec() + 8.0;
            while (!ant_lua_check_panel(NSSTR(step->expect))) {
                if (ant_now_sec() >= end) {
                    if (!ant_lua_expect_panel(NSSTR(step->expect),
                                              step->label)) {
                        ant_log_line("[LUA-UI] an %s xong %s khong hien",
                                     step->label, step->expect);
                        return ant_task_code_for_fail();
                    }
                    break;
                }
                if (!ant_lua_wait_ms(300)) return ant_task_code_for_fail();
            }
        }
    }
    if (!ant_lua_expect_panel(finalPanel, "mo bang an nut that"))
        return ant_task_code_for_fail();
    return ANT_TASK_OK;
}

// open_task_window_visual PC, ban X-only: panel da mo -> qua; ve main
// sach (Back/dismiss X thay NAV_CLOSE_WINS) -> lia camera -> an nha ->
// poll panel 8s.
static int ant_lua_open_building(int buildType, BOOL buildItem,
                                 NSString *panel) {
    if (ant_lua_check_panel(panel)) {
        ant_log_line("[LUA-UI] panel %s da mo san", [panel UTF8String]);
        return ANT_TASK_OK;
    }
    if (!ant_lua_back_to_main() || g_luaDangerAbort) {
        ant_log_line("[LUA-UI] khong ve duoc man hinh chinh sach de an "
                     "nha %d (danger=%d)", buildType, g_luaDangerAbort);
        return ant_task_code_for_fail();
    }
    AntLuaResult r;
    if (ant_lua_step_expect("build-jump",
                            ant_snip_building_jump(buildType),
                            "BUILD_JUMP ok", &r,
                            @"__MAIN__") != ANT_STEP_OK) {
        ant_log_line("[LUA-UI] lia camera toi nha %d that bai: %s",
                     buildType, r.result);
        return ant_task_code_for_fail();
    }
    // BUILD_JUMP chi lia camera, chua an nut lam nhiem vu; nhung da doi
    // UI nen coi nhu da an de khong fallback sau khi da dieu huong.
    g_luaPressedInItem = YES;
    if (!ant_lua_wait_ms(1500)) return ant_task_code_for_fail();
    NSString *click = buildItem ? ant_snip_building_click_item(buildType)
                                : ant_snip_building_click(buildType);
    if (ant_lua_step_expect("build-press", click, "BUILD_PRESS ok", &r,
                            @"__MAIN__") != ANT_STEP_OK) {
        ant_log_line("[LUA-UI] an vao nha %d that bai: %s",
                     buildType, r.result);
        return ant_task_code_for_fail();
    }
    double end = ant_now_sec() + 8.0;
    while (!ant_lua_check_panel(panel)) {
        if (ant_now_sec() >= end) {
            if (!ant_lua_expect_panel(panel, "sau khi an nha")) {
                ant_log_line("[LUA-UI] an nha %d xong %s khong hien",
                             buildType, [panel UTF8String]);
                return ant_task_code_for_fail();
            }
            break;
        }
        if (!ant_lua_wait_ms(300)) return ant_task_code_for_fail();
    }
    return ANT_TASK_OK;
}

// ---- Cuoi luot NV ngay: an nut NV that nhan diem + ruong moc ----
// Port daily_panel_claim_ui_flow PC. Chay ke ca khi Dung (stop-exempt).
// Fail -> caller fallback claim socket hien tai + log ro.
typedef struct {
    int score, finished, finishedScore, rewarded;
    int boxCount;
    int boxIndex[8], boxId[8], boxNeed[8];
    BOOL boxCan[8], boxReceived[8];
} AntDailyBoxes;

static BOOL ant_lua_daily_boxes_state(AntDailyBoxes *out) {
    memset(out, 0, sizeof(*out));
    out->score = -1;
    AntLuaResult r;
    if (!ant_lua_read("daily-boxes", ant_snip_named(@"DailyBoxes", kSnipDailyBoxes), &r)) return NO;
    if (strcmp(r.result, "NO_DTO") == 0 || !r.result[0]) return NO;
    NSString *text = NSSTR(r.result);
    if (!text) return NO;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"BOX|"]) {
            NSArray *parts = [line componentsSeparatedByString:@"|"];
            if ([parts count] == 6 && out->boxCount < 8) {
                int i = out->boxCount++;
                out->boxIndex[i] = [[parts objectAtIndex:1] intValue];
                out->boxId[i] = [[parts objectAtIndex:2] intValue];
                out->boxNeed[i] = [[parts objectAtIndex:3] intValue];
                out->boxCan[i] =
                    [[parts objectAtIndex:4] isEqualToString:@"true"];
                out->boxReceived[i] =
                    [[parts objectAtIndex:5] isEqualToString:@"true"];
            }
        } else if ([line hasPrefix:@"score="])
            out->score = [[line substringFromIndex:6] intValue];
        else if ([line hasPrefix:@"finished_score="])
            out->finishedScore = [[line substringFromIndex:15] intValue];
        else if ([line hasPrefix:@"finished="])
            out->finished = [[line substringFromIndex:9] intValue];
        else if ([line hasPrefix:@"rewarded="])
            out->rewarded = [[line substringFromIndex:9] intValue];
    }
    // sort theo need tang dan, index lai theo thu tu do (nhu caller PC)
    for (int i = 0; i < out->boxCount; i++)
        for (int j = i + 1; j < out->boxCount; j++)
            if (out->boxNeed[j] < out->boxNeed[i]) {
                int ti;
                BOOL tb;
                ti = out->boxId[i]; out->boxId[i] = out->boxId[j]; out->boxId[j] = ti;
                ti = out->boxNeed[i]; out->boxNeed[i] = out->boxNeed[j]; out->boxNeed[j] = ti;
                tb = out->boxCan[i]; out->boxCan[i] = out->boxCan[j]; out->boxCan[j] = tb;
                tb = out->boxReceived[i]; out->boxReceived[i] = out->boxReceived[j]; out->boxReceived[j] = tb;
            }
    for (int i = 0; i < out->boxCount; i++) out->boxIndex[i] = i;
    return YES;
}

static BOOL ant_lua_open_daily_panel(void) {
    AntLuaResult r;
    if (ant_lua_read("daily-personal", ant_snip_named(@"DailyPersonal", kSnipDailyPersonal), &r) &&
        strcmp(r.result, "PERSONAL") == 0)
        return YES;
    if (!ant_lua_check_panel(@"TaskPanel(Clone)")) {
        int step = ant_lua_step_expect("daily-taskbtn", ant_snip_named(@"DailyTaskBtn", kSnipDailyTaskBtn),
                                       "CLICKED_TASKBTN", &r,
                                       @"__MAIN__");
        if (step != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] an nut NV that bai: %s", r.result);
            return NO;
        }
        double end = ant_now_sec() + 6.0;
        while (!ant_lua_check_panel(@"TaskPanel(Clone)")) {
            if (ant_now_sec() >= end) {
                ant_log_line("[LUA-UI] an nut NV xong TaskPanel khong mo");
                return NO;
            }
            if (!ant_lua_wait_ms(300)) return NO;
        }
    }
    if (!(ant_lua_read("daily-personal", ant_snip_named(@"DailyPersonal", kSnipDailyPersonal), &r) &&
          strcmp(r.result, "PERSONAL") == 0)) {
        int step = ant_lua_step_expect("daily-personalbtn",
                                       ant_snip_named(@"DailyPersonalBtn", kSnipDailyPersonalBtn),
                                       "CLICKED_PERSONALBTN", &r,
                                       @"TaskPanel(Clone)");
        if (step != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] an tab Personal that bai: %s", r.result);
            return NO;
        }
        double end = ant_now_sec() + 6.0;
        for (;;) {
            if (ant_lua_read("daily-personal", ant_snip_named(@"DailyPersonal", kSnipDailyPersonal), &r) &&
                strcmp(r.result, "PERSONAL") == 0)
                break;
            if (ant_now_sec() >= end) {
                ant_log_line("[LUA-UI] tab Personal khong active: %s",
                             r.result);
                return NO;
            }
            if (!ant_lua_wait_ms(300)) return NO;
        }
    }
    ant_lua_wait_ms(400);
    return YES;
}

static BOOL ant_lua_claim_end_ui(void) {
    if (!g_luaRunnerReady) {
        ant_log_line("[LUA-UI] claim UI: runner-probe loi, fallback socket");
        return NO;
    }
    // ke ca khi Dung: claim la buoc cuoi bat buoc
    g_luaStopExempt = YES;
    g_luaPressedInItem = NO;
    g_luaDangerAbort = NO;
    BOOL ok = NO;
    long long kc0 = ant_lua_crystal();
    if (kc0 < 0) {
        ant_log_line("[LUA-UI] claim UI: cau Lua chua san sang "
                     "(khong doc duoc kim cuong), fallback socket");
        g_luaStopExempt = NO;
        return NO;
    }
    if (!ant_lua_back_to_main() || g_luaDangerAbort) {
        ant_log_line("[LUA-UI] claim UI: khong ve duoc man hinh chinh "
                     "sach (danger=%d), fallback claim socket",
                     g_luaDangerAbort);
        goto done;
    }
    ant_lua_dismiss_popups(NO, 3, 300);
    if (g_luaDangerAbort) goto done;
    if (!ant_lua_open_daily_panel()) goto done;
    if (!ant_lua_expect_panel(@"TaskPanel(Clone)", "bang NV ngay"))
        goto done;
    {
        AntDailyBoxes state;
        if (!ant_lua_daily_boxes_state(&state)) {
            ant_log_line("[LUA-UI] claim UI: khong doc duoc diem/moc "
                         "trong bang NV ngay, fallback socket");
            AntLuaResult r;
            ant_lua_step_expect("daily-close", ant_snip_named(@"DailyClose", kSnipDailyClose),
                                "CLICKED_BACK", &r, @"TaskPanel(Clone)");
            goto done;
        }
        int scoreBefore = state.score;
        int finishedScoreBefore = state.finishedScore;
        int pointsClaimed = 0;
        ant_log_line("[LUA-UI] bang NV ngay: diem %d, NV xong cho nhan %d "
                     "(tong %d diem), kim cuong %lld",
                     scoreBefore, state.finished, finishedScoreBefore, kc0);
        // Nhan diem: 1 lan an btnCanReceive nhan tat ca NV xong (PC live).
        for (int i = 0; i < 40; i++) {
            if (!ant_lua_daily_boxes_state(&state) || state.finished <= 0)
                break;
            int before = state.finished;
            int scoreBeforePress = state.score;
            AntLuaResult r;
            if (ant_lua_step_expect("daily-can-receive",
                                    ant_snip_named(@"DailyCanReceive", kSnipDailyCanReceive),
                                    "CLICKED_CAN_RECEIVE", &r,
                                    @"TaskPanel(Clone)") != ANT_STEP_OK) {
                ant_log_line("[LUA-UI] con %d NV xong nhung khong an duoc "
                             "nut nhan diem (%s), dung nhan diem",
                             before, r.result);
                break;
            }
            AntDailyBoxes after;
            BOOL decreased = NO;
            for (int p = 0; p < 10; p++) {
                ant_lua_wait_ms(300);
                if (ant_lua_daily_boxes_state(&after) &&
                    after.finished < before) {
                    decreased = YES;
                    break;
                }
            }
            if (!decreased) {
                ant_log_line("[LUA-UI] an nhan diem nhung NV xong khong "
                             "giam sau 3s, dung tranh an lap");
                break;
            }
            pointsClaimed += before - after.finished;
            ant_log_line("[LUA-UI] da nhan diem %d NV (con %d, diem %d->%d)",
                         before - after.finished, after.finished,
                         scoreBeforePress, after.score);
        }
        // Ruong moc: chi an ruong canreceive.
        int boxesClaimed = 0;
        for (int i = 0; i < 10; i++) {
            if (!ant_lua_daily_boxes_state(&state)) break;
            int pick = -1;
            for (int b = 0; b < state.boxCount; b++)
                if (state.boxCan[b]) { pick = b; break; }
            if (pick < 0) break;
            int need = state.boxNeed[pick];
            int boxId = state.boxId[pick];
            AntLuaResult r;
            if (ant_lua_step_expect("daily-box",
                                    ant_snip_daily_box(state.boxIndex[pick]),
                                    "CLICKED_BOX", &r,
                                    @"TaskPanel(Clone)") != ANT_STEP_OK) {
                ant_log_line("[LUA-UI] ruong moc %d diem an khong duoc "
                             "(%s), dung nhan moc", need, r.result);
                break;
            }
            ant_lua_wait_ms(600);
            AntDailyBoxes after;
            BOOL got = NO;
            if (ant_lua_daily_boxes_state(&after))
                for (int b = 0; b < after.boxCount; b++)
                    if (after.boxId[b] == boxId && after.boxReceived[b])
                        got = YES;
            if (!got) {
                ant_log_line("[LUA-UI] an ruong moc %d diem nhung chua "
                             "thay da nhan, dung tranh an lap", need);
                break;
            }
            boxesClaimed++;
            ant_log_line("[LUA-UI] da nhan ruong moc %d diem", need);
        }
        AntDailyBoxes finalState;
        int finishedAfter = -1, scoreAfter = -1;
        if (ant_lua_daily_boxes_state(&finalState)) {
            finishedAfter = finalState.finished;
            scoreAfter = finalState.score;
        }
        AntLuaResult r;
        int closeStep = ant_lua_step_expect("daily-close", ant_snip_named(@"DailyClose", kSnipDailyClose),
                                            "CLICKED_BACK", &r,
                                            @"TaskPanel(Clone)");
        double end = ant_now_sec() + 4.0;
        while (closeStep == ANT_STEP_OK &&
               ant_lua_check_panel(@"TaskPanel(Clone)") &&
               ant_now_sec() < end)
            ant_lua_wait_ms(300);
        if (ant_lua_check_panel(@"TaskPanel(Clone)")) {
            ant_log_line("[LUA-UI] dong bang NV ngay chua sach (%s), "
                         "Back ve man hinh chinh", r.result);
            ant_lua_back_to_main();
        }
        if (finishedScoreBefore > 0 && scoreBefore >= 0 &&
            scoreAfter >= 0 && finishedAfter == 0 &&
            scoreAfter != scoreBefore + finishedScoreBefore)
            ant_log_line("[LUA-UI] CANH BAO diem sau nhan %d != ky vong %d "
                         "(truoc %d + NV cho %d), doi chieu trong game",
                         scoreAfter, scoreBefore + finishedScoreBefore,
                         scoreBefore, finishedScoreBefore);
        ok = (finishedAfter == 0);
        ant_log_line("[LUA-UI] claim UI xong: diem %d->%d, nhan diem %d NV, "
                     "ruong %d, NV cho con lai %d, ok=%d",
                     scoreBefore, scoreAfter, pointsClaimed, boxesClaimed,
                     finishedAfter, ok);
        if (!ok)
            ant_log_line("[LUA-UI] claim UI chua sach, fallback claim "
                         "socket phan con lai");
    }
done:
    {
        long long kc1 = ant_lua_crystal();
        ant_log_line("[LUA-UI] claim UI kim cuong %lld -> %lld", kc0, kc1);
        if (kc1 >= 0 && kc1 < kc0) {
            ant_log_line("[LUA-UI] KIM CUONG GIAM %lld->%lld o claim cuoi "
                         "luot, dung ca luot", kc0, kc1);
            g_autoStop = YES;
        }
    }
    g_luaStopExempt = NO;
    return ok;
}


// ---- NV ngay an UI batch 1 + NV khac chung minh (dot 1) ----
// Moi NV: main gate -> mo panel press/building -> expect -> an (snippet
// tu guard dieu kien mien phi) -> verify delta -> ve man hinh chinh.
// Sai UI sau khi da an = PARTIAL, khong fallback socket. Chua an gi ma
// cau/man hinh chua san sang = NOT_READY, caller fallback socket.
static int ant_lua_finish_item(int code, const char *label) {
    if (g_luaDangerAbort) code = ANT_TASK_DANGER;
    if (code == ANT_TASK_OK || code == ANT_TASK_PARTIAL ||
        code == ANT_TASK_DANGER) {
        if (!ant_lua_back_to_main())
            ant_log_line("[LUA-UI] %s: xong/dung muc nhung chua ve sach "
                         "man hinh chinh, muc sau se gate lai", label);
        if (g_luaDangerAbort) code = ANT_TASK_DANGER;
    }
    return code;
}

static int run_daily37_lua(int remaining, int progressBefore) {
    (void)remaining; (void)progressBefore;
    if (!ant_lua_main_gate("NV37")) return ant_task_code_for_fail();
    int open = ant_lua_open_building(5011, NO, @"WaterFlowerWin(Clone)");
    if (open != ANT_TASK_OK) return open;
    if (!ant_lua_expect_panel(@"WaterFlowerWin(Clone)",
                              "truoc khi an Thu hoach"))
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV37");
    AntLuaResult r;
    int step = ant_lua_step_expect("flower-click", ant_snip_named(@"FlowerClick", kSnipFlowerClick),
                                   "HARVESTED", &r,
                                   @"WaterFlowerWin(Clone)");
    if (step == ANT_STEP_OK) {
        int statusAfter = -1;
        for (int i = 0; i < 6; i++) {
            if (!ant_lua_wait_ms(500)) break;
            AntLuaResult sr;
            if (ant_lua_read("flower-state", ant_snip_named(@"FlowerState", kSnipFlowerState), &sr) &&
                strstr(sr.result, "FLOWER_STATE ok")) {
                statusAfter = ant_lua_result_int(&sr, @"status", -1);
                if (statusAfter != 1) break;
            }
        }
        ant_log_line("[LUA-UI] NV37 da an Thu hoach, status sau=%d",
                     statusAfter);
        return ant_lua_finish_item(ANT_TASK_OK, "NV37");
    }
    if (strstr(r.result, "NOT_READY")) {
        ant_log_line("[LUA-UI] NV37 cay chua san sang (%s), khong an",
                     r.result);
        return ant_lua_finish_item(ANT_TASK_OK, "NV37");
    }
    ant_log_line("[LUA-UI] NV37 khong an duoc Thu hoach: %s, dung sach",
                 r.result);
    return ant_lua_finish_item(ant_task_code_for_fail(), "NV37");
}

static int run_daily11_lua(int remaining, int progressBefore) {
    (void)remaining; (void)progressBefore;
    if (!ant_lua_main_gate("NV11")) return ant_task_code_for_fail();
    static const AntPressStep steps[] = {
        {"nut Them (MoreBtn)", nil, NULL, NULL, NULL, NULL, NULL, YES, nil},
        {"nut BXH (RankBtn)", nil, NULL, NULL, NULL,
         "GameRankView(Clone)", NULL, NO, nil},
        {"muc Luc Chien Ca Nhan (BtnPersonalAbility)", nil, NULL,
         "UI Root/Layer_UI/GameRankView(Clone)", "BtnPersonalAbility",
         "PersonalRankView(Clone)", "GameRankView(Clone)", NO, nil},
    };
    // code/already snippet gan dong vi la NSString const
    AntPressStep dyn[3];
    memcpy(dyn, steps, sizeof(dyn));
    dyn[0].code = ant_snip_named(@"WorshipMore", kSnipWorshipMore);
    dyn[0].alreadyCode = ant_snip_named(@"WorshipMoreOpen", kSnipWorshipMoreOpen);
    dyn[1].code = ant_snip_named(@"WorshipBxh", kSnipWorshipBxh);
    int open = ant_lua_open_press_steps(dyn, 3, @"PersonalRankView(Clone)");
    if (open != ANT_TASK_OK) return open;
    if (!ant_lua_expect_panel(@"PersonalRankView(Clone)",
                              "truoc khi an Quy Le"))
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV11");
    AntLuaResult r;
    int step = ant_lua_step_expect("worship-press", ant_snip_named(@"WorshipPress", kSnipWorshipPress),
                                   "WORSHIP_PRESS ok", &r,
                                   @"PersonalRankView(Clone)");
    if (step == ANT_STEP_OK) {
        ant_log_line("[LUA-UI] NV11 da an BtnWorship hang 1");
        ant_lua_wait_ms(600);
        return ant_lua_finish_item(ANT_TASK_OK, "NV11");
    }
    if (strstr(r.result, "disabled")) {
        ant_log_line("[LUA-UI] NV11 nut Quy Le disabled (da quy/khong quy "
                     "duoc), khong an");
        return ant_lua_finish_item(ANT_TASK_OK, "NV11");
    }
    ant_log_line("[LUA-UI] NV11 an BtnWorship that bai: %s, dung sach",
                 r.result);
    return ant_lua_finish_item(ant_task_code_for_fail(), "NV11");
}

static int run_daily20_lua(int remaining, int progressBefore) {
    (void)remaining; (void)progressBefore;
    if (!ant_lua_main_gate("NV20")) return ant_task_code_for_fail();
    static const char *mainGrid =
        "UI Root/Layer_MENU/MainPanel(Clone)/BottomAnchor/"
        "container/Bottom/Grid/";
    char unionPath[256];
    snprintf(unionPath, sizeof(unionPath), "%sUnionBtn", mainGrid);
    AntPressStep steps[3];
    memset(steps, 0, sizeof(steps));
    steps[0].label = "nut Lien Minh (UnionBtn)";
    steps[0].path = unionPath;
    steps[0].expect = "UnionMain(Clone)";
    steps[0].fromMain = YES;
    steps[1].label = "nut Giup do (BtnHelpMain)";
    steps[1].root = "UI Root/Layer_UI/UnionMain(Clone)";
    steps[1].name = "BtnHelpMain";
    steps[1].expect = "UnionHelpMain(Clone)";
    steps[1].fromPanel = "UnionMain(Clone)";
    steps[2].label = "muc Tang toc giup do (Item0/TitleBg)";
    steps[2].path = "UI Root/Layer_UI/UnionHelpMain(Clone)/CenterAnchor/"
                    "ScrollView/UIGrid/Item0/node/TitleBg";
    steps[2].expect = "UnionHelpBuilding(Clone)";
    steps[2].fromPanel = "UnionHelpMain(Clone)";
    int open = ant_lua_open_press_steps(steps, 3,
                                        @"UnionHelpBuilding(Clone)");
    if (open != ANT_TASK_OK) return open;
    if (!ant_lua_expect_panel(@"UnionHelpBuilding(Clone)",
                              "truoc khi an Giup tat ca"))
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV20");
    AntLuaResult r;
    int step = ant_lua_step_expect("union-help", ant_snip_named(@"UnionHelpPress", kSnipUnionHelpPress),
                                   "UNION_HELP ok", &r,
                                   @"UnionHelpBuilding(Clone)");
    if (step == ANT_STEP_OK) {
        ant_log_line("[LUA-UI] NV20 da an BtnHelpAll (%s)",
                     r.result);
        ant_lua_wait_ms(800);
        return ant_lua_finish_item(ANT_TASK_OK, "NV20");
    }
    if (strstr(r.result, "no-help")) {
        ant_log_line("[LUA-UI] NV20 khong co dong minh cho giup, khong an");
        return ant_lua_finish_item(ANT_TASK_OK, "NV20");
    }
    ant_log_line("[LUA-UI] NV20 an BtnHelpAll that bai: %s, dung sach",
                 r.result);
    return ant_lua_finish_item(ant_task_code_for_fail(), "NV20");
}

static int run_daily19_lua(int remaining, int progressBefore) {
    (void)progressBefore;
    // prepare_dynamic PC: probe (1005,1) freeCount pool chung + loai co
    // freeRewardCountMap cao nhat; free=0 thi khong mo panel, khong an.
    int rewardType = 1, need = remaining;
    id probe = ant_query(1005, 1, "{}");
    if (probe) {
        id fc = walk_find(probe, "freeCount");
        int freeCount = fc ? [fc intValue] : -1;
        id freeMap = walk_find(probe, "freeRewardCountMap");
        int best = -1;
        if ([freeMap isKindOfClass:[NSDictionary class]]) {
            const char *keys[4] = {"1", "2", "4", "5"};
            for (int i = 0; i < 4; i++) {
                int v = dict_int(freeMap, keys[i], 0);
                if (v > best) { best = v; rewardType = keys[i][0] - '0'; }
            }
        }
        if (freeCount == 0) {
            ant_log_line("[LUA-UI] NV19 het luot mien phi (freeCount=0), "
                         "khong mua Cam Lo/kim cuong");
            return ANT_TASK_OK;
        }
        if (freeCount > 0 && freeCount < need) need = freeCount;
    }
    if (need <= 0) return ANT_TASK_OK;
    if (!ant_lua_main_gate("NV19")) return ant_task_code_for_fail();
    int open = ant_lua_open_building(1024, NO, @"TreviFountainWin(Clone)");
    if (open != ANT_TASK_OK) return open;
    if (!ant_lua_expect_panel(@"TreviFountainWin(Clone)",
                              "truoc khi an hien te"))
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV19");
    AntLuaResult r;
    int free0 = -1;
    if (ant_lua_read("wish-free", ant_snip_named(@"WishingFree", kSnipWishingFree), &r) &&
        strstr(r.result, "WISH_FREE ok"))
        free0 = ant_lua_result_int(&r, @"free", -1);
    if (free0 == 0) {
        ant_log_line("[LUA-UI] NV19 freeCount=0 tren bang, dung");
        return ant_lua_finish_item(ANT_TASK_OK, "NV19");
    }
    if (free0 > 0 && free0 < need) need = free0;
    int pressed = 0;
    for (int i = 0; i < need; i++) {
        if (g_autoStop) return ANT_TASK_STOPPED;
        if (!ant_lua_expect_panel(@"TreviFountainWin(Clone)",
                                  "truoc khi an hien te")) {
            ant_log_line("[LUA-UI] NV19 UI sai o lan %d, dung sach", i + 1);
            return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV19");
        }
        int step = ant_lua_step_expect("wish-press",
                                       ant_snip_wishing_press(rewardType),
                                       "WISH_PRESS ok", &r,
                                       @"TreviFountainWin(Clone)");
        if (step != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] NV19 an hien te lan %d that bai: %s, "
                         "dung sach", i + 1, r.result);
            return ant_lua_finish_item(ant_task_code_for_fail(), "NV19");
        }
        pressed++;
        int freeBefore = ant_lua_result_int(&r, @"free_before", -1);
        ant_log_line("[LUA-UI] NV19 da an hien te loai %d lan %d/%d "
                     "(free_before=%d)", rewardType, pressed, need,
                     freeBefore);
        BOOL decreased = NO;
        int freeAfter = -1;
        for (int p = 0; p < 6; p++) {
            if (!ant_lua_wait_ms(400)) break;
            AntLuaResult fr;
            if (ant_lua_read("wish-free", ant_snip_named(@"WishingFree", kSnipWishingFree), &fr) &&
                strstr(fr.result, "WISH_FREE ok")) {
                freeAfter = ant_lua_result_int(&fr, @"free", -1);
                if (freeBefore < 0 || freeAfter < freeBefore) {
                    decreased = YES;
                    break;
                }
            }
        }
        if (!decreased) {
            ant_log_line("[LUA-UI] NV19 an xong freeCount chua giam "
                         "(%d->%d), dung khong an tiep",
                         freeBefore, freeAfter);
            return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV19");
        }
    }
    ant_log_line("[LUA-UI] NV19 xong %d/%d luot mien phi", pressed, need);
    return ant_lua_finish_item(ANT_TASK_OK, "NV19");
}

static BOOL ant_lua_pub_back_to_room(void) {
    for (int i = 0; i < 4; i++) {
        AntLuaResult r;
        if (!ant_lua_read("pub-room", ant_snip_named(@"PubRoom", kSnipPubRoom), &r)) return NO;
        BOOL exists = strstr(r.result, "exists=true") != NULL;
        BOOL room = strstr(r.result, "room=true") != NULL;
        const char *ov = strstr(r.result, "overlays=");
        BOOL hasOverlay = ov && ov[9] != 0;
        if (room && !hasOverlay) return YES;
        if (!exists && !(ov && strstr(ov, "PubDrawRewardView")))
            return NO;
        BOOL handled = NO;
        if (!ant_lua_press_back(&handled) || !handled) break;
        if (!ant_lua_wait_ms(250)) return NO;
    }
    AntLuaResult r;
    if (!ant_lua_read("pub-room", ant_snip_named(@"PubRoom", kSnipPubRoom), &r)) return NO;
    const char *ov = strstr(r.result, "overlays=");
    return strstr(r.result, "room=true") && !(ov && ov[9] != 0);
}


// NV10 ve ap trung doc tu model game (ItemData) sau khi nap day tui
// qua ItemSend.RequireListItem(1,2000) nhu PC ensure_bag_loaded.
// KHONG doc ve bang socket (5,1) tung trang: handler ListItem reset
// ItemData theo trang cuoi, xoa ve khoi model -> an BtnOnce bao
// "khong du vat pham" du server con ve (live luu 2026-12-17).
static NSString *const kSnipPubTickets =
    @"local _k = 0; if ItemData and ItemData.itemCount then for _a, _b in pairs(ItemData.itemCount) do _k = _k + 1 end end; "
    @"local function _c(_id) if ItemData and ItemData.GetItemCountByItemId then local _ok, _v = pcall(function() return ItemData.GetItemCountByItemId(_id) end); if _ok then return tonumber(_v) or 0 end end; return -1 end; "
    @"return 'PUB_TICKETS kinds=' .. _k .. ' t1=' .. _c(12041001) .. ' t2=' .. _c(12041002) .. ' t3=' .. _c(12041003)";

static BOOL ant_lua_pub_tickets(long long out[3], int *kinds) {
    AntLuaResult r;
    if (!ant_lua_read("pub-tickets", ant_snip_named(@"PubTickets", kSnipPubTickets), &r)) return NO;
    if (!strstr(r.result, "PUB_TICKETS")) return NO;
    out[0] = ant_lua_result_int(&r, @"t1", -1);
    out[1] = ant_lua_result_int(&r, @"t2", -1);
    out[2] = ant_lua_result_int(&r, @"t3", -1);
    if (kinds) *kinds = ant_lua_result_int(&r, @"kinds", -1);
    return out[0] >= 0 && out[1] >= 0 && out[2] >= 0;
}

// Nap day tui 1 lan, cho kinds on dinh (PC: poll 0.4s, stable 2 lan,
// toi da 4s). Tra YES neu doc duoc ve sau khi nap.
static BOOL ant_lua_ensure_bag_loaded(long long tickets[3]) {
    int kindsBefore = -1;
    long long before[3] = {-1, -1, -1};
    ant_lua_pub_tickets(before, &kindsBefore);
    AntLuaResult r;
    if (!ant_lua_read("bag-load",
                      @"if ItemSend and ItemSend.RequireListItem then "
                      @"ItemSend.RequireListItem(1, 2000); return 'BAG_LOAD sent' end; "
                      @"return 'BAG_LOAD no-api'", &r) ||
        !strstr(r.result, "sent")) {
        ant_log_line("[LUA-UI] NV10 nap tui loi: %s", r.result);
        return NO;
    }
    int kinds = kindsBefore, stable = 0;
    for (int i = 0; i < 10 && !g_autoStop; i++) {
        if (!ant_lua_wait_ms(400)) break;
        int cur = -1;
        long long t[3] = {-1, -1, -1};
        if (!ant_lua_pub_tickets(t, &cur)) continue;
        tickets[0] = t[0]; tickets[1] = t[1]; tickets[2] = t[2];
        if (cur == kinds && cur > 0) {
            if (++stable >= 2) break;
        } else stable = 0;
        kinds = cur;
    }
    ant_log_line("[LUA-UI] NV10 nap tui ItemData: %d -> %d loai, "
                 "ve Thuong=%lld Trung=%lld Cao=%lld",
                 kindsBefore, kinds, tickets[0], tickets[1], tickets[2]);
    return tickets[0] >= 0;
}

static int run_daily10_lua(int remaining, int progressBefore) {
    // prepare PC: pubInfoMap (1002,3) biet luot mien phi; ve trong tui
    // qua ant_bag_counts (chi doc). Snippet BtnOnce tu guard chi phi
    // mien phi/ve x1 truoc khi an, khong bao gio an kim cuong.
    id pubMap = nil;
    id info = ant_query(1002, 3, "{}");
    if (info) {
        id content = dict_get(info, "content");
        pubMap = dict_get(content, "pubInfoMap");
        if (!pubMap) pubMap = dict_get(info, "pubInfoMap");
    }
    if ([pubMap isKindOfClass:[NSDictionary class]]) {
        for (int pool = 1; pool <= 4; pool++) {
            char key[8]; snprintf(key, sizeof(key), "%d", pool);
            id pinfo = dict_get(pubMap, key);
            if ([pinfo isKindOfClass:[NSDictionary class]])
                ant_log_line("[LUA-UI] NV10 pool %d: freeCount=%d",
                             pool, dict_int(pinfo, "freeCount", -1));
        }
    } else {
        ant_log_line("[LUA-UI] NV10 khong doc duoc pubInfoMap (1002,3), "
                     "dua vao FreeLabel tren bang de quyet mien phi");
    }
    if (!ant_lua_main_gate("NV10")) return ant_task_code_for_fail();
    int open = ant_lua_open_building(5008, NO, @"PubMainView(Clone)");
    if (open != ANT_TASK_OK) return open;
    static const int ways[6] = {1001, 1005, 1008, 1002, 1006, 1009};
    static const int poolOf[6] = {1, 3, 4, 1, 3, 4};
    static const long long ticketOf[6] = {0, 0, 0,
                                          12041001, 12041002, 12041003};
    BOOL exhausted[6] = {NO, NO, NO, NO, NO, NO};
    // Ve doc tu model game sau nap tui day (khong socket (5,1)).
    long long tickets[3] = {-1, -1, -1};
    BOOL bagLoaded = ant_lua_ensure_bag_loaded(tickets);
    for (int pool = 1; pool <= 4; pool++) {
        if (pool == 2) continue;
        char key[8]; snprintf(key, sizeof(key), "%d", pool);
        id pinfo = dict_get(pubMap, key);
        int freeCount = [pinfo isKindOfClass:[NSDictionary class]]
                            ? dict_int(pinfo, "freeCount", -1) : -1;
        int ti = pool == 1 ? 0 : (pool == 3 ? 1 : 2);
        ant_log_line("[LUA-UI] NV10 pool %d: free=%d ve %lld con=%lld",
                     pool, freeCount, ticketOf[ti + 3], tickets[ti]);
    }
    int done = 0;
    for (int round = 0; round < 3 && done < remaining; round++) {
        int hatched = 0;
        BOOL fatal = NO;
        for (int wi = 0; wi < 6 && done < remaining; wi++) {
            if (g_autoStop) return ANT_TASK_STOPPED;
            if (exhausted[wi]) continue;
            int way = ways[wi];
            BOOL freeWay = wi < 3;
            if (freeWay && [pubMap isKindOfClass:[NSDictionary class]]) {
                char key[8];
                snprintf(key, sizeof(key), "%d", poolOf[wi]);
                id pinfo = dict_get(pubMap, key);
                if ([pinfo isKindOfClass:[NSDictionary class]] &&
                    dict_has(pinfo, "freeCount") &&
                    dict_int(pinfo, "freeCount", 0) <= 0) {
                    exhausted[wi] = YES;
                    ant_log_line("[LUA-UI] NV10 pool %d het luot mien phi "
                                 "(way %d), bo qua", poolOf[wi], way);
                    continue;
                }
            }
            if (!freeWay) {
                // Doc lai ve tu model ngay truoc khi an (sau lan ap
                // truoc ve da giam); thieu thi bo pool nay, thu pool
                // khac con ve, khong an de game bao thieu vat pham.
                if (!bagLoaded || !ant_lua_pub_tickets(tickets, NULL)) {
                    exhausted[wi] = YES;
                    ant_log_line("[LUA-UI] NV10 khong doc duoc ve pool %d "
                                 "(way %d), bo qua khong an mu",
                                 poolOf[wi], way);
                    continue;
                }
                if (tickets[wi - 3] < 1) {
                    exhausted[wi] = YES;
                    ant_log_line("[LUA-UI] NV10 pool %d het ve %lld "
                                 "(con %lld), bo qua way %d, thu pool khac",
                                 poolOf[wi], ticketOf[wi],
                                 tickets[wi - 3], way);
                    continue;
                }
                ant_log_line("[LUA-UI] NV10 pool %d chon way %d ve %lld "
                             "con=%lld", poolOf[wi], way, ticketOf[wi],
                             tickets[wi - 3]);
            }
            if (!ant_lua_expect_panel(@"PubMainView(Clone)",
                                      "truoc khi chon loai trung")) {
                ant_log_line("[LUA-UI] NV10 UI sai truoc way %d, dung sach",
                             way);
                return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV10");
            }
            // chon pool BgSprite, thu lai 3 lan khi no-item/no-panel
            BOOL selected = NO;
            AntLuaResult r;
            for (int t = 0; t < 3 && !selected; t++) {
                int step = ant_lua_step_expect(
                    "pub-select", ant_snip_pub_select(poolOf[wi]),
                    "PUB_SELECT ok", &r, @"PubMainView(Clone)");
                if (step == ANT_STEP_OK) selected = YES;
                else if (strstr(r.result, "no-item") ||
                         strstr(r.result, "no-panel")) {
                    if (!ant_lua_wait_ms(300)) break;
                } else break;
            }
            if (!selected) {
                ant_log_line("[LUA-UI] NV10 chon pool %d (way %d) that bai: "
                             "%s, bo qua way", poolOf[wi], way, r.result);
                continue;
            }
            if (!ant_lua_wait_ms(400)) return ANT_TASK_STOPPED;
            {
                AntLuaResult ir;
                if (ant_lua_read("pub-info", ant_snip_named(@"PubInfo", kSnipPubInfo), &ir))
                    ant_log_line("[LUA-UI] NV10 way %d (%s) truoc khi an: %s",
                                 way, freeWay ? "mien phi" : "ve", ir.result);
            }
            if (!ant_lua_expect_panel(@"PubMainView(Clone)",
                                      "truoc khi an BtnOnce")) {
                return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV10");
            }
            int step = ant_lua_step_expect(
                "pub-draw",
                ant_snip_pub_draw(way, freeWay, ticketOf[wi]),
                "PUB_DRAW ok", &r, @"PubMainView(Clone)");
            if (step != ANT_STEP_OK) {
                if (strstr(r.result, "not-free") ||
                    strstr(r.result, "cost-mismatch") ||
                    strstr(r.result, "no-ticket")) {
                    exhausted[wi] = YES;
                    ant_log_line("[LUA-UI] NV10 way %d khong dung chi phi "
                                 "du kien (%s), khong an, thu way khac",
                                 way, r.result);
                    continue;
                }
                ant_log_line("[LUA-UI] NV10 an BtnOnce way %d that bai: %s, "
                             "dung sach", way, r.result);
                fatal = YES;
                break;
            }
            ant_log_line("[LUA-UI] NV10 da an ap way %d (%s)", way,
                         freeWay ? "mien phi" : "ve");
            if (!freeWay && tickets[wi - 3] > 0) tickets[wi - 3]--;
            ant_lua_wait_ms(200);
            ant_lua_pub_back_to_room();
            int progressed = -1;
            for (int p = 0; p < 6; p++) {
                if (!ant_lua_wait_ms(400)) break;
                int score, castle, status[64], progress[64];
                if (ant_daily_state(&score, &castle, status, progress)) {
                    progressed = progress[10] - progressBefore;
                    if (progressed > done) break;
                }
            }
            if (progressed <= done) {
                ant_log_line("[LUA-UI] NV10 an xong tien do chua tang "
                             "(done=%d doc=%d), dung khong an tiep",
                             done, progressed);
                return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV10");
            }
            done = progressed;
            hatched++;
        }
        if (fatal) return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV10");
        if (!hatched) break;
    }
    ant_lua_pub_tickets(tickets, NULL);
    ant_log_line("[LUA-UI] NV10 ap duoc %d/%d tien do %d/%d (mien phi "
                 "truoc, ve sau, khong mua ve); ve con Thuong=%lld "
                 "Trung=%lld Cao=%lld",
                 done, remaining, progressBefore + done,
                 progressBefore + remaining,
                 tickets[0], tickets[1], tickets[2]);
    if (done < remaining)
        ant_log_line("[LUA-UI] NV10 PARTIAL het luot mien phi/ve dung "
                     "duoc (con thieu %d), dung sach khong dung kim cuong",
                     remaining - done);
    return ant_lua_finish_item(done >= remaining ? ANT_TASK_OK
                                                  : ANT_TASK_PARTIAL,
                               "NV10");
}

static int run_daily35_lua(int remaining, int progressBefore) {
    (void)remaining; (void)progressBefore;
    // Bang dap an san QuizAnswers.h (101 cau); answer la so nguyen hang
    // so dua vao snippet, khong chuoi ngoai. Khong chac dap an thi khong an.
    id probe = ant_query(1028, 1, "{}");
    id subjectVal = walk_find(probe, "subjectId");
    int subject = subjectVal ? [subjectVal intValue] : 0;
    int answer = 0;
    for (unsigned i = 0; i < sizeof(kQuizAnswers)/sizeof(kQuizAnswers[0]); i++)
        if (kQuizAnswers[i].subject == subject) answer = kQuizAnswers[i].answer;
    if (!subject || !answer) {
        ant_log_line("[LUA-UI] NV35 subjectId=%d chua co dap an, bo qua "
                     "khong doan", subject);
        return ANT_TASK_OK;
    }
    if (!ant_lua_main_gate("NV35")) return ant_task_code_for_fail();
    int open = ant_lua_open_building(5005, YES, @"OnlineGiftFAQWin(Clone)");
    if (open != ANT_TASK_OK) return open;
    if (!ant_lua_expect_panel(@"OnlineGiftFAQWin(Clone)",
                              "truoc khi an dap an"))
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV35");
    // Doi chieu cau hoi trong bang vs (1028,1) truoc khi an (PC).
    int panelSubject = 0;
    for (int i = 0; i < 4 && !panelSubject; i++) {
        AntLuaResult r;
        if (ant_lua_read("quiz-question", ant_snip_named(@"QuizQuestion", kSnipQuizQuestion), &r) &&
            strstr(r.result, "QUIZ_Q ok"))
            panelSubject = ant_lua_result_int(&r, @"subjectId", 0);
        else if (i < 3 && !ant_lua_wait_ms(500))
            return ANT_TASK_STOPPED;
    }
    id probe2 = ant_query(1028, 1, "{}");
    id subject2Val = walk_find(probe2, "subjectId");
    int probeSubject = subject2Val ? [subject2Val intValue] : 0;
    if (!panelSubject || !probeSubject || panelSubject != probeSubject ||
        panelSubject != subject) {
        ant_log_line("[LUA-UI] NV35 cau hoi khong khop (bang=%d probe=%d "
                     "chuan bi=%d), khong an dap an",
                     panelSubject, probeSubject, subject);
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV35");
    }
    AntLuaResult r;
    if (ant_lua_step_expect("quiz-select", ant_snip_quiz_select(answer),
                            "QUIZ_SELECT ok", &r,
                            @"OnlineGiftFAQWin(Clone)") != ANT_STEP_OK) {
        ant_log_line("[LUA-UI] NV35 an o dap an %d that bai: %s, dung sach",
                     answer, r.result);
        return ant_lua_finish_item(ant_task_code_for_fail(), "NV35");
    }
    if (!ant_lua_wait_ms(300)) return ANT_TASK_STOPPED;
    if (ant_lua_step_expect("quiz-ok", ant_snip_named(@"QuizOk", kSnipQuizOk), "QUIZ_OK ok", &r,
                            @"OnlineGiftFAQWin(Clone)") != ANT_STEP_OK) {
        ant_log_line("[LUA-UI] NV35 an BtnOk that bai: %s, dung sach "
                     "(da tich dap an, khong fallback socket)", r.result);
        return ant_lua_finish_item(ANT_TASK_PARTIAL, "NV35");
    }
    ant_log_line("[LUA-UI] NV35 da an dap an %d + BtnOk (subjectId=%d)",
                 answer, subject);
    ant_lua_wait_ms(600);
    return ant_lua_finish_item(ANT_TASK_OK, "NV35");
}

// ---- NV khac chung minh an UI: gain_harvest + union_gift ----
static int run_gain_harvest_lua(void) {
    if (!ant_lua_main_gate("gain_harvest")) return ant_task_code_for_fail();
    int presses = 0, harvested = 0, unverified = 0;
    for (int i = 0; i < 12; i++) {
        if (g_luaDangerAbort) return ANT_TASK_DANGER;
        if (g_autoStop) return ANT_TASK_STOPPED;
        AntLuaResult st;
        if (!ant_lua_read("gain-state", ant_snip_named(@"GainState", kSnipGainState), &st) ||
            !strstr(st.result, "OTHER_STATE kind=d_gain")) {
            ant_log_line("[LUA-UI] gain_harvest khong doc duoc trang thai: "
                         "%s", st.result);
            return ant_task_code_for_fail();
        }
        int pop = ant_lua_result_int(&st, @"pop", -1);
        if (pop < 0) pop = ant_lua_result_int(&st, @"count", 0);
        if (pop <= 0) break;
        int poptotal = ant_lua_result_int(&st, @"poptotal", 0);
        AntLuaResult r;
        if (ant_lua_step_expect("gain-bubble", ant_snip_named(@"GainBubble", kSnipGainBubble),
                                "OTHERD_PRESS ok", &r,
                                @"__MAIN__") != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] gain_harvest con %d nha du nguong nhung "
                         "khong thay bong bong: %s", pop, r.result);
            return ant_task_code_for_fail();
        }
        presses++;
        if (!ant_lua_wait_ms(800)) return ANT_TASK_STOPPED;
        ant_lua_dismiss_popups(YES, 2, 100);
        AntLuaResult st2;
        int pop2 = pop;
        if (ant_lua_read("gain-state", ant_snip_named(@"GainState", kSnipGainState), &st2)) {
            pop2 = ant_lua_result_int(&st2, @"pop", -1);
            if (pop2 < 0) pop2 = ant_lua_result_int(&st2, @"count", pop);
        }
        if (pop2 < pop) {
            harvested += pop - pop2;
            ant_log_line("[LUA-UI] gain_harvest da thu %d nha (poptotal "
                         "truoc %d, con pop %d)", pop - pop2, poptotal, pop2);
        } else {
            unverified++;
            ant_log_line("[LUA-UI] gain_harvest an bong bong xong pop chua "
                         "giam (%d), thu lai toi da 2 lan", pop);
            if (unverified >= 2) break;
            if (!ant_lua_wait_ms(800)) return ANT_TASK_STOPPED;
        }
    }
    AntLuaResult st;
    int popLeft = -1, below = -1;
    if (ant_lua_read("gain-state", ant_snip_named(@"GainState", kSnipGainState), &st)) {
        popLeft = ant_lua_result_int(&st, @"pop", -1);
        if (popLeft < 0) popLeft = ant_lua_result_int(&st, @"count", 0);
        below = ant_lua_result_int(&st, @"below", -1);
        if (below < 0)
            below = ant_lua_result_int(&st, @"count", 0) - popLeft;
    }
    ant_log_line("[LUA-UI] gain_harvest: %d lan an, thu %d nha, con pop "
                 "%d, chua du nguong %d", presses, harvested, popLeft,
                 below);
    if (g_luaDangerAbort) return ANT_TASK_DANGER;
    if (popLeft > 0 && presses > 0) return ANT_TASK_PARTIAL;
    if (popLeft > 0) return ant_task_code_for_fail();
    return ANT_TASK_OK;
}

// other_press PC: expect panel -> an nut whitelist -> cho 600ms.
static BOOL ant_lua_other_press(NSString *panel, NSString *btn,
                                const char *label) {
    static const char *banned[] = {
        "DiamondSpeedBtn","MaterialDiamondSpeedBtn","ImmediatelySpeedBtn",
        "CashDonateBtn","BtnTen","GiftBuyBtn","btnBuyAndUse","BtnGold",
        "vipBtn","BtnFirstPay","fastGrowBtn","OnekeySpeed","hitIconBtn",
        "rootOutBtn","BtnCaptureOne","BtnCaptureMore","BtnBuyGift",
        "btnSpeed2","btnAdd","btnAutoMerge","superSendBtn","BtnBeastShop",
        "BtnMerge","BtnCancel","btn_buy"};
    for (unsigned i = 0; i < sizeof(banned)/sizeof(banned[0]); i++)
        if ([btn isEqualToString:NSSTR(banned[i])]) {
            ant_log_line("[LUA-UI] chan an nut %s (kim cuong/tra phi)",
                         banned[i]);
            return NO;
        }
    if (!ant_lua_expect_panel(panel, label)) return NO;
    AntLuaResult r;
    int step = ant_lua_step_expect("other-press",
                                   ant_snip_other_press(panel, btn),
                                   "OTHER_PRESS ok", &r, panel);
    if (step == ANT_STEP_OK) {
        ant_log_line("[LUA-UI] da an %s trong %s", [btn UTF8String],
                     [panel UTF8String]);
        ant_lua_wait_ms(600);
        return YES;
    }
    ant_log_line("[LUA-UI] an %s trong %s that bai: %s",
                 [btn UTF8String], [panel UTF8String], r.result);
    return NO;
}

static BOOL ant_lua_union_gift_state(int *tot, int *unrec, int *canDelete) {
    AntLuaResult r;
    if (!ant_lua_read("union-gift-state", ant_snip_named(@"UnionGiftState", kSnipUnionGiftState), &r) ||
        !strstr(r.result, "OTHER_STATE kind=union_gift"))
        return NO;
    if (tot) *tot = ant_lua_result_int(&r, @"tot", 0);
    if (unrec) *unrec = ant_lua_result_int(&r, @"unrec", 0);
    if (canDelete) *canDelete = ant_lua_result_int(&r, @"canDelete", 0);
    return YES;
}

static BOOL ant_lua_union_gift_open(void) {
    if (ant_lua_check_panel(@"UnionGift(Clone)")) return YES;
    if (!ant_lua_check_panel(@"UnionMain(Clone)")) {
        // chua o UnionMain: an UnionBtn tu man hinh chinh
        if (!ant_lua_main_gate("union_gift")) return NO;
        AntLuaResult r;
        if (ant_lua_step_expect("union-main", ant_snip_named(@"UnionMain", kSnipUnionMain),
                                "UNION_MAIN ok", &r,
                                @"__MAIN__") != ANT_STEP_OK) {
            ant_log_line("[LUA-UI] union_gift an UnionBtn that bai: %s",
                         r.result);
            return NO;
        }
        double end = ant_now_sec() + 6.0;
        while (!ant_lua_check_panel(@"UnionMain(Clone)")) {
            if (ant_now_sec() >= end) return NO;
            if (!ant_lua_wait_ms(300)) return NO;
        }
    }
    AntLuaResult r;
    if (ant_lua_step_expect("union-gift-entry", ant_snip_named(@"UnionGiftEntry", kSnipUnionGiftEntry),
                            "UNION_GIFT_ENTRY ok", &r,
                            @"UnionMain(Clone)") != ANT_STEP_OK) {
        ant_log_line("[LUA-UI] union_gift khong an duoc muc Qua "
                     "(pic_lianmengliwu): %s", r.result);
        return NO;
    }
    double end = ant_now_sec() + 6.0;
    while (!ant_lua_check_panel(@"UnionGift(Clone)")) {
        if (ant_now_sec() >= end) {
            ant_lua_expect_panel(@"UnionGift(Clone)", "mo bang Qua");
            return NO;
        }
        if (!ant_lua_wait_ms(300)) return NO;
    }
    return YES;
}

static int run_union_gift_lua(void) {
    if (!ant_lua_main_gate("union_gift")) return ant_task_code_for_fail();
    int result = ANT_TASK_OK;
    if (!ant_lua_union_gift_open()) {
        result = ant_task_code_for_fail();
        goto finish;
    }
    {
        int tot = 0, unrec = 0, canDelete = 0;
        for (int i = 0; i < 10; i++) {
            if (ant_lua_union_gift_state(&tot, &unrec, &canDelete) &&
                tot > 0)
                break;
            if (!ant_lua_wait_ms(400)) { result = ANT_TASK_STOPPED; goto finish; }
        }
        if (tot <= 0) {
            ant_log_line("[LUA-UI] union_gift chua co qua nao (0 qua)");
            goto finish;
        }
        int unrec0 = unrec;
        BOOL didWork = NO;
        if (unrec > 0) {
            BOOL claimedAll = NO;
            for (int t = 0; t < 4 && !claimedAll; t++) {
                if (ant_lua_other_press(@"UnionGift(Clone)", @"BtnGetAll",
                                        "truoc khi nhan tat ca qua"))
                    claimedAll = YES;
                else if (!ant_lua_wait_ms(500)) break;
            }
            if (claimedAll) {
                didWork = YES;
                ant_log_line("[LUA-UI] union_gift da an BtnGetAll (%d qua)",
                             unrec0);
                ant_lua_wait_ms(800);
                ant_lua_dismiss_popups(YES, 2, 100);
                for (int p = 0; p < 6; p++) {
                    int t2, u2, c2;
                    if (ant_lua_union_gift_state(&t2, &u2, &c2)) {
                        tot = t2; unrec = u2; canDelete = c2;
                    }
                    if (unrec <= 0) break;
                    if (!ant_lua_wait_ms(500)) break;
                }
            } else {
                ant_log_line("[LUA-UI] union_gift khong co BtnGetAll, nhan "
                             "tung qua (%d qua)", unrec0);
                BOOL reopened = NO;
                const char *tabs[2] = {"Toggle1", "Toggle2"};
                for (int tab = 0; tab < 2 && unrec > 0; tab++) {
                    if (g_autoStop) { result = ANT_TASK_STOPPED; goto finish; }
                    ant_lua_other_press(@"UnionGift(Clone)",
                                        NSSTR(tabs[tab]),
                                        "truoc khi doi tab qua");
                    AntLuaResult r;
                    ant_lua_step_expect("union-scroll",
                                        ant_snip_union_scroll(0.0),
                                        "UNION_SCROLL ok", &r,
                                        @"UnionGift(Clone)");
                    ant_lua_wait_ms(500);
                    double scrollAmt = 0.0;
                    int stuck = 0;
                    for (int i = 0; i < 120 && unrec > 0; i++) {
                        if (g_autoStop) {
                            result = ANT_TASK_STOPPED;
                            goto finish;
                        }
                        if (!ant_lua_expect_panel(@"UnionGift(Clone)",
                                                  "truoc khi nhan tung qua")) {
                            if (!reopened) {
                                reopened = YES;
                                ant_lua_back_to_main();
                                if (ant_lua_union_gift_open()) {
                                    ant_lua_other_press(
                                        @"UnionGift(Clone)",
                                        NSSTR(tabs[tab]),
                                        "doi tab sau mo lai");
                                    continue;
                                }
                            }
                            break;
                        }
                        AntLuaResult cr;
                        if (ant_lua_step_expect("union-claim",
                                                ant_snip_named(@"UnionGiftClaim", kSnipUnionGiftClaim),
                                                "UNION_CLAIM ok", &cr,
                                                @"UnionGift(Clone)")
                                != ANT_STEP_OK) {
                            if (scrollAmt < 1.0) {
                                scrollAmt += 0.25;
                                if (scrollAmt > 1.0) scrollAmt = 1.0;
                                AntLuaResult sr;
                                ant_lua_step_expect(
                                    "union-scroll",
                                    ant_snip_union_scroll(scrollAmt),
                                    "UNION_SCROLL ok", &sr,
                                    @"UnionGift(Clone)");
                                ant_log_line("[LUA-UI] union_gift cuon "
                                             "%.0f%% tim qua chua nhan",
                                             scrollAmt * 100);
                                ant_lua_wait_ms(600);
                                continue;
                            }
                            break;
                        }
                        didWork = YES;
                        int before = unrec;
                        ant_lua_wait_ms(700);
                        ant_lua_dismiss_popups(YES, 2, 100);
                        for (int p = 0; p < 5; p++) {
                            int t2, u2, c2;
                            if (ant_lua_union_gift_state(&t2, &u2, &c2)) {
                                tot = t2; unrec = u2; canDelete = c2;
                            }
                            if (unrec < before) break;
                            if (!ant_lua_wait_ms(500)) break;
                        }
                        if (unrec < before) {
                            stuck = 0;
                            ant_log_line("[LUA-UI] union_gift da nhan tung "
                                         "qua, con %d chua nhan", unrec);
                        } else if (scrollAmt < 1.0) {
                            scrollAmt += 0.25;
                            if (scrollAmt > 1.0) scrollAmt = 1.0;
                            AntLuaResult sr;
                            ant_lua_step_expect(
                                "union-scroll",
                                ant_snip_union_scroll(scrollAmt),
                                "UNION_SCROLL ok", &sr,
                                @"UnionGift(Clone)");
                            ant_lua_wait_ms(600);
                            stuck = 0;
                        } else if (++stuck >= 3) {
                            break;
                        }
                    }
                }
            }
            int t2, u2, c2;
            if (ant_lua_union_gift_state(&t2, &u2, &c2)) {
                tot = t2; unrec = u2; canDelete = c2;
            }
            ant_log_line("[LUA-UI] union_gift nhan xong: con %d/%d qua chua "
                         "nhan", unrec, unrec0);
            if (unrec > 0 && unrec >= unrec0) result = ANT_TASK_PARTIAL;
        }
        if (canDelete > 0 || didWork) {
            BOOL cleared = NO;
            for (int attempt = 0; attempt < 2 && !cleared; attempt++) {
                if (!ant_lua_check_panel(@"UnionGift(Clone)")) {
                    int t2, u2, c2;
                    if (ant_lua_union_gift_state(&t2, &u2, &c2) && c2 <= 0) {
                        cleared = YES;
                        break;
                    }
                    ant_lua_back_to_main();
                    if (!ant_lua_union_gift_open()) continue;
                }
                if (!ant_lua_other_press(@"UnionGift(Clone)", @"BtnClear",
                                         "truoc khi xoa qua cu")) {
                    int t2, u2, c2;
                    if (ant_lua_union_gift_state(&t2, &u2, &c2) && c2 <= 0)
                        cleared = YES;
                    continue;
                }
                ant_lua_wait_ms(800);
                ant_lua_dismiss_popups(YES, 2, 100);
                for (int p = 0; p < 6; p++) {
                    int t2, u2, c2;
                    if (ant_lua_union_gift_state(&t2, &u2, &c2)) {
                        if (t2 < tot || c2 <= 0) { cleared = YES; break; }
                    }
                    if (!ant_lua_wait_ms(500)) break;
                }
                if (!cleared) {
                    int t2, u2, c2;
                    if (ant_lua_union_gift_state(&t2, &u2, &c2) && c2 <= 0)
                        cleared = YES;
                }
            }
            ant_log_line("[LUA-UI] union_gift BtnClear cleared=%d", cleared);
            if (!cleared && result == ANT_TASK_OK)
                result = ANT_TASK_PARTIAL;
        }
    }
finish:
    if (!ant_lua_back_to_main()) {
        ant_log_line("[LUA-UI] union_gift chua dong sach bang/ve man hinh "
                     "chinh");
        if (result == ANT_TASK_OK) result = ANT_TASK_PARTIAL;
    }
    return result;
}

// ---- Capability + chon duong chay + guard kim cuong ----
typedef int (*AntLuaDailyFn)(int remaining, int progressBefore);
typedef int (*AntLuaOtherFn)(void);
typedef struct {
    const char *itemId;
    AntLuaDailyFn dailyFn;
    AntLuaOtherFn otherFn;
    BOOL defaultLua;
    BOOL fallbackSocket;
} AntLuaCap;
static const AntLuaCap kLuaCaps[] = {
    {"daily_37", run_daily37_lua, NULL, YES, YES},
    {"daily_11", run_daily11_lua, NULL, YES, YES},
    {"daily_20", run_daily20_lua, NULL, YES, YES},
    {"daily_19", run_daily19_lua, NULL, YES, YES},
    {"daily_35", run_daily35_lua, NULL, YES, YES},
    {"daily_10", run_daily10_lua, NULL, YES, YES},
    {"gain_harvest_auto", NULL, run_gain_harvest_lua, YES, YES},
    {"union_gift_auto", NULL, run_union_gift_lua, YES, YES},
};
static const AntLuaCap *ant_lua_cap(NSString *itemId) {
    for (unsigned i = 0; i < sizeof(kLuaCaps)/sizeof(kLuaCaps[0]); i++)
        if ([itemId isEqualToString:NSSTR(kLuaCaps[i].itemId)])
            return &kLuaCaps[i];
    return NULL;
}
// Mac dinh Lua UI khi cau san sang (dot 1); run_mode=socket o thong so
// muc, hoac lua_ui_enabled=0 o _global, thi ve socket.
static int ant_item_mode(NSString *itemId) {
    const AntLuaCap *cap = ant_lua_cap(itemId);
    if (!cap) return ANT_MODE_SOCKET;
    if (!ant_param_bool(@"_global", @"lua_ui_enabled", YES))
        return ANT_MODE_SOCKET;
    NSString *mode = ant_param(itemId, @"run_mode", nil);
    if (mode) {
        if ([mode isEqualToString:@"lua"]) return ANT_MODE_LUA;
        if ([mode isEqualToString:@"socket"]) return ANT_MODE_SOCKET;
    }
    return cap->defaultLua ? ANT_MODE_LUA : ANT_MODE_SOCKET;
}

// Do kim cuong truoc/sau moi muc Lua; giam bat ngo -> dung ca luot.
// Cau chua san sang (khong doc duoc kim cuong truoc khi an) ->
// NOT_READY de caller fallback socket.
static int ant_run_lua_guarded(NSString *itemId, int tid, int remaining,
                               int progressBefore) {
    const AntLuaCap *cap = ant_lua_cap(itemId);
    if (!cap) return ANT_TASK_NOT_READY;
    if (!g_luaRunnerReady) return ANT_TASK_NOT_READY;
    g_luaPressedInItem = NO;
    g_luaDangerAbort = NO;
    g_luaItemDeadline = ant_now_sec() + 120.0;
    long long kc0 = ant_lua_crystal();
    if (kc0 < 0) {
        g_luaItemDeadline = 0;
        ant_log_line("[LUA-UI] %s: cau Lua chua san sang (khong doc duoc "
                     "kim cuong), chua an gi", [itemId UTF8String]);
        return ANT_TASK_NOT_READY;
    }
    ant_log_line("[LUA-UI] %s bat dau Lua UI, kim cuong truoc %lld, "
                 "playerId %s", [itemId UTF8String], kc0,
                 g_playerId[0] ? g_playerId : "?");
    int code;
    if (cap->dailyFn)
        code = cap->dailyFn(remaining, progressBefore);
    else
        code = cap->otherFn();
    (void)tid;
    g_luaItemDeadline = 0;
    long long kc1 = ant_lua_crystal();
    if (g_luaDangerAbort) code = ANT_TASK_DANGER;
    ant_log_line("[LUA-UI] %s xong code=%d pressed=%d danger=%d "
                 "kim cuong %lld->%lld",
                 [itemId UTF8String], code, g_luaPressedInItem,
                 g_luaDangerAbort, kc0, kc1);
    if (kc1 >= 0 && kc1 < kc0) {
        ant_log_line("[LUA-UI] KIM CUONG GIAM %lld->%lld o muc %s, dung ca "
                     "luot (ngoai NV29/NV12 da duyet, dot nay khong port "
                     "2 muc do qua Lua)", kc0, kc1, [itemId UTF8String]);
        g_autoStop = YES;
        ant_lua_cancel_pending();
        return ANT_TASK_PARTIAL;
    }
    return code;
}

static void ant_run_task(int tid, int remaining) {
    char payload[4096];
    NSString *itemId = [NSString stringWithFormat:@"daily_%d", tid];
    switch (tid) {
    case 1: {
        long long buildingId = [ant_param(itemId, @"building_id", nil) longLongValue];
        if (buildingId <= 0) {
            ant_log_line("[AUTO] NV1 chua nhap building_id o thong so, khong tu chon nha");
            break;
        }
        snprintf(payload, sizeof(payload), "{\"id\":%lld,\"queueId\":0}", buildingId);
        ant_step(tid, 4, 4, payload);
        break;
    }
    case 2: {
        long long techId = [ant_param(itemId, @"tech_id", nil) longLongValue];
        if (techId <= 0) {
            ant_log_line("[AUTO] NV2 chua nhap tech_id o thong so, khong tu chon cong nghe");
            break;
        }
        id resp = ant_query(8, 1, "{}");
        int queueId = -1;
        for (id d in all_dicts(resp)) {
            if ((dict_has(d, "queueIndex") || dict_has(d, "index")) &&
                !dict_has(d, "techId") && !dict_has(d, "playerQueueId")) {
                queueId = dict_int(d, "queueIndex", dict_int(d, "index", -1));
                break;
            }
        }
        if (queueId < 0) { ant_log_line("[AUTO] NV2 khong co hang cho nghien cuu trong"); break; }
        snprintf(payload, sizeof(payload), "{\"techId\":%lld,\"queueId\":%d}",
                 techId, queueId);
        ant_step(tid, 8, 2, payload);
        break;
    }
    case 3: case 4: case 5: case 6:
        run_train_task(tid, remaining);
        break;
    case 10: { // pub draw: free ways first, then ticket ways with bag check
        static const int freeWays[3] = {1001, 1005, 1008};
        static const int ticketWays[3] = {1002, 1006, 1009};
        static const long long tickets[3] = {12041001, 12041002, 12041003};
        int done = 0;
        for (int cycle = 0; cycle < remaining + 1 && done < remaining && !g_autoStop; cycle++) {
            int before = done;
            for (int i = 0; i < 3 && done < remaining && !g_autoStop; i++) {
                snprintf(payload, sizeof(payload), "{\"way\":%d}", freeWays[i]);
                if (ant_step(tid, 1002, 1, payload) == 0) done++;
            }
            if (done == before) break;
        }
        if (done < remaining && !g_autoStop) {
            NSDictionary *bag = ant_bag_counts();
            for (int i = 0; i < 3 && done < remaining && !g_autoStop; i++) {
                while (done < remaining && bag_get(bag, tickets[i]) > 0 && !g_autoStop) {
                    snprintf(payload, sizeof(payload), "{\"way\":%d}", ticketWays[i]);
                    if (ant_step(tid, 1002, 1, payload) != 0) break;
                    done++;
                    bag = ant_bag_counts();
                }
            }
        }
        ant_log_line("[AUTO] NV10 ap duoc %d/%d (mien phi truoc, ve sau, khong mua ve)",
                     done, remaining);
        break;
    }
    case 11:
        ant_step(tid, 83, 2, "{\"rank\":1,\"type\":1}");
        break;
    case 12: { // upgrade Red Head ant, never reset (10 crystals)
        id r = ant_query(1001, 1, "{}");
        long long heroId = 0;
        for (id d in all_dicts(r)) {
            if (dict_int(d, "heroBaseId", -1) == 10006) {
                heroId = dict_has(d, "heroId") ? dict_ll(d, "heroId", 0)
                                               : dict_ll(d, "id", 0);
                if (heroId) break;
            }
        }
        if (!heroId) { ant_log_line("[AUTO] NV12 khong tim thay Kien Dau Do (10006)"); break; }
        for (int i = 0; i < remaining && !g_autoStop; i++) {
            snprintf(payload, sizeof(payload), "{\"heroId\":%lld}", heroId);
            if (ant_step(tid, 1001, 3, payload) != 0) {
                ant_log_line("[AUTO] NV12 nang cap loi (kien chua reset thi can anh "
                             "duyet rieng 10 kim cuong, auto khong reset)");
                break;
            }
        }
        break;
    }
    case 13: case 28: case 33:
        run_strength_task(tid);
        break;
    case 14:
        run_dragon_cave(tid);
        break;
    case 19: {
        id r = ant_query(1005, 1, "{}");
        int freeCount = 0;
        id fc = walk_find(r, "freeCount");
        if (fc) freeCount = [fc intValue];
        id freeMap = walk_find(r, "freeRewardCountMap");
        int bestType = 1, bestFree = freeCount;
        if ([freeMap isKindOfClass:[NSDictionary class]]) {
            const char *keys[4] = {"1", "2", "4", "5"};
            for (int i = 0; i < 4; i++) {
                int v = dict_int(freeMap, keys[i], 0);
                if (v > bestFree) { bestFree = v; bestType = keys[i][0] - '0'; }
            }
        }
        if (bestFree <= 0) { ant_log_line("[AUTO] NV19 het luot mien phi"); break; }
        int count = remaining < bestFree ? remaining : bestFree;
        snprintf(payload, sizeof(payload),
                 "{\"rewardType\":%d,\"count\":%d}", bestType, count);
        ant_step(tid, 1005, 2, payload);
        break;
    }
    case 20:
        ant_step(tid, 17, 3, "{\"pluginsType\":0}");
        break;
    case 21: {
        id r = ant_query(99, 1, "{}");
        id content = dict_get(r, "content");
        if (![content isKindOfClass:[NSDictionary class]]) content = r;
        int hot = dict_int(content, "recommendTechId", 0);
        int avail = dict_int(content, "contributeAmount", -1);
        if (avail < 0) avail = dict_int(content, "contributeAmoutn", -1);
        if (!hot) { ant_log_line("[AUTO] NV21 khong co recommendTechId"); break; }
        int need = remaining;
        if (avail >= 0 && avail < need) need = avail;
        if (need < remaining) {
            // top up water from bag chests only if they cover the shortfall
            long long shortfall = (long long)(remaining - need) * 2000;
            NSDictionary *bag = ant_bag_counts();
            static const long long waterPacks[16] = {
                11001401,11001402,11001403,11001404,11001405,11001406,11001407,11001408,
                11001409,11001410,11001411,11001412,11001413,11001414,11001415,11001416};
            static const long long waterVals[16] = {
                200,1000,1500,2000,2500,3000,3500,4000,5000,6000,7000,10000,
                50000,500000,1500000,150000};
            long long total = 0;
            for (int i = 0; i < 16; i++) total += bag_get(bag, waterPacks[i]) * waterVals[i];
            if (total >= shortfall) {
                long long left = shortfall;
                for (int i = 15; i >= 0 && left > 0; i--) {
                    long long have = bag_get(bag, waterPacks[i]);
                    if (have <= 0) continue;
                    long long take = left / waterVals[i];
                    if (take > have) take = have;
                    if (take > 0) {
                        snprintf(payload, sizeof(payload),
                                 "{\"itemId\":%lld,\"count\":%lld}", waterPacks[i], take);
                        ant_step(tid, 5, 14, payload);
                        left -= take * waterVals[i];
                    }
                }
                if (left > 0) { // smallest pack to cover remainder
                    for (int i = 0; i < 16; i++) {
                        if (bag_get(bag, waterPacks[i]) > 0 && waterVals[i] >= left) {
                            snprintf(payload, sizeof(payload),
                                     "{\"itemId\":%lld,\"count\":1}", waterPacks[i]);
                            ant_step(tid, 5, 14, payload);
                            break;
                        }
                    }
                }
                id r2 = ant_query(99, 1, "{}");
                id c2 = dict_get(r2, "content");
                if (![c2 isKindOfClass:[NSDictionary class]]) c2 = r2;
                avail = dict_int(c2, "contributeAmount", avail);
                need = remaining;
                if (avail >= 0 && avail < need) need = avail;
            } else {
                ant_log_line("[AUTO] NV21 ruong nuoc khong du bu, khong dung ruong nao");
            }
        }
        while (need > 0 && !g_autoStop) {
            int n = need > 4 ? 4 : need;
            snprintf(payload, sizeof(payload), "{\"techId\":%d,\"count\":%d}", hot, n);
            if (ant_step(tid, 99, 9, payload) != 0) break;
            need -= n;
        }
        ant_query(99, 1, "{}"); // refresh donate count
        break;
    }
    case 24: case 25: case 26: case 27:
        run_world_collect(tid, remaining);
        break;
    case 29:
        run_gain_boost(tid);
        break;
    case 30:
        run_shop_picks(tid, itemId, 0);
        break;
    case 31:
        run_shop_picks(tid, itemId, 1);
        break;
    case 32:
        run_hero_duel(tid, remaining);
        break;
    case 34:
        run_union_shop(tid);
        break;
    case 35: {
        id r = ant_query(1028, 1, "{}");
        id subjectVal = walk_find(r, "subjectId");
        int subject = subjectVal ? [subjectVal intValue] : 0;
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
    case 36:
        run_hunt(tid, remaining);
        break;
    case 37: {
        id r = ant_query(1503, 1, "{}");
        BOOL ready = NO;
        for (id d in all_dicts(r))
            if (dict_has(d, "status") && dict_has(d, "level") &&
                dict_int(d, "status", -1) == 1) ready = YES;
        if (ready) ant_step(tid, 1503, 5, "{}");
        else ant_log_line("[AUTO] NV37 cay chua san sang thu hoach");
        break;
    }
    case 39:
        run_mission(tid);
        break;
    case 40:
        run_arena_war(tid, remaining);
        break;
    case 41: { // claim finished farm tasks only; roll (1522,4) is blocked
        id r = ant_query(1522, 2, "{}");
        int claimed = 0;
        NSMutableSet *seen = [NSMutableSet set];
        for (id d in all_dicts(r)) {
            if (claimed >= remaining || g_autoStop) break;
            if (dict_int(d, "taskStatus", -1) != 3) continue;
            long long ftid = dict_has(d, "id") ? dict_ll(d, "id", 0)
                                               : dict_ll(d, "taskId", 0);
            if (!ftid || [seen containsObject:[NSNumber numberWithLongLong:ftid]]) continue;
            [seen addObject:[NSNumber numberWithLongLong:ftid]];
            snprintf(payload, sizeof(payload), "{\"id\":%lld}", ftid);
            if (ant_step(tid, 1522, 3, payload) == 0) claimed++;
        }
        if (!claimed)
            ant_log_line("[AUTO] NV41 chua co nhiem vu trang trai xong de linh "
                         "(khong roll kim cuong)");
        break;
    }
    case 42: {
        int done = run_adventure_loop(tid, remaining);
        ant_log_line("[AUTO] NV42 ren duoc %d/%d", done, remaining);
        break;
    }
    default:
        ant_log_line("[AUTO] NV%d chua ho tro socket, bo qua", tid);
        break;
    }
}

// run selected daily tasks (array of NSNumber tid) in contract order:
// chains contiguous, NV40 before NV32, NV36 before NV24-27.
static void ant_daily_run_selected(NSArray *selected) {
    static const int order[] = {1,2,3,4,5,6,10,11,12,13,28,33,14,19,20,21,
                                29,30,31,34,35,37,39,40,32,36,24,25,26,27,41,42};
    int score, castle, status[64], progress[64];
    ant_auto_status("Đang đọc danh sách nhiệm vụ ngày...");
    if (!ant_daily_state(&score, &castle, status, progress)) {
        ant_auto_status("Không đọc được (102,1), xem log");
        ant_log_line("[AUTO] khong doc duoc (102,1)");
        return;
    }
    ant_log_line("[AUTO] NV ngay: diem=%d thanh lv%d", score, castle);
    for (unsigned oi = 0; oi < sizeof(order)/sizeof(int) && !g_autoStop; oi++) {
        int tid = order[oi];
        if (![selected containsObject:[NSNumber numberWithInt:tid]]) continue;
        const AntDailyDef *def = daily_def(tid);
        if (!def || !def->supported) continue;
        if (status[tid] < 0 || status[tid] == 3 || status[tid] == 4) {
            ant_log_line("[AUTO] NV%d da xong/chua mo, bo qua", tid);
            continue;
        }
        if (castle >= 0 && castle < def->castle) {
            ant_log_line("[AUTO] NV%d can thanh lv%d (hien %d), bo qua",
                         tid, def->castle, castle);
            continue;
        }
        int remaining = def->goal - progress[tid];
        if (remaining <= 0) continue;
        char what[64];
        snprintf(what, sizeof(what), "NV%d", tid);
        if (def->dest > 0 && !ant_gate_allows(def->dest, what)) continue;
        ant_auto_status("Đang làm NV%d (%d/%d)...", tid, progress[tid], def->goal);
        {
            NSString *itemId =
                [NSString stringWithFormat:@"daily_%d", tid];
            int progressBefore = progress[tid];
            if (ant_item_mode(itemId) == ANT_MODE_LUA) {
                int code = ant_run_lua_guarded(itemId, tid, remaining,
                                               progressBefore);
                if (code == ANT_TASK_NOT_READY &&
                    ant_lua_cap(itemId)->fallbackSocket && !g_autoStop) {
                    ant_log_line("[AUTO] NV%d Lua chua san sang (chua an "
                                 "gi), chay socket", tid);
                    ant_run_task(tid, remaining);
                } else if (code == ANT_TASK_DANGER) {
                    ant_log_line("[AUTO] NV%d dung vi shop nap/UI sai, "
                                 "khong fallback socket", tid);
                } else if (code == ANT_TASK_PARTIAL) {
                    ant_log_line("[AUTO] NV%d Lua PARTIAL (da an), khong "
                                 "fallback socket tranh trung lenh", tid);
                } else if (code == ANT_TASK_STOPPED) {
                    ant_log_line("[AUTO] NV%d Lua dung giua chung", tid);
                }
            } else {
                ant_run_task(tid, remaining);
            }
            usleep(300000);
            int s3, c3, st3[64], pr3[64];
            if (ant_daily_state(&s3, &c3, st3, pr3))
                ant_log_line("[AUTO] NV%d tien do %d -> %d/%d (delta %d)",
                             tid, progressBefore, pr3[tid], def->goal,
                             pr3[tid] - progressBefore);
        }
        // refresh progress for later tasks in the same run
        int s2, c2, st2[64], pr2[64];
        if (ant_daily_state(&s2, &c2, st2, pr2)) {
            score = s2; castle = c2;
            memcpy(status, st2, sizeof(status));
            memcpy(progress, pr2, sizeof(progress));
        }
    }
    ant_auto_status("Đang nhận điểm + rương cuối lượt...");
    // Cuoi luot: ve main, an that nut NV -> Personal -> nhan diem +
    // ruong tren panel (ke ca khi Dung). UI claim fail thi fallback
    // claim socket hien tai va log ro. Khong nhan diem giua chung.
    if (!ant_lua_claim_end_ui()) {
        ant_log_line("[AUTO] claim UI khong xong, fallback claim socket "
                     "(102,4)/(102,3)");
        ant_claim_end();
    }
}

// ---- other tasks ----
typedef struct {
    const char *id; const char *name; int dest; int supported; // 1 full, 2 partial, 0 no
    const char *note;
} AntOtherDef;
static const AntOtherDef kOther[] = {
    {"shop_dragonlair","Mua vật phẩm Shop Tối",89,1,"Chưa chọn món ở ⚙ thì không mua"},
    {"shop_arena","Mua vật phẩm Shop Đấu trường",1008,1,"Chưa chọn món ở ⚙ thì không mua"},
    {"st_auto","Đặc huấn: treo máy + tăng tốc miễn phí + khiêu chiến",1286,1,""},
    {"snail_auto","Khí Quản: chăm sóc miễn phí",1088,1,"Chỉ khi chắc còn lượt miễn phí"},
    {"he_auto","Kế Thừa: nhận & sản xuất Nhựa + chế tạo + quà 50 lần",1043,1,"Không rèn ngay bằng kim cương"},
    {"ladybug_info","Bọ Rùa: tự mua gói tài nguyên",22,1,"Chỉ ô giftId=0 trả bằng tài nguyên"},
    {"insect_farm_auto","Trang Trại Côn Trùng: thu hoạch + ấp trứng + đặc quyền + giúp đồng minh",1522,1,"Không roll kim cương"},
    {"union_gift_auto","Quà Liên Minh: nhận tất cả + xóa quà cũ",16,1,""},
    {"gain_harvest_auto","Nhà tài nguyên: thu hoạch toàn bộ",1006,1,""},
    {"minewar_auto","Mỏ Thịt Bọ Ngựa: chiếm mỏ & thu hoạch",119,1,""},
    {"beast_manor_auto","Hang Thú Săn: nhận thưởng & đội khám phá đến hạn",1300,2,"Thu Nhận miễn phí + phái đội mới cần cấu hình game, chưa socket"},
    {"eco_sim_auto","Mô Phỏng Sinh Thái: nhận thưởng",1300,2,"Ghép/sản xuất/giao đơn/chỉ-EXP cần config game, chưa socket"},
    {"wargod_dispatch_auto","Nhiệm vụ Phái Cử: nhận thưởng + hỗ trợ + phái cử + cướp",1282,1,"Roll chỉ bằng vé có sẵn"},
    {"pheromone_auto","Pheromone: lĩnh thưởng nhiệm vụ đã xong",1508,2,"Phần làm nhiệm vụ cần Lua/UI, socket chỉ lĩnh thưởng"},
    {"adventure_auto","Rèn Luyện: rèn hết thể lực đang có",1238,1,"Gặp mini-game thì dừng"},
    {"tree_dead_train_auto","Gốc Cây: huấn luyện theo điểm tử trận",116,0,"Chưa socket được, cần làm trong game/Lua"},
};
#define ANT_OTHER_COUNT (sizeof(kOther)/sizeof(kOther[0]))

static int grade_of_task(long long taskBaseId) {
    if (taskBaseId >= 1000) return 3;
    long long tail = taskBaseId % 100;
    if (tail >= 11) return 3;
    if (tail >= 6) return 2;
    return 1;
}

static void run_other_task(NSString *oid) {
    char payload[4096];
    if ([oid isEqualToString:@"shop_dragonlair"]) {
        run_shop_picks(30, oid, 0);
    } else if ([oid isEqualToString:@"shop_arena"]) {
        run_shop_picks(31, oid, 1);
    } else if ([oid isEqualToString:@"st_auto"]) {
        int res = -999;
        id resp = ant_step_resp(0, 1286, 1, "{}", &res);
        if (res != 0) { ant_log_line("[AUTO] Dac huan chua mo/loi result=%d", res); return; }
        int passId = dict_int(walk_find(resp, "passId") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "passId") forKey:@"v"] : nil,
            "v", 0);
        int speedNum = dict_int(walk_find(resp, "speedNum") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "speedNum") forKey:@"v"] : nil,
            "v", -1);
        ant_step(0, 1286, 4, "{}");
        if (speedNum == 0) ant_step(0, 1286, 5, "{}");
        snprintf(payload, sizeof(payload), "{\"passId\":%d,\"lineup\":0}", passId + 1);
        ant_step(0, 1286, 3, payload);
    } else if ([oid isEqualToString:@"snail_auto"]) {
        int res = -999;
        id resp = ant_step_resp(0, 1088, 30, "{}", &res);
        if (res != 0) { ant_log_line("[AUTO] Khi Quan loi/chua mo result=%d", res); return; }
        long long freeTime = dict_ll(walk_find(resp, "freeTime") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "freeTime") forKey:@"v"] : nil,
            "v", -1);
        int freeCount = -1;
        const char *keys[3] = {"freeCount", "freeNum", "freeTimes"};
        for (int i = 0; i < 3; i++) {
            id v = walk_find(resp, keys[i]);
            if (v) freeCount = [v intValue];
        }
        long long now = (long long)time(NULL);
        BOOL sure = freeCount > 0 || freeTime == 0 ||
                    (freeTime > 0 && freeTime < now - 24 * 3600) ||
                    (freeTime > 100000000000LL && freeTime / 1000 < now - 24 * 3600);
        if (!sure) {
            ant_log_line("[AUTO] Khi Quan khong chac con luot mien phi, bo qua");
            return;
        }
        ant_step(0, 1088, 31, "{\"type\":1}");
    } else if ([oid isEqualToString:@"he_auto"]) {
        id resp = ant_query(1043, 2, "{}");
        if (!resp) { ant_log_line("[AUTO] Ke Thua khong doc duoc (1043,2)"); return; }
        long long now = (long long)time(NULL);
        long long matEnd = 0, prodEnd = 0;
        int productCount = 0;
        for (id d in all_dicts(resp)) {
            id mat = dict_get(d, "materialProductDto");
            if ([mat isKindOfClass:[NSDictionary class]])
                matEnd = dict_ll(mat, "endTime", 0);
            id prod = dict_get(d, "productDto");
            if ([prod isKindOfClass:[NSDictionary class]])
                prodEnd = dict_ll(prod, "endTime", 0);
            if (dict_has(d, "productCount"))
                productCount = dict_int(d, "productCount", 0);
        }
        if (matEnd > 0 && matEnd <= now) ant_step(0, 1043, 5, "{\"itemId\":44001201}");
        if (matEnd <= now) ant_step(0, 1043, 3, "{\"itemId\":44001201}");
        if (prodEnd > 0 && prodEnd <= now) ant_step(0, 1043, 7, "{\"itemId\":44001201}");
        if (prodEnd <= now) ant_step(0, 1043, 6, "{\"itemId\":44001201}");
        if (productCount >= 50) ant_step(0, 1043, 19, "{}");
    } else if ([oid isEqualToString:@"ladybug_info"]) {
        id resp = ant_query(22, 1, "{}");
        if (!resp) { ant_log_line("[AUTO] Bo Rua khong doc duoc (22,1)"); return; }
        NSMutableArray *cells = [NSMutableArray array];
        for (id d in all_dicts(resp)) {
            if (dict_has(d, "giftId") && dict_has(d, "cost") && dict_has(d, "id"))
                [cells addObject:d];
        }
        [cells sortUsingComparator:^NSComparisonResult(id a, id b) {
            long long ca = dict_ll(dict_get(a, "cost"), "count", 0);
            long long cb = dict_ll(dict_get(b, "cost"), "count", 0);
            return ca < cb ? NSOrderedAscending : NSOrderedDescending;
        }];
        NSDictionary *bag = nil;
        for (id cell in cells) {
            if (g_autoStop) break;
            if (dict_ll(cell, "giftId", -1) != 0) continue;
            id hasReceive = dict_get(cell, "hasReceive");
            id hasLock = dict_get(cell, "hasLock");
            if (hasReceive && [hasReceive boolValue]) continue;
            if (hasLock && [hasLock boolValue]) continue;
            id cost = dict_get(cell, "cost");
            int costType = dict_int(cost, "type", 0);
            long long costCount = dict_ll(cost, "count", 0);
            if (costType != 1 && costType != 2 && costType != 4 && costType != 5)
                continue;
            long long cellId = dict_ll(cell, "id", 0);
            snprintf(payload, sizeof(payload), "{\"id\":%lld}", cellId);
            int res = ant_step(0, 22, 3, payload);
            if (res != 0) {
                // top up resource from bag packs, retry once
                if (!bag) bag = ant_bag_counts();
                static const int packCode[6] = {0,100,300,0,400,500};
                static const long long packVals[4][16] = {
                    {100,1000,1500,2000,2500,3000,3500,4000,5000,6000,7000,10000,50000,500000,1500000,150000},
                    {100,1000,1500,2000,2500,3000,3500,4000,5000,6000,7000,10000,50000,500000,1500000,150000},
                    {200,1000,1500,2000,2500,3000,3500,4000,5000,6000,7000,10000,50000,500000,1500000,150000},
                    {50,300,500,2500,3000,6000,7000,8000,9000,10000,20000,50000,500000,1500000,150000,0}};
                int vi = costType == 1 ? 0 : (costType == 2 ? 1 : (costType == 4 ? 2 : 3));
                long long left = costCount;
                for (int prefix = 0; prefix < 2 && left > 0; prefix++) {
                    long long base = (prefix == 0 ? 11001000LL : 12001000LL) + packCode[costType];
                    for (int i = 15; i >= 0 && left > 0; i--) {
                        long long packId = base + i;
                        long long have = bag_get(bag, packId);
                        if (have <= 0 || packVals[vi][i] <= 0) continue;
                        long long take = left / packVals[vi][i];
                        if (take > have) take = have;
                        if (take > 0) {
                            snprintf(payload, sizeof(payload),
                                     "{\"itemId\":%lld,\"count\":%lld}", packId, take);
                            ant_step(0, 5, 2, payload);
                            left -= take * packVals[vi][i];
                        }
                    }
                }
                snprintf(payload, sizeof(payload), "{\"id\":%lld}", cellId);
                ant_step(0, 22, 3, payload);
            }
        }
    } else if ([oid isEqualToString:@"insect_farm_auto"]) {
        BOOL privilege = ant_param_bool(oid, @"do_privilege", YES);
        BOOL harvest = ant_param_bool(oid, @"do_harvest", YES);
        BOOL hatch = ant_param_bool(oid, @"do_hatch", YES);
        BOOL appease = ant_param_bool(oid, @"do_appease", YES);
        if (privilege) { ant_query(1522, 5, "{}"); ant_step(0, 1522, 17, "{}"); }
        if (harvest) ant_step(0, 1522, 28, "{}");
        id farm = ant_query(1522, 1, "{}");
        if (hatch && farm) {
            NSMutableSet *occupied = [NSMutableSet set];
            for (id d in all_dicts(farm)) {
                id posMap = dict_get(d, "positionMap");
                if ([posMap isKindOfClass:[NSDictionary class]]) {
                    for (id posKey in [posMap allKeys]) {
                        id slot = [posMap objectForKey:posKey];
                        if ([slot isKindOfClass:[NSDictionary class]] &&
                            dict_ll(slot, "insectEggId", 0) > 0)
                            [occupied addObject:[NSNumber numberWithInt:[posKey intValue]]];
                    }
                }
            }
            NSDictionary *bag = ant_bag_counts();
            int minGrade = ant_param_int(oid, @"hatch_min_grade", 0);
            BOOL highFirst = ![ant_param(oid, @"hatch_priority", @"high_first")
                               isEqualToString:@"low_first"];
            NSMutableArray *eggs = [NSMutableArray array];
            for (NSNumber *iid in [bag allKeys]) {
                long long v = [iid longLongValue];
                if (v >= 45001000LL && v <= 45010999LL) {
                    int grade = (int)(v % 1000);
                    if (grade >= minGrade)
                        [eggs addObject:[NSArray arrayWithObjects:iid,
                            [NSNumber numberWithInt:grade],
                            [bag objectForKey:iid], nil]];
                }
            }
            [eggs sortUsingComparator:^NSComparisonResult(id a, id b) {
                int ga = [[a objectAtIndex:1] intValue];
                int gb = [[b objectAtIndex:1] intValue];
                if (ga == gb) return NSOrderedSame;
                return (ga > gb) == highFirst ? NSOrderedAscending : NSOrderedDescending;
            }];
            NSUInteger eggIdx = 0;
            for (int pos = 1; pos <= 7 && eggIdx < [eggs count] && !g_autoStop; pos++) {
                if ([occupied containsObject:[NSNumber numberWithInt:pos]]) continue;
                long long eggId = [[[eggs objectAtIndex:eggIdx] objectAtIndex:0] longLongValue];
                snprintf(payload, sizeof(payload),
                         "{\"position\":%d,\"insectEggId\":%lld}", pos, eggId);
                if (ant_step(0, 1522, 7, payload) != 0) break;
                eggIdx++;
            }
        }
        if (appease) {
            id targets = ant_query(1522, 23, "{}");
            int helped = 0;
            NSMutableSet *seen = [NSMutableSet set];
            for (id d in all_dicts(targets)) {
                if (helped >= 10 || g_autoStop) break;
                long long targetId = dict_has(d, "targetId") ? dict_ll(d, "targetId", 0)
                                                             : dict_ll(d, "playerId", 0);
                if (!targetId || dict_ll(d, "eventId", 0) <= 0) continue;
                if ([seen containsObject:[NSNumber numberWithLongLong:targetId]]) continue;
                [seen addObject:[NSNumber numberWithLongLong:targetId]];
                snprintf(payload, sizeof(payload), "{\"targetId\":%lld}", targetId);
                id farmInfo = ant_query(1522, 16, payload);
                int position = -1;
                for (id fd in all_dicts(farmInfo)) {
                    if (dict_ll(fd, "eventId", 0) > 0 &&
                        (dict_has(fd, "position") || dict_has(fd, "pos"))) {
                        position = dict_int(fd, "position", dict_int(fd, "pos", -1));
                        break;
                    }
                    id posMap = dict_get(fd, "positionMap");
                    if ([posMap isKindOfClass:[NSDictionary class]]) {
                        for (id posKey in [posMap allKeys]) {
                            id slot = [posMap objectForKey:posKey];
                            if ([slot isKindOfClass:[NSDictionary class]] &&
                                dict_ll(slot, "eventId", 0) > 0) {
                                position = [posKey intValue];
                                break;
                            }
                        }
                    }
                    if (position >= 0) break;
                }
                if (position < 0) continue;
                snprintf(payload, sizeof(payload),
                         "{\"targetId\":%lld,\"position\":%d}", targetId, position);
                if (ant_step(0, 1522, 12, payload) == 0) helped++;
            }
        }
    } else if ([oid isEqualToString:@"union_gift_auto"]) {
        id resp = ant_query(16, 1, "{}");
        int unclaimed = 0; BOOL counted = NO;
        for (id d in all_dicts(resp)) {
            if (dict_has(d, "status") && (dict_has(d, "id") || dict_has(d, "giftId"))) {
                counted = YES;
                if (dict_int(d, "status", 0) == 0) unclaimed++;
            }
        }
        if (!counted || unclaimed > 0) ant_step(0, 16, 3, "{}");
        ant_step(0, 16, 5, "{}");
        id after = ant_query(16, 1, "{}");
        int left = 0;
        for (id d in all_dicts(after))
            if (dict_has(d, "status") && dict_int(d, "status", 0) == 0 &&
                (dict_has(d, "id") || dict_has(d, "giftId"))) left++;
        ant_log_line("[AUTO] Qua Lien Minh: con %d qua chua nhan sau khi nhan+xoa", left);
    } else if ([oid isEqualToString:@"gain_harvest_auto"]) {
        id resp = ant_query(1006, 1, "{}");
        if (!resp) { ant_log_line("[AUTO] Thu hoach: khong doc duoc (1006,1)"); return; }
        NSMutableArray *ids = [NSMutableArray array];
        NSMutableSet *seen = [NSMutableSet set];
        for (id d in all_dicts(resp)) {
            if (!dict_has(d, "id")) continue;
            NSNumber *k = [NSNumber numberWithLongLong:dict_ll(d, "id", 0)];
            if ([seen containsObject:k]) continue;
            BOOL hasValue = NO;
            const char *fields[6] = {"currValue","popValue","hasValue","value","amount","curValue"};
            for (int i = 0; i < 6; i++)
                if (dict_has(d, fields[i]) && dict_ll(d, fields[i], 0) > 0) hasValue = YES;
            BOOL looksHouse = dict_has(d, "resourceId") || dict_has(d, "buildId") ||
                              dict_has(d, "gainId") || dict_has(d, "buildingId");
            if (hasValue || looksHouse) {
                [seen addObject:k];
                [ids addObject:k];
            }
        }
        if (![ids count]) { ant_log_line("[AUTO] Thu hoach: khong co nha co san luong"); return; }
        NSMutableString *joined = [NSMutableString string];
        for (NSUInteger i = 0; i < [ids count]; i++) {
            if (i) [joined appendString:@"_"];
            [joined appendFormat:@"%lld", [[ids objectAtIndex:i] longLongValue]];
        }
        snprintf(payload, sizeof(payload), "{\"ids\":\"%s\"}", [joined UTF8String]);
        if (ant_step(0, 1006, 2, payload) != 0) {
            NSMutableString *arr = [NSMutableString stringWithString:@"["];
            for (NSUInteger i = 0; i < [ids count]; i++) {
                if (i) [arr appendString:@","];
                [arr appendFormat:@"%lld", [[ids objectAtIndex:i] longLongValue]];
            }
            [arr appendString:@"]"];
            snprintf(payload, sizeof(payload), "{\"ids\":%s}", [arr UTF8String]);
            ant_step(0, 1006, 2, payload);
        }
        ant_query(1006, 1, "{}");
    } else if ([oid isEqualToString:@"minewar_auto"]) {
        int fieldId = ant_param_int(oid, @"field_id", 0);
        NSString *mode = ant_param(oid, @"mode", @"scan_rob");
        int minPct = ant_param_int(oid, @"min_pct", 70);
        int maxPages = ant_param_int(oid, @"max_pages", 20);
        long long maxEnemy = [ant_param(oid, @"max_enemy_power", nil) longLongValue];
        BOOL breakBefore = ant_param_bool(oid, @"break_before", YES);
        id resp = ant_query(119, 1, "{}");
        if (!resp) { ant_log_line("[AUTO] Mo Thit: khong doc duoc (119,1)"); return; }
        long long status = dict_ll(walk_find(resp, "status") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "status") forKey:@"v"] : nil,
            "v", 0);
        long long collectEnd = dict_ll(walk_find(resp, "collectEndTime") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "collectEndTime") forKey:@"v"] : nil,
            "v", 0);
        int maxPass = dict_int(walk_find(resp, "maxPassFieldId") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "maxPassFieldId") forKey:@"v"] : nil,
            "v", 0);
        long long maxAmount = dict_ll(walk_find(resp, "maxAmount") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "maxAmount") forKey:@"v"] : nil,
            "v", 0);
        int leftRob = dict_int(walk_find(resp, "leftRobCount") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "leftRobCount") forKey:@"v"] : nil,
            "v", -1);
        long long myAbility = dict_ll(walk_find(resp, "ability") ?
            [NSDictionary dictionaryWithObject:walk_find(resp, "ability") forKey:@"v"] : nil,
            "v", 0);
        if (fieldId <= 0) fieldId = maxPass > 0 ? maxPass : 1;
        long long now = (long long)time(NULL);
        BOOL occupying = status != 0;
        if (occupying && (collectEnd <= now || breakBefore ||
                          [mode isEqualToString:@"auto_occupy"])) {
            ant_step(0, 119, 18, "{}");
            occupying = NO;
        }
        if (occupying) {
            ant_log_line("[AUTO] Mo Thit: dang dao do, giu nguyen");
            return;
        }
        NSMutableArray *heroes = ant_top_heroes(5, nil);
        if (![heroes count]) { ant_log_line("[AUTO] Mo Thit: khong co doi hinh"); return; }
        NSMutableDictionary *freeTroops = ant_free_troops();
        subtract_outside_troops(freeTroops, ant_armies_outside());
        NSMutableDictionary *armys = [NSMutableDictionary dictionary];
        long long cap = maxAmount > 0 ? maxAmount : 200000;
        long long sent = 0;
        static const int typeOrder[3] = {3, 1, 2};
        for (int ti = 0; ti < 3 && sent < cap; ti++) {
            for (int tier = 14; tier >= 1 && sent < cap; tier--) {
                int fid = typeOrder[ti] * 1000 + tier;
                long long have = [[freeTroops objectForKey:
                    [NSNumber numberWithInt:fid]] longLongValue];
                if (have <= 0) continue;
                long long take = cap - sent < have ? cap - sent : have;
                [armys setObject:[NSNumber numberWithLongLong:take]
                          forKey:[NSNumber numberWithInt:fid]];
                sent += take;
            }
        }
        if (sent <= 0) { ant_log_line("[AUTO] Mo Thit: khong co linh ranh"); return; }
        NSMutableString *armyJson = [NSMutableString stringWithString:@"{"];
        BOOL first = YES;
        for (NSNumber *fid in [armys allKeys]) {
            if (!first) [armyJson appendString:@","];
            first = NO;
            [armyJson appendFormat:@"\"%d\":%lld", [fid intValue],
                [[armys objectForKey:fid] longLongValue]];
        }
        [armyJson appendString:@"}"];
        NSString *heroStr = heroes_underscore(heroes, YES);
        if ([mode isEqualToString:@"auto_occupy"]) {
            snprintf(payload, sizeof(payload),
                     "{\"heros\":\"%s\",\"armys\":%s,\"lineup\":0}",
                     [heroStr UTF8String], [armyJson UTF8String]);
            ant_step(0, 119, 9, payload);
            return;
        }
        snprintf(payload, sizeof(payload), "{\"areaId\":%d}", fieldId);
        ant_query(119, 3, payload);
        long long enemyCap = maxEnemy > 0 ? maxEnemy
                                          : (myAbility > 0 ? myAbility * 105 / 100 : 0);
        NSMutableArray *robCands = [NSMutableArray array];
        NSMutableArray *emptyCands = [NSMutableArray array];
        for (int page = 1; page <= maxPages && !g_autoStop; page++) {
            snprintf(payload, sizeof(payload),
                     "{\"fieldId\":%d,\"currentPage\":%d}", fieldId, page);
            id scan = ant_query(119, 15, payload);
            if (!scan) break;
            int found = 0;
            for (id d in all_dicts(scan)) {
                if (!dict_has(d, "id") ||
                    !(dict_has(d, "playerId") || dict_has(d, "ability")) ||
                    !(dict_has(d, "collectStartTime") || dict_has(d, "collectEndTime")))
                    continue;
                found++;
                long long owner = dict_ll(d, "playerId", 0);
                if (owner == 0) { [emptyCands addObject:d]; continue; }
                if ([mode isEqualToString:@"scan_empty"]) continue;
                if (leftRob == 0) continue;
                long long start = dict_ll(d, "collectStartTime", 0);
                long long end = dict_ll(d, "collectEndTime", 0);
                if (start > 100000000000LL) start /= 1000;
                if (end > 100000000000LL) end /= 1000;
                long long pct = (end > start && now > start)
                                ? (now - start) * 100 / (end - start) : 0;
                long long enemy = dict_ll(d, "ability", 0);
                if (pct >= minPct && (enemyCap == 0 || enemy <= enemyCap))
                    [robCands addObject:d];
            }
            if (found == 0) break;
            if ([robCands count] >= 3) break;
        }
        [robCands sortUsingComparator:^NSComparisonResult(id a, id b) {
            long long ea = dict_ll(a, "ability", 0), eb = dict_ll(b, "ability", 0);
            return ea < eb ? NSOrderedAscending : NSOrderedDescending;
        }];
        NSArray *cands = [robCands count] ? robCands : emptyCands;
        int tried = 0;
        for (id mine in cands) {
            if (tried >= 3 || g_autoStop) break;
            tried++;
            snprintf(payload, sizeof(payload),
                "{\"mineId\":%lld,\"targetId\":\"%lld\",\"heros\":\"%s\","
                "\"armys\":%s,\"reported\":false,\"lineup\":0}",
                dict_ll(mine, "id", 0), dict_ll(mine, "playerId", 0),
                [heroStr UTF8String], [armyJson UTF8String]);
            if (ant_step(0, 119, 8, payload) == 0) return;
        }
        if (![cands count]) {
            snprintf(payload, sizeof(payload),
                     "{\"heros\":\"%s\",\"armys\":%s,\"lineup\":0}",
                     [heroStr UTF8String], [armyJson UTF8String]);
            ant_step(0, 119, 9, payload);
        }
    } else if ([oid isEqualToString:@"beast_manor_auto"]) {
        int res = -999;
        id resp = ant_step_resp(0, 1300, 32, "{}", &res);
        if (res != 0) { ant_log_line("[AUTO] Hang Thu chua mo/loi result=%d", res); return; }
        long long now = (long long)time(NULL);
        BOOL petGifts = NO, fusionHelp = NO;
        NSMutableArray *dueTeams = [NSMutableArray array];
        for (id d in all_dicts(resp)) {
            id gifts = dict_get(d, "petWildGiftList");
            if ([gifts isKindOfClass:[NSArray class]] && [gifts count]) petGifts = YES;
            if (dict_has(d, "receive") && dict_int(d, "receive", -1) == 0) fusionHelp = YES;
            if ((dict_has(d, "teamId") || dict_has(d, "id")) && dict_has(d, "endTime")) {
                long long end = dict_ll(d, "endTime", 0);
                if (end > 100000000000LL) end /= 1000;
                if (end > 0 && end <= now) [dueTeams addObject:d];
            }
        }
        if (ant_param_bool(oid, @"pet_gifts", YES) && petGifts)
            ant_step(0, 1300, 26, "{}");
        if (ant_param_bool(oid, @"fusion_help", YES) && fusionHelp)
            ant_step(0, 1300, 34, "{}");
        if (ant_param_bool(oid, @"adventure", YES)) {
            NSMutableSet *seen = [NSMutableSet set];
            for (id team in dueTeams) {
                id teamId = dict_get(team, "teamId");
                if (!teamId) teamId = dict_get(team, "id");
                NSString *teamStr = [teamId isKindOfClass:[NSString class]] ? teamId
                    : [NSString stringWithFormat:@"%lld", [teamId longLongValue]];
                if ([seen containsObject:teamStr]) continue;
                [seen addObject:teamStr];
                snprintf(payload, sizeof(payload), "{\"teamId\":\"%s\"}",
                         [teamStr UTF8String]);
                ant_step(0, 1300, 9, payload);
                ant_step(0, 1300, 10, payload);
            }
        }
        ant_query(1300, 32, "{}");
        ant_log_line("[AUTO] Hang Thu: Thu Nhan mien phi + phai doi moi chua socket "
                     "(can cau hinh game), da bo qua phan do");
    } else if ([oid isEqualToString:@"eco_sim_auto"]) {
        int res = -999;
        id resp = ant_step_resp(0, 1300, 32, "{}", &res);
        if (res != 0) { ant_log_line("[AUTO] Sinh Thai chua mo/loi result=%d", res); return; }
        if (ant_param_bool(oid, @"eco_exp_only", NO)) {
            ant_log_line("[AUTO] Sinh Thai chi-EXP chua ho tro socket, bo qua");
            return;
        }
        long long actId = 0;
        for (id d in all_dicts(resp)) {
            id compose = dict_get(d, "composeActDto");
            if ([compose isKindOfClass:[NSDictionary class]])
                actId = dict_ll(compose, "actId", 0);
        }
        if (actId <= 0) { ant_log_line("[AUTO] Sinh Thai chua co ban dang mo"); return; }
        if (ant_param_bool(oid, @"eco_rewards", YES)) {
            snprintf(payload, sizeof(payload), "{\"actId\":%lld}", actId);
            id tasks = ant_query(1206, 17, payload);
            NSMutableSet *seen = [NSMutableSet set];
            for (id d in all_dicts(tasks)) {
                if (!dict_has(d, "taskId")) continue;
                int state = dict_int(d, "state", dict_int(d, "status",
                              dict_int(d, "taskStatus", -1)));
                if (state != -1 && state != 1 && state != 3) continue;
                long long taskId = dict_ll(d, "taskId", 0);
                if ([seen containsObject:[NSNumber numberWithLongLong:taskId]]) continue;
                [seen addObject:[NSNumber numberWithLongLong:taskId]];
                snprintf(payload, sizeof(payload), "{\"taskId\":%lld}", taskId);
                ant_step(0, 1206, 18, payload);
            }
            snprintf(payload, sizeof(payload), "{\"actId\":%lld}", actId);
            ant_query(1206, 17, payload);
        }
        if (ant_param_bool(oid, @"eco_merge", NO) ||
            ant_param_bool(oid, @"eco_orders", NO) ||
            ant_param_bool(oid, @"eco_produce", NO) ||
            ant_param_bool(oid, @"eco_unlock", NO))
            ant_log_line("[AUTO] Sinh Thai ghep/giao don/san xuat can config game, "
                         "chua socket, da bo qua phan do");
    } else if ([oid isEqualToString:@"wargod_dispatch_auto"]) {
        NSMutableArray *heroes = ant_top_heroes(10, nil);
        NSMutableSet *usedHeroes = [NSMutableSet set];
        if (ant_param_bool(oid, @"do_claim", YES)) {
            ant_step(0, 1282, 14, "{}");
            if (ant_feature_gate(1286) != 0) ant_step(0, 1286, 7, "{}");
        }
        if (ant_param_bool(oid, @"do_help", YES)) {
            int minGrade = ant_param_int(oid, @"help_min_grade", 3);
            id resp = ant_query(1282, 6, "{}");
            NSMutableArray *cands = [NSMutableArray array];
            long long now = (long long)time(NULL);
            for (id d in all_dicts(resp)) {
                if (!dict_has(d, "taskId") || !dict_has(d, "taskBaseId")) continue;
                long long end = dict_ll(d, "endTime", 0);
                if (end > 100000000000LL) end /= 1000;
                if (end > 0 && end <= now) continue;
                if (grade_of_task(dict_ll(d, "taskBaseId", 0)) >= minGrade)
                    [cands addObject:d];
            }
            [cands sortUsingComparator:^NSComparisonResult(id a, id b) {
                int ga = grade_of_task(dict_ll(a, "taskBaseId", 0));
                int gb = grade_of_task(dict_ll(b, "taskBaseId", 0));
                return ga > gb ? NSOrderedAscending : NSOrderedDescending;
            }];
            int helped = 0;
            NSMutableSet *seen = [NSMutableSet set];
            for (id d in cands) {
                if (helped >= 5 || g_autoStop) break;
                long long taskId = dict_ll(d, "taskId", 0);
                if ([seen containsObject:[NSNumber numberWithLongLong:taskId]]) continue;
                [seen addObject:[NSNumber numberWithLongLong:taskId]];
                snprintf(payload, sizeof(payload), "{\"taskId\":%lld}", taskId);
                if (ant_step(0, 1282, 7, payload) == 0) helped++;
            }
        }
        if (ant_param_bool(oid, @"do_dispatch", YES)) {
            int minGrade = ant_param_int(oid, @"dispatch_min_grade", 2);
            NSString *rollMode = ant_param(oid, @"dispatch_roll_mode", @"normal");
            int maxRefresh = ant_param_int(oid, @"dispatch_max_refresh", 5);
            int rolls = 0;
            for (int round = 0; round < 40 && !g_autoStop; round++) {
                id resp = ant_query(1282, 1, "{}");
                NSMutableArray *canList = [NSMutableArray array];
                id can = walk_find(resp, "canTaskIdList");
                if ([can isKindOfClass:[NSArray class]]) canList = [can mutableCopy];
                if (![canList count]) break;
                long long chosen = 0;
                for (id t in canList) {
                    long long baseId = [t isKindOfClass:[NSDictionary class]]
                        ? dict_ll(t, "taskBaseId", dict_ll(t, "id", 0))
                        : [t longLongValue];
                    if (grade_of_task(baseId) >= minGrade) { chosen = baseId; break; }
                }
                if (!chosen) {
                    if ([rollMode isEqualToString:@"none"] || rolls >= maxRefresh) {
                        // fall back to best available
                        int bestGrade = 0;
                        for (id t in canList) {
                            long long baseId = [t isKindOfClass:[NSDictionary class]]
                                ? dict_ll(t, "taskBaseId", dict_ll(t, "id", 0))
                                : [t longLongValue];
                            int g = grade_of_task(baseId);
                            if (g > bestGrade) { bestGrade = g; chosen = baseId; }
                        }
                        if (!chosen) break;
                    } else {
                        NSDictionary *bag = ant_bag_counts();
                        long long tickets = bag_get(bag, 30421101);
                        int cost = [rollMode isEqualToString:@"high"] ? 4 : 1;
                        if (tickets < cost) {
                            ant_log_line("[AUTO] Phai Cu het ve roll, nhan NV san co");
                            minGrade = 1;
                            continue;
                        }
                        int res = ant_step(0, 1282, cost == 4 ? 5 : 4, "{}");
                        rolls++;
                        if (res != 0) break;
                        continue;
                    }
                }
                id coordResp = ant_query(1282, 2, "{}");
                long long x = 0, y = 0; BOOL haveCoord = NO;
                for (id d in all_dicts(coordResp)) {
                    if (dict_has(d, "x") && dict_has(d, "y")) {
                        x = dict_ll(d, "x", 0); y = dict_ll(d, "y", 0);
                        haveCoord = YES; break;
                    }
                }
                if (!haveCoord) { ant_log_line("[AUTO] Phai Cu khong co toa do"); break; }
                NSMutableArray *team = [NSMutableArray array];
                for (NSNumber *h in heroes) {
                    if ([usedHeroes containsObject:h]) continue;
                    [team addObject:h];
                    [usedHeroes addObject:h];
                    if ([team count] >= 3) break;
                }
                if (![team count]) { ant_log_line("[AUTO] Phai Cu het kien ranh"); break; }
                snprintf(payload, sizeof(payload),
                    "{\"taskBaseId\":%lld,\"x\":%lld,\"y\":%lld,\"heros\":%s}",
                    chosen, x, y, [heroes_json_array(team) UTF8String]);
                if (ant_step(0, 1282, 3, payload) != 0) break;
            }
        }
        if (ant_param_bool(oid, @"do_loot", YES)) {
            int minGrade = ant_param_int(oid, @"loot_min_grade", 3);
            long long maxPower = [ant_param(oid, @"loot_max_power", nil) longLongValue];
            id resp = ant_query(1282, 11, "{}");
            long long now = (long long)time(NULL);
            NSMutableArray *cands = [NSMutableArray array];
            for (id d in all_dicts(resp)) {
                if (!dict_has(d, "taskBaseId")) continue;
                if (!(dict_has(d, "id") || dict_has(d, "taskId"))) continue;
                long long end = dict_ll(d, "endTime", 0);
                if (end > 100000000000LL) end /= 1000;
                if (end > 0 && end <= now) continue;
                long long safe = dict_ll(d, "safeTime", 0);
                if (safe > 100000000000LL) safe /= 1000;
                if (safe > now) continue;
                if (dict_int(d, "lootNum", 0) >= 3) continue;
                if (grade_of_task(dict_ll(d, "taskBaseId", 0)) < minGrade) continue;
                long long power = dict_has(d, "ability") ? dict_ll(d, "ability", 0)
                                                          : dict_ll(d, "power", 0);
                if (maxPower > 0 && power > maxPower) continue;
                [cands addObject:d];
            }
            int looted = 0;
            NSMutableSet *seen = [NSMutableSet set];
            for (id d in cands) {
                if (looted >= 5 || g_autoStop) break;
                long long taskId = dict_has(d, "taskId") ? dict_ll(d, "taskId", 0)
                                                         : dict_ll(d, "id", 0);
                if ([seen containsObject:[NSNumber numberWithLongLong:taskId]]) continue;
                [seen addObject:[NSNumber numberWithLongLong:taskId]];
                NSMutableArray *team = [NSMutableArray array];
                for (NSNumber *h in heroes) {
                    if ([usedHeroes containsObject:h]) continue;
                    [team addObject:h];
                    if ([team count] >= 3) break;
                }
                if (![team count]) team = heroes;
                snprintf(payload, sizeof(payload),
                    "{\"serverId\":%lld,\"taskId\":%lld,\"taskBaseId\":%lld,\"heros\":%s}",
                    dict_ll(d, "serverId", 0), taskId,
                    dict_ll(d, "taskBaseId", 0),
                    [heroes_json_array(team) UTF8String]);
                if (ant_step(0, 1282, 13, payload) == 0) looted++;
            }
        }
    } else if ([oid isEqualToString:@"pheromone_auto"]) {
        id resp = ant_query(1508, 1, "{}");
        int claimed = 0, unfinished = 0;
        NSMutableSet *seen = [NSMutableSet set];
        for (id d in all_dicts(resp)) {
            if (!(dict_has(d, "id") || dict_has(d, "taskId"))) continue;
            int state = dict_int(d, "status", dict_int(d, "taskStatus", -1));
            if (state < 0) continue;
            long long taskId = dict_has(d, "id") ? dict_ll(d, "id", 0)
                                                 : dict_ll(d, "taskId", 0);
            if ([seen containsObject:[NSNumber numberWithLongLong:taskId]]) continue;
            [seen addObject:[NSNumber numberWithLongLong:taskId]];
            if (state == 3) {
                snprintf(payload, sizeof(payload), "{\"id\":%lld}", taskId);
                if (ant_step(0, 1508, 2, payload) == 0) claimed++;
            } else unfinished++;
        }
        ant_query(1508, 1, "{}");
        ant_log_line("[AUTO] Pheromone: da linh %d, con %d NV chua xong can lam "
                     "trong game (socket khong lam NV)", claimed, unfinished);
    } else if ([oid isEqualToString:@"adventure_auto"]) {
        int done = run_adventure_loop(42, 60);
        ant_log_line("[AUTO] Ren Luyen (tab khac): %d luot", done);
    } else if ([oid isEqualToString:@"tree_dead_train_auto"]) {
        ant_log_line("[AUTO] Goc Cay chua socket duoc, can lam trong game/Lua");
    }
}

// ---- events ----
// scan state per dest from (2,2); actIds from (46,1) when present
static NSMutableDictionary *g_eventActIds = nil; // actType -> NSNumber
static BOOL g_eventScanKnown = NO;

static void ant_event_scan(void) {
    g_eventScanKnown = NO;
    if (!g_eventActIds) g_eventActIds = [[NSMutableDictionary alloc] init];
    // (46,1) may carry actType/actId/isOpen rows; never conclude 0 open from it
    id info = ant_query_timeout(46, 1, "{}", 6);
    if (info) {
        for (id d in all_dicts(info)) {
            id actType = dict_get(d, "actType");
            if (![actType isKindOfClass:[NSString class]]) continue;
            long long actId = dict_has(d, "actId") ? dict_ll(d, "actId", 0)
                                                   : dict_ll(d, "id", 0);
            if (actId > 0)
                [g_eventActIds setObject:[NSNumber numberWithLongLong:actId]
                                  forKey:actType];
        }
    }
    NSMutableArray *dests = [NSMutableArray array];
    for (unsigned i = 0; i < sizeof(kEvents)/sizeof(kEvents[0]); i++) {
        if (kEvents[i].dest > 0)
            [dests addObject:[NSNumber numberWithInt:kEvents[i].dest]];
    }
    // force re-scan: drop cached event dests
    if (g_gateCache) {
        for (NSNumber *d in dests) [g_gateCache removeObjectForKey:d];
    }
    ant_feature_gate_batch(dests);
    for (NSNumber *d in dests) {
        NSNumber *v = [g_gateCache objectForKey:d];
        if (v && [v intValue] != -1) { g_eventScanKnown = YES; break; }
    }
    ant_log_line("[AUTO] Quet su kien: %s", g_eventScanKnown
                 ? "da doc duoc cong tac mo (2,2)" : "chua doc duoc trang thai mo");
}
static int ant_event_open_state(const AntEventDef *ev) {
    // 1 open, 0 closed, -1 unknown
    if (ev->dest <= 0) return -1;
    NSNumber *v = [g_gateCache objectForKey:[NSNumber numberWithInt:ev->dest]];
    if (!v) return -1;
    return [v intValue];
}

// claim one direct/query event; returns 1 claimed, 0 nothing, -1 error/skip
static int run_event_claim(const AntEventDef *ev) {
    NSString *act = NSSTR(ev->act);
    long long actId = [[g_eventActIds objectForKey:act] longLongValue];
    NSString *spec = NSSTR(ev->spec);
    NSArray *parts = [spec componentsSeparatedByString:@";"];
    if (ev->group == 0) {
        int claimed = 0, sent = 0;
        for (NSString *part in parts) {
            if (g_autoStop) break;
            NSArray *f = [part componentsSeparatedByString:@","];
            if ([f count] < 2) continue;
            int dest = [[f objectAtIndex:0] intValue];
            int cmd = [[f objectAtIndex:1] intValue];
            NSString *fields = [f count] > 2 ? [f objectAtIndex:2] : @"";
            if (ant_blocked_send(dest, cmd)) continue;
            char payload[256];
            if ([fields isEqualToString:@"actId"]) {
                if (actId <= 0) {
                    ant_log_line("[AUTO] SK %s: chua co actId, khong gui (%d,%d) mu",
                                 ev->act, dest, cmd);
                    continue;
                }
                snprintf(payload, sizeof(payload), "{\"actId\":%lld}", actId);
            } else {
                snprintf(payload, sizeof(payload), "{}");
            }
            sent++;
            if (ant_step(0, dest, cmd, payload) == 0) claimed++;
        }
        if (!sent) return -1;
        return claimed > 0 ? 1 : 0;
    }
    if (ev->group == 1) {
        if (![parts count]) return -1;
        NSString *q = [parts objectAtIndex:0];
        if (![q hasPrefix:@"Q"]) return -1;
        NSArray *qf = [[q substringFromIndex:1] componentsSeparatedByString:@","];
        if ([qf count] < 2) return -1;
        int qdest = [[qf objectAtIndex:0] intValue];
        int qcmd = [[qf objectAtIndex:1] intValue];
        NSString *qfields = [qf count] > 2 ? [qf objectAtIndex:2] : @"";
        char qpayload[256];
        if ([qfields isEqualToString:@"actId"] && actId > 0)
            snprintf(qpayload, sizeof(qpayload), "{\"actId\":%lld}", actId);
        else
            snprintf(qpayload, sizeof(qpayload), "{}");
        id resp = ant_query(qdest, qcmd, qpayload);
        if (!resp) return -1;
        // learn actId from response for payloads that need it
        if (actId <= 0) {
            id found = walk_find(resp, "actId");
            if (found) actId = [found longLongValue];
        }
        int claimed = 0;
        NSMutableSet *sentKeys = [NSMutableSet set];
        for (NSUInteger pi = 1; pi < [parts count] && !g_autoStop; pi++) {
            NSArray *f = [[parts objectAtIndex:pi] componentsSeparatedByString:@","];
            if ([f count] < 2) continue;
            int dest = [[f objectAtIndex:0] intValue];
            int cmd = [[f objectAtIndex:1] intValue];
            if (ant_blocked_send(dest, cmd)) continue;
            NSMutableArray *fields = [NSMutableArray array];
            if ([f count] > 2 && [[f objectAtIndex:2] length])
                fields = [[[f objectAtIndex:2] componentsSeparatedByString:@"+"] mutableCopy];
            // collect code values from query response
            NSMutableArray *codes = [NSMutableArray array];
            NSString *codeField = nil;
            for (NSString *field in fields) {
                if (![field isEqualToString:@"actId"]) codeField = field;
            }
            if (codeField) {
                NSMutableSet *seenCodes = [NSMutableSet set];
                for (id d in all_dicts(resp)) {
                    if (!dict_has(d, [codeField UTF8String])) continue;
                    int state = dict_int(d, "state", dict_int(d, "status",
                                  dict_int(d, "taskStatus",
                                  dict_int(d, "rewardState", -1))));
                    if (state != -1 && state != 1) continue;
                    long long code = dict_ll(d, [codeField UTF8String], 0);
                    if (code <= 0) continue;
                    NSNumber *k = [NSNumber numberWithLongLong:code];
                    if ([seenCodes containsObject:k]) continue;
                    [seenCodes addObject:k];
                    [codes addObject:k];
                    if ([codes count] >= 20) break;
                }
            } else {
                [codes addObject:[NSNumber numberWithInt:0]];
            }
            for (NSNumber *codeNum in codes) {
                if (g_autoStop) break;
                NSMutableString *payloadStr = [NSMutableString stringWithString:@"{"];
                BOOL first = YES, skip = NO;
                for (NSString *field in fields) {
                    long long value;
                    if ([field isEqualToString:@"actId"]) {
                        if (actId <= 0) { skip = YES; break; }
                        value = actId;
                    } else value = [codeNum longLongValue];
                    if (!first) [payloadStr appendString:@","];
                    first = NO;
                    [payloadStr appendFormat:@"\"%@\":%lld", field, value];
                }
                [payloadStr appendString:@"}"];
                if (skip) continue;
                NSString *key = [NSString stringWithFormat:@"%d,%d,%@",
                                 dest, cmd, payloadStr];
                if ([sentKeys containsObject:key]) continue;
                [sentKeys addObject:key];
                if (ant_step(0, dest, cmd, [payloadStr UTF8String]) == 0) claimed++;
            }
        }
        return claimed > 0 ? 1 : 0;
    }
    return -1;
}

// AbyssAct rally: initiate own + join allies, no auto-open/speedup/crystals
static void run_abyss(void) {
    NSString *oid = @"event_AbyssAct";
    BOOL initiate = ant_param_bool(oid, @"ev_AbyssAct_initiate", YES);
    BOOL join = ant_param_bool(oid, @"ev_AbyssAct_join", YES);
    int waitMin = ant_param_int(oid, @"ev_AbyssAct_wait_min", 5);
    int maxRallies = ant_param_int(oid, @"ev_AbyssAct_max_rallies", 5);
    long long armyCap = [ant_param(oid, @"ev_AbyssAct_army_cap", nil) longLongValue];
    int dest = 0, warDest = 0;
    id state = nil;
    int res = -999;
    id r129 = ant_step_resp(0, 129, 1, "{}", &res);
    if (res == 0 && r129) { dest = 129; warDest = 31; state = r129; }
    else {
        id r1246 = ant_step_resp(0, 1246, 1, "{}", &res);
        if (res == 0 && r1246) { dest = 1246; warDest = 1215; state = r1246; }
    }
    if (!dest) {
        ant_log_line("[AUTO] Bay San Bat: su kien chua mo/khong doc duoc trang thai");
        return;
    }
    long long score = dict_ll(walk_find(state, "score") ?
        [NSDictionary dictionaryWithObject:walk_find(state, "score") forKey:@"v"] : nil,
        "v", -1);
    ant_log_line("[AUTO] Bay San Bat dest=%d diem=%lld", dest, score);
    id warResp = ant_query(warDest, 1, "{}");
    NSMutableArray *rallies = [NSMutableArray array];
    NSMutableSet *seenTeam = [NSMutableSet set];
    for (id d in all_dicts(warResp)) {
        if (!dict_has(d, "teamId") || !dict_has(d, "warType")) continue;
        long long teamId = dict_ll(d, "teamId", 0);
        if (!teamId || [seenTeam containsObject:[NSNumber numberWithLongLong:teamId]])
            continue;
        [seenTeam addObject:[NSNumber numberWithLongLong:teamId]];
        [rallies addObject:d];
    }
    long long myId = g_playerId[0] ? atoll(g_playerId) : 0;
    BOOL ownRallyWaiting = NO;
    NSMutableArray *allyRallies = [NSMutableArray array];
    for (id rally in rallies) {
        id attack = dict_get(rally, "attackDto");
        long long owner = [attack isKindOfClass:[NSDictionary class]]
                          ? dict_ll(attack, "playerId", 0) : 0;
        if (myId > 0 && owner == myId) ownRallyWaiting = YES;
        else [allyRallies addObject:rally];
    }
    NSMutableDictionary *freeTroops = ant_free_troops();
    NSArray *outside = ant_armies_outside();
    subtract_outside_troops(freeTroops, outside);
    int armiesOutside = (int)[outside count];
    int freeArmies = 5 - armiesOutside;
    if (freeArmies <= 0) {
        ant_log_line("[AUTO] Bay San Bat: khong con dao ranh (%d dang ngoai)", armiesOutside);
        return;
    }
    NSMutableSet *usedHeroes = [NSMutableSet set];
    int ralliesDone = 0;
    // build one army payload; returns NO when no troops/heroes left
    // (implemented inline via block-free helper state below)
    for (int slot = 0; slot < freeArmies && ralliesDone < maxRallies && !g_autoStop; slot++) {
        BOOL doInitiate = initiate && !ownRallyWaiting && slot == 0;
        id targetRally = nil;
        if (!doInitiate) {
            if (!join || slot - (initiate && !ownRallyWaiting ? 1 : 0) >=
                (int)[allyRallies count]) break;
            int idx = slot - (initiate && !ownRallyWaiting ? 1 : 0);
            if (idx < 0) idx = 0;
            if (idx >= (int)[allyRallies count]) break;
            targetRally = [allyRallies objectAtIndex:idx];
        }
        NSMutableArray *heroes = ant_top_heroes(5, usedHeroes);
        if (![heroes count]) break;
        for (NSNumber *h in heroes) [usedHeroes addObject:h];
        long long cap = armyCap > 0 ? armyCap : 150000;
        for (int attempt = 0; attempt < 2; attempt++) {
            NSMutableDictionary *armys = [NSMutableDictionary dictionary];
            long long sent = 0;
            for (int tier = 14; tier >= 1 && sent < cap; tier--) {
                for (int type = 1; type <= 3 && sent < cap; type++) {
                    int fid = type * 1000 + tier;
                    long long have = [[freeTroops objectForKey:
                        [NSNumber numberWithInt:fid]] longLongValue];
                    if (have <= 0) continue;
                    long long take = cap - sent < have ? cap - sent : have;
                    // share high tiers across armies: take at most half per army
                    if (freeArmies > 1 && take > have / 2 && have > 1000)
                        take = have / 2;
                    [armys setObject:[NSNumber numberWithLongLong:take]
                              forKey:[NSNumber numberWithInt:fid]];
                    sent += take;
                }
            }
            if (sent <= 0) { ant_log_line("[AUTO] Bay San Bat: het linh ranh"); return; }
            NSMutableString *armyJson = [NSMutableString stringWithString:@"{"];
            BOOL first = YES;
            for (NSNumber *fid in [armys allKeys]) {
                if (!first) [armyJson appendString:@","];
                first = NO;
                [armyJson appendFormat:@"\"%d\":%lld", [fid intValue],
                    [[armys objectForKey:fid] longLongValue]];
            }
            [armyJson appendString:@"}"];
            char payload[4096];
            int res2;
            if (doInitiate) {
                int waitingId;
                if (dest == 1246) {
                    waitingId = waitMin <= 1 ? 39 : (waitMin <= 2 ? 40 :
                                (waitMin <= 3 ? 41 : 42));
                } else {
                    waitingId = waitMin <= 5 ? 1 : (waitMin <= 15 ? 2 :
                                (waitMin <= 30 ? 3 : 4));
                }
                snprintf(payload, sizeof(payload),
                    "{\"heros\":%s,\"armys\":%s,\"lineup\":0,\"teamWaitingId\":%d}",
                    [heroes_json_array(heroes) UTF8String],
                    [armyJson UTF8String], waitingId);
                res2 = ant_step(0, dest, 10, payload);
                if (res2 == -55) {
                    ant_log_line("[AUTO] Bay San Bat: da co rally cua minh, chuyen join");
                    ownRallyWaiting = YES;
                    break;
                }
            } else {
                snprintf(payload, sizeof(payload),
                    "{\"heros\":%s,\"armys\":%s,\"lineup\":0,\"teamId\":%lld}",
                    [heroes_json_array(heroes) UTF8String],
                    [armyJson UTF8String], dict_ll(targetRally, "teamId", 0));
                res2 = ant_step(0, dest, 11, payload);
            }
            if (res2 == 0) {
                ralliesDone++;
                for (NSNumber *fid in [armys allKeys]) {
                    long long cur = [[freeTroops objectForKey:fid] longLongValue];
                    [freeTroops setObject:[NSNumber numberWithLongLong:
                        cur - [[armys objectForKey:fid] longLongValue]] forKey:fid];
                }
                break;
            }
            if ((res2 == -83 || res2 == -22) && attempt == 0) {
                cap /= 2;
                ant_log_line("[AUTO] Bay San Bat result=%d, giam tran linh con %lld thu lai",
                             res2, cap);
                continue;
            }
            ant_log_line("[AUTO] Bay San Bat gui loi result=%d, dung dao nay", res2);
            break;
        }
    }
    ant_log_line("[AUTO] Bay San Bat: da phai %d dao (toi da %d rally)",
                 ralliesDone, maxRallies);
}

// ---- Lua bridge diagnostic (read-only: list images + dlsym + import scan) ----
static int ant_count_imports(const struct mach_header *mh, intptr_t slide,
                             const char *path, const char *prefix) {
    if (!mh || mh->magic != MH_MAGIC_64) return -1;
    const struct mach_header_64 *header = (const struct mach_header_64 *)mh;
    const uint8_t *cmds = (const uint8_t *)(header + 1);
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const uint8_t *p = cmds;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg =
                (const struct segment_command_64 *)p;
            if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
        } else if (lc->cmd == LC_SYMTAB) symtab = (const struct symtab_command *)p;
        else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const struct dysymtab_command *)p;
        p += lc->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab) return -1;
    uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *syms =
        (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strs = (const char *)(linkeditBase + symtab->stroff);
    const uint32_t *indirect =
        (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);
    int count = 0;
    size_t prefixLen = strlen(prefix);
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
                    size_t n = (size_t)(sec->size / sizeof(void *));
                    for (size_t j = 0; j < n; j++) {
                        uint32_t symIndex = indirect[sec->reserved1 + j];
                        if (symIndex == INDIRECT_SYMBOL_ABS ||
                            symIndex == INDIRECT_SYMBOL_LOCAL ||
                            symIndex >= symtab->nsyms) continue;
                        const char *name = strs + syms[symIndex].n_un.n_strx;
                        if (strncmp(name, prefix, prefixLen) == 0) count++;
                    }
                }
            }
        }
        p += lc->cmdsize;
    }
    (void)path;
    return count;
}

static NSString *ant_lua_diagnostic(void) {
    NSMutableString *report = [NSMutableString string];
    [report appendString:@"=== Tim Lua (chi doc, khong goi ham Lua/il2cpp) ===\n"];
    static const char *symbols[] = {
        "luaL_loadstring","lua_pcall","lua_gettop","lua_settop","lua_type",
        "lua_tolstring","luaL_newstate","lua_pushstring","lua_tostring",
        "il2cpp_domain_get","il2cpp_thread_attach"
    };
    int foundCount = 0;
    for (unsigned i = 0; i < sizeof(symbols)/sizeof(symbols[0]); i++)
        if (dlsym(RTLD_DEFAULT, symbols[i])) foundCount++;
    [report appendFormat:@"FOUND %d/%u symbol (RTLD_DEFAULT)\n",
        foundCount, (unsigned)(sizeof(symbols)/sizeof(symbols[0]))];
    [report appendString:@"-- dlsym RTLD_DEFAULT --\n"];
    for (unsigned i = 0; i < sizeof(symbols)/sizeof(symbols[0]); i++) {
        dlerror();
        void *addr = dlsym(RTLD_DEFAULT, symbols[i]);
        const char *err = dlerror();
        if (addr) {
            Dl_info info;
            const char *image = "?";
            if (dladdr(addr, &info) && info.dli_fname) image = info.dli_fname;
            [report appendFormat:@"%s: FOUND %p trong %s\n", symbols[i], addr, image];
        } else {
            [report appendFormat:@"%s: NULL (%s)\n", symbols[i], err ? err : "khong co"];
        }
    }
    [report appendString:@"-- dyld image guest + dlsym tung image + dem import --\n"];
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        BOOL isSystem = strncmp(path, "/System/", 8) == 0 ||
                        strncmp(path, "/usr/lib/", 9) == 0;
        BOOL interesting = contains_ci(path, (int)strlen(path), "lua") ||
                           contains_ci(path, (int)strlen(path), "slua") ||
                           contains_ci(path, (int)strlen(path), "il2cpp") ||
                           contains_ci(path, (int)strlen(path), "unity") ||
                           strstr(path, ".app/") != NULL;
        if (isSystem || !interesting) continue;
        const struct mach_header *mh = _dyld_get_image_header(i);
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        int luaImports = ant_count_imports(mh, slide, path, "_lua_");
        int luaPcallImports = ant_count_imports(mh, slide, path, "_lua_pcall");
        int il2cppImports = ant_count_imports(mh, slide, path, "_il2cpp_");
        [report appendFormat:@"[%u] %s header=%p slide=0x%lx import _lua_*=%d "
                             "_lua_pcall=%d _il2cpp_*=%d\n",
            i, path, mh, (long)slide, luaImports, luaPcallImports, il2cppImports];
        dlerror();
        void *handle = dlopen(path, RTLD_NOLOAD | RTLD_LAZY);
        if (!handle) {
            [report appendFormat:@"    dlopen RTLD_NOLOAD: NULL (%s)\n",
                dlerror() ? dlerror() : "?"];
            continue;
        }
        for (unsigned s = 0; s < sizeof(symbols)/sizeof(symbols[0]); s++) {
            dlerror();
            void *addr = dlsym(handle, symbols[s]);
            if (addr)
                [report appendFormat:@"    %s: FOUND %p\n", symbols[s], addr];
        }
        dlclose(handle);
    }
    [report appendString:@"=== Het Tim Lua ===\n"];
    // write to hook-status.txt + log
    if (!g_logPath[0]) ant_setup_log_path();
    char path[1100];
    snprintf(path, sizeof(path), "%s", g_logPath);
    char *slash = strrchr(path, '/');
    if (slash) strcpy(slash + 1, "hook-status.txt");
    FILE *f = fopen(path, "w");
    if (f) { fprintf(f, "%s", [report UTF8String]); fclose(f); }
    ant_log_line("[LUA] %s", [report UTF8String]);
    return report;
}

// ---- panel row model ----
static int g_dailyStatus[64];
static int g_dailyProgress[64];
static BOOL g_dailyRead = NO;
static BOOL g_otherRead = NO;
static NSMutableSet *g_buildingsPresent = nil;

static NSArray *param_specs_base(NSString *itemId) {
    // each spec: key|label|type(text/bool)|default
    if ([itemId isEqualToString:@"daily_1"])
        return [NSArray arrayWithObject:@"building_id|ID tòa nhà (dto id, bắt buộc)|text|"];
    if ([itemId isEqualToString:@"daily_2"])
        return [NSArray arrayWithObject:@"tech_id|ID công nghệ (bắt buộc)|text|"];
    if ([itemId hasPrefix:@"daily_"] &&
        ([itemId isEqualToString:@"daily_3"] || [itemId isEqualToString:@"daily_4"] ||
         [itemId isEqualToString:@"daily_5"] || [itemId isEqualToString:@"daily_6"]))
        return [NSArray arrayWithObjects:
            @"train_strategy|Chiến lược: cycle_no_speedup / t1_then_max / auto_speedup|text|cycle_no_speedup",
            @"fighter_level|Bậc lính (0=tự động cao nhất)|text|0",
            @"train_count|Số lượng 1 mẻ (trống=tối đa)|text|", nil];
    if ([itemId isEqualToString:@"daily_13"] || [itemId isEqualToString:@"daily_28"] ||
        [itemId isEqualToString:@"daily_33"])
        return [NSArray arrayWithObjects:
            @"strength_type|Loại vật (0=tất cả,1=Cận,2=Xạ,3=Tốc)|text|0",
            @"cost_item_id|Nguyên liệu (trống=tự chọn lv1 trước)|text|", nil];
    if ([itemId isEqualToString:@"daily_24"] || [itemId isEqualToString:@"daily_25"] ||
        [itemId isEqualToString:@"daily_26"] || [itemId isEqualToString:@"daily_27"])
        return [NSArray arrayWithObjects:
            @"res_level|Cấp ô tài nguyên|text|2",
            @"fast_collect|Thu ngay bằng Thiên Phú khi quân đến nơi|bool|0", nil];
    if ([itemId isEqualToString:@"daily_29"])
        return [NSArray arrayWithObject:
            @"gain_use_diamond|Hết vật phẩm thì dùng kim cương nhà rẻ nhất|bool|1"];
    if ([itemId isEqualToString:@"daily_30"] || [itemId isEqualToString:@"shop_dragonlair"])
        return [NSArray arrayWithObject:
            @"shop_picks|Món Shop Tối row:số lượng (vd 10:1,11:1; tăng tốc row 10-13)|text|"];
    if ([itemId isEqualToString:@"daily_31"] || [itemId isEqualToString:@"shop_arena"])
        return [NSArray arrayWithObject:
            @"shop_picks|Món Shop Bộ Ngựa row:số lượng (vd 1190005:1)|text|"];
    if ([itemId isEqualToString:@"daily_34"])
        return [NSArray arrayWithObject:
            @"shop_item_id|Món Shop Liên Minh (trống=thứ tự mặc định)|text|"];
    if ([itemId isEqualToString:@"daily_36"])
        return [NSArray arrayWithObjects:
            @"hunt_mode|Chế độ: enough / use_all|text|enough",
            @"start_level|Cấp quái bắt đầu|text|50",
            @"max_attacks|Số lần đánh tối đa|text|5", nil];
    if ([itemId isEqualToString:@"daily_41"])
        return [NSArray arrayWithObject:
            @"insect_roll_budget|Ngân sách roll kim cương (iOS khóa = 0, không roll)|text|0"];
    if ([itemId isEqualToString:@"insect_farm_auto"])
        return [NSArray arrayWithObjects:
            @"do_privilege|Nhận thưởng đặc quyền|bool|1",
            @"do_harvest|Thu hoạch 1 chạm|bool|1",
            @"do_hatch|Ấp trứng ô trống|bool|1",
            @"do_appease|Giúp đồng minh|bool|1",
            @"hatch_priority|Ưu tiên phẩm: high_first / low_first|text|high_first",
            @"hatch_min_grade|Phẩm trứng tối thiểu|text|0", nil];
    if ([itemId isEqualToString:@"minewar_auto"])
        return [NSArray arrayWithObjects:
            @"field_id|Khu mỏ (0=cao nhất đã mở)|text|0",
            @"mode|Chế độ: scan_rob / scan_empty / auto_occupy|text|scan_rob",
            @"min_pct|% đã đào tối thiểu để cướp|text|70",
            @"max_pages|Số trang quét tối đa|text|20",
            @"max_enemy_power|Trần lực địch (0=tự tính)|text|0",
            @"break_before|Thu hoạch mỏ cũ trước|bool|1", nil];
    if ([itemId isEqualToString:@"beast_manor_auto"])
        return [NSArray arrayWithObjects:
            @"pet_gifts|Nhận quà thú cưng|bool|1",
            @"fusion_help|Nhận hỗ trợ dung hợp|bool|1",
            @"adventure|Quyết toán đội khám phá đến hạn|bool|1", nil];
    if ([itemId isEqualToString:@"eco_sim_auto"])
        return [NSArray arrayWithObjects:
            @"eco_rewards|Nhận thưởng nhiệm vụ|bool|1",
            @"eco_merge|Ghép (chưa socket)|bool|0",
            @"eco_orders|Giao đơn (chưa socket)|bool|0",
            @"eco_produce|Sản xuất (chưa socket)|bool|0",
            @"eco_exp_only|Chỉ EXP (chưa hỗ trợ)|bool|0", nil];
    if ([itemId isEqualToString:@"wargod_dispatch_auto"])
        return [NSArray arrayWithObjects:
            @"do_claim|Nhận thưởng + hoa hồng|bool|1",
            @"do_help|Hỗ trợ đồng minh|bool|1",
            @"help_min_grade|Phẩm hỗ trợ tối thiểu (3=Cam)|text|3",
            @"do_dispatch|Phái cử|bool|1",
            @"dispatch_min_grade|Phẩm phái cử tối thiểu (2=Tím)|text|2",
            @"dispatch_roll_mode|Roll: normal / high / none|text|normal",
            @"dispatch_max_refresh|Số lần roll tối đa|text|5",
            @"do_loot|Cướp nhiệm vụ|bool|1",
            @"loot_min_grade|Phẩm cướp tối thiểu|text|3",
            @"loot_max_power|Trần lực cướp (0=không trần)|text|0", nil];
    if ([itemId isEqualToString:@"tree_dead_train_auto"])
        return [NSArray arrayWithObjects:
            @"fighter_type|Loại lính (1=Cận,2=Xạ,3=Tốc,4=Vận)|text|1",
            @"fighter_tier|Bậc lính|text|12",
            @"target_mode|Mục tiêu: decree / expedition_dead / manual|text|decree", nil];
    if ([itemId isEqualToString:@"event_AbyssAct"])
        return [NSArray arrayWithObjects:
            @"ev_AbyssAct_initiate|Tự phát động rally|bool|1",
            @"ev_AbyssAct_join|Tham gia rally đồng minh|bool|1",
            @"ev_AbyssAct_wait_min|Thời gian chờ rally (phút)|text|5",
            @"ev_AbyssAct_max_rallies|Số rally tối đa|text|5",
            @"ev_AbyssAct_army_cap|Trần lính mỗi đạo (0=tự tính)|text|0", nil];
    return nil;
}

static NSArray *param_specs_for(NSString *itemId) {
    NSArray *base = param_specs_base(itemId);
    if (!ant_lua_cap(itemId)) return base;
    NSString *runMode =
        @"run_mode|Cách chạy: lua (ấn UI game) / socket|text|lua";
    if (!base) return [NSArray arrayWithObject:runMode];
    NSMutableArray *out = [NSMutableArray arrayWithObject:runMode];
    [out addObjectsFromArray:base];
    return out;
}

static NSMutableDictionary *make_row(NSString *itemId, NSString *name,
                                     NSString *detail, BOOL locked,
                                     NSString *lockReason) {
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    [row setObject:itemId forKey:@"id"];
    [row setObject:name forKey:@"name"];
    [row setObject:detail ?: @"" forKey:@"detail"];
    [row setObject:[NSNumber numberWithBool:locked] forKey:@"locked"];
    [row setObject:lockReason ?: @"" forKey:@"lockReason"];
    [row setObject:[NSNumber numberWithBool:!locked] forKey:@"selected"];
    return row;
}

static NSMutableArray *build_daily_rows(void) {
    NSMutableArray *rows = [NSMutableArray array];
    for (unsigned i = 0; i < ANT_DAILY_COUNT; i++) {
        const AntDailyDef *def = &kDaily[i];
        NSString *itemId = [NSString stringWithFormat:@"daily_%d", def->tid];
        NSString *name = [NSString stringWithFormat:@"NV%d · %@", def->tid, NSSTR(def->name)];
        NSString *detail;
        BOOL locked = NO;
        NSString *reason = @"";
        if (!def->supported) {
            locked = YES;
            reason = NSSTR(def->note);
            detail = reason;
        } else if (!g_dailyRead || !g_liveValid) {
            locked = YES; reason = @"Chưa đọc live";
            detail = @"Chưa đọc được trạng thái live — khóa, bấm Đọc lại";
            if (def->note[0]) detail = [NSString stringWithFormat:@"%@ · %@", detail, NSSTR(def->note)];
        } else if (g_dailyStatus[def->tid] < 0) {
            locked = YES; reason = @"Chức năng chưa mở";
            detail = [NSString stringWithFormat:@"Chức năng chưa mở (cần thành lv%d)", def->castle];
        } else if (g_dailyStatus[def->tid] == 3 || g_dailyStatus[def->tid] == 4 ||
                   g_dailyProgress[def->tid] >= def->goal) {
            locked = YES; reason = @"Đã hoàn thành";
            detail = [NSString stringWithFormat:@"Đã hoàn thành %d/%d",
                      g_dailyProgress[def->tid], def->goal];
        } else if (g_castleLevel >= 0 && g_castleLevel < def->castle) {
            locked = YES; reason = @"Chức năng chưa mở";
            detail = [NSString stringWithFormat:@"Cần thành lv%d (hiện %d)",
                      def->castle, g_castleLevel];
        } else {
            detail = [NSString stringWithFormat:@"Tiến độ %d/%d",
                      g_dailyProgress[def->tid], def->goal];
            if (def->note[0])
                detail = [NSString stringWithFormat:@"%@ · %@", detail, NSSTR(def->note)];
            if ((def->tid == 30 || def->tid == 31) &&
                ![parse_shop_picks(ant_param(itemId, @"shop_picks", nil)) count]) {
                locked = YES; reason = @"Chưa chọn món";
                detail = [detail stringByAppendingString:@" · Chưa chọn món ở ⚙"];
            }
            if ((def->tid == 1 &&
                 [ant_param(itemId, @"building_id", nil) longLongValue] <= 0) ||
                (def->tid == 2 &&
                 [ant_param(itemId, @"tech_id", nil) longLongValue] <= 0)) {
                locked = YES; reason = @"Thiếu thông số";
            }
        }
        if (ant_lua_cap(itemId))
            detail = [detail stringByAppendingFormat:@" · %@",
                      ant_item_mode(itemId) == ANT_MODE_LUA
                          ? @"Lua UI" : @"socket"];
        [rows addObject:make_row(itemId, name, detail, locked, reason)];
    }
    // locked to bottom, stable
    NSMutableArray *sorted = [NSMutableArray array];
    for (id row in rows) if (![[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    for (id row in rows) if ([[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    return sorted;
}

static NSMutableArray *build_other_rows(void) {
    NSMutableArray *rows = [NSMutableArray array];
    for (unsigned i = 0; i < ANT_OTHER_COUNT; i++) {
        const AntOtherDef *def = &kOther[i];
        NSString *itemId = NSSTR(def->id);
        BOOL locked = NO;
        NSString *reason = @"";
        NSString *detail = NSSTR(def->note);
        if (!def->supported) {
            locked = YES; reason = @"Chưa hỗ trợ socket";
        } else if (!g_otherRead || !g_liveValid) {
            locked = YES; reason = @"Chưa đọc live";
            detail = [detail length]
                ? [NSString stringWithFormat:@"Chưa đọc được trạng thái · %@", detail]
                : @"Chưa đọc được trạng thái live";
        } else {
            int gate = def->dest == 89 || def->dest == 1008 ? 1
                : [[g_gateCache objectForKey:[NSNumber numberWithInt:def->dest]] intValue];
            BOOL missingBuilding =
                (def->dest == 1286 && g_buildingsPresent &&
                 ![g_buildingsPresent containsObject:[NSNumber numberWithInt:1030]]) ||
                (def->dest == 1300 && g_buildingsPresent &&
                 ![g_buildingsPresent containsObject:[NSNumber numberWithInt:5016]]);
            if (missingBuilding || gate == 0) {
                locked = YES; reason = @"Chức năng chưa mở";
                detail = @"Chức năng chưa mở";
            } else if (gate == -1) {
                detail = [detail length]
                    ? [NSString stringWithFormat:@"Chưa xác định mở/đóng · %@", detail]
                    : @"Chưa xác định mở/đóng, sẽ kiểm tra khi chạy";
            } else if (def->supported == 2) {
                detail = [detail length] ? detail : @"Socket một phần";
            } else {
                detail = [detail length] ? detail : @"Sẵn sàng";
            }
        }
        if (([itemId isEqualToString:@"shop_dragonlair"] ||
             [itemId isEqualToString:@"shop_arena"]) &&
            ![parse_shop_picks(ant_param(itemId, @"shop_picks", nil)) count]) {
            locked = YES; reason = @"Chưa chọn món";
            detail = @"Chưa chọn món ở ⚙, không tự mua";
        }
        if (ant_lua_cap(itemId))
            detail = [detail stringByAppendingFormat:@" · %@",
                      ant_item_mode(itemId) == ANT_MODE_LUA
                          ? @"Lua UI" : @"socket"];
        [rows addObject:make_row(itemId, NSSTR(def->name), detail, locked, reason)];
    }
    NSMutableArray *sorted = [NSMutableArray array];
    for (id row in rows) if (![[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    for (id row in rows) if ([[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    return sorted;
}

static NSMutableArray *build_event_rows(void) {
    NSMutableArray *rows = [NSMutableArray array];
    for (unsigned i = 0; i < sizeof(kEvents)/sizeof(kEvents[0]); i++) {
        const AntEventDef *ev = &kEvents[i];
        NSString *itemId = [NSString stringWithFormat:@"event_%s", ev->act];
        int open = ant_event_open_state(ev);
        BOOL locked = NO;
        NSString *reason = @"";
        NSString *detail;
        if (ev->group == 4) {
            locked = YES; reason = @"Xử lý ở Runtime";
            detail = @"Không nhận ở tab Sự kiện (Runtime: xem/xóa miễn phí)";
        } else if (ev->group == 2) {
            locked = YES; reason = @"Chưa hỗ trợ socket";
            detail = @"Chưa có kế hoạch nhận an toàn bằng socket";
        } else if (!g_eventScanKnown || open == -1) {
            locked = YES; reason = @"Chưa đọc được";
            detail = @"Chưa đọc được trạng thái mở";
        } else if (open == 0) {
            locked = YES; reason = @"Chưa mở";
            detail = @"Sự kiện chưa mở";
        } else {
            detail = ev->group == 3 ? @"Đang mở · phát động + tham gia rally"
                     : (ev->group == 1 ? @"Đang mở · query rồi nhận mốc đã đạt"
                                       : @"Đang mở · nhận thưởng trực tiếp");
            // shared dest note
            int shared = 0;
            for (unsigned j = 0; j < sizeof(kEvents)/sizeof(kEvents[0]); j++)
                if (kEvents[j].dest == ev->dest) shared++;
            if (shared > 1)
                detail = [detail stringByAppendingFormat:
                          @" · dest %d dùng chung %d sự kiện", ev->dest, shared];
        }
        NSString *name = [NSString stringWithFormat:@"%@ (%s)", NSSTR(ev->name), ev->act];
        [rows addObject:make_row(itemId, name, detail, locked, reason)];
    }
    NSMutableArray *sorted = [NSMutableArray array];
    for (id row in rows) if (![[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    for (id row in rows) if ([[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    return sorted;
}

// live refresh: daily (102,1) + other gates/buildings + event scan.
// (102,1) is retried and validated (acc + castle + score); failure is
// an explicit error and Start stays blocked, never a blind run at -1/-1.
static BOOL ant_refresh_live(void) {
    g_liveValid = NO;
    g_dailyRead = NO;
    g_otherRead = NO;
    // Hook gan sau dang nhap: fd chi xuat hien khi co traffic 8085
    // (heartbeat). Cho toi 8s thay vi bao loi ngay luc mo panel;
    // het cho ma chua thay thi doc bang Lua o ant_daily_state_timeout.
    for (int i = 0; i < 40 && g_gameFd < 0; i++) usleep(200000);
    ant_log_line("[AUTO] doc live: socket fd=%d TX=%ld RX=%ld",
                 g_gameFd, g_txCount, g_rxCount);
    int score = -1, castle = -1, status[64], progress[64];
    BOOL dailyOk = NO;
    for (int attempt = 1; attempt <= 3 && !dailyOk; attempt++) {
        dailyOk = ant_daily_state_timeout(&score, &castle, status,
                                          progress, 6);
        ant_log_line("[AUTO] doc live (102,1) lan %d: %s acc=%s "
                     "thanh=%d diem=%d TX=%ld RX=%ld",
                     attempt, dailyOk ? "OK" : "LOI",
                     g_playerId[0] ? g_playerId : "?", castle, score,
                     g_txCount, g_rxCount);
        if (!dailyOk && attempt < 3) usleep(500000);
    }
    if (!dailyOk) {
        g_liveValid = NO;
        ant_log_line("[AUTO] doc live that bai: %s — khoa Bat dau",
                     g_liveError);
        return NO;
    }
    g_dailyScore = score; g_castleLevel = castle;
    memcpy(g_dailyStatus, status, sizeof(status));
    memcpy(g_dailyProgress, progress, sizeof(progress));
    g_dailyRead = YES;
    if (g_gameFd < 0) {
        // Lua-only: identity + NV ngay da doc duoc, khong khoa panel.
        // Gate NV khac/su kien chua xac dinh, kiem tra lai khi chay.
        g_otherRead = YES;
        ant_log_line("[AUTO] doc live OK bang Lua (chua thay socket): "
                     "acc=%s thanh lv%d diem %d", g_playerId,
                     g_castleLevel, g_dailyScore);
        return g_liveValid;
    }
    // other-tab gates + unlock buildings
    NSMutableArray *dests = [NSMutableArray array];
    for (unsigned i = 0; i < ANT_OTHER_COUNT; i++)
        [dests addObject:[NSNumber numberWithInt:kOther[i].dest]];
    if (g_gateCache) for (NSNumber *d in dests) [g_gateCache removeObjectForKey:d];
    ant_feature_gate_batch(dests);
    id buildings = ant_query_timeout(4, 1, "{}", 8);
    if (buildings) {
        if (!g_buildingsPresent) g_buildingsPresent = [[NSMutableSet alloc] init];
        [g_buildingsPresent removeAllObjects];
        for (id d in all_dicts(buildings)) {
            int bid = dict_int(d, "buildingId", -1);
            if (bid > 0) [g_buildingsPresent addObject:[NSNumber numberWithInt:bid]];
        }
    }
    g_otherRead = YES;
    ant_event_scan();
    ant_log_line("[AUTO] doc live OK (%s): acc=%s thanh lv%d diem %d",
                 g_liveSource,
                 g_playerId, g_castleLevel, g_dailyScore);
    return g_liveValid;
}

// run everything selected across the 3 tabs
static void ant_run_selected(NSArray *dailyIds, NSArray *otherIds, NSArray *eventIds) {
    {
        NSMutableString *modes = [NSMutableString stringWithString:
            @"[AUTO] duong chay dot nay:"];
        for (NSString *itemId in dailyIds)
            [modes appendFormat:@" %@=%@", itemId,
             ant_item_mode(itemId) == ANT_MODE_LUA ? @"LuaUI" : @"socket"];
        for (NSString *oid in otherIds)
            [modes appendFormat:@" %@=%@", oid,
             ant_item_mode(oid) == ANT_MODE_LUA ? @"LuaUI" : @"socket"];
        if ([eventIds count])
            [modes appendFormat:@" su kien x%lu=socket (dot nay giu socket)",
             (unsigned long)[eventIds count]];
        ant_log_line("%s", [modes UTF8String]);
    }
    {
        BOOL needLua = [dailyIds count] > 0;
        for (NSString *oid in otherIds)
            if (ant_item_mode(oid) == ANT_MODE_LUA) needLua = YES;
        g_luaRunnerReady = YES;
        if (needLua && !g_autoStop) ant_lua_runner_selftest();
        else if (needLua) g_luaRunnerReady = NO;
    }
    if ([dailyIds count]) {
        NSMutableArray *tids = [NSMutableArray array];
        for (NSString *itemId in dailyIds)
            [tids addObject:[NSNumber numberWithInt:
                [[itemId substringFromIndex:6] intValue]]];
        ant_daily_run_selected(tids);
    }
    for (NSString *oid in otherIds) {
        if (g_autoStop) break;
        const AntOtherDef *def = NULL;
        for (unsigned i = 0; i < ANT_OTHER_COUNT; i++)
            if ([oid isEqualToString:NSSTR(kOther[i].id)]) def = &kOther[i];
        if (!def || !def->supported) continue;
        if (def->dest > 0 && !ant_gate_allows(def->dest, [oid UTF8String])) {
            ant_log_line("[AUTO] %s: bo qua vi chuc nang chua mo", [oid UTF8String]);
            continue;
        }
        ant_auto_status("Đang làm: %s...", def->name);
        if (ant_item_mode(oid) == ANT_MODE_LUA) {
            int code = ant_run_lua_guarded(oid, 0, 0, 0);
            if (code == ANT_TASK_NOT_READY &&
                ant_lua_cap(oid)->fallbackSocket && !g_autoStop) {
                ant_log_line("[AUTO] %s Lua chua san sang (chua an gi), "
                             "chay socket", [oid UTF8String]);
                run_other_task(oid);
            } else if (code == ANT_TASK_DANGER) {
                ant_log_line("[AUTO] %s dung vi shop nap/UI sai, khong "
                             "fallback socket", [oid UTF8String]);
            } else if (code == ANT_TASK_PARTIAL) {
                ant_log_line("[AUTO] %s Lua PARTIAL (da an), khong fallback "
                             "socket tranh trung lenh", [oid UTF8String]);
            }
        } else {
            run_other_task(oid);
        }
        usleep(300000);
    }
    int claimed = 0, nothing = 0, skipped = 0, total = (int)[eventIds count];
    for (NSString *itemId in eventIds) {
        if (g_autoStop) break;
        NSString *act = [itemId substringFromIndex:6];
        const AntEventDef *ev = NULL;
        for (unsigned i = 0; i < sizeof(kEvents)/sizeof(kEvents[0]); i++)
            if ([act isEqualToString:NSSTR(kEvents[i].act)]) ev = &kEvents[i];
        if (!ev || ev->group == 2 || ev->group == 4) { skipped++; continue; }
        if (ant_event_open_state(ev) != 1 && ev->group != 3) {
            ant_log_line("[AUTO] SK %s khong con mo/chua doc duoc, bo qua", ev->act);
            skipped++;
            continue;
        }
        ant_auto_status("Sự kiện: %s...", ev->name);
        if (ev->group == 3) {
            run_abyss();
            claimed++;
        } else {
            int r = run_event_claim(ev);
            if (r > 0) claimed++;
            else if (r == 0) nothing++;
            else skipped++;
        }
        usleep(200000);
    }
    if (total)
        ant_log_line("[AUTO] Su kien: da nhan %d, khong co moc %d, bo qua %d / %d da chon",
                     claimed, nothing, skipped, total);
}

// ---- UI controller (VMOS-style 3-tab panel) ----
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
- (void)rebuildRows;
- (void)renderList;
@end

static LCAntLegionTool *g_controller = nil;

static UIColor *ant_color(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}
static UIButton *ant_button(id target, SEL action, NSString *title,
                            CGRect frame, UIColor *bg, CGFloat fontSize) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setFrame:frame];
    [b setBackgroundColor:bg];
    [[b layer] setCornerRadius:8];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [[b titleLabel] setFont:[UIFont boldSystemFontOfSize:fontSize]];
    [[b titleLabel] setAdjustsFontSizeToFitWidth:YES];
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
static UILabel *ant_label(CGRect frame, CGFloat fontSize, UIColor *color, BOOL bold) {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    [l setTextColor:color];
    [l setFont:bold ? [UIFont boldSystemFontOfSize:fontSize]
                    : [UIFont systemFontOfSize:fontSize]];
    [l setNumberOfLines:0];
    return l;
}

static void ant_delayed_init(void);
@implementation LCAntLegionTool {
    UIWindow *_overlay;
    UIViewController *_rootVC;
    UIButton *_button;
    UIView *_panel;
    UILabel *_status;
    UITextView *_logView;
    NSUInteger _logShownCount;
    UIButton *_startBtn;
    UIScrollView *_scroll;
    NSMutableArray *_tabButtons;
    int _tab;
    NSMutableArray *_rows[3];
    UIView *_paramOverlay;
    NSMutableArray *_paramFields;
    NSString *_paramItemId;
    double _lastDragEnd;
    BOOL _dragged;
    BOOL _refreshing;
}
- (void)appBecameActive { ant_delayed_init(); }

- (id)overlayRoot {
    if (!_overlay) {
        id scene = [[[UIApplication sharedApplication] connectedScenes] anyObject];
        if (!scene) return nil;
        _overlay = [[LCAntLegionWindow alloc] initWithWindowScene:scene];
        [_overlay setWindowLevel:UIWindowLevelAlert + 100];
        [_overlay setBackgroundColor:ant_color(0, 0, 0, 0)];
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
        _button = [UIButton buttonWithType:UIButtonTypeCustom];
        [_button setFrame:(CGRect){{16, 120}, {60, 60}}];
        [_button setBackgroundColor:ant_color(0.10, 0.35, 0.18, 0.95)];
        [[_button layer] setCornerRadius:30];
        [[_button layer] setBorderWidth:2];
        [[_button layer] setBorderColor:[ant_color(1, 1, 1, 0.9) CGColor]];
        [_button setTitle:@"ANT" forState:UIControlStateNormal];
        [_button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [[_button titleLabel] setFont:[UIFont boldSystemFontOfSize:16]];
        [_button addTarget:self action:@selector(toggleMenu)
          forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                    action:@selector(handlePan:)];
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
    CGFloat w = screen.size.width - 16;
    if (w > 560) w = 560;
    CGFloat h = screen.size.height - 48;
    if (h > 780) h = 780;
    CGFloat x = (screen.size.width - w) / 2, y = (screen.size.height - h) / 2;
    if (x < 8) x = 8; if (y < 8) y = 8;
    _panel = [[UIView alloc] initWithFrame:(CGRect){{x, y}, {w, h}}];
    [_panel setBackgroundColor:ant_color(0.05, 0.08, 0.06, 0.97)];
    [[_panel layer] setCornerRadius:14];
    [_panel setClipsToBounds:YES];

    UILabel *title = ant_label((CGRect){{12, 8}, {w - 150, 28}}, 17,
                               [UIColor whiteColor], YES);
    [title setText:@"Ant Legion Auto"];
    [_panel addSubview:title];
    [_panel addSubview:ant_button(self, @selector(hidePanel), @"Thu nhỏ",
        (CGRect){{w - 140, 8}, {64, 32}}, ant_color(0.25, 0.25, 0.25, 1), 13)];
    [_panel addSubview:ant_button(self, @selector(hidePanel), @"Đóng",
        (CGRect){{w - 70, 8}, {60, 32}}, ant_color(0.45, 0.16, 0.16, 1), 13)];

    _status = ant_label((CGRect){{12, 38}, {w - 24, 154}}, 11.5,
                        ant_color(0.85, 0.95, 0.85, 1), NO);
    [_panel addSubview:_status];

    _startBtn = ant_button(self, @selector(startStop), @"▶ Bắt đầu",
        (CGRect){{12, 194}, {w - 24, 42}}, ant_color(0.16, 0.42, 0.24, 1), 16);
    [_panel addSubview:_startBtn];

    _tabButtons = [NSMutableArray array];
    NSArray *tabNames = [NSArray arrayWithObjects:
        @"Nhiệm vụ ngày", @"Nhiệm vụ khác", @"Sự kiện", nil];
    CGFloat tabW = (w - 24 - 8) / 3;
    for (int i = 0; i < 3; i++) {
        UIButton *b = ant_button(self, @selector(switchTab:),
            [tabNames objectAtIndex:i],
            (CGRect){{12 + i * (tabW + 4), 242}, {tabW, 36}},
            ant_color(0.20, 0.20, 0.20, 1), 13);
        [b setTag:i];
        [_tabButtons addObject:b];
        [_panel addSubview:b];
    }

    CGFloat btnW = (w - 24 - 20) / 6;
    NSArray *ctrlNames = [NSArray arrayWithObjects:
        @"Chọn hết", @"Bỏ chọn", @"Đọc lại", @"Tìm Lua", @"Thử Lua",
        @"Cập nhật script", nil];
    SEL ctrlActions[6] = {@selector(selectAll), @selector(selectNone),
                          @selector(refreshLive), @selector(findLua),
                          @selector(tryLua), @selector(updateScript)};
    for (int i = 0; i < 6; i++) {
        [_panel addSubview:ant_button(self, ctrlActions[i],
            [ctrlNames objectAtIndex:i],
            (CGRect){{12 + i * (btnW + 4), 284}, {btnW, 32}},
            ant_color(0.10, 0.30, 0.45, 1), i == 5 ? 10 : 12)];
    }

    CGFloat logH = 84;
    _scroll = [[UIScrollView alloc] initWithFrame:
        (CGRect){{8, 322}, {w - 16, h - 322 - logH - 8}}];
    [_scroll setBackgroundColor:ant_color(1, 1, 1, 0.04)];
    [[_scroll layer] setCornerRadius:10];
    [_panel addSubview:_scroll];

    _logView = [[UITextView alloc] initWithFrame:
        (CGRect){{8, h - logH - 4}, {w - 16, logH}}];
    [_logView setEditable:NO];
    [_logView setSelectable:YES];
    [_logView setScrollEnabled:YES];
    [_logView setUserInteractionEnabled:YES];
    [_logView setShowsVerticalScrollIndicator:YES];
    [_logView setBackgroundColor:ant_color(1, 1, 1, 0.04)];
    [[_logView layer] setCornerRadius:10];
    [_logView setTextColor:ant_color(0.75, 0.85, 0.75, 1)];
    [_logView setFont:[UIFont systemFontOfSize:11]];
    [_logView setTextContainerInset:(UIEdgeInsets){4, 6, 4, 6}];
    [_panel addSubview:_logView];

    [window addSubview:_panel];
    [self rebuildRows];
    [self renderList];
}

- (void)rebuildRows {
    // preserve selections across rebuilds by id
    NSMutableDictionary *oldSel = [NSMutableDictionary dictionary];
    for (int t = 0; t < 3; t++)
        for (id row in _rows[t] ?: [NSArray array])
            [oldSel setObject:[row objectForKey:@"selected"]
                       forKey:[row objectForKey:@"id"]];
    _rows[0] = build_daily_rows();
    _rows[1] = build_other_rows();
    _rows[2] = build_event_rows();
    for (int t = 0; t < 3; t++) {
        for (NSMutableDictionary *row in _rows[t]) {
            NSNumber *old = [oldSel objectForKey:[row objectForKey:@"id"]];
            if (old && ![[row objectForKey:@"locked"] boolValue])
                [row setObject:old forKey:@"selected"];
        }
    }
}

- (void)renderList {
    if (!_scroll) return;
    for (UIView *sub in [[_scroll subviews] copy]) [sub removeFromSuperview];
    for (int i = 0; i < 3; i++) {
        UIButton *b = [_tabButtons objectAtIndex:i];
        [b setBackgroundColor:i == _tab ? ant_color(0.16, 0.42, 0.24, 1)
                                        : ant_color(0.20, 0.20, 0.20, 1)];
    }
    CGFloat w = [_scroll frame].size.width;
    CGFloat rowH = 56, y = 4;
    NSArray *rows = _rows[_tab];
    for (NSUInteger i = 0; i < [rows count]; i++) {
        NSMutableDictionary *row = [rows objectAtIndex:i];
        BOOL locked = [[row objectForKey:@"locked"] boolValue];
        BOOL selected = [[row objectForKey:@"selected"] boolValue];
        UIView *cell = [[UIView alloc] initWithFrame:(CGRect){{4, y}, {w - 8, rowH - 4}}];
        [cell setBackgroundColor:ant_color(1, 1, 1, locked ? 0.02 : 0.06)];
        [[cell layer] setCornerRadius:8];
        [cell setAlpha:locked ? 0.45 : 1.0];

        UIButton *check = ant_button(self, @selector(toggleRow:),
            selected && !locked ? @"☑" : @"☐",
            (CGRect){{2, 8}, {38, 36}}, ant_color(0, 0, 0, 0), 22);
        [check setTag:(NSInteger)i];
        [check setEnabled:!locked];
        [cell addSubview:check];

        BOOL hasParams = param_specs_for([row objectForKey:@"id"]) != nil;
        CGFloat textW = w - 8 - 44 - (hasParams ? 44 : 8);
        UILabel *name = ant_label((CGRect){{42, 3}, {textW, 26}}, 14,
                                  [UIColor whiteColor], YES);
        [name setText:[row objectForKey:@"name"]];
        [name setNumberOfLines:1];
        [[name layer] setMasksToBounds:YES];
        [cell addSubview:name];
        UILabel *detail = ant_label((CGRect){{42, 27}, {textW, 24}}, 11.5,
                                    ant_color(0.75, 0.85, 0.75, 1), NO);
        [detail setText:[row objectForKey:@"detail"]];
        [detail setNumberOfLines:2];
        [cell addSubview:detail];

        if (hasParams) {
            UIButton *gear = ant_button(self, @selector(openParams:), @"⚙",
                (CGRect){{w - 8 - 42, 8}, {38, 36}},
                ant_color(0.25, 0.25, 0.25, 1), 18);
            [gear setTag:(NSInteger)i];
            [cell addSubview:gear];
        }
        [_scroll addSubview:cell];
        y += rowH;
    }
    [_scroll setContentSize:(CGSize){w, y + 4}];
}

- (void)refreshStatus {
    if (!_status) return;
    NSString *acc = g_playerId[0] ? NSSTR(g_playerId) : @"chưa đọc được";
    NSString *liveLine = g_liveValid
        ? [NSString stringWithFormat:@"Live: OK (%s) acc %@ thành lv%d điểm %d",
           g_liveSource[0] ? g_liveSource : "?", acc, g_castleLevel, g_dailyScore]
        : [NSString stringWithFormat:@"Live: CHƯA ĐỌC ĐƯỢC — %@",
           NSSTR(g_liveError)];
    [_status setText:[NSString stringWithFormat:
        @"Hook: %@ · Socket: %@ · TX %ld / RX %ld\n"
        @"%@ · Kim cương: %@\n"
        @"Lua: %@ · Script v%d (%@)\nLần trước dừng ở: %@\nBước trước: %@\n%@",
        NSSTR(g_hookStatus), g_gameFd >= 0 ? @"đã thấy" : @"chưa thấy",
        g_txCount, g_rxCount, liveLine,
        g_crystalBalance >= 0
            ? [NSString stringWithFormat:@"%lld", g_crystalBalance]
            : @"chưa đọc được (bấm Thử Lua để đọc)",
        NSSTR(g_luaStatus), g_scriptVersion, NSSTR(g_scriptStatus),
        g_prevLuaStep[0] ? NSSTR(g_prevLuaStep) : @"-",
        g_prevLuaStepPrev[0] ? NSSTR(g_prevLuaStepPrev) : @"-",
        NSSTR(g_autoStatus)]];
    [_startBtn setTitle:g_autoRunning ? @"■ Dừng (vẫn nhận điểm cuối lượt)"
                                      : @"▶ Bắt đầu"
               forState:UIControlStateNormal];
    [_startBtn setBackgroundColor:g_autoRunning
        ? ant_color(0.45, 0.16, 0.16, 1)
        : (g_liveValid ? ant_color(0.16, 0.42, 0.24, 1)
                       : ant_color(0.35, 0.35, 0.35, 1))];
    if (_logView && g_uiLogLines && [g_uiLogLines count] != _logShownCount) {
        _logShownCount = [g_uiLogLines count];
        [_logView setText:[g_uiLogLines componentsJoinedByString:@"\n"]];
        NSUInteger len = [[_logView text] length];
        if (len) [_logView scrollRangeToVisible:(NSRange){len - 1, 1}];
    }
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
        ant_script_load_active();
        ant_script_check(NO);
        ant_lua_step_load_last();
        [window bringSubviewToFront:_panel];
        if (!g_hookInstalled) ant_install_hooks(); // rebinding is live-safe
        [self refreshStatus];
        [self refreshLive];
    }
}
- (void)hidePanel { [_panel setHidden:YES]; }
- (void)switchTab:(UIButton *)sender {
    _tab = (int)[sender tag];
    [self renderList];
}
- (void)toggleRow:(UIButton *)sender {
    NSMutableDictionary *row = [_rows[_tab] objectAtIndex:[sender tag]];
    if ([[row objectForKey:@"locked"] boolValue]) return;
    BOOL selected = [[row objectForKey:@"selected"] boolValue];
    [row setObject:[NSNumber numberWithBool:!selected] forKey:@"selected"];
    [self renderList];
}
- (void)selectAll {
    for (NSMutableDictionary *row in _rows[_tab])
        if (![[row objectForKey:@"locked"] boolValue])
            [row setObject:[NSNumber numberWithBool:YES] forKey:@"selected"];
    [self renderList];
}
- (void)selectNone {
    for (NSMutableDictionary *row in _rows[_tab])
        [row setObject:[NSNumber numberWithBool:NO] forKey:@"selected"];
    [self renderList];
}

- (void)refreshLive {
    if (_refreshing || g_autoRunning) return;
    if (!g_hookInstalled) ant_install_hooks();
    _refreshing = YES;
    g_autoRunning = YES; // dong bo: chan Bat dau chong + capture RX
    ant_auto_status("Đang đọc trạng thái live 3 tab...");
    [self refreshStatus];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BOOL liveOk = ant_refresh_live();
        g_autoRunning = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            _refreshing = NO;
            if (liveOk)
                ant_auto_status("Đã đọc live: acc %s, thành lv%d, điểm %d",
                                g_playerId, g_castleLevel, g_dailyScore);
            else
                ant_auto_status("Chưa đọc được live: %s. Vào thành, "
                                "bấm Đọc lại — chưa cho Bắt đầu",
                                g_liveError);
            [self rebuildRows];
            [self renderList];
            [self refreshStatus];
        });
    });
}

- (void)startStop {
    if (g_autoRunning && !_refreshing) {
        g_autoStop = YES;
        ant_lua_cancel_pending();
        ant_auto_status("Đang dừng, sẽ nhận điểm cuối lượt...");
        [self refreshStatus];
        return;
    }
    if (_refreshing || g_autoRunning) {
        ant_auto_status("Đang đọc live, chờ xong rồi bấm Bắt đầu");
        [self refreshStatus];
        return;
    }
    if (!g_hookInstalled) ant_install_hooks();
    long long liveAge = g_liveReadAt > 0
        ? (long long)time(NULL) - g_liveReadAt : 999999;
    if (!g_liveValid || !g_playerId[0] || g_castleLevel < 0 ||
        g_dailyScore < 0 || liveAge > 180) {
        ant_auto_status("Chưa cho Bắt đầu: chưa đọc được acc/thành/điểm "
                        "(%s). Đang đọc lại live...",
                        g_liveError[0] ? g_liveError : "dữ liệu cũ");
        ant_log_line("[AUTO] chan Bat dau: liveValid=%d acc=%s thanh=%d "
                     "diem=%d tuoi=%llds loi=%s",
                     g_liveValid, g_playerId[0] ? g_playerId : "?",
                     g_castleLevel, g_dailyScore, liveAge, g_liveError);
        [self refreshStatus];
        [self refreshLive];
        return;
    }
    NSMutableArray *selected[3];
    for (int t = 0; t < 3; t++) {
        selected[t] = [NSMutableArray array];
        for (id row in _rows[t])
            if ([[row objectForKey:@"selected"] boolValue] &&
                ![[row objectForKey:@"locked"] boolValue])
                [selected[t] addObject:[row objectForKey:@"id"]];
    }
    if (![selected[0] count] && ![selected[1] count] && ![selected[2] count]) {
        ant_auto_status("Chưa chọn mục nào");
        [self refreshStatus];
        return;
    }
    ant_script_load_active(); // pending nap tu luot nay, khong giua luot
    g_autoStop = NO;
    g_autoRunning = YES; // dong bo truoc dispatch: chong 2 luot chong
    NSArray *dailyIds = [selected[0] copy];
    NSArray *otherIds = [selected[1] copy];
    NSArray *eventIds = [selected[2] copy];
    // Thu panel truoc khi an UI game (nhu VMOS), cho game mot nhip
    // frame on dinh roi moi gui Lua dau tien. Bam ANT de xem/dung.
    [_panel setHidden:YES];
    ant_auto_status("Đang chạy, panel đã thu nhỏ — bấm ANT để xem/dừng");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 700 * 1000 * 1000),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ant_run_selected(dailyIds, otherIds, eventIds);
        BOOL liveOk = ant_refresh_live();
        g_autoRunning = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!liveOk)
                ant_auto_status("Xong lượt nhưng chưa đọc lại được live: "
                                "%s", g_liveError);
            else
                ant_auto_status(g_autoStop
                                    ? "Đã dừng, đã nhận điểm cuối lượt"
                                    : "Xong lượt chạy");
            [_panel setHidden:NO];
            if ([_panel superview])
                [[_panel superview] bringSubviewToFront:_panel];
            [self rebuildRows];
            [self renderList];
            [self refreshStatus];
        });
    });
    [self refreshStatus];
}

- (void)updateScript {
    ant_script_check(YES);
    ant_auto_status("Đang kiểm tra cập nhật script...");
    [self refreshStatus];
}
- (void)findLua {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *report = ant_lua_diagnostic();
        dispatch_async(dispatch_get_main_queue(), ^{
            ant_auto_status("Tìm Lua xong, xem log/hook-status.txt");
            if (g_uiLogLines) {
                for (NSString *line in [report componentsSeparatedByString:@"\n"])
                    if ([line length]) [g_uiLogLines addObject:line];
                while ([g_uiLogLines count] > 200)
                    [g_uiLogLines removeObjectAtIndex:0];
            }
            [self refreshStatus];
        });
    });
}

- (void)tryLua {
    if (g_autoRunning) {
        ant_auto_status("Đang chạy auto, không Thử Lua chồng");
        [self refreshStatus];
        return;
    }
    ant_auto_status("Thử Lua: lấy lua_State qua IL2CPP...");
    [self refreshStatus];
    // Run on the main queue; the probe logs pthread_main_np() so the
    // live log proves which thread executed the snippet.
    dispatch_async(dispatch_get_main_queue(), ^{
        ant_run_lua_probe();
        ant_auto_status("Thử Lua xong");
        [self refreshStatus];
    });
}

// ---- params dialog ----
- (void)openParams:(UIButton *)sender {
    NSMutableDictionary *row = [_rows[_tab] objectAtIndex:[sender tag]];
    _paramItemId = [row objectForKey:@"id"];
    NSArray *specs = param_specs_for(_paramItemId);
    if (!specs) return;
    if (_paramOverlay) [_paramOverlay removeFromSuperview];
    CGRect bounds = [_panel bounds];
    _paramOverlay = [[UIView alloc] initWithFrame:bounds];
    [_paramOverlay setBackgroundColor:ant_color(0.04, 0.06, 0.05, 0.98)];
    UILabel *title = ant_label((CGRect){{12, 10}, {bounds.size.width - 24, 30}},
                               16, [UIColor whiteColor], YES);
    [title setText:[NSString stringWithFormat:@"Thông số · %@",
                    [row objectForKey:@"name"]]];
    [_paramOverlay addSubview:title];
    UILabel *scope = ant_label((CGRect){{12, 40}, {bounds.size.width - 24, 22}},
                               12, ant_color(0.75, 0.85, 0.75, 1), NO);
    [scope setText:[NSString stringWithFormat:@"Lưu theo tài khoản: %@", ant_scope()]];
    [_paramOverlay addSubview:scope];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:
        (CGRect){{8, 66}, {bounds.size.width - 16, bounds.size.height - 66 - 60}}];
    [_paramOverlay addSubview:scroll];
    _paramFields = [NSMutableArray array];
    CGFloat y = 4, w = bounds.size.width - 16;
    for (NSString *spec in specs) {
        NSArray *parts = [spec componentsSeparatedByString:@"|"];
        NSString *key = [parts objectAtIndex:0];
        NSString *label = [parts count] > 1 ? [parts objectAtIndex:1] : key;
        NSString *type = [parts count] > 2 ? [parts objectAtIndex:2] : @"text";
        NSString *def = [parts count] > 3 ? [parts objectAtIndex:3] : @"";
        NSString *value = ant_param(_paramItemId, key, def);
        UILabel *l = ant_label((CGRect){{8, y}, {w - 16, 36}}, 13,
                               [UIColor whiteColor], NO);
        [l setText:label];
        [scroll addSubview:l];
        y += 38;
        id field;
        if ([type isEqualToString:@"bool"]) {
            UISwitch *sw = [[UISwitch alloc] initWithFrame:(CGRect){{8, y}, {60, 32}}];
            [sw setOn:[value intValue] != 0 || [value isEqualToString:@"true"]];
            [scroll addSubview:sw];
            field = sw;
            y += 40;
        } else {
            UITextField *tf = [[UITextField alloc]
                initWithFrame:(CGRect){{8, y}, {w - 16, 36}}];
            [tf setText:value];
            [tf setTextColor:[UIColor whiteColor]];
            [tf setBackgroundColor:ant_color(1, 1, 1, 0.10)];
            [[tf layer] setCornerRadius:8];
            [tf setAutocorrectionType:UITextAutocorrectionTypeNo];
            [tf setAutocapitalizationType:UITextAutocapitalizationTypeNone];
            [scroll addSubview:tf];
            field = tf;
            y += 44;
        }
        [_paramFields addObject:[NSDictionary dictionaryWithObjectsAndKeys:
            key, @"key", type, @"type", field, @"field", nil]];
    }
    [scroll setContentSize:(CGSize){w, y + 8}];
    CGFloat btnW = (bounds.size.width - 24 - 8) / 2;
    [_paramOverlay addSubview:ant_button(self, @selector(saveParams), @"Lưu",
        (CGRect){{12, bounds.size.height - 52}, {btnW, 40}},
        ant_color(0.16, 0.42, 0.24, 1), 15)];
    [_paramOverlay addSubview:ant_button(self, @selector(closeParams), @"Hủy",
        (CGRect){{20 + btnW, bounds.size.height - 52}, {btnW, 40}},
        ant_color(0.45, 0.16, 0.16, 1), 15)];
    [_panel addSubview:_paramOverlay];
}
- (void)closeParams {
    [_paramOverlay removeFromSuperview];
    _paramOverlay = nil;
}
- (void)saveParams {
    for (NSDictionary *entry in _paramFields) {
        NSString *key = [entry objectForKey:@"key"];
        NSString *type = [entry objectForKey:@"type"];
        id field = [entry objectForKey:@"field"];
        NSString *value;
        if ([type isEqualToString:@"bool"])
            value = [field isOn] ? @"1" : @"0";
        else
            value = [field text] ?: @"";
        // NV41 roll budget is forced to 0 on iOS
        if ([_paramItemId isEqualToString:@"daily_41"]) value = @"0";
        ant_param_set(_paramItemId, key, value);
    }
    ant_log_line("[UI] da luu thong so %s theo acc %s",
                 [_paramItemId UTF8String], [ant_scope() UTF8String]);
    [self closeParams];
    [self rebuildRows];
    [self renderList];
    [self refreshStatus];
}

+ (void)startAntLegionTool {
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ant_delayed_init(); });
        }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ ant_delayed_init(); });
}
@end

static void ant_watchdog(void) {
    // No auto hook here: panel open installs hooks (rebinding, live-safe).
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
    ant_log_line("[AntTweak] init v2.0 panel 3 tab (iContainer) bundle=%s log=%s",
                 bid, g_logPath);
    if (!g_controller) g_controller = [[LCAntLegionTool alloc] init];
    [g_controller ensureUI];
    ant_hook_load_last_step();
    ant_lua_step_load_last();
    ant_watchdog();
}

