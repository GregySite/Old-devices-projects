/* Mini kiosk app for iPad 3 / iOS 9 (armv7), in plain C through the Objective-C runtime.
 * Full screen, hidden status bar, landscape, loads http://127.0.0.1:8080/ and
 * reloads every 5 s while the local server does not answer.
 * Built with build.sh (Xcode's clang + hand-written armv7 symbol stubs). */
#include <objc/runtime.h>
#include <objc/message.h>

typedef struct { float x, y, w, h; } Rect;          /* 32-bit CGRect */
typedef signed char BOOL_;

#define SEL(n)      sel_registerName(n)
#define CLS(n)      ((id)objc_getClass(n))
#define M0(o, s)            ((id (*)(id, SEL))objc_msgSend)(o, SEL(s))
#define M1(o, s, a)         ((id (*)(id, SEL, id))objc_msgSend)(o, SEL(s), a)
#define MB(o, s, b)         ((void (*)(id, SEL, BOOL_))objc_msgSend)(o, SEL(s), b)
#define MU(o, s, u)         ((void (*)(id, SEL, unsigned long))objc_msgSend)(o, SEL(s), u)
#define MRECT(o, s, r)      ((id (*)(id, SEL, Rect))objc_msgSend)(o, SEL(s), r)

extern int UIApplicationMain(int argc, char *argv[], id principalClassName, id delegateClassName);
extern void *dlopen(const char *path, int mode);
extern void *dlsym(void *handle, const char *symbol);
#define RTLD_DEFAULT_ ((void *)-2)

static id gWindow, gWeb;
static const char *kURL = "http://127.0.0.1:8080/";

static id nsstr(const char *s) { return ((id (*)(id, SEL, const char *))objc_msgSend)(CLS("NSString"), SEL("stringWithUTF8String:"), s); }

/* Alert sound: "playback" audio session, which rings even when the silent switch is on
   (AVFoundation is loaded on demand, then the AVAudioSession class is looked up by name). */
static void setupAudio(void) {
    dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 1);
    id session = M0(CLS("AVAudioSession"), "sharedInstance");
    if (!session) return;
    ((BOOL_ (*)(id, SEL, id, id *))objc_msgSend)(session, SEL("setCategory:error:"), nsstr("AVAudioSessionCategoryPlayback"), (id *)0);
    ((BOOL_ (*)(id, SEL, BOOL_, id *))objc_msgSend)(session, SEL("setActive:error:"), 1, (id *)0);
}

static void loadPage(void) {
    id url = M1(CLS("NSURL"), "URLWithString:", nsstr(kURL));
    id req = M1(CLS("NSURLRequest"), "requestWithURL:", url);
    M1(gWeb, "loadRequest:", req);
}

/* called by the fallback timer: reloads if the server was not ready */
static void retryLoad(id self, SEL _cmd) { loadPage(); }

static void scheduleRetry(id self) {
    ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("retryLoad"), (id)0, 5.0);
}

static void webDidFail(id self, SEL _cmd, id webView, id error) { scheduleRetry(self); }

/* ------------------------------------------------------------------ presence through the camera
 * The front camera films at very low resolution (192 x 144); twice a second, the image is reduced
 * to a 16 x 12 grid of average brightness values and compared with the previous one. If enough cells change,
 * the page is told (window.kioskMotion). Nothing is recorded or sent: everything stays in memory. */
#define GW 16
#define GH 12
static int gPrev[GW * GH], gHavePrev = 0;
static double gLastFrame = 0, gLastNotify = 0;
static id gSession = 0;
static void *(*pImageBuffer)(void *);
static int (*pLock)(void *, unsigned long long);
static int (*pUnlock)(void *, unsigned long long);
static void *(*pBase)(void *, unsigned long);
static unsigned long (*pBpr)(void *, unsigned long), (*pPW)(void *, unsigned long), (*pPH)(void *, unsigned long);
static double (*pNow)(void);
static void *(*pQueue)(const char *, void *);

static void jsCall(const char *js) { M1(gWeb, "stringByEvaluatingJavaScriptFromString:", nsstr(js)); }
static void notifyMotion(id self, SEL _cmd) { jsCall("window.kioskMotion && kioskMotion()"); }
static void reportCam(id self, SEL _cmd, id msg) {
    id js = ((id (*)(id, SEL, id, id))objc_msgSend)(CLS("NSString"), SEL("stringWithFormat:"), nsstr("window.kioskCam && kioskCam('%@')"), msg);
    M1(gWeb, "stringByEvaluatingJavaScriptFromString:", js);
}
static void camStatus(id self, const char *s) {
    ((void (*)(id, SEL, SEL, id, BOOL_))objc_msgSend)(self, SEL("performSelectorOnMainThread:withObject:waitUntilDone:"), SEL("reportCam:"), nsstr(s), 0);
}

