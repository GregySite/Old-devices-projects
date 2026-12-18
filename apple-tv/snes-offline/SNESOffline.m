// SNESOffline: lets the SNES channel (ATVSNES) open on the Apple TV 3 without any network.
//
// Analysis (AppleTV 7.9, build 12H1006): -[ATVApplianceController _installControllerView]
// asks +[ATVNetworkUtilities physicalNetworkAvailable] then +internetAvailable; if either
// answers NO, it shows « Your Apple TV is not connected to the network » instead
// of the channel, whatever the channel. -_networkStateChanged runs the same test again.
//
// This tweak changes those two answers ONLY while these methods run, and ONLY when the
// channel controller holds an ATVSNES object (a class whose name starts with
// « ATVSNES »). Every other channel keeps Apple's behaviour.
// Loaded by MobileSubstrate into com.apple.lowtide, without depending on libsubstrate.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

static int gBypass = 0;   // > 0 while the SNES channel is opening (main thread)

#import <mach-o/dyld.h>

// Diagnostic log: /var/mobile/Media/SNESOffline.txt (capped at ~200 KB)
static void Journal(NSString *fmt, ...)
{
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[[NSString alloc] initWithFormat:fmt arguments:ap] autorelease];
    va_end(ap);
    NSString *path = @"/var/mobile/Media/SNESOffline.txt";
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) { [[NSData data] writeToFile:path atomically:NO]; h = [NSFileHandle fileHandleForWritingAtPath:path]; }
    if ([h seekToEndOfFile] > 200000) return;
    [h writeData:[[NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

static NSString *Pile(void)
{
    NSArray *s = [NSThread callStackSymbols];
    NSRange r = NSMakeRange(1, MIN((NSUInteger)14, s.count - 1));
    return [[s subarrayWithRange:r] componentsJoinedByString:@"\n    "];
}

static id (*origNetAlert)(id, SEL);
static id (*origNetAlertI)(id, SEL);
static BOOL (*origPhysical)(id, SEL);
static BOOL (*origInternet)(id, SEL);
static void (*origInstall)(id, SEL);
static void (*origChanged)(id, SEL);
static id (*origMerchant)(id, SEL, id);

static NSString *IvarClasses(id self)
{
    NSMutableArray *a = [NSMutableArray array];
    for (Class c = object_getClass(self); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id v = object_getIvar(self, ivars[i]);
            [a addObject:[NSString stringWithFormat:@"%s=%s", ivar_getName(ivars[i]), v ? object_getClassName(v) : "nil"]];
        }
        free(ivars);
    }
    return [a componentsJoinedByString:@" "];
}

static BOOL IsSNESController(id self)
{
    for (Class c = object_getClass(self); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id value = object_getIvar(self, ivars[i]);
            if (value && strncmp(object_getClassName(value), "ATVSNES", 7) == 0) {
                free(ivars);
                return YES;
            }
        }
        free(ivars);
    }
    return NO;
}

static BOOL hookPhysical(id self, SEL _cmd)
{
    if (gBypass > 0) return YES;
    return origPhysical(self, _cmd);
}

static BOOL hookInternet(id self, SEL _cmd)
{
    if (gBypass > 0) return YES;
    return origInternet(self, _cmd);
}

static id hookNetAlert(id self, SEL _cmd)
{
    Journal(@"Network ALERT requested by:\n    %@", Pile());
    return origNetAlert(self, _cmd);
}

static id hookNetAlertI(id self, SEL _cmd)
{
    Journal(@"Internet ALERT requested by:\n    %@", Pile());
    return origNetAlertI(self, _cmd);
}

static void hookInstall(id self, SEL _cmd)
{
    BOOL snes = IsSNESController(self);
    if (snes) gBypass++;
    origInstall(self, _cmd);
    if (snes) gBypass--;
}

static void hookChanged(id self, SEL _cmd)
{
    BOOL snes = IsSNESController(self);
    if (snes) gBypass++;
    origChanged(self, _cmd);
    if (snes) gBypass--;
}

// Path actually used for SNES (found with the diagnostic log):
// -[ATVMainMenuController _pushControllerForAppliance:] -> -[ATVMerchantAppliance applianceController]
// -> -[ATVMerchantCoordinator rootControllerForMerchantIdentifier:], which checks the network, then the internet.
static id hookMerchant(id self, SEL _cmd, id ident)
{
    NSString *d = [ident description];
    BOOL snes = d && [d rangeOfString:@"snes" options:NSCaseInsensitiveSearch].location != NSNotFound;
    Journal(@"rootControllerForMerchantIdentifier: %@ -> SNES=%d", d, snes);
    if (snes) gBypass++;
    id r = origMerchant(self, _cmd, ident);
    if (snes) gBypass--;
    return r;
}

static BOOL Swap(Class cls, const char *selName, IMP repl, IMP *orig)
{
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel_registerName(selName));
    if (!m) return NO;
    *orig = method_setImplementation(m, repl);
    return YES;
}

__attribute__((constructor)) static void SNESOfflineInit(void)
{
    @autoreleasepool {
        Class utils = objc_getClass("ATVNetworkUtilities");
        Class meta = utils ? object_getClass(utils) : Nil;     // class methods
        Class appliance = objc_getClass("ATVApplianceController");
        BOOL ok = Swap(meta, "physicalNetworkAvailable", (IMP)hookPhysical, (IMP *)&origPhysical)
               && Swap(meta, "internetAvailable", (IMP)hookInternet, (IMP *)&origInternet)
               && Swap(appliance, "_installControllerView", (IMP)hookInstall, (IMP *)&origInstall);
        Swap(appliance, "_networkStateChanged", (IMP)hookChanged, (IMP *)&origChanged);
        BOOL okM = Swap(objc_getClass("ATVMerchantCoordinator"), "rootControllerForMerchantIdentifier:",
                        (IMP)hookMerchant, (IMP *)&origMerchant);
        Journal(@"crochet ATVMerchantCoordinator : %d", okM);
        // Diagnostic (disabled): hook +[BRNetworkAlertController networkAvailabilityAlertController]
        // to hookNetAlert to log who asks for the alert, with Pile() (call stack).
        Journal(@"loaded: %@", ok ? @"actif" : @"classes not found, nothing changed");
    }
}
