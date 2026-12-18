/* "Screen" app for iPad 3 / iOS 9 (armv7), in plain C through the Objective-C runtime (same method as the Home app).
 * Receives a computer's screen over Wi-Fi: a raw H.264 video stream (Annex B) on TCP port 5000,
 * sent by ffmpeg (see send-screen.sh). Decoding is done by the iPad's video chip:
 * each frame is handed to an AVSampleBufferDisplayLayer, which decodes and shows it right away.
 * End of the stream: back to the dashboard (Home app) after a few seconds.
 * Built with build.sh. The C functions (network, CoreMedia...) are found with dlsym at launch. */
#include <objc/runtime.h>
#include <objc/message.h>

typedef struct { float x, y, w, h; } Rect;
typedef signed char BOOL_;
typedef unsigned char u8;
typedef unsigned long sz;

#define SEL(n)      sel_registerName(n)
#define CLS(n)      ((id)objc_getClass(n))
#define M0(o, s)            ((id (*)(id, SEL))objc_msgSend)(o, SEL(s))
#define M1(o, s, a)         ((id (*)(id, SEL, id))objc_msgSend)(o, SEL(s), a)
#define MB(o, s, b)         ((void (*)(id, SEL, BOOL_))objc_msgSend)(o, SEL(s), b)
#define MU(o, s, u)         ((void (*)(id, SEL, unsigned long))objc_msgSend)(o, SEL(s), u)
#define MRECT(o, s, r)      ((id (*)(id, SEL, Rect))objc_msgSend)(o, SEL(s), r)
#define MAIN(o, s, a)       ((void (*)(id, SEL, SEL, id, BOOL_))objc_msgSend)(o, SEL("performSelectorOnMainThread:withObject:waitUntilDone:"), SEL(s), a, 0)

extern int UIApplicationMain(int argc, char *argv[], id principalClassName, id delegateClassName);
extern void *dlopen(const char *path, int mode);
extern void *dlsym(void *handle, const char *symbol);
#define RTLD_DEFAULT_ ((void *)-2)
#define PORT 5000

/* ---- C functions found at launch ---- */
static int  (*p_socket)(int, int, int);
static int  (*p_bind)(int, const void *, unsigned);
static int  (*p_listen)(int, int);
static int  (*p_accept)(int, void *, unsigned *);
static long (*p_read)(int, void *, sz);
static int  (*p_close)(int);
static int  (*p_setsockopt)(int, int, int, const void *, unsigned);
static void *(*p_malloc)(sz);
static void (*p_free)(void *);
static int  (*p_pthread_create)(void *, void *, void *(*)(void *), void *);
static int  (*p_getifaddrs)(void **);
static void (*p_freeifaddrs)(void *);
static char *(*p_inet_ntoa)(unsigned);
static int  (*p_snprintf)(char *, sz, const char *, ...);
/* CoreMedia / CoreFoundation */
static int  (*p_FmtCreate)(void *, sz, const u8 *const *, const sz *, int, void **);
static int  (*p_BlockCreate)(void *, void *, sz, void *, void *, sz, sz, unsigned, void **);
static int  (*p_SampleCreate)(void *, void *, u8, void *, void *, void *, long, long, void *, long, const sz *, void **);
static void *(*p_Attach)(void *, u8);
static void *(*p_ArrayAt)(void *, long);
static void (*p_DictSet)(void *, const void *, const void *);
static void (*p_CFRelease)(void *);
static void *k_True, *k_DisplayNow;
static int  (*p_open)(const char *, int, ...);
static long (*p_write)(int, const void *, sz);
static int gLog = -1;
/* debug log: /tmp/screen.log */
static void logf_(const char *fmt, long a, long b) {
    char t[200]; int n;
    if (gLog < 0) gLog = p_open("/tmp/screen.log", 0x0001 | 0x0200 | 0x0008, 0644);   /* O_WRONLY|O_CREAT|O_APPEND */
    n = p_snprintf(t, sizeof t, fmt, a, b);
    if (gLog >= 0 && n > 0) p_write(gLog, t, n);
}

