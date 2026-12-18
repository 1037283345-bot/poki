#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>
#import "InProcess.h"
#import "RecoveredNative.h"

@interface PKViewportFixture : PKInProcess
@property CGRect frame;
@property NSArray *children;
@property long long elementType;
@property UIInterfaceOrientation direction;
@property NSData *picture;
@property UIInterfaceOrientation rotateDuringCapture;
@property NSUInteger received;
@end

@implementation PKViewportFixture
- (PKDisplayGeometry)sceneDisplayGeometry {
    return (PKDisplayGeometry){CGRectMake(0, 0, 402, 874), CGRectNull, CGSizeZero,
                               CGAffineTransformIdentity, UIInterfaceOrientationPortrait};
}
- (id)current:(uint64_t *)generation outcome:(PKOutcome **)outcome {
    *generation = 1;
    return self;
}
- (void)getInterfaceOrientationWithReply:(void (^)(NSInteger, NSError *))reply {
    reply(self.direction, nil);
}
- (id)daemonProxy { return self; }
- (SRActionContext *)contextFor:(id)session generation:(uint64_t)generation {
    return [[SRActionContext alloc] initWithOperationID:NSUUID.UUID.UUIDString currentOwner:^BOOL {
        return session == self && generation == 1;
    }];
}
- (void)_XCT_synthesizeEvent:(id)event implicitConfirmationInterval:(double)interval
                 completion:(void (^)(NSError *))completion {
    self.received++;
    completion(nil);
}
- (NSData *)daemonJPEGForScreen:(id)screen {
    if (self.rotateDuringCapture) self.direction = self.rotateDuringCapture;
    return self.picture;
}
- (id)sharedFront:(NSDictionary **)info ax:(id *)client code:(NSString **)code {
    if (info) *info = @{@"pid": @123, @"bundleId": @"example.app"};
    if (client) *client = self;
    return self;
}
- (int)processIdentifier { return 123; }
- (id)requestSnapshotForElement:(id)element attributes:(id)attributes parameters:(id)parameters error:(NSError **)error {
    return self;
}
- (NSString *)label { return @"Example"; }
- (NSString *)identifier { return nil; }
- (id)value { return nil; }
@end

@interface InProcessViewportTests : XCTestCase
@end

@implementation InProcessViewportTests
- (NSData *)pictureOfSize:(CGSize)size {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 3;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer JPEGDataWithCompressionQuality:0.8 actions:^(UIGraphicsImageRendererContext *context) {
        [context fillRect:(CGRect){CGPointZero, size}];
    }];
}

- (PKViewportFixture *)landscapeRunner {
    PKViewportFixture *runner = [PKViewportFixture new];
    runner.elementType = XCUIElementTypeApplication;
    runner.frame = CGRectMake(0, 0, 874, 402);
    runner.direction = UIInterfaceOrientationLandscapeLeft;
    runner.picture = [self pictureOfSize:runner.frame.size];
    return runner;
}

- (void)testLandscapeReadUsesTheWholeTargetAndMatchesItsPicture {
    PKViewportFixture *runner = self.landscapeRunner;
    NSString *code = nil;
    XCTAssertNotNil([runner sourceSnapshot:NULL focused:NULL maxDepth:0 maxChildren:0 code:&code], @"%@", code);
    PKDisplayGeometry geometry = runner.readDisplayGeometry;
    CGRect visible = CGRectIsNull(runner.viewport) ? geometry.bounds : runner.viewport;
    XCTAssertTrue(CGRectEqualToRect(visible, runner.frame), @"%@", NSStringFromCGRect(visible));
    XCTAssertTrue(CGPointEqualToPoint(CGPointApplyAffineTransform(CGPointMake(700, 100), geometry.toFixed),
                                      CGPointMake(100, 174)));
    XCTAssertEqualObjects([runner screenshot:&code], runner.picture, @"%@", code);
}

- (void)testFreshControlsAfterRotationAcceptTapsWithoutAPicture {
    PKViewportFixture *runner = self.landscapeRunner;
    runner.direction = UIInterfaceOrientationPortrait;
    runner.frame = CGRectMake(0, 0, 402, 874);
    runner.picture = [self pictureOfSize:runner.frame.size];
    XCTAssertNotNil([runner screenshot:NULL]);
    PKDisplayGeometry portrait = runner.displayGeometry;
    runner.direction = UIInterfaceOrientationLandscapeLeft;
    runner.frame = CGRectMake(0, 0, 874, 402);
    PKViewportFixture *button = [PKViewportFixture new];
    button.elementType = XCUIElementTypeButton;
    button.frame = CGRectMake(80, 80, 40, 40);
    runner.children = @[button];
    NSArray *tap = @[@[[PKTouchPoint at:CGPointMake(100, 100) offset:0],
                       [PKTouchPoint at:CGPointMake(100, 100) offset:0.05]]];
    for (int i = 0; i < 2; i++) {
        NSArray *nodes = [runner sourceSnapshot:NULL focused:NULL maxDepth:0 maxChildren:0 code:NULL];
        XCTAssertEqual(nodes.count, 1);
        PKDisplayGeometry current = runner.readDisplayGeometry;
        XCTAssertTrue(CGRectEqualToRect(current.bounds, runner.frame));
        XCTAssertEqual([runner touch:tap timeout:1 geometry:current].delivery, PKDeliverySent);
    }
    NSArray *miss = @[@[[PKTouchPoint at:CGPointMake(200, 100) offset:0]]];
    XCTAssertEqual([runner touch:miss timeout:1 geometry:runner.displayGeometry].delivery, PKDeliveryNotSent);
    XCTAssertEqual([runner touch:tap timeout:1 geometry:runner.displayGeometry].delivery, PKDeliverySent);
    XCTAssertEqual([runner touch:tap timeout:1 geometry:portrait].delivery, PKDeliveryNotSent);
    runner.direction = UIInterfaceOrientationLandscapeRight;
    XCTAssertEqual([runner touch:tap timeout:1 geometry:runner.displayGeometry].delivery, PKDeliveryNotSent);
    XCTAssertNotNil([runner sourceXML:NULL code:NULL]);
    XCTAssertEqual([runner touch:tap timeout:1 geometry:runner.displayGeometry].delivery, PKDeliverySent);
    XCTAssertNil([runner screenshot:NULL]);
    XCTAssertEqual([runner touch:tap timeout:1 geometry:runner.displayGeometry].delivery, PKDeliveryNotSent);
    XCTAssertEqual(runner.received, 4U);
}

