// Ant Legion 8085 packet stream parser (pure C, shared by tweak + host test).
// TX packet: magic 91 20 13 14 | total-8 BE @4 | seq @8 | sn @12 |
// dest BE @16 | cmd BE @20 | 0 @24 | payload len BE @25 | JSON @29.
// RX header is longer (JSON observed ~offset 47 on Android) and the
// @25 field is not a usable RX payload length, so the parser frames by
// magic + total length and locates JSON from the first '{' at/after 24.
#pragma once
#if defined(__has_include) && __has_include(<stdint.h>) && __has_include(<stddef.h>) && __has_include(<string.h>) && __has_include(<stdlib.h>)
// Real SDK / host build (Xcode, host test): use the system headers.
// The manual declarations below clash with the SDK's fortified
// memcpy/memmove macros, so they must not be seen here.
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>
#else
// No iOS SDK on the Linux cross-build machine: define the
// fixed-width types and libc entry points ourselves.
typedef unsigned char uint8_t;
typedef unsigned short uint16_t;
typedef unsigned int uint32_t;
typedef int int32_t;
typedef unsigned long size_t;

extern void *memcpy(void *, const void *, size_t);
extern void *memmove(void *, const void *, size_t);
extern void *malloc(size_t);
extern void *realloc(void *, size_t);
extern void free(void *);
#endif

typedef struct {
    int32_t dest;
    int32_t cmd;
    uint32_t sn;
    const uint8_t *payload;
    int32_t payload_len;
} AntPacket;

typedef void (*AntPacketCallback)(void *ctx, const AntPacket *pkt);

typedef struct {
    uint8_t *buf;
    size_t len;
    size_t cap;
} AntStream;

static inline uint32_t ant_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline int ant_is_magic(const uint8_t *p) {
    return p[0] == 0x91 && p[1] == 0x20 && p[2] == 0x13 && p[3] == 0x14;
}

// Feed raw TCP bytes (any fragmentation/coalescing). Calls cb per full packet.
static inline void ant_stream_feed(AntStream *s, const uint8_t *data, size_t n,
                                   AntPacketCallback cb, void *ctx) {
    if (n == 0) return;
    if (s->len + n > s->cap) {
        size_t cap = s->cap ? s->cap : 8192;
        while (cap < s->len + n) cap *= 2;
        if (cap > 8 * 1024 * 1024) { s->len = 0; return; } // runaway: resync
        uint8_t *nb = (uint8_t *)realloc(s->buf, cap);
        if (!nb) { s->len = 0; return; }
        s->buf = nb; s->cap = cap;
    }
    memcpy(s->buf + s->len, data, n);
    s->len += n;

    for (;;) {
        // resync to magic
        size_t i = 0;
        while (i + 4 <= s->len && !ant_is_magic(s->buf + i)) i++;
        if (i > 0) {
            memmove(s->buf, s->buf + i, s->len - i);
            s->len -= i;
        }
        if (s->len < 29) return; // header incomplete
        uint32_t total = ant_be32(s->buf + 4) + 8;
        if (total < 29 || total > 4 * 1024 * 1024) {
            // bogus header: drop one byte and resync
            memmove(s->buf, s->buf + 1, s->len - 1);
            s->len -= 1;
            continue;
        }
        if (s->len < total) return; // packet incomplete
        AntPacket pkt;
        pkt.sn = ant_be32(s->buf + 12);
        pkt.dest = (int32_t)ant_be32(s->buf + 16);
        pkt.cmd = (int32_t)ant_be32(s->buf + 20);
        // TX JSON starts @29 with length @25. RX JSON starts later
        // (~47) and @25 is not its length. Prefer the declared TX
        // layout when it fits exactly; otherwise scan for JSON.
        uint32_t plen = ant_be32(s->buf + 25);
        if (29 + plen == total) {
            pkt.payload = s->buf + 29;
            pkt.payload_len = (int32_t)plen;
        } else {
            size_t js = 24;
            while (js < total && s->buf[js] != '{') js++;
            if (js >= total) {
                pkt.payload = s->buf + total;
                pkt.payload_len = 0;
            } else {
                size_t je = total;
                while (je > js && s->buf[je - 1] != '}') je--;
                pkt.payload = s->buf + js;
                pkt.payload_len = (int32_t)((je > js ? je : total) - js);
            }
        }
        cb(ctx, &pkt);
        memmove(s->buf, s->buf + total, s->len - total);
        s->len -= total;
    }
}

// seq = fnvHash(packet[12:]) — FNV-1a variant, signed-byte XOR + avalanche.
static inline uint32_t ant_fnv_hash(const uint8_t *data, size_t n) {
    int32_t h = (int32_t)0x811C9DC5;
    for (size_t i = 0; i < n; i++) {
        int32_t sb = data[i] > 127 ? (int32_t)data[i] - 256 : data[i];
        h = (h ^ sb) * (int32_t)0x01000193;
    }
    h += h << 13; h ^= h >> 7; h += h << 3; h ^= h >> 17; h += h << 5;
    return (uint32_t)h;
}

static inline void ant_put_be32(uint8_t *p, uint32_t v) {
    p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}

// Build one packet into out (needs 29+payload_len bytes). Returns total size.
static inline size_t ant_build_packet(uint8_t *out, uint32_t sn, int32_t dest,
                                      int32_t cmd, const uint8_t *payload,
                                      size_t payload_len) {
    size_t total = 29 + payload_len;
    out[0] = 0x91; out[1] = 0x20; out[2] = 0x13; out[3] = 0x14;
    ant_put_be32(out + 4, (uint32_t)(total - 8));
    ant_put_be32(out + 12, sn);
    ant_put_be32(out + 16, (uint32_t)dest);
    ant_put_be32(out + 20, (uint32_t)cmd);
    out[24] = 0;
    ant_put_be32(out + 25, (uint32_t)payload_len);
    if (payload_len) memcpy(out + 29, payload, payload_len);
    ant_put_be32(out + 8, ant_fnv_hash(out + 12, total - 12));
    return total;
}
