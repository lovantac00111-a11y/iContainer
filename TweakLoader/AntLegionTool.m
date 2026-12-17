//
//  AntLegionTool.m
//  TweakLoader (iContainer built-in tool, modelled on AutoClicker)
//
//  Floating "ANT" button + VMOS-style 3-tab panel (Nhiem vu ngay / Nhiem vu
//  khac / Su kien) inside Ant Legion. LUA-ONLY (native framework v2):
//  every task/event runs by pressing the real game UI through the Lua
//  bridge (builtin flows, or declarative schema-2 script tasks from the
//  signed auto-update bundle interpreted natively). There is no socket
//  task path, no run_mode, no fallback: items without a Lua flow are
//  locked with a reason. The 8085 hooks only OBSERVE TX/RX for the
//  crystal guard/diagnostics; a blocked crystal packet seen inside a
//  Lua item window is dropped when it sits whole in one send buffer at
//  a packet boundary, otherwise it is detected, the run stops, and the
//  log says so (never claimed as blocked). Guard: UI snapshot before/
//  after every read/press/require, expectPanel required for presses,
//  crystal measured after every press/require, paid-shop danger abort,
//  NV29 sole crystal exception under native price cap + verification.
//  Opening the panel single-flight: load script, background update
//  check, install hooks, resolve Lua/fetch state/probe, poll live model,
//  rebuild rows; Start only when Lua + live are fresh. Sanitized logs
//  ship to luu's server (allowlist prefixes, redaction, durable queue).
//  Enabled per-app by guestAppInfo[@"enableAntLegion"].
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
static os_unfair_lock g_sendLock = OS_UNFAIR_LOCK_INIT;  // serialize game sends (TX gate)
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
// True danger only: press/require opened a paid shop, crystals fell,
// or a blocked TX was seen. Wrong-UI / stuck scene panels set
// g_luaWrongUiAbort instead and must never fail canary or poison
// later items: finally-cleanup closes them and clears the abort.
static volatile BOOL g_trueDangerAbort = NO;
static volatile BOOL g_luaWrongUiAbort = NO;
// Panel shop ky vong khai bao trong flow cua muc dang chay (expect/
// panel/keepPanel/code): chi cac panel nay moi duoc mien danger o muc
// do, va press van bat buoc expectPanel dung panel. GiftWin/VOUCHER/
// CHARGE/FIRSTPAY/shop nap khong bao gio mien.
static NSSet *g_declaredShopPanels = nil;
static int g_requireCountInItem = 0; // tran require/muc (registry)
static void ant_ui_log_push(const char *msg);
static BOOL ant_blocked_send(int dest, int cmd);
static void ant_log_ship_enqueue(const char *msg);
static void ant_log_ship_kick(void);
static NSString *ant_script_path(NSString *name);
// Native framework version: bundle "minNative" must be <= this.
enum { ANT_NATIVE_VERSION = 5 };
// Crystal guard window (one Lua item at a time, worker thread owns it).
static volatile BOOL g_guardWindow = NO;
static volatile long long g_guardKcBaseline = -1;
static volatile long long g_guardKcAllowance = 0; // NV29 verified price
static volatile BOOL g_guardViolation = NO;       // blocked TX / KC drop
static volatile BOOL g_canaryRun = NO;   // first run of a downloaded script
static volatile BOOL g_canaryFailed = NO;
static char g_canaryFailureReason[160] = {0};
// Set by a press/require/script-read since the last snapshot with no
// undeclared paid-shop panel. This attributes a later shop overlay to
// our action; a shop already open before any such action is handled
// cleanly (Back/X) and must not fail canary.
static volatile BOOL g_actionSinceCleanSnapshot = NO;
static void ant_canary_fail(const char *reason) {
    if (!g_canaryRun || g_canaryFailed) return;
    g_canaryFailed = YES;
    snprintf(g_canaryFailureReason, sizeof(g_canaryFailureReason),
             "%s", reason ? reason : "loi that o luot canary");
}
static char g_prepStatus[256] = "chưa chuẩn bị";
static volatile BOOL g_prepRunning = NO;
static volatile BOOL g_luaReady = NO;
static volatile long long g_luaReadyAt = 0;
static char g_guardStatus[160] = "guard sẵn sàng";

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
enum { ANT_TASK_OK = 0, ANT_TASK_NOT_READY = 1, ANT_TASK_PARTIAL = 2,
       ANT_TASK_STOPPED = 3, ANT_TASK_DANGER = 4 };
static BOOL ant_lua_exec(const char *tag, NSString *snippet,
                         int queueTimeoutMs, AntLuaResult *out);
static BOOL ant_lua_exec_ex(const char *tag, NSString *snippet,
                            int queueTimeoutMs, AntLuaResult *out,
                            BOOL scriptCode);
static BOOL ant_require_endpoint(NSString *endpoint, NSDictionary *args,
                                 AntLuaResult *out);
typedef struct {
    const char *id; int kind; const char *send; const char *fn;
    const char *argsSpec;
} AntRequireDef;
static const AntRequireDef *ant_require_def(NSString *endpoint);
static BOOL ant_item_has_flow(NSString *itemId);
static void ant_lua_exec_here(const char *tag, NSString *snippet,
                              AntLuaResult *out);
static void ant_lua_cancel_pending(void);
static BOOL ant_lua_wait_ms(int ms);
static long long ant_lua_crystal(void);
static volatile BOOL g_luaCacheStale = YES;

static void ant_log_line(const char *fmt, ...) {
    char msg[4096];
    va_list ap; va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    NSLog(@"[AntTweak] %@", NSSTR(msg));
    ant_ui_log_push(msg);
    ant_log_ship_enqueue(msg);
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
// ios-script-<version>.json. Schema 2: {schema:2,version,name,
// minNative,defaults:{item:{key:value}},snippets:{ten:lua<=8192},
// tasks:{itemId:{params,deadlineSec,steps:[op...]}}} interpreted by
// the native step interpreter (ops documented in SCRIPT_UPDATE.md).
// Schema 1 bundles (snippets/defaults only) still load. Tai xong chi
// nap tu luot chay ke tiep (pending -> active o dau luot/mo panel),
// khong bao gio giua luot, khong ha cap pending. Luot dau cua ban tai
// ve la canary: danger shop/KC giam/vi pham TX -> danh dau ban loi,
// quay ban truoc. Guard kim cuong/shop nam native, script khong tu
// cap quyen: lenh KC trong bundle bi tu choi, NV29 la ngoai le duy
// nhat qua crystalPress + tran gia native + param nguoi dung.
static int g_scriptVersion = 0; // 0 = ban nhung trong IPA
static int g_scriptSchema = 0;
static NSDictionary *g_scriptSnippets = nil;
static NSDictionary *g_scriptDefaults = nil;
static NSDictionary *g_scriptTasks = nil;
static char g_scriptStatus[200] = "chua kiem tra";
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


// ---- Log shipper: sanitized ant_log_line copies to luu's server ----
// Only allowlisted prefixes ship. Redaction: credentials (token/
// password/otp/secret/authorization values), e-mails, long opaque
// strings, filesystem paths, JSON-looking payloads; line capped.
// Durable queue Documents/AntTweak/log_queue.jsonl (cap 2MB, oldest
// dropped), background batch POST with backoff; a batch leaves the
// queue only on HTTP 2xx. Auth: per-iOS key delivered inside the
// SIGNED script manifest (logKeyId/logIngestKey), cached in Documents;
// never in the IPA or the script bundle. Server derives source=ios
// from the key. Native toggle in the panel (default on).
static char g_logShipStatus[160] = "log server: chưa gửi";
static NSString *g_logKeyId = nil;
static NSString *g_logKey = nil;
static NSString *g_logIngestURL = nil;
static os_unfair_lock g_logShipLock = OS_UNFAIR_LOCK_INIT;
static BOOL g_logShipBusy = NO;
static double g_logShipNextTry = 0;
static int g_logShipBackoffSec = 30;

static BOOL ant_log_ship_enabled(void) {
    id v = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"ant_log_ship_enabled"];
    return v ? [v boolValue] : YES;
}
static void ant_log_ship_set_enabled(BOOL on) {
    [[NSUserDefaults standardUserDefaults]
        setObject:[NSNumber numberWithBool:on]
           forKey:@"ant_log_ship_enabled"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    snprintf(g_logShipStatus, sizeof(g_logShipStatus),
             "log server: %s", on ? "bật" : "tắt (native)");
    if (on) ant_log_ship_kick();
}
static NSString *ant_log_queue_path(void) {
    return ant_script_path(@"log_queue.jsonl");
}
static void ant_log_key_load(void) {
    if (g_logKey) return;
    NSData *d = [NSData dataWithContentsOfFile:
        ant_script_path(@"log_key.json")];
    if (!d) return;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![o isKindOfClass:[NSDictionary class]]) return;
    g_logKeyId = [o objectForKey:@"logKeyId"];
    g_logKey = [o objectForKey:@"logIngestKey"];
    g_logIngestURL = [o objectForKey:@"logIngestUrl"];
    if (![g_logKey isKindOfClass:[NSString class]] || ![g_logKey length]) {
        g_logKey = nil; g_logKeyId = nil; g_logIngestURL = nil;
    }
}
// Called with fields from the verified signed manifest only.
static void ant_log_key_store(NSString *keyId, NSString *key,
                              NSString *url) {
    if (![key isKindOfClass:[NSString class]] || [key length] < 16 ||
        [key length] > 256)
        return;
    if (![keyId isKindOfClass:[NSString class]] || ![keyId length] ||
        [keyId length] > 64)
        keyId = @"ios";
    if (![url isKindOfClass:[NSString class]] ||
        ![url hasPrefix:@"https://ant.autoantlegion.online/"])
        url = @"https://ant.autoantlegion.online/auto/api/lua-log";
    g_logKeyId = keyId; g_logKey = key; g_logIngestURL = url;
    NSDictionary *o = @{@"logKeyId": keyId, @"logIngestKey": key,
                        @"logIngestUrl": url};
    NSData *d = [NSJSONSerialization dataWithJSONObject:o options:0
                                                  error:nil];
    NSString *path = ant_script_path(@"log_key.json");
    [d writeToFile:path atomically:YES];
    [[NSFileManager defaultManager]
        setAttributes:@{NSFilePosixPermissions: @0600}
         ofItemAtPath:path error:nil];
    ant_log_ship_kick();
}
static NSString *ant_log_sanitize(const char *msg) {
    static NSArray *prefixes = nil;
    static NSArray *regexes = nil;
    if (!prefixes) {
        prefixes = @[@"[AUTO]", @"[LUA-UI]", @"[LUA]", @"[SCRIPT]",
                     @"[HOOK]", @"[UI]", @"[GUARD]", @"[AntTweak]"];
        NSArray *patterns = @[
            @"(?i)(token|password|passwd|otp|secret|authorization|api[_-]?key)\\s*[:=]\\s*\\S+",
            @"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}",
            @"[A-Za-z0-9+/=_-]{40,}",
            @"(/var/|/private/|/Users/|/home/)[^\\s\"']*",
            @"\\{[^}]{80,}\\}"];
        NSMutableArray *compiled = [NSMutableArray array];
        for (NSString *pat in patterns) {
            NSRegularExpression *re = [NSRegularExpression
                regularExpressionWithPattern:pat options:0 error:nil];
            if (re) [compiled addObject:re];
        }
        regexes = compiled;
    }
    NSString *line = NSSTR(msg);
    if (!line) return nil;
    BOOL allowed = NO;
    for (NSString *p in prefixes)
        if ([line hasPrefix:p]) { allowed = YES; break; }
    if (!allowed) return nil;
    if ([line length] > 500) line = [line substringToIndex:500];
    for (NSRegularExpression *re in regexes)
        line = [re stringByReplacingMatchesInString:line options:0
            range:NSMakeRange(0, [line length])
            withTemplate:@"<redacted>"];
    return line;
}
static void ant_log_ship_enqueue(const char *msg) {
    if (!ant_log_ship_enabled()) return;
    NSString *line = ant_log_sanitize(msg);
    if (!line) return;
    static long long logSeq = 0;
    long long tsNow = (long long)time(NULL);
    NSDictionary *entry = @{
        @"entryId": [NSString stringWithFormat:@"ios-%lld-%lld",
                     tsNow, ++logSeq],
        @"ts": [NSNumber numberWithLongLong:tsNow],
        @"playerId": g_playerId[0] ? NSSTR(g_playerId) : @"",
        @"castleLevel": [NSNumber numberWithInt:g_castleLevel],
        @"scriptVersion": [NSNumber numberWithInt:g_scriptVersion],
        @"source": @"ios",
        @"line": line};
    NSData *d = [NSJSONSerialization dataWithJSONObject:entry options:0
                                                  error:nil];
    if (!d) return;
    os_unfair_lock_lock(&g_logShipLock);
    NSString *path = ant_log_queue_path();
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path
            contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:d];
        [fh writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        unsigned long long size = [fh offsetInFile];
        [fh closeFile];
        if (size > 2 * 1024 * 1024) { // cap 2MB: drop oldest half
            NSData *all = [NSData dataWithContentsOfFile:path];
            if (all && [all length] > 1024 * 1024) {
                NSData *tail = [all subdataWithRange:
                    NSMakeRange([all length] - 1024 * 1024, 1024 * 1024)];
                const char *bytes = [tail bytes];
                NSUInteger cut = 0;
                while (cut < [tail length] && bytes[cut] != '\n') cut++;
                if (cut < [tail length])
                    [[tail subdataWithRange:
                        NSMakeRange(cut + 1, [tail length] - cut - 1)]
                        writeToFile:path atomically:YES];
            }
        }
    }
    os_unfair_lock_unlock(&g_logShipLock);
    ant_log_ship_kick();
}
static void ant_log_ship_kick(void) {
    if (!ant_log_ship_enabled()) return;
    ant_log_key_load();
    if (!g_logKey) {
        snprintf(g_logShipStatus, sizeof(g_logShipStatus),
                 "log server: chờ khóa từ manifest ký");
        return;
    }
    os_unfair_lock_lock(&g_logShipLock);
    double now = [[NSDate date] timeIntervalSince1970];
    if (g_logShipBusy || now < g_logShipNextTry) {
        os_unfair_lock_unlock(&g_logShipLock);
        return;
    }
    g_logShipBusy = YES;
    os_unfair_lock_unlock(&g_logShipLock);
    dispatch_async(dispatch_get_global_queue(
        DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        for (;;) {
            os_unfair_lock_lock(&g_logShipLock);
            NSString *path = ant_log_queue_path();
            NSString *text = [NSString stringWithContentsOfFile:path
                encoding:NSUTF8StringEncoding error:nil];
            NSArray *lines = [text length]
                ? [text componentsSeparatedByString:@"\n"] : @[];
            NSMutableArray *batch = [NSMutableArray array];
            NSUInteger bytes = 0;
            for (NSString *l in lines) {
                if (![l length]) continue;
                if ([batch count] >= 100 || bytes > 256 * 1024) break;
                id e = [NSJSONSerialization JSONObjectWithData:
                    [l dataUsingEncoding:NSUTF8StringEncoding]
                    options:0 error:nil];
                if ([e isKindOfClass:[NSDictionary class]]) {
                    [batch addObject:e];
                    bytes += [l length] + 1;
                }
            }
            os_unfair_lock_unlock(&g_logShipLock);
            if (![batch count]) {
                snprintf(g_logShipStatus, sizeof(g_logShipStatus),
                         "log server: đã gửi hết hàng đợi");
                break;
            }
            NSDictionary *body = @{@"entries": batch};
            NSData *payload = [NSJSONSerialization
                dataWithJSONObject:body options:0 error:nil];
            NSMutableURLRequest *req = [NSMutableURLRequest
                requestWithURL:[NSURL URLWithString:
                    g_logIngestURL ?:
                    @"https://ant.autoantlegion.online/auto/api/lua-log"]
                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                timeoutInterval:15];
            [req setHTTPMethod:@"POST"];
            [req setValue:@"application/json"
                forHTTPHeaderField:@"Content-Type"];
            // Server log: header X-Ant-Log-Key, khoa iOS rieng suy
            // source=ios (client khai source bi bo qua).
            [req setValue:g_logKey forHTTPHeaderField:@"X-Ant-Log-Key"];
            [req setHTTPBody:payload];
            __block NSInteger status = 0;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [[[NSURLSession sharedSession] dataTaskWithRequest:req
                completionHandler:^(NSData *data, NSURLResponse *resp,
                                    NSError *err) {
                    status = err ? 0
                        : [(NSHTTPURLResponse *)resp statusCode];
                    dispatch_semaphore_signal(sem);
                }] resume];
            dispatch_semaphore_wait(sem,
                dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
            if (status < 200 || status >= 300) {
                g_logShipNextTry = [[NSDate date] timeIntervalSince1970]
                    + g_logShipBackoffSec;
                snprintf(g_logShipStatus, sizeof(g_logShipStatus),
                         "log server: gửi lỗi HTTP %ld, thử lại sau %ds",
                         (long)status, g_logShipBackoffSec);
                if (g_logShipBackoffSec < 1800)
                    g_logShipBackoffSec *= 2;
                break;
            }
            g_logShipBackoffSec = 30;
            g_logShipNextTry = 0;
            // Remove exactly the sent prefix lines.
            os_unfair_lock_lock(&g_logShipLock);
            NSString *cur = [NSString stringWithContentsOfFile:path
                encoding:NSUTF8StringEncoding error:nil] ?: @"";
            NSArray *curLines = [cur componentsSeparatedByString:@"\n"];
            NSMutableArray *rest = [NSMutableArray array];
            NSUInteger sent = [batch count], seen = 0;
            for (NSString *l in curLines) {
                if (![l length]) continue;
                if (seen < sent) { seen++; continue; }
                [rest addObject:l];
            }
            [[rest componentsJoinedByString:@"\n"]
                writeToFile:path atomically:YES
                   encoding:NSUTF8StringEncoding error:nil];
            os_unfair_lock_unlock(&g_logShipLock);
            snprintf(g_logShipStatus, sizeof(g_logShipStatus),
                     "log server: đã gửi %lu dòng, còn %lu",
                     (unsigned long)sent, (unsigned long)[rest count]);
            if (![rest count]) break;
        }
        os_unfair_lock_lock(&g_logShipLock);
        g_logShipBusy = NO;
        os_unfair_lock_unlock(&g_logShipLock);
    });
}



// ---- schema-2 validator (mirror: tools/publish_ios_script.py) ----
static NSArray *ant_script_ops(void) {
    static NSArray *ops = nil;
    if (!ops) ops = @[@"mainGate", @"worldGate", @"cleanupMain",
        @"back", @"dismiss", @"expect",
        @"openBuilding", @"openPress", @"read", @"press", @"wait",
        @"poll", @"require", @"verifyDaily", @"if", @"repeat",
        @"forEach", @"set", @"log", @"break", @"continue", @"stop"];
    return ops;
}
static NSArray *ant_script_snippet_names(void) {
    static NSArray *names = nil;
    if (!names) names = @[
        @"DailyBoxes", @"DailyCanReceive", @"DailyClose",
        @"DailyPersonal", @"DailyPersonalBtn", @"DailyTaskBtn",
        @"FlowerClick", @"FlowerState", @"GainBubble", @"GainState",
        @"PubInfo", @"PubRoom", @"PubTickets", @"QuizOk",
        @"QuizQuestion", @"UnionGiftClaim", @"UnionGiftEntry",
        @"UnionGiftState", @"UnionHelpPress", @"UnionMain",
        @"WishingFree", @"WorshipBxh", @"WorshipMore",
        @"WorshipMoreOpen", @"WorshipPress",
        @"check_panel", @"press_path", @"press_root_name",
        @"building_jump", @"building_click", @"building_click_item",
        @"wishing_press", @"pub_select", @"pub_draw", @"quiz_select",
        @"dismiss", @"other_press", @"union_scroll", @"daily_box"];
    return names;
}
static BOOL ant_script_item_allowed(NSString *itemId) {
    static NSArray *other = nil;
    if (!other) other = @[@"shop_dragonlair", @"shop_arena", @"st_auto",
        @"snail_auto", @"he_auto", @"ladybug_info", @"insect_farm_auto",
        @"union_gift_auto", @"gain_harvest_auto", @"minewar_auto",
        @"beast_manor_auto", @"eco_sim_auto", @"wargod_dispatch_auto",
        @"pheromone_auto", @"adventure_auto", @"tree_dead_train_auto"];
    if ([other containsObject:itemId]) return YES;
    if ([itemId hasPrefix:@"daily_"]) {
        NSString *n = [itemId substringFromIndex:6];
        int tid = [n intValue];
        return tid >= 1 && tid < 64 &&
            [n isEqualToString:[NSString stringWithFormat:@"%d", tid]];
    }
    if ([itemId hasPrefix:@"event_"] && [itemId length] > 6 &&
        [itemId length] <= 48) {
        NSCharacterSet *bad = [[NSCharacterSet
            alphanumericCharacterSet] invertedSet];
        return [[itemId substringFromIndex:6]
            rangeOfCharacterFromSet:bad].location == NSNotFound ||
            [[[itemId substringFromIndex:6]
                stringByReplacingOccurrencesOfString:@"_" withString:@""]
                rangeOfCharacterFromSet:bad].location == NSNotFound;
    }
    return NO;
}
// Any Lua code coming from a bundle: size cap, banned crystal commands,
// no dynamic code loading / OS / IO, Require only via the native
// registry allowlist (exact function names verified from PC code).
static BOOL ant_script_code_ok(NSString *code) {
    if (![code isKindOfClass:[NSString class]] || ![code length] ||
        [code lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 8192)
        return NO;
    NSString *flat = [[code stringByReplacingOccurrencesOfString:@" "
        withString:@""] stringByReplacingOccurrencesOfString:@"\t"
        withString:@""];
    static NSArray *banned = nil;
    if (!banned) banned = @[@"(99,3", @"(1043,4", @"(1043,8",
        @"(1043,12", @"(135,7", @"(1536,2", @"(1029,25", @"(1029,6",
        @"(1504,8", @"(1032,3", @"(1522,4", @"(1300,17", @"(503,2",
        @"(129,2", @"(129,3", @"(129,14", @"(129,15", @"(1246,2",
        @"(1246,3", @"(1246,14", @"(1246,15", @"(1001,6", @"(1006,4"];
    for (NSString *bad in banned)
        if ([flat rangeOfString:bad].location != NSNotFound) return NO;
    static NSArray *danger = nil;
    if (!danger) danger = @[@"loadstring", @"load(", @"dofile",
        @"require(", @"os.", @"io.", @"debug.", @"getfenv", @"setfenv",
        @"_G[", @"_G.", @"rawset(_G"];
    NSString *lower = [code lowercaseString];
    for (NSString *bad in danger)
        if ([lower rangeOfString:bad].location != NSNotFound) return NO;
    // Strip allowlisted Require calls, then any remaining *Send.Require*
    // or generic Require( is an unvetted endpoint: reject.
    NSString *scan = code;
    for (NSString *fn in @[@"ActiverewardSend.RequireQuery",
                           @"ItemSend.RequireListItem"])
        scan = [scan stringByReplacingOccurrencesOfString:fn
                                               withString:@""];
    if ([scan rangeOfString:@"Require"].location != NSNotFound)
        return NO;
    return YES;
}
static BOOL ant_script_value_ok(id v, int depth);
static BOOL ant_script_steps_ok(id steps, NSString *itemId, int depth,
                                int *budget) {
    if (![steps isKindOfClass:[NSArray class]] || depth > 4) return NO;
    if ([steps count] > 200) return NO;
    for (id st in steps) {
        if (--(*budget) < 0) return NO;
        if (![st isKindOfClass:[NSDictionary class]]) return NO;
        NSString *op = [st objectForKey:@"op"];
        if (![op isKindOfClass:[NSString class]] ||
            ![ant_script_ops() containsObject:op])
            return NO;
        for (id k in st)
            if (!ant_script_value_ok([st objectForKey:k], depth))
                return NO;
        if ([op isEqualToString:@"press"]) {
            // expectPanel bat buoc (hoac main=true): khong an mu.
            id panel = [st objectForKey:@"expectPanel"];
            BOOL main = [[st objectForKey:@"main"] boolValue] ||
                [[st objectForKey:@"world"] boolValue];
            if (!main && (![panel isKindOfClass:[NSString class]] ||
                          ![panel length] || [panel length] > 80))
                return NO;
            if (![st objectForKey:@"snippet"] &&
                ![st objectForKey:@"code"] &&
                ![st objectForKey:@"path"] &&
                ![st objectForKey:@"root"])
                return NO;
            if ([st objectForKey:@"crystalPress"] &&
                ![itemId isEqualToString:@"daily_29"])
                return NO; // script khong tu cap KC ngoai NV29 native
        }
        if ([op isEqualToString:@"read"] || [op isEqualToString:@"poll"]) {
            if (![st objectForKey:@"snippet"] &&
                ![st objectForKey:@"code"] &&
                ![st objectForKey:@"panel"])
                return NO;
        }
        if ([op isEqualToString:@"require"]) {
            const AntRequireDef *def =
                ant_require_def([st objectForKey:@"endpoint"]);
            if (!def) return NO; // endpoint ngoai registry
            id args = [st objectForKey:@"args"];
            if (args && ![args isKindOfClass:[NSDictionary class]])
                return NO;
            for (id key in args ?: @{}) {
                NSString *spec =
                    [NSString stringWithFormat:@"%@:", key];
                if (!strstr(def->argsSpec, [spec UTF8String]))
                    return NO; // khoa ngoai schema
                id v = [args objectForKey:key];
                if (![v isKindOfClass:[NSString class]] &&
                    ![v isKindOfClass:[NSNumber class]])
                    return NO;
                if ([v isKindOfClass:[NSString class]] &&
                    [v length] > 200)
                    return NO;
            }
        }
        if ([op isEqualToString:@"dismiss"]) {
            id kp = [st objectForKey:@"keepPanel"];
            if (kp && ![kp isKindOfClass:[NSNumber class]] &&
                !([kp isKindOfClass:[NSString class]] &&
                  [kp length] && [kp length] <= 80))
                return NO;
        }
        if ([op isEqualToString:@"stop"]) {
            NSString *code = [st objectForKey:@"code"] ?:
                ([st objectForKey:@"status"] ?: @"ok");
            if (![code isEqualToString:@"ok"] &&
                ![code isEqualToString:@"partial"] &&
                ![code isEqualToString:@"not_ready"])
                return NO;
        }
        if ([op isEqualToString:@"wait"]) {
            int ms = [[st objectForKey:@"ms"] intValue];
            if (ms < 0 || ms > 30000) return NO;
        }
        if ([op isEqualToString:@"poll"]) {
            int t = [[st objectForKey:@"timeoutMs"] intValue];
            int iv = [[st objectForKey:@"intervalMs"] intValue];
            if (t < 0 || t > 60000 || (iv && iv < 200)) return NO;
        }
        if ([op isEqualToString:@"repeat"]) {
            int n = [[st objectForKey:@"times"] intValue];
            if (n < 0 || n > 50) return NO;
            if (!ant_script_steps_ok([st objectForKey:@"steps"], itemId,
                                     depth + 1, budget))
                return NO;
        }
        if ([op isEqualToString:@"forEach"]) {
            id list = [st objectForKey:@"list"];
            id var = [st objectForKey:@"var"];
            if (![var isKindOfClass:[NSString class]] || ![var length])
                return NO;
            if (list && (![list isKindOfClass:[NSArray class]] ||
                         [list count] > 100))
                return NO;
            if (!list && ![st objectForKey:@"listVar"]) return NO;
            if (!ant_script_steps_ok([st objectForKey:@"steps"], itemId,
                                     depth + 1, budget))
                return NO;
        }
        if ([op isEqualToString:@"if"]) {
            if (![st objectForKey:@"cond"]) return NO;
            if (!ant_script_steps_ok([st objectForKey:@"then"] ?: @[],
                                     itemId, depth + 1, budget))
                return NO;
            if (!ant_script_steps_ok([st objectForKey:@"else"] ?: @[],
                                     itemId, depth + 1, budget))
                return NO;
        }
        if ([op isEqualToString:@"openPress"]) {
            id sub = [st objectForKey:@"steps"];
            if (![sub isKindOfClass:[NSArray class]] ||
                [sub count] > 12)
                return NO;
            for (id one in sub) {
                if (![one isKindOfClass:[NSDictionary class]] ||
                    !ant_script_value_ok(one, depth + 1))
                    return NO;
            }
        }
        if ([op isEqualToString:@"openBuilding"]) {
            int bt = [[st objectForKey:@"buildType"] intValue];
            id panel = [st objectForKey:@"panel"];
            if (bt <= 0 || bt > 99999 ||
                ![panel isKindOfClass:[NSString class]] ||
                ![panel length])
                return NO;
        }
    }
    return YES;
}
static BOOL ant_script_value_ok(id v, int depth) {
    if (depth > 6) return NO;
    if ([v isKindOfClass:[NSString class]])
        return [v length] <= 8192;
    if ([v isKindOfClass:[NSNumber class]]) return YES;
    if ([v isKindOfClass:[NSArray class]]) {
        if ([v count] > 200) return NO;
        for (id e in v) if (!ant_script_value_ok(e, depth + 1)) return NO;
        return YES;
    }
    if ([v isKindOfClass:[NSDictionary class]]) {
        if ([v count] > 64) return NO;
        for (id k in v) {
            if (![k isKindOfClass:[NSString class]] || [k length] > 80)
                return NO;
            id val = [v objectForKey:k];
            if ([k isEqualToString:@"code"] &&
                !ant_script_code_ok(val))
                return NO;
            if (!ant_script_value_ok(val, depth + 1)) return NO;
        }
        return YES;
    }
    return v == [NSNull null];
}
static BOOL ant_script_validate(NSData *data, int *versionOut,
                                NSDictionary **snipsOut,
                                NSDictionary **defaultsOut,
                                NSDictionary **tasksOut,
                                int *schemaOut) {
    if (!data || [data length] == 0 || [data length] > 2 * 1024 * 1024)
        return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0
                                               error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    int version = [[obj objectForKey:@"version"] intValue];
    if (version <= 0) return NO;
    int schema = [obj objectForKey:@"schema"]
        ? [[obj objectForKey:@"schema"] intValue] : 1;
    if (schema < 1 || schema > 2) return NO;
    int minNative = [[obj objectForKey:@"minNative"] intValue];
    if (minNative > ANT_NATIVE_VERSION) return NO;
    static NSArray *nativeOnly = nil;
    if (!nativeOnly)
        nativeOnly = @[@"UiSnapshot", @"Probe", @"MainCheck", @"NavScene",
                       @"Back", @"GotoCity", @"VipCheck", @"VipClose"];
    NSDictionary *snips = [obj objectForKey:@"snippets"];
    if (snips && ![snips isKindOfClass:[NSDictionary class]]) return NO;
    if ([snips count] > 80) return NO;
    for (id name in snips) {
        if (![name isKindOfClass:[NSString class]] ||
            [nativeOnly containsObject:name] ||
            ![ant_script_snippet_names() containsObject:name] ||
            !ant_script_code_ok([snips objectForKey:name]))
            return NO;
    }
    NSDictionary *defs = [obj objectForKey:@"defaults"];
    if (defs && ![defs isKindOfClass:[NSDictionary class]]) return NO;
    if ([defs count] > 160) return NO;
    for (id itemId in defs) {
        id per = [defs objectForKey:itemId];
        if (![itemId isKindOfClass:[NSString class]] ||
            !ant_script_item_allowed(itemId) ||
            ![per isKindOfClass:[NSDictionary class]] ||
            [per count] > 32 || !ant_script_value_ok(per, 0))
            return NO;
        // Script khong duoc bat KC NV29 / roll NV41 thay nguoi dung.
        if ([per objectForKey:@"gain_use_diamond"] ||
            [per objectForKey:@"insect_roll_budget"] ||
            [per objectForKey:@"run_mode"] ||
            [per objectForKey:@"lua_ui_enabled"])
            return NO;
    }
    NSDictionary *tasks = [obj objectForKey:@"tasks"];
    if (schema == 1 && tasks) return NO;
    if (tasks && ![tasks isKindOfClass:[NSDictionary class]]) return NO;
    if ([tasks count] > 160) return NO;
    for (id itemId in tasks) {
        id task = [tasks objectForKey:itemId];
        if (![itemId isKindOfClass:[NSString class]] ||
            !ant_script_item_allowed(itemId) ||
            ![task isKindOfClass:[NSDictionary class]])
            return NO;
        int deadline = [[task objectForKey:@"deadlineSec"] intValue];
        if (deadline && (deadline < 30 || deadline > 600)) return NO;
        id params = [task objectForKey:@"params"];
        if (params && (![params isKindOfClass:[NSDictionary class]] ||
                       [params count] > 32 ||
                       !ant_script_value_ok(params, 0)))
            return NO;
        for (id pk in params) {
            if ([pk isEqualToString:@"gain_use_diamond"] ||
                [pk isEqualToString:@"insect_roll_budget"] ||
                [pk isEqualToString:@"run_mode"] ||
                [pk isEqualToString:@"lua_ui_enabled"])
                return NO;
            id spec = [params objectForKey:pk];
            if (![spec isKindOfClass:[NSDictionary class]]) return NO;
            NSString *type = [spec objectForKey:@"type"] ?: @"text";
            if (![type isEqualToString:@"text"] &&
                ![type isEqualToString:@"bool"] &&
                ![type isEqualToString:@"int"])
                return NO;
        }
        int budget = 400;
        if (!ant_script_steps_ok([task objectForKey:@"steps"], itemId,
                                 0, &budget))
            return NO;
    }
    if (versionOut) *versionOut = version;
    if (snipsOut) *snipsOut = snips ?: @{};
    if (defaultsOut) *defaultsOut = defs ?: @{};
    if (tasksOut) *tasksOut = tasks ?: @{};
    if (schemaOut) *schemaOut = schema;
    return YES;
}
static BOOL ant_script_load_data(NSData *data) {
    int version = 0, schema = 0;
    NSDictionary *snips = nil, *defs = nil, *tasks = nil;
    if (!ant_script_validate(data, &version, &snips, &defs, &tasks,
                             &schema))
        return NO;
    g_scriptVersion = version;
    g_scriptSchema = schema;
    g_scriptSnippets = snips;
    g_scriptDefaults = defs;
    g_scriptTasks = tasks;
    return YES;
}
static int ant_script_file_version(NSString *name) {
    NSData *d = [NSData dataWithContentsOfFile:ant_script_path(name)];
    if (!d) return 0;
    int v = 0;
    return ant_script_validate(d, &v, nil, nil, nil, nil) ? v : -1;
}
static int ant_script_bad_version(void) {
    return [[NSString stringWithContentsOfFile:
        ant_script_path(@"script_bad.txt")
        encoding:NSUTF8StringEncoding error:nil] intValue];
}
static int ant_script_canary_running_version(void) {
    return [[NSString stringWithContentsOfFile:
        ant_script_path(@"script_canary_running.txt")
        encoding:NSUTF8StringEncoding error:nil] intValue];
}
static int ant_script_canary_ok_version(void) {
    return [[NSString stringWithContentsOfFile:
        ant_script_path(@"script_canary_ok.txt")
        encoding:NSUTF8StringEncoding error:nil] intValue];
}
// Canary fail (danger/KC giam/vi pham TX o luot dau ban tai ve):
// danh dau ban loi, quay ban truoc (hoac ban nhung), dung luot.
static void ant_script_mark_bad(int version, const char *why) {
    if (version <= 0) return;
    [[NSString stringWithFormat:@"%d", version]
        writeToFile:ant_script_path(@"script_bad.txt") atomically:YES
           encoding:NSUTF8StringEncoding error:nil];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *active = ant_script_path(@"script_active.json");
    NSString *prev = ant_script_path(@"script_prev.json");
    [fm removeItemAtPath:ant_script_path(@"script_pending.json")
                   error:nil];
    if (ant_script_file_version(@"script_active.json") == version) {
        [fm removeItemAtPath:active error:nil];
        [fm moveItemAtPath:prev toPath:active error:nil];
        NSData *prevData = [NSData dataWithContentsOfFile:active];
        if (!prevData || !ant_script_load_data(prevData)) {
            g_scriptVersion = 0; g_scriptSchema = 0;
            g_scriptSnippets = nil; g_scriptDefaults = nil;
            g_scriptTasks = nil;
        }
    }
    ant_log_line("[SCRIPT] canary FAIL v%d (%s): danh dau ban loi, "
                 "quay script v%d", version, why, g_scriptVersion);
    snprintf(g_scriptStatus, sizeof(g_scriptStatus),
             "canary v%d loi, da quay v%d", version, g_scriptVersion);
}
// Nap ban active; pending chi kich hoat khi MOI HON ban active tren
// dia (khong ha cap ke ca khi g_scriptVersion chua nap), chua bi
// danh dau loi, o dau luot/mo panel, khong bao gio giua luot.
static void ant_script_load_active(void) {
    if (g_autoRunning && !g_prepRunning) return; // khong doi giua luot
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *active = ant_script_path(@"script_active.json");
    NSString *pending = ant_script_path(@"script_pending.json");
    NSString *prev = ant_script_path(@"script_prev.json");
    int badVersion = ant_script_bad_version();
    int activeVersion = ant_script_file_version(@"script_active.json");
    int runningVersion = ant_script_canary_running_version();
    if (runningVersion > 0 && runningVersion == activeVersion &&
        runningVersion != ant_script_canary_ok_version()) {
        // Marker only survives if the previous canary process died or
        // was killed before finishing: rollback that script version.
        [fm removeItemAtPath:
            ant_script_path(@"script_canary_running.txt") error:nil];
        ant_script_mark_bad(runningVersion,
                            "crash/dung giua luot canary");
        badVersion = ant_script_bad_version();
        activeVersion = ant_script_file_version(@"script_active.json");
    }
    NSData *pendData = [NSData dataWithContentsOfFile:pending];
    int pendVersion = 0;
    BOOL pendOk = pendData &&
        ant_script_validate(pendData, &pendVersion, nil, nil, nil, nil);
    if (pendData && (!pendOk || pendVersion <= activeVersion ||
                     pendVersion == badVersion)) {
        [fm removeItemAtPath:pending error:nil];
        ant_log_line("[SCRIPT] bo pending v%d (active v%d, bad v%d, "
                     "hop le=%d): khong ha cap",
                     pendVersion, activeVersion, badVersion, pendOk);
    } else if (pendOk) {
        [fm removeItemAtPath:prev error:nil];
        if (activeVersion > 0)
            [fm moveItemAtPath:active toPath:prev error:nil];
        [fm moveItemAtPath:pending toPath:active error:nil];
        ant_log_line("[SCRIPT] kich hoat script v%d tu luot nay "
                     "(canary luot dau)", pendVersion);
    }
    NSData *data = [NSData dataWithContentsOfFile:active];
    if (!data) { // chua co ban tai ve: ban nhung v0, khong task script
        if (g_scriptVersion != 0) {
            g_scriptVersion = 0; g_scriptSchema = 0;
            g_scriptSnippets = nil; g_scriptDefaults = nil;
            g_scriptTasks = nil;
        }
        return;
    }
    if (ant_script_load_data(data)) return;
    int badV = [[[NSJSONSerialization JSONObjectWithData:data options:0
        error:nil] objectForKey:@"version"] intValue];
    if (badV > 0) ant_script_mark_bad(badV, "nap loi");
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
// manual=YES khi bam nut). Chi GET file tinh + khoa log trong manifest
// ky; khong gui token/thong so acc. Khong ha cap pending/active.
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
            // Khoa log rieng iOS chi den tu manifest da xac thuc chu ky.
            ant_log_key_store([m objectForKey:@"logKeyId"],
                              [m objectForKey:@"logIngestKey"],
                              [m objectForKey:@"logIngestUrl"]);
            int known = g_scriptVersion;
            int activeV = ant_script_file_version(@"script_active.json");
            int pendV = ant_script_file_version(@"script_pending.json");
            if (activeV > known) known = activeV;
            if (pendV > known) known = pendV;
            if (![[m objectForKey:@"kind"] isEqual:@"ios-script"] ||
                version <= 0 ||
                ![bundle hasPrefix:@"ios-script-"] ||
                [bundle rangeOfString:@"/"].location != NSNotFound) {
                status = @"manifest khong dung dinh dang";
            } else if (version == ant_script_bad_version()) {
                status = [NSString stringWithFormat:
                    @"v%d da danh dau loi (canary), bo qua", version];
            } else if (version <= known) {
                status = [NSString stringWithFormat:
                    @"da moi nhat (v%d)", known];
            } else {
                NSData *data = ant_script_fetch(
                    [kScriptBaseURL stringByAppendingString:bundle],
                    2 * 1024 * 1024);
                int bv = 0;
                if (!data ||
                    ![ant_sha256_hex(data) isEqualToString:sha] ||
                    !ant_script_validate(data, &bv, nil, nil, nil, nil) ||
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
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"AntScriptChecked" object:nil];
        });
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
    if (dir[0] == 'R' && p->payload_len > 0 && p->payload_len < 512 * 1024 &&
        (p->dest == 3 || contains_ci((const char *)p->payload, p->payload_len,
                                     "valueResultSet") ||
         contains_ci((const char *)p->payload, p->payload_len, "\"crystal\""))) {
        id parsed = ant_json_parse((const char *)p->payload, p->payload_len);
        if (parsed) ant_capture_walk(parsed);
    }
    if (!g_logPath[0]) return;
    FILE *f = fopen(g_logPath, "a+");
    if (!f) return;
    fseek(f, 0, 2); // SEEK_END
    if (ftell(f) > 5 * 1024 * 1024) { fclose(f); f = fopen(g_logPath, "w"); if (!f) return; }
    long now = time(0);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&now));
    (void)contains_ci;
    fprintf(f, "%s %s dest=%d cmd=%d len=%d\n", ts, dir, p->dest,
            p->cmd, p->payload_len);
    // Quan sat TX: lenh KC bi chan trong cua so Lua. Neu goi nam tron
    // trong 1 buffer send tai ranh gioi goi thi cong TX da nuot truoc
    // khi toi day; thay o day nghia la goi bi phan manh/da gui mot
    // phan -> CHI phat hien + dung luot, khong tuyen bo da chan.
    BOOL nv29 = (p->dest == 1006 && p->cmd == 4);
    if (dir[0] == 'T' && (ant_blocked_send(p->dest, p->cmd) ||
        (nv29 && g_guardWindow && g_guardKcAllowance <= 0))) {
        fprintf(f, "%s CANH BAO TX lenh kim cuong bi chan (%d,%d) sn=%u\n",
                ts, p->dest, p->cmd, p->sn);
        if (g_guardWindow) {
            g_guardViolation = YES;
            g_luaDangerAbort = YES;
            g_trueDangerAbort = YES;
            g_autoStop = YES;
            ant_canary_fail("kim cuong giam/vi pham TX o luot dau");
            snprintf(g_guardStatus, sizeof(g_guardStatus),
                     "VI PHAM TX (%d,%d) trong cua so Lua: phat hien + "
                     "dung luot (goi phan manh, khong nuot duoc)",
                     p->dest, p->cmd);
        }
    }
    if (dir[0] == 'T' && nv29 && g_guardWindow &&
        g_guardKcAllowance > 0)
        g_guardKcAllowance = 0; // mot lan NV29 da verify gia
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
    os_unfair_lock_lock(&g_lock);
    LogCtx ctx = {"RX"};
    ant_stream_feed(&g_rxStreams[slot], buf, n, ant_on_packet, &ctx);
    os_unfair_lock_unlock(&g_lock);
    return 1;
}