static void didOutput(id self, SEL _cmd, id output, void *sbuf, id conn) {
    double now = pNow();
    if (now - gLastFrame < 0.5) return;                       /* at most 2 analyses per second */
    gLastFrame = now;
    void *pb = pImageBuffer(sbuf);
    if (!pb) return;
    pLock(pb, 1);
    unsigned char *y = (unsigned char *)pBase(pb, 0);
    unsigned long bpr = pBpr(pb, 0), w = pPW(pb, 0), h = pPH(pb, 0);
    int cur[GW * GH], gx, gy, changed = 0;
    if (!y || w < GW || h < GH) { pUnlock(pb, 1); return; }
    for (gy = 0; gy < GH; gy++) for (gx = 0; gx < GW; gx++) {
        unsigned long x0 = gx * w / GW, x1 = (gx + 1) * w / GW, y0 = gy * h / GH, y1 = (gy + 1) * h / GH, xx, yy, n = 0, sum = 0;
        for (yy = y0; yy < y1; yy += 2) for (xx = x0; xx < x1; xx += 2) { sum += y[yy * bpr + xx]; n++; }
        cur[gy * GW + gx] = n ? (int)(sum / n) : 0;
    }
    pUnlock(pb, 1);
    for (gx = 0; gx < GW * GH; gx++) {
        int d = cur[gx] - gPrev[gx];
        if (gHavePrev && (d > 18 || d < -18)) changed++;
        gPrev[gx] = cur[gx];
    }
    gHavePrev = 1;
    if (changed >= 4 && now - gLastNotify > 1.0) {             /* at least 4 cells out of 192 have changed */
        gLastNotify = now;
        ((void (*)(id, SEL, SEL, id, BOOL_))objc_msgSend)(self, SEL("performSelectorOnMainThread:withObject:waitUntilDone:"), SEL("notifyMotion"), (id)0, 0);
    }
}
static void camRun(id self, SEL _cmd) { M0(gSession, "startRunning"); camStatus(self, "ok"); }
static void camHalt(id self, SEL _cmd) { M0(gSession, "stopRunning"); camStatus(self, "off"); }