static void bindAll(void) {
    void *d = RTLD_DEFAULT_;
    void *cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", 1);
    dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 1);
    dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", 1);
    p_socket = dlsym(d, "socket"); p_bind = dlsym(d, "bind"); p_listen = dlsym(d, "listen");
    p_accept = dlsym(d, "accept"); p_read = dlsym(d, "read"); p_close = dlsym(d, "close");
    p_setsockopt = dlsym(d, "setsockopt"); p_malloc = dlsym(d, "malloc"); p_free = dlsym(d, "free");
    p_pthread_create = dlsym(d, "pthread_create"); p_getifaddrs = dlsym(d, "getifaddrs");
    p_freeifaddrs = dlsym(d, "freeifaddrs"); p_inet_ntoa = dlsym(d, "inet_ntoa"); p_snprintf = dlsym(d, "snprintf");
    p_FmtCreate = dlsym(cm, "CMVideoFormatDescriptionCreateFromH264ParameterSets");
    p_BlockCreate = dlsym(cm, "CMBlockBufferCreateWithMemoryBlock");
    p_SampleCreate = dlsym(cm, "CMSampleBufferCreate");
    p_Attach = dlsym(cm, "CMSampleBufferGetSampleAttachmentsArray");
    p_ArrayAt = dlsym(d, "CFArrayGetValueAtIndex"); p_DictSet = dlsym(d, "CFDictionarySetValue");
    p_CFRelease = dlsym(d, "CFRelease");
    p_open = dlsym(d, "open"); p_write = dlsym(d, "write");
    k_True = *(void **)dlsym(d, "kCFBooleanTrue");
    k_DisplayNow = *(void **)dlsym(cm, "kCMSampleAttachmentKey_DisplayImmediately");
}

static id nsstr(const char *s) { return ((id (*)(id, SEL, const char *))objc_msgSend)(CLS("NSString"), SEL("stringWithUTF8String:"), s); }
static void cpy(u8 *d, const u8 *s, sz n) { while (n--) *d++ = *s++; }
static void mov(u8 *d, const u8 *s, sz n) { while (n--) *d++ = *s++; }   /* d < s: forward copy is safe */

static id gWindow, gLayer, gLabel, gDel;
static volatile int gStreams = 0;

/* the iPad's Wi-Fi address (en0), shown on the waiting screen */
static void wifiAddr(char *out, sz n) {
    void *list = 0, *it;
    out[0] = 0;
    if (!p_getifaddrs || p_getifaddrs(&list) != 0) return;
    for (it = list; it; it = *(void **)it) {
        const char *name = ((char **)it)[1];
        u8 *sa = ((u8 **)it)[3];
        if (sa && sa[1] == 2 && name && name[0] == 'e' && name[1] == 'n' && name[2] == '0' && !name[3]) {
            unsigned a; cpy((u8 *)&a, sa + 4, 4);
            p_snprintf(out, n, "%s", p_inet_ntoa(a));
        }
    }
    p_freeifaddrs(list);
}

/* ---- waiting screen (main thread) ---- */
static void showWaiting(id self, SEL _cmd) {
    char ip[64], msg[400];
    wifiAddr(ip, sizeof ip);
    p_snprintf(msg, sizeof msg, "Screen ready\n\nComputer: %s  ·  port %d\nPhone (Larix): rtmp://%s/live/screen\n\nStart sending", ip[0] ? ip : "no Wi-Fi", PORT, ip[0] ? ip : "?");
    M1(gLabel, "setText:", nsstr(msg));
    MB(gLabel, "setHidden:", 0);
}
static void hideWaiting(id self, SEL _cmd) { MB(gLabel, "setHidden:", 1); }
static void flushLayer(id self, SEL _cmd) { M0(gLayer, "flushAndRemoveImage"); }
/* end of sending: back to the dashboard if nothing resumes within 4 s */
static void maybeBack(id self, SEL _cmd, id n) {
    if (gStreams != ((int (*)(id, SEL))objc_msgSend)(n, SEL("intValue"))) return;
    id app = M0(CLS("UIApplication"), "sharedApplication");
    M1(app, "openURL:", M1(CLS("NSURL"), "URLWithString:", nsstr("kiosk://screen/back")));
}
static void streamEnded(id self, SEL _cmd, id n) {
    showWaiting(self, 0);
    ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("maybeBack:"), n, 4.0);
}

/* ---- decoding: H.264 NAL units -> samples for the display layer ---- */
static u8 gSps[256], gPps[256];
static sz gSpsLen = 0, gPpsLen = 0;
static void *gFmt = 0;
static int gFrames = 0;