// Cong TX trong cua so Lua: chi nuot goi bi chan khi buffer send bat
// dau dung ranh gioi goi (stream rong) VA chua tron cac goi (phan duoi
// cung tron). Phan manh/da gui mot phan -> tra NULL (gui nguyen),
// ant_on_packet phat hien + dung luot. Tra buffer malloc da loc hoac
// NULL; *outN = so byte thuc gui, caller bao game da gui du n byte.
static uint8_t *ant_tx_gate_filter(int fd, const void *buf, size_t n,
                                   size_t *outN) {
    *outN = n;
    if (!g_guardWindow || !buf || n < 29 || peer_port(fd) != 8085)
        return NULL;
    int slot = fd & (MAX_FD - 1);
    if (g_txStreams[slot].len != 0) return NULL; // giua goi: khong nuot
    const uint8_t *b = (const uint8_t *)buf;
    size_t off = 0;
    BOOL dropAny = NO;
    while (off + 29 <= n) {
        if (!ant_is_magic(b + off)) return NULL;
        uint32_t total = ant_be32(b + off + 4) + 8;
        if (total < 29 || off + total > n) return NULL; // chua tron
        int dest = (int32_t)ant_be32(b + off + 16);
        int cmd = (int32_t)ant_be32(b + off + 20);
        BOOL blocked = ant_blocked_send(dest, cmd) ||
            (dest == 1006 && cmd == 4 && g_guardKcAllowance <= 0);
        if (blocked) dropAny = YES;
        off += total;
    }
    if (off != n || !dropAny) return NULL;
    uint8_t *out = (uint8_t *)malloc(n);
    if (!out) return NULL;
    size_t w = 0;
    off = 0;
    while (off + 29 <= n) {
        uint32_t total = ant_be32(b + off + 4) + 8;
        int dest = (int32_t)ant_be32(b + off + 16);
        int cmd = (int32_t)ant_be32(b + off + 20);
        BOOL blocked = ant_blocked_send(dest, cmd) ||
            (dest == 1006 && cmd == 4 && g_guardKcAllowance <= 0);
        if (blocked) {
            g_guardViolation = YES;
            g_luaDangerAbort = YES;
            g_trueDangerAbort = YES;
            g_autoStop = YES;
            ant_canary_fail("kim cuong giam/vi pham TX o luot dau");
            snprintf(g_guardStatus, sizeof(g_guardStatus),
                     "da NUOT goi KC bi chan (%d,%d) tai cong TX, "
                     "dung luot", dest, cmd);
            ant_log_line("[GUARD] nuot goi kim cuong bi chan (%d,%d) "
                         "trong cua so Lua, dung luot", dest, cmd);
        } else {
            memcpy(out + w, b + off, total);
            w += total;
            if (dest == 1006 && cmd == 4) g_guardKcAllowance = 0;
        }
        off += total;
    }
    *outN = w;
    return out;
}

