#import "CustomLocation.h"
#import <objc/runtime.h>
#include <stdlib.h>

static CLLocationCoordinate2D LCCustomCoordinate;
static id (*LCOriginalLocationInit)(id, SEL);
static void (*LCOriginalLocationSetDelegate)(id, SEL, id);
static BOOL (*LCOriginalLocationServicesEnabled)(id, SEL);
static id (*LCOriginalLocationDelegate)(id, SEL);
static CLLocation *(*LCOriginalLocationLast)(id, SEL);
static void (*LCOriginalLocationRequest)(id, SEL), (*LCOriginalLocationStart)(id, SEL), (*LCOriginalLocationStop)(id, SEL);
static void (*LCOriginalSignificantStart)(id, SEL), (*LCOriginalSignificantStop)(id, SEL);
static void (*LCOriginalDistanceFilter)(id, SEL, CLLocationDistance);
static Class LCLocationManagerClass;
static char LCLocationProxyKey;
static NSLock *LCLocationLock;
static NSDictionary *LCLocationSnapshot;
static NSHashTable *LCLocationProxies;

static NSDictionary *LCLocationReadSnapshot(void) {
    [LCLocationLock lock];
    NSDictionary *value = LCLocationSnapshot;
    [LCLocationLock unlock];
    return value;
}
static BOOL LCLocationIsEnabled(void) {
    NSDictionary *value = LCLocationReadSnapshot();
    // Lifecycle tests can install the hook directly without a launch snapshot.
    return !value || [value[@"enabled"] boolValue];
}

// Each manager retains its proxy, but neither the delegate nor manager is
// retained by it. Callbacks/timers stay on the manager's creation run loop.
@interface LCLocationDelegateProxy : NSObject <CLLocationManagerDelegate>
@property(atomic, weak) CLLocationManager *manager;
@property(atomic, weak) id<CLLocationManagerDelegate> target;
@property(nonatomic, strong) NSRunLoop *runLoop;
@property(nonatomic, strong) NSLock *stateLock;
@property(atomic, strong) NSTimer *timer;
@property(atomic, strong) CLLocation *lastSimulatedLocation;
@property(atomic, strong) CLLocation *lastSystemLocation;
@property(atomic) BOOL updating, significant, requesting, deliveredContinuous, deniedReported;
@property(atomic) NSUInteger revision;
@property(atomic) BOOL simulated;
- (void)schedule;
- (void)deliver;
- (void)refreshTimer;
- (void)invalidateTimer;
- (void)refreshSystemDelegate;
- (void)syncModeEnabled:(BOOL)enabled;
@end

static LCLocationDelegateProxy *LCProxy(CLLocationManager *manager) {
    return objc_getAssociatedObject(manager, &LCLocationProxyKey);
}

static BOOL LCLocationAuthorized(CLLocationManager *manager) {
    CLAuthorizationStatus status = manager.authorizationStatus;
    return LCOriginalLocationServicesEnabled(LCLocationManagerClass, @selector(locationServicesEnabled)) &&
        (status == kCLAuthorizationStatusAuthorizedAlways || status == kCLAuthorizationStatusAuthorizedWhenInUse);
}