static void startCam(id self) {
    if (!pImageBuffer) {
        void *cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", 1);
        void *cv = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", 1);
        void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 1);
        pImageBuffer = dlsym(cm, "CMSampleBufferGetImageBuffer");
        pLock = dlsym(cv, "CVPixelBufferLockBaseAddress");   pUnlock = dlsym(cv, "CVPixelBufferUnlockBaseAddress");
        pBase = dlsym(cv, "CVPixelBufferGetBaseAddressOfPlane"); pBpr = dlsym(cv, "CVPixelBufferGetBytesPerRowOfPlane");
        pPW = dlsym(cv, "CVPixelBufferGetWidthOfPlane");      pPH = dlsym(cv, "CVPixelBufferGetHeightOfPlane");
        pNow = dlsym(cf, "CFAbsoluteTimeGetCurrent");
        pQueue = dlsym(RTLD_DEFAULT_, "dispatch_queue_create");
        if (!pImageBuffer || !pLock || !pUnlock || !pBase || !pBpr || !pPW || !pPH || !pNow || !pQueue) { camStatus(self, "nolib"); pImageBuffer = 0; return; }
    }
    if (gSession) { ((void (*)(id, SEL, SEL, id))objc_msgSend)(self, SEL("performSelectorInBackground:withObject:"), SEL("camRun"), (id)0); return; }
    id devs = M1(CLS("AVCaptureDevice"), "devicesWithMediaType:", nsstr("vide"));    /* AVMediaTypeVideo */
    unsigned long i, n = devs ? ((unsigned long (*)(id, SEL))objc_msgSend)(devs, SEL("count")) : 0;
    id front = 0;
    for (i = 0; i < n; i++) {
        id d = ((id (*)(id, SEL, unsigned long))objc_msgSend)(devs, SEL("objectAtIndex:"), i);
        if (((long (*)(id, SEL))objc_msgSend)(d, SEL("position")) == 2) front = d;       /* front camera */
    }
    if (!front) { camStatus(self, "nocam"); return; }
    id input = ((id (*)(id, SEL, id, id *))objc_msgSend)(CLS("AVCaptureDeviceInput"), SEL("deviceInputWithDevice:error:"), front, (id *)0);
    if (!input) { camStatus(self, "denied"); return; }
    id sess = M0(M0(CLS("AVCaptureSession"), "alloc"), "init");
    M1(sess, "setSessionPreset:", nsstr("AVCaptureSessionPresetLow"));
    if (((BOOL_ (*)(id, SEL, id))objc_msgSend)(sess, SEL("canAddInput:"), input)) M1(sess, "addInput:", input);
    id out = M0(M0(CLS("AVCaptureVideoDataOutput"), "alloc"), "init");
    id fmt = ((id (*)(id, SEL, unsigned int))objc_msgSend)(CLS("NSNumber"), SEL("numberWithUnsignedInt:"), 875704422u);   /* '420f' */
    M1(out, "setVideoSettings:", ((id (*)(id, SEL, id, id))objc_msgSend)(CLS("NSDictionary"), SEL("dictionaryWithObject:forKey:"), fmt, nsstr("PixelFormatType")));
    MB(out, "setAlwaysDiscardsLateVideoFrames:", 1);
    ((void (*)(id, SEL, id, void *))objc_msgSend)(out, SEL("setSampleBufferDelegate:queue:"), self, pQueue("cam", 0));
    if (((BOOL_ (*)(id, SEL, id))objc_msgSend)(sess, SEL("canAddOutput:"), out)) M1(sess, "addOutput:", out);
    gSession = sess;
    gHavePrev = 0;
    ((void (*)(id, SEL, SEL, id))objc_msgSend)(self, SEL("performSelectorInBackground:withObject:"), SEL("camRun"), (id)0);
}
static void stopCam(id self) {
    if (gSession) ((void (*)(id, SEL, SEL, id))objc_msgSend)(self, SEL("performSelectorInBackground:withObject:"), SEL("camHalt"), (id)0);
}

/* brightness driven by the page: kiosk://bright/0 (sleep), kiosk://bright/restore (previous value) */
static float gSavedBright = -1;
static void setBright(const char *what, id path) {
    id screen = M0(CLS("UIScreen"), "mainScreen");
    float cur = ((float (*)(id, SEL))objc_msgSend)(screen, SEL("brightness"));
    if (what[0] == 'r') { if (gSavedBright >= 0) { ((void (*)(id, SEL, float))objc_msgSend)(screen, SEL("setBrightness:"), gSavedBright); gSavedBright = -1; } return; }
    int v = ((int (*)(id, SEL))objc_msgSend)(M0(path, "lastPathComponent"), SEL("intValue"));
    if (gSavedBright < 0) gSavedBright = cur;
    ((void (*)(id, SEL, float))objc_msgSend)(screen, SEL("setBrightness:"), (v < 0 ? 0 : v > 100 ? 100 : v) / 100.0f);
}

/* battery: the page asks kiosk://battery, the app answers with window.kioskBattery(percent, state)
   (state: 0 unknown, 1 on battery, 2 charging, 3 full and plugged in). */
static void reportBattery(id self, SEL _cmd) {
    id dev = M0(CLS("UIDevice"), "currentDevice");
    float lvl = ((float (*)(id, SEL))objc_msgSend)(dev, SEL("batteryLevel"));
    int st = ((int (*)(id, SEL))objc_msgSend)(dev, SEL("batteryState"));
    int pct = lvl < 0 ? -1 : (int)(lvl * 100.0f + 0.5f);
    id js = ((id (*)(id, SEL, id, int, int))objc_msgSend)(CLS("NSString"), SEL("stringWithFormat:"),
             nsstr("window.kioskBattery && kioskBattery(%d, %d)"), pct, st);
    M1(gWeb, "stringByEvaluatingJavaScriptFromString:", js);
}