static long hook_send(int fd, const void *buf, size_t n, int flags) {
    int isGame = (peer_port(fd) == 8085);
    size_t outN = n;
    uint8_t *filtered = isGame ? ant_tx_gate_filter(fd, buf, n, &outN)
                               : NULL;
    if (isGame) { g_gameFd = fd; os_unfair_lock_lock(&g_sendLock); }
    long r = orig_send(fd, filtered ?: buf, filtered ? outN : n, flags);
    if (isGame) os_unfair_lock_unlock(&g_sendLock);
    if (filtered) {
        if (r > 0) ant_feed_tx(fd, filtered, (size_t)r, 1);
        free(filtered);
        return r < 0 ? r : (long)n; // game thay da gui du
    }
    if (r > 0) ant_feed_tx(fd, buf, (size_t)r, 1);
    return r;
}
static long hook_sendto(int fd, const void *buf, size_t n, int flags,
                        const struct sockaddr *addr, socklen_t len) {
    size_t outN = n;
    uint8_t *filtered = ant_tx_gate_filter(fd, buf, n, &outN);
    long r = orig_sendto(fd, filtered ?: buf, filtered ? outN : n,
                         flags, addr, len);
    if (filtered) {
        if (r > 0) ant_feed_tx(fd, filtered, (size_t)r, 2);
        free(filtered);
        return r < 0 ? r : (long)n;
    }
    if (r > 0) ant_feed_tx(fd, buf, (size_t)r, 2);
    return r;
}
static long hook_write(int fd, const void *buf, size_t n) {
    size_t outN = n;
    uint8_t *filtered = ant_tx_gate_filter(fd, buf, n, &outN);
    long r = orig_write(fd, filtered ?: buf, filtered ? outN : n);
    if (filtered) {
        if (r > 0) ant_feed_tx(fd, filtered, (size_t)r, 3);
        free(filtered);
        return r < 0 ? r : (long)n;
    }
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
typedef void (*AntLuaHookFn)(void *L, void *ar);
typedef int (*AntLuaSetHook)(void *L, AntLuaHookFn fn, int mask, int count);
typedef int (*AntLuaLError)(void *L, const char *fmt, ...);
static AntLuaPcall fn_lua_pcall = NULL;
static AntLuaLoadString fn_luaL_loadstring = NULL;
static AntLuaGetTop fn_lua_gettop = NULL;
static AntLuaSetTop fn_lua_settop = NULL;
static AntLuaToLString fn_lua_tolstring = NULL;
static AntLuaType fn_lua_type = NULL;
static AntLuaPushCFunction fn_lua_pushcfunction = NULL;
static AntLuaSetHook fn_lua_sethook = NULL;
static AntLuaLError fn_luaL_error = NULL;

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
    if (!fn_lua_sethook)
        fn_lua_sethook = (AntLuaSetHook)dlsym(RTLD_DEFAULT, "lua_sethook");
    if (!fn_luaL_error)
        fn_luaL_error = (AntLuaLError)dlsym(RTLD_DEFAULT, "luaL_error");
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
@property BOOL scriptCode;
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

// Instruction budget per snippet (main thread only). lua_sethook
// count hook; exceeding raises via luaL_error into the pcall handler.
// Script-bundle code fails closed when sethook/error cannot resolve.
static long long g_luaBudgetLeft = 0;
static void ant_lua_budget_hook(void *L, void *ar) {
    (void)ar;
    g_luaBudgetLeft -= 100000;
    if (g_luaBudgetLeft <= 0 && fn_luaL_error)
        fn_luaL_error(L, "ant: snippet vuot ngan sach lenh");
}
static BOOL ant_snippet_is_script(NSString *snippet) {
    if (!snippet || !g_scriptSnippets) return NO;
    for (id v in [g_scriptSnippets allValues])
        if ([v isEqualToString:snippet]) return YES;
    return NO;
}
static int ant_lua_err_handler(void *L) {
    // Keep the error object as-is (usually a string); no logging or
    // allocation here, this runs inside lua_pcall error unwinding.
    (void)L;
    return 1;
}

// Main thread only: noi duy nhat cham Lua (pump + probe dung chung).
static void ant_lua_exec_here_ex(const char *tag, NSString *snippet,
                                 AntLuaResult *out, BOOL scriptCode) {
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
    NSUInteger snippetCap = (scriptCode ||
                             ant_snippet_is_script(snippet))
        ? 8192 : 16384; // snippet native registry (Abyss) dai hon script
    if (!snippet || [snippet length] == 0 ||
        [snippet lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >
            snippetCap) {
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
    if ((scriptCode || ant_snippet_is_script(snippet)) &&
        (!fn_lua_sethook || !fn_luaL_error)) {
        ant_lua_step_write(tag, "done", "rc=load no-sethook script");
        out->rc = ANT_LUA_ERR_LOAD;
        snprintf(out->result, sizeof(out->result),
                 "<no-lua_sethook: buoc script dong kin>");
        ant_log_line("[LUA-UI] %s: khong resolve duoc lua_sethook/"
                     "luaL_error, buoc script khong chay", tag);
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
        if (fn_lua_sethook && fn_luaL_error) {
            g_luaBudgetLeft = 5000000;
            fn_lua_sethook(L, ant_lua_budget_hook, 8 /*MASKCOUNT*/,
                           100000);
        }
        rc = fn_lua_pcall(L, 0, 1, errFunc);
        if (fn_lua_sethook) fn_lua_sethook(L, NULL, 0, 0);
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
    if ((scriptCode || ant_snippet_is_script(snippet)) &&
        (out->rc == ANT_LUA_ERR_LOAD ||
         out->rc == ANT_LUA_ERR_RUNTIME))
        ant_canary_fail("script loi load/runtime o luot dau");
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

static void ant_lua_exec_here(const char *tag, NSString *snippet,
                              AntLuaResult *out) {
    ant_lua_exec_here_ex(tag, snippet, out, NO);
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
    ant_lua_exec_here_ex([job.tag UTF8String], job.snippet, &r,
                         job.scriptCode);
    r.queueMs = (int)((g_luaLastStart - queuedAt) * 1000);
    job.result = r;
    job.state = 2;
    dispatch_semaphore_signal(job.done);
}

// Worker thread: gui snippet, cho ket qua cat lat kiem Dung + deadline muc.
// CAM goi tu main thread (deadlock tu cho chinh minh).
static BOOL ant_lua_exec_ex(const char *tag, NSString *snippet,
                            int queueTimeoutMs, AntLuaResult *out,
                            BOOL scriptCode) {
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
    job.scriptCode = scriptCode;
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

static BOOL ant_lua_exec(const char *tag, NSString *snippet,
                         int queueTimeoutMs, AntLuaResult *out) {
    return ant_lua_exec_ex(tag, snippet, queueTimeoutMs, out, NO);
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
                     "khong cho Bat dau (Lua-only, khong socket)", r.rc, r.luaRc,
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

// ---- live state doc bang Lua (model game), khong gui goi nao ----

static id ant_json_parse(const char *bytes, int len) {
    if (!bytes || len <= 0) return nil;
    id data = [NSData dataWithBytes:bytes length:(NSUInteger)len];
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}
// (ant_inject/ant_query socket da go: Lua-only, hook chi quan sat)

// Doc live bang Lua: require daily_query qua duong game
// (ActiverewardSend.RequireQuery, nhu PC read_daily_state) roi poll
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
        ant_log_line("[AUTO] doc live Lua require daily_query: %s",
                     r.result);
    else
        ant_log_line("[AUTO] doc live Lua require daily_query loi: %s",
                     r.result);
    // Poll model toi 5s: response (102,1) ve bat dong bo qua game.
    for (int poll = 0; poll < 12; poll++) {
        usleep(400000);
        AntLuaResult pr;
        static NSString *const kPoll =
            @"local d=ActiveRewardData and "
            @"ActiveRewardData.ActiveRewardDto "
            @"return 'POLL castle='..tostring(d and d.castleLevel or -1)"
            @"..' score='..tostring(d and d.score or -1)";
        if (ant_lua_exec("live-poll", kPoll, 0, &pr) &&
            strstr(pr.result, "castle=") &&
            atoi(strstr(pr.result, "castle=") + 7) >= 0 &&
            strstr(pr.result, "score=") &&
            atoi(strstr(pr.result, "score=") + 6) >= 0)
            break;
    }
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

// Live chi doc bang Lua: require daily_query roi poll model.
// Khong socket, khong fallback.
static BOOL ant_daily_state(int *score, int *castle, int status[64],
                            int progress[64]) {
    if (ant_lua_daily_state(score, castle, status, progress))
        return YES;
    snprintf(g_liveError, sizeof(g_liveError),
             "Lua khong doc duoc acc/thanh/diem (TX=%ld RX=%ld)",
             g_txCount, g_rxCount);
    return NO;
}


// ---- helpers, params, catalogs (VMOS panel parity) ----
// Lua-only: moi muc an UI game qua snippet runner / interpreter.

static NSMutableArray *g_uiLogLines = nil;   // last log lines for panel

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
    // Script defaults (schema2 tasks.params.default + defaults[item])
    // chi la mac dinh: thong so nguoi dung luu theo acc thang.
    // gain_use_diamond/insect_roll_budget script khong dat duoc
    // (validator chan), nen khong doc tu script o day.
    if (![key isEqualToString:@"gain_use_diamond"] &&
        ![key isEqualToString:@"insect_roll_budget"]) {
        id task = [g_scriptTasks objectForKey:itemId];
        id spec = [[task objectForKey:@"params"] objectForKey:key];
        id dv = [spec objectForKey:@"default"];
        if ([dv isKindOfClass:[NSString class]] && [dv length]) return dv;
        if ([dv isKindOfClass:[NSNumber class]]) return [dv stringValue];
        id per = [g_scriptDefaults objectForKey:itemId];
        dv = [per objectForKey:key];
        if ([dv isKindOfClass:[NSString class]] && [dv length]) return dv;
        if ([dv isKindOfClass:[NSNumber class]]) return [dv stringValue];
    }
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

// Feature gate: khong con QUERY_OPENS socket. Trang thai mo/dong
// chua xac dinh (-1); luong Lua tu verify panel/man hinh truoc khi an,
// NV ngay dung status tu model (102,1) doc bang Lua.
static int ant_feature_gate(int dest) { (void)dest; return -1; }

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

// Nhan khoa/mot phan su kien theo fragments/events.json (nguon su
// that cho locked/partial, khong theo group catalog cu).
typedef struct { const char *act; const char *reason; } AntEventNote;
static const AntEventNote kEventLocked[] = {
    {"WeekLoopKillings", "PC/VMOS nhan moc bang socket (87,4) sau khi doc ActivityData:GetWeekLoopKillingsStepList; chua co ten ham Lua nhan thuong xac minh (khong suy ten tu commands_catalog). Nhiem vu ngay dung ..."},
    {"CrossWeekLoopKillings", "Nhu WeekLoopKillings: nhan moc socket (87,4), chua co ham Lua xac minh."},
    {"BarbarianInvade", "PC chi doc BarbarianInvadeData.playerScore/unionScore, thuong phat qua thu; khong co ham nhan. Thu thanh lien minh can doi hinh/UI."},
    {"DragonBossAct", "PC chi danh Boss Pizza bang socket (101,4) voi doi hinh tu chon; khong co ham nhan thuong Lua. Khong danh mac dinh."},
    {"FlashbaractAct", "Chi co quay mien phi/ve (FlashbaractSend.RequireDraw isFree); khong co moc nhan rieng. Khong quay mac dinh."},
    {"SeasonPub", "Chi co chieu mo mien phi (PubTempleSend.RequireDraw way=1 khi SeasonPubData:CheckHasFreeDraw); khong quay mac dinh."},
    {"EightDayAct", "PC handler chi query EightdaysactSend/EightDaysNewlyActSend.RequireGetPlayerEightDaysActInfo, khong co ham nhan xac minh (ke hoach socket cu suy tu ten lenh, khong dung)."},
    {"OpenServerAct", "PC handler chi query OpenserveractSend.RequireGetPlayerOpenServerActInfo, khong co ham nhan xac minh."},
    {"HeroContract", "PC handler chi query HerocontractSend.RequireGetPlayerActInfo, khong co ham nhan xac minh."},
    {"UnionMobilization", "Tong Dong Vien xu ly o tab Runtime (xem/xoa mien phi), khong nhan o tab Su kien. Khong (1029,25)/(1029,6)."},
    {"AllianceFlagCapture_1", "query_status PC: chi UnionflagwarSend.RequireQueryAct + doc claimable; doat co can thi dau/doi hinh trong game, khong ham nhan an toan."},
    {"DragonLslandBattleAct", "query_status PC: chi RongWarActivitySend.RequireQuery; tranh doat can thi dau trong game."},
    {"FestivalEvents", "query_status PC: chi FestivalActSend.RequireGetPlayerFestivalInfo; khong ham nhan an toan xac minh."},
    {"ResidentEvilShop", "Shop tieu diem: PC chi RequireGetShopList lam moi, tuyet doi khong tu tieu diem/mua."},
    {"ExchangeShopBase", "Shop doi diem: PC chi ExchangeshopSend.RequireShowInfo, khong tu tieu diem."},
    {"UnionScuffleAct", "PC chi WildwaractivitySend.RequireQuery; dai chien can thi dau/doi hinh."},
    {"BurialGroundsAct", "PC chi BonewarSend.RequireQuery + RequirePlayerRewardInfo (doc thong tin, khong phai nhan); khong ham nhan xac minh."},
    {"DragonIslandLeagueAct", "PC chi RongLeagueActivitySend.RequireQuery + RequireGetTaskInfo; lien dau can thi dau trong game."},
    {"EmptyActivity", "Su kien thong bao, khong thao tac tu dong."},
    {"BlockMaster", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query BlockmasterSend.RequireQuery cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port rieng co live ..."},
    {"EliminateMasterAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query EliminatemasterSend.RequireEliminateMasterInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can p..."},
    {"MiniEliminatemasterAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query MinieliminatemasterSend.RequireMiniEliminateMasterInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an..."},
    {"MiniCardMasterAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query CardmasterSend.RequireCardMasterInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port rieng ..."},
    {"MiniGemMasterAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query GemmasterSend.RequireGemMasterInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port rieng co..."},
    {"SolitaireMasterAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query SolitaireMasterSend.RequireActInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port rieng co..."},
    {"WaterSortAct", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query WatersortactivitySend.RequireWaterSortInfo cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port ..."},
    {"CellCollect", "Mini-game giai do choi tren man game; PC puzzle_query_only chi query CellcollectSend.RequireQuery cap nhat trang thai, khong tu nhan/choi duoc an toan. Solver+an o can port rieng co live ..."},
    {"EliminateBattle", "Ai dau ghep 3: PC chi MiniGameSend.RequireGetLevelInfo; choi can doc ban + solver + an o, chua port."},
    {"TrumpOutland", "Lat o: PC dung solver doc ban (lua_send trump_outland) + danh ai; khong choi mac dinh, can port rieng co live verify."},
    {"KingWarKingDom", "PC chi KingwarSend.RequireGetKingWarInfo + RequireGetPlayerIntegral cap nhat diem; vuong chien can thi dau/doi hinh, khong ham nhan."},
    {"KingWarPersonal", "PC chi KingwarSend.RequireGetKingWarInfo + RequireGetPlayerIntegral cap nhat diem; vuong chien can thi dau/doi hinh, khong ham nhan."},
    {"KingWarUnion", "PC chi KingwarSend.RequireGetKingWarInfo + RequireGetPlayerIntegral cap nhat diem; vuong chien can thi dau/doi hinh, khong ham nhan."},
    {"GodWar", "PC chi query WonderactSend (RequireGetActInfo/Kill/Dead/OccupyIntegralInfo) kiem tra moc diem; khong co ham nhan Lua xac minh (ke hoach socket cu suy tu ten lenh). Thi dau/doi hinh trong ..."},
    {"CrossGodWar", "PC chi query WonderactSend (RequireGetActInfo/Kill/Dead/OccupyIntegralInfo) kiem tra moc diem; khong co ham nhan Lua xac minh (ke hoach socket cu suy tu ten lenh). Thi dau/doi hinh trong ..."},
    {"WarMaster", "PC chi query WonderactSend (RequireGetActInfo/Kill/Dead/OccupyIntegralInfo) kiem tra moc diem; khong co ham nhan Lua xac minh (ke hoach socket cu suy tu ten lenh). Thi dau/doi hinh trong ..."},
};
static const AntEventNote kEventPartial[] = {
    {"CarnivalDraw", "bo ghe tham Cu Meo (quet ban do/RequireVisit)"},
    {"BossChallenge", "chi nhan moc sat thuong; khong khiêu chien (RequireAttack)"},
    {"FestivalChallengeAct", "khong dung ve/dao cu tang cap (RequireUseItem, (1032,3) KC bi chan cung)"},
    {"ChallengeRoadAct", "khong mo ruong bang chia"},
    {"AllianceActiveAct", "chi nhan moc lien server (Cross) bang Lua; moc ca nhan/lien minh PC/VMOS nhan bang socket (96,4)/(96,6), chua co ten ham Lua xac minh nen khong gui; khong boost nang cap (totem/gen/equip/hero/cell/tang toc)"},
    {"PeakCompetition", "chi nhan thuong; khong dang ky thi dau (RequirePlayerApply/armyMap)"},
    {"PeakCompetition1", "chi nhan thuong; khong dang ky thi dau (RequirePlayerApply/armyMap)"},
    {"IceWar", "chi nhan moc diem; khong bam San sang chien tranh"},
    {"ShakeGame", "khong lac bang ve/luot (RequireShake)"},
    {"FestivalDecorate", "khong dung vat pham trang tri"},
    {"TurnTable", "khong quay (RequireLottery)"},
    {"PointerDial", "khong quay (RequireDraw)"},
    {"LuckydrawAct1", "chi nhan xu mien phi; khong rut thuong"},
    {"LuckydrawAct2", "chi nhan xu mien phi; khong rut thuong"},
    {"NewLuckydrawAct1", "chi nhan xu mien phi; khong rut thuong"},
    {"NewLuckydrawAct2", "chi nhan xu mien phi; khong rut thuong"},
    {"NewLuckydrawAct4", "chi nhan xu mien phi; khong rut thuong"},
    {"LuckySeven1", "khong quay"},
    {"LuckySeven2", "khong quay"},
    {"LuckyGoldenEgg", "khong dap trung (bua/ve)"},
    {"LuckySlot1", "chi qua mien phi; khong rut thuong"},
    {"LuckySlot2", "chi qua mien phi; khong rut thuong"},
    {"FrozenTreasureAct", "khong mo bang chia khoa/vo so"},
    {"SecretTreasure", "chi ban do mien phi + moc tien do; khong tam bao"},
    {"UnderGroundTreasuryAct", "khong dao bang cuoc"},
    {"CrystalTower", "chi nhan moc tang; khong quay mien phi/ve"},
    {"CustomizedGiftAct", "chi qua mien phi giftId=0; khong mua goi"},
    {"FlyChessAct", "khong tung xuc xac"},
    {"Monopoly", "khong tung xuc xac"},
    {"BingoFlipAct", "khong lat bai"},
    {"BingoPartyAct", "khong choi bingo"},
    {"PenaltyShootOut", "khong da luan luu"},
    {"FindTRex", "chi manh moi mien phi hang ngay; ten ham Requir* la nguyen van PC/game"},
    {"FunBallAct", "khong ban bong (ke ca luot mien phi)"},
    {"WorldCupAct", "khong du doan/dat cuoc"},
    {"CrystalRiddle", "khong tra loi cau do"},
    {"QNAActivity", "khong tra loi cau hoi"},
    {"UnlimitedPlayAct", "chi qua mien phi giftId=0"},
    {"PotionSortAct", "khong choi phan loai binh"},
    {"VIPGift", "chi qua VIP mien phi giftId=0; khong mua"},
    {"ChargeActPersonal", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"ChargeActServer", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"DailyChargeFiveAct", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"DailyChargeFiveActNew", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"DailyChargeSevenAct", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"FixedRechargeAct", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"NewChargeAct", "chi nhan moc nap da dat; tuyet doi khong nap tien"},
    {"MutualPresent", "chi nhan moc nang dong/diem mien phi; khong tieu diem shop/doi qua"},
    {"SelfActPointExchange_Server", "chi nhan moc nang dong/diem mien phi; khong tieu diem shop/doi qua"},
    {"XiaoQiGuangAct1", "chi nhan ruong moc; khong mua"},
    {"XiaoQiGuangAct2", "chi nhan ruong moc; khong mua"},
    {"ArenaActivity", "chi nhan thuong xep hang ngay; khong danh"},
    {"ArenaActivity2", "chi nhan thuong xep hang ngay; khong danh"},
    {"DragonInvadeAct", "chi nhan ruong; khong danh"},
    {"GeneralTrialAct", "chi nhan thuong; khong chon do kho/khiêu chien/tap ket danh"},
    {"ResidentEvilAct", "chi nhan thuong cuoi; khong danh"},
    {"ConquerWarAct", "chi nhan thuong xep hang server; khong chien tranh"},
    {"OverlordWar", "chi Quy Le BXH mien phi type=1 nhu PC; khong chien tranh"},
    {"OverlordWarTemp", "chi Quy Le BXH mien phi type=1 nhu PC; khong chien tranh"},
    {"SeasonWarAct", "chi nhan tai nguyen mua giai; khong chien tranh"},
    {"SeasonWarPreAct", "chi nhan tai nguyen mua giai; khong chien tranh"},
    {"TrainAct", "chi nhan thuong chuyen da ve dich; khong xuat phat/cuop/ke chuyen/lam moi bang ve"},
    {"ArenaActivityShop", "chi nhan moc tien do shop; tuyet doi khong mua/tieu diem"},
};
static const char *ant_event_note(const AntEventNote *tbl, unsigned n,
                                  const char *act) {
    for (unsigned i = 0; i < n; i++)
        if (strcmp(tbl[i].act, act) == 0) return tbl[i].reason;
    return NULL;
}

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
    {30,"Mua vật phẩm Shop Tối 1 lần",1,8,89,1,"Chưa chọn món ở ⚙ thì không mua; panel shop kỳ vọng (native v3)"},
    {31,"Mua vật phẩm Shop Bộ Ngựa 1 lần",1,16,1008,1,"Chưa chọn món ở ⚙ thì không mua; panel shop kỳ vọng (native v3)"},
    {32,"Kiến Đặc Chủng Quyết Đấu 3 lần",3,7,1009,1,"Chỉ lượt miễn phí"},
    {33,"Cường hóa Tế Bào/Đá Long Hồn 1 lần",1,16,1014,1,""},
    {34,"Mua vật phẩm Shop Liên Minh 1 lần",1,3,100,1,"Đúng 1 món; panel shop kỳ vọng (native v3)"},
    {35,"Đáp đúng đề Bảng Tin 1 lần",1,6,1028,1,"Câu lạ thì bỏ qua, không đoán"},
    {36,"Tốn 30 điểm sức bền (Săn Kẻ Săn Mồi)",30,3,55,0,"TODO_LOCKED: săn thú dữ PC gửi lệnh trực tiếp, không nút UI/endpoint săn an toàn"},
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

// ---- Lua UI snippets: verbatim from PC top-level lua_send.py /
// daily_tasks.py builders (result-string contracts unchanged).
// Only parameter interpolation differs (NSString format).

static NSString *const kSnipBack =
    @"WinsOpenManager.hasBackUIWinList = false; local _ok, _err = pcall(function() WinsOpenManager:BackUIWinList() end); return 'BACK ok=' .. tostring(_ok) .. ' handled=' .. "
    @"tostring(WinsOpenManager.hasBackUIWinList)";

// Pre-existing GiftWin only: exact close button (BtnClose/CloseBtn/
// btnClose/CloseButton/BtnX) inside GiftWin, or its closeHandler.
// Never a buy/price/gift button. Used only after Back fails.
static NSString *const kSnipGiftWinClose =
    @"local _closed={}; local function _find_close(_t) local _nm=tostring(_t.name); "
    @"if (_nm=='BtnClose' or _nm=='CloseBtn' or _nm=='btnClose' or _nm=='CloseButton' or _nm=='BtnX') "
    @"and _t.gameObject.activeInHierarchy==true then return _t.gameObject end; "
    @"for _j=0,_t.childCount-1 do local _f=_find_close(_t:GetChild(_j)); if _f~=nil then return _f end end; return nil end; "
    @"for _li,_lp in ipairs({'UI Root/Layer_TOP_UI','UI Root/Layer_TIPS','UI Root/Layer_EFFECT','UI Root/Layer_UI','UI Root/Layer_SCENE'}) do "
    @"local _lay=GameObject.Find(_lp); if _lay~=nil then for _i=_lay.transform.childCount-1,0,-1 do "
    @"local _c=_lay.transform:GetChild(_i); if _c~=nil and _c.gameObject.activeSelf and tostring(_c.name)=='GiftWin(Clone)' then "
    @"local _cb=_find_close(_c); if _cb~=nil then local _ok,_err=pcall(function() _cb:SendMessage('OnClick') end); "
    @"if _ok then _closed[#_closed+1]='GiftWin(Clone):x' end else local _comp=_c.gameObject:GetComponent(LuaWindows); "
    @"local _inst=_comp and _comp._luaInstance; if type(_inst)=='table' and type(_inst.closeHandler)=='function' then "
    @"local _ok,_err=pcall(function() _inst:closeHandler() end); if _ok then _closed[#_closed+1]='GiftWin(Clone):closeHandler' end end end end end end end; "
    @"if #_closed==0 then return 'GIFTWIN_CLOSE none' end; return 'GIFTWIN_CLOSE ok closed='..table.concat(_closed,',')";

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

// NAV_CLOSE_ALL_MAIN (PC lua_send.py): close UI/TOP_UI/SCENE windows
// and sweep SCENE/TOP/TIPS/EFFECT children via closeHandler/X. This
// is the only path that unsticks Layer_SCENE scene windows such as
// MineWarMapWin/CopyBattleMapWin, which Back cannot close. Native
// only: script cannot override it, and cleanup never runs it while a
// caused paid-shop danger is active (that path is Back/X exact only).
static NSString *const kSnipNavCloseAll =
    @"pcall(function() WinsManager.instance:CloseWinType(LayerManager.instance.UI, nil) end); "
    @"pcall(function() WinsManager.instance:CloseWinType(LayerManager.instance.TOP_UI, nil) end); "
    @"pcall(function() if LayerManager.instance.SCENE ~= nil then WinsManager.instance:CloseWinType(LayerManager.instance.SCENE, nil) end end); "
    @"local _closed={}; local function _close_layer_kids(path, skip_set) local g = GameObject.Find(path); if g == nil then return end; local tr = g.transform; "
    @"for i = tr.childCount - 1, 0, -1 do local c = tr:GetChild(i); if c ~= nil and c.gameObject.activeSelf and not (skip_set and skip_set[tostring(c.name)]) then "
    @"local comp = c.gameObject:GetComponent(LuaWindows); local inst = comp and comp._luaInstance; "
    @"if type(inst) == 'table' then if type(inst.closeHandler) == 'function' then pcall(function() inst:closeHandler() end) "
    @"elseif type(inst.closeHandlerFunc) == 'function' then pcall(function() inst:closeHandlerFunc() end) "
    @"elseif type(inst.OnCloseClick) == 'function' then pcall(function() inst:OnCloseClick() end) "
    @"elseif type(inst.OnBtnCloseClick) == 'function' then pcall(function() inst:OnBtnCloseClick() end) "
    @"elseif type(inst.Close) == 'function' then pcall(function() inst:Close() end) end end; "
    @"if c.gameObject.activeSelf then local function _find_close(t) local nm = tostring(t.name); "
    @"if (nm == 'BtnClose' or nm == 'CloseBtn' or nm == 'btnClose' or nm == 'CloseButton') and t.gameObject.activeInHierarchy then return t.gameObject end; "
    @"for j = 0, t.childCount - 1 do local f = _find_close(t:GetChild(j)); if f ~= nil then return f end end; return nil end; "
    @"local cb = _find_close(c); if cb ~= nil then pcall(function() cb:SendMessage('OnClick') end) end end; "
    @"_closed[#_closed+1]=tostring(c.name) end end end; "
    @"pcall(function() _close_layer_kids('UI Root/Layer_SCENE', nil) end); "
    @"pcall(function() _close_layer_kids('UI Root/Layer_UI', nil) end); "
    @"pcall(function() _close_layer_kids('UI Root/Layer_TOP_UI', nil) end); "
    @"pcall(function() _close_layer_kids('UI Root/Layer_TIPS', {['UIFlyWordPanel(Clone)']=true, ['ActStageTipsWin(Clone)']=true}) end); "
    @"pcall(function() _close_layer_kids('UI Root/Layer_EFFECT', {['FlyRewardWin(Clone)']=true, ['RollNoticePanel(Clone)']=true}) end); "
    @"return 'NAV_CLOSE_ALL_MAIN sent closed=' .. table.concat(_closed, ',')";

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
    @"local world=false; local maptype=-1; pcall(function() world=(MapData~=nil and MapData.IsSelfScene~=nil and MapData:IsSelfScene(true)==true) end); "
    @"pcall(function() maptype=tonumber(MapData:GetMapType()) or -1 end); "
    @"local ok,res=pcall(function() local mp=GameObject.Find('UI Root/Layer_MENU/MainPanel(Clone)'); local menu=(mp~=nil and mp.activeSelf==true); "
    @"local function kids(path) local g=GameObject.Find(path); if g==nil then return '' end; local tr=g.transform; local names={}; "
    @"for i=0,tr.childCount-1 do local c=tr:GetChild(i); if c~=nil and c.gameObject.activeSelf then names[#names+1]=tostring(c.name) end end; "
    @"return table.concat(names,',') end; return 'UI_SNAP city='..tostring(city)..' world='..tostring(world)..' maptype='..tostring(maptype)..' menu='..tostring(menu)..' ui='..kids('UI Root/Layer_UI')..' top='.."
    @"kids('UI Root/Layer_TOP_UI')..' scene='..kids('UI Root/Layer_SCENE')..' tips='..kids('UI Root/Layer_TIPS')..' effect='..kids('UI Root/Layer_EFFECT') end); "
    @"if ok and res then return res end; return 'UI_SNAP city='..tostring(city)..' world=false maptype=-1 menu=false ui=unknown top= scene= tips= effect='";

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
static BOOL ant_snapshot_danger(const char *snap, char *danger,
                                size_t dangerSize);
static BOOL ant_lua_snapshot(char *out, size_t outSize) {
    AntLuaResult r;
    if (out && outSize) out[0] = 0;
    if (!ant_lua_exec("ui-snapshot", kSnipUiSnapshot, 0, &r)) return NO;
    if (!ant_lua_result_is(&r, "UI_SNAP ")) return NO;
    if (strstr(r.result, "ui=unknown")) return NO;
    if (out && outSize) snprintf(out, outSize, "%s", r.result);
    // A clean snapshot breaks attribution: a shop appearing after this
    // point is pre-existing unless we press/require again first.
    if (!ant_snapshot_danger(r.result, NULL, 0))
        g_actionSinceCleanSnapshot = NO;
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
// Panel shop trong game (khong phai shop nap): chi mien danger khi
// muc dang chay khai bao dung panel nay trong flow cua no.
static BOOL ant_panel_is_expected_shop(const char *name) {
    static const char *shops[] = {
        "ActivityShopPoolWin", "ActivityShopPoolWin(Clone)",
        "UnionMallView", "UnionMallView(Clone)",
        "MallBuyWin", "MallBuyWin(Clone)",
        "ArenaExchangeShopPan", "ArenaExchangeShopPan(Clone)",
        "ArenaShopBuyView", "ArenaShopBuyView(Clone)",
        "AdventureShopWin", "AdventureShopWin(Clone)"};
    for (unsigned i = 0; i < sizeof(shops)/sizeof(shops[0]); i++)
        if (strcmp(name, shops[i]) == 0) return YES;
    return NO;
}
static BOOL ant_shop_declared(const char *name) {
    if (!g_declaredShopPanels) return NO;
    if ([g_declaredShopPanels containsObject:NSSTR(name)]) return YES;
    // ArenaExchangeShopPan la sub-panel trong ActivityShopPoolWin.
    if (strncmp(name, "ArenaExchangeShopPan", 20) == 0 &&
        [g_declaredShopPanels
            containsObject:@"ActivityShopPoolWin(Clone)"])
        return YES;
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
            if (ant_panel_name_dangerous(tok) &&
                !(ant_panel_is_expected_shop(tok) &&
                  ant_shop_declared(tok))) {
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
    // Popup chong hop le: buoc expect popup (xac nhan/mua/tang toc)
    // duoc phep co dung 1 panel nen khong nguy hiem o duoi (vd
    // ConfirmBox tren CampMainPanel, MallBuyWin tren
    // ActivityShopPoolWin). Panel nen thu hai/shop nap van chan.
    static const char *popups[] = {
        "ConfirmBoxPanel(Clone)", "ArenaConfirmBoxPanel(Clone)",
        "MallBuyWin(Clone)", "ArenaShopBuyView(Clone)",
        "CampSpeedUpItemWin(Clone)", "ItemUseWin(Clone)"};
    BOOL expectPopup = NO;
    if (expected)
        for (unsigned i = 0; i < sizeof(popups)/sizeof(popups[0]); i++)
            if (strcmp(expected, popups[i]) == 0) expectPopup = YES;
    BOOL found = NO;
    int underlying = 0;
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
            // Panel chong hop le da biet (scene o duoi, popup tren):
            // chi dung cap expected->extra nay, shop nap van chan o
            // ant_snapshot_danger truoc do.
            static const char *pairs[][2] = {
                {"MineWarMapExitRestWin(Clone)", "MineWarMapWin(Clone)"},
                {"MineWarMapExitRestWin(Clone)", "MineWarHoleFightWin(Clone)"},
                {"MineWarHoleFightWin(Clone)", "MineWarMapWin(Clone)"},
                {"MineWarHoleFightWin(Clone)", "MineWarMapExitRestWin(Clone)"},
                {"MineWarMapWin(Clone)", "MineWarHoleFightWin(Clone)"},
                {"MineWarOccupyWin(Clone)", "MineWarMapWin(Clone)"},
                {"SlgWarBasePanel(Clone)", "MineWarMapWin(Clone)"},
                {"SlgWarBasePanel(Clone)", "MineWarOccupyWin(Clone)"},
                {"CopyBattleDetailsWin(Clone)", "CopyBattleMapWin(Clone)"},
                {"CopyBattleSelectHeroWin(Clone)", "CopyBattleMapWin(Clone)"},
                {"CopyBattleSelectHeroWin(Clone)", "CopyBattleDetailsWin(Clone)"},
                {"CopyBattleDayRewardWin(Clone)", "CopyBattleMapWin(Clone)"},
                {"CopyBattleMapWin(Clone)", "CopyBattleDetailsWin(Clone)"},
                {"CopyBattleMapWin(Clone)", "CopyBattleSelectHeroWin(Clone)"},
                {"CopyBattleMapWin(Clone)", "CopyBattleDayRewardWin(Clone)"},
                {"ResourceSearchPanel(Clone)", "WorldMapIntroducePanel(Clone)"},
                {"WorldMapFreeResInfoPanel(Clone)", "ResourceSearchPanel(Clone)"},
                {"SlgWarBasePanel(Clone)", "WorldMapFreeResInfoPanel(Clone)"},
                {"SlgWarBasePanel(Clone)", "ResourceSearchPanel(Clone)"},
                {"WorldMapIntroducePanel(Clone)", "ResourceSearchPanel(Clone)"},
            };
            if (expected)
                for (unsigned i = 0; i < sizeof(pairs)/sizeof(pairs[0]); i++)
                    if (strcmp(expected, pairs[i][0]) == 0 &&
                        strcmp(tok, pairs[i][1]) == 0)
                        ok = YES;
            // Sub-panel shop trong panel shop ky vong dang expect.
            if (expected && ant_panel_is_expected_shop(expected) &&
                ant_panel_is_expected_shop(tok) && ant_shop_declared(tok) &&
                strncmp(tok, "ArenaExchangeShopPan", 20) == 0)
                ok = YES;
            if (!ok && expectPopup && underlying < 1 &&
                !(ant_panel_name_dangerous(tok) &&
                  !(ant_panel_is_expected_shop(tok) &&
                    ant_shop_declared(tok)))) {
                underlying++;
                ok = YES;
            }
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
// World-map clean: on the world scene (MapData:IsSelfScene) with no
// window/popup open. Gathering presses declare world:true instead of
// a panel, so a stray scene window still blocks the press.
static BOOL ant_snapshot_is_world_clean(const char *snap) {
    return strstr(snap, "world=true") &&
           !ant_snapshot_extra_panels(snap, NULL, NULL, 0);
}
// Back out of a paid-shop panel. Back first; for a pre-existing
// GiftWin that Back cannot close, exact X/closeHandler inside GiftWin
// only. Never a buy/price/gift button.
// causedByAction=YES: our press/require opened it -> abort item and
// fail canary. causedByAction=NO: overlay was already there before
// any action since the last clean snapshot; if handled cleanly it is
// NOT a script failure and does not roll back.
static BOOL ant_lua_escape_danger_ex(const char *why,
                                     BOOL causedByAction) {
    char snap[1024], danger[160] = {0};
    if (!ant_lua_snapshot(snap, sizeof(snap))) return NO;
    if (!ant_snapshot_danger(snap, danger, sizeof(danger))) {
        if (!causedByAction) g_luaDangerAbort = NO;
        return YES;
    }
    char firstDanger[160];
    snprintf(firstDanger, sizeof(firstDanger), "%s", danger);
    ant_log_line("[LUA-UI] %s shop nap: bang %s dang mo (%s), "
                 "khong an mua, chi Back/X dong bang. %s",
                 causedByAction ? "NGUY HIEM an/require vua mo"
                                : "shop co san truoc nhiem vu",
                 danger, why ? why : "?", snap);
    for (int i = 0; i < 4; i++) {
        AntLuaResult r;
        BOOL ok = ant_lua_exec("back", kSnipBack, 0, &r);
        ant_log_line("[LUA-UI] Back khoi %s lan %d: ok=%d %s",
                     danger, i + 1, ok, r.result);
        if (!ant_lua_wait_ms(450)) break;
        if (!ant_lua_snapshot(snap, sizeof(snap))) break;
        if (!ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_log_line("[LUA-UI] da Back khoi shop nap %s, UI hien "
                         "tai: %s", firstDanger, snap);
            if (causedByAction) {
                g_luaDangerAbort = YES;
                g_trueDangerAbort = YES;
                ant_canary_fail("an/require mo shop nap o luot dau");
            } else {
                g_luaDangerAbort = NO;
                ant_log_line("[SCRIPT] shop co san %s da xu ly sach, "
                             "khong rollback canary", firstDanger);
            }
            return YES;
        }
        if (!ok || !strstr(r.result, "handled=true")) break;
    }
    // Back failed: exact X / closeHandler, GiftWin only.
    if (strstr(danger, "GiftWin")) {
        AntLuaResult r;
        BOOL ok = ant_lua_exec("giftwin-close-x", kSnipGiftWinClose,
                               0, &r);
        ant_log_line("[LUA-UI] dong GiftWin bang X/closeHandler: "
                     "ok=%d %s", ok, r.result);
        if (ok && strstr(r.result, "GIFTWIN_CLOSE ok") &&
            ant_lua_wait_ms(450) &&
            ant_lua_snapshot(snap, sizeof(snap)) &&
            !ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_log_line("[LUA-UI] da dong GiftWin bang X, UI hien "
                         "tai: %s", snap);
            if (causedByAction) {
                g_luaDangerAbort = YES;
                g_trueDangerAbort = YES;
                ant_canary_fail("an/require mo shop nap o luot dau");
            } else {
                g_luaDangerAbort = NO;
                ant_log_line("[SCRIPT] GiftWin co san da dong sach, "
                             "khong rollback canary");
            }
            return YES;
        }
    }
    g_luaDangerAbort = YES;
    if (causedByAction) {
        g_trueDangerAbort = YES;
        ant_canary_fail("an/require mo shop nap o luot dau");
    }
    ant_log_line("[LUA-UI] chua thoat duoc shop nap %s, dung muc%s. %s",
                 danger,
                 causedByAction ? " + canary fail"
                                : " (shop co san, khong rollback)",
                 snap);
    return NO;
}
static BOOL ant_lua_escape_danger(const char *why) {
    return ant_lua_escape_danger_ex(why, g_actionSinceCleanSnapshot);
}

// Chay 1 snippet; successSubstr (neu co) quyet dinh da an that chua:
// result chua success -> danh dau pressed. Loi bridge truoc khi chay
// (NO_STATE/TIMEOUT/CANCELLED/BUSY/LOAD) -> chua an. Runtime error giua
// chung -> coi nhu da an (than trong, khong fallback).
// expected: panel phai dang mo sach truoc khi an, @"__MAIN__" = man
// hinh chinh sach, nil = chi chan shop nap/bang nguy hiem.
static void ant_guard_crystal_check(const char *tag);
static int ant_lua_step_expect_ex(const char *tag, NSString *snippet,
                                  const char *successSubstr,
                                  AntLuaResult *out, NSString *expected,
                                  BOOL scriptCode) {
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
            BOOL caused = g_actionSinceCleanSnapshot;
            BOOL clean = ant_lua_escape_danger_ex(tag, caused);
            if (!clean || caused ||
                !ant_lua_snapshot(snap, sizeof(snap)) ||
                ant_snapshot_danger(snap, danger, sizeof(danger))) {
                out->rc = ANT_LUA_ERR_RUNTIME;
                snprintf(out->result, sizeof(out->result),
                         "<danger-panel:%s>", danger);
                return ANT_STEP_FAIL;
            }
            ant_log_line("[LUA-UI] %s: shop co san da dong sach, "
                         "tiep tuc buoc an", tag);
        }
        if (expected) {
            BOOL match = [expected isEqualToString:@"__MAIN__"]
                ? ant_snapshot_is_main_clean(snap)
                : [expected isEqualToString:@"__WORLD__"]
                ? ant_snapshot_is_world_clean(snap)
                : ant_snapshot_has_panel(snap, [expected UTF8String]) &&
                  !ant_snapshot_extra_panels(snap, [expected UTF8String],
                                             NULL, 0);
            if (!match) {
                char extra[512] = {0};
                ant_snapshot_extra_panels(
                    snap,
                    ([expected isEqualToString:@"__MAIN__"] ||
                     [expected isEqualToString:@"__WORLD__"])
                        ? NULL : [expected UTF8String],
                    extra, sizeof(extra));
                g_luaDangerAbort = YES;
                g_luaWrongUiAbort = YES;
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
    if (!isBack) g_actionSinceCleanSnapshot = YES;
    BOOL ok = ant_lua_exec_ex(tag, snippet, 0, out, scriptCode);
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
                ant_lua_escape_danger_ex(tag, YES);
                return ANT_STEP_FAIL;
            }
        } else {
            ant_log_line("[LUA-UI] %s: khong doc duoc UI sau khi an, "
                         "buoc an tiep theo se bi chan", tag);
        }
    }
    // Do KC sau moi press trong cua so guard (ke ca Back).
    if (g_guardWindow && code != ANT_STEP_BRIDGE)
        ant_guard_crystal_check(tag);
    if (g_luaDangerAbort && !isBack) return ANT_STEP_FAIL;
    return code;
}
static int ant_lua_step_expect(const char *tag, NSString *snippet,
                               const char *successSubstr, AntLuaResult *out,
                               NSString *expected) {
    return ant_lua_step_expect_ex(tag, snippet, successSubstr, out,
                                  expected, NO);
}
static int ant_lua_step(const char *tag, NSString *snippet,
                        const char *successSubstr, AntLuaResult *out) {
    return ant_lua_step_expect(tag, snippet, successSubstr, out, nil);
}
// KC sau press/require: giam qua allowance (NV29 da verify gia) ->
// danger + dung luot + canary fail. Tang (thuong) -> cap nhat baseline.
static void ant_guard_crystal_check(const char *tag) {
    if (g_guardKcBaseline < 0) return;
    long long kc = ant_lua_crystal();
    if (kc < 0) {
        ant_log_line("[GUARD] %s: khong doc duoc KC sau buoc, "
                     "buoc sau se do lai", tag);
        return;
    }
    if (kc < g_guardKcBaseline - g_guardKcAllowance) {
        ant_log_line("[GUARD] KC GIAM %lld->%lld sau %s (allowance "
                     "%lld), dung luot", g_guardKcBaseline, kc, tag,
                     g_guardKcAllowance);
        snprintf(g_guardStatus, sizeof(g_guardStatus),
                 "KC giam %lld->%lld sau %s: dung luot",
                 g_guardKcBaseline, kc, tag);
        g_guardViolation = YES;
        g_luaDangerAbort = YES;
        g_trueDangerAbort = YES;
        g_autoStop = YES;
        ant_canary_fail("kim cuong giam/vi pham TX o luot dau");
        ant_lua_cancel_pending();
        return;
    }
    if (kc != g_guardKcBaseline)
        ant_log_line("[GUARD] KC %lld->%lld sau %s (allowance %lld)",
                     g_guardKcBaseline, kc, tag, g_guardKcAllowance);
    g_guardKcBaseline = kc;
    g_guardKcAllowance = 0;
}
// Read cung qua snapshot truoc/sau + danger shop, nhu press.
// Shop co san truoc read: dong sach roi doc lai, khong rollback.
// Shop xuat hien sau press/require/script-read: dung muc + canary fail.
static BOOL ant_lua_read_ex(const char *tag, NSString *snippet,
                            AntLuaResult *out, BOOL scriptCode) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (g_luaDangerAbort) {
            memset(out, 0, sizeof(*out));
            out->rc = ANT_LUA_ERR_RUNTIME;
            snprintf(out->result, sizeof(out->result), "<danger-abort>");
            return NO;
        }
        char snap[1024], danger[160] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            memset(out, 0, sizeof(*out));
            out->rc = ANT_LUA_ERR_NO_STATE;
            snprintf(out->result, sizeof(out->result),
                     "<ui-snapshot-fail truoc read>");
            ant_log_line("[LUA-UI] %s: khong doc duoc bang dang mo truoc "
                         "read, dung sach", tag);
            return NO;
        }
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            BOOL clean = ant_lua_escape_danger_ex(tag, caused);
            if (clean && !caused && attempt == 0) continue;
            memset(out, 0, sizeof(*out));
            out->rc = ANT_LUA_ERR_RUNTIME;
            snprintf(out->result, sizeof(out->result),
                     "<danger-panel:%s>", danger);
            return NO;
        }
        if (scriptCode) g_actionSinceCleanSnapshot = YES;
        BOOL ok = ant_lua_exec_ex(tag, snippet, 0, out, scriptCode);
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            ant_log_line("[LUA-UI] %s: shop nap %s xuat hien sau read%s",
                         tag, danger,
                         caused ? ", dung muc"
                                : " (co san, dong sach roi doc lai)");
            BOOL clean = ant_lua_escape_danger_ex(tag, caused);
            if (clean && !caused && attempt == 0) continue;
            return NO;
        }
        return ok;
    }
    return NO;
}
static BOOL ant_lua_read(const char *tag, NSString *snippet,
                         AntLuaResult *out) {
    return ant_lua_read_ex(tag, snippet, out, NO);
}
static int ant_task_code_for_fail(void) {
    if (g_trueDangerAbort) return ANT_TASK_DANGER;
    if (g_luaWrongUiAbort) return ANT_TASK_PARTIAL;
    if (g_autoStop && !g_luaStopExempt) return ANT_TASK_STOPPED;
    return g_luaPressedInItem ? ANT_TASK_PARTIAL : ANT_TASK_NOT_READY;
}

static BOOL ant_lua_check_panel(NSString *panel) {
    for (int attempt = 0; attempt < 2; attempt++) {
        AntLuaResult r;
        if (!ant_lua_read("check-panel", ant_snip_check_panel(panel), &r))
            return NO;
        char danger[160] = {0};
        if (ant_snapshot_danger(r.result, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            ant_log_line("[LUA-UI] check-panel %s: shop nap %s dang mo, "
                         "khong coi panel duoi la dung UI. %s",
                         [panel UTF8String], danger, r.result);
            BOOL clean = ant_lua_escape_danger_ex("check-panel", caused);
            if (clean && !caused && attempt == 0) continue;
            return NO;
        }
        return strstr(r.result, "panel=true") &&
               strstr(r.result, "active=true");
    }
    return NO;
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
        BOOL caused = g_actionSinceCleanSnapshot;
        ant_log_line("[LUA-UI] main-check: shop nap %s dang mo. %s",
                     danger, r.result);
        BOOL clean = ant_lua_escape_danger_ex("main-check", caused);
        static int mainStateRetryDepth = 0;
        if (clean && !caused && mainStateRetryDepth == 0) {
            mainStateRetryDepth++;
            BOOL retry = ant_lua_main_state(city, menu, blockers,
                                            blockersSize, uiList, uiSize);
            mainStateRetryDepth--;
            return retry;
        }
        return NO;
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
            BOOL caused = g_actionSinceCleanSnapshot;
            if (!ant_lua_escape_danger_ex("dismiss-popups", caused) ||
                caused)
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
    for (int attempt = 0; attempt < 3; attempt++) {
        char snap[1024], danger[160] = {0}, extra[512] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            ant_log_line("[LUA-UI] %s: khong doc duoc bang dang mo, "
                         "mong doi %s, dung sach", label,
                         [panel UTF8String]);
            return NO;
        }
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            BOOL clean = ant_lua_escape_danger_ex(label, caused);
            if (clean && !caused) continue;
            return NO;
        }
        BOOL has = ant_snapshot_has_panel(snap, [panel UTF8String]);
        BOOL hasExtra = ant_snapshot_extra_panels(
            snap, [panel UTF8String], extra, sizeof(extra));
        if (has && !hasExtra) return YES;
        if (attempt < 2) {
            ant_lua_dismiss_popups_ex(YES, 2, 150, panel);
            if (g_luaDangerAbort) return NO;
            continue;
        }
        ant_log_line("[LUA-UI] %s: UI hien tai khong sach, mong doi %s, "
                     "bang la [%s], dung sach khong bam tiep. %s",
                     label, [panel UTF8String], extra, snap);
        if (hasExtra) {
            g_luaDangerAbort = YES;
            g_luaWrongUiAbort = YES;
        }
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

// NAV_CLOSE_ALL_MAIN native: dong Layer_SCENE/UI/TOP/TIPS/EFFECT nhu
// PC. Khong chay khi shop nap do an/require mo (true danger): duong
// do chi Back/X dung trong GiftWin. Shop co san chua dong sach cung
// khong dung NAV_CLOSE_ALL de an nut dong trong shop.
static BOOL ant_lua_nav_close_all(const char *label) {
    char snap[1024], danger[160] = {0};
    if (ant_lua_snapshot(snap, sizeof(snap)) &&
        ant_snapshot_danger(snap, danger, sizeof(danger))) {
        ant_log_line("[LUA-UI] %s: NAV_CLOSE_ALL bi chan vi shop nap "
                     "%s dang mo, chi Back/X", label, danger);
        return NO;
    }
    AntLuaResult r;
    BOOL ok = ant_lua_exec("nav-close-all", kSnipNavCloseAll, 0, &r);
    ant_log_line("[LUA-UI] %s NAV_CLOSE_ALL ok=%d %s", label, ok,
                 r.result);
    return ok && strstr(r.result, "NAV_CLOSE_ALL_MAIN sent") != NULL;
}

// Finally-cleanup ve man hinh chinh sach sau MOI muc (ke ca abort/
// wrong-ui/Dung): Back -> NAV_CLOSE_ALL (dong Layer_SCENE nhu
// MineWarMapWin) -> goto city -> lap lai co tran. Wrong-ui/scene ket
// khong phai danger: don sach thi xoa abort de muc sau chay tiep.
// True danger (shop do an mo/KC/TX) giu nguyen abort + canary fail.
static BOOL ant_lua_cleanup_to_main(const char *label) {
    BOOL wasExempt = g_luaStopExempt;
    g_luaStopExempt = YES; // cleanup co tran, ke ca khi Dung/deadline
    // Recovery path: wrong-ui abort must not block Back/read/goto
    // during cleanup itself. True danger keeps its abort.
    if (!g_trueDangerAbort) g_luaDangerAbort = NO;
    BOOL clean = NO;
    for (int round = 0; round < 3 && !clean; round++) {
        char snap[1024], danger[160] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) break;
        if (ant_snapshot_is_main_clean(snap)) { clean = YES; break; }
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_trueDangerAbort ||
                          g_actionSinceCleanSnapshot;
            ant_lua_escape_danger_ex(label, caused);
            if (g_trueDangerAbort) break;
            if (!ant_lua_snapshot(snap, sizeof(snap))) break;
            if (ant_snapshot_is_main_clean(snap)) { clean = YES; break; }
            if (ant_snapshot_danger(snap, danger, sizeof(danger)))
                break; // shop co san chua dong: khong NAV_CLOSE_ALL
        }
        ant_log_line("[LUA-UI] %s cleanup vong %d: %s", label,
                     round + 1, snap);
        BOOL handled = NO;
        ant_lua_press_back(&handled);
        ant_lua_wait_ms(300);
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_is_main_clean(snap)) { clean = YES; break; }
        if (!g_trueDangerAbort)
            ant_lua_nav_close_all(label);
        ant_lua_wait_ms(400);
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_is_main_clean(snap)) { clean = YES; break; }
        ant_lua_goto_city();
        ant_lua_wait_ms(400);
    }
    if (!clean) {
        char snap[1024];
        clean = ant_lua_snapshot(snap, sizeof(snap)) &&
                ant_snapshot_is_main_clean(snap);
        if (!clean)
            ant_log_line("[LUA-UI] %s cleanup chua ve duoc man hinh "
                         "chinh sach: %s", label, snap);
    }
    if (clean && !g_trueDangerAbort) {
        if (g_luaWrongUiAbort || g_luaDangerAbort)
            ant_log_line("[LUA-UI] %s cleanup sach: xoa wrong-ui "
                         "abort, muc sau chay tiep (khong danger)",
                         label);
        g_luaWrongUiAbort = NO;
        g_luaDangerAbort = NO;
        g_actionSinceCleanSnapshot = NO;
    }
    g_luaStopExempt = wasExempt;
    return clean;
}

static BOOL ant_lua_back_to_main(void) {
    return ant_lua_cleanup_to_main("back-to-main");
}

// Main-screen gate dau muc: shop/scene co san truoc muc thi cleanup
// sach roi tiep tuc; chi true danger moi chan muc sau.
static BOOL ant_lua_main_gate(const char *label) {
    if (g_trueDangerAbort) return NO;
    char snap[1024];
    if (ant_lua_snapshot(snap, sizeof(snap)) &&
        ant_snapshot_is_main_clean(snap) && !g_luaDangerAbort)
        return YES;
    ant_log_line("[LUA-UI] %s: chua o man hinh chinh sach, cleanup "
                 "ve truoc", label);
    BOOL clean = ant_lua_cleanup_to_main(label);
    return clean && !g_trueDangerAbort;
}

// World-map gate: the gioi sach (khong cua so/popup) moi an tiep;
// con bang la thi cleanup ve thanh roi bao sai (khong an mu).
static BOOL ant_lua_world_gate(const char *label) {
    if (g_trueDangerAbort) return NO;
    char snap[1024], danger[160] = {0};
    if (!ant_lua_snapshot(snap, sizeof(snap))) return NO;
    if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
        BOOL caused = g_actionSinceCleanSnapshot;
        BOOL clean = ant_lua_escape_danger_ex(label, caused);
        return clean && !caused && !g_trueDangerAbort &&
               ant_lua_snapshot(snap, sizeof(snap)) &&
               ant_snapshot_is_world_clean(snap);
    }
    if (ant_snapshot_is_world_clean(snap)) return YES;
    ant_log_line("[LUA-UI] %s: chua o ban do the gioi sach: %s",
                 label, snap);
    g_luaWrongUiAbort = YES;
    g_luaDangerAbort = YES;
    return NO;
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
// Fail -> log ro, khong co duong socket (Lua-only).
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
        ant_log_line("[LUA-UI] claim UI: runner-probe loi, khong co fallback socket");
        return NO;
    }
    // ke ca khi Dung: claim la buoc cuoi bat buoc
    if (g_trueDangerAbort) {
        ant_log_line("[LUA-UI] claim UI: bo qua vi danger that "
                     "(shop/KC/TX), khong an tiep");
        return NO;
    }
    g_luaStopExempt = YES;
    g_luaPressedInItem = NO;
    g_luaDangerAbort = NO;
    g_luaWrongUiAbort = NO;
    BOOL ok = NO;
    long long kc0 = ant_lua_crystal();
    if (kc0 >= 0) {
        g_guardKcBaseline = kc0;
        g_guardKcAllowance = 0;
        g_guardWindow = YES;
    }
    if (kc0 < 0) {
        ant_log_line("[LUA-UI] claim UI: cau Lua chua san sang "
                     "(khong doc duoc kim cuong), khong co fallback socket");
        g_luaStopExempt = NO;
        return NO;
    }
    if (!ant_lua_back_to_main() || g_luaDangerAbort) {
        ant_log_line("[LUA-UI] claim UI: khong ve duoc man hinh chinh "
                     "sach (danger=%d), khong co fallback socket",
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
                         "trong bang NV ngay, khong co fallback socket");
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
            ant_log_line("[LUA-UI] claim UI chua sach, phan con lai "
                         "de luot sau (khong socket)");
    }
done:
    {
        long long kc1 = ant_lua_crystal();
        ant_log_line("[LUA-UI] claim UI kim cuong %lld -> %lld", kc0, kc1);
        if (kc1 >= 0 && kc1 < kc0) {
            ant_log_line("[LUA-UI] KIM CUONG GIAM %lld->%lld o claim cuoi "
                         "luot, dung ca luot", kc0, kc1);
            ant_canary_fail("kim cuong giam o claim cuoi luot dau");
            g_autoStop = YES;
        }
    }
    g_guardWindow = NO;
    g_guardKcBaseline = -1;
    g_luaStopExempt = NO;
    return ok;
}


