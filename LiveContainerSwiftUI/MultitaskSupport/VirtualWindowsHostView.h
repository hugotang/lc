//
//  VirtualWindowsHostView.h
//  LiveContainer
//
//  Created by Duy Tran on 22/2/26.
//
@import UIKit;
#import "WindowWorkspace.h"
@class DecoratedAppSceneViewController;

API_AVAILABLE(ios(16.0))
@interface VirtualWindowsHostView: UIView
@property(nonatomic) BOOL shouldForwardTapAction;
@property(nonatomic) BOOL dockCollapsed;
@property(nonatomic, readonly) BOOL automaticallyTilesWindows;
@property(nonatomic, readonly) BOOL maintainsGridLayout;
@property(nonatomic, readonly) BOOL shouldHideGridWindowBars;
@property(nonatomic, readonly) BOOL hasHostedWindows;
@property(nonatomic, readonly) BOOL hasVisibleGridWindows;
@property(nonatomic, readonly) BOOL hasRestorableMinimizedWindows;
@property(nonatomic, readonly) BOOL canAdjustGridDividers;
@property(nonatomic, readonly) BOOL isAdjustingGridDividers;
@property(nonatomic, readonly) BOOL isChoosingGridSwap;
@property(nonatomic, readonly) BOOL canUndoGridSwap;
@property(nonatomic, copy, readonly) NSArray<DecoratedAppSceneViewController *> *tapSyncWindows;
// The Icons Only default for the current synced windows, before a saved choice.
@property(nonatomic, readonly) BOOL prefersCompactTapSyncControls;
- (void)arrangeWindowsInGrid;
- (NSUInteger)restoreAllMinimizedWindows;
- (void)setNeedsGridLayout;
- (void)toggleGridDividerAdjustment;
- (void)finishGridDividerAdjustment;
- (void)resetGridProportions;
- (void)beginGridWindowSwap;
- (void)beginGridWindowSwapFromWindow:(UIView * _Nullable)window NS_SWIFT_NAME(beginGridWindowSwap(from:));
- (void)cancelGridWindowSwap;
- (void)undoLastGridWindowSwap;
- (void)finishGridEditing;
- (LCWindowWorkspace * _Nullable)captureWorkspace NS_SWIFT_NAME(captureWorkspace());
- (void)prepareWorkspaceForLaunch:(LCWindowWorkspace * _Nonnull)workspace NS_SWIFT_NAME(prepareWorkspaceForLaunch(_:));
- (void)finishWorkspaceLaunch;
- (void)prepareWindowForLaunch:(DecoratedAppSceneViewController * _Nonnull)window;
- (void)applyWorkspace:(LCWindowWorkspace * _Nonnull)workspace NS_SWIFT_NAME(applyWorkspace(_:));
- (DecoratedAppSceneViewController * _Nullable)windowForContainer:(NSString * _Nonnull)dataUUID NS_SWIFT_NAME(window(forContainer:));
- (CGRect)frameByAvoidingKeyboard:(CGRect)frame forWindow:(DecoratedAppSceneViewController * _Nonnull)window;
- (void)forgetKeyboardFrameForWindow:(UIView * _Nonnull)window;
- (CGRect)unobscuredFrameForWindow:(UIView * _Nonnull)window;
- (BOOL)handleStatusBarTapAction:(UIAction *)action;
- (void)updateFullscreenStatusBar;
@end

// A minimized guest still belongs to its host. Grid controls may outlive every guest.
static inline BOOL LCAttachVirtualWindowHost(UIView *host, UIView *rootView, BOOL hasHostedWindows, UIView * _Nullable dock) {
    if (host.superview && (hasHostedWindows || !rootView.window || host.window == rootView.window)) return NO;
    UIView *container = rootView.subviews.firstObject ?: rootView;
    host.frame = container.bounds;
    [container addSubview:host];
    [host setNeedsLayout];
    if (dock.superview && host.window && dock.superview != host.window) [host.window addSubview:dock];
    return YES;
}