/* screen always on or not: driven by the page through kiosk://screen/on and kiosk://screen/off */
static BOOL_ gKeepAwake = 1;
#define MEQ(o, s)  ((BOOL_ (*)(id, SEL, id))objc_msgSend)(o, SEL("isEqualToString:"), nsstr(s))
static BOOL_ shouldStartLoad(id self, SEL _cmd, id webView, id request, int navType) {
    id url = M0(request, "URL");
    id scheme = M0(url, "scheme");
    if (!scheme || !MEQ(scheme, "kiosk")) return 1;
    id path = M0(url, "path");
    id host = M0(url, "host");
    id app = M0(CLS("UIApplication"), "sharedApplication");
    if (host && MEQ(host, "cam")) {
        if (path && MEQ(path, "/on")) startCam(self);
        if (path && MEQ(path, "/off")) stopCam(self);
        return 0;
    }
    if (host && MEQ(host, "battery")) {
        ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("reportBattery"), (id)0, 0.1);
        return 0;
    }
    if (host && MEQ(host, "bright")) {
        if (path && MEQ(path, "/restore")) setBright("restore", path); else if (path) setBright("set", path);
        return 0;
    }
    if (path && MEQ(path, "/on"))  { gKeepAwake = 1; MB(app, "setIdleTimerDisabled:", 1); }
    if (path && MEQ(path, "/off")) { gKeepAwake = 0; MB(app, "setIdleTimerDisabled:", 0); }
    if (path && MEQ(path, "/reload")) loadPage();
    return 0;
}

static BOOL_ didFinishLaunching(id self, SEL _cmd, id app, id opts) {
    id screen = M0(CLS("UIScreen"), "mainScreen");
    Rect b;
    ((void (*)(Rect *, id, SEL))objc_msgSend_stret)(&b, screen, SEL("bounds"));

    gWindow = MRECT(M0(CLS("UIWindow"), "alloc"), "initWithFrame:", b);
    id vc = M0(M0(CLS("UIViewController"), "alloc"), "init");
    gWeb = MRECT(M0(CLS("UIWebView"), "alloc"), "initWithFrame:", b);
    MU(gWeb, "setAutoresizingMask:", 2 | 16);          /* flexible width and height */
    MB(gWeb, "setScalesPageToFit:", 0);
    MB(gWeb, "setMediaPlaybackRequiresUserAction:", 0);   /* the page can play the alert sound without the screen being touched */
    MB(gWeb, "setAllowsInlineMediaPlayback:", 1);
    M1(gWeb, "setBackgroundColor:", M0(CLS("UIColor"), "blackColor"));
    MB(gWeb, "setOpaque:", 1);
    id sv = M0(gWeb, "scrollView");
    MB(sv, "setBounces:", 0);
    MB(sv, "setScrollEnabled:", 0);
    M1(gWeb, "setDelegate:", self);

    M1(vc, "setView:", gWeb);
    M1(gWindow, "setRootViewController:", vc);
    M0(gWindow, "makeKeyAndVisible");
    MB(app, "setIdleTimerDisabled:", 1);                 /* the screen never turns off */
    MB(app, "setStatusBarHidden:", 1);
    MB(M0(CLS("UIDevice"), "currentDevice"), "setBatteryMonitoringEnabled:", 1);
    setupAudio();
    loadPage();
    return 1;
}

static void didBecomeActive(id self, SEL _cmd, id app) { MB(app, "setIdleTimerDisabled:", gKeepAwake); }

int main(int argc, char *argv[]) {
    Class del = objc_allocateClassPair(objc_getClass("UIResponder"), "KioskDelegate", 0);
    class_addMethod(del, SEL("application:didFinishLaunchingWithOptions:"), (IMP)didFinishLaunching, "c@:@@");
    class_addMethod(del, SEL("applicationDidBecomeActive:"), (IMP)didBecomeActive, "v@:@");
    class_addMethod(del, SEL("webView:didFailLoadWithError:"), (IMP)webDidFail, "v@:@@");
    class_addMethod(del, SEL("retryLoad"), (IMP)retryLoad, "v@:");
    class_addMethod(del, SEL("webView:shouldStartLoadWithRequest:navigationType:"), (IMP)shouldStartLoad, "c@:@@i");
    class_addMethod(del, SEL("captureOutput:didOutputSampleBuffer:fromConnection:"), (IMP)didOutput, "v@:@^v@");
    class_addMethod(del, SEL("notifyMotion"), (IMP)notifyMotion, "v@:");
    class_addMethod(del, SEL("reportCam:"), (IMP)reportCam, "v@:@");
    class_addMethod(del, SEL("reportBattery"), (IMP)reportBattery, "v@:");
    class_addMethod(del, SEL("camRun"), (IMP)camRun, "v@:");
    class_addMethod(del, SEL("camHalt"), (IMP)camHalt, "v@:");
    objc_registerClassPair(del);
    M0(CLS("NSAutoreleasePool"), "new");
    return UIApplicationMain(argc, argv, (id)0, nsstr("KioskDelegate"));
}