// ---- NV ngay an UI batch 1 + NV khac chung minh (dot 1) ----
// Moi NV: main gate -> mo panel press/building -> expect -> an (snippet
// tu guard dieu kien mien phi) -> verify delta -> ve man hinh chinh.
// Sai UI sau khi da an = PARTIAL, khong co duong socket. Chua an gi ma
// cau/man hinh chua san sang = NOT_READY, dung sach.
static int ant_lua_finish_item(int code, const char *label) {
    if (g_trueDangerAbort) code = ANT_TASK_DANGER;
    else if (code == ANT_TASK_DANGER) code = ANT_TASK_PARTIAL;
    if (code == ANT_TASK_OK || code == ANT_TASK_PARTIAL ||
        code == ANT_TASK_DANGER) {
        if (!ant_lua_back_to_main())
            ant_log_line("[LUA-UI] %s: xong/dung muc nhung chua ve sach "
                         "man hinh chinh, muc sau se gate lai", label);
        if (g_trueDangerAbort) code = ANT_TASK_DANGER;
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
    // Lua-only: freeCount doc tren panel (WishingFree) sau khi mo;
    // khong probe socket. Loai hien te mac dinh 1, snippet press tu
    // guard con luot mien phi truoc khi an.
    int rewardType = 1, need = remaining;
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
    if (!ant_require_endpoint(@"bag_list", nil, &r)) {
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
    // Lua-only: luot mien phi doc tu FreeLabel tren panel + snippet
    // BtnOnce tu guard chi phi mien phi/ve x1; ve tu model ItemData
    // sau require bag_list. Khong probe socket.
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
        int ti = pool == 1 ? 0 : (pool == 3 ? 1 : 2);
        ant_log_line("[LUA-UI] NV10 pool %d: ve %lld con=%lld "
                     "(free doc tren panel)", pool, ticketOf[ti + 3],
                     tickets[ti]);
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
    // Lua-only: subjectId doc tren panel (QuizQuestion), doi chieu
    // bang dap an san; khong probe socket, khong chac thi khong an.
    int subject = 0, answer = 0;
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
    subject = panelSubject;
    answer = 0;
    for (unsigned i = 0; i < sizeof(kQuizAnswers)/sizeof(kQuizAnswers[0]); i++)
        if (kQuizAnswers[i].subject == subject)
            answer = kQuizAnswers[i].answer;
    if (!subject || !answer) {
        ant_log_line("[LUA-UI] NV35 subjectId=%d chua co dap an, bo "
                     "qua khong doan", subject);
        return ant_lua_finish_item(ANT_TASK_OK, "NV35");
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
                     "(da tich dap an, khong co duong socket)", r.result);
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


// ---- Capability: builtin Lua flows + schema-2 script tasks ----
// Lua-only: khong mode, khong fallback. Item co luong khi co task
// script trong bundle hoac flow Lua nhung duoi day; con lai khoa.
typedef int (*AntLuaDailyFn)(int remaining, int progressBefore);
typedef int (*AntLuaOtherFn)(void);
typedef struct {
    const char *itemId;
    AntLuaDailyFn dailyFn;
    AntLuaOtherFn otherFn;
} AntLuaCap;
static const AntLuaCap kLuaCaps[] = {
    {"daily_37", run_daily37_lua, NULL},
    {"daily_11", run_daily11_lua, NULL},
    {"daily_20", run_daily20_lua, NULL},
    {"daily_19", run_daily19_lua, NULL},
    {"daily_35", run_daily35_lua, NULL},
    {"daily_10", run_daily10_lua, NULL},
    {"gain_harvest_auto", NULL, run_gain_harvest_lua},
    {"union_gift_auto", NULL, run_union_gift_lua},
};
static const AntLuaCap *ant_lua_cap(NSString *itemId) {
    for (unsigned i = 0; i < sizeof(kLuaCaps)/sizeof(kLuaCaps[0]); i++)
        if ([itemId isEqualToString:NSSTR(kLuaCaps[i].itemId)])
            return &kLuaCaps[i];
    return NULL;
}
static NSDictionary *ant_script_task(NSString *itemId) {
    id t = [g_scriptTasks objectForKey:itemId];
    return [t isKindOfClass:[NSDictionary class]] ? t : nil;
}
static BOOL ant_item_has_flow(NSString *itemId) {
    return ant_script_task(itemId) != nil || ant_lua_cap(itemId) != NULL;
}

// ---- Require registry (native, endpoint allowlist) ----
// 167 endpoint: daily_query/bag_list + 165 endpoint su kien tu
// fragments/events.json nativeEndpoints (query 78, claim 67,
// claim_list 17, query_composite 2, abyss_action 1). Ten ham/send
// lay tu code PC (events_auto.py/controller_gui_8085.py), khong suy
// tu catalog lenh. Script chi goi endpoint theo ten + args object
// dung schema; native tu dung bang Lua, tran 50 lan gui/vong o
// claim_list, tran 300 require/muc. Ket qua:
// 'REQUIRE ok=<bool> sent=<n> known=<0/1> [heroes=<csv>]'.
// Query thieu ham: ok=true sent=0 (PC pcall bo qua); claim thieu ham:
// ok=false (khong bao da nhan). Endpoint moi = IPA moi.
// kind: 0 query, 1 claim, 2 claim_list, 3 query_composite, 4 abyss.
// argsSpec: "key:int,key2:string" hoac ""
static const AntRequireDef kRequireEndpoints[] = {
    {"daily_query", 0, "ActiverewardSend", "RequireQuery", ""},
    {"bag_list", 0, "ItemSend", "RequireListItem", ""},
    {"ev_ActivitylimitSend_RequireGetAbilityReward", 1, "ActivitylimitSend", "RequireGetAbilityReward", ""},
    {"ev_ActivitylimitSend_RequireGetCastleReward", 1, "ActivitylimitSend", "RequireGetCastleReward", ""},
    {"ev_ActivitylimitSend_RequireGetPlayerAbilityActInfo", 0, "ActivitylimitSend", "RequireGetPlayerAbilityActInfo", ""},
    {"ev_ActivitylimitSend_RequireGetPlayerCastleActInfo", 0, "ActivitylimitSend", "RequireGetPlayerCastleActInfo", ""},
    {"ev_ArenaactivitySend_RequireGetArenaActivityDtoList", 0, "ArenaactivitySend", "RequireGetArenaActivityDtoList", ""},
    {"ev_ArenaactivitySend_RequireGetShopList", 0, "ArenaactivitySend", "RequireGetShopList", ""},
    {"ev_ArenaactivitySend_RequireGetShopProgressReward", 1, "ArenaactivitySend", "RequireGetShopProgressReward", "rewardId:int"},
    {"ev_ArenaactivitySend_RequireReceiveDailyRankReward", 1, "ArenaactivitySend", "RequireReceiveDailyRankReward", "actId:int"},
    {"ev_ArenaactivitycrossSend_RequireGetArenaActivityDtoList", 0, "ArenaactivitycrossSend", "RequireGetArenaActivityDtoList", ""},
    {"ev_ArenaactivitycrossSend_RequireReceiveDailyRankReward", 1, "ArenaactivitycrossSend", "RequireReceiveDailyRankReward", "actId:int"},
    {"ev_BingoflipSend_RequireQueryAct", 0, "BingoflipSend", "RequireQueryAct", "actId:int"},
    {"ev_BingoflipSend_RequireQueryTask", 0, "BingoflipSend", "RequireQueryTask", "actId:int"},
    {"ev_BingoflipSend_claim_list", 2, "BingoflipSend", "RequireGetTaskReward", ""},
    {"ev_BingopartySend_RequireQuery", 0, "BingopartySend", "RequireQuery", ""},
    {"ev_BingopartySend_RequireQueryTask", 0, "BingopartySend", "RequireQueryTask", "actId:int"},
    {"ev_BingopartySend_claim_list", 2, "BingopartySend", "RequireRewardTask", ""},
    {"ev_BosschallengeSend_RequireAllReward", 1, "BosschallengeSend", "RequireAllReward", "actId:int"},
    {"ev_BosschallengeSend_RequireQueryAct", 0, "BosschallengeSend", "RequireQueryAct", "id:int,bossId:int,actId:int"},
    {"ev_BosschallengeSend_RequireQueryActs", 0, "BosschallengeSend", "RequireQueryActs", ""},
    {"ev_CarnivaldrawSend_RequireActiveReward", 1, "CarnivaldrawSend", "RequireActiveReward", "actId:int"},
    {"ev_CarnivaldrawSend_RequireLoginReward", 1, "CarnivaldrawSend", "RequireLoginReward", "actId:int"},
    {"ev_CarnivaldrawSend_RequireQueryAct", 0, "CarnivaldrawSend", "RequireQueryAct", "actId:int"},
    {"ev_ChallengeroadSend_RequireGetOneKeyLevelReward", 1, "ChallengeroadSend", "RequireGetOneKeyLevelReward", "actId:int"},
    {"ev_ChallengeroadSend_RequireGetOneKeyTaskReward", 1, "ChallengeroadSend", "RequireGetOneKeyTaskReward", "actId:int"},
    {"ev_ChallengeroadSend_RequireGetPlayerActInfo", 0, "ChallengeroadSend", "RequireGetPlayerActInfo", ""},
    {"ev_ChargeActSend_RequireGetPlayerActInfo", 0, "ChargeActSend", "RequireGetPlayerActInfo", ""},
    {"ev_ChargeActSend_claim_list_Personals", 2, "ChargeActSend", "RequireGetPersonalTaskReward", ""},
    {"ev_ChargeActSend_claim_list_Servers", 2, "ChargeActSend", "RequireGetServerTaskReward", ""},
    {"ev_ChristmasboxSend_RequireQuery", 0, "ChristmasboxSend", "RequireQuery", "actId:int"},
    {"ev_ChristmasboxSend_claim_list", 2, "ChristmasboxSend", "RequireOpenFreeBox", "actId:int"},
    {"ev_ConquerwaractivitySend_RequireGetActivityInfo", 0, "ConquerwaractivitySend", "RequireGetActivityInfo", ""},
    {"ev_ConquerwaractivitySend_RequireGetPlayerIntegralInfo", 0, "ConquerwaractivitySend", "RequireGetPlayerIntegralInfo", ""},
    {"ev_ConquerwaractivitySend_RequireReceiveServerRankReward", 1, "ConquerwaractivitySend", "RequireReceiveServerRankReward", ""},
    {"ev_CorpsetideSend_RequireGetInfo", 0, "CorpsetideSend", "RequireGetInfo", ""},
    {"ev_CorpsetideSend_RequireReceiveFinalReward", 1, "CorpsetideSend", "RequireReceiveFinalReward", ""},
    {"ev_CrystalTowerSend_RequireGetNodeReward", 1, "CrystalTowerSend", "RequireGetNodeReward", "rewardId:int"},
    {"ev_CrystalTowerSend_RequireQuery", 0, "CrystalTowerSend", "RequireQuery", ""},
    {"ev_CrystalriddleSend_RequireQuery", 0, "CrystalriddleSend", "RequireQuery", "actId:int"},
    {"ev_CrystalriddleSend_RequireReceiveScoreReward", 1, "CrystalriddleSend", "RequireReceiveScoreReward", "rewardId:int"},
    {"ev_CustomizeGiftSend_RequireGetFreeGift", 1, "CustomizeGiftSend", "RequireGetFreeGift", "giftId:int"},
    {"ev_CustomizeGiftSend_RequireLoadActInfo", 0, "CustomizeGiftSend", "RequireLoadActInfo", ""},
    {"ev_DailyChargeSend_claim_list", 2, "DailyChargeSend", "RequireReward", "actId:int"},
    {"ev_DailyCharge_query", 3, "DailyChargeSend", "RequireDailyChargeInfo", "actId:int"},
    {"ev_DigtreasureSend_RequireGetNodeReward", 1, "DigtreasureSend", "RequireGetNodeReward", "actId:int,nodeId:int"},
    {"ev_DigtreasureSend_RequireLoadAct", 0, "DigtreasureSend", "RequireLoadAct", ""},
    {"ev_DragoninSend_RequireGetBoxReward", 1, "DragoninSend", "RequireGetBoxReward", "boxId:int"},
    {"ev_DragoninSend_RequireGetDragoninInfo", 0, "DragoninSend", "RequireGetDragoninInfo", ""},
    {"ev_EscorttrainSend_RequireQuery", 0, "EscorttrainSend", "RequireQuery", "_positional:bool"},
    {"ev_EscorttrainSend_RequireQueryPersonalTrain", 0, "EscorttrainSend", "RequireQueryPersonalTrain", "actId:int"},
    {"ev_EscorttrainSend_claim_arrived_list", 2, "EscorttrainSend", "RequireReceiveTrainReward", "actId:int"},
    {"ev_ExchangeActSend_RequireActiveReward", 1, "ExchangeActSend", "RequireActiveReward", "actId:int,id:int"},
    {"ev_ExchangeActSend_RequireGetExchangeAct", 0, "ExchangeActSend", "RequireGetExchangeAct", "actId:int"},
    {"ev_ExchangeActSend_RequireScoreReward", 1, "ExchangeActSend", "RequireScoreReward", "actId:int,rewardId:int"},
    {"ev_ExpeditionactivitySend_RequireGetActivityInfo", 0, "ExpeditionactivitySend", "RequireGetActivityInfo", ""},
    {"ev_ExpeditionactivitySend_RequireGetPersonalIntegralInfo", 0, "ExpeditionactivitySend", "RequireGetPersonalIntegralInfo", "openUI:bool"},
    {"ev_ExpeditionactivitySend_RequireGetPlayerIntegralInfo", 0, "ExpeditionactivitySend", "RequireGetPlayerIntegralInfo", ""},
    {"ev_ExpeditionactivitySend_claim_list", 2, "ExpeditionactivitySend", "RequireReceivePlayerStageIntegralReward", ""},
    {"ev_FestivalDecorateSend_RequireGetSelfInfo", 0, "FestivalDecorateSend", "RequireGetSelfInfo", ""},
    {"ev_FestivalDecorateSend_RequireReceiveLevelReward", 1, "FestivalDecorateSend", "RequireReceiveLevelReward", "actId:int"},
    {"ev_FestivalchallengeSend_RequireOneKeyReceiveReward", 1, "FestivalchallengeSend", "RequireOneKeyReceiveReward", "actId:int"},
    {"ev_FestivalchallengeSend_RequireReceiveCycleReward", 1, "FestivalchallengeSend", "RequireReceiveCycleReward", "actId:int"},
    {"ev_FestivalchallengeSend_RequireShowInfo", 0, "FestivalchallengeSend", "RequireShowInfo", ""},
    {"ev_FindDinosaurSend_RequirDailyGetDinosaurClue", 1, "FindDinosaurSend", "RequirDailyGetDinosaurClue", "actId:int,baseId:int"},
    {"ev_FindDinosaurSend_RequirFindDinosaur", 0, "FindDinosaurSend", "RequirFindDinosaur", ""},
    {"ev_FindDinosaurSend_RequirGetTaskInfo", 0, "FindDinosaurSend", "RequirGetTaskInfo", "actId:int,isWin:bool"},
    {"ev_FixChargeRewardSend_RequireShowInfo", 0, "FixChargeRewardSend", "RequireShowInfo", ""},
    {"ev_FixChargeRewardSend_claim_list", 2, "FixChargeRewardSend", "RequireReceiveReward", ""},
    {"ev_FlychessSend_RequireActiveReward", 1, "FlychessSend", "RequireActiveReward", "actId:int,id:int"},
    {"ev_FlychessSend_RequireFlyChessInfo", 0, "FlychessSend", "RequireFlyChessInfo", "actId:int"},
    {"ev_FrozentreasureSend_RequireQuery", 0, "FrozentreasureSend", "RequireQuery", ""},
    {"ev_FrozentreasureSend_RequireReward", 1, "FrozentreasureSend", "RequireReward", "actId:int,rewardId:int"},
    {"ev_FunballSend_RequireGetActInfoList", 0, "FunballSend", "RequireGetActInfoList", ""},
    {"ev_FunballSend_RequireGetProcessReward", 1, "FunballSend", "RequireGetProcessReward", "actId:int,rewardId:int"},
    {"ev_FurnaceSend_RequireGetActInfoList", 0, "FurnaceSend", "RequireGetActInfoList", ""},
    {"ev_FurnaceSend_RequireGetProcessReward", 1, "FurnaceSend", "RequireGetProcessReward", "rewardId:int"},
    {"ev_IcewarSend_RequireGetActInfo", 0, "IcewarSend", "RequireGetActInfo", ""},
    {"ev_IcewarSend_claim_stage_list", 2, "IcewarSend", "RequireGetStageAward", ""},
    {"ev_ItTakesTwoSend_RequireActListInfo", 0, "ItTakesTwoSend", "RequireActListInfo", ""},
    {"ev_ItTakesTwoSend_RequireGetProcessReward", 1, "ItTakesTwoSend", "RequireGetProcessReward", "actId:int,rewardId:int"},
    {"ev_ItTakesTwoSend_RequireGetTaskReward", 1, "ItTakesTwoSend", "RequireGetTaskReward", "actId:int"},
    {"ev_LimitedliftSend_RequireQueryAct", 0, "LimitedliftSend", "RequireQueryAct", "actId:int"},
    {"ev_LimitedliftSend_RequireRewardCoupon", 1, "LimitedliftSend", "RequireRewardCoupon", "actId:int"},
    {"ev_LinkageactSend_RequireGetNodeReward", 1, "LinkageactSend", "RequireGetNodeReward", "actId:int,nodeId:int"},
    {"ev_LinkageactSend_RequireLoadAct", 0, "LinkageactSend", "RequireLoadAct", ""},
    {"ev_LivelyActSend_RequireGetCrossLivelyActInfo", 0, "LivelyActSend", "RequireGetCrossLivelyActInfo", ""},
    {"ev_LivelyActSend_claim_cross_list", 2, "LivelyActSend", "RequireGetCrossPlayerReward", ""},
    {"ev_LuckydrawSend_RequireQueryAll", 0, "LuckydrawSend", "RequireQueryAll", ""},
    {"ev_LuckydrawSend_RequireRewardActiveCoin", 1, "LuckydrawSend", "RequireRewardActiveCoin", "actId:int,coinId:int"},
    {"ev_LuckydrawSend_RequireRewardChangeCoin", 1, "LuckydrawSend", "RequireRewardChangeCoin", "actId:int"},
    {"ev_LuckydrawnewSend_RequireQueryAll", 0, "LuckydrawnewSend", "RequireQueryAll", ""},
    {"ev_LuckydrawnewSend_RequireRewardActiveCoin", 1, "LuckydrawnewSend", "RequireRewardActiveCoin", "actId:int,coinId:int"},
    {"ev_LuckydrawnewSend_RequireRewardChangeCoin", 1, "LuckydrawnewSend", "RequireRewardChangeCoin", "actId:int"},
    {"ev_LuckydrawsevenSend_RequireAllReward", 1, "LuckydrawsevenSend", "RequireAllReward", "actId:int"},
    {"ev_LuckydrawsevenSend_RequireQueryAll", 0, "LuckydrawsevenSend", "RequireQueryAll", ""},
    {"ev_LuckygoldeneggSend_RequireQueryAct", 0, "LuckygoldeneggSend", "RequireQueryAct", "actId:int"},
    {"ev_LuckygoldeneggSend_RequireQueryTask", 0, "LuckygoldeneggSend", "RequireQueryTask", "actId:int"},
    {"ev_LuckygoldeneggSend_claim_list", 2, "LuckygoldeneggSend", "RequireGetTaskReward", ""},
    {"ev_MonopolySend_RequireGetActDto", 0, "MonopolySend", "RequireGetActDto", "actId:int"},
    {"ev_MonopolySend_RequireRewardTask", 1, "MonopolySend", "RequireRewardTask", "actId:int,taskId:int"},
    {"ev_NewChargeActSend_RequireActInfo", 0, "NewChargeActSend", "RequireActInfo", ""},
    {"ev_NewChargeActSend_claim_list", 2, "NewChargeActSend", "RequireReceiveReward", ""},
    {"ev_NewgeneraltrialSend_RequireGetInfo", 0, "NewgeneraltrialSend", "RequireGetInfo", ""},
    {"ev_NewgeneraltrialSend_RequireGetUnionGeneralTrial", 0, "NewgeneraltrialSend", "RequireGetUnionGeneralTrial", "actId:int"},
    {"ev_NewgeneraltrialSend_claim_list", 2, "NewgeneraltrialSend", "RequireReward", "actId:int"},
    {"ev_NewpassSend_RequireGetAllActInfo", 0, "NewpassSend", "RequireGetAllActInfo", ""},
    {"ev_NewpassSend_RequireReceiveCycleReward", 1, "NewpassSend", "RequireReceiveCycleReward", "actId:int"},
    {"ev_OverlordwarSend_RequireWorship", 1, "OverlordwarSend", "RequireWorship", "type:int,zoneBaseId:int"},
    {"ev_PenaltyshootoutSend_RequireDailyActiveReward", 1, "PenaltyshootoutSend", "RequireDailyActiveReward", "actId:int,rewardId:int"},
    {"ev_PenaltyshootoutSend_RequireDailyLoginReward", 1, "PenaltyshootoutSend", "RequireDailyLoginReward", "actId:int"},
    {"ev_PenaltyshootoutSend_RequireGetNodeReward", 1, "PenaltyshootoutSend", "RequireGetNodeReward", "actId:int,rewardId:int"},
    {"ev_PenaltyshootoutSend_RequireQuery", 0, "PenaltyshootoutSend", "RequireQuery", ""},
    {"ev_PointerDialSend_RequireGetActInfo", 0, "PointerDialSend", "RequireGetActInfo", "actId:int"},
    {"ev_PointerDialSend_claim_list", 2, "PointerDialSend", "RequireCumulativeReward", ""},
    {"ev_PotionsortSend_RequireActiveReward", 1, "PotionsortSend", "RequireActiveReward", "actId:int,id:int"},
    {"ev_PotionsortSend_RequireFreeReward", 1, "PotionsortSend", "RequireFreeReward", "actId:int,id:int"},
    {"ev_PotionsortSend_RequirePassReward", 1, "PotionsortSend", "RequirePassReward", "actId:int,id:int"},
    {"ev_PotionsortSend_RequirePotionSortInfo", 0, "PotionsortSend", "RequirePotionSortInfo", "actId:int"},
    {"ev_RedpacketrainSend_RequireGetActInfo", 0, "RedpacketrainSend", "RequireGetActInfo", ""},
    {"ev_RedpacketrainSend_RequireReceiveRedPacket", 1, "RedpacketrainSend", "RequireReceiveRedPacket", "actId:int,timeId:int,type:int"},
    {"ev_SaleactSend_RequireGetBoxReward", 1, "SaleactSend", "RequireGetBoxReward", "actId:int"},
    {"ev_SaleactSend_RequireGetPlayerSaleActInfo", 0, "SaleactSend", "RequireGetPlayerSaleActInfo", ""},
    {"ev_SeasonwarSend_RequireReceiveCityResource", 1, "SeasonwarSend", "RequireReceiveCityResource", ""},
    {"ev_SecretTreasureSend_RequireDailyGetMap", 1, "SecretTreasureSend", "RequireDailyGetMap", "actId:int,baseId:int"},
    {"ev_SecretTreasureSend_RequireReceiveProgressReward", 1, "SecretTreasureSend", "RequireReceiveProgressReward", "actId:int,baseId:int"},
    {"ev_SecretTreasureSend_RequireShowInfo", 0, "SecretTreasureSend", "RequireShowInfo", ""},
    {"ev_ShakeSend_RequireGetPlayerActInfo", 0, "ShakeSend", "RequireGetPlayerActInfo", "actId:int"},
    {"ev_ShakeSend_RequireQualityBox", 1, "ShakeSend", "RequireQualityBox", "actId:int"},
    {"ev_ShakeSend_RequireReceiveAllBingo", 1, "ShakeSend", "RequireReceiveAllBingo", "actId:int,count:int"},
    {"ev_ShakeSend_RequireReceiveShake", 1, "ShakeSend", "RequireReceiveShake", "actId:int"},
    {"ev_SmartcontestSend_RequireGetActInfo", 0, "SmartcontestSend", "RequireGetActInfo", ""},
    {"ev_SmartcontestSend_RequireReceiveGoalReward", 1, "SmartcontestSend", "RequireReceiveGoalReward", "actId:int,goalId:int"},
    {"ev_TasktrialSend_RequireGetOneKeyTaskReward", 1, "TasktrialSend", "RequireGetOneKeyTaskReward", "actId:int"},
    {"ev_TasktrialSend_RequireGetPlayerActSimpleInfo", 0, "TasktrialSend", "RequireGetPlayerActSimpleInfo", ""},
    {"ev_ThesummitSend_QueryGlobalRewardServerWin", 0, "ThesummitSend", "QueryGlobalRewardServerWin", ""},
    {"ev_ThesummitSend_QueryRewardServerWin", 0, "ThesummitSend", "QueryRewardServerWin", ""},
    {"ev_ThesummitSend_RequireQueryAct", 0, "ThesummitSend", "RequireQueryAct", ""},
    {"ev_ThesummitSend_RequireQueryPlayerAct", 0, "ThesummitSend", "RequireQueryPlayerAct", ""},
    {"ev_ThesummitSend_claim_list", 2, "ThesummitSend", "RequireWinNumReward", ""},
    {"ev_TimeLimitSend_RequireGetPlayerActInfo", 0, "TimeLimitSend", "RequireGetPlayerActInfo", ""},
    {"ev_TimeLimitSend_RequireGetScoreReward", 1, "TimeLimitSend", "RequireGetScoreReward", "actId:int,id:int"},
    {"ev_TreasureSend_RequireGetInfo", 0, "TreasureSend", "RequireGetInfo", ""},
    {"ev_TreasureSend_RequireGetTreasureSuitProgressReward", 1, "TreasureSend", "RequireGetTreasureSuitProgressReward", "rewardId:int"},
    {"ev_TreasureactSend_RequireGetActDto", 0, "TreasureactSend", "RequireGetActDto", "actId:int"},
    {"ev_TreasureactSend_RequireReceiveReward", 1, "TreasureactSend", "RequireReceiveReward", "id:int"},
    {"ev_TreasurecaveSend_RequireGetOutCrystal", 1, "TreasurecaveSend", "RequireGetOutCrystal", ""},
    {"ev_TreasurecaveSend_RequireGetTreasureCaveInfo", 0, "TreasurecaveSend", "RequireGetTreasureCaveInfo", ""},
    {"ev_TurntableSend_RequireGetActInfo", 0, "TurntableSend", "RequireGetActInfo", ""},
    {"ev_TurntableSend_RequireReceiveActiveCoin", 1, "TurntableSend", "RequireReceiveActiveCoin", "coinBaseId:int"},
    {"ev_TurntableSend_RequireReceiveTreasure", 1, "TurntableSend", "RequireReceiveTreasure", "treasureBaseId:int"},
    {"ev_UltimateprizeSend_RequireGetActInfo", 0, "UltimateprizeSend", "RequireGetActInfo", ""},
    {"ev_UltimateprizeSend_RequireGetPlayerActInfo", 0, "UltimateprizeSend", "RequireGetPlayerActInfo", "actId:int"},
    {"ev_UltimateprizeSend_RequireReceiveFreeReward", 1, "UltimateprizeSend", "RequireReceiveFreeReward", "actId:int,freeRewardId:int"},
    {"ev_UnionfestivalchallengeSend_RequireQueryAct", 0, "UnionfestivalchallengeSend", "RequireQueryAct", "actId:int"},
    {"ev_UnionfestivalchallengeSend_RequireReceiveAllReward", 1, "UnionfestivalchallengeSend", "RequireReceiveAllReward", "actId:int"},
    {"ev_UniontreasureSend_RequireUnionTreasureInfo", 0, "UniontreasureSend", "RequireUnionTreasureInfo", ""},
    {"ev_UniontreasureSend_claim_list", 2, "UniontreasureSend", "RequireReceivePersonalReward", "actId:int"},
    {"ev_UnlimitedplaySend_RequireQuery", 0, "UnlimitedplaySend", "RequireQuery", "actId:int,onlyQuiry:bool"},
    {"ev_UnlimitedplaySend_RequireReward", 1, "UnlimitedplaySend", "RequireReward", "giftId:int"},
    {"ev_VipgiftSend_RequireFreeVipGiftReward", 1, "VipgiftSend", "RequireFreeVipGiftReward", "giftId:int"},
    {"ev_VipgiftSend_RequireVipGiftInfo", 0, "VipgiftSend", "RequireVipGiftInfo", ""},
    {"ev_WorldCupGuessingSend_ReceiveDailyReward", 1, "WorldCupGuessingSend", "ReceiveDailyReward", "rewardId:int"},
    {"ev_WorldCupGuessingSend_ReceiveLoginReward", 1, "WorldCupGuessingSend", "ReceiveLoginReward", ""},
    {"ev_WorldCupGuessingSend_RequireGetActDto", 0, "WorldCupGuessingSend", "RequireGetActDto", "actId:int"},
    {"ev_abyss_action", 4, "AbyssSend/SeasonabyssSend", "RequireTeamAttack", "mode:string,teamId:string,waitMin:int,troopType:int,armyCap:int,excludeHeroes:string"},
    {"ev_abyss_query", 3, "AbyssSend/SeasonabyssSend", "RequireGetAbyssInfo", ""},
};
static const AntRequireDef *ant_require_def(NSString *endpoint) {
    if (![endpoint isKindOfClass:[NSString class]]) return NULL;
    for (unsigned i = 0;
         i < sizeof(kRequireEndpoints)/sizeof(kRequireEndpoints[0]); i++)
        if ([endpoint isEqualToString:NSSTR(kRequireEndpoints[i].id)])
            return &kRequireEndpoints[i];
    return NULL;
}
// Snippet rieng claim_list/composite/abyss (traversal PC, chi gui muc
// claimable doc tu Data, khong gui mu khi known=0). A = args table.
static NSString *ant_require_custom_snippet(NSString *endpoint) {
    if ([endpoint isEqualToString:@"ev_BingoflipSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not BingoflipSend or not BingoflipSend.RequireGetTaskReward then retur"
        @"n 'REQUIRE ok=false sent=0 known=0' end if type(BingoFlipData)=='table' then for _,v in pairs(BingoFlipData) d"
        @"o if type(v)=='table' and type(v.taskList)=='table' then known=1 for _,t in pairs(v.taskList) do if type(t)=='"
        @"table' and tonumber(t.state)==1 and t.taskId then send(BingoflipSend.RequireGetTaskReward,{taskId=t.taskId}) e"
        @"nd end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_BingopartySend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not BingopartySend or not BingopartySend.RequireRewardTask then return"
        @" 'REQUIRE ok=false sent=0 known=0' end if type(BingoPartyData)=='table' then for _,v in pairs(BingoPartyData) "
        @"do if type(v)=='table' and type(v.taskList)=='table' then known=1 for _,t in pairs(v.taskList) do if type(t)=="
        @"'table' and tonumber(t.state)==1 and t.taskId then send(BingopartySend.RequireRewardTask,{taskId=t.taskId,targ"
        @"etSn=t.targetSn or 0}) end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_LuckygoldeneggSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not LuckygoldeneggSend or not LuckygoldeneggSend.RequireGetTaskReward "
        @"then return 'REQUIRE ok=false sent=0 known=0' end if type(LuckyGoldenEggData)=='table' then for _,v in pairs(L"
        @"uckyGoldenEggData) do if type(v)=='table' and type(v.taskList)=='table' then known=1 for _,t in pairs(v.taskLi"
        @"st) do if type(t)=='table' and tonumber(t.state)==1 and t.taskId then send(LuckygoldeneggSend.RequireGetTaskRe"
        @"ward,{taskId=t.taskId}) end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_PointerDialSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not PointerDialSend or not PointerDialSend.RequireCumulativeReward the"
        @"n return 'REQUIRE ok=false sent=0 known=0' end if type(PointerDialData)=='table' then for _,v in pairs(Pointer"
        @"DialData) do if type(v)=='table' and type(v.rewardList)=='table' then known=1 for _,rw in pairs(v.rewardList) "
        @"do if type(rw)=='table' and tonumber(rw.state)==1 and rw.id then send(PointerDialSend.RequireCumulativeReward,"
        @"{rewardId=rw.id}) end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_ChargeActSend_claim_list_Personals"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not ChargeActSend or not ChargeActSend.RequireGetPersonalTaskReward th"
        @"en return 'REQUIRE ok=false sent=0 known=0' end local d=RechargeConsumeData local vos=type(d)=='table' and d.P"
        @"ersonals or nil if type(vos)=='table' then local fin=(TaskStatus and TaskStatus.FINISHED) or 3 local nact=0 fo"
        @"r i=1,#vos do local vo=vos[i] if type(vo)=='table' then nact=nact+1 if type(vo.taskDtos)=='table' then for j=1"
        @",#vo.taskDtos do local dto=vo.taskDtos[j] if type(dto)=='table' and dto.taskStatus==fin and tonumber(dto.taskI"
        @"d) then send(ChargeActSend.RequireGetPersonalTaskReward,{taskId=dto.taskId}) end end end end end if nact>0 the"
        @"n known=1 end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_ChargeActSend_claim_list_Servers"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not ChargeActSend or not ChargeActSend.RequireGetServerTaskReward then"
        @" return 'REQUIRE ok=false sent=0 known=0' end local d=RechargeConsumeData local vos=type(d)=='table' and d.Ser"
        @"vers or nil if type(vos)=='table' then local fin=(TaskStatus and TaskStatus.FINISHED) or 3 local nact=0 for i="
        @"1,#vos do local vo=vos[i] if type(vo)=='table' then nact=nact+1 if type(vo.taskDtos)=='table' then for j=1,#vo"
        @".taskDtos do local dto=vo.taskDtos[j] if type(dto)=='table' and dto.taskStatus==fin and tonumber(dto.taskId) t"
        @"hen send(ChargeActSend.RequireGetServerTaskReward,{taskId=dto.taskId}) end end end end end if nact>0 then know"
        @"n=1 end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_ChristmasboxSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not ChristmasboxSend then return 'REQUIRE ok=false sent=0 known=0' end"
        @" local aid=tonumber(A.actId) or 0 local dto=ChristmasBoxData and ChristmasBoxData.actDtoDic and (ChristmasBoxD"
        @"ata.actDtoDic[aid] or ChristmasBoxData.actDtoDic[tostring(aid)]) if dto then known=1 local readDic=dto.readRew"
        @"ardDic or {} for _,b in pairs(dto.boxDtoList or {}) do if type(b)=='table' then local bid=tonumber(b.boxId) or"
        @" 0 local lo=BaseDataManager and BaseDataManager.instance and BaseDataManager.instance:getBaseDataLO('Christmas"
        @"Box',bid) local giftId=(lo and tonumber(lo.giftId)) or -1 local hasAny=0 for _,st in pairs(b.rewardStates or {"
        @"}) do local sv=tonumber(st.state) or 0 if sv==1 or sv==2 then hasAny=1 end end if giftId==0 and hasAny==0 then"
        @" send(ChristmasboxSend.RequireOpenFreeBox,{actId=aid,boxId=bid}) end for _,st in pairs(b.rewardStates or {}) d"
        @"o if tonumber(st.state)==1 and st.id then send(ChristmasboxSend.RequireReceiveReward,{actId=aid,rewardId=st.id"
        @"}) end end if lo and lo.readRewardStr~=nil and readDic[bid]==nil then send(ChristmasboxSend.RequireReceiveRead"
        @"Reward,{actId=aid,boxId=bid}) end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_DailyChargeSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not DailyChargeSend or not DailyChargeSend.RequireReward then return '"
        @"REQUIRE ok=false sent=0 known=0' end local aid=tonumber(A.actId) or 0 if DailyChargeData and DailyChargeData.I"
        @"nitData then pcall(function() DailyChargeData:InitData() end) end for _,d in ipairs({DailyChargeFiveDaysData,D"
        @"ailyChargeFiveDaysNewData,DailyChargeSevenDaysData}) do if type(d)=='table' and type(d.DailyRechargeDto)=='tab"
        @"le' and type(d.DailyRechargeRewardConfigs)=='table' then for _,cell in pairs(d.DailyRechargeRewardConfigs) do "
        @"if type(cell)=='table' and tonumber(cell.id) and (aid<=0 or tonumber(cell.actId)==aid) then known=1 local ok1,"
        @"rec=pcall(function() return d:IsRecieved(cell.id) end) local ok2,lock=pcall(function() return d:IsLock(cell.da"
        @"y) end) local ok3,can=pcall(function() return d:CanRecieve(cell.diamond,cell.day) end) if ok1 and ok2 and ok3 "
        @"and not rec and not lock and can then send(DailyChargeSend.RequireReward,{actId=cell.actId,id=cell.id}) end en"
        @"d end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_EscorttrainSend_claim_arrived_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not EscorttrainSend or not EscorttrainSend.RequireReceiveTrainReward t"
        @"hen return 'REQUIRE ok=false sent=0 known=0' end local aid=tonumber(A.actId) or 0 local td=TrainActivityData i"
        @"f aid<=0 and td and type(td.curActivityQuery)=='table' then for k in pairs(td.curActivityQuery) do if tonumber"
        @"(k) and tonumber(k)>0 then aid=tonumber(k) break end end end local q=td and td.curActivityQuery and td.curActi"
        @"vityQuery[aid] local now=(ServerTimeManager and ServerTimeManager.instance and tonumber(ServerTimeManager.inst"
        @"ance.curTime)) or 0 if q and aid>0 and now>0 then known=1 for _,tr in pairs(q.personalTrainList or {}) do if t"
        @"ype(tr)=='table' and tr.id then local et=tonumber(tr.endTime) or 0 if et>0 and et<=now then send(EscorttrainSe"
        @"nd.RequireReceiveTrainReward,aid,tostring(tr.id):gsub('%.0+$','')) end end end end return 'REQUIRE ok=true sen"
        @"t='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_ExpeditionactivitySend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not ExpeditionactivitySend then return 'REQUIRE ok=false sent=0 known="
        @"0' end local d=ExpeditionData if d then local pd=d.PlayerIntegralData or {} local ti=tonumber(pd.taskIntegral)"
        @" or 0 if d.HasPersonalTaskReward then known=1 local okP,hasP=pcall(d.HasPersonalTaskReward,d) if okP and hasP "
        @"then for _,st in pairs(pd.stageDtos or {}) do if type(st)=='table' and st.type then send(ExpeditionactivitySen"
        @"d.RequireReceivePlayerStageIntegralReward,{type=st.type,openUI=false}) end end end end if d.HasScoreTaskReward"
        @" then known=1 local okS,hasS=pcall(d.HasScoreTaskReward,d) if okS and hasS then local dic=BaseDataManager and "
        @"BaseDataManager.instance and BaseDataManager.instance._allDataDic local cfg=dic and dic['ExpeditionTaskIntegra"
        @"lReward'] or {} local rec={} for _,rid in pairs(pd.taskReceivedIdSet or {}) do rec[tonumber(rid) or 0]=true en"
        @"d for _,row in pairs(cfg) do if type(row)=='table' and row.id and not rec[tonumber(row.id) or 0] then local ne"
        @"ed=tonumber(row.integral or row.score or 0) or 0 if need>0 and ti>=need then send(ExpeditionactivitySend.Requi"
        @"reReceivePlayerTaskIntegralReward,{rewardId=row.id,openUI=false}) end end end end end if d.CheckRankActHasRewa"
        @"rd then known=1 local okR,hasR=pcall(d.CheckRankActHasReward,d) if okR and hasR then send(ExpeditionactivitySe"
        @"nd.RequireReceiveServerRankReward) end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_FixChargeRewardSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not FixChargeRewardSend or not FixChargeRewardSend.RequireReceiveRewar"
        @"d then return 'REQUIRE ok=false sent=0 known=0' end local d=FixedRechargeData local dtos=type(d)=='table' and "
        @"d.FixChargeRewardInfoDtos or nil if type(dtos)=='table' then for i=1,#dtos do local dto=dtos[i] if type(dto)=="
        @"'table' and dto.actId and type(dto.rewardInfoMap)=='table' then local ok,recs=pcall(function() return BaseData"
        @"Manager.instance:getBaseDataByAttr('FixChargeReward',{actId=dto.actId}) end) if ok and recs then local len=ton"
        @"umber(recs.length) or 0 for j=0,len-1 do local item=nil local ok2,v=pcall(function() return recs:getItem(j) en"
        @"d) if ok2 then item=v else item=recs[j] end if item and tonumber(item.id) then known=1 local info=dto.rewardIn"
        @"foMap[tostring(item.id)] if type(info)=='table' then local left=math.min((tonumber(info.chargeCount) or 0)-(to"
        @"number(info.receiveCount) or 0),(tonumber(item.receiveCount) or 0)-(tonumber(info.receiveCount) or 0)) for _=1"
        @",left do send(FixChargeRewardSend.RequireReceiveReward,{index=item.id}) end end end end end end end end return"
        @" 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_IcewarSend_claim_stage_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not IcewarSend or not IcewarSend.RequireGetStageAward then return 'REQ"
        @"UIRE ok=false sent=0 known=0' end local d=IceWarData local pd=d and d.playerDto or nil if pd then known=1 loca"
        @"l sc=tonumber(pd.score) or 0 local hasR=false if d.UpdateStageAwardRedNode then local okR,v=pcall(d.UpdateStag"
        @"eAwardRedNode,d) if okR and v then hasR=true end end if hasR then local rec={} for _,x in pairs(pd.stepRewardI"
        @"dSet or {}) do rec[tonumber(x) or 0]=true end local dic=BaseDataManager and BaseDataManager.instance and BaseD"
        @"ataManager.instance._allDataDic local cfg=dic and (dic['IceWarStageReward'] or dic['IceWarStepReward']) or {} "
        @"for _,row in pairs(cfg) do if type(row)=='table' and row.id and not rec[tonumber(row.id) or 0] then local need"
        @"=tonumber(row.score or row.needScore or 0) or 0 if need>0 and sc>=need then send(IcewarSend.RequireGetStageAwa"
        @"rd,row.id) end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_LivelyActSend_claim_cross_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not LivelyActSend or not LivelyActSend.RequireGetCrossPlayerReward the"
        @"n return 'REQUIRE ok=false sent=0 known=0' end local lst=AllianceActiveData and AllianceActiveData.CrossLively"
        @"ActDtos or nil if type(lst)=='table' then known=1 local dic=BaseDataManager and BaseDataManager.instance and B"
        @"aseDataManager.instance._allDataDic local srTbl=(dic and dic['LivelyActScoreReward']) or {} for _,d in pairs(l"
        @"st) do if type(d)=='table' and d.id then local bid=tonumber(d.actBaseId or d.baseId) or tonumber(tostring(d.id"
        @"):match('^(%d+)')) or 0 if bid>0 then local sc=tonumber(d.score or d.selfScore) or 0 local clv=tonumber(d.cast"
        @"leLevel) or 37 local got={} if type(d.rewardIds)=='table' then for _,rid in pairs(d.rewardIds) do got[tonumber"
        @"(rid) or 0]=true end end for _,r in pairs(srTbl) do if type(r)=='table' and (tonumber(r.actId) or tonumber(r.l"
        @"ivelyActId) or 0)==bid then local lvMin=tonumber(r.minLevel or r.castleLevelMin or 0) or 0 local lvMax=tonumbe"
        @"r(r.maxLevel or r.castleLevelMax or 999) or 999 if clv>=lvMin and clv<=lvMax then local req=tonumber(r.score o"
        @"r r.needScore or 0) or 0 local rid=tonumber(r.id or r.rewardId or 0) or 0 if req>0 and sc>=req and rid>0 and n"
        @"ot got[rid] then send(LivelyActSend.RequireGetCrossPlayerReward,{id=tostring(d.id),rewardId=rid}) end end end "
        @"end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_NewChargeActSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not NewChargeActSend or not NewChargeActSend.RequireReceiveReward then"
        @" return 'REQUIRE ok=false sent=0 known=0' end local vos=NewChargeActData and NewChargeActData.actDtoList or ni"
        @"l if type(vos)=='table' then local fin=(TaskStatus and TaskStatus.FINISHED) or 3 local nact=0 for i=1,#vos do "
        @"local vo=vos[i] if type(vo)=='table' then nact=nact+1 if type(vo.taskDtos)=='table' then for j=1,#vo.taskDtos "
        @"do local dto=vo.taskDtos[j] if type(dto)=='table' and dto.taskStatus==fin and tonumber(dto.taskId) then send(N"
        @"ewChargeActSend.RequireReceiveReward,dto.taskId) end end end end end if nact>0 then known=1 end end return 'RE"
        @"QUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_NewgeneraltrialSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not NewgeneraltrialSend then return 'REQUIRE ok=false sent=0 known=0' "
        @"end local aid=tonumber(A.actId) or 0 local gd=GeneralTrialActData if gd then if aid<=0 and gd.GetCurActId then"
        @" local ok,ca=pcall(function() return gd:GetCurActId() end) if ok and tonumber(ca) then aid=tonumber(ca) end en"
        @"d local dto=gd.GetPersonActDto and gd:GetPersonActDto(aid) or (gd.personActDtoMap and gd.personActDtoMap[aid])"
        @" if dto then known=1 if NewgeneraltrialSend.RequireReward then local diff=tonumber(dto.difficulty) or 0 local "
        @"curLv=tonumber(dto.trialLevel) or 0 if diff>0 and curLv>0 and gd.GetRewardLoArr then local ok,rarr=pcall(funct"
        @"ion() return gd:GetRewardLoArr(aid,diff) end) if ok and type(rarr)=='table' then local seen={} local function "
        @"try_lo(lo) if type(lo)~='table' then return end local rid=tonumber(lo.id) or 0 local needLv=tonumber(lo.trialL"
        @"evel) or 0 if rid<=0 or seen[rid] or needLv>curLv then return end seen[rid]=true local got=false if gd.IsGotPe"
        @"rsonReward then local ok2,g=pcall(function() return gd:IsGotPersonReward(aid,rid) end) if ok2 and g then got=t"
        @"rue end end if not got then send(NewgeneraltrialSend.RequireReward,{id=rid}) end end local len=(rarr.GetLength"
        @" and rarr:GetLength()) or (rarr.__otherInfo and rarr.__otherInfo.length) or 0 if len>0 and rarr.getItem then f"
        @"or i=0,len-1 do local ok3,lo=pcall(function() return rarr:getItem(i) end) if ok3 then try_lo(lo) end end elsei"
        @"f type(rarr.__attributes)=='table' then for _,lo in pairs(rarr.__attributes) do try_lo(lo) end else for _,lo i"
        @"n pairs(rarr) do try_lo(lo) end end end end end end local udto=gd.GetUnionActDto and gd:GetUnionActDto(aid) or"
        @" (gd.unionActDtoMap and gd.unionActDtoMap[aid]) if udto then known=1 if NewgeneraltrialSend.RequireRecUnionCha"
        @"llengeReward and type(udto.canChallengeRewardIdSet)=='table' then local gotMap={} if type(udto.challengeReward"
        @"IdSet)=='table' then for k,v in pairs(udto.challengeRewardIdSet) do if type(v)=='number' and v>0 then gotMap[v"
        @"]=true elseif v==true and tonumber(k) then gotMap[tonumber(k)]=true end end end local sentU={} for k,v in pair"
        @"s(udto.canChallengeRewardIdSet) do local ucid=(type(v)=='number' and v>0) and v or ((v==true and tonumber(k)) "
        @"and tonumber(k) or 0) if ucid>0 and not gotMap[ucid] and not sentU[ucid] then sentU[ucid]=true send(Newgeneral"
        @"trialSend.RequireRecUnionChallengeReward,{actId=aid,unionChallengeId=ucid}) end end end end end return 'REQUIR"
        @"E ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_ThesummitSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not ThesummitSend then return 'REQUIRE ok=false sent=0 known=0' end lo"
        @"cal d=PeakCompetitionData if d and d.PlayerTheSummitActDto then known=1 local pd=d.PlayerTheSummitActDto if d."
        @"CheckWinNumReward and ThesummitSend.RequireWinNumReward then local okW,canW=pcall(d.CheckWinNumReward,d) if ok"
        @"W and canW then local clv=tonumber(pd.castleLevel) or 38 local ary=BaseDataManager and BaseDataManager.instanc"
        @"e and BaseDataManager.instance:getBaseDataLOAry('TheSummitWinNumReward') if ary then local n=tonumber(ary.leng"
        @"th) or #ary for i=1,n do local tpl=(ary.GetItem and ary:GetItem(i-1)) or ary[i] if type(tpl)=='table' and clv>"
        @"=(tonumber(tpl.minCastleLevel) or 0) and clv<=(tonumber(tpl.maxCastleLevel) or 999) then local okSt,st=pcall(d"
        @".CheckStageRewardState,d,tpl) if okSt and st==1 and tpl.id then send(ThesummitSend.RequireWinNumReward,{reward"
        @"Id=tpl.id}) end end end end end end if d.CheckCanFetchServerChampionReward and ThesummitSend.RewardServerWin t"
        @"hen local okC,canC=pcall(d.CheckCanFetchServerChampionReward,d) if okC and canC then send(ThesummitSend.Reward"
        @"ServerWin) end end if d.CheckCanFetchGlobalServerChampionReward and ThesummitSend.GlobalRewardServerWin then l"
        @"ocal okG,canG=pcall(d.CheckCanFetchGlobalServerChampionReward,d) if okG and canG then send(ThesummitSend.Globa"
        @"lRewardServerWin) end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_UniontreasureSend_claim_list"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end if not UniontreasureSend then return 'REQUIRE ok=false sent=0 known=0' en"
        @"d local aid=tonumber(A.actId) or 0 local d=UnionTreasureActData if type(d)=='table' then if aid<=0 then for _,"
        @"v in pairs(d) do if type(v)=='table' and tonumber(v.actId) then aid=tonumber(v.actId) break end end end if aid"
        @">0 then if UniontreasureSend.RequireReceivePersonalReward then for _,v in pairs(d) do if type(v)=='table' and "
        @"type(v.personalRewards)=='table' then known=1 for _,r in pairs(v.personalRewards) do if type(r)=='table' and t"
        @"onumber(r.state)==1 and r.id then send(UniontreasureSend.RequireReceivePersonalReward,{actId=aid,rewardId=r.id"
        @"}) end end end end end if UniontreasureSend.RequireReceiveBoxReward then for _,v in pairs(d) do if type(v)=='t"
        @"able' and type(v.boxRewards)=='table' then known=1 for _,r in pairs(v.boxRewards) do if type(r)=='table' and t"
        @"onumber(r.state)==1 and r.id then send(UniontreasureSend.RequireReceiveBoxReward,{actId=aid,boxId=r.id}) end e"
        @"nd end end end end end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_DailyCharge_query"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end local aid=tonumber(A.actId) or 0 if DailyChargeData and DailyChargeData.R"
        @"equestAllData then local ok=pcall(function() DailyChargeData:RequestAllData() end) if ok then sent=1 known=1 e"
        @"nd elseif DailyChargeSend and DailyChargeSend.RequireDailyChargeInfo then send(DailyChargeSend.RequireDailyCha"
        @"rgeInfo,aid) known=1 end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_abyss_query"])
        return
        @"local sent=0 local known=0 local function send(fn,...) if sent>=50 or not fn then return end local ok=pcall(fn"
        @",...) if ok then sent=sent+1 end end local isSeason=0 if MapData and MapData.IsSeasonMap then local ok,s=pcall"
        @"(function() return MapData:IsSeasonMap() end) if ok and s then isSeason=1 end end local snd=(isSeason==1) and "
        @"SeasonabyssSend or AbyssSend if snd and snd.RequireGetAbyssInfo then send(snd.RequireGetAbyssInfo) known=1 end"
        @" if WarlistSend and WarlistSend.RequireGetAttackList then send(WarlistSend.RequireGetAttackList) end if Armyte"
        @"mpSend and ArmytempSend.RequireGetPlayerArmyTempInfo and (not ArmyTempData or not ArmyTempData.hasRequest) the"
        @"n send(ArmytempSend.RequireGetPlayerArmyTempInfo) end return 'REQUIRE ok=true sent='..sent..' known='..known";
    if ([endpoint isEqualToString:@"ev_abyss_action"])
        return
        @"local mode=tostring(A.mode or 'initiate') local teamId=tostring(A.teamId or '') local waitMin=math.max(1,math."
        @"min(60,tonumber(A.waitMin) or 5)) local skipRank=0 local heroCap=0 local troopCap=0 local troopType=math.max(0"
        @",math.min(4,tonumber(A.troopType) or 0)) local armyCapParam=math.max(0,tonumber(A.armyCap) or 0) local exclStr"
        @"=tostring(A.excludeHeroes or '') local joinLimit=0 if mode=='join' and UnionData and type(UnionData.WarListDto"
        @")=='table' then for _,t in pairs(UnionData.WarListDto) do if type(t)=='table' and tostring(t.teamId):gsub('%.0"
        @"+$','')==teamId then local ad=type(t.attackDto)=='table' and t.attackDto or {} local scope,launch=0,0 if type("
        @"ad.warArmyDtos)=='table' then for _,wa in pairs(ad.warArmyDtos) do if type(wa)=='table' and type(wa.warFighter"
        @"Dtos)=='table' then for _,wf in pairs(wa.warFighterDtos) do local c=tonumber(wf.fighterCount) or 0 scope=scope"
        @"+c if tostring(wa.playerId)==tostring(ad.playerId) then launch=launch+c end end end end end local limit=(tonum"
        @"ber(ad.warHallCap) or 0)+launch if limit>scope then joinLimit=limit-scope end break end end end if mode=='init"
        @"iate' then local um=UnionMassData local dto=um and um.AbyssDto or nil local now=(ServerTimeManager and ServerT"
        @"imeManager.instance and tonumber(ServerTimeManager.instance.curTime)) or 0 if dto and now>0 and tonumber(dto.e"
        @"ndTime) and (tonumber(dto.endTime)-now)/1000<=waitMin*60+120 then return 'REQUIRE ok=true sent=0 known=1 heroe"
        @"s='..exclStr..' err=remain' end end local isSeason = 0 if MapData and MapData.IsSeasonMap then local ok, s = p"
        @"call(function() return MapData:IsSeasonMap() end) if ok and s then isSeason = 1 end end local snd = (isSeason "
        @"== 1) and SeasonabyssSend or AbyssSend if not snd then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclSt"
        @"r..' err=NO_SEND' end local excl = {} for h in string.gmatch(exclStr, '[^,]+') do excl[tonumber(h)] = true end"
        @" local freeMap = {} if CampData and type(CampData.FighterVoMap) == 'table' then   for k, v in pairs(CampData.F"
        @"ighterVoMap) do     if type(v) == 'table' then       local fid = tonumber(v.fighterId or k) or 0       local f"
        @"c = tonumber(v.freeCount) or 0       if fid > 0 and fc > 0 then freeMap[fid] = fc end     end   end end local "
        @"function extract_heros(hl)   local res = {} if not hl then return res end   local n = tonumber(hl.length or hl"
        @".Count or #hl) or 0   if n > 0 then     for i = 0, n - 1 do       local h = nil       if hl.GetItem then pcall"
        @"(function() h = hl:GetItem(i) end) end       if h == nil then h = hl[i + 1] end       if h == nil then h = hl["
        @"i] end       local hn = tonumber(h) if hn and hn > 0 then res[#res + 1] = hn end     end   else     for _, h i"
        @"n pairs(hl) do local hn = tonumber(h) if hn and hn > 0 then res[#res + 1] = hn end end   end   return res end "
        @"local cands = {} if ArmyTempData and type(ArmyTempData.armyTempDetail) == 'table' then   for _, pr in ipairs(A"
        @"rmyTempData.armyTempDetail) do     if type(pr) == 'table' then       local hs = extract_heros(pr.heros)       "
        @"local busy = false for _, h in ipairs(hs) do if excl[h] then busy = true end end       if not busy then       "
        @"  local armys = {}; local tot = 0; local score = 0         if type(pr.armys) == 'table' then           for fk,"
        @" cnt in pairs(pr.armys) do             local fid = tonumber(fk) or 0; local want = tonumber(cnt) or 0         "
        @"    if fid > 0 and want > 0 then               local avail = freeMap[fid] or 0               local take = (nex"
        @"t(freeMap) ~= nil) and math.min(want, avail) or want               if take > 0 then armys[tostring(fid)] = tak"
        @"e; tot = tot + take; score = score + take * (1 + (fid % 1000)) end             end           end         end  "
        @"       if tot > 0 then cands[#cands + 1] = {pos=tonumber(pr.pos) or 0, lineup=tonumber(pr.lineup) or 0, heros="
        @"hs, armys=armys, tot=tot, score=score + (#hs * 100000)} end       end     end   end end table.sort(cands, func"
        @"tion(a, b) if a.score ~= b.score then return a.score > b.score end return a.pos < b.pos end) local pick = cand"
        @"s[skipRank + 1] or cands[1] if not pick then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclStr..' err=N"
        @"O_TROOPS' end local trueCap = armyCapParam if trueCap <= 0 and MainData and MainData.GetArmyNumber then   loca"
        @"l ok, v = pcall(function() return MainData.GetArmyNumber() end)   if ok and tonumber(v) then trueCap = tonumbe"
        @"r(v) end   if trueCap > 0 and HeroData and HeroData.GetArmyCount      and HeroData.getHeroEntityByBaseId then "
        @"    local hn = #(pick.heros or {})     if heroCap > 0 then hn = math.min(hn, heroCap) end     for i = 1, hn do"
        @"       local ok2, ent = pcall(function() return HeroData:getHeroEntityByBaseId(pick.heros[i]) end)       if ok"
        @"2 and ent then         local ok3, add = pcall(function() return HeroData:GetArmyCount(ent) end)         if ok3"
        @" and tonumber(add) then trueCap = trueCap + tonumber(add) end       end     end   end end if mode == 'initiate"
        @"' and troopType >= 1 and troopType <= 4 then   local target = (troopCap > 0) and troopCap or ((trueCap > 0) an"
        @"d trueCap or pick.tot)   local src = {}   if next(freeMap) ~= nil then     for fid, fc in pairs(freeMap) do   "
        @"    if math.floor(fid / 1000) == troopType and fc > 0 then src[#src + 1] = {fid=fid, cnt=fc} end     end   els"
        @"e     for fidS, cnt in pairs(pick.armys) do       local fid = tonumber(fidS) or 0       if math.floor(fid / 10"
        @"00) == troopType and cnt > 0 then src[#src + 1] = {fid=fid, cnt=cnt} end     end   end   table.sort(src, funct"
        @"ion(a, b) return (a.fid % 1000) > (b.fid % 1000) end)   local armys = {}; local tot = 0   for _, e in ipairs(s"
        @"rc) do     if tot >= target then break end     local take = math.min(e.cnt, target - tot)     if take > 0 then"
        @" armys[tostring(e.fid)] = take; tot = tot + take end   end   if tot <= 0 then return 'REQUIRE ok=true sent=0 k"
        @"nown=1 heroes='..exclStr..' err=NO_TROOP_TYPE' end   pick.armys = armys; pick.tot = tot end if mode == 'join' "
        @"and next(freeMap) ~= nil then   local typeOrder = {[2]=0, [3]=1, [1]=2, [4]=3}   local src = {} local freeTot "
        @"= 0   for fid, fc in pairs(freeMap) do     if fid >= 1000 and fid < 5000 and fc > 0 then       src[#src + 1] ="
        @" {fid=fid, cnt=fc} freeTot = freeTot + fc     end   end   table.sort(src, function(a, b)     local la, lb = a."
        @"fid % 1000, b.fid % 1000     if la ~= lb then return la > lb end     return (typeOrder[math.floor(a.fid / 1000"
        @")] or 9) < (typeOrder[math.floor(b.fid / 1000)] or 9)   end)   local target = freeTot   if trueCap > 0 then ta"
        @"rget = math.min(target, trueCap)   elseif pick.tot and pick.tot > 0 then target = math.min(target, pick.tot) e"
        @"nd   if joinLimit > 0 then target = math.min(target, joinLimit) end   if troopCap > 0 then target = math.min(t"
        @"arget, troopCap) end   local armys = {}; local tot = 0   for _, e in ipairs(src) do     if tot >= target then "
        @"break end     local take = math.min(e.cnt, target - tot)     if take > 0 then armys[tostring(e.fid)] = take; t"
        @"ot = tot + take end   end   if tot > 0 then pick.armys = armys; pick.tot = tot end end if heroCap > 0 and pick"
        @".heros and #pick.heros > heroCap then   local hs = {} for i = 1, heroCap do hs[i] = pick.heros[i] end pick.her"
        @"os = hs end local effCap = troopCap if effCap <= 0 and mode == 'initiate' and trueCap > 0 then effCap = trueCa"
        @"p end if effCap > 0 and pick.tot > effCap then   local scaled = {}; local newTot = 0; local bigFid = nil; loca"
        @"l bigCnt = 0   for fid, cnt in pairs(pick.armys) do     local v = math.floor(cnt * effCap / pick.tot)     if v"
        @" > 0 then scaled[fid] = v; newTot = newTot + v end     if cnt > bigCnt then bigCnt = cnt; bigFid = fid end   e"
        @"nd   if newTot == 0 and bigFid then scaled[bigFid] = effCap; newTot = effCap end   if bigFid and scaled[bigFid"
        @"] and newTot < effCap then     local add = math.min(effCap - newTot, pick.armys[bigFid] - scaled[bigFid])     "
        @"if add > 0 then scaled[bigFid] = scaled[bigFid] + add; newTot = newTot + add end   end   if newTot > 0 then pi"
        @"ck.armys = scaled; pick.tot = newTot end end local _h = ArrayList() for _, hid in ipairs(pick.heros or {}) do "
        @"_h:Add(hid) end local heroCsv = table.concat(pick.heros or {}, ',') local bdParts = {} local bdFids = {} for f"
        @"idS in pairs(pick.armys) do bdFids[#bdFids + 1] = tonumber(fidS) or 0 end table.sort(bdFids, function(a, b)   "
        @"if (a % 1000) ~= (b % 1000) then return (a % 1000) > (b % 1000) end return a < b end) for _, fid in ipairs(bdF"
        @"ids) do bdParts[#bdParts + 1] = tostring(fid) .. ':' .. tostring(pick.armys[tostring(fid)]) end local breakdow"
        @"n = table.concat(bdParts, ',') local sentType = (mode == 'initiate') and troopType or 0 if mode == 'initiate' "
        @"then   if not snd.RequireTeamAttack then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclStr..' err=NO_FN"
        @"' end   local waitId, waitSec = 0, 0   local lst = nil   if BaseDataManager and BaseDataManager.getBaseDataByA"
        @"ttr then     local mt = 0     if isSeason ~= 1 and MapData and MapData.GetMapType then local ok, v = pcall(fun"
        @"ction() return MapData:GetMapType() end) if ok and tonumber(v) then mt = tonumber(v) end end     local ok, v ="
        @" pcall(function() return BaseDataManager:getBaseDataByAttr('TeamWaiting', {mapType = mt}) end)     if ok then "
        @"lst = v end   end   local entries = {}   if lst then     local n = tonumber(lst.length or lst.Count or #lst) o"
        @"r 0     for i = 0, n - 1 do       local lo = nil       if lst.GetItem then pcall(function() lo = lst:GetItem(i"
        @") end) end       if lo == nil then lo = lst[i + 1] end       if lo == nil then lo = lst[i] end       if type(l"
        @"o) == 'table' and tonumber(lo.id) then         entries[#entries + 1] = {id=tonumber(lo.id), sec=(tonumber(lo.w"
        @"aitingTime) or 0) / 1000}       end     end     if #entries == 0 then for _, lo in pairs(lst) do if type(lo) ="
        @"= 'table' and tonumber(lo.id) then entries[#entries + 1] = {id=tonumber(lo.id), sec=(tonumber(lo.waitingTime) "
        @"or 0) / 1000} end end end   end   if #entries == 0 then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclS"
        @"tr..' err=NO_TEAMWAITING' end   table.sort(entries, function(a, b) return a.sec < b.sec end)   local chosen = "
        @"entries[1]   for _, e in ipairs(entries) do if e.sec <= waitMin * 60 then chosen = e end end   waitId, waitSec"
        @" = chosen.id, chosen.sec   local ok, err = pcall(snd.RequireTeamAttack, {teamWaitingId=waitId, heros=_h, armys"
        @"=pick.armys, armyTempId=pick.pos, lineup=pick.lineup})   if not ok then return 'REQUIRE ok=true sent=0 known=1"
        @" heroes='..exclStr..' err=SEND' end   return 'REQUIRE ok=true sent=1 known=1 heroes='..((exclStr~='' and heroC"
        @"sv~='') and (exclStr..','..heroCsv) or (exclStr..heroCsv))..' troops='..pick.tot else   if not snd.RequireJion"
        @"Team then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclStr..' err=NO_FN' end   local ok, err = pcall(s"
        @"nd.RequireJionTeam, {teamId=tonumber(teamId), heros=_h, armys=pick.armys, armyTempId=pick.pos, lineup=pick.lin"
        @"eup})   if not ok then return 'REQUIRE ok=true sent=0 known=1 heroes='..exclStr..' err=SEND' end   return 'REQ"
        @"UIRE ok=true sent=1 known=1 heroes='..((exclStr~='' and heroCsv~='') and (exclStr..','..heroCsv) or (exclStr.."
        @"heroCsv))..' troops='..pick.tot end";
    return nil;
}
// Kiem args theo schema + dung literal bang Lua A={...} (escape day
// du). Khoa la/sai kieu/chuoi dai -> nil (tu choi gui).
static NSString *ant_require_args_lua(const AntRequireDef *def,
                                      NSDictionary *args) {
    NSMutableDictionary *schema = [NSMutableDictionary dictionary];
    if (def->argsSpec[0])
        for (NSString *pair in [NSSTR(def->argsSpec)
                 componentsSeparatedByString:@","]) {
            NSArray *kv = [pair componentsSeparatedByString:@":"];
            if ([kv count] == 2)
                [schema setObject:[kv objectAtIndex:1]
                           forKey:[kv objectAtIndex:0]];
        }
    NSMutableString *out = [NSMutableString stringWithString:@"local A={"];
    for (id key in args ?: @{}) {
        NSString *type = [schema objectForKey:key];
        if (!type) return nil;
        id v = [args objectForKey:key];
        NSString *lit = nil;
        if ([type isEqualToString:@"int"]) {
            long long n = 0;
            if ([v isKindOfClass:[NSNumber class]]) n = [v longLongValue];
            else if ([v isKindOfClass:[NSString class]] &&
                     [v length] &&
                     [[NSScanner scannerWithString:v]
                         scanLongLong:&n])
                ;
            else return nil;
            lit = [NSString stringWithFormat:@"%lld", n];
        } else if ([type isEqualToString:@"bool"]) {
            BOOL b;
            if ([v isKindOfClass:[NSNumber class]]) b = [v boolValue];
            else if ([v isEqualToString:@"true"] ||
                     [v isEqualToString:@"1"]) b = YES;
            else if ([v isEqualToString:@"false"] ||
                     [v isEqualToString:@"0"] || [v isEqualToString:@""])
                b = NO;
            else return nil;
            lit = b ? @"true" : @"false";
        } else {
            NSString *str = [v isKindOfClass:[NSString class]] ? v
                : ([v isKindOfClass:[NSNumber class]]
                       ? [v stringValue] : nil);
            if (!str || [str length] > 200) return nil;
            str = [str stringByReplacingOccurrencesOfString:@"\\"
                                                 withString:@"\\\\"];
            str = [str stringByReplacingOccurrencesOfString:@"'"
                                                 withString:@"\\'"];
            str = [str stringByReplacingOccurrencesOfString:@"\n"
                                                 withString:@" "];
            str = [str stringByReplacingOccurrencesOfString:@"\r"
                                                 withString:@" "];
            lit = [NSString stringWithFormat:@"'%@'", str];
        }
        [out appendFormat:@"%@=%@,", key, lit];
    }
    [out appendString:@"} "];
    return out;
}
static NSString *ant_require_snippet(NSString *endpoint,
                                     NSDictionary *args) {
    const AntRequireDef *def = ant_require_def(endpoint);
    if (!def) return nil;
    NSString *prefix = ant_require_args_lua(def, args);
    if (!prefix) return nil;
    NSString *custom = ant_require_custom_snippet(endpoint);
    if (custom) return [prefix stringByAppendingString:custom];
    if ([endpoint isEqualToString:@"bag_list"])
        return [prefix stringByAppendingString:
            @"if ItemSend and ItemSend.RequireListItem then "
            @"ItemSend.RequireListItem(1, 2000) "
            @"return 'REQUIRE ok=true sent=1 known=1' end "
            @"return 'REQUIRE ok=true sent=0 known=0'"];
    // Query/claim don: goi Send.Fn(A) (bang tham so nhu PC), khong
    // args thi Send.Fn(), _positional thi tham so tran.
    BOOL positional = strstr(def->argsSpec, "_positional") != NULL;
    BOOL hasArgs = def->argsSpec[0] != 0;
    NSString *call = positional ? @"pcall(S.Fn,A._positional)"
        : (hasArgs ? @"pcall(S.Fn,A)" : @"pcall(S.Fn)");
    BOOL isQuery = def->kind == 0;
    return [NSString stringWithFormat:
        @"%@local S=%s if not S or not S.%s then "
        @"return 'REQUIRE ok=%@ sent=0 known=0' end "
        @"local ok,err=%@ "
        @"return 'REQUIRE ok='..tostring(ok)..' sent='.."
        @"(ok and 1 or 0)..' known=1'",
        prefix, def->send, def->fn, isQuery ? @"true" : @"false", call];
}
// Snapshot truoc/sau + do KC sau require, nhu press. Tran require/muc.
static BOOL ant_require_endpoint(NSString *endpoint, NSDictionary *args,
                                 AntLuaResult *out) {
    NSString *code = ant_require_snippet(endpoint, args);
    if (!code) {
        ant_log_line("[GUARD] require %s: endpoint/args ngoai registry, "
                     "khong gui", [endpoint UTF8String]);
        if (out) {
            memset(out, 0, sizeof(*out));
            snprintf(out->result, sizeof(out->result),
                     "REQUIRE ok=false sent=0 known=0");
        }
        return NO;
    }
    if (g_guardWindow && ++g_requireCountInItem > 300) {
        ant_log_line("[GUARD] require %s: vuot tran 300/muc, dung",
                     [endpoint UTF8String]);
        return NO;
    }
    char snap[1024], danger[160] = {0};
    if (g_guardWindow) {
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            ant_log_line("[GUARD] require %s: khong doc duoc UI, "
                         "khong gui", [endpoint UTF8String]);
            return NO;
        }
        if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            BOOL clean = ant_lua_escape_danger_ex("require", caused);
            if (!clean || caused) return NO;
        }
    }
    g_actionSinceCleanSnapshot = YES;
    AntLuaResult r;
    BOOL ok = ant_lua_exec("require", code, 0, &r) &&
              strstr(r.result, "REQUIRE ok=true") != NULL;
    if (out) *out = r;
    ant_log_line("[LUA-UI] require %s: %s", [endpoint UTF8String],
                 r.result);
    if (g_guardWindow) {
        if (ant_lua_snapshot(snap, sizeof(snap)) &&
            ant_snapshot_danger(snap, danger, sizeof(danger))) {
            ant_lua_escape_danger_ex("require", YES);
            return NO;
        }
        ant_guard_crystal_check("require");
        if (g_luaDangerAbort) return NO;
    }
    return ok;
}

// ---- Schema-2 step interpreter ----
// Vars: $name, $param.key, $ctx.remaining/progress/goal/castle/score.
// Cond: {var,eq|ne|gt|gte|lt|lte|in|contains|truthy} | {all|any:[..]}
//       | {not:{..}}. Flow control: break/continue/stop (stop code
//       ok|partial|not_ready). Moi read/press/require qua guard native.
enum { ANT_FLOW_NORMAL = 0, ANT_FLOW_BREAK, ANT_FLOW_CONTINUE,
       ANT_FLOW_STOP };
typedef struct {
    NSString *itemId;
    int tid, remaining, progressBefore;
    NSMutableDictionary *vars;
    int flow;
    int stopCode;
    int stepsRun;
} AntInterp;

static id ant_interp_resolve(AntInterp *cx, id v) {
    if ([v isKindOfClass:[NSString class]] && [v hasPrefix:@"$"]) {
        NSString *name = [v substringFromIndex:1];
        if ([name hasPrefix:@"param."]) {
            NSString *key = [name substringFromIndex:6];
            NSString *val = ant_param(cx->itemId, key, nil);
            return val ?: @"";
        }
        if ([name hasPrefix:@"ctx."]) {
            NSString *key = [name substringFromIndex:4];
            if ([key isEqualToString:@"remaining"])
                return [NSNumber numberWithInt:cx->remaining];
            if ([key isEqualToString:@"progress"])
                return [NSNumber numberWithInt:cx->progressBefore];
            if ([key isEqualToString:@"goal"]) {
                const AntDailyDef *d = daily_def(cx->tid);
                return [NSNumber numberWithInt:d ? d->goal : 0];
            }
            if ([key isEqualToString:@"castle"])
                return [NSNumber numberWithInt:g_castleLevel];
            if ([key isEqualToString:@"score"])
                return [NSNumber numberWithInt:g_dailyScore];
            if ([key isEqualToString:@"crystal"])
                return [NSNumber numberWithLongLong:g_crystalBalance];
            return @"";
        }
        id val = [cx->vars objectForKey:name];
        return val ?: @"";
    }
    return v;
}
static double ant_interp_num(AntInterp *cx, id v) {
    v = ant_interp_resolve(cx, v);
    if ([v isKindOfClass:[NSNumber class]] ||
        [v isKindOfClass:[NSString class]])
        return [v doubleValue];
    if ([v isKindOfClass:[NSArray class]]) return [v count];
    return 0;
}
static NSString *ant_interp_str(AntInterp *cx, id v) {
    v = ant_interp_resolve(cx, v);
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return v ? [v description] : @"";
}
static BOOL ant_interp_cond(AntInterp *cx, id cond) {
    if (![cond isKindOfClass:[NSDictionary class]])
        return ant_interp_num(cx, cond) != 0;
    id all = [cond objectForKey:@"all"];
    if ([all isKindOfClass:[NSArray class]]) {
        for (id c in all) if (!ant_interp_cond(cx, c)) return NO;
        return YES;
    }
    id any = [cond objectForKey:@"any"];
    if ([any isKindOfClass:[NSArray class]]) {
        for (id c in any) if (ant_interp_cond(cx, c)) return YES;
        return NO;
    }
    id notC = [cond objectForKey:@"not"];
    if (notC) return !ant_interp_cond(cx, notC);
    id var = [cond objectForKey:@"var"];
    id val = var ? ant_interp_resolve(cx,
        [NSString stringWithFormat:@"$%@", var]) : nil;
    if ([cond objectForKey:@"truthy"])
        return val && ![val isEqual:@""] && ![val isEqual:@0] &&
               ![val isEqual:@"0"] && ![val isEqual:@"false"];
    if ([cond objectForKey:@"eq"])
        return [ant_interp_str(cx, val) isEqualToString:
                ant_interp_str(cx, [cond objectForKey:@"eq"])];
    if ([cond objectForKey:@"ne"])
        return ![ant_interp_str(cx, val) isEqualToString:
                 ant_interp_str(cx, [cond objectForKey:@"ne"])];
    if ([cond objectForKey:@"contains"])
        return [ant_interp_str(cx, val) rangeOfString:
                ant_interp_str(cx, [cond objectForKey:@"contains"])]
                .location != NSNotFound;
    if ([cond objectForKey:@"in"]) {
        id list = ant_interp_resolve(cx, [cond objectForKey:@"in"]);
        if ([list isKindOfClass:[NSArray class]])
            for (id e in list)
                if ([ant_interp_str(cx, e) isEqualToString:
                     ant_interp_str(cx, val)])
                    return YES;
        return NO;
    }
    double n = ant_interp_num(cx, val);
    if ([cond objectForKey:@"gt"])
        return n > ant_interp_num(cx, [cond objectForKey:@"gt"]);
    if ([cond objectForKey:@"gte"])
        return n >= ant_interp_num(cx, [cond objectForKey:@"gte"]);
    if ([cond objectForKey:@"lt"])
        return n < ant_interp_num(cx, [cond objectForKey:@"lt"]);
    if ([cond objectForKey:@"lte"])
        return n <= ant_interp_num(cx, [cond objectForKey:@"lte"]);
    return NO;
}
// Snippet tu ten (ghi de bundle hoac nhung) hoac code truc tiep;
// {0},{1}... thay bang args da resolve, escape cho chuoi Lua.
static NSString *ant_builtin_snippet(NSString *name) {
    static NSDictionary *map = nil;
    if (!map) map = @{
        @"DailyBoxes": kSnipDailyBoxes,
        @"DailyCanReceive": kSnipDailyCanReceive,
        @"DailyClose": kSnipDailyClose,
        @"DailyPersonal": kSnipDailyPersonal,
        @"DailyPersonalBtn": kSnipDailyPersonalBtn,
        @"DailyTaskBtn": kSnipDailyTaskBtn,
        @"FlowerClick": kSnipFlowerClick,
        @"FlowerState": kSnipFlowerState,
        @"GainBubble": kSnipGainBubble,
        @"GainState": kSnipGainState,
        @"PubInfo": kSnipPubInfo,
        @"PubRoom": kSnipPubRoom,
        @"PubTickets": kSnipPubTickets,
        @"QuizOk": kSnipQuizOk,
        @"QuizQuestion": kSnipQuizQuestion,
        @"UnionGiftClaim": kSnipUnionGiftClaim,
        @"UnionGiftEntry": kSnipUnionGiftEntry,
        @"UnionGiftState": kSnipUnionGiftState,
        @"UnionHelpPress": kSnipUnionHelpPress,
        @"UnionMain": kSnipUnionMain,
        @"WishingFree": kSnipWishingFree,
        @"WorshipBxh": kSnipWorshipBxh,
        @"WorshipMore": kSnipWorshipMore,
        @"WorshipMoreOpen": kSnipWorshipMoreOpen,
        @"WorshipPress": kSnipWorshipPress};
    return [map objectForKey:name];
}
static NSString *ant_interp_snippet(AntInterp *cx, NSDictionary *step,
                                    BOOL *scriptCode) {
    *scriptCode = NO;
    NSString *code = [step objectForKey:@"code"];
    if ([code isKindOfClass:[NSString class]]) {
        *scriptCode = YES;
    } else {
        NSString *name = [step objectForKey:@"snippet"];
        if (![name isKindOfClass:[NSString class]]) return nil;
        code = [g_scriptSnippets objectForKey:name];
        if (code) *scriptCode = YES;
        else code = ant_builtin_snippet(name);
        if (!code) return nil; // template can args qua code/path/root
    }
    id args = [step objectForKey:@"args"];
    if ([args isKindOfClass:[NSArray class]]) {
        for (NSUInteger i = 0; i < [args count]; i++) {
            NSString *val = ant_interp_str(cx, [args objectAtIndex:i]);
            val = [val stringByReplacingOccurrencesOfString:@"\\"
                                                 withString:@"\\\\"];
            val = [val stringByReplacingOccurrencesOfString:@"'"
                                                 withString:@"\\'"];
            code = [code stringByReplacingOccurrencesOfString:
                [NSString stringWithFormat:@"{%lu}", (unsigned long)i]
                withString:val];
        }
    }
    return code;
}
static void ant_interp_save_result(AntInterp *cx, NSDictionary *step,
                                   AntLuaResult *r) {
    NSString *save = [step objectForKey:@"save"];
    if ([save isKindOfClass:[NSString class]] && [save length])
        [cx->vars setObject:NSSTR(r->result) forKey:save];
    id fields = [step objectForKey:@"fields"];
    if ([fields isKindOfClass:[NSDictionary class]])
        for (id var in fields) {
            NSString *field = [fields objectForKey:var];
            NSString *val = ant_lua_result_field(r, field);
            if (val) {
                // So thi luu so, con lai chuoi.
                NSScanner *sc = [NSScanner scannerWithString:val];
                long long n;
                if ([sc scanLongLong:&n] && [sc isAtEnd])
                    [cx->vars setObject:[NSNumber numberWithLongLong:n]
                                 forKey:var];
                else
                    [cx->vars setObject:val forKey:var];
            }
        }
}
static int ant_interp_steps(AntInterp *cx, NSArray *steps);
// NV29 crystalPress: native cap + verify. Gia hien thi (priceVar)
// phai bang coef*level (houseTypeVar/houseLevelVar), <=200, du so du,
// param gain_use_diamond cua nguoi dung bat (mac dinh bat theo duyet
// luu, script khong doi duoc). Dat allowance dung gia truoc khi an.
static BOOL ant_interp_nv29_arm(AntInterp *cx, NSDictionary *step) {
    if (![cx->itemId isEqualToString:@"daily_29"]) return NO;
    if (!ant_param_bool(cx->itemId, @"gain_use_diamond", YES)) {
        ant_log_line("[GUARD] NV29 gain_use_diamond tat, khong an KC");
        return NO;
    }
    long long price = (long long)ant_interp_num(cx,
        [step objectForKey:@"priceVar"]
            ? [NSString stringWithFormat:@"$%@",
               [step objectForKey:@"priceVar"]] : nil);
    int type = (int)ant_interp_num(cx,
        [step objectForKey:@"houseTypeVar"]
            ? [NSString stringWithFormat:@"$%@",
               [step objectForKey:@"houseTypeVar"]] : nil);
    int level = (int)ant_interp_num(cx,
        [step objectForKey:@"houseLevelVar"]
            ? [NSString stringWithFormat:@"$%@",
               [step objectForKey:@"houseLevelVar"]] : nil);
    static const int types[5] = {1017, 1016, 1019, 1015, 1027};
    static const int coef[5] = {3, 2, 3, 4, 3};
    long long expect = 0;
    for (int i = 0; i < 5; i++)
        if (types[i] == type) expect = (long long)coef[i] * level;
    long long bal = ant_lua_crystal();
    if (expect <= 0 || price != expect || price > 200 ||
        bal < price) {
        ant_log_line("[GUARD] NV29 tu choi an KC: gia hien thi %lld, "
                     "gia tinh %lld (nha %d lv%d), so du %lld, tran 200",
                     price, expect, type, level, bal);
        return NO;
    }
    g_guardKcBaseline = bal;
    g_guardKcAllowance = price;
    ant_log_line("[GUARD] NV29 cho phep KC %lld (nha %d lv%d, so du "
                 "%lld -> %lld)", price, type, level, bal, bal - price);
    return YES;
}
static int ant_interp_one(AntInterp *cx, NSDictionary *step) {
    NSString *op = [step objectForKey:@"op"];
    if (++cx->stepsRun > 2000) {
        ant_log_line("[SCRIPT] %s vuot 2000 buoc thuc thi, dung",
                     [cx->itemId UTF8String]);
        cx->flow = ANT_FLOW_STOP;
        cx->stopCode = ANT_TASK_PARTIAL;
        return ANT_TASK_PARTIAL;
    }
    if (g_autoStop && !g_luaStopExempt) return ANT_TASK_STOPPED;
    if (g_trueDangerAbort) return ANT_TASK_DANGER;
    if (g_luaDangerAbort &&
        ![op isEqualToString:@"cleanupMain"] &&
        ![op isEqualToString:@"mainGate"])
        return g_luaWrongUiAbort ? ANT_TASK_PARTIAL : ANT_TASK_DANGER;
    if ([op isEqualToString:@"log"]) {
        ant_log_line("[SCRIPT] %s %s", [cx->itemId UTF8String],
            [ant_interp_str(cx, [step objectForKey:@"msg"] ?: @"")
                UTF8String]);
        return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"set"]) {
        NSString *var = [step objectForKey:@"var"];
        if (![var isKindOfClass:[NSString class]]) return ANT_TASK_PARTIAL;
        if ([step objectForKey:@"add"] || [step objectForKey:@"sub"]) {
            double cur = ant_interp_num(cx,
                [NSString stringWithFormat:@"$%@", var]);
            double d = ant_interp_num(cx,
                [step objectForKey:@"add"] ?: [step objectForKey:@"sub"]);
            if ([step objectForKey:@"sub"]) d = -d;
            [cx->vars setObject:[NSNumber numberWithDouble:cur + d]
                         forKey:var];
        } else {
            id v = ant_interp_resolve(cx, [step objectForKey:@"value"]);
            if (v) [cx->vars setObject:v forKey:var];
        }
        return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"wait"]) {
        int ms = [[step objectForKey:@"ms"] intValue];
        return ant_lua_wait_ms(ms) ? ANT_TASK_OK : ANT_TASK_STOPPED;
    }
    if ([op isEqualToString:@"break"]) {
        cx->flow = ANT_FLOW_BREAK; return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"continue"]) {
        cx->flow = ANT_FLOW_CONTINUE; return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"stop"]) {
        NSString *code = [step objectForKey:@"code"] ?:
            ([step objectForKey:@"status"] ?: @"ok");
        cx->flow = ANT_FLOW_STOP;
        cx->stopCode = [code isEqualToString:@"partial"]
            ? ANT_TASK_PARTIAL
            : ([code isEqualToString:@"not_ready"]
               ? ANT_TASK_NOT_READY : ANT_TASK_OK);
        return cx->stopCode;
    }
    if ([op isEqualToString:@"mainGate"]) {
        return ant_lua_main_gate([cx->itemId UTF8String])
            ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"worldGate"]) {
        return ant_lua_world_gate([cx->itemId UTF8String])
            ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"cleanupMain"]) {
        return ant_lua_cleanup_to_main([cx->itemId UTF8String])
            ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"back"]) {
        BOOL handled = NO;
        ant_lua_press_back(&handled);
        int ms = [step objectForKey:@"waitMs"]
            ? [[step objectForKey:@"waitMs"] intValue] : 350;
        if (ms > 0 && !ant_lua_wait_ms(ms)) return ANT_TASK_STOPPED;
        return g_trueDangerAbort ? ANT_TASK_DANGER : ANT_TASK_OK;
    }
    if ([op isEqualToString:@"dismiss"]) {
        id kp = [step objectForKey:@"keepPanel"];
        NSString *panel = [step objectForKey:@"panel"];
        BOOL keep = YES;
        if ([kp isKindOfClass:[NSString class]] && [kp length])
            panel = kp; // keepPanel chuoi: giu dung panel nay
        else if (kp)
            keep = [kp boolValue];
        BOOL ok = panel
            ? ant_lua_dismiss_popups_ex(keep, 2, 150, panel)
            : ant_lua_dismiss_popups(keep, 2, 150);
        return ok ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"expect"]) {
        NSString *panel = ant_interp_str(cx, [step objectForKey:@"panel"]);
        return ant_lua_expect_panel(panel, [cx->itemId UTF8String])
            ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"openBuilding"]) {
        int bt = (int)ant_interp_num(cx, [step objectForKey:@"buildType"]);
        NSString *panel = ant_interp_str(cx, [step objectForKey:@"panel"]);
        return ant_lua_open_building(bt,
            [[step objectForKey:@"buildItem"] boolValue], panel);
    }
    if ([op isEqualToString:@"openPress"]) {
        NSArray *sub = [step objectForKey:@"steps"];
        NSString *finalPanel =
            ant_interp_str(cx, [step objectForKey:@"panel"]);
        AntPressStep dyn[12];
        memset(dyn, 0, sizeof(dyn));
        int n = 0;
        for (id one in sub) {
            if (n >= 12) break;
            dyn[n].label = [[one objectForKey:@"label"] UTF8String]
                ?: "press";
            NSString *code = [one objectForKey:@"code"];
            if ([code isKindOfClass:[NSString class]])
                dyn[n].code = code;
            dyn[n].path = [[one objectForKey:@"path"] UTF8String];
            dyn[n].root = [[one objectForKey:@"root"] UTF8String];
            dyn[n].name = [[one objectForKey:@"name"] UTF8String];
            dyn[n].expect = [[one objectForKey:@"expect"] UTF8String];
            dyn[n].fromPanel =
                [[one objectForKey:@"fromPanel"] UTF8String];
            dyn[n].fromMain = [[one objectForKey:@"fromMain"] boolValue];
            n++;
        }
        return ant_lua_open_press_steps(dyn, n, finalPanel);
    }
    if ([op isEqualToString:@"read"] || [op isEqualToString:@"poll"]) {
        BOOL scriptCode = NO;
        NSString *code = nil;
        NSString *panel = [step objectForKey:@"panel"];
        int timeoutMs = [op isEqualToString:@"poll"]
            ? ([step objectForKey:@"timeoutMs"]
               ? [[step objectForKey:@"timeoutMs"] intValue] : 8000)
            : 0;
        int intervalMs = [step objectForKey:@"intervalMs"]
            ? [[step objectForKey:@"intervalMs"] intValue] : 300;
        double end = ant_now_sec() + timeoutMs / 1000.0;
        for (;;) {
            AntLuaResult r;
            BOOL ok;
            if (panel) {
                ok = ant_lua_check_panel(
                    ant_interp_str(cx, panel));
                memset(&r, 0, sizeof(r));
                snprintf(r.result, sizeof(r.result), "panel=%s",
                         ok ? "true" : "false");
            } else {
                code = ant_interp_snippet(cx, step, &scriptCode);
                if (!code) return ANT_TASK_NOT_READY;
                ok = ant_lua_read_ex("script-read", code, &r,
                                     scriptCode);
                if (ok && [step objectForKey:@"contains"])
                    ok = strstr(r.result,
                        [ant_interp_str(cx,
                            [step objectForKey:@"contains"])
                            UTF8String]) != NULL;
                if (ok && [step objectForKey:@"notContains"])
                    ok = strstr(r.result,
                        [ant_interp_str(cx,
                            [step objectForKey:@"notContains"])
                            UTF8String]) == NULL;
            }
            if (ok) {
                ant_interp_save_result(cx, step, &r);
                return ANT_TASK_OK;
            }
            if (g_luaDangerAbort) return ANT_TASK_DANGER;
            if (!timeoutMs || ant_now_sec() >= end) {
                NSString *onFail = [step objectForKey:@"onFail"];
                if ([onFail isEqualToString:@"continue"])
                    return ANT_TASK_OK;
                if ([onFail isEqualToString:@"break"]) {
                    cx->flow = ANT_FLOW_BREAK;
                    return ANT_TASK_OK;
                }
                if ([onFail isEqualToString:@"stopOk"]) {
                    cx->flow = ANT_FLOW_STOP;
                    cx->stopCode = ANT_TASK_OK;
                    return ANT_TASK_OK;
                }
                ant_log_line("[SCRIPT] %s %s that bai: %s",
                             [cx->itemId UTF8String],
                             [op UTF8String], r.result);
                return ant_task_code_for_fail();
            }
            if (!ant_lua_wait_ms(intervalMs)) return ANT_TASK_STOPPED;
        }
    }
    if ([op isEqualToString:@"press"]) {
        BOOL scriptCode = NO;
        NSString *code = ant_interp_snippet(cx, step, &scriptCode);
        if (!code && [step objectForKey:@"path"])
            code = ant_snip_press_path(
                ant_interp_str(cx, [step objectForKey:@"path"]));
        if (!code && [step objectForKey:@"root"])
            code = ant_snip_press_root_name(
                ant_interp_str(cx, [step objectForKey:@"root"]),
                ant_interp_str(cx, [step objectForKey:@"name"]));
        if (!code) return ANT_TASK_NOT_READY;
        if ([[step objectForKey:@"crystalPress"] boolValue] &&
            !ant_interp_nv29_arm(cx, step))
            return ANT_TASK_NOT_READY;
        NSString *expected = [[step objectForKey:@"main"] boolValue]
            ? @"__MAIN__"
            : [[step objectForKey:@"world"] boolValue]
            ? @"__WORLD__"
            : ant_interp_str(cx, [step objectForKey:@"expectPanel"]);
        NSString *success = [step objectForKey:@"success"];
        AntLuaResult r;
        int rc = ant_lua_step_expect_ex("script-press", code,
            success ? [success UTF8String] : NULL, &r, expected,
            scriptCode);
        ant_interp_save_result(cx, step, &r);
        int waitMs = [[step objectForKey:@"waitMs"] intValue];
        if (waitMs > 0 && !ant_lua_wait_ms(waitMs))
            return ANT_TASK_STOPPED;
        if (rc == ANT_STEP_OK) return ANT_TASK_OK;
        NSString *onFail = [step objectForKey:@"onFail"];
        if (rc == ANT_STEP_NO_PRESS &&
            [onFail isEqualToString:@"continue"])
            return ANT_TASK_OK;
        if (rc == ANT_STEP_NO_PRESS &&
            [onFail isEqualToString:@"break"]) {
            cx->flow = ANT_FLOW_BREAK;
            return ANT_TASK_OK;
        }
        if (rc == ANT_STEP_NO_PRESS &&
            [onFail isEqualToString:@"stopOk"]) {
            cx->flow = ANT_FLOW_STOP;
            cx->stopCode = ANT_TASK_OK;
            return ANT_TASK_OK;
        }
        ant_log_line("[SCRIPT] %s press that bai rc=%d: %s",
                     [cx->itemId UTF8String], rc, r.result);
        return ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"require"]) {
        NSDictionary *rawArgs = [step objectForKey:@"args"];
        NSMutableDictionary *args = nil;
        if ([rawArgs isKindOfClass:[NSDictionary class]]) {
            args = [NSMutableDictionary dictionary];
            for (id key in rawArgs) {
                id v = [rawArgs objectForKey:key];
                if ([v isKindOfClass:[NSString class]] &&
                    [v hasPrefix:@"$"]) {
                    NSString *resolved = ant_interp_str(cx, v);
                    if (!resolved) {
                        ant_log_line("[GUARD] require %s: khong "
                                     "resolve duoc %s",
                                     [[step objectForKey:@"endpoint"]
                                         UTF8String],
                                     [v UTF8String]);
                        return ant_task_code_for_fail();
                    }
                    [args setObject:resolved forKey:key];
                } else {
                    [args setObject:v forKey:key];
                }
            }
        }
        AntLuaResult r;
        BOOL ok = ant_require_endpoint([step objectForKey:@"endpoint"],
                                       args, &r);
        ant_interp_save_result(cx, step, &r);
        int waitMs = [[step objectForKey:@"waitMs"] intValue];
        if (waitMs > 0 && !ant_lua_wait_ms(waitMs))
            return ANT_TASK_STOPPED;
        return ok ? ANT_TASK_OK : ant_task_code_for_fail();
    }
    if ([op isEqualToString:@"verifyDaily"]) {
        int score, castle, status[64], progress[64];
        if (!ant_daily_state(&score, &castle, status, progress))
            return ant_task_code_for_fail();
        if (cx->tid > 0 && cx->tid < 64) {
            [cx->vars setObject:[NSNumber numberWithInt:progress[cx->tid]]
                         forKey:@"progressNow"];
            [cx->vars setObject:[NSNumber numberWithInt:status[cx->tid]]
                         forKey:@"statusNow"];
            int delta = progress[cx->tid] - cx->progressBefore;
            ant_log_line("[SCRIPT] %s verifyDaily tien do %d->%d "
                         "(delta %d)", [cx->itemId UTF8String],
                         cx->progressBefore, progress[cx->tid], delta);
            if ([step objectForKey:@"minDelta"] &&
                delta < [[step objectForKey:@"minDelta"] intValue])
                return ANT_TASK_PARTIAL;
        }
        return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"if"]) {
        BOOL take = ant_interp_cond(cx, [step objectForKey:@"cond"]);
        return ant_interp_steps(cx,
            [step objectForKey:take ? @"then" : @"else"] ?: @[]);
    }
    if ([op isEqualToString:@"repeat"]) {
        int times = (int)ant_interp_num(cx,
            [step objectForKey:@"times"]);
        if (times < 0) times = 0;
        if (times > 50) times = 50;
        NSString *indexVar = [step objectForKey:@"indexVar"] ?: @"i";
        for (int i = 0; i < times; i++) {
            [cx->vars setObject:[NSNumber numberWithInt:i]
                         forKey:indexVar];
            int code = ant_interp_steps(cx,
                [step objectForKey:@"steps"] ?: @[]);
            if (cx->flow == ANT_FLOW_BREAK) {
                cx->flow = ANT_FLOW_NORMAL;
                return ANT_TASK_OK;
            }
            if (cx->flow == ANT_FLOW_CONTINUE) {
                cx->flow = ANT_FLOW_NORMAL;
                continue;
            }
            if (cx->flow == ANT_FLOW_STOP) return cx->stopCode;
            if (code != ANT_TASK_OK) return code;
        }
        return ANT_TASK_OK;
    }
    if ([op isEqualToString:@"forEach"]) {
        id list = [step objectForKey:@"listVar"]
            ? [cx->vars objectForKey:[step objectForKey:@"listVar"]]
            : ant_interp_resolve(cx, [step objectForKey:@"list"]);
        if (![list isKindOfClass:[NSArray class]])
            return ANT_TASK_NOT_READY;
        NSString *var = [step objectForKey:@"var"];
        NSString *indexVar = [step objectForKey:@"indexVar"] ?: @"i";
        NSUInteger n = [list count] > 100 ? 100 : [list count];
        for (NSUInteger i = 0; i < n; i++) {
            [cx->vars setObject:[list objectAtIndex:i] forKey:var];
            [cx->vars setObject:[NSNumber numberWithUnsignedLong:i]
                         forKey:indexVar];
            int code = ant_interp_steps(cx,
                [step objectForKey:@"steps"] ?: @[]);
            if (cx->flow == ANT_FLOW_BREAK) {
                cx->flow = ANT_FLOW_NORMAL;
                return ANT_TASK_OK;
            }
            if (cx->flow == ANT_FLOW_CONTINUE) {
                cx->flow = ANT_FLOW_NORMAL;
                continue;
            }
            if (cx->flow == ANT_FLOW_STOP) return cx->stopCode;
            if (code != ANT_TASK_OK) return code;
        }
        return ANT_TASK_OK;
    }
    ant_log_line("[SCRIPT] %s op la %s (validator da chan, khong chay)",
                 [cx->itemId UTF8String], [op UTF8String]);
    return ANT_TASK_NOT_READY;
}
static int ant_interp_steps(AntInterp *cx, NSArray *steps) {
    for (id step in steps) {
        int code = ant_interp_one(cx, step);
        if (cx->flow == ANT_FLOW_STOP) return cx->stopCode;
        if (cx->flow == ANT_FLOW_BREAK ||
            cx->flow == ANT_FLOW_CONTINUE)
            return code;
        if (code != ANT_TASK_OK) return code;
    }
    return ANT_TASK_OK;
}
static int ant_run_script_task(NSString *itemId, int tid, int remaining,
                               int progressBefore) {
    NSDictionary *task = ant_script_task(itemId);
    if (!task) return ANT_TASK_NOT_READY;
    AntInterp cx;
    memset(&cx, 0, sizeof(cx));
    cx.itemId = itemId;
    cx.tid = tid;
    cx.remaining = remaining;
    cx.progressBefore = progressBefore;
    cx.vars = [NSMutableDictionary dictionary];
    id vars = [task objectForKey:@"vars"];
    if ([vars isKindOfClass:[NSDictionary class]])
        [cx.vars addEntriesFromDictionary:vars];
    ant_log_line("[SCRIPT] %s chay task script v%d (%lu buoc)",
                 [itemId UTF8String], g_scriptVersion,
                 (unsigned long)[[task objectForKey:@"steps"] count]);
    int code = ant_interp_steps(&cx, [task objectForKey:@"steps"] ?: @[]);
    if (cx.flow == ANT_FLOW_STOP) code = cx.stopCode;
    return code;
}

