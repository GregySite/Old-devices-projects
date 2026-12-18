/* "YouTube" app for iPad 3 / iOS 9: opens YouTube's mobile site (m.youtube.com, which works in iOS 9's
 * Safari) full screen, like an app, without an address bar. Videos play inside the page.
 * The site is YouTube's real site, unchanged. Same method as the Home app (plain C + Objective-C runtime).
 * WKWebView engine (Safari's, in a separate process): the old UIWebView crashed as soon as
 * a YouTube search was started. Swipe from the left edge = previous page. Built with build.sh. */
#include <objc/runtime.h>
#include <objc/message.h>

typedef struct { float x, y, w, h; } Rect;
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

static id gWindow, gWeb;
static id nsstr(const char *s) { return ((id (*)(id, SEL, const char *))objc_msgSend)(CLS("NSString"), SEL("stringWithUTF8String:"), s); }
static void load(const char *u) { M1(gWeb, "loadRequest:", M1(CLS("NSURLRequest"), "requestWithURL:", M1(CLS("NSURL"), "URLWithString:", nsstr(u)))); }

static void retry(id self, SEL _cmd) { load("https://m.youtube.com/"); }
static void didFail(id self, SEL _cmd, id w, id nav, id err) {
    long code = ((long (*)(id, SEL))objc_msgSend)(err, SEL("code"));
    if (code == -999) return;                                   /* load cancelled by the page itself */
    ((void (*)(id, SEL, SEL, id, double))objc_msgSend)(self, SEL("performSelector:withObject:afterDelay:"), SEL("retry"), (id)0, 5.0);
}

static BOOL_ didFinishLaunching(id self, SEL _cmd, id app, id opts) {
    dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", 1);
    id session = M0(CLS("AVAudioSession"), "sharedInstance");
    if (session) ((BOOL_ (*)(id, SEL, id, id *))objc_msgSend)(session, SEL("setCategory:error:"), nsstr("AVAudioSessionCategoryPlayback"), (id *)0);
    id screen = M0(CLS("UIScreen"), "mainScreen");
    Rect b; ((void (*)(Rect *, id, SEL))objc_msgSend_stret)(&b, screen, SEL("bounds"));
    gWindow = MRECT(M0(CLS("UIWindow"), "alloc"), "initWithFrame:", b);
    id vc = M0(M0(CLS("UIViewController"), "alloc"), "init");
    Rect wb = { 0, 20, b.w, b.h - 20 };                         /* below the status bar (time, battery) */
    id root = MRECT(M0(CLS("UIView"), "alloc"), "initWithFrame:", b);
    M1(root, "setBackgroundColor:", M0(CLS("UIColor"), "blackColor"));
    dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", 1);
    id cfg = M0(M0(CLS("WKWebViewConfiguration"), "alloc"), "init");
    MB(cfg, "setAllowsInlineMediaPlayback:", 1);
    gWeb = ((id (*)(id, SEL, Rect, id))objc_msgSend)(M0(CLS("WKWebView"), "alloc"), SEL("initWithFrame:configuration:"), wb, cfg);
    MU(gWeb, "setAutoresizingMask:", 2 | 16);
    MB(gWeb, "setAllowsBackForwardNavigationGestures:", 1);   /* swipe from the edges: back / forward */
    M1(gWeb, "setNavigationDelegate:", self);
    M1(root, "addSubview:", gWeb);
    M1(vc, "setView:", root);
    M1(gWindow, "setRootViewController:", vc);
    M0(gWindow, "makeKeyAndVisible");
    load("https://m.youtube.com/");
    return 1;
}

int main(int argc, char *argv[]) {
    Class del = objc_allocateClassPair(objc_getClass("UIResponder"), "VideoDelegate", 0);
    class_addMethod(del, SEL("application:didFinishLaunchingWithOptions:"), (IMP)didFinishLaunching, "c@:@@");
    class_addMethod(del, SEL("webView:didFailProvisionalNavigation:withError:"), (IMP)didFail, "v@:@@@");
    class_addMethod(del, SEL("retry"), (IMP)retry, "v@:");
    objc_registerClassPair(del);
    M0(CLS("NSAutoreleasePool"), "new");
    return UIApplicationMain(argc, argv, (id)0, nsstr("VideoDelegate"));
}
