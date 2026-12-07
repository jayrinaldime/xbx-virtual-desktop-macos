#import "CGVirtualDisplayBridge.h"

#import <dlfcn.h>

// Private CoreGraphics virtual display protocols (strictly isolated to this .m file).
@protocol SVDPrivateCGVirtualDisplayDescriptor <NSObject>
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic, copy, nullable) void (^terminationHandler)(id, id _Nullable);
@end

@protocol SVDPrivateCGVirtualDisplayMode <NSObject>
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@protocol SVDPrivateCGVirtualDisplaySettings <NSObject>
@property(nonatomic, copy) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@protocol SVDPrivateCGVirtualDisplay <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@end

static NSString *const kSVDVirtualDisplayErrorDomain = @"com.jayrinaldime.SpatialVirtualDesktop.Display";

static const uint32_t kMinLogicalDimension = 320;
static const uint32_t kMaxLogicalDimension = 7680;
static const double kMinRefreshHz = 24.0;
static const double kMaxRefreshHz = 120.0;
static const double kDefaultRefreshHz = 60.0;

static uint32_t clampU32(uint32_t value, uint32_t minVal, uint32_t maxVal) {
    if (value < minVal) {
        return minVal;
    }
    if (value > maxVal) {
        return maxVal;
    }
    return value;
}

static double clampRefresh(double hz) {
    if (!(hz > 0.0)) {
        return kDefaultRefreshHz;
    }
    if (hz < kMinRefreshHz) {
        return kMinRefreshHz;
    }
    if (hz > kMaxRefreshHz) {
        return kMaxRefreshHz;
    }
    return hz;
}

SVDValidatedDisplayMode SVDValidateDisplayMode(uint32_t logicalWidth,
                                               uint32_t logicalHeight,
                                               BOOL hiDPI,
                                               double refreshHz) {
    SVDValidatedDisplayMode out;
    uint32_t w = clampU32(logicalWidth, kMinLogicalDimension, kMaxLogicalDimension);
    uint32_t h = clampU32(logicalHeight, kMinLogicalDimension, kMaxLogicalDimension);
    uint32_t scale = hiDPI ? 2u : 1u;

    // Ensure backing pixels never exceed 8K (7680) on either axis.
    if (hiDPI && (w * 2u > kMaxLogicalDimension || h * 2u > kMaxLogicalDimension)) {
        if (w * 2u > kMaxLogicalDimension) {
            w = kMaxLogicalDimension / 2u;
        }
        if (h * 2u > kMaxLogicalDimension) {
            h = kMaxLogicalDimension / 2u;
        }
    }

    out.logicalWidth = w;
    out.logicalHeight = h;
    out.backingWidth = w * scale;
    out.backingHeight = h * scale;
    out.hiDPI = hiDPI;
    out.refreshHz = clampRefresh(refreshHz);
    out.isPortrait = (h > w) ? YES : NO;
    return out;
}

BOOL SVDParseSeparateSpacesPreference(id _Nullable spansDisplaysValue) {
    if (spansDisplaysValue == nil) {
        // macOS default: spans-displays = false -> separate spaces enabled.
        return YES;
    }
    if ([spansDisplaysValue isKindOfClass:[NSNumber class]]) {
        return ![(NSNumber *)spansDisplaysValue boolValue];
    }
    return YES;
}

@interface SVDVirtualDisplayHandle ()
@property(nonatomic, strong, nullable) id<SVDPrivateCGVirtualDisplay> virtualDisplay;
@property(nonatomic, readwrite) CGDirectDisplayID displayID;
@property(nonatomic, readwrite) uint32_t logicalWidth;
@property(nonatomic, readwrite) uint32_t logicalHeight;
@property(nonatomic, readwrite) BOOL hiDPI;
@end

@implementation SVDVirtualDisplayHandle

- (BOOL)isValid {
    return self.virtualDisplay != nil && self.displayID != kCGNullDirectDisplay;
}

- (void)invalidate {
    self.virtualDisplay = nil;
    self.displayID = kCGNullDirectDisplay;
}

- (void)dealloc {
    [self invalidate];
}

@end

// Dynamic lookup for DisplayServices private brightness helpers.
typedef int (*SVDDisplayServicesGetBrightnessFn)(CGDirectDisplayID display, float *brightness);
typedef int (*SVDDisplayServicesSetBrightnessFn)(CGDirectDisplayID display, float brightness);

static void *loadDisplayServicesHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_LAZY);
    });
    return handle;
}

@implementation SVDCGVirtualDisplayBridge