@implementation LCLocationDelegateProxy
- (instancetype)init {
    if ((self = [super init])) {
        _stateLock = [NSLock new];
    }
    return self;
}
- (void)dealloc { [_timer invalidate]; }
- (void)refreshSystemDelegate {
    // Polling clients still need authorization callbacks while a request is pending.
    CLLocationManager *manager = self.manager;
    id delegate = (self.target || self.updating || self.significant || self.requesting) ? self : nil;
    if (manager && LCOriginalLocationDelegate(manager, @selector(delegate)) != delegate) {
        LCOriginalLocationSetDelegate(manager, @selector(setDelegate:), delegate);
    }
}
- (void)finishRequest {
    if (!self.requesting) return;
    self.requesting = NO;
    [self refreshSystemDelegate];
}
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.target respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id target = self.target;
    return [target respondsToSelector:selector] ? target : [super forwardingTargetForSelector:selector];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    NSMethodSignature *signature = [super methodSignatureForSelector:selector];
    if (signature) return signature;
    struct objc_method_description method = protocol_getMethodDescription(@protocol(CLLocationManagerDelegate), selector, NO, YES);
    return method.types ? [NSMethodSignature signatureWithObjCTypes:method.types] : [(id)self.target methodSignatureForSelector:selector];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    id target = self.target;
    if ([target respondsToSelector:invocation.selector]) { [invocation invokeWithTarget:target]; return; }
    // Core Location may have cached an optional selector before a weak delegate
    // disappeared. Match sending to nil instead of raising an exception.
    NSUInteger length = invocation.methodSignature.methodReturnLength;
    if (length) {
        void *zero = calloc(1, length);
        [invocation setReturnValue:zero];
        free(zero);
    }
}
- (void)invalidateTimer {
    if (NSRunLoop.currentRunLoop == self.runLoop) {
        [self.stateLock lock];
        NSTimer *timer = _timer;
        _timer = nil;
        [self.stateLock unlock];
        [timer invalidate];
        return;
    }
    __weak typeof(self) weakSelf = self;
    CFRunLoopRef loop = self.runLoop.getCFRunLoop;
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
        [weakSelf invalidateTimer];
    });
    CFRunLoopWakeUp(loop);
}
- (void)schedule {
    [self.stateLock lock];
    NSUInteger revision = ++_revision;
    [self.stateLock unlock];
    __weak typeof(self) weakSelf = self;
    CFRunLoopRef loop = self.runLoop.getCFRunLoop;
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
        LCLocationDelegateProxy *proxy = weakSelf;
        if (!proxy || proxy.revision != revision) return;
        [proxy deliver];
        [proxy refreshTimer];
    });
    CFRunLoopWakeUp(loop);
}
- (void)refreshTimer {
    BOOL needsTimer = LCLocationIsEnabled() && self.updating && self.target && LCLocationAuthorized(self.manager) &&
        self.manager.distanceFilter <= 0;
    if (!needsTimer) { [self invalidateTimer]; return; }
    [self.stateLock lock];
    if (_timer) { [self.stateLock unlock]; return; }
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *fired) {
        LCLocationDelegateProxy *proxy = weakSelf;
        if (!proxy) { [fired invalidate]; return; }
        [proxy deliver];
        [proxy refreshTimer];
    }];
    timer.tolerance = 0.2;
    _timer = timer;
    [self.stateLock unlock];
    [self.runLoop addTimer:timer forMode:NSRunLoopCommonModes];
}
- (void)syncModeEnabled:(BOOL)enabled {
    CLLocationManager *manager = self.manager;
    if (!manager) return;
    BOOL changed = NO;
    BOOL wasUpdating = NO, wasRequesting = NO, wasSignificant = NO;
    [self.stateLock lock];
    if (_simulated != enabled) {
        _simulated = enabled;
        self.lastSimulatedLocation = nil;
        self.lastSystemLocation = nil;
        _deliveredContinuous = NO;
        _deniedReported = NO;
        wasUpdating = _updating;
        wasRequesting = _requesting;
        wasSignificant = _significant;
        changed = YES;
    }
    [self.stateLock unlock];
    if (changed) {
        if (enabled) {
            if (wasUpdating || wasRequesting) LCOriginalLocationStop(manager, @selector(stopUpdatingLocation));
            if (wasSignificant) LCOriginalSignificantStop(manager, @selector(stopMonitoringSignificantLocationChanges));
        } else {
            [self invalidateTimer];
            if (wasUpdating) LCOriginalLocationStart(manager, @selector(startUpdatingLocation));
            else if (wasRequesting) LCOriginalLocationRequest(manager, @selector(requestLocation));
            if (wasSignificant) LCOriginalSignificantStart(manager, @selector(startMonitoringSignificantLocationChanges));
        }
    }
}
- (void)deliver {
    // Keep mode and coordinates from one immutable snapshot. Updates can arrive
    // on the main thread while a manager delivers on its own creation run loop.
    NSDictionary *snapshot = LCLocationReadSnapshot();
    BOOL enabled = !snapshot || [snapshot[@"enabled"] boolValue];
    [self syncModeEnabled:enabled];
    CLLocationManager *manager = self.manager;
    id<CLLocationManagerDelegate> target = self.target;
    if (!enabled) return;
    if (!manager || !(self.requesting || self.updating || self.significant)) return;
    if (!LCLocationAuthorized(manager)) {
        self.lastSimulatedLocation = nil;
        BOOL denied = manager.authorizationStatus == kCLAuthorizationStatusDenied ||
            manager.authorizationStatus == kCLAuthorizationStatusRestricted ||
            !LCOriginalLocationServicesEnabled(LCLocationManagerClass, @selector(locationServicesEnabled));
        if (denied && !self.deniedReported) {
            self.deniedReported = YES;
            [self finishRequest];
            if ([target respondsToSelector:@selector(locationManager:didFailWithError:)]) {
                [target locationManager:manager didFailWithError:[NSError errorWithDomain:kCLErrorDomain code:kCLErrorDenied userInfo:nil]];
            }
        }
        return;
    }
    self.deniedReported = NO;
    CLLocation *previous = self.lastSimulatedLocation;
    CLLocationCoordinate2D coordinate = snapshot ? CLLocationCoordinate2DMake([snapshot[@"latitude"] doubleValue], [snapshot[@"longitude"] doubleValue]) : LCCustomCoordinate;
    double age = NSDate.date.timeIntervalSince1970 - [snapshot[@"timestamp"] doubleValue];
    BOOL freshMotion = age >= 0 && age < 2.5;
    double speed = freshMotion ? [snapshot[@"speed"] doubleValue] : 0;
    double course = speed > 0 ? [snapshot[@"course"] doubleValue] : -1;
    CLLocation *location = [[CLLocation alloc] initWithCoordinate:coordinate altitude:0
        horizontalAccuracy:5 verticalAccuracy:-1 course:course courseAccuracy:-1 speed:speed speedAccuracy:-1
        timestamp:NSDate.date sourceInfo:[[CLLocationSourceInformation alloc] initWithSoftwareSimulationState:YES andExternalAccessoryState:NO]];
    if (!self.requesting && self.deliveredContinuous && previous) {
        // A live snapshot and the idle refresh timer may wake the same manager.
        // Identical snapshots must not produce duplicate samples between ticks.
        if (snapshot && -previous.timestamp.timeIntervalSinceNow < 0.9 &&
            previous.coordinate.latitude == coordinate.latitude && previous.coordinate.longitude == coordinate.longitude &&
            previous.speed == speed && previous.course == course) return;
        double threshold = self.updating ? manager.distanceFilter : 500;
        if (threshold > 0 && [location distanceFromLocation:previous] < threshold) return;
    }
    self.lastSimulatedLocation = location;
    [self finishRequest];
    self.deliveredContinuous = YES;
    if ([target respondsToSelector:@selector(locationManager:didUpdateLocations:)]) {
        [target locationManager:manager didUpdateLocations:@[location]];
    } else if ([target respondsToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [target locationManager:manager didUpdateToLocation:location fromLocation:previous];
#pragma clang diagnostic pop
    }
}
- (void)resetHistoryForAuthorizationChange:(CLLocationManager *)manager {
    if (!LCLocationAuthorized(manager)) self.lastSimulatedLocation = nil;
    self.lastSystemLocation = nil;
    self.deliveredContinuous = NO;
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    [self resetHistoryForAuthorizationChange:manager];
    id<CLLocationManagerDelegate> target = self.target;
    if ([target respondsToSelector:_cmd]) [target locationManagerDidChangeAuthorization:manager];
    else if ([target respondsToSelector:@selector(locationManager:didChangeAuthorizationStatus:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [target locationManager:manager didChangeAuthorizationStatus:manager.authorizationStatus];
#pragma clang diagnostic pop
    }
    [self schedule];
}
- (void)locationManager:(CLLocationManager *)manager didChangeAuthorizationStatus:(CLAuthorizationStatus)status {
    [self resetHistoryForAuthorizationChange:manager];
    id<CLLocationManagerDelegate> target = self.target;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if ([target respondsToSelector:_cmd]) [target locationManager:manager didChangeAuthorizationStatus:status];
    else if ([target respondsToSelector:@selector(locationManagerDidChangeAuthorization:)]) [target locationManagerDidChangeAuthorization:manager];
#pragma clang diagnostic pop
    [self schedule];
}
// These services are replaced; late system samples must never escape through
// the proxy. Heading/region/visit events are forwarded and are outside scope.
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    if (!LCLocationIsEnabled()) {
        [self finishRequest];
        id<CLLocationManagerDelegate> target = self.target;
        if ([target respondsToSelector:_cmd]) {
            [target locationManager:manager didUpdateLocations:locations];
        } else if (locations.count && [target respondsToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            CLLocation *latest = locations.lastObject;
            CLLocation *previous = self.lastSystemLocation;
            self.lastSystemLocation = latest;
            [target locationManager:manager didUpdateToLocation:latest fromLocation:previous];
#pragma clang diagnostic pop
        }
    }
}
- (void)locationManager:(CLLocationManager *)manager didUpdateToLocation:(CLLocation *)newLocation fromLocation:(CLLocation *)oldLocation {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!LCLocationIsEnabled()) {
        [self finishRequest];
        if ([self.target respondsToSelector:_cmd]) [self.target locationManager:manager didUpdateToLocation:newLocation fromLocation:oldLocation];
    }
#pragma clang diagnostic pop
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    // Ignore late sensor failures while our covered subscriptions are simulated.
    if (LCLocationIsEnabled()) return;
    [self finishRequest];
    if ([self.target respondsToSelector:_cmd]) [self.target locationManager:manager didFailWithError:error];
}
@end

static id LCLocationInit(id manager, SEL selector) {
    manager = LCOriginalLocationInit(manager, selector);
    if (manager && !LCProxy(manager)) {
        LCLocationDelegateProxy *proxy = [LCLocationDelegateProxy new];
        proxy.manager = manager;
        proxy.runLoop = NSRunLoop.currentRunLoop;
        proxy.simulated = LCLocationIsEnabled();
        [LCLocationLock lock]; [LCLocationProxies addObject:proxy]; [LCLocationLock unlock];
        objc_setAssociatedObject(manager, &LCLocationProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return manager;
}
static void LCLocationSetDelegate(CLLocationManager *manager, SEL selector, id delegate) {
    LCLocationDelegateProxy *proxy = LCProxy(manager);
    if (!proxy) { LCOriginalLocationSetDelegate(manager, selector, delegate); return; }
    proxy.target = delegate;
    proxy.lastSystemLocation = nil;
    // Clear first so Core Location does not short-circuit on the same proxy pointer
    // and refreshes cached optional delegate selectors (heading, regions, beacons, visits).
    LCOriginalLocationSetDelegate(manager, selector, nil);
    [proxy refreshSystemDelegate];
    proxy.revision++;
    proxy.deliveredContinuous = NO;
    proxy.deniedReported = NO;
    [proxy schedule];
}
static id LCLocationDelegate(CLLocationManager *manager, SEL selector) {
    LCLocationDelegateProxy *proxy = LCProxy(manager);
    return proxy ? proxy.target : LCOriginalLocationDelegate(manager, selector);
}
static CLLocation *LCLocationLast(CLLocationManager *manager, SEL selector) {
    LCLocationDelegateProxy *proxy = LCProxy(manager);
    if (!proxy) return LCOriginalLocationLast(manager, selector);
    if (!LCLocationIsEnabled()) return LCOriginalLocationLast(manager, selector);
    return LCLocationAuthorized(manager) ? proxy.lastSimulatedLocation : nil;
}
static void LCLocationStart(CLLocationManager *manager, SEL selector) {
    LCLocationDelegateProxy *proxy = LCProxy(manager);
    if (!proxy) {
        if (selector == @selector(requestLocation)) LCOriginalLocationRequest(manager, selector);
        else if (selector == @selector(startUpdatingLocation)) LCOriginalLocationStart(manager, selector);
        else LCOriginalSignificantStart(manager, selector);
        return;
    }
    BOOL enabled = LCLocationIsEnabled();
    BOOL resumed = proxy.simulated && !enabled &&
        ((selector == @selector(startUpdatingLocation) && proxy.updating) ||
         (selector == @selector(requestLocation) && proxy.requesting && !proxy.updating) ||
         (selector == @selector(startMonitoringSignificantLocationChanges) && proxy.significant));
    [proxy syncModeEnabled:enabled];
    if (selector == @selector(requestLocation)) proxy.requesting = YES;
    else if (selector == @selector(startMonitoringSignificantLocationChanges)) proxy.significant = YES;
    else proxy.updating = YES;
    [proxy refreshSystemDelegate];
    proxy.deliveredContinuous = NO;
    proxy.deniedReported = NO;
    if (!enabled && !resumed) {
        if (selector == @selector(requestLocation)) LCOriginalLocationRequest(manager, selector);
        else if (selector == @selector(startUpdatingLocation)) LCOriginalLocationStart(manager, selector);
        else LCOriginalSignificantStart(manager, selector);
    }
    [proxy schedule];
}
static void LCLocationStop(CLLocationManager *manager, SEL selector) {
    LCLocationDelegateProxy *proxy = LCProxy(manager);
    if (!proxy) {
        if (selector == @selector(stopUpdatingLocation)) LCOriginalLocationStop(manager, selector);
        else LCOriginalSignificantStop(manager, selector);
        return;
    }
    BOOL enabled = LCLocationIsEnabled();
    [proxy syncModeEnabled:enabled];
    [proxy.stateLock lock];
    if (selector == @selector(stopMonitoringSignificantLocationChanges)) proxy.significant = NO;
    else { proxy.updating = NO; proxy.requesting = NO; }
    proxy.revision++;
    BOOL stillActive = proxy.updating || proxy.significant || proxy.requesting;
    [proxy.stateLock unlock];
    [proxy invalidateTimer];
    if (!enabled) {
        if (selector == @selector(stopUpdatingLocation)) LCOriginalLocationStop(manager, selector);
        else LCOriginalSignificantStop(manager, selector);
    }
    if (stillActive) [proxy schedule];
    else [proxy refreshSystemDelegate];
}

static void LCLocationDistanceFilter(CLLocationManager *manager, SEL selector, CLLocationDistance distance) {
    LCOriginalDistanceFilter(manager, selector, distance);
    [LCProxy(manager) schedule];
}

static BOOL LCCustomLocationHookClass(Class cls) {
    SEL selectors[] = {@selector(init), @selector(setDelegate:), @selector(delegate), @selector(location),
        @selector(requestLocation), @selector(startUpdatingLocation), @selector(stopUpdatingLocation),
        @selector(startMonitoringSignificantLocationChanges), @selector(stopMonitoringSignificantLocationChanges), @selector(setDistanceFilter:)};
    IMP replacements[] = {(IMP)LCLocationInit, (IMP)LCLocationSetDelegate, (IMP)LCLocationDelegate, (IMP)LCLocationLast,
        (IMP)LCLocationStart, (IMP)LCLocationStart, (IMP)LCLocationStop, (IMP)LCLocationStart, (IMP)LCLocationStop,
        (IMP)LCLocationDistanceFilter};
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); i++) {
        if (!class_getInstanceMethod(cls, selectors[i])) return NO;
    }
    Method enabled = class_getClassMethod(cls, @selector(locationServicesEnabled));
    if (!enabled) return NO;
    if (!LCLocationLock) LCLocationLock = [NSLock new];
    if (!LCLocationProxies) LCLocationProxies = [NSHashTable weakObjectsHashTable];
    LCLocationManagerClass = cls;
    LCOriginalLocationServicesEnabled = (void *)method_getImplementation(enabled);
    LCOriginalLocationInit = (void *)class_getMethodImplementation(cls, @selector(init));
    LCOriginalLocationSetDelegate = (void *)class_getMethodImplementation(cls, @selector(setDelegate:));
    LCOriginalLocationDelegate = (void *)class_getMethodImplementation(cls, @selector(delegate));
    LCOriginalLocationLast = (void *)class_getMethodImplementation(cls, @selector(location));
    LCOriginalLocationRequest = (void *)class_getMethodImplementation(cls, @selector(requestLocation));
    LCOriginalLocationStart = (void *)class_getMethodImplementation(cls, @selector(startUpdatingLocation));
    LCOriginalLocationStop = (void *)class_getMethodImplementation(cls, @selector(stopUpdatingLocation));
    LCOriginalSignificantStart = (void *)class_getMethodImplementation(cls, @selector(startMonitoringSignificantLocationChanges));
    LCOriginalSignificantStop = (void *)class_getMethodImplementation(cls, @selector(stopMonitoringSignificantLocationChanges));
    LCOriginalDistanceFilter = (void *)class_getMethodImplementation(cls, @selector(setDistanceFilter:));
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(SEL); i++) {
        Method method = class_getInstanceMethod(cls, selectors[i]);
        class_replaceMethod(cls, selectors[i], replacements[i], method_getTypeEncoding(method));
    }
    return YES;
}

void LCCustomLocationInstall(NSDictionary *settings) {
    NSDictionary *valid = LCAppLocationSettings(settings);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCLocationLock = [NSLock new];
        LCLocationProxies = [NSHashTable weakObjectsHashTable];
        LCLocationSnapshot = valid.count ? valid : @{@"enabled": @NO};
        LCCustomCoordinate = CLLocationCoordinate2DMake([valid[@"latitude"] doubleValue], [valid[@"longitude"] doubleValue]);
        LCCustomLocationHookClass(CLLocationManager.class);
    });
}