/* hands a frame (length-prefixed NAL units, allocated memory) to the display layer */
static void submit(u8 *mem, sz total) {
    void *block = 0, *sample = 0;
    if (p_BlockCreate(0, mem, total, 0, 0, 0, total, 0, &block) != 0) { p_free(mem); return; }
    if (p_SampleCreate(0, block, 1, 0, 0, gFmt, 1, 0, 0, 1, &total, &sample) == 0) {
        void *arr = p_Attach(sample, 1);
        if (arr) p_DictSet(p_ArrayAt(arr, 0), k_DisplayNow, k_True);
        /* the layer fails if the app was sent to the background: flush it, the picture comes back at the next key frame */
        if (((long (*)(id, SEL))objc_msgSend)(gLayer, SEL("status")) == 2) M0(gLayer, "flush");
        if (gFrames < 5 || gFrames % 100 == 0) logf_("image %ld statut %ld\n", gFrames, ((long (*)(id, SEL))objc_msgSend)(gLayer, SEL("status")));
        M1(gLayer, "enqueueSampleBuffer:", (id)sample);
        p_CFRelease(sample);
        if (gFrames++ == 0) MAIN(gDel, "hideWaiting", (id)0);
    }
    p_CFRelease(block);
}
#define PEND (2 * 1024 * 1024)
static u8 *gPend = 0;
static sz gPendLen = 0;
static int gMulti = 0;
static void flushFrame(void) {
    if (!gPendLen || !gFmt) { gPendLen = 0; return; }
    u8 *mem = p_malloc(gPendLen);
    if (mem) { cpy(mem, gPend, gPendLen); submit(mem, gPendLen); }
    gPendLen = 0;
}

static int same(const u8 *a, sz an, const u8 *b, sz bn) { sz i; if (an != bn) return 0; for (i = 0; i < an; i++) if (a[i] != b[i]) return 0; return 1; }

static void handleNal(const u8 *nal, sz n) {
    int type = nal[0] & 0x1f;
    if (type == 7 || type == 8) {
        if (gPendLen) flushFrame();
        u8 *dst = type == 7 ? gSps : gPps; sz *len = type == 7 ? &gSpsLen : &gPpsLen;
        if (n > sizeof gSps || same(dst, *len, nal, n)) return;
        cpy(dst, nal, n); *len = n;
        if (gSpsLen && gPpsLen) {
            const u8 *ps[2] = { gSps, gPps }; sz ls[2] = { gSpsLen, gPpsLen };
            void *f = 0;
            int e = p_FmtCreate(0, 2, ps, ls, 4, &f);
            logf_("format sps=%ld err=%ld\n", (long)gSpsLen, e);
            if (e == 0) { if (gFmt) p_CFRelease(gFmt); gFmt = f; }
        }
        return;
    }
    if (type != 1 && type != 5) { if (gPendLen) flushFrame(); return; }
    if (!gFmt) return;
    /* a frame can arrive in several slices (PC encoders): the first slice of a frame
       a first_mb_in_slice = 0, i.e. the first bit after the header is 1 */
    int first = (nal[1] & 0x80) != 0;
    if (!first) gMulti = 1;
    if (!gMulti) {
        u8 *mem = p_malloc(n + 4);
        if (!mem) return;
        mem[0] = (u8)(n >> 24); mem[1] = (u8)(n >> 16); mem[2] = (u8)(n >> 8); mem[3] = (u8)n;
        cpy(mem + 4, nal, n);
        submit(mem, n + 4);
        return;
    }
    if (first && gPendLen) flushFrame();
    if (!gPend) gPend = p_malloc(PEND);
    if (!gPend || gPendLen + n + 4 > PEND) { gPendLen = 0; return; }
    u8 *d = gPend + gPendLen;
    d[0] = (u8)(n >> 24); d[1] = (u8)(n >> 16); d[2] = (u8)(n >> 8); d[3] = (u8)n;
    cpy(d + 4, nal, n);
    gPendLen += n + 4;
}