// Do KC truoc/sau moi muc Lua; giam ngoai allowance -> dung ca luot +
// canary fail. Khong doc duoc KC truoc khi an -> NOT_READY, khong an.
static int ant_run_item_guarded(NSString *itemId, int tid, int remaining,
                                int progressBefore) {
    NSDictionary *task = ant_script_task(itemId);
    const AntLuaCap *cap = ant_lua_cap(itemId);
    if (!task && !cap) {
        ant_log_line("[AUTO] %s chua co luong Lua, khoa (khong socket)",
                     [itemId UTF8String]);
        return ANT_TASK_NOT_READY;
    }
    if (!g_luaRunnerReady) return ANT_TASK_NOT_READY;
    g_luaPressedInItem = NO;
    g_luaDangerAbort = NO;
    g_trueDangerAbort = NO;
    g_luaWrongUiAbort = NO;
    g_guardViolation = NO;
    int deadline = task ? [[task objectForKey:@"deadlineSec"] intValue]
                        : 0;
    g_luaItemDeadline = ant_now_sec() +
        (deadline >= 30 && deadline <= 600 ? deadline : 120.0);
    long long kc0 = ant_lua_crystal();
    if (kc0 < 0) {
        g_luaItemDeadline = 0;
        ant_log_line("[LUA-UI] %s: cau Lua chua san sang (khong doc "
                     "duoc kim cuong), chua an gi",
                     [itemId UTF8String]);
        return ANT_TASK_NOT_READY;
    }
    g_guardKcBaseline = kc0;
    g_guardKcAllowance = 0;
    g_requireCountInItem = 0;
    // Panel shop khai bao trong flow muc nay (script): quet mo ta task
    // tim ten panel allowlist; builtin khong khai bao panel nao.
    g_declaredShopPanels = nil;
    if (task) {
        NSString *desc = [task description];
        NSMutableSet *declared = [NSMutableSet set];
        for (NSString *name in @[@"ActivityShopPoolWin(Clone)",
                                 @"UnionMallView(Clone)",
                                 @"MallBuyWin(Clone)",
                                 @"ArenaExchangeShopPan",
                                 @"ArenaShopBuyView(Clone)",
                                 @"AdventureShopWin(Clone)"])
            if ([desc rangeOfString:name].location != NSNotFound)
                [declared addObject:name];
        if ([declared count]) g_declaredShopPanels = declared;
    }
    g_guardWindow = YES;
    snprintf(g_guardStatus, sizeof(g_guardStatus),
             "guard %s: KC %lld, cua so Lua mo",
             [itemId UTF8String], kc0);
    ant_log_line("[LUA-UI] %s bat dau Lua UI (%s), kim cuong truoc "
                 "%lld, playerId %s", [itemId UTF8String],
                 task ? "script" : "nhung", kc0,
                 g_playerId[0] ? g_playerId : "?");
    int code;
    {
        // Preflight before the task itself: close a pre-existing
        // paid-shop overlay (GiftWin) with Back/X, never buy. Clean
        // handling proceeds and does not fail canary. A shop caused
        // by an earlier press/require, or one that cannot be closed,
        // stops this item before any new press.
        char snap[1024], danger[160] = {0};
        if (!ant_lua_snapshot(snap, sizeof(snap))) {
            ant_log_line("[LUA-UI] %s preflight: khong doc duoc UI, "
                         "khong chay muc", [itemId UTF8String]);
            code = ANT_TASK_NOT_READY;
        } else if (ant_snapshot_danger(snap, danger, sizeof(danger))) {
            BOOL caused = g_actionSinceCleanSnapshot;
            BOOL clean = ant_lua_escape_danger_ex(
                [[NSString stringWithFormat:@"preflight-%@",
                    itemId] UTF8String], caused);
            if (clean && !caused) {
                ant_log_line("[LUA-UI] %s preflight: shop co san %s "
                             "da dong sach, chay tiep",
                             [itemId UTF8String], danger);
                code = task
                    ? ant_run_script_task(itemId, tid, remaining,
                                          progressBefore)
                    : (cap->dailyFn
                        ? cap->dailyFn(remaining, progressBefore)
                        : cap->otherFn());
            } else {
                code = ANT_TASK_DANGER;
            }
        } else {
            code = task
                ? ant_run_script_task(itemId, tid, remaining,
                                      progressBefore)
                : (cap->dailyFn
                    ? cap->dailyFn(remaining, progressBefore)
                    : cap->otherFn());
        }
    }
    // Finally: cleanup sau moi muc du ok/abort/wrong-ui/Dung, de
    // scene ket (MineWarMapWin) khong chan moi muc sau. True danger
    // van giu abort; wrong-ui don sach thi xoa abort.
    {
        char snap[1024];
        BOOL mainClean = ant_lua_snapshot(snap, sizeof(snap)) &&
                         ant_snapshot_is_main_clean(snap);
        if (!mainClean || g_luaWrongUiAbort)
            ant_lua_cleanup_to_main(
                [[NSString stringWithFormat:@"finally-%@", itemId]
                    UTF8String]);
    }
    g_luaItemDeadline = 0;
    long long kc1 = ant_lua_crystal();
    g_guardWindow = NO;
    g_declaredShopPanels = nil;
    g_guardKcAllowance = 0;
    if (g_trueDangerAbort) code = ANT_TASK_DANGER;
    else if (code == ANT_TASK_DANGER)
        code = g_luaPressedInItem ? ANT_TASK_PARTIAL
                                  : ANT_TASK_NOT_READY;
    ant_log_line("[LUA-UI] %s xong code=%d pressed=%d danger=%d "
                 "kim cuong %lld->%lld", [itemId UTF8String], code,
                 g_luaPressedInItem, g_trueDangerAbort, kc0, kc1);
    BOOL kcDrop = kc1 >= 0 && kc1 < kc0 &&
        !(task && [itemId isEqualToString:@"daily_29"] &&
          kc0 - kc1 <= 200 && g_guardKcBaseline <= kc1);
    if (kcDrop || g_guardViolation) {
        ant_log_line("[GUARD] KIM CUONG GIAM/vi pham %lld->%lld o muc "
                     "%s, dung ca luot", kc0, kc1,
                     [itemId UTF8String]);
        ant_canary_fail("kim cuong giam/vi pham TX o luot dau");
        g_autoStop = YES;
        ant_lua_cancel_pending();
        return ANT_TASK_PARTIAL;
    }
    // No blanket canary fail for dangerAbort: pre-existing shop,
    // wrong UI, or unclosed overlay stop the item only. Rollback is
    // reserved for press/require-caused shop, KC drop, TX violation,
    // script load/runtime error, or crash (marker on next launch).
    g_guardKcBaseline = -1;
    return code;
}