void LCCustomLocationUpdate(NSDictionary *snapshot) {
    NSDictionary *valid = LCAppLocationSettings(snapshot);
    if (!valid.count && [snapshot[@"enabled"] boolValue]) return;
    NSMutableDictionary *value = [valid mutableCopy];
    if (!value.count) value[@"enabled"] = @NO;
    double speed = [snapshot[@"speed"] doubleValue], course = [snapshot[@"course"] doubleValue];
    value[@"speed"] = @(isfinite(speed) ? fmax(0, fmin(30, speed)) : 0);
    value[@"course"] = @(isfinite(course) && course >= 0 && course < 360 ? course : -1);
    id timestamp = snapshot[@"timestamp"];
    value[@"timestamp"] = [timestamp isKindOfClass:NSNumber.class] && isfinite([timestamp doubleValue]) ? timestamp : @0;
    [LCLocationLock lock];
    if ([LCLocationSnapshot isEqual:value]) { [LCLocationLock unlock]; return; }
    LCLocationSnapshot = value;
    NSArray *proxies = LCLocationProxies.allObjects;
    [LCLocationLock unlock];
    for (LCLocationDelegateProxy *proxy in proxies) {
        __weak LCLocationDelegateProxy *weakProxy = proxy;
        CFRunLoopRef loop = proxy.runLoop.getCFRunLoop;
        CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{ [weakProxy schedule]; });
        CFRunLoopWakeUp(loop);
    }
}
