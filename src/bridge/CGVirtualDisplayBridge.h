#pragma once

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    uint32_t logicalWidth;
    uint32_t logicalHeight;
    uint32_t backingWidth;
    uint32_t backingHeight;
    BOOL hiDPI;
    double refreshHz;
    BOOL isPortrait;
} SVDValidatedDisplayMode;

/// Pure offline-testable validation and clamping for virtual display modes.
SVDValidatedDisplayMode SVDValidateDisplayMode(uint32_t logicalWidth,
                                               uint32_t logicalHeight,
                                               BOOL hiDPI,
                                               double refreshHz);

/// Pure offline-testable parser for com.apple.spaces "spans-displays".
/// When spansDisplaysValue is nil (macOS default) or NO/0, separate spaces is enabled (YES).
BOOL SVDParseSeparateSpacesPreference(id _Nullable spansDisplaysValue);

@interface SVDVirtualDisplayHandle : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
@property(nonatomic, readonly) uint32_t logicalWidth;
@property(nonatomic, readonly) uint32_t logicalHeight;
@property(nonatomic, readonly) BOOL hiDPI;
@property(nonatomic, readonly) BOOL isValid;
- (void)invalidate;
@end

@interface SVDCGVirtualDisplayBridge : NSObject
+ (nullable SVDVirtualDisplayHandle *)createDisplayWithName:(NSString *)name
                                                   serialID:(uint32_t)serialID
                                               logicalWidth:(uint32_t)width
                                              logicalHeight:(uint32_t)height
                                                      hiDPI:(BOOL)hiDPI
                                                  refreshHz:(double)refreshHz
                                                      error:(NSError **)error;

+ (BOOL)applyModeToHandle:(SVDVirtualDisplayHandle *)handle
             logicalWidth:(uint32_t)width
            logicalHeight:(uint32_t)height
                    hiDPI:(BOOL)hiDPI
                refreshHz:(double)refreshHz;

+ (BOOL)isDisplaysHaveSeparateSpacesEnabled;
+ (float)getDisplayBrightness:(CGDirectDisplayID)displayID;
+ (BOOL)setDisplayBrightness:(CGDirectDisplayID)displayID brightness:(float)value;
@end

NS_ASSUME_NONNULL_END