/* ---- network: one sender at a time, splitting the Annex B stream (00 00 01 / 00 00 00 01) ---- */
#define BUF (4 * 1024 * 1024)
static void *netThread(void *arg) {
    int s = p_socket(2, 1, 0), one = 1;
    p_setsockopt(s, 0xffff, 0x0004, &one, sizeof one);           /* SO_REUSEADDR */
    u8 addr[16] = { 16, 2, PORT >> 8, PORT & 0xff };              /* sockaddr_in: any address */
    if (p_bind(s, addr, 16) != 0 || p_listen(s, 1) != 0) return 0;
    u8 *buf = p_malloc(BUF);
    for (;;) {
        int c = p_accept(s, 0, 0);
        if (c < 0) continue;
        logf_("connexion %ld %ld\n", gStreams + 1, 0);
        p_setsockopt(c, 0xffff, 0x1022, &one, sizeof one);       /* SO_NOSIGPIPE */
        long tv[2] = { 4, 0 };                                    /* SO_RCVTIMEO: 4 s without data = sending is over */
        p_setsockopt(c, 0xffff, 0x1006, tv, sizeof tv);
        gStreams++; gFrames = 0; gSpsLen = gPpsLen = 0; gMulti = 0; gPendLen = 0;
        MAIN(gDel, "flushLayer", (id)0);
        sz len = 0, sc = 0, start = (sz)-1;       /* start: beginning of the current unit; sc: where to resume searching */
        for (;;) {
            if (len == BUF) { len = 0; sc = 0; start = (sz)-1; }   /* unreadable stream: start again from zero */
            long r = p_read(c, buf + len, BUF - len);
            if (r <= 0) break;
            len += r;
            id pool = M0(M0(CLS("NSAutoreleasePool"), "alloc"), "init");
            sz i;
            for (i = sc; i + 3 <= len; i++) {
                if (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1) {
                    if (start != (sz)-1) {
                        sz end = i;
                        while (end > start && buf[end - 1] == 0) end--;   /* zeros of a 4-byte start code */
                        if (end > start) handleNal(buf + start, end - start);
                    }
                    start = i + 3; i += 2;
                }
            }
            sc = i;
            M0(pool, "drain");
            /* only the current (incomplete) unit is kept at the head of the buffer */
            if (start != (sz)-1 && start > 0) {
                mov(buf, buf + start, len - start); len -= start;
                sc = sc > start ? sc - start : 0; start = 0;
            } else if (start == (sz)-1 && len > 3) {
                mov(buf, buf + len - 3, 3); len = 3; sc = 0;
            }
        }
        p_close(c);
        logf_("end, %ld frames\n", gFrames, 0);
        MAIN(gDel, "streamEnded:", ((id (*)(id, SEL, int))objc_msgSend)(CLS("NSNumber"), SEL("numberWithInt:"), gStreams));
    }
    return 0;
}


/* ================================================================ RTMP (Android phone, Larix Screencaster app)
 * Small RTMP server on port 1935: handshake, splitting into "chunks", answers to the commands
 * connect / createStream / publish, then the video messages (FLV/AVC): the configuration gives SPS and PPS,
 * each video message holds a whole frame (length-prefixed NAL units). Sound is ignored. */
#define RPORT 1935
static int readn(int c, u8 *b, sz n) { while (n) { long r = p_read(c, b, n); if (r <= 0) return 0; b += r; n -= r; } return 1; }
static int writen(int c, const u8 *b, sz n) { while (n) { long r = p_write(c, b, n); if (r <= 0) return 0; b += r; n -= r; } return 1; }
static unsigned be32(const u8 *p) { return (unsigned)p[0] << 24 | (unsigned)p[1] << 16 | (unsigned)p[2] << 8 | p[3]; }
static unsigned be24(const u8 *p) { return (unsigned)p[0] << 16 | (unsigned)p[1] << 8 | p[2]; }
static sz gOutChunk = 128;
/* sending a message: full header (type 0), then continuations (type 3) every gOutChunk bytes */
static void rtmpSend(int c, int cs, int type, unsigned sid, const u8 *data, sz len) {
    u8 h[12]; sz off = 0;
    h[0] = (u8)cs; h[1] = h[2] = h[3] = 0;
    h[4] = (u8)(len >> 16); h[5] = (u8)(len >> 8); h[6] = (u8)len; h[7] = (u8)type;
    h[8] = (u8)sid; h[9] = (u8)(sid >> 8); h[10] = (u8)(sid >> 16); h[11] = (u8)(sid >> 24);
    writen(c, h, 12);
    while (off < len) {
        sz n = len - off > gOutChunk ? gOutChunk : len - off;
        if (off) { u8 k = (u8)(0xC0 | cs); writen(c, &k, 1); }
        writen(c, data + off, n); off += n;
    }
    if (!len) return;
}
static void ctl32(int c, int type, unsigned v) { u8 b[4] = { (u8)(v >> 24), (u8)(v >> 16), (u8)(v >> 8), (u8)v }; rtmpSend(c, 2, type, 0, b, 4); }
/* --- AMF0 writing --- */
typedef struct { u8 b[512]; sz n; } Amf;
static void aStr(Amf *a, const char *s) { sz l = 0; while (s[l]) l++; a->b[a->n++] = 2; a->b[a->n++] = (u8)(l >> 8); a->b[a->n++] = (u8)l; cpy(a->b + a->n, (const u8 *)s, l); a->n += l; }
static void aKey(Amf *a, const char *s) { sz l = 0; while (s[l]) l++; a->b[a->n++] = (u8)(l >> 8); a->b[a->n++] = (u8)l; cpy(a->b + a->n, (const u8 *)s, l); a->n += l; }
static void aNum(Amf *a, const u8 *raw8) { a->b[a->n++] = 0; cpy(a->b + a->n, raw8, 8); a->n += 8; }
static void aNull(Amf *a) { a->b[a->n++] = 5; }
static void aObj(Amf *a) { a->b[a->n++] = 3; }
static void aEnd(Amf *a) { a->b[a->n++] = 0; a->b[a->n++] = 0; a->b[a->n++] = 9; }
static const u8 N0[8] = { 0 }, N1[8] = { 0x3F, 0xF0 }, N31[8] = { 0x40, 0x3F };

