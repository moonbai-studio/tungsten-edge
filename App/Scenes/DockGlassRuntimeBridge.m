#import "DockGlassRuntimeBridge.h"

#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <limits.h>
#import <QuartzCore/QuartzCore.h>

typedef uint32_t (*MainConnectionIDFunction)(void);
typedef int32_t (*SetWindowBlurFunction)(uint32_t, uint32_t, uint32_t);

static MainConnectionIDFunction mainConnectionID = NULL;
static SetWindowBlurFunction setWindowBlur = NULL;

static void TEDockGlassLoadWindowBlurFunctions(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        );
        if (handle == NULL) return;
        mainConnectionID = (MainConnectionIDFunction)dlsym(handle, "SLSMainConnectionID");
        setWindowBlur = (SetWindowBlurFunction)dlsym(
            handle,
            "SLSSetWindowBackgroundBlurRadius"
        );
    });
}

BOOL TEDockGlassCanSetWindowBackgroundBlur(void) {
    TEDockGlassLoadWindowBlurFunctions();
    return mainConnectionID != NULL && setWindowBlur != NULL;
}

BOOL TEDockGlassSetWindowBackgroundBlurRadius(NSInteger windowNumber, uint32_t radius) {
    TEDockGlassLoadWindowBlurFunctions();

    if (windowNumber <= 0 || (uint64_t)windowNumber > UINT32_MAX ||
        mainConnectionID == NULL || setWindowBlur == NULL) {
        return NO;
    }
    @try {
        return setWindowBlur(
            mainConnectionID(),
            (uint32_t)windowNumber,
            MIN(radius, (uint32_t)64)
        ) == 0;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static SEL TEDockGlassVariantSelector(void) {
    return NSSelectorFromString(@"set_variant:");
}

BOOL TEDockGlassSupportsSystemVariant(void) {
    Class glassClass = NSClassFromString(@"NSGlassEffectView");
    return glassClass != Nil && [glassClass instancesRespondToSelector:TEDockGlassVariantSelector()];
}

BOOL TEDockGlassSetSystemVariant(id glassView, NSInteger variant) {
    SEL selector = TEDockGlassVariantSelector();
    if (glassView == nil || ![glassView respondsToSelector:selector]) return NO;
    @try {
        IMP implementation = [glassView methodForSelector:selector];
        ((void (*)(id, SEL, NSInteger))implementation)(glassView, selector, variant);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static SEL TEDockGlassWindowStateSelector(void) {
    return NSSelectorFromString(@"_windowChangedKeyState");
}

BOOL TEDockGlassSupportsWindowStateRefresh(void) {
    Class glassClass = NSClassFromString(@"NSGlassEffectView");
    return glassClass != Nil && [glassClass instancesRespondToSelector:TEDockGlassWindowStateSelector()];
}

BOOL TEDockGlassRefreshWindowState(id glassView) {
    SEL selector = TEDockGlassWindowStateSelector();
    if (glassView == nil || ![glassView respondsToSelector:selector]) return NO;
    @try {
        IMP implementation = [glassView methodForSelector:selector];
        ((void (*)(id, SEL))implementation)(glassView, selector);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL TEDockGlassSetPath(id glassView, CGPathRef path) {
    SEL selector = NSSelectorFromString(@"_setPath:");
    if (glassView == nil || ![glassView respondsToSelector:selector]) return NO;
    @try {
        IMP implementation = [glassView methodForSelector:selector];
        ((void (*)(id, SEL, CGPathRef))implementation)(glassView, selector, path);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static NSString *TEDockGlassFilterReading(id filter) {
    if (![filter respondsToSelector:NSSelectorFromString(@"inputKeys")]) return nil;
    NSArray *keys = [filter valueForKey:@"inputKeys"];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSArray<NSArray<NSString *> *> *fields = @[
        @[@"L", @"inputBlurFillLightenOpacity"], @[@"N", @"inputBlurFillNormalOpacity"],
        @[@"R", @"inputInnerRefractionAmount"], @[@"B", @"inputBlurRadius"],
        @[@"S", @"inputFaceColorMatrixSaturation"], @[@"O", @"inputBlurOpacity1"],
    ];
    for (NSArray<NSString *> *field in fields) {
        id value = [keys containsObject:field[1]] ? [filter valueForKey:field[1]] : nil;
        [parts addObject:[value isKindOfClass:NSNumber.class]
            ? [NSString stringWithFormat:@"%@%.2f", field[0], [value doubleValue]]
            : [field[0] stringByAppendingString:@"?"]];
    }
    [parts addObject:[NSString stringWithFormat:@"K%lu", (unsigned long)keys.count]];
    return [parts componentsJoinedByString:@" "];
}

static NSString *TEDockGlassFaceComponent(id filter, NSArray *keys, NSString *key) {
    id value = [keys containsObject:key] ? [filter valueForKey:key] : nil;
    return [value isKindOfClass:NSNumber.class] ? [NSString stringWithFormat:@"%.2f", [value doubleValue]] : @"?";
}

static NSString *TEDockGlassFaceReading(id filter) {
    NSArray *keys = [filter respondsToSelector:NSSelectorFromString(@"inputKeys")]
        ? [filter valueForKey:@"inputKeys"] : nil;
    return [NSString stringWithFormat:@"W%@/%@",
        TEDockGlassFaceComponent(filter, keys, @"inputFaceColorMatrixWhite"),
        TEDockGlassFaceComponent(filter, keys, @"inputFaceColorMatrixBlack")];
}

typedef NSString *(*TEDockGlassFilterReader)(id filter);

static void TEDockGlassCollectReadings(CALayer *layer, NSMutableOrderedSet<NSString *> *readings,
                                      TEDockGlassFilterReader reader) {
    for (id filter in layer.filters) {
        if (![filter respondsToSelector:NSSelectorFromString(@"type")] ||
            ![[filter valueForKey:@"type"] isEqual:@"glassBackground"]) continue;
        NSString *reading = reader(filter);
        if (reading != nil) [readings addObject:reading];
    }
    for (CALayer *sublayer in layer.sublayers) {
        TEDockGlassCollectReadings(sublayer, readings, reader);
    }
}

static NSString *TEDockGlassDescribe(id candidate, TEDockGlassFilterReader reader) {
    if (![candidate isKindOfClass:CALayer.class]) return nil;
    @try {
        NSMutableOrderedSet<NSString *> *readings = [NSMutableOrderedSet orderedSet];
        TEDockGlassCollectReadings(candidate, readings, reader);
        return readings.count > 0 ? [readings.array componentsJoinedByString:@" + "] : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

NSString *TEDockGlassDescribeLayer(id candidate) {
    return TEDockGlassDescribe(candidate, TEDockGlassFilterReading);
}

NSString *TEDockGlassDescribeFace(id candidate) {
    return TEDockGlassDescribe(candidate, TEDockGlassFaceReading);
}

NSString *TEDockGlassDescribeVariant(NSInteger variant) {
    Class glassClass = NSClassFromString(@"NSGlassEffectView");
    if (glassClass == Nil) return nil;
    @try {
        NSRect frame = NSMakeRect(0, 0, 400, 54);
        // AppKit builds the material's filter only for a view inside a window; the window is never ordered in.
        NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
                                                       styleMask:NSWindowStyleMaskBorderless
                                                         backing:NSBackingStoreBuffered
                                                           defer:YES];
        window.releasedWhenClosed = NO;
        NSView *glassView = [[glassClass alloc] initWithFrame:frame];
        [glassView setValue:[[NSView alloc] initWithFrame:frame] forKey:@"contentView"];
        if (!TEDockGlassSetSystemVariant(glassView, variant)) return nil;
        window.contentView = [[NSView alloc] initWithFrame:frame];
        [window.contentView addSubview:glassView];
        [window.contentView layoutSubtreeIfNeeded];
        [window displayIfNeeded];
        NSString *reading = TEDockGlassDescribeLayer(glassView.layer);
        [glassView removeFromSuperview];
        [window close];
        return reading;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

BOOL TEDockGlassSetRefraction(id candidate, double height, double amount) {
    if (![candidate isKindOfClass:CALayer.class] || !isfinite(height) || !isfinite(amount) || height <= 0) {
        return NO;
    }
    CALayer *layer = candidate;
    @try {
        NSMutableArray *filters = [layer.filters mutableCopy];
        BOOL changed = NO;
        for (NSUInteger index = 0; index < filters.count; index++) {
            id filter = filters[index];
            if (![filter respondsToSelector:NSSelectorFromString(@"type")] ||
                ![[filter valueForKey:@"type"] isEqual:@"glassBackground"]) continue;
            if (![filter respondsToSelector:NSSelectorFromString(@"inputKeys")] ||
                ![filter respondsToSelector:@selector(copyWithZone:)]) continue;
            NSArray *keys = [filter valueForKey:@"inputKeys"];
            NSString *heightKey = @"inputInnerRefractionHeight";
            NSString *amountKey = @"inputInnerRefractionAmount";
            if (![keys containsObject:heightKey] || ![keys containsObject:amountKey]) continue;
            if ([[filter valueForKey:heightKey] isEqual:@(height)] &&
                [[filter valueForKey:amountKey] isEqual:@(amount)]) continue;
            id copy = [filter copy];
            [copy setValue:@(height) forKey:heightKey];
            [copy setValue:@(amount) forKey:amountKey];
            filters[index] = copy;
            changed = YES;
        }
        if (changed) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.filters = filters;
            [CATransaction commit];
        }
        return changed;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL TEDockGlassIsEffectLayer(id layer) {
    Class effectLayer = NSClassFromString(@"CASDFLayer");
    return effectLayer != Nil && [layer isKindOfClass:effectLayer] &&
        [layer respondsToSelector:NSSelectorFromString(@"effect")] &&
        [layer respondsToSelector:NSSelectorFromString(@"setEffect:")];
}

BOOL TEDockGlassSetHighlight(id layer, double keyAngle, double fillAngle, NSNumber *amount) {
    if (!TEDockGlassIsEffectLayer(layer) || !isfinite(keyAngle) || !isfinite(fillAngle)) return NO;
    if (amount != nil && (!isfinite(amount.doubleValue) || amount.doubleValue < 0 || amount.doubleValue > 1)) return NO;
    @try {
        id effect = [layer valueForKey:@"effect"];
        Class highlightClass = NSClassFromString(@"CASDFKeyFillHighlightEffect");
        if (highlightClass == Nil || ![effect isKindOfClass:highlightClass]) return NO;
        for (NSString *selectorName in @[@"keyAngle", @"fillAngle", @"setKeyAngle:", @"setFillAngle:", @"copyWithZone:"]) {
            if (![effect respondsToSelector:NSSelectorFromString(selectorName)]) return NO;
        }
        if (amount != nil) {
            for (NSString *selectorName in @[@"keyAmount", @"fillAmount", @"setKeyAmount:", @"setFillAmount:"]) {
                if (![effect respondsToSelector:NSSelectorFromString(selectorName)]) return NO;
            }
        }
        if ([[effect valueForKey:@"keyAngle"] isEqual:@(keyAngle)] &&
            [[effect valueForKey:@"fillAngle"] isEqual:@(fillAngle)] &&
            (amount == nil || ([[effect valueForKey:@"keyAmount"] isEqual:amount] &&
                              [[effect valueForKey:@"fillAmount"] isEqual:amount]))) return NO;
        id copy = [effect copy];
        [copy setValue:@(keyAngle) forKey:@"keyAngle"];
        [copy setValue:@(fillAngle) forKey:@"fillAngle"];
        if (amount != nil) {
            [copy setValue:amount forKey:@"keyAmount"];
            [copy setValue:amount forKey:@"fillAmount"];
        }
        [CATransaction begin];
        @try {
            [CATransaction setDisableActions:YES];
            [layer setValue:copy forKey:@"effect"];
        } @finally {
            [CATransaction commit];
        }
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static char TEDockGlassEffectObservationContext;

@interface TEDockGlassEffectObservation : NSObject
@property(nonatomic, strong) NSObject *layer;
@property(nonatomic, copy) void (^onChange)(void);
@property(nonatomic) BOOL observing;
@end

@implementation TEDockGlassEffectObservation
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                       change:(NSDictionary *)change context:(void *)context {
    if (context == &TEDockGlassEffectObservationContext) {
        self.onChange();
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (void)dealloc {
    if (_observing) {
        [_layer removeObserver:self forKeyPath:@"effect" context:&TEDockGlassEffectObservationContext];
    }
}
@end

NSObject *TEDockGlassObserveEffect(id layer, void (^onChange)(void)) {
    if (!TEDockGlassIsEffectLayer(layer)) return nil;
    TEDockGlassEffectObservation *token = [TEDockGlassEffectObservation new];
    token.layer = layer;
    token.onChange = onChange;
    @try {
        [layer addObserver:token forKeyPath:@"effect" options:0 context:&TEDockGlassEffectObservationContext];
        token.observing = YES;
        return token;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

// MARK: - CGS 窗口层级

typedef int32_t (*CGSMainConnectionIDFunction)(void);
typedef int32_t (*CGSSetWindowLevelFunction)(int32_t, uint32_t, int32_t);
typedef int32_t (*CGSGetWindowTagsFunction)(int32_t, uint32_t, int32_t *, int32_t);
typedef int32_t (*CGSSetWindowTagsFunction)(int32_t, uint32_t, int32_t *, int32_t);

static CGSMainConnectionIDFunction cgsMainConnectionID = NULL;
static CGSSetWindowLevelFunction cgsSetWindowLevel = NULL;
static CGSGetWindowTagsFunction cgsGetWindowTags = NULL;
static CGSSetWindowTagsFunction cgsSetWindowTags = NULL;

static void TEDockLoadWindowLevelFunctions(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // macOS 26 上这些 CGS 符号住在 SkyLight.framework（与上面的 SLS* 同一镜像）。
        // 取不到（老系统 / 苹果改名）→ 全部判空，调用方保持 AppKit 层级的老行为。
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        );
        if (handle == NULL) return;
        cgsMainConnectionID = (CGSMainConnectionIDFunction)dlsym(handle, "CGSMainConnectionID");
        cgsSetWindowLevel = (CGSSetWindowLevelFunction)dlsym(handle, "CGSSetWindowLevel");
        cgsGetWindowTags = (CGSGetWindowTagsFunction)dlsym(handle, "CGSGetWindowTags");
        cgsSetWindowTags = (CGSSetWindowTagsFunction)dlsym(handle, "CGSSetWindowTags");
    });
}

BOOL TEDockWindowLevelCanRaise(void) {
    TEDockLoadWindowLevelFunctions();
    return cgsMainConnectionID != NULL && cgsSetWindowLevel != NULL;
}

BOOL TEDockWindowLevelRaise(NSInteger windowNumber, NSInteger level) {
    TEDockLoadWindowLevelFunctions();

    if (windowNumber <= 0 || (uint64_t)windowNumber > UINT32_MAX ||
        cgsMainConnectionID == NULL || cgsSetWindowLevel == NULL) {
        return NO;
    }
    if (level < INT32_MIN || level > INT32_MAX) {
        return NO;
    }
    @try {
        return cgsSetWindowLevel(
            cgsMainConnectionID(),
            (uint32_t)windowNumber,
            (int32_t)level
        ) == 0;   // kCGErrorSuccess
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

// kCGSIgnoreForExposeTagBit = 1 << 7 of the tags' HIGH word（ianyh/CGSInternal · CGSWindow.h）：
// "ignored for expose and does not change its appearance when activated"——系统 Dock 自己就带这一位。
// tags 是两个 int（lo / hi 各 32 位，kCGSRealMaximumTagSize = 64），且 CGSSetWindowTags 是**整体替换**：
// 不先读回再 OR，就会把 AppKit 自己写进去的标签（ignoresCycle 等）抹掉。
BOOL TEDockWindowLevelIgnoreForExpose(NSInteger windowNumber) {
    TEDockLoadWindowLevelFunctions();

    if (windowNumber <= 0 || (uint64_t)windowNumber > UINT32_MAX ||
        cgsMainConnectionID == NULL || cgsGetWindowTags == NULL || cgsSetWindowTags == NULL) {
        return NO;
    }
    int32_t tags[2] = {0, 0};
    @try {
        if (cgsGetWindowTags(cgsMainConnectionID(), (uint32_t)windowNumber, tags, 32) != 0) {
            return NO;
        }
        if (tags[1] & (1 << 7)) {
            return YES;   // 已经带着这一位，读回即成功
        }
        tags[1] |= (1 << 7);
        return cgsSetWindowTags(
            cgsMainConnectionID(),
            (uint32_t)windowNumber,
            tags,
            32
        ) == 0;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}