+ (nullable SVDVirtualDisplayHandle *)createDisplayWithName:(NSString *)name
                                                   serialID:(uint32_t)serialID
                                               logicalWidth:(uint32_t)width
                                              logicalHeight:(uint32_t)height
                                                      hiDPI:(BOOL)hiDPI
                                                  refreshHz:(double)refreshHz
                                                      error:(NSError **)error {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
        if (error) {
            *error = [NSError
                errorWithDomain:kSVDVirtualDisplayErrorDomain
                           code:1001
                       userInfo:@{
                           NSLocalizedDescriptionKey :
                               @"Private CGVirtualDisplay classes are unavailable on this macOS."
                       }];
        }
        return nil;
    }

    SVDValidatedDisplayMode validated = SVDValidateDisplayMode(width, height, hiDPI, refreshHz);

    id<SVDPrivateCGVirtualDisplayDescriptor> descriptor = [[descriptorClass alloc] init];
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name.length > 0 ? name : @"Spatial Virtual Display";
    descriptor.maxPixelsWide = validated.backingWidth;
    descriptor.maxPixelsHigh = validated.backingHeight;
    // Approximate physical size (~110 logical PPI) so macOS scales fonts/chrome naturally.
    double widthMM = ((double)validated.logicalWidth / 110.0) * 25.4;
    double heightMM = ((double)validated.logicalHeight / 110.0) * 25.4;
    descriptor.sizeInMillimeters = CGSizeMake(widthMM, heightMM);
    descriptor.vendorID = 0x5644;  // "VD"
    descriptor.productID = 0x0001;
    descriptor.serialNum = serialID;
    descriptor.terminationHandler = ^(id _Nonnull __unused disp, id _Nullable __unused err) {
        // Handled cleanly via handle invalidation and CGDisplayReconfigurationCallback.
    };

    id<SVDPrivateCGVirtualDisplay> display =
        [(id<SVDPrivateCGVirtualDisplay>)[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == kCGNullDirectDisplay) {
        if (error) {
            *error = [NSError
                errorWithDomain:kSVDVirtualDisplayErrorDomain
                           code:1002
                       userInfo:@{
                           NSLocalizedDescriptionKey : @"CGVirtualDisplay initialization failed."
                       }];
        }
        return nil;
    }

    SVDVirtualDisplayHandle *handle = [[SVDVirtualDisplayHandle alloc] init];
    handle.virtualDisplay = display;
    handle.displayID = display.displayID;
    handle.logicalWidth = validated.logicalWidth;
    handle.logicalHeight = validated.logicalHeight;
    handle.hiDPI = validated.hiDPI;

    BOOL applied = [self applyModeToHandle:handle
                              logicalWidth:validated.logicalWidth
                             logicalHeight:validated.logicalHeight
                                     hiDPI:validated.hiDPI
                                 refreshHz:validated.refreshHz];
    if (!applied) {
        [handle invalidate];
        if (error) {
            *error = [NSError
                errorWithDomain:kSVDVirtualDisplayErrorDomain
                           code:1003
                       userInfo:@{
                           NSLocalizedDescriptionKey : @"Failed to apply CGVirtualDisplaySettings."
                       }];
        }
        return nil;
    }

    return handle;
}

+ (BOOL)applyModeToHandle:(SVDVirtualDisplayHandle *)handle
             logicalWidth:(uint32_t)width
            logicalHeight:(uint32_t)height
                    hiDPI:(BOOL)hiDPI
                refreshHz:(double)refreshHz {
    if (!handle || !handle.isValid) {
        return NO;
    }

    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!settingsClass || !modeClass) {
        return NO;
    }

    SVDValidatedDisplayMode validated = SVDValidateDisplayMode(width, height, hiDPI, refreshHz);

    id<SVDPrivateCGVirtualDisplayMode> mode =
        [(id<SVDPrivateCGVirtualDisplayMode>)[modeClass alloc]
            initWithWidth:validated.logicalWidth
                   height:validated.logicalHeight
              refreshRate:validated.refreshHz];
    if (!mode) {
        return NO;
    }

    id<SVDPrivateCGVirtualDisplaySettings> settings = [[settingsClass alloc] init];
    settings.hiDPI = validated.hiDPI ? 1u : 0u;
    settings.modes = @[ mode ];

    BOOL ok = [handle.virtualDisplay applySettings:settings];
    if (ok) {
        handle.logicalWidth = validated.logicalWidth;
        handle.logicalHeight = validated.logicalHeight;
        handle.hiDPI = validated.hiDPI;
    }
    return ok;
}

+ (BOOL)isDisplaysHaveSeparateSpacesEnabled {
    CFPropertyListRef value =
        CFPreferencesCopyAppValue(CFSTR("spans-displays"), CFSTR("com.apple.spaces"));
    id objcValue = CFBridgingRelease(value);
    return SVDParseSeparateSpacesPreference(objcValue);
}

+ (float)getDisplayBrightness:(CGDirectDisplayID)displayID {
    void *handle = loadDisplayServicesHandle();
    if (!handle) {
        return -1.0f;
    }
    SVDDisplayServicesGetBrightnessFn fn =
        (SVDDisplayServicesGetBrightnessFn)dlsym(handle, "DisplayServicesGetBrightness");
    if (!fn) {
        return -1.0f;
    }
    float brightness = -1.0f;
    if (fn(displayID, &brightness) != 0) {
        return -1.0f;
    }
    return brightness;
}

+ (BOOL)setDisplayBrightness:(CGDirectDisplayID)displayID brightness:(float)value {
    void *handle = loadDisplayServicesHandle();
    if (!handle) {
        return NO;
    }
    SVDDisplayServicesSetBrightnessFn fn =
        (SVDDisplayServicesSetBrightnessFn)dlsym(handle, "DisplayServicesSetBrightness");
    if (!fn) {
        return NO;
    }
    float clamped = value;
    if (clamped < 0.0f) {
        clamped = 0.0f;
    } else if (clamped > 1.0f) {
        clamped = 1.0f;
    }
    return fn(displayID, clamped) == 0;
}

@end