/* --- video: one FLV/AVC message --- */
static void rtmpVideo(const u8 *d, sz n) {
    if (n < 5 || (d[0] & 0x0f) != 7) return;                 /* 7 = AVC (H.264) */
    if (d[1] == 0) {                                          /* configuration: SPS and PPS */
        const u8 *p = d + 5, *e = d + n; int i, k;
        if (p + 6 > e) return;
        int ns = p[5] & 0x1f; p += 6;
        for (k = 0; k < 2; k++) {
            if (k == 1) { if (p >= e) return; ns = *p++; }
            for (i = 0; i < ns; i++) {
                if (p + 2 > e) return;
                sz l = (sz)p[0] << 8 | p[1]; p += 2;
                if (p + l > e) return;
                handleNal(p, l); p += l;
            }
        }
        logf_("rtmp : configuration recue\n", 0, 0);
        return;
    }
    if (d[1] != 1 || !gFmt) return;
    /* frame: keep the video slices (1 and 5), 4-byte lengths, in a single sample */
    u8 *mem = p_malloc(n + 64), *o = mem; const u8 *p = d + 5, *e = d + n;
    if (!mem) return;
    while (p + 4 <= e) {
        sz l = be32(p); p += 4;
        if (!l || p + l > e) break;
        int t = p[0] & 0x1f;
        if (t == 1 || t == 5) { o[0] = (u8)(l >> 24); o[1] = (u8)(l >> 16); o[2] = (u8)(l >> 8); o[3] = (u8)l; cpy(o + 4, p, l); o += l + 4; }
        else if (t == 7 || t == 8) handleNal(p, l);           /* some senders put SPS/PPS in the stream */
        p += l;
    }
    if (o > mem) submit(mem, (sz)(o - mem)); else p_free(mem);
}