// NV ngay da chon, thu tu hop dong PC: chuoi lien ke, NV40 truoc
// NV32, NV36 truoc NV24-27; task script ngoai danh sach xep cuoi.
// Moi muc Lua-only qua guard; cuoi luot claim tren panel that.
static void ant_daily_run_selected(NSArray *selected) {
    static const int order[] = {1,2,3,4,5,6,10,11,12,13,28,33,14,19,20,21,
                                29,30,31,34,35,37,39,40,32,36,24,25,26,27,41,42};
    int score, castle, status[64], progress[64];
    ant_auto_status("Đang đọc danh sách nhiệm vụ ngày (Lua)...");
    if (!ant_daily_state(&score, &castle, status, progress)) {
        ant_auto_status("Không đọc được nhiệm vụ ngày bằng Lua, xem log");
        ant_log_line("[AUTO] khong doc duoc NV ngay bang Lua");
        return;
    }
    ant_log_line("[AUTO] NV ngay: diem=%d thanh lv%d", score, castle);
    NSMutableArray *tids = [NSMutableArray array];
    for (unsigned oi = 0; oi < sizeof(order)/sizeof(int); oi++)
        if ([selected containsObject:
             [NSNumber numberWithInt:order[oi]]])
            [tids addObject:[NSNumber numberWithInt:order[oi]]];
    for (NSNumber *n in selected)
        if (![tids containsObject:n]) [tids addObject:n];
    for (NSNumber *num in tids) {
        if (g_autoStop) break;
        int tid = [num intValue];
        const AntDailyDef *def = daily_def(tid);
        if (!def || tid < 0 || tid >= 64) continue;
        NSString *itemId =
            [NSString stringWithFormat:@"daily_%d", tid];
        if (!ant_item_has_flow(itemId)) {
            ant_log_line("[AUTO] NV%d chua co luong Lua, khoa "
                         "(khong socket)", tid);
            continue;
        }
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
        ant_auto_status("Đang làm NV%d (%d/%d) bằng Lua...", tid,
                        progress[tid], def->goal);
        int progressBefore = progress[tid];
        int code = ant_run_item_guarded(itemId, tid, remaining,
                                        progressBefore);
        if (code == ANT_TASK_DANGER)
            ant_log_line("[AUTO] NV%d dung vi shop nap/UI sai", tid);
        else if (code == ANT_TASK_PARTIAL)
            ant_log_line("[AUTO] NV%d Lua PARTIAL (da an), dung sach",
                         tid);
        else if (code == ANT_TASK_NOT_READY)
            ant_log_line("[AUTO] NV%d Lua chua san sang, chua an gi",
                         tid);
        usleep(300000);
        int s2, c2, st2[64], pr2[64];
        if (ant_daily_state(&s2, &c2, st2, pr2)) {
            ant_log_line("[AUTO] NV%d tien do %d -> %d/%d (delta %d)",
                         tid, progressBefore, pr2[tid], def->goal,
                         pr2[tid] - progressBefore);
            score = s2; castle = c2;
            memcpy(status, st2, sizeof(status));
            memcpy(progress, pr2, sizeof(progress));
        }
    }
    ant_auto_status("Đang nhận điểm + rương cuối lượt trên panel...");
    if (!ant_lua_claim_end_ui())
        ant_log_line("[AUTO] claim UI khong xong, de luot sau "
                     "(khong co fallback socket)");
}

