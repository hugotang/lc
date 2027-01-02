#import <XCTest/XCTest.h>
#define LCLocationUI LCTestSessionUI
#import "../LiveContainer/Tweaks/LocationSession.m"

// The session suite exercises production persistence without loading Swift UI.
static __weak LCLocationSession *hiddenSession;
@implementation LCTestSessionUI
+ (UIViewController *)pickerWithInitial:(NSDictionary *)initial completion:(void (^)(NSDictionary *))completion dismissal:(void (^)(void))dismissal { return [UIViewController new]; }
+ (void)showControlsForSession:(LCLocationSession *)session inScene:(UIWindowScene *)scene {}
+ (void)showShortcutForSession:(LCLocationSession *)session inScene:(UIWindowScene *)scene {}
+ (void)synchronizeShortcutForSession:(LCLocationSession *)session inScene:(UIWindowScene *)scene {}
+ (void)hideControlsForSession:(LCLocationSession *)session { hiddenSession = session; }
+ (void)installGuestControlsForSession:(LCLocationSession *)session {}
@end

@interface LocationSessionTests : XCTestCase
@property(nonatomic) NSString *path;
@property(nonatomic) LCLocationSession *session;
@end
@implementation LocationSessionTests
- (LCLocationSession *)newSession {
    LCLocationSession *session = [LCLocationSession new];
    session.bundlePath = self.path; session.title = @"Test";
    session.identifier = NSUUID.UUID.UUIDString; session.notificationName = [@"test.location." stringByAppendingString:session.identifier];
    session.movementLock = -1; session.token = NOTIFY_TOKEN_INVALID;
    [session refresh]; return session;
}
- (void)setUp {
    [super setUp];
    hiddenSession = nil;
    self.path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:self.path withIntermediateDirectories:YES attributes:nil error:nil]);
    XCTAssertTrue([@{@"unrelated": @"preserved"} writeToFile:[self.path stringByAppendingPathComponent:@"LCAppInfo.plist"] atomically:YES]);
    self.session = [self newSession];
}
- (void)tearDown {
    [LCLocationSession invalidateSessionForPath:self.path];
    [self.session stopMoving]; self.session = nil;
    [NSFileManager.defaultManager removeItemAtPath:self.path error:nil]; [super tearDown];
}
- (NSDictionary *)point:(double)latitude {
    return @{@"latitude": @(latitude), @"longitude": @114, @"enabled": @YES, @"name": @""};
}
- (void)testPointEnableFavoritesAndUnrelatedSettingsRoundTrip {
    XCTAssertTrue([self.session selectPoint:[self point:22] enabled:YES]);
    [self.session addFavorite]; [self.session addFavorite];
    XCTAssertEqual(self.session.favorites.count, 1u);
    XCTAssertTrue([self.session setLocationEnabled:NO]);
    LCLocationSession *other = [self newSession];
    XCTAssertFalse([other.settings[@"enabled"] boolValue]);
    XCTAssertEqualObjects(other.settings[@"latitude"], @22);
    XCTAssertEqual(other.favorites.count, 1u);
    XCTAssertEqualObjects([NSDictionary dictionaryWithContentsOfFile:self.session.infoPath][@"unrelated"], @"preserved");
    [other removeFavoriteAtIndex:0]; [self.session refresh];
    XCTAssertEqual(self.session.favorites.count, 0u);
}
- (void)testMotionIsBoundedAndStopPersistsLatestPoint {
    [self.session selectPoint:[self point:22] enabled:YES];
    [self.session moveEast:1 north:0 speed:6];
    XCTAssertTrue(self.session.moving);
    self.session.lastTick -= 20; [self.session tick];
    double moved = [self.session.snapshot[@"longitude"] doubleValue];
    XCTAssertGreaterThan(moved, 114); XCTAssertLessThan(moved, 114.0001);
    XCTAssertEqualObjects(self.session.settings[@"longitude"], @114);
    [self.session stopMoving];
    XCTAssertFalse(self.session.moving);
    XCTAssertEqualWithAccuracy([self.session.settings[@"longitude"] doubleValue], moved, 1e-9);
    XCTAssertNil(self.session.snapshot[@"speed"]);
    [self.session moveEast:0 north:0 speed:6]; XCTAssertFalse(self.session.moving);
}
- (void)testShortcutPreferencePublishesImmediatelyAndRefreshesOtherSession {
    LCLocationSession *other = [self newSession];
    XCTAssertFalse(self.session.quickControlEnabled);
    __block BOOL observedEnabled = NO;
    id token = [NSNotificationCenter.defaultCenter addObserverForName:LCLocationSessionDidChange object:self.session
        queue:nil usingBlock:^(NSNotification *note) { observedEnabled = ((LCLocationSession *)note.object).quickControlEnabled; }];
    XCTAssertTrue([self.session setQuickControlEnabled:YES]);
    XCTAssertTrue(observedEnabled);
    [other refresh]; XCTAssertTrue(other.quickControlEnabled);
    XCTAssertTrue([other setQuickControlEnabled:NO]);
    [self.session refresh];
    XCTAssertFalse(self.session.quickControlEnabled); XCTAssertFalse(observedEnabled);
    [NSNotificationCenter.defaultCenter removeObserver:token];
}
- (void)testNewerSelectionWinsBeforeTickAndBeforeStop {
    [self.session selectPoint:[self point:22] enabled:YES];
    LCLocationSession *other = [self newSession];
    [self.session moveEast:1 north:0 speed:6];
    [other selectPoint:[self point:35] enabled:YES];
    [self.session tick];
    XCTAssertFalse(self.session.moving); XCTAssertEqualObjects(self.session.snapshot[@"latitude"], @35);
    [self.session moveEast:1 north:0 speed:6];
    [other selectPoint:[self point:36] enabled:YES];
    [self.session stopMoving];
    XCTAssertEqualObjects(self.session.settings[@"latitude"], @36);
    [other refresh]; XCTAssertEqualObjects(other.settings[@"latitude"], @36);
}
- (void)testExclusiveMotionOwnershipAndFailureDoesNotReportSaved {
    [self.session selectPoint:[self point:22] enabled:YES];
    LCLocationSession *other = [self newSession];
    [self.session moveEast:1 north:0 speed:6];
    [other moveEast:0 north:1 speed:6];
    XCTAssertFalse(other.moving); XCTAssertEqualObjects(other.error, @"lc.location.otherController");
    [self.session stopMoving]; [other moveEast:0 north:1 speed:6];
    XCTAssertTrue(other.moving); [other stopMoving];
    int descriptor = open([self.path stringByAppendingPathComponent:@".lc-location-settings.lock"].fileSystemRepresentation, O_RDWR);
    XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0);
    XCTAssertFalse([self.session selectPoint:[self point:40] enabled:YES]);
    XCTAssertEqualObjects(self.session.error, @"lc.location.saveFailed");
    flock(descriptor, LOCK_UN); close(descriptor);
    [self.session refresh]; XCTAssertNotEqualObjects(self.session.settings[@"latitude"], @40);
}
- (LCLocationSession *)movingCachedSession {
    LCLocationSession *cached = [LCLocationSession sessionForPath:self.path title:@"Test"];
    XCTAssertTrue([cached selectPoint:[self point:22] enabled:YES]);
    [cached moveEast:1 north:0 speed:6];
    cached.lastTick -= 1;
    [cached tick];
    XCTAssertTrue(cached.moving);
    XCTAssertGreaterThan([cached.snapshot[@"longitude"] doubleValue], 114);
    return cached;
}
- (void)testMovePersistsTheLastPointBeforeEvictingTheOldSession {
    XCTAssertTrue([LCLocationSession prepareForMoveAtPath:self.path]);
    XCTAssertNil([LCLocationSession cachedSessionForPath:self.path]);
    LCLocationSession *cached = [self movingCachedSession];
    NSString *oldPath = cached.bundlePath;
    double longitude = [cached.snapshot[@"longitude"] doubleValue];
    XCTAssertTrue([LCLocationSession prepareForMoveAtPath:oldPath]);
    XCTAssertFalse(cached.moving);
    XCTAssertNil(hiddenSession);
    NSString *destination = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    XCTAssertTrue([NSFileManager.defaultManager moveItemAtPath:oldPath toPath:destination error:nil]);
    [LCLocationSession invalidateSessionForPath:oldPath];
    self.path = destination;
    XCTAssertEqual(hiddenSession, cached);
    XCTAssertNil([LCLocationSession cachedSessionForPath:oldPath]);
    LCLocationSession *moved = [LCLocationSession sessionForPath:destination title:@"Moved"];
    XCTAssertEqualWithAccuracy([moved.settings[@"longitude"] doubleValue], longitude, 1e-9);
    XCTAssertNil(moved.snapshot[@"speed"]);
    XCTAssertEqualObjects([NSDictionary dictionaryWithContentsOfFile:moved.infoPath][@"unrelated"], @"preserved");
}
- (void)testMoveAbortsOnSaveFailureAndCanRetryTheSamePoint {
    LCLocationSession *cached = [self movingCachedSession];
    double longitude = [cached.snapshot[@"longitude"] doubleValue];
    int descriptor = open([self.path stringByAppendingPathComponent:@".lc-location-settings.lock"].fileSystemRepresentation, O_RDWR);
    XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0);
    XCTAssertFalse([LCLocationSession prepareForMoveAtPath:self.path]);
    XCTAssertFalse(cached.moving);
    XCTAssertEqualObjects(cached.error, @"lc.location.saveFailed");
    XCTAssertEqualObjects(cached.settings[@"longitude"], @114);
    XCTAssertEqual([LCLocationSession cachedSessionForPath:self.path], cached);
    XCTAssertNil(hiddenSession);
    flock(descriptor, LOCK_UN); close(descriptor);

    int owner = open([self.path stringByAppendingPathComponent:@".lc-location-movement.lock"].fileSystemRepresentation, O_RDWR);
    XCTAssertEqual(flock(owner, LOCK_EX | LOCK_NB), 0);
    XCTAssertFalse([LCLocationSession prepareForMoveAtPath:self.path]);
    XCTAssertEqualObjects(cached.error, @"lc.location.otherController");
    flock(owner, LOCK_UN); close(owner);

    XCTAssertTrue([LCLocationSession prepareForMoveAtPath:self.path]);
    XCTAssertEqualWithAccuracy([cached.settings[@"longitude"] doubleValue], longitude, 1e-9);
    XCTAssertNil(cached.error);
}
- (void)testMoveKeepsANewerSelectionFromAnotherAccount {
    LCLocationSession *cached = [self movingCachedSession];
    XCTAssertTrue([self.session selectPoint:[self point:35] enabled:YES]);
    XCTAssertTrue([LCLocationSession prepareForMoveAtPath:self.path]);
    XCTAssertFalse(cached.moving);
    XCTAssertEqualObjects(cached.settings[@"latitude"], @35);
    XCTAssertEqualObjects(cached.settings[@"longitude"], @114);
}
- (void)testInvalidateEvictsCachedSessionAndStopsMovement {
    LCLocationSession *cached = [LCLocationSession sessionForPath:self.path title:@"Test"];
    XCTAssertTrue([cached selectPoint:[self point:22] enabled:YES]);
    [cached moveEast:1 north:0 speed:6];
    XCTAssertTrue(cached.moving);
    [LCLocationSession invalidateSessionForPath:self.path];
    XCTAssertFalse(cached.moving);
    LCLocationSession *replacement = [LCLocationSession sessionForPath:self.path title:@"Test"];
    XCTAssertNotEqual(replacement, cached);
    [LCLocationSession invalidateSessionForPath:self.path];
}
@end