/* --- AMF0 commands from the phone --- */
static void rtmpCommand(int c, const u8 *d, sz n, unsigned sid) {
    if (n < 3 || d[0] != 2) return;
    sz l = (sz)d[1] << 8 | d[2];
    if (3 + l + 9 > n) return;
    const u8 *name = d + 3, *txn = d + 3 + l + 1;            /* transaction number: 8 raw bytes, sent back as they are */
    char nm[32]; sz i; for (i = 0; i < l && i < 31; i++) nm[i] = (char)name[i]; nm[i] = 0;
    logf_("rtmp : commande %s\n", (long)nm, 0);
    Amf a; a.n = 0;
    #define IS(x) (l == sizeof(x) - 1 && same(name, l, (const u8 *)x, sizeof(x) - 1))
    if (IS("connect")) {
        ctl32(c, 5, 2500000);                                 /* window size */
        { u8 b[5] = { 0x00, 0x26, 0x25, 0xA0, 2 }; rtmpSend(c, 2, 6, 0, b, 5); }   /* bandwidth */
        ctl32(c, 1, 4096); gOutChunk = 4096;                  /* 4096-byte chunks */
        aStr(&a, "_result"); aNum(&a, txn);
        aObj(&a); aKey(&a, "fmsVer"); aStr(&a, "FMS/3,0,1,123"); aKey(&a, "capabilities"); aNum(&a, N31); aEnd(&a);
        aObj(&a); aKey(&a, "level"); aStr(&a, "status"); aKey(&a, "code"); aStr(&a, "NetConnection.Connect.Success");
        aKey(&a, "description"); aStr(&a, "Connection succeeded."); aKey(&a, "objectEncoding"); aNum(&a, N0); aEnd(&a);
        rtmpSend(c, 3, 20, 0, a.b, a.n);
    } else if (IS("createStream")) {
        aStr(&a, "_result"); aNum(&a, txn); aNull(&a); aNum(&a, N1);
        rtmpSend(c, 3, 20, 0, a.b, a.n);
    } else if (IS("publish")) {
        u8 sb[6] = { 0, 0, 0, 0, 0, 1 };                      /* start of stream 1 */
        rtmpSend(c, 2, 4, 0, sb, 6);
        aStr(&a, "onStatus"); aNum(&a, N0); aNull(&a);
        aObj(&a); aKey(&a, "level"); aStr(&a, "status"); aKey(&a, "code"); aStr(&a, "NetStream.Publish.Start");
        aKey(&a, "description"); aStr(&a, "Start publishing"); aEnd(&a);
        rtmpSend(c, 5, 20, 1, a.b, a.n);
    } else if (IS("releaseStream") || IS("FCPublish") || IS("getStreamLength")) {
        aStr(&a, "_result"); aNum(&a, txn); aNull(&a); a.b[a.n++] = 6;     /* undefined */
        rtmpSend(c, 3, 20, 0, a.b, a.n);
    }
    #undef IS
}

/* --- one RTMP connection --- */
#define NCS 320
typedef struct { unsigned len, type, sid, got; int ext; u8 *buf; } Cs;
static void rtmpSession(int c) {
    static Cs st[NCS];
    u8 h[1537], *hs = h; sz inChunk = 128;
    unsigned win = 0, total = 0, acked = 0; int i;
    gOutChunk = 128;
    for (i = 0; i < NCS; i++) { st[i].got = 0; st[i].len = 0; st[i].ext = 0; }
    /* handshake: C0 C1 -> S0 S1 S2 -> C2 */
    if (!readn(c, hs, 1537)) return;
    { u8 s0 = 3; writen(c, &s0, 1); }
    { u8 s1[1536]; for (i = 0; i < 1536; i++) s1[i] = (u8)(i * 7 + 13); for (i = 0; i < 8; i++) s1[i] = 0; writen(c, s1, 1536); }
    writen(c, hs + 1, 1536);
    if (!readn(c, hs, 1536)) return;
    logf_("rtmp: handshake ok\n", 0, 0);
    for (;;) {
        u8 b, x[11]; int fmt, cs;
        if (!readn(c, &b, 1)) break;
        total++;
        fmt = b >> 6; cs = b & 0x3f;
        if (cs == 0) { if (!readn(c, x, 1)) break; cs = 64 + x[0]; total++; }
        else if (cs == 1) { if (!readn(c, x, 2)) break; cs = 64 + x[0] + x[1] * 256; total += 2; }
        if (cs >= NCS) break;
        Cs *S = &st[cs];
        static const int hl[4] = { 11, 7, 3, 0 };
        if (hl[fmt]) {
            if (!readn(c, x, hl[fmt])) break;
            total += hl[fmt];
            unsigned ts = be24(x);
            if (fmt <= 1) { S->len = be24(x + 3); S->type = x[6]; }
            if (fmt == 0) S->sid = x[7] | x[8] << 8 | x[9] << 16 | (unsigned)x[10] << 24;
            S->ext = ts == 0xFFFFFF;
        }
        if (S->ext) { if (!readn(c, x, 4)) break; total += 4; }
        if (S->got == 0) {
            if (S->len > 4 * 1024 * 1024) break;
            if (S->buf) p_free(S->buf);
            S->buf = p_malloc(S->len ? S->len : 1);
            if (!S->buf) break;
        }
        sz n = S->len - S->got; if (n > inChunk) n = inChunk;
        if (n && !readn(c, S->buf + S->got, n)) break;
        S->got += n; total += n;
        if (win && total - acked >= win / 2) { ctl32(c, 3, total); acked = total; }
        if (S->got < S->len) continue;
        S->got = 0;
        id pool = M0(M0(CLS("NSAutoreleasePool"), "alloc"), "init");
        switch (S->type) {
            case 1: if (S->len >= 4) inChunk = be32(S->buf) & 0x7fffffff; break;
            case 5: if (S->len >= 4) win = be32(S->buf); break;
            case 20: rtmpCommand(c, S->buf, S->len, S->sid); break;
            case 17: if (S->len > 1) rtmpCommand(c, S->buf + 1, S->len - 1, S->sid); break;
            case 9: rtmpVideo(S->buf, S->len); break;
        }
        M0(pool, "drain");
    }
}