// ---- other tasks ----
typedef struct {
    const char *id; const char *name; int dest; int supported; // 1 full, 2 partial, 0 no
    const char *note;
} AntOtherDef;
static const AntOtherDef kOther[] = {
    {"shop_dragonlair","Mua vật phẩm Shop Tối",89,1,"Chưa chọn món ở ⚙ thì không mua"},
    {"shop_arena","Mua vật phẩm Shop Đấu trường",1008,1,"Chưa chọn món ở ⚙ thì không mua; giá popup chỉ log, verify id/số lượng/shopType"},
    {"st_auto","Đặc huấn: treo máy + tăng tốc miễn phí + khiêu chiến",1286,1,""},
    {"snail_auto","Khí Quản: chăm sóc miễn phí",1088,1,"Chỉ khi chắc còn lượt miễn phí"},
    {"he_auto","Kế Thừa: nhận & sản xuất Nhựa + chế tạo + quà 50 lần",1043,1,"Không rèn ngay bằng kim cương"},
    {"ladybug_info","Bọ Rùa: tự mua gói tài nguyên",22,1,"Chỉ ô giftId=0 trả bằng tài nguyên"},
    {"insect_farm_auto","Trang Trại Côn Trùng: thu hoạch + ấp trứng + đặc quyền + giúp đồng minh",1522,1,"Không roll kim cương"},
    {"union_gift_auto","Quà Liên Minh: nhận tất cả + xóa quà cũ",16,1,""},
    {"gain_harvest_auto","Nhà tài nguyên: thu hoạch toàn bộ",1006,1,""},
    {"minewar_auto","Mỏ Thịt Bọ Ngựa: chiếm mỏ & thu hoạch",119,2,"Một phần: quét tối đa 50 trang (PC 200), tuần tự từ trang 1"},
    {"beast_manor_auto","Hang Thú Săn: nhận thưởng & đội khám phá đến hạn",1300,2,"Một phần: thu Nhận miễn phí + đội đến hạn; phái đội mới cần cấu hình game"},
    {"eco_sim_auto","Mô Phỏng Sinh Thái: nhận thưởng",1300,2,"Một phần: thưởng nhiệm vụ khóa (taskBtn không handler), vòng lặp tối đa 50, chọn đảo theo tier/EXP"},
    {"wargod_dispatch_auto","Nhiệm vụ Phái Cử: nhận thưởng + hỗ trợ + phái cử + cướp",1282,2,"Một phần: Đặc Huấn khóa; chỉ nhận RewardBtn khi panel đã mở; roll chỉ bằng vé có sẵn"},
    {"pheromone_auto","Pheromone: lĩnh thưởng nhiệm vụ đã xong",1508,2,"Một phần: đào bảo ev=9/thám hiểm cũ ev=4/loại lạ khóa, chờ hành quân tối đa 240s"},
    {"adventure_auto","Rèn Luyện: rèn hết thể lực đang có",1238,2,"Một phần: mini-game elim chưa có solver, gặp intro/bàn thì dừng"},
    {"tree_dead_train_auto","Gốc Cây: huấn luyện theo điểm tử trận",116,2,"Một phần: train theo batch_size; thiên phú/buff túi/mở rương/kế hoạch tử trận TODO_LOCKED"},
};
#define ANT_OTHER_COUNT (sizeof(kOther)/sizeof(kOther[0]))