- (void)testRotationDuringCaptureInvalidatesTapsEvenWhenPixelDimensionsStayTheSame {
    PKViewportFixture *runner = self.landscapeRunner;
    XCTAssertNotNil([runner screenshot:NULL]);
    PKDisplayGeometry previous = runner.displayGeometry;
    runner.rotateDuringCapture = UIInterfaceOrientationLandscapeRight;
    NSString *code = nil;
    XCTAssertNil([runner screenshot:&code]);
    XCTAssertEqualObjects(code, @"display_changed_during_screenshot");
    NSArray *tap = @[@[[PKTouchPoint at:CGPointMake(100, 100) offset:0]]];
    PKOutcome *outcome = [runner touch:tap timeout:1 geometry:previous];
    XCTAssertEqual(outcome.delivery, PKDeliveryNotSent);
    XCTAssertEqualObjects(outcome.code, @"target_display_unavailable");
    XCTAssertNotNil([runner screenshot:NULL]);
    XCTAssertNotEqual(runner.displayGeometry.orientationRevision, previous.orientationRevision);
}

- (void)testStalePortraitPictureCannotAuthorizeALandscapeTap {
    PKViewportFixture *runner = self.landscapeRunner;
    XCTAssertNotNil([runner screenshot:NULL]);
    runner.picture = [self pictureOfSize:CGSizeMake(402, 874)];
    NSString *code = nil;
    XCTAssertNil([runner screenshot:&code]);
    XCTAssertEqualObjects(code, @"screenshot_does_not_match_active_display");
    NSArray *tap = @[@[[PKTouchPoint at:CGPointMake(100, 100) offset:0]]];
    PKOutcome *outcome = [runner touch:tap timeout:1 geometry:runner.displayGeometry];
    XCTAssertEqual(outcome.delivery, PKDeliveryNotSent);
    XCTAssertEqualObjects(outcome.code, @"target_display_unavailable");
}

- (void)testLandscapeWindowKeepsItsOwnCropAndOriginAfterRotation {
    PKViewportFixture *runner = self.landscapeRunner;
    runner.direction = UIInterfaceOrientationPortrait;
    runner.frame = CGRectMake(0, 0, 402, 874);
    XCTAssertNotNil([runner sourceXML:NULL code:NULL]);
    PKViewportFixture *window = [PKViewportFixture new];
    window.elementType = XCUIElementTypeWindow;
    window.frame = CGRectMake(500, 0, 374, 402);
    runner.children = @[window];
    runner.direction = UIInterfaceOrientationLandscapeRight;
    NSData *picture = [runner screenshot:NULL];
    XCTAssertEqual([UIImage imageWithData:picture].size.width, 1122);
    XCTAssertTrue(CGRectEqualToRect(runner.viewport, window.frame));
    NSArray *outside = @[@[[PKTouchPoint at:CGPointMake(400, 100) offset:0]]];
    PKOutcome *outcome = [runner touch:outside timeout:1 geometry:runner.displayGeometry];
    XCTAssertEqual(outcome.delivery, PKDeliveryNotSent);
    XCTAssertEqualObjects(outcome.code, @"outside_target_pane");
    NSArray<PKElementNode *> *tree = [runner sourceSnapshot:NULL focused:NULL maxDepth:0 maxChildren:0 code:NULL];
    XCTAssertTrue(CGRectEqualToRect(tree.firstObject.frame, CGRectMake(0, 0, 374, 402)));
    XCTAssertTrue([[runner sourceXML:NULL code:NULL] containsString:@"x=\"0\" y=\"0\" width=\"374\" height=\"402\""]);
}

- (void)testUnconfirmedTargetCannotYieldASquareOrFullScreenPicture {
    PKViewportFixture *runner = self.landscapeRunner;
    runner.frame = CGRectMake(0, 0, 402, 874);
    XCTAssertNil([runner sourceSnapshot:NULL focused:NULL maxDepth:0 maxChildren:0 code:NULL]);
    XCTAssertNil([runner screenshot:NULL]);
    XCTAssertNil([runner screenshot:NULL refreshViewport:NO]);
    runner.frame = CGRectNull;
    XCTAssertNil([runner screenshot:NULL]);

    runner.frame = CGRectMake(0, 0, 402, 874);
    PKViewportFixture *window = [PKViewportFixture new];
    window.elementType = XCUIElementTypeWindow;
    window.frame = CGRectMake(0, 0, 874, 402);
    runner.children = @[window];
    XCTAssertEqualObjects([runner screenshot:NULL], runner.picture);
}
@end