static void *rtmpThread(void *arg) {
    int s = p_socket(2, 1, 0), one = 1;
    p_setsockopt(s, 0xffff, 0x0004, &one, sizeof one);
    u8 addr[16] = { 16, 2, RPORT >> 8, RPORT & 0xff };
    if (p_bind(s, addr, 16) != 0 || p_listen(s, 1) != 0) { logf_("rtmp : port %ld indisponible\n", RPORT, 0); return 0; }
    for (;;) {
        int c = p_accept(s, 0, 0);
        if (c < 0) continue;
        p_setsockopt(c, 0xffff, 0x1022, &one, sizeof one);
        long tv[2] = { 30, 0 };                               /* the phone's screen may stay still: 30 s */
        p_setsockopt(c, 0xffff, 0x1006, tv, sizeof tv);
        gStreams++; gFrames = 0; gSpsLen = gPpsLen = 0; gMulti = 0; gPendLen = 0;
        logf_("rtmp : connexion %ld\n", gStreams, 0);
        MAIN(gDel, "flushLayer", (id)0);
        rtmpSession(c);
        p_close(c);
        logf_("rtmp : end, %ld frames\n", gFrames, 0);
        MAIN(gDel, "streamEnded:", ((id (*)(id, SEL, int))objc_msgSend)(CLS("NSNumber"), SEL("numberWithInt:"), gStreams));
    }
    return 0;
}

/* framing, changed with a tap: whole image (black bars) -> full screen (edges cropped) -> stretched.
   The choice is kept (NSUserDefaults "framing"). A small label shows it for 2 s. */
static int gMode = 0;
static id gHint;
static const char *kModes[3] = { "AVLayerVideoGravityResizeAspect", "AVLayerVideoGravityResizeAspectFill", "AVLayerVideoGravityResize" };
static const char *kNames[3] = { "Whole image", "Full screen (edges cropped)", "Full screen (stretched)" };
static void applyMode(void) {
    M1(gLayer, "setVideoGravity:", *(id *)dlsym(RTLD_DEFAULT_, kModes[gMode]));
}
static void hideHint(id self, SEL _cmd) { MB(gHint, "setHidden:", 1); }
static void tapped(id self, SEL _cmd, id g) {
    gMode = (gMode + 1) % 3;
    applyMode();
    id ud = M0(CLS("NSUserDefaults"), "standardUserDefaults");
    ((void (*)(id, SEL, long, id))objc_msgSend)(ud, SEL("setInteger:forKey:"), gMode, nsstr("framing"));
    M1(gHint, "setText:", nsstr(kNames[gMode]));
    MB(gHint, "setHidden:", 0);
    ((void (*)(id, SEL, id, SEL, id))objc_msgSend)(CLS("NSObject"), SEL("cancelPreviousPerformRequestsWithTarget:selector:object:"), self, SEL("hideHint"), (id)0);
    ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("hideHint"), (id)0, 2.0);
}