// (run_other_task/run_event_claim/run_abyss socket da go: Lua-only;
// muc khac/su kien chi chay khi co task script hoac flow nhung)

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
            @"eco_merge|Ghép (chưa có luồng Lua)|bool|0",
            @"eco_orders|Giao đơn (chưa có luồng Lua)|bool|0",
            @"eco_produce|Sản xuất (chưa có luồng Lua)|bool|0",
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
    // Khong con run_mode: Lua-only. Thong so tu script task gop sau
    // thong so nhung (key trung thi nhung thang, script chi them moi).
    NSArray *base = param_specs_base(itemId);
    id task = [g_scriptTasks objectForKey:itemId];
    id params = [task objectForKey:@"params"];
    if (![params isKindOfClass:[NSDictionary class]] || ![params count])
        return base;
    NSMutableArray *out = [NSMutableArray arrayWithArray:base ?: @[]];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *spec in out)
        [seen addObject:[[spec componentsSeparatedByString:@"|"]
                         objectAtIndex:0]];
    for (id key in [[params allKeys]
                    sortedArrayUsingSelector:@selector(compare:)]) {
        if ([seen containsObject:key]) continue;
        id spec = [params objectForKey:key];
        NSString *label = [spec objectForKey:@"label"] ?: key;
        NSString *type = [spec objectForKey:@"type"] ?: @"text";
        if ([type isEqualToString:@"int"]) type = @"text";
        id dv = [spec objectForKey:@"default"];
        NSString *def = [dv isKindOfClass:[NSNumber class]]
            ? [dv stringValue]
            : ([dv isKindOfClass:[NSString class]] ? dv : @"");
        [out addObject:[NSString stringWithFormat:@"%@|%@|%@|%@",
                        key, label, type, def]];
    }
    return [out count] ? out : nil;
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
        if (!locked && !ant_item_has_flow(itemId)) {
            locked = YES;
            reason = @"Chưa có luồng Lua";
            detail = [detail stringByAppendingString:
                      @" · Chưa có luồng Lua (chờ script), không socket"];
        } else if (!locked) {
            detail = [detail stringByAppendingFormat:@" · Lua UI%@",
                      ant_script_task(itemId)
                          ? [NSString stringWithFormat:@" script v%d",
                             g_scriptVersion] : @""];
        }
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
        if (!g_otherRead || !g_liveValid) {
            locked = YES; reason = @"Chưa đọc live";
            detail = @"Chưa đọc được trạng thái live bằng Lua";
        } else if (!ant_item_has_flow(itemId)) {
            locked = YES; reason = @"Chưa có luồng Lua";
            detail = @"Chưa có luồng Lua (chờ script), không socket";
        } else {
            detail = [detail length] ? detail : @"Sẵn sàng · Lua UI";
            if (def->supported == 2)
                detail = [@"Một phần · " stringByAppendingString:detail];
            if (ant_script_task(itemId))
                detail = [detail stringByAppendingFormat:
                          @" · script v%d", g_scriptVersion];
        }
        if (([itemId isEqualToString:@"shop_dragonlair"] ||
             [itemId isEqualToString:@"shop_arena"]) &&
            ![parse_shop_picks(ant_param(itemId, @"shop_picks", nil)) count]) {
            locked = YES; reason = @"Chưa chọn món";
            detail = @"Chưa chọn món ở ⚙, không tự mua";
        }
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
        BOOL locked = NO;
        NSString *reason = @"";
        NSString *detail;
        const char *lockReason = ant_event_note(
            kEventLocked, sizeof(kEventLocked)/sizeof(kEventLocked[0]),
            ev->act);
        const char *partialNote = ant_event_note(
            kEventPartial,
            sizeof(kEventPartial)/sizeof(kEventPartial[0]), ev->act);
        if (ev->group == 4) {
            locked = YES; reason = @"Xử lý ở Runtime";
            detail = @"Không nhận ở tab Sự kiện (Runtime: xem/xóa miễn phí)";
        } else if (lockReason && !ant_script_task(itemId)) {
            locked = YES; reason = @"Khóa (TODO_LOCKED)";
            detail = NSSTR(lockReason);
        } else if (!g_liveValid) {
            locked = YES; reason = @"Chưa đọc live";
            detail = @"Chưa đọc được trạng thái live bằng Lua";
        } else if (!ant_item_has_flow(itemId)) {
            locked = YES; reason = @"Chưa có luồng Lua";
            detail = @"Chưa có luồng Lua (chờ script), không socket";
        } else {
            detail = [NSString stringWithFormat:
                      @"Luồng Lua script v%d · tự kiểm tra mở/đóng "
                      @"khi chạy%@%@", g_scriptVersion,
                      partialNote ? @" · Một phần: " : @"",
                      partialNote ? NSSTR(partialNote) : @""];
        }
        NSString *name = [NSString stringWithFormat:@"%@ (%s)", NSSTR(ev->name), ev->act];
        [rows addObject:make_row(itemId, name, detail, locked, reason)];
    }
    NSMutableArray *sorted = [NSMutableArray array];
    for (id row in rows) if (![[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    for (id row in rows) if ([[row objectForKey:@"locked"] boolValue]) [sorted addObject:row];
    return sorted;
}

// Live refresh Lua-only: resolve Lua -> probe -> require daily_query
// + poll model. Khong cho socket fd, khong gate/building/event scan
// socket; tab khac/su kien khoa theo luong Lua o build_*_rows.
static BOOL ant_refresh_live(void) {
    g_liveValid = NO;
    g_dailyRead = NO;
    g_otherRead = NO;
    snprintf(g_prepStatus, sizeof(g_prepStatus),
             "đang tìm/kết nối Lua...");
    if (!ant_lua_resolve()) {
        snprintf(g_liveError, sizeof(g_liveError),
                 "thiếu symbol lua_*/il2cpp_*");
        snprintf(g_prepStatus, sizeof(g_prepStatus),
                 "Lua: thiếu symbol, chưa cho Bắt đầu");
        g_luaReady = NO;
        return NO;
    }
    snprintf(g_prepStatus, sizeof(g_prepStatus),
             "Lua: đã resolve, đang probe + đọc live...");
    ant_lua_runner_selftest();
    if (!g_luaRunnerReady) {
        snprintf(g_liveError, sizeof(g_liveError),
                 "probe Lua lỗi (xem log)");
        snprintf(g_prepStatus, sizeof(g_prepStatus),
                 "Lua: probe lỗi, chưa cho Bắt đầu");
        g_luaReady = NO;
        return NO;
    }
    g_luaReady = YES;
    g_luaReadyAt = (long long)time(NULL);
    int score = -1, castle = -1, status[64], progress[64];
    BOOL dailyOk = NO;
    for (int attempt = 1; attempt <= 3 && !dailyOk; attempt++) {
        dailyOk = ant_daily_state(&score, &castle, status, progress);
        ant_log_line("[AUTO] doc live Lua lan %d: %s acc=%s thanh=%d "
                     "diem=%d", attempt, dailyOk ? "OK" : "LOI",
                     g_playerId[0] ? g_playerId : "?", castle, score);
        if (!dailyOk && attempt < 3) usleep(500000);
    }
    if (!dailyOk) {
        g_liveValid = NO;
        snprintf(g_prepStatus, sizeof(g_prepStatus),
                 "Lua OK nhưng chưa đọc được live: %s", g_liveError);
        ant_log_line("[AUTO] doc live that bai: %s — khoa Bat dau",
                     g_liveError);
        return NO;
    }
    g_dailyScore = score; g_castleLevel = castle;
    memcpy(g_dailyStatus, status, sizeof(status));
    memcpy(g_dailyProgress, progress, sizeof(progress));
    g_dailyRead = YES;
    g_otherRead = YES;
    snprintf(g_prepStatus, sizeof(g_prepStatus),
             "sẵn sàng: Lua + live tươi (acc %s, thành lv%d, điểm %d)",
             g_playerId, g_castleLevel, g_dailyScore);
    ant_log_line("[AUTO] doc live OK bang Lua: acc=%s thanh lv%d "
                 "diem %d", g_playerId, g_castleLevel, g_dailyScore);
    return g_liveValid;
}

// Chay tat ca muc da chon 3 tab, Lua-only. Luot dau cua script tai
// ve la canary: danger/KC giam/vi pham TX -> danh dau ban loi + quay
// ban truoc; xong sach -> ghi canary OK.
static void ant_run_selected(NSArray *dailyIds, NSArray *otherIds,
                             NSArray *eventIds) {
    int runScriptVersion = g_scriptVersion;
    g_canaryRun = runScriptVersion > 0 &&
        runScriptVersion != ant_script_canary_ok_version();
    g_canaryFailed = NO;
    g_canaryFailureReason[0] = 0;
    g_actionSinceCleanSnapshot = NO;
    if (g_canaryRun) {
        [[NSString stringWithFormat:@"%d", runScriptVersion]
            writeToFile:ant_script_path(@"script_canary_running.txt")
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
        ant_log_line("[SCRIPT] luot canary dau tien cua script v%d",
                     runScriptVersion);
    }
    ant_log_line("[AUTO] Lua-only: NV ngay x%lu, NV khac x%lu, "
                 "su kien x%lu (script v%d)",
                 (unsigned long)[dailyIds count],
                 (unsigned long)[otherIds count],
                 (unsigned long)[eventIds count], runScriptVersion);
    g_luaRunnerReady = YES;
    if (!g_autoStop) ant_lua_runner_selftest();
    if (!g_luaRunnerReady) {
        ant_log_line("[AUTO] probe Lua loi, khong chay (khong socket)");
        [[NSFileManager defaultManager] removeItemAtPath:
            ant_script_path(@"script_canary_running.txt") error:nil];
        g_canaryRun = NO;
        return;
    }
    g_luaReady = YES;
    g_luaReadyAt = (long long)time(NULL);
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
        if (!def) continue;
        if (!ant_item_has_flow(oid)) {
            ant_log_line("[AUTO] %s chua co luong Lua, khoa",
                         [oid UTF8String]);
            continue;
        }
        ant_auto_status("Đang làm: %s (Lua)...", def->name);
        ant_run_item_guarded(oid, 0, 0, 0);
        usleep(300000);
    }
    for (NSString *itemId in eventIds) {
        if (g_autoStop) break;
        if (!ant_item_has_flow(itemId)) {
            ant_log_line("[AUTO] %s chua co luong Lua, khoa",
                         [itemId UTF8String]);
            continue;
        }
        ant_auto_status("Sự kiện: %s (Lua)...", [itemId UTF8String]);
        ant_run_item_guarded(itemId, 0, 0, 0);
        usleep(200000);
    }
    if (g_canaryRun) {
        if (g_canaryFailed) {
            ant_script_mark_bad(runScriptVersion,
                                g_canaryFailureReason[0]
                                    ? g_canaryFailureReason
                                    : "loi that o luot dau");
        } else {
            [[NSString stringWithFormat:@"%d", runScriptVersion]
                writeToFile:ant_script_path(@"script_canary_ok.txt")
                 atomically:YES encoding:NSUTF8StringEncoding
                      error:nil];
            ant_log_line("[SCRIPT] canary v%d OK (luot dau sach)",
                         runScriptVersion);
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:
        ant_script_path(@"script_canary_running.txt") error:nil];
    g_canaryRun = NO;
    ant_log_ship_kick();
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

    CGFloat btnW = (w - 24 - 24) / 7;
    NSArray *ctrlNames = [NSArray arrayWithObjects:
        @"Chọn hết", @"Bỏ chọn", @"Đọc lại", @"Tìm Lua", @"Thử Lua",
        @"Cập nhật script", @"Log server", nil];
    SEL ctrlActions[7] = {@selector(selectAll), @selector(selectNone),
                          @selector(refreshLive), @selector(findLua),
                          @selector(tryLua), @selector(updateScript),
                          @selector(toggleLogShip)};
    for (int i = 0; i < 7; i++) {
        [_panel addSubview:ant_button(self, ctrlActions[i],
            [ctrlNames objectAtIndex:i],
            (CGRect){{12 + i * (btnW + 4), 284}, {btnW, 32}},
            ant_color(0.10, 0.30, 0.45, 1), i >= 5 ? 10 : 12)];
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
    __weak LCAntLegionTool *weakSelf = self;
    [[NSNotificationCenter defaultCenter]
        addObserverForName:@"AntScriptChecked" object:nil
        queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            LCAntLegionTool *tool = weakSelf;
            if (!tool || tool->_refreshing || g_autoRunning ||
                !tool->_panel || [tool->_panel isHidden]) return;
            ant_script_load_active();
            [tool rebuildRows];
            [tool renderList];
            [tool refreshStatus];
        }];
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
        @"Chuẩn bị: %@\n"
        @"Hook quan sát TX/RX: %@ · TX %ld / RX %ld\n"
        @"%@ · Kim cương: %@\n"
        @"Lua: %@ · Script v%d schema%d (%@)\n"
        @"Guard: %@\n%@ · %@",
        NSSTR(g_prepStatus),
        NSSTR(g_hookStatus), g_txCount, g_rxCount, liveLine,
        g_crystalBalance >= 0
            ? [NSString stringWithFormat:@"%lld", g_crystalBalance]
            : @"chưa đọc được",
        NSSTR(g_luaStatus), g_scriptVersion, g_scriptSchema,
        NSSTR(g_scriptStatus),
        NSSTR(g_guardStatus),
        NSSTR(g_logShipStatus), NSSTR(g_autoStatus)]];
    [_startBtn setTitle:g_autoRunning ? @"■ Dừng (vẫn nhận điểm cuối lượt)"
                                      : @"▶ Bắt đầu"
               forState:UIControlStateNormal];
    [_startBtn setBackgroundColor:g_autoRunning
        ? ant_color(0.45, 0.16, 0.16, 1)
        : (g_liveValid && g_luaReady
               ? ant_color(0.16, 0.42, 0.24, 1)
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
        ant_lua_step_load_last();
        [window bringSubviewToFront:_panel];
        [self refreshStatus];
        [self preparePanel]; // tu tim/ket noi Lua + doc live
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

// Mo panel/Doc lai: single-flight chuan bi tung nac — nap script,
 // kiem tra cap nhat ngam, gan hook quan sat, resolve Lua/fetch
 // state/probe, poll live model, rebuild rows. Bat dau chi khi
 // Lua + live tuoi (gate o startStop).
- (void)preparePanel {
    if (_refreshing || g_prepRunning || g_autoRunning) return;
    if (!g_hookInstalled) ant_install_hooks(); // rebinding live-safe
    _refreshing = YES;
    g_prepRunning = YES;
    g_autoRunning = YES; // chan Bat dau chong luc chuan bi
    snprintf(g_prepStatus, sizeof(g_prepStatus),
             "đang nạp script + kiểm tra cập nhật ngầm...");
    ant_auto_status("Đang chuẩn bị: script, Lua, live...");
    [self refreshStatus];
    dispatch_async(dispatch_get_global_queue(
        DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        ant_script_load_active();
        ant_script_check(NO);
        ant_script_load_active(); // kich hoat pending vua tai, truoc khi dung rows
        ant_log_ship_kick();
        snprintf(g_prepStatus, sizeof(g_prepStatus),
                 "script v%d, đang tìm/kết nối Lua...",
                 g_scriptVersion);
        BOOL liveOk = ant_refresh_live();
        g_autoRunning = NO;
        g_prepRunning = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            _refreshing = NO;
            if (liveOk)
                ant_auto_status("Sẵn sàng: acc %s, thành lv%d, "
                                "điểm %d (Lua-only)",
                                g_playerId, g_castleLevel,
                                g_dailyScore);
            else
                ant_auto_status("Chưa sẵn sàng: %s. Vào thành, "
                                "bấm Đọc lại — chưa cho Bắt đầu",
                                g_liveError);
            [self rebuildRows];
            [self renderList];
            [self refreshStatus];
        });
    });
}
- (void)refreshLive { [self preparePanel]; }
- (void)toggleLogShip {
    ant_log_ship_set_enabled(!ant_log_ship_enabled());
    ant_auto_status("Log server: %s (công tắc native)",
                    ant_log_ship_enabled() ? "bật" : "tắt");
    [self refreshStatus];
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
    long long luaAge = g_luaReadyAt > 0
        ? (long long)time(NULL) - g_luaReadyAt : 999999;
    if (!g_luaReady || luaAge > 180 || !g_liveValid ||
        !g_playerId[0] || g_castleLevel < 0 ||
        g_dailyScore < 0 || liveAge > 180) {
        ant_auto_status("Chưa cho Bắt đầu: Lua/live chưa tươi "
                        "(%s). Đang chuẩn bị lại...",
                        g_liveError[0] ? g_liveError : "dữ liệu cũ");
        ant_log_line("[AUTO] chan Bat dau: luaReady=%d tuoiLua=%llds "
                     "liveValid=%d acc=%s thanh=%d diem=%d "
                     "tuoiLive=%llds loi=%s",
                     g_luaReady, luaAge, g_liveValid,
                     g_playerId[0] ? g_playerId : "?",
                     g_castleLevel, g_dailyScore, liveAge, g_liveError);
        [self refreshStatus];
        [self preparePanel];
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
                                    ? "Đã dừng, đã nhận điểm cuối lượt (panel)"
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
    ant_log_line("[AntTweak] init native v2 Lua-only panel 3 tab (iContainer) bundle=%s log=%s",
                 bid, g_logPath);
    if (!g_controller) g_controller = [[LCAntLegionTool alloc] init];
    [g_controller ensureUI];
    ant_hook_load_last_step();
    ant_lua_step_load_last();
    ant_watchdog();
}