static BOOL_ didFinishLaunching(id self, SEL _cmd, id app, id opts) {
    bindAll();
    gDel = self;
    id screen = M0(CLS("UIScreen"), "mainScreen");
    Rect b;
    ((void (*)(Rect *, id, SEL))objc_msgSend_stret)(&b, screen, SEL("bounds"));
    gWindow = MRECT(M0(CLS("UIWindow"), "alloc"), "initWithFrame:", b);
    id vc = M0(M0(CLS("UIViewController"), "alloc"), "init");
    id view = MRECT(M0(CLS("UIView"), "alloc"), "initWithFrame:", b);
    M1(view, "setBackgroundColor:", M0(CLS("UIColor"), "blackColor"));
    M1(vc, "setView:", view);

    gLayer = M0(M0(CLS("AVSampleBufferDisplayLayer"), "alloc"), "init");
    ((void (*)(id, SEL, Rect))objc_msgSend)(gLayer, SEL("setFrame:"), b);
    gMode = (int)((long (*)(id, SEL, id))objc_msgSend)(M0(CLS("NSUserDefaults"), "standardUserDefaults"), SEL("integerForKey:"), nsstr("framing")) % 3;
    applyMode();
    M1(M0(view, "layer"), "addSublayer:", gLayer);
    id tap = ((id (*)(id, SEL, id, SEL))objc_msgSend)(M0(CLS("UITapGestureRecognizer"), "alloc"), SEL("initWithTarget:action:"), self, SEL("tapped:"));
    M1(view, "addGestureRecognizer:", tap);

    gLabel = MRECT(M0(CLS("UILabel"), "alloc"), "initWithFrame:", b);
    ((void (*)(id, SEL, long))objc_msgSend)(gLabel, SEL("setNumberOfLines:"), 0);
    ((void (*)(id, SEL, long))objc_msgSend)(gLabel, SEL("setTextAlignment:"), 1);
    M1(gLabel, "setTextColor:", ((id (*)(id, SEL, float, float))objc_msgSend)(CLS("UIColor"), SEL("colorWithWhite:alpha:"), 0.6f, 1.0f));
    M1(gLabel, "setFont:", ((id (*)(id, SEL, float))objc_msgSend)(CLS("UIFont"), SEL("systemFontOfSize:"), 30.0f));
    M1(view, "addSubview:", gLabel);
    Rect hr = { b.w / 2 - 220, b.h - 90, 440, 50 };
    gHint = MRECT(M0(CLS("UILabel"), "alloc"), "initWithFrame:", hr);
    ((void (*)(id, SEL, long))objc_msgSend)(gHint, SEL("setTextAlignment:"), 1);
    M1(gHint, "setTextColor:", M0(CLS("UIColor"), "whiteColor"));
    M1(gHint, "setBackgroundColor:", ((id (*)(id, SEL, float, float))objc_msgSend)(CLS("UIColor"), SEL("colorWithWhite:alpha:"), 0.0f, 0.6f));
    M1(gHint, "setFont:", ((id (*)(id, SEL, float))objc_msgSend)(CLS("UIFont"), SEL("systemFontOfSize:"), 22.0f));
    MB(gHint, "setHidden:", 1);
    M1(view, "addSubview:", gHint);

    M1(gWindow, "setRootViewController:", vc);
    M0(gWindow, "makeKeyAndVisible");
    MB(app, "setIdleTimerDisabled:", 1);
    MB(app, "setStatusBarHidden:", 1);
    showWaiting(self, 0);

    void *th;
    p_pthread_create(&th, 0, netThread, 0);
    p_pthread_create(&th, 0, rtmpThread, 0);
    return 1;
}
static void didBecomeActive(id self, SEL _cmd, id app) {
    MB(app, "setIdleTimerDisabled:", 1);
    if (!gFrames) showWaiting(self, 0);
    /* nobody sends anything within 2 minutes: back to the dashboard */
    ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("maybeBack:"),
        ((id (*)(id, SEL, int))objc_msgSend)(CLS("NSNumber"), SEL("numberWithInt:"), gStreams), 120.0);
}

int main(int argc, char *argv[]) {
    Class del = objc_allocateClassPair(objc_getClass("UIResponder"), "ScreenDelegate", 0);
    class_addMethod(del, SEL("application:didFinishLaunchingWithOptions:"), (IMP)didFinishLaunching, "c@:@@");
    class_addMethod(del, SEL("applicationDidBecomeActive:"), (IMP)didBecomeActive, "v@:@");
    class_addMethod(del, SEL("showWaiting"), (IMP)showWaiting, "v@:");
    class_addMethod(del, SEL("hideWaiting"), (IMP)hideWaiting, "v@:");
    class_addMethod(del, SEL("flushLayer"), (IMP)flushLayer, "v@:");
    class_addMethod(del, SEL("streamEnded:"), (IMP)streamEnded, "v@:@");
    class_addMethod(del, SEL("maybeBack:"), (IMP)maybeBack, "v@:@");
    class_addMethod(del, SEL("tapped:"), (IMP)tapped, "v@:@");
    class_addMethod(del, SEL("hideHint"), (IMP)hideHint, "v@:");
    objc_registerClassPair(del);
    M0(CLS("NSAutoreleasePool"), "new");
    return UIApplicationMain(argc, argv, (id)0, nsstr("ScreenDelegate"));
}
