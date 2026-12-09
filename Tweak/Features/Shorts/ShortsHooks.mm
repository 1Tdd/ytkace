#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadCoordinator.h"
#import "../Downloads/DownloadLog.h"
#import "ShortsPlayback.h"
#import "../SponsorBlock/SponsorSubmitController.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>

static NSHashTable<UIView *> *YTKACEReelViews;
static NSMutableDictionary<NSString *, NSValue *> *YTKACEShortsOriginals;
static NSMutableSet<NSString *> *YTKACEShortsInstalledHooks;
static const void *YTKACEShortsTrackAssociation = &YTKACEShortsTrackAssociation;
static const void *YTKACEShortsFillAssociation = &YTKACEShortsFillAssociation;
static const void *YTKACEShortsSkipAssociation = &YTKACEShortsSkipAssociation;
static const void *YTKACEShortsDownloadAssociation = &YTKACEShortsDownloadAssociation;
static const void *YTKACEShortsHiddenAssociation = &YTKACEShortsHiddenAssociation;
static const void *YTKACEShortsDownloadConstraintsAssociation =
    &YTKACEShortsDownloadConstraintsAssociation;
static const void *YTKACEShortsDownloadAnchoredAssociation =
    &YTKACEShortsDownloadAnchoredAssociation;
static const void *YTKACEShortsRailTransformAssociation =
    &YTKACEShortsRailTransformAssociation;
static const void *YTKACEShortsInitialRefreshAssociation =
    &YTKACEShortsInitialRefreshAssociation;
static NSInteger const YTKACEShortsDownloadTag = 0x59544B44;
static double YTKACELastShortsTime;
static double YTKACELastShortsDuration;
static id YTKACELatestShortsPlayerResponse;

static void YTKACEReelLayout(UIView *receiver, SEL selector);
static void YTKACEReelOverlayLayout(UIView *receiver, SEL selector);
static void YTKACEShortsControllerLayout(UIViewController *receiver,
                                         SEL selector);
static void YTKACEPausedLayout(UIView *receiver, SEL selector);
static void YTKACEInteractiveStickerLayout(UIView *receiver, SEL selector);
static NSArray<NSArray<NSString *> *> *YTKACEShortsRules(void);

static void YTKACESetShortsHidden(UIView *view, BOOL hidden) {
    NSNumber *owned = objc_getAssociatedObject(
        view, YTKACEShortsHiddenAssociation);
    if (hidden) {
        if (owned == nil) {
            objc_setAssociatedObject(view, YTKACEShortsHiddenAssociation, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    } else if (owned != nil) {
        view.hidden = NO;
        view.userInteractionEnabled = YES;
        objc_setAssociatedObject(view, YTKACEShortsHiddenAssociation, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static BOOL YTKACEAnyShortsActionHidden(void) {
    for (NSArray<NSString *> *rule in YTKACEShortsRules()) {
        if (YTKACEFeatureEnabled(rule.firstObject)) return YES;
    }
    return NO;
}

static NSArray<NSArray<NSString *> *> *YTKACEShortsRules(void) {
    static NSArray<NSArray<NSString *> *> *rules;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        rules = @[
            @[@"YTKACE.Preference.Shorts.RemixHidden", @"id.reel_remix_button"],
            @[@"YTKACE.Preference.Shorts.SoundHidden", @"id.reel_pivot_button"],
            @[@"YTKACE.Preference.Shorts.ShareHidden", @"id.reel_share_button"],
            @[@"YTKACE.Preference.Shorts.CommentsHidden", @"id.reel_comment_button"],
            @[@"YTKACE.Preference.Shorts.LikeHidden", @"id.reel_like_button"],
            @[@"YTKACE.Preference.Shorts.SaveHidden"],
            @[@"YTKACE.Preference.Shorts.AskHidden"]
        ];
    });
    return rules;
}

typedef struct {
    CGFloat minX;
    CGFloat width;
    CGFloat height;
    BOOL valid;
} YTKACERailMetrics;

static BOOL YTKACEIsIdentifiedRailButton(NSString *identifier) {
    return [identifier hasPrefix:@"id.reel_"] &&
        [identifier hasSuffix:@"_button"];
}

static void YTKACECollectRailMetrics(UIView *view,
                                     UIView *root,
                                     YTKACERailMetrics *metrics) {
    NSString *identifier = view.accessibilityIdentifier.lowercaseString ?: @"";
    if (YTKACEIsIdentifiedRailButton(identifier)) {
        // Note side buttons we don't know by name yet (once each), like Ask.
        static NSMutableSet<NSString *> *noted;
        if (noted == nil) noted = [NSMutableSet set];
        NSSet *known = [NSSet setWithArray:@[@"id.reel_like_button", @"id.reel_comment_button",
            @"id.reel_share_button", @"id.reel_remix_button", @"id.reel_pivot_button"]];
        if (![known containsObject:identifier] && ![noted containsObject:identifier]) {
            [noted addObject:identifier];
            YTKACEDebugLog(@"shorts", @"side button %@ label=%@", identifier, view.accessibilityLabel ?: @"");
        }
        // Size Save by Like, Comment or Share only. Others (Sound) differ.
        BOOL reference = [identifier isEqualToString:@"id.reel_like_button"] ||
            [identifier isEqualToString:@"id.reel_comment_button"] ||
            [identifier isEqualToString:@"id.reel_share_button"];
        CGRect frame = [view convertRect:view.bounds toView:root];
        if ((reference || !metrics->valid) &&
            CGRectGetWidth(frame) > 32.0 && CGRectGetHeight(frame) > 32.0) {
            metrics->minX = CGRectGetMinX(frame);
            metrics->width = CGRectGetWidth(frame);
            metrics->height = CGRectGetHeight(frame);
            metrics->valid = YES;
        }
    }
    for (UIView *child in view.subviews) {
        YTKACECollectRailMetrics(child, root, metrics);
    }
}

static const void *YTKACEShortsSaveAssociation = &YTKACEShortsSaveAssociation;

static BOOL YTKACEShortsIsSaveButton(UIView *view,
                                     UIView *root,
                                     const YTKACERailMetrics *metrics) {
    if (view.accessibilityIdentifier.length != 0) return NO;
    if (view.tag == YTKACEShortsDownloadTag) return NO;
    // Once seen as Save it stays Save. Pausing changes its size, which
    // brought it back on top of Like.
    BOOL known = objc_getAssociatedObject(view, YTKACEShortsSaveAssociation) != nil;
    if (metrics == NULL || !metrics->valid) return known;
    CGRect frame = [view convertRect:view.bounds toView:root];
    BOOL matches = view.accessibilityLabel.length != 0 &&
        fabs(CGRectGetMinX(frame) - metrics->minX) < 6.0 &&
        fabs(CGRectGetWidth(frame) - metrics->width) < 8.0 &&
        fabs(CGRectGetHeight(frame) - metrics->height) < 14.0;
    if (matches && !known) {
        objc_setAssociatedObject(view, YTKACEShortsSaveAssociation, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (known && !matches) {
        static NSUInteger logged;
        if (logged++ < 5) {
            YTKACEDebugLog(@"shorts", @"save no longer matches frame=%@ ref x=%.0f w=%.0f h=%.0f label=%@",
                           NSStringFromCGRect(frame), metrics->minX, metrics->width,
                           metrics->height, view.accessibilityLabel ?: @"");
        }
    }
    return matches || known;
}

// Ask (YouTube's AI questions) is a newer rail button. Its identifier
// follows the others (id.reel_..._button).
static BOOL YTKACEShortsIsAskButton(NSString *identifier) {
    return YTKACEIsIdentifiedRailButton(identifier) &&
        ([identifier containsString:@"ask"] || [identifier containsString:@"chat"]);
}

static BOOL YTKACEShortsActionHidden(UIView *view,
                                     UIView *root,
                                     const YTKACERailMetrics *metrics) {
    if (view.tag == YTKACEShortsDownloadTag ||
        [view.accessibilityIdentifier hasPrefix:@"YTKACE"]) {
        return NO;
    }
    NSString *identifier = view.accessibilityIdentifier.lowercaseString ?: @"";
    BOOL actionable = [view isKindOfClass:UIControl.class] ||
        view.accessibilityIdentifier.length != 0 ||
        view.accessibilityLabel.length != 0;
    if (!actionable) return NO;
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.SaveHidden") &&
        YTKACEShortsIsSaveButton(view, root, metrics)) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.AskHidden") && YTKACEShortsIsAskButton(identifier)) {
        return YES;
    }
    for (NSArray<NSString *> *rule in YTKACEShortsRules()) {
        if (!YTKACEFeatureEnabled(rule.firstObject)) continue;
        for (NSUInteger index = 1; index < rule.count; index++) {
            NSString *needle = rule[index];
            if (identifier.length != 0 && [identifier containsString:needle]) {
                return YES;
            }
        }
    }
    return NO;
}

static void YTKACEApplyShortsVisibilityWalk(UIView *view,
                                            UIView *root,
                                            const YTKACERailMetrics *metrics) {
    YTKACESetShortsHidden(view, YTKACEShortsActionHidden(view, root, metrics));
    for (UIView *subview in view.subviews) {
        YTKACEApplyShortsVisibilityWalk(subview, root, metrics);
    }
}

static void YTKACEApplyShortsActionVisibility(UIView *view) {
    YTKACERailMetrics metrics = {0.0, 0.0, 0.0, NO};
    YTKACECollectRailMetrics(view, view, &metrics);
    YTKACEApplyShortsVisibilityWalk(view, view, &metrics);
}

static BOOL YTKACEIsShortsActionIdentifier(NSString *identifier) {
    // Any rail button counts, so a new one (like Ask) moves with the others
    // when one is hidden instead of being landed on.
    return YTKACEIsIdentifiedRailButton(identifier) ||
        [identifier isEqualToString:@"id.reel_like_button"] ||
        [identifier isEqualToString:@"id.reel_comment_button"] ||
        [identifier isEqualToString:@"id.reel_share_button"] ||
        [identifier isEqualToString:@"id.reel_remix_button"] ||
        [identifier isEqualToString:@"id.reel_pivot_button"] ||
        [identifier isEqualToString:@"id.ytkace_dislike_button"];
}

static BOOL YTKACEIsShortsActionView(UIView *view, UIView *root,
                                     const YTKACERailMetrics *metrics) {
    NSString *identifier = view.accessibilityIdentifier.lowercaseString ?: @"";
    if (identifier.length != 0) {
        return YTKACEIsShortsActionIdentifier(identifier);
    }
    return YTKACEShortsIsSaveButton(view, root, metrics);
}

static BOOL YTKACEActionIsFullyVisible(UIView *view, UIView *root) {
    CGRect frame = [view convertRect:view.bounds toView:root];
    return CGRectGetWidth(frame) > 20.0 &&
        CGRectGetHeight(frame) > 20.0 &&
        CGRectGetMidX(frame) > CGRectGetWidth(root.bounds) * 0.55 &&
        CGRectGetMinY(frame) >= 0.0 &&
        CGRectGetMaxY(frame) <= CGRectGetHeight(root.bounds);
}

static UIView *YTKACEShortsPlaybackOverlay(UIView *view, UIView *root) {
    for (UIView *candidate = view; candidate != nil;
         candidate = candidate.superview) {
        if ([NSStringFromClass(candidate.class)
                containsString:@"ReelWatchPlaybackOverlayView"]) {
            return candidate;
        }
        if (candidate == root) break;
    }
    CGSize full = root.bounds.size;
    for (UIView *candidate = view.superview; candidate != nil && candidate != root;
         candidate = candidate.superview) {
        CGSize size = candidate.bounds.size;
        if (size.width >= full.width * 0.9 && size.height >= full.height * 0.6) return candidate;
    }
    return nil;
}

static void YTKACECollectShortsActionsWalk(UIView *view,
                                           UIView *root,
                                           BOOL includeHidden,
                                           const YTKACERailMetrics *metrics,
                                           NSMutableArray<UIView *> *views) {
    if (view.tag != YTKACEShortsDownloadTag &&
        ![view.accessibilityIdentifier hasPrefix:@"YTKACE"] &&
        (includeHidden || (!view.hidden && view.alpha > 0.05)) &&
        YTKACEIsShortsActionView(view, root, metrics) &&
        YTKACEActionIsFullyVisible(view, root)) {
        [views addObject:view];
    }
    for (UIView *subview in view.subviews) {
        YTKACECollectShortsActionsWalk(subview, root, includeHidden, metrics, views);
    }
}

static void YTKACECollectShortsActions(UIView *view,
                                       UIView *root,
                                       BOOL includeHidden,
                                       NSMutableArray<UIView *> *views) {
    YTKACERailMetrics metrics = {0.0, 0.0, 0.0, NO};
    YTKACECollectRailMetrics(root, root, &metrics);
    YTKACECollectShortsActionsWalk(view, root, includeHidden, &metrics, views);
}

static BOOL YTKACEShortsHasDislikeView(NSArray<UIView *> *actions) {
    for (UIView *action in actions) {
        if (!action.hidden && [action.accessibilityIdentifier isEqualToString:@"id.ytkace_dislike_button"]) return YES;
    }
    return NO;
}

static UIView *YTKACEVisibleShortsAction(UIView *root) {
    NSMutableArray<UIView *> *actions = [NSMutableArray array];
    YTKACECollectShortsActions(root, root, NO, actions);
    NSString *expected = nil;
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LikeHidden")) {
        expected = @"id.reel_like_button";
    } else if (YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.DislikeCount") &&
               YTKACEShortsHasDislikeView(actions)) {
        expected = @"id.ytkace_dislike_button";
    } else if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.CommentsHidden")) {
        expected = @"id.reel_comment_button";
    } else if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.ShareHidden")) {
        expected = @"id.reel_share_button";
    } else if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.RemixHidden")) {
        expected = @"id.reel_remix_button";
    } else if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.SoundHidden")) {
        expected = @"id.reel_pivot_button";
    }
    if (expected == nil) return nil;
    for (UIView *action in actions) {
        if (YTKACEShortsPlaybackOverlay(action, root) == nil) continue;
        if ([action.accessibilityIdentifier.lowercaseString
                isEqualToString:expected]) {
            return action;
        }
    }
    return nil;
}

static UIView *YTKACEVisibleShortsPlaybackOverlay(UIView *root) {
    NSString *className = NSStringFromClass(root.class);
    if ([className containsString:@"ReelWatchPlaybackOverlayView"] &&
        root.window != nil && !root.hidden && root.alpha > 0.05 &&
        CGRectGetWidth(root.bounds) > 200.0 &&
        CGRectGetHeight(root.bounds) > 300.0) {
        return root;
    }
    for (UIView *subview in root.subviews) {
        UIView *overlay = YTKACEVisibleShortsPlaybackOverlay(subview);
        if (overlay != nil) return overlay;
    }
    return nil;
}

static UIView *YTKACECurrentShortsPlaybackOverlay(UIView *root) {
    UIView *visibleOverlay = YTKACEVisibleShortsPlaybackOverlay(root);
    if (visibleOverlay != nil) return visibleOverlay;
    NSMutableArray<UIView *> *actions = [NSMutableArray array];
    YTKACECollectShortsActions(root, root, YES, actions);
    for (UIView *action in actions) {
        UIView *overlay = YTKACEShortsPlaybackOverlay(action, root);
        if (overlay != nil) return overlay;
    }
    return nil;
}

// The rail of one Short: its playback overlay, or the root if none is found.
static UIView *YTKACEShortsRailGroup(UIView *action, UIView *root) {
    return YTKACEShortsPlaybackOverlay(action, root) ?: root;
}

static void YTKACECollectRailWalk(UIView *view,
                                  UIView *root,
                                  const YTKACERailMetrics *metrics,
                                  NSMutableArray<UIView *> *views) {
    if (view.tag != YTKACEShortsDownloadTag &&
        YTKACEIsShortsActionView(view, root, metrics) &&
        // ⋯ sits above the rail, not in it, so closing gaps must not move it.
        ![view.accessibilityIdentifier.lowercaseString containsString:@"more"]) {
        // Judge "on screen" against the Short's own overlay, not the view being
        // laid out. Several layout passes run with different roots; checking
        // against a short root dropped the lower buttons and the passes
        // disagreed, landing Like on the download button.
        UIView *group = YTKACEShortsRailGroup(view, root);
        CGRect frame = [view convertRect:view.bounds toView:group];
        if (CGRectGetWidth(frame) > 20.0 && CGRectGetHeight(frame) > 20.0 &&
            CGRectGetMidX(frame) > CGRectGetWidth(group.bounds) * 0.55 &&
            CGRectGetMidY(frame) >= 0.0 &&
            CGRectGetMidY(frame) <= CGRectGetHeight(group.bounds)) {
            [views addObject:view];
        }
    }
    for (UIView *subview in view.subviews) {
        YTKACECollectRailWalk(subview, root, metrics, views);
    }
}

static void YTKACECompactShortsRail(UIView *root) {
    if (!YTKACEAnyShortsActionHidden()) return;
    NSMutableArray<UIView *> *actions = [NSMutableArray array];
    YTKACERailMetrics metrics = {0.0, 0.0, 0.0, NO};
    YTKACECollectRailMetrics(root, root, &metrics);
    YTKACECollectRailWalk(root, root, &metrics, actions);
    for (UIView *action in actions) {
        NSValue *baselineValue = objc_getAssociatedObject(
            action, YTKACEShortsRailTransformAssociation);
        if (baselineValue == nil) {
            baselineValue = [NSValue valueWithCGAffineTransform:action.transform];
            objc_setAssociatedObject(action,
                YTKACEShortsRailTransformAssociation, baselineValue,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        action.transform = baselineValue.CGAffineTransformValue;
    }
    NSMutableString *railLog = [NSMutableString string];
    for (UIView *action in actions) {
        NSValue *baselineValue = objc_getAssociatedObject(
            action, YTKACEShortsRailTransformAssociation);
        CGFloat offset = 0.0;
        if (!action.hidden) {
            UIView *group = YTKACEShortsRailGroup(action, root);
            CGFloat actionY = CGRectGetMinY(
                [action convertRect:action.bounds toView:root]);
            for (UIView *candidate in actions) {
                if (!candidate.hidden) continue;
                if (YTKACEShortsRailGroup(candidate, root) != group) continue;
                CGFloat hiddenY = CGRectGetMinY(
                    [candidate convertRect:candidate.bounds toView:root]);
                if (hiddenY > actionY) {
                    offset += 64.0;
                }
            }
        }
        action.transform = CGAffineTransformTranslate(
            baselineValue.CGAffineTransformValue, 0.0, offset);
        [railLog appendFormat:@" %@%@@%.0f+%.0f",
            action.accessibilityIdentifier.length ? [action.accessibilityIdentifier stringByReplacingOccurrencesOfString:@"id.reel_" withString:@""] : @"save",
            action.hidden ? @"(h)" : @"",
            CGRectGetMinY([action convertRect:action.bounds toView:root]) - offset, offset];
    }
    static NSString *lastRailLog;
    static NSUInteger railLogs;
    if (![railLog isEqualToString:lastRailLog] && railLogs++ < 40) {
        lastRailLog = [railLog copy];
        YTKACEDebugLog(@"shorts", @"rail%@", railLog);
    }
}

static void YTKACEPositionShortsDownload(UIView *host,
                                         UIView *action,
                                         UIButton *download) {
    NSArray<NSLayoutConstraint *> *constraints = objc_getAssociatedObject(
        download, YTKACEShortsDownloadConstraintsAssociation);
    NSInteger position = [NSUserDefaults.standardUserDefaults
        integerForKey:@"YTKACE.Preference.Shorts.DownloadPosition"];
    BOOL legacyHost = [NSStringFromClass(host.class) containsString:@"ReelWatchPlaybackOverlayView"];
    if (position == 0 && !legacyHost) {
        if (constraints.count != 0) [NSLayoutConstraint deactivateConstraints:constraints];
        download.translatesAutoresizingMaskIntoConstraints = YES;
        UIEdgeInsets safe = host.safeAreaInsets;
        download.frame = CGRectMake(round(CGRectGetWidth(host.bounds) - safe.right - 12.0 - 36.0),
                                    round(safe.top + 65.0), 36.0, 36.0);
        download.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
        return;
    }
    if (position == 0) {
        if (download.translatesAutoresizingMaskIntoConstraints) {
            download.translatesAutoresizingMaskIntoConstraints = NO;
        }
        if (constraints == nil) {
            constraints = @[
                [download.widthAnchor constraintEqualToConstant:36.0],
                [download.heightAnchor constraintEqualToConstant:36.0],
                [download.trailingAnchor constraintEqualToAnchor:
                    host.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
                [download.topAnchor constraintEqualToAnchor:
                    host.safeAreaLayoutGuide.topAnchor constant:65.0]
            ];
            objc_setAssociatedObject(download,
                YTKACEShortsDownloadConstraintsAssociation,
                constraints, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [NSLayoutConstraint activateConstraints:constraints];
        [host layoutIfNeeded];
        return;
    }

    if (constraints.count != 0) {
        [NSLayoutConstraint deactivateConstraints:constraints];
    }
    download.translatesAutoresizingMaskIntoConstraints = YES;
    CGFloat centerX = CGRectGetWidth(host.bounds) - 32.0;
    CGFloat top = host.safeAreaInsets.top + 65.0;
    if (action == nil && !CGRectIsEmpty(download.frame) &&
        CGRectGetWidth(download.frame) >= 35.0) {
        return;
    }
    if (action != nil) {
        CGRect frame = [action convertRect:action.bounds toView:host];
        centerX = CGRectGetMidX(frame);
        top = CGRectGetMinY(frame) - 48.0;
    }
    top = MAX(host.safeAreaInsets.top + 52.0, top);
    download.frame = CGRectMake(round(centerX - 18.0), round(top), 36.0, 36.0);
    if (action != nil) {
        // Switching tabs resizes the Shorts container, and YouTube moves the
        // rail after this layout pass without running it again, which left
        // Download where Like used to be. Place it again once things settle.
        __weak UIView *weakHost = host;
        __weak UIView *weakAction = action;
        __weak UIButton *weakDownload = download;
        for (NSNumber *delay in @[@0.05, @0.4]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIView *h = weakHost;
                UIView *a = weakAction;
                UIButton *d = weakDownload;
                if (h == nil || a == nil || d == nil || d.superview != h || a.window == nil) return;
                CGRect frame = [a convertRect:a.bounds toView:h];
                CGFloat settledTop = MAX(h.safeAreaInsets.top + 52.0, CGRectGetMinY(frame) - 48.0);
                CGRect settled = CGRectMake(round(CGRectGetMidX(frame) - 18.0), round(settledTop), 36.0, 36.0);
                if (!CGRectEqualToRect(settled, d.frame)) d.frame = settled;
            });
        }
    }
    download.autoresizingMask =
        UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
}

static NSString *YTKACEShortsHookKey(Class cls, SEL selector) {
    return [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls),
                                      NSStringFromSelector(selector)];
}

static IMP YTKACEShortsOriginal(id receiver, SEL selector,
                                NSUInteger ordinal) {
    NSUInteger candidate = 0;
    for (Class cls = object_getClass(receiver); cls != Nil;
         cls = class_getSuperclass(cls)) {
        IMP original = (IMP)[YTKACEShortsOriginals[
            YTKACEShortsHookKey(cls, selector)] pointerValue];
        if (original != NULL &&
            original != (IMP)YTKACEReelLayout &&
            original != (IMP)YTKACEReelOverlayLayout &&
            original != (IMP)YTKACEShortsControllerLayout &&
            original != (IMP)YTKACEPausedLayout &&
            original != (IMP)YTKACEInteractiveStickerLayout) {
            if (candidate == ordinal) {
                return original;
            }
            candidate++;
        }
    }
    return NULL;
}

static void YTKACEInvokeShortsOriginal(id receiver, SEL selector) {
    NSMutableDictionary *threadState = NSThread.currentThread.threadDictionary;
    NSString *depthKey = [NSString stringWithFormat:
        @"YTKACE.Shorts.%p.%@", receiver, NSStringFromSelector(selector)];
    NSUInteger depth = [threadState[depthKey] unsignedIntegerValue];
    IMP original = YTKACEShortsOriginal(receiver, selector, depth);
    if (original == NULL) return;

    threadState[depthKey] = @(depth + 1);
    @try {
        ((void (*)(id, SEL))original)(receiver, selector);
    } @finally {
        if (depth == 0) {
            [threadState removeObjectForKey:depthKey];
        } else {
            threadState[depthKey] = @(depth);
        }
    }
}

static Method YTKACEShortsDirectMethod(Class cls, SEL selector) {
    if (cls == Nil) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method result = NULL;
    for (unsigned int index = 0; index < count; index++) {
        if (method_getName(methods[index]) == selector) {
            result = methods[index];
            break;
        }
    }
    free(methods);
    return result;
}

static BOOL YTKACEShortsIsReplacement(IMP implementation) {
    return implementation == (IMP)YTKACEReelLayout ||
        implementation == (IMP)YTKACEReelOverlayLayout ||
        implementation == (IMP)YTKACEShortsControllerLayout ||
        implementation == (IMP)YTKACEPausedLayout ||
        implementation == (IMP)YTKACEInteractiveStickerLayout;
}

static id YTKACEShortsObject(id receiver, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [receiver respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(receiver, selector) : nil;
}

static id YTKACEShortsResponseFromObject(id object,
                                         NSHashTable *visited,
                                         NSUInteger depth) {
    if (object == nil || depth > 7 || [visited containsObject:object]) {
        return nil;
    }
    [visited addObject:object];
    id response = YTKACEShortsObject(object, @"contentPlayerResponse") ?:
        YTKACEShortsObject(object, @"playerResponse");
    if (response != nil) {
        return response;
    }
    for (NSString *name in @[@"_youtubeiOSPlayerViewController", @"parentResponder",
                              @"parentViewController", @"eventsDelegate",
                              @"playbackController", @"activeVideoPlayerOverlay"]) {
        id related = YTKACEShortsObject(object, name);
        response = YTKACEShortsResponseFromObject(related, visited, depth + 1);
        if (response != nil) {
            return response;
        }
    }
    if ([object isKindOfClass:UIResponder.class]) {
        return YTKACEShortsResponseFromObject(
            ((UIResponder *)object).nextResponder, visited, depth + 1);
    }
    return nil;
}

static NSMutableDictionary<NSString *, NSNumber *> *YTKACEShortsBarrenClasses;

static id YTKACEShortsPlayerResponseFromObject(id object) {
    if (object == nil) return nil;
    NSString *name = NSStringFromClass([object class]);
    if (YTKACEShortsBarrenClasses == nil) {
        YTKACEShortsBarrenClasses = [NSMutableDictionary dictionary];
    }
    if (YTKACEShortsBarrenClasses[name].integerValue >= 3) return nil;

    NSHashTable *visited = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsObjectPointerPersonality];
    id result = YTKACEShortsResponseFromObject(object, visited, 0);
    if (result != nil) {
        [YTKACEShortsBarrenClasses removeObjectForKey:name];
    } else {
        YTKACEShortsBarrenClasses[name] =
            @(YTKACEShortsBarrenClasses[name].integerValue + 1);
    }
    return result;
}

@interface YTKACEShortsDownloadTarget : NSObject
+ (instancetype)sharedTarget;
- (void)downloadTapped:(UIButton *)sender;
@end

@implementation YTKACEShortsDownloadTarget
+ (instancetype)sharedTarget {
    static YTKACEShortsDownloadTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ target = [YTKACEShortsDownloadTarget new]; });
    return target;
}
- (void)downloadTapped:(UIButton *)sender {
    [YTKACEShortsBarrenClasses removeAllObjects];
    id fromView = YTKACEShortsPlayerResponseFromObject(sender);
    id response = fromView ?: YTKACELatestShortsPlayerResponse;
    YTKACEDownloadCoordinator.sharedCoordinator.playerResponse = response;
    [YTKACEDownloadCoordinator.sharedCoordinator
        showShortsDownloadMenuFromView:sender];
}
@end

static double YTKACEShortsDouble(id receiver, NSArray<NSString *> *names) {
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if ([receiver respondsToSelector:selector]) {
            return ((double (*)(id, SEL))objc_msgSend)(receiver, selector);
        }
    }
    return 0.0;
}

static id YTKACEShortsParent(id receiver) {
    SEL selector = NSSelectorFromString(@"parentViewController");
    return [receiver respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(receiver, selector)
        : nil;
}

static BOOL YTKACEIsShortsController(id candidate) {
    if (![candidate isKindOfClass:UIViewController.class]) return NO;
    NSString *name = NSStringFromClass([candidate class]).lowercaseString;
    if ([name containsString:@"shorts"] || [name containsString:@"reel"]) {
        return YES;
    }
    for (NSString *selectorName in @[
        @"playbackSequentialItemControllerDidRequestNextReel:isAutoAdvance:",
        @"advanceToNextReelWithTransitionType:",
        @"autoAdvanceIfNeeded",
        @"reelContentViewRequestsAdvanceToNextVideo:",
        @"activeReelPlaybackVideoId",
        @"activeReelPlaybackVideoID",
        @"advanceToNextVideo:",
        @"advanceToNextVideo",
        @"scrollToNextVideo"
    ]) {
        if ([candidate respondsToSelector:NSSelectorFromString(selectorName)]) {
            return YES;
        }
    }
    return NO;
}

static void YTKACEAppendShortsChain(id start,
                                    NSMutableArray<UIViewController *> *results,
                                    NSHashTable *visited) {
    id current = start;
    for (NSInteger depth = 0; current != nil && depth < 28; depth++) {
        if ([visited containsObject:current]) break;
        [visited addObject:current];
        if (YTKACEIsShortsController(current) && ![results containsObject:current]) {
            [results addObject:(UIViewController *)current];
        }
        for (NSString *relKey in @[
            @"activePlaybackSequenceItemController",
            @"delegate",
            @"parentViewController",
            @"parentResponder",
            @"eventsDelegate",
            @"UIDelegate"
        ]) {
            id rel = YTKACEShortsObject(current, relKey);
            if (rel != nil && ![visited containsObject:rel] && YTKACEIsShortsController(rel) && ![results containsObject:rel]) {
                if ([relKey isEqualToString:@"activePlaybackSequenceItemController"]) {
                    [results insertObject:(UIViewController *)rel atIndex:0];
                } else {
                    [results addObject:(UIViewController *)rel];
                }
            }
        }
        id pageVC = YTKACEShortsObject(current, @"scrollablePageViewController");
        id currentVC = YTKACEShortsObject(pageVC, @"currentViewController");
        if (YTKACEIsShortsController(currentVC) && ![results containsObject:currentVC]) {
            [results insertObject:(UIViewController *)currentVC atIndex:0];
        }
        id next = YTKACEShortsParent(current);
        if (next == nil || next == current || [visited containsObject:next]) {
            next = YTKACEShortsObject(current, @"parentResponder");
        }
        if ((next == nil || next == current || [visited containsObject:next]) &&
            [current isKindOfClass:UIResponder.class]) {
            next = ((UIResponder *)current).nextResponder;
        }
        if (next == current) break;
        current = next;
    }
}

static NSArray<UIViewController *> *YTKACECollectShortsControllers(id receiver) {
    if (receiver == nil) return @[];
    NSMutableArray<UIViewController *> *controllers = [NSMutableArray array];
    NSHashTable *visited = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    YTKACEAppendShortsChain(receiver, controllers, visited);
    id playerView = YTKACEShortsObject(receiver, @"playerView");
    id delegate = YTKACEShortsObject(playerView, @"playerViewDelegate");
    YTKACEAppendShortsChain(delegate, controllers, visited);
    YTKACEAppendShortsChain(playerView, controllers, visited);
    if ([receiver isKindOfClass:UIViewController.class] &&
        ((UIViewController *)receiver).isViewLoaded) {
        YTKACEAppendShortsChain(((UIViewController *)receiver).view, controllers, visited);
    }
    for (UIViewController *found in [controllers copy]) {
        YTKACEAppendShortsChain(found, controllers, visited);
        if (found.isViewLoaded) {
            YTKACEAppendShortsChain(found.view, controllers, visited);
        }
    }
    return controllers;
}

static NSString *YTKACECurrentShortsVideoID(id player, NSArray<UIViewController *> *controllers) {
    for (NSString *selName in @[@"currentVideoID", @"videoId", @"activeVideoID", @"activeReelPlaybackVideoId", @"activeReelPlaybackVideoID"]) {
        id val = YTKACEShortsObject(player, selName);
        if ([val isKindOfClass:NSString.class] && ((NSString *)val).length > 0) {
            return (NSString *)val;
        }
    }
    id activeVideo = YTKACEShortsObject(player, @"activeVideo");
    if (activeVideo != nil) {
        id val = YTKACEShortsObject(activeVideo, @"videoId");
        if (![val isKindOfClass:NSString.class]) {
            id single = YTKACEShortsObject(activeVideo, @"singleVideo");
            val = YTKACEShortsObject(single, @"videoId");
        }
        if ([val isKindOfClass:NSString.class] && ((NSString *)val).length > 0) {
            return (NSString *)val;
        }
    }
    static NSArray<NSString *> *idSelectors;
    static dispatch_once_t idOnce;
    dispatch_once(&idOnce, ^{
        idSelectors = @[@"activeReelPlaybackVideoId", @"activeReelPlaybackVideoID",
                        @"activeVideoID", @"currentVideoID", @"videoId"];
    });
    for (UIViewController *vc in controllers) {
        for (NSString *selName in idSelectors) {
            id val = YTKACEShortsObject(vc, selName);
            if ([val isKindOfClass:NSString.class] && ((NSString *)val).length > 0) {
                return (NSString *)val;
            }
        }
    }
    return nil;
}

BOOL YTKACEResolveShortsPlayback(id player, NSString **videoID) {
    NSArray<UIViewController *> *controllers = YTKACECollectShortsControllers(player);
    if (videoID != NULL) *videoID = controllers.count > 0
        ? YTKACECurrentShortsVideoID(player, controllers) : nil;
    return controllers.count > 0 || YTKACEPlayerIsShorts(player);
}

BOOL YTKACEShortsPlayerIsScrubbing(id player) {
    for (id controller in YTKACECollectShortsControllers(player)) {
        Ivar token = class_getInstanceVariable(object_getClass(controller), "_scrubbingToken");
        if (token != NULL && ivar_getTypeEncoding(token)[0] == '@' &&
            object_getIvar(controller, token) != nil) return YES;
    }
    return NO;
}

static UIScrollView *YTKACEShortsFindPager(UIView *view, NSUInteger depth) {
    if (view == nil || depth > 8) return nil;
    if ([view isKindOfClass:UIScrollView.class]) {
        UIScrollView *sv = (UIScrollView *)view;
        CGFloat height = CGRectGetHeight(sv.bounds);
        if (height > 100.0 && sv.contentSize.height > height * 1.5) {
            return sv;
        }
    }
    for (UIView *sub in view.subviews) {
        UIScrollView *found = YTKACEShortsFindPager(sub, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static BOOL YTKACERequestNextReelFromController(id controller) {
    if (controller == nil) return NO;
    SEL reqPipSel = NSSelectorFromString(@"playbackSequentialItemControllerDidRequestNextReelFromPIP:isAutoAdvance:");
    SEL reqSel = NSSelectorFromString(@"playbackSequentialItemControllerDidRequestNextReel:isAutoAdvance:");
    SEL pipStateSel = NSSelectorFromString(@"isPictureInPicturePlayback");
    BOOL inPip = [controller respondsToSelector:pipStateSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(controller, pipStateSel);

    id delegate = YTKACEShortsObject(controller, @"delegate");
    if (delegate != nil && delegate != controller) {
        if (inPip && [delegate respondsToSelector:reqPipSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(delegate, reqPipSel, controller, YES);
            return YES;
        }
        if ([delegate respondsToSelector:reqSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(delegate, reqSel, controller, YES);
            return YES;
        }
    }

    if ([controller respondsToSelector:reqSel]) {
        id activeItem = YTKACEShortsObject(controller, @"activePlaybackSequenceItemController") ?: controller;
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, reqSel, activeItem, YES);
        return YES;
    }

    SEL transitionSel = NSSelectorFromString(@"advanceToNextReelWithTransitionType:");
    if ([controller respondsToSelector:transitionSel]) {
        ((void (*)(id, SEL, long long))objc_msgSend)(controller, transitionSel, 0);
        return YES;
    }

    SEL a11ySkipSel = NSSelectorFromString(@"a11yContainerViewDidTapSkipForwards:");
    if ([controller respondsToSelector:a11ySkipSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, a11ySkipSel, nil);
        return YES;
    }

    static NSArray<NSString *> *advanceSelectors;
    static dispatch_once_t advOnce;
    dispatch_once(&advOnce, ^{
        advanceSelectors = @[
            @"reelContentViewRequestsAdvanceToNextVideo:",
            @"advanceToNextVideo:",
            @"advanceToNextVideo",
            @"scrollToNextVideo"
        ];
    });
    for (NSString *name in advanceSelectors) {
        SEL selector = NSSelectorFromString(name);
        Method method = class_getInstanceMethod([controller class], selector);
        if (method == NULL) continue;
        unsigned int argCount = method_getNumberOfArguments(method);
        if (argCount == 3) {
            char *argType = method_copyArgumentType(method, 2);
            if (argType != NULL && (argType[0] == 'B' || argType[0] == 'c')) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, selector, YES);
            } else {
                id arg = YTKACEShortsObject(controller, @"contentView");
                ((void (*)(id, SEL, id))objc_msgSend)(controller, selector, arg);
            }
            if (argType != NULL) free(argType);
        } else if (argCount == 2) {
            ((void (*)(id, SEL))objc_msgSend)(controller, selector);
        } else {
            continue;
        }
        return YES;
    }
    SEL reelAdvance = NSSelectorFromString(@"advanceToNextReelWithTransitionType:");
    id current = controller;
    for (NSInteger depth = 0; current != nil && depth < 8; depth++) {
        Method method = class_getInstanceMethod([current class], reelAdvance);
        if (method != NULL) {
            char type[8] = {0};
            method_getArgumentType(method, 2, type, sizeof(type));
            if (strchr("qQiIlL", type[0]) != NULL && type[1] == 0) {
                ((void (*)(id, SEL, long long))objc_msgSend)(current, reelAdvance, 0);
                return YES;
            }
        }
        id parent = YTKACEShortsParent(current);
        current = parent != nil && parent != current ? parent
            : ([current isKindOfClass:UIResponder.class] ? ((UIResponder *)current).nextResponder : nil);
    }
    UIView *view = [controller isKindOfClass:UIViewController.class] ? ((UIViewController *)controller).view
        : ([controller isKindOfClass:UIView.class] ? (UIView *)controller : nil);
    for (UIView *candidate = view.superview; candidate != nil; candidate = candidate.superview) {
        if (![candidate isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *pager = (UIScrollView *)candidate;
        CGFloat page = CGRectGetHeight(pager.bounds);
        if (page < 100.0 || page < CGRectGetHeight(view.bounds) * 0.9) continue;
        CGFloat next = round(pager.contentOffset.y / page) * page + page;
        if (next > pager.contentSize.height - page + 1.0) break;
        [pager setContentOffset:CGPointMake(pager.contentOffset.x, next) animated:YES];
        return YES;
    }
    return NO;
}

static BOOL YTKACEAdvanceShort(NSArray<UIViewController *> *controllers, __unused id player) {
    for (UIViewController *controller in controllers) {
        if (YTKACERequestNextReelFromController(controller)) {
            return YES;
        }
    }
    for (UIViewController *controller in controllers) {
        if (controller.isViewLoaded) {
            UIScrollView *pager = YTKACEShortsFindPager(controller.view, 0);
            if (pager == nil && controller.view.superview != nil) {
                pager = YTKACEShortsFindPager(controller.view.superview, 0);
            }
            if (pager != nil) {
                CGFloat page = CGRectGetHeight(pager.bounds);
                if (page > 100.0) {
                    CGFloat next = round(pager.contentOffset.y / page) * page + page;
                    if (next <= pager.contentSize.height - page + 1.0) {
                        [pager setContentOffset:CGPointMake(pager.contentOffset.x, next) animated:YES];
                        return YES;
                    }
                }
            }
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.1) continue;
            UIScrollView *pager = YTKACEShortsFindPager(window, 0);
            if (pager != nil) {
                CGFloat page = CGRectGetHeight(pager.bounds);
                if (page > 100.0) {
                    CGFloat next = round(pager.contentOffset.y / page) * page + page;
                    if (next <= pager.contentSize.height - page + 1.0) {
                        [pager setContentOffset:CGPointMake(pager.contentOffset.x, next) animated:YES];
                        return YES;
                    }
                }
            }
        }
    }
    return NO;
}

static void YTKACEUpdateShortsProgress(void) {
    BOOL enabled = YTKACEFeatureEnabled(@"shortsProgress");
    CGFloat ratio = YTKACELastShortsDuration > 0.0
        ? (CGFloat)MIN(1.0, MAX(0.0, YTKACELastShortsTime / YTKACELastShortsDuration))
        : 0.0;
    for (UIView *view in YTKACEReelViews.allObjects) {
        CALayer *track = objc_getAssociatedObject(view, YTKACEShortsTrackAssociation);
        CALayer *fill = objc_getAssociatedObject(view, YTKACEShortsFillAssociation);
        track.hidden = !enabled;
        fill.hidden = !enabled;
        if (enabled) {
            CGFloat height = 3.0;
            track.frame = CGRectMake(0.0,
                                     MAX(0.0, CGRectGetHeight(view.bounds) - height),
                                     CGRectGetWidth(view.bounds),
                                     height);
            fill.frame = CGRectMake(0.0, 0.0,
                                    CGRectGetWidth(track.bounds) * ratio,
                                    height);
            YTKACEStyleProgressLayer(fill, CGRectGetWidth(track.bounds));
        }
    }
}

@interface YTKACEShortsPinchTarget : NSObject <UIGestureRecognizerDelegate>
@end

@implementation YTKACEShortsPinchTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    if ([other isKindOfClass:UIPinchGestureRecognizer.class]) return NO;
    if ([other.view isKindOfClass:UIScrollView.class] &&
        other == ((UIScrollView *)other.view).panGestureRecognizer) return NO;
    return YES;
}

- (void)stopPagerUnder:(UIView *)view {
    UIScrollView *pager = nil;
    for (UIView *candidate = view.superview; candidate != nil; candidate = candidate.superview) {
        if ([candidate isKindOfClass:UIScrollView.class]) {
            pager = (UIScrollView *)candidate;
            break;
        }
    }
    if (pager == nil) return;
    CGFloat page = CGRectGetHeight(pager.bounds);
    CGPoint offset = pager.contentOffset;
    pager.panGestureRecognizer.enabled = NO;
    pager.panGestureRecognizer.enabled = YES;
    if (page > 1.0) {
        CGFloat snapped = round(offset.y / page) * page;
        if (fabs(snapped - offset.y) > 0.5) [pager setContentOffset:CGPointMake(offset.x, snapped) animated:YES];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    if (![other isKindOfClass:UIPinchGestureRecognizer.class] || other == gesture) return NO;
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.PinchFullscreen");
}

- (void)pinched:(UIPinchGestureRecognizer *)pinch {
    if (pinch.state == UIGestureRecognizerStateBegan) {
        [self stopPagerUnder:pinch.view];
        return;
    }
    if (pinch.state != UIGestureRecognizerStateEnded) return;
    BOOL active = YTKACEShortsNewFullscreenActive();
    if (pinch.scale > 1.0 && !active) {
        YTKACESetShortsNewFullscreen(pinch.view, YES);
    } else if (pinch.scale < 1.0 && active) {
        YTKACESetShortsNewFullscreen(pinch.view, NO);
    }
}
@end

static const void *YTKACEShortsPinchAssociation = &YTKACEShortsPinchAssociation;
static const void *YTKACEShortsRetryAssociation = &YTKACEShortsRetryAssociation;
static void YTKACEConfigureReelView(UIView *receiver, BOOL showDownload);
static BOOL YTKACEAutoSkipLiveShort(id sender);
static IMP OriginalReelElementLayout;

// The Shorts top bar is its own element, so the Top Bar toggles for
// Messages and Search are applied here too. The buttons have no ids and
// localized labels, so they're matched by icon name.
extern "C" NSString *YTKACEElementIconName(UIView *view);
extern "C" void YTKACEEnsureElementIconNames(void);

static UIView *YTKACEShortsTopBar(UIView *view, NSUInteger depth) {
    if ([view.accessibilityIdentifier isEqualToString:@"eml.top_bar"]) return view;
    if (depth >= 4) return nil;
    for (UIView *child in view.subviews) {
        UIView *bar = YTKACEShortsTopBar(child, depth + 1);
        if (bar != nil) return bar;
    }
    return nil;
}

static NSString *YTKACEShortsTopBarHideKey(UIView *icon) {
    NSString *name = YTKACEElementIconName(icon).lastPathComponent.lowercaseString;
    if ([name hasPrefix:@"bubble_stack"]) return @"YTKACE.Preference.Navigation.MessagesHidden";
    if ([name containsString:@"search"]) return @"YTKACE.Preference.Navigation.SearchHidden";
    return nil;
}

extern "C" void YTKACEApplyShortsTopBarView(UIView *bar) {
    if (bar == nil) return;
    NSMutableArray<UIView *> *icons = [NSMutableArray array];
    for (UIView *child in bar.subviews) {
        CGSize size = child.bounds.size;
        if (size.width > 0.0 && size.width <= 48.0 && size.height <= 48.0) [icons addObject:child];
    }
    [icons sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return a.center.x < b.center.x ? NSOrderedAscending
            : (a.center.x > b.center.x ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableSet<UIView *> *removed = [NSMutableSet set];
    for (UIView *icon in icons) {
        NSString *key = YTKACEShortsTopBarHideKey(icon);
        if (key == nil) continue;
        BOOL hidden = YTKACEFeatureEnabled(key);
        YTKACESetShortsHidden(icon, hidden);
        if (hidden) [removed addObject:icon];
    }
    // Slide the buttons left of a hidden one over so there's no gap.
    CGFloat shift = 0.0;
    for (NSInteger i = (NSInteger)icons.count - 1; i >= 0; i--) {
        UIView *icon = icons[(NSUInteger)i];
        BOOL gone = [removed containsObject:icon];
        if (gone && (NSUInteger)i + 1 < icons.count) {
            shift += icons[(NSUInteger)i + 1].center.x - icon.center.x;
        }
        icon.transform = gone || shift == 0.0
            ? CGAffineTransformIdentity
            : CGAffineTransformMakeTranslation(shift, 0.0);
    }
}

// The buttons are often added after this layout, so the display view
// hook in ContentVisibilityHooks also calls in when one is added.
extern "C" void YTKACEShortsTopBarChildMoved(UIView *view) {
    UIView *bar = [view.accessibilityIdentifier isEqualToString:@"eml.top_bar"]
        ? view
        : ([view.superview.accessibilityIdentifier isEqualToString:@"eml.top_bar"] ? view.superview : nil);
    if (bar == nil) return;
    __weak UIView *weakBar = bar;
    [NSOperationQueue.mainQueue addOperationWithBlock:^{
        YTKACEApplyShortsTopBarView(weakBar);
    }];
}

static const void *YTKACELensElementAssociation = &YTKACELensElementAssociation;

// The "Lens" pill YouTube shows in the middle of a paused Short is its own
// element (lens_paused_state.eml). Checked once per renderer, since these
// views are reused for other elements.
static BOOL YTKACEIsLensElement(UIView *receiver) {
    if (![receiver respondsToSelector:@selector(elementRenderer)]) return NO;
    id renderer = ((id (*)(id, SEL))objc_msgSend)(receiver, @selector(elementRenderer));
    if (renderer == nil) return NO;
    NSArray *cached = objc_getAssociatedObject(receiver, YTKACELensElementAssociation);
    if (cached.count == 2 && cached[0] == renderer) return [cached[1] boolValue];
    BOOL lens = NO;
    if ([renderer respondsToSelector:@selector(data)]) {
        NSData *data = ((NSData *(*)(id, SEL))objc_msgSend)(renderer, @selector(data));
        static const char marker[] = "lens_paused_state";
        lens = data.length != 0 && memmem(data.bytes, data.length, marker, sizeof(marker) - 1) != NULL;
    }
    objc_setAssociatedObject(receiver, YTKACELensElementAssociation, @[renderer, @(lens)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return lens;
}

// YouTube shows and hides this view itself when you pause, so the element
// inside it is what gets hidden.
static void YTKACEApplyLensVisibility(UIView *receiver) {
    if (![receiver respondsToSelector:@selector(elementView)]) return;
    UIView *element = ((id (*)(id, SEL))objc_msgSend)(receiver, @selector(elementView));
    if (![element isKindOfClass:UIView.class]) return;
    YTKACESetShortsHidden(element, YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LensHidden") &&
                                   YTKACEIsLensElement(receiver));
}

// The Lens pill is swapped into an element view that's already laid out, so
// check again whenever the element changes.
static IMP OriginalElementUpdate;
static void YTKACEElementUpdate(UIView *receiver, SEL selector, id renderer, id responder) {
    ((void (*)(id, SEL, id, id))OriginalElementUpdate)(receiver, selector, renderer, responder);
    YTKACEApplyLensVisibility(receiver);
}

static IMP OriginalAsyncElementUpdate;
static void YTKACEAsyncElementUpdate(UIView *receiver, SEL selector, id renderer, id responder, id block) {
    ((void (*)(id, SEL, id, id, id))OriginalAsyncElementUpdate)(receiver, selector, renderer, responder, block);
    YTKACEApplyLensVisibility(receiver);
}

static void YTKACEReelElementLayout(UIView *receiver, SEL selector) {
    if (OriginalReelElementLayout != NULL) ((void (*)(id, SEL))OriginalReelElementLayout)(receiver, selector);
    YTKACEAutoSkipLiveShort(receiver);
    YTKACEApplyLensVisibility(receiver);
    YTKACEApplyShortsTopBarView(YTKACEShortsTopBar(receiver, 0));
    if (!YTKACEShortsNewFullscreenActive() || receiver.alpha <= 0.01 || receiver.window == nil) return;
    Class containerClass = NSClassFromString(@"YTReelContainerView");
    UIView *container = receiver.superview;
    for (NSUInteger depth = 0; container != nil && depth < 8 && ![container isKindOfClass:containerClass]; depth++) {
        container = container.superview;
    }
    if (![container isKindOfClass:containerClass]) return;
    YTKACERegisterFadedShortsContainer(container);
    YTKACEFadeShortsElement(receiver);
}

static void YTKACEPrepareNewShortsContainer(UIView *receiver) {
    if (![NSStringFromClass(receiver.class) isEqualToString:@"YTReelContainerView"]) return;
    if (objc_getAssociatedObject(receiver, YTKACEShortsPinchAssociation) == nil) {
        static YTKACEShortsPinchTarget *target;
        if (target == nil) target = [YTKACEShortsPinchTarget new];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:target
                                                                                    action:@selector(pinched:)];
        pinch.delegate = target;
        pinch.cancelsTouchesInView = NO;
        [receiver addGestureRecognizer:pinch];
        objc_setAssociatedObject(receiver, YTKACEShortsPinchAssociation, pinch, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void YTKACEConfigureReelView(UIView *receiver, BOOL showDownload) {
    [YTKACEReelViews addObject:receiver];
    YTKACEPrepareNewShortsContainer(receiver);
    if (![NSStringFromClass(receiver.class) containsString:@"PlayerView"]) {
        CALayer *track = objc_getAssociatedObject(receiver, YTKACEShortsTrackAssociation);
        CALayer *fill = objc_getAssociatedObject(receiver, YTKACEShortsFillAssociation);
        if (track == nil) {
            track = [CALayer layer];
            track.backgroundColor = [UIColor colorWithWhite:0.45 alpha:0.55].CGColor;
            track.zPosition = 10000.0;
            track.hidden = !YTKACEFeatureEnabled(@"shortsProgress");
            fill = [CALayer layer];
            fill.backgroundColor = UIColor.redColor.CGColor;
            fill.hidden = track.hidden;
            objc_setAssociatedObject(receiver, YTKACEShortsFillAssociation,
                                     fill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [track addSublayer:fill];
            [receiver.layer addSublayer:track];
            objc_setAssociatedObject(receiver, YTKACEShortsTrackAssociation,
                                     track, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(receiver, YTKACEShortsFillAssociation,
                                     fill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (showDownload) {
        YTKACEApplyShortsActionVisibility(receiver);
        YTKACECompactShortsRail(receiver);
    }
    BOOL visibleHost = receiver.window != nil && !receiver.hidden &&
        receiver.alpha > 0.05 && CGRectGetWidth(receiver.bounds) > 200.0 &&
        CGRectGetHeight(receiver.bounds) > 300.0;
    UIView *action = showDownload && visibleHost
        ? YTKACEVisibleShortsAction(receiver)
        : nil;
    UIView *downloadHost = action == nil
        ? YTKACECurrentShortsPlaybackOverlay(receiver)
        : YTKACEShortsPlaybackOverlay(action, receiver);
    if (![NSStringFromClass(downloadHost.class) containsString:@"ReelWatchPlaybackOverlayView"]) {
        Class containerClass = NSClassFromString(@"YTReelContainerView");
        UIView *container = nil;
        for (UIView *candidate = action ?: receiver; candidate != nil; candidate = candidate.superview) {
            if (containerClass != Nil && [candidate isKindOfClass:containerClass]) {
                container = candidate;
                break;
            }
        }
        if (container == nil && containerClass != Nil && [receiver isKindOfClass:containerClass]) container = receiver;
        if (container != nil && showDownload && visibleHost) downloadHost = container;
        else if (container == nil && downloadHost != nil &&
                 ![NSStringFromClass(downloadHost.class) containsString:@"ReelWatchPlaybackOverlayView"]) downloadHost = nil;
    }
    UIButton *download = objc_getAssociatedObject(
        downloadHost, YTKACEShortsDownloadAssociation);
    if (showDownload && visibleHost && downloadHost != nil &&
        download == nil) {
        download = [UIButton buttonWithType:UIButtonTypeSystem];
        download.tag = YTKACEShortsDownloadTag;
        download.accessibilityIdentifier = @"YTKACE Shorts Download";
        download.accessibilityLabel = YTKACELocalized(@"Download Short");
        download.tintColor = UIColor.whiteColor;
        [download setImage:YTKACEDownloadGlyphImage()
                  forState:UIControlStateNormal];
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:20.0
                                                            weight:UIImageSymbolWeightMedium];
        [download setPreferredSymbolConfiguration:configuration
                                  forImageInState:UIControlStateNormal];
        download.layer.shadowColor = UIColor.blackColor.CGColor;
        download.layer.shadowOpacity = 0.55;
        download.layer.shadowRadius = 4.0;
        download.layer.shadowOffset = CGSizeMake(0.0, 2.0);
        download.translatesAutoresizingMaskIntoConstraints = NO;
        [download addTarget:YTKACEShortsDownloadTarget.sharedTarget
                     action:@selector(downloadTapped:)
           forControlEvents:UIControlEventTouchUpInside];
        [downloadHost addSubview:download];
        objc_setAssociatedObject(downloadHost, YTKACEShortsDownloadAssociation,
            download, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (download != nil && download.superview == downloadHost) {
        if (action != nil) {
            objc_setAssociatedObject(download,
                YTKACEShortsDownloadAnchoredAssociation, @YES,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        BOOL railMode = [NSUserDefaults.standardUserDefaults
            integerForKey:@"YTKACE.Preference.Shorts.DownloadPosition"] != 0;
        BOOL anchored = [objc_getAssociatedObject(download,
            YTKACEShortsDownloadAnchoredAssociation) boolValue];
        BOOL legacyHost = [NSStringFromClass(downloadHost.class) containsString:@"ReelWatchPlaybackOverlayView"];
        download.hidden = !YTKACEDownloadsEnabled() ||
            (railMode && !anchored && (legacyHost || !YTKACEShortsNewFullscreenActive()));
        YTKACEPositionShortsDownload(downloadHost, action, download);
        [downloadHost bringSubviewToFront:download];
        NSMutableArray<UIView *> *stack =
            [NSMutableArray arrayWithObject:downloadHost];
        NSUInteger duplicates = 0;
        while (stack.count != 0) {
            UIView *candidate = stack.lastObject;
            [stack removeLastObject];
            for (UIView *subview in candidate.subviews) {
                if (subview.tag == YTKACEShortsDownloadTag &&
                    subview != download) {
                    duplicates++;
                    [subview removeFromSuperview];
                } else {
                    [stack addObject:subview];
                }
            }
        }
        (void)duplicates;
    }
    if (showDownload && visibleHost && downloadHost != nil) {
        YTKACEConfigureShortsSponsorSubmit(downloadHost, download, action);
    }
    if (showDownload && download != nil && download.hidden && YTKACEDownloadsEnabled() && action == nil &&
        downloadHost != nil) {
        NSUInteger retries = [objc_getAssociatedObject(downloadHost, YTKACEShortsRetryAssociation) unsignedIntegerValue];
        if (retries < 4) {
            objc_setAssociatedObject(downloadHost, YTKACEShortsRetryAssociation, @(retries + 1),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            static const double delays[] = {0.3, 0.7, 1.5, 3.0};
            __weak UIView *weakReceiver = receiver;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[retries] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIView *strongReceiver = weakReceiver;
                if (strongReceiver.window != nil) YTKACEConfigureReelView(strongReceiver, YES);
            });
        }
    } else if (download != nil && !download.hidden) {
        objc_setAssociatedObject(downloadHost, YTKACEShortsRetryAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    static NSTimeInterval lastResolve = 0.0;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (YTKACELatestShortsPlayerResponse == nil || now - lastResolve > 0.5) {
        lastResolve = now;
        id response = YTKACEShortsPlayerResponseFromObject(receiver);
        if (response != nil) {
            YTKACELatestShortsPlayerResponse = response;
        }
    }
    YTKACEUpdateShortsProgress();
}

static void YTKACEReelLayout(UIView *receiver, SEL selector) {
    YTKACEInvokeShortsOriginal(receiver, selector);
    if (![NSStringFromClass(receiver.class) containsString:@"PlayerView"]) {
        YTKACEConfigureReelView(receiver, NO);
    }
    YTKACEAutoSkipLiveShort(receiver);
}

static void YTKACEReelOverlayLayout(UIView *receiver, SEL selector) {
    YTKACEInvokeShortsOriginal(receiver, selector);
    YTKACEConfigureReelView(receiver, YES);
    YTKACEAutoSkipLiveShort(receiver);
}

static BOOL YTKACETextLooksLikeLive(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return NO;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || trimmed.length > 25) return NO;
    NSString *upper = [trimmed uppercaseString];

    static NSCharacterSet *leadingStripSet;
    static dispatch_once_t stripOnce;
    dispatch_once(&stripOnce, ^{
        NSMutableCharacterSet *set = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
        [set formUnionWithCharacterSet:[NSCharacterSet punctuationCharacterSet]];
        [set formUnionWithCharacterSet:[NSCharacterSet symbolCharacterSet]];
        leadingStripSet = [set copy];
    });

    NSString *cleaned = [upper stringByTrimmingCharactersInSet:leadingStripSet];

    if ([cleaned isEqualToString:@"LIVE"] ||
        [cleaned isEqualToString:@"DAL VIVO"] ||
        [cleaned isEqualToString:@"IN DIRETTA"] ||
        [cleaned isEqualToString:@"DIRETTA"] ||
        [cleaned isEqualToString:@"EN VIVO"] ||
        [cleaned isEqualToString:@"EN DIRECT"] ||
        [cleaned isEqualToString:@"AO VIVO"] ||
        [cleaned isEqualToString:@"DIRECTO"] ||
        [cleaned isEqualToString:@"CANLI"] ||
        [cleaned isEqualToString:@"실시간"] ||
        [cleaned isEqualToString:@"라이브"] ||
        [cleaned isEqualToString:@"直播"] ||
        [cleaned isEqualToString:@"ライブ"] ||
        [cleaned isEqualToString:@"ПРЯМОЙ ЭФИР"] ||
        [cleaned isEqualToString:@"В ЭФИРЕ"] ||
        [cleaned isEqualToString:@"مباشر"] ||
        [cleaned isEqualToString:@"LIVE STREAM"] ||
        [cleaned isEqualToString:@"LIVE STREAMING"] ||
        [cleaned isEqualToString:@"LIVE CHAT"] ||
        [cleaned isEqualToString:@"LIVE NOW"]) {
        return YES;
    }

    if ([cleaned hasPrefix:@"LIVE •"] || [cleaned hasPrefix:@"LIVE•"] ||
        [cleaned hasPrefix:@"DAL VIVO •"] || [cleaned hasPrefix:@"DAL VIVO•"] ||
        [cleaned hasPrefix:@"IN DIRETTA •"] || [cleaned hasPrefix:@"IN DIRETTA•"]) {
        return YES;
    }

    NSString *lower = [trimmed lowercaseString];
    if ([lower isEqualToString:@"dal vivo"] ||
        [lower isEqualToString:@"in diretta"] ||
        [lower isEqualToString:@"live stream"] ||
        [lower isEqualToString:@"live streaming"] ||
        [lower isEqualToString:@"diretta streaming"] ||
        [lower isEqualToString:@"streaming dal vivo"] ||
        [lower isEqualToString:@"live chat"] ||
        [lower isEqualToString:@"live broadcast"] ||
        [lower isEqualToString:@"trasmissione dal vivo"] ||
        [lower containsString:@"tocca per guardare live"] ||
        [lower containsString:@"tocca per guardare il live"] ||
        [lower containsString:@"tap to watch live"] ||
        [lower containsString:@"entra nella live"]) {
        return YES;
    }
    return NO;
}

static BOOL YTKACEShortsViewHasLiveBadge(UIView *view, NSUInteger depth) {
    if (view == nil || depth > 20) return NO;
    if (view.hidden || (view.alpha < 0.05 && depth == 0)) return NO;

    NSString *name = NSStringFromClass(view.class).lowercaseString;
    if ([name containsString:@"reellive"] ||
        [name containsString:@"liveoverlay"] ||
        [name containsString:@"livebadge"] ||
        [name containsString:@"liveindicator"] ||
        [name containsString:@"livestatus"] ||
        [name containsString:@"livewatch"] ||
        [name containsString:@"livechat"] ||
        [name containsString:@"liveitem"]) {
        return YES;
    }

    NSString *ident = view.accessibilityIdentifier.lowercaseString ?: @"";
    if ([ident containsString:@"reel_live"] ||
        [ident containsString:@"live_badge"] ||
        [ident containsString:@"live_indicator"] ||
        [ident containsString:@"live_stream"] ||
        [ident containsString:@"live_overlay"] ||
        [ident containsString:@"live_status"] ||
        [ident containsString:@"live_chat"] ||
        [ident containsString:@"live_tag"] ||
        [ident containsString:@"live_pill"]) {
        return YES;
    }

    if (YTKACETextLooksLikeLive(view.accessibilityLabel)) return YES;

    if ([view isKindOfClass:UILabel.class]) {
        UILabel *lbl = (UILabel *)view;
        if (YTKACETextLooksLikeLive(lbl.text)) return YES;
        if (YTKACETextLooksLikeLive(lbl.attributedText.string)) return YES;
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *btn = (UIButton *)view;
        if (YTKACETextLooksLikeLive([btn titleForState:UIControlStateNormal])) return YES;
        if (YTKACETextLooksLikeLive(btn.titleLabel.text)) return YES;
    } else {
        for (NSString *textProp in @[@"text", @"title", @"badgeText"]) {
            SEL sel = NSSelectorFromString(textProp);
            if ([view respondsToSelector:sel]) {
                id val = ((id (*)(id, SEL))objc_msgSend)(view, sel);
                if ([val isKindOfClass:NSString.class] && YTKACETextLooksLikeLive((NSString *)val)) return YES;
                if ([val isKindOfClass:NSAttributedString.class] && YTKACETextLooksLikeLive(((NSAttributedString *)val).string)) return YES;
            }
        }
    }

    for (UIView *child in view.subviews) {
        if (child.hidden) continue;
        if (YTKACEShortsViewHasLiveBadge(child, depth + 1)) return YES;
    }
    return NO;
}

static BOOL YTKACEShortsIsLivePlayback(UIViewController *controller, id player) {
    if (player != nil) {
        for (NSString *selName in @[@"isLivePlayback", @"isLive", @"isLiveStream", @"isLiveContent"]) {
            SEL sel = NSSelectorFromString(selName);
            if ([player respondsToSelector:sel]) {
                NSMethodSignature *sig = [player methodSignatureForSelector:sel];
                if (sig != nil) {
                    const char *type = [sig methodReturnType];
                    if (type != NULL && (type[0] == 'B' || type[0] == 'c')) {
                        if (((BOOL (*)(id, SEL))objc_msgSend)(player, sel)) return YES;
                    }
                }
            }
        }
        for (NSString *sub in @[@"activeVideo", @"currentVideo", @"singleVideo", @"playbackData", @"playerResponse"]) {
            id subObj = YTKACEShortsObject(player, sub);
            if (subObj != nil && subObj != player) {
                if (YTKACEShortsIsLivePlayback(nil, subObj)) return YES;
            }
        }
    }

    if (controller != nil) {
        NSString *ctrlClass = NSStringFromClass(controller.class).lowercaseString;
        if ([ctrlClass containsString:@"reellive"] ||
            [ctrlClass containsString:@"livewatch"] ||
            [ctrlClass containsString:@"liveplayer"] ||
            [ctrlClass containsString:@"liveplayback"]) {
            return YES;
        }

        static NSArray<NSString *> *itemKeys;
        static dispatch_once_t itemOnce;
        dispatch_once(&itemOnce, ^{
            itemKeys = @[
                @"activePlaybackSequenceItemController",
                @"activeItemController",
                @"currentItemController",
                @"currentPlaybackItemController",
                @"activeReelController",
                @"activeReelItem",
                @"currentReelItem",
                @"activePlaybackItem",
                @"currentPlaybackItem",
                @"activeItem"
            ];
        });

        id currentItem = nil;
        for (NSString *key in itemKeys) {
            currentItem = YTKACEShortsObject(controller, key);
            if (currentItem != nil) break;
        }
        if (currentItem == nil) currentItem = controller;

        if (currentItem != controller) {
            NSString *itemClass = NSStringFromClass([currentItem class]).lowercaseString;
            if ([itemClass containsString:@"reellive"] ||
                [itemClass containsString:@"livewatch"] ||
                [itemClass containsString:@"liveplayer"] ||
                [itemClass containsString:@"liveplayback"]) {
                return YES;
            }
        }

        id itemPlayer = YTKACEShortsObject(currentItem, @"player") ?:
                        YTKACEShortsObject(controller, @"player") ?:
                        YTKACEShortsObject(controller, @"playerViewController") ?:
                        YTKACEShortsObject(controller, @"reelPlayerViewController");
        if (itemPlayer != nil && itemPlayer != player) {
            if (YTKACEShortsIsLivePlayback(nil, itemPlayer)) return YES;
        }

        id model = YTKACEShortsObject(currentItem, @"contentModel") ?:
                   YTKACEShortsObject(currentItem, @"reelModel") ?:
                   YTKACEShortsObject(currentItem, @"model") ?:
                   YTKACEShortsObject(currentItem, @"entry") ?:
                   YTKACEShortsObject(controller, @"contentModel") ?:
                   YTKACEShortsObject(controller, @"reelModel") ?:
                   YTKACEShortsObject(controller, @"model") ?:
                   YTKACEShortsObject(controller, @"entry");
        if (model != nil) {
            NSString *modelName = NSStringFromClass([model class]).lowercaseString;
            if ([modelName containsString:@"live"]) return YES;
            id nonVideo = YTKACEShortsObject(model, @"nonVideoContentModel");
            if (nonVideo != nil) {
                if (YTKACEShortsObject(nonVideo, @"reelLiveItemRenderer") != nil ||
                    [NSStringFromClass([nonVideo class]).lowercaseString containsString:@"live"]) {
                    return YES;
                }
            }
            if (YTKACEShortsObject(model, @"reelLiveItemRenderer") != nil) return YES;
            for (NSString *selName in @[@"isLive", @"isLivePlayback", @"isLiveStream", @"isLiveContent", @"hasReelLiveItemRenderer"]) {
                SEL sel = NSSelectorFromString(selName);
                if ([model respondsToSelector:sel]) {
                    NSMethodSignature *sig = [model methodSignatureForSelector:sel];
                    if (sig != nil) {
                        const char *type = [sig methodReturnType];
                        if (type != NULL && (type[0] == 'B' || type[0] == 'c')) {
                            if (((BOOL (*)(id, SEL))objc_msgSend)(model, sel)) return YES;
                        }
                    }
                }
            }
        }

        id response = YTKACEShortsPlayerResponseFromObject(currentItem) ?:
                      YTKACEShortsPlayerResponseFromObject(controller);
        if (response != nil) {
            id videoDetails = YTKACEShortsObject(response, @"videoDetails");
            if (videoDetails != nil) {
                for (NSString *selName in @[@"isLive", @"isLiveContent", @"isLivePlayback"]) {
                    SEL sel = NSSelectorFromString(selName);
                    if ([videoDetails respondsToSelector:sel]) {
                        NSMethodSignature *sig = [videoDetails methodSignatureForSelector:sel];
                        if (sig != nil) {
                            const char *type = [sig methodReturnType];
                            if (type != NULL && (type[0] == 'B' || type[0] == 'c')) {
                                if (((BOOL (*)(id, SEL))objc_msgSend)(videoDetails, sel)) return YES;
                            }
                        }
                    }
                }
            }
            if (YTKACEShortsObject(response, @"liveBroadcastDetails") != nil) return YES;
        }

        id pageVC = YTKACEShortsObject(controller, @"scrollablePageViewController");
        if (pageVC != nil) {
            id currentVC = YTKACEShortsObject(pageVC, @"currentViewController");
            if (currentVC != nil && currentVC != controller) {
                if (YTKACEShortsIsLivePlayback(currentVC, nil)) return YES;
            }
        }

        if (controller.isViewLoaded && YTKACEShortsViewHasLiveBadge(controller.view, 0)) {
            return YES;
        }
    }

    return NO;
}

static CFTimeInterval YTKACELastLiveAdvanceTime = 0.0;
static const void *YTKACEShortsLiveSkippedAssociation = &YTKACEShortsLiveSkippedAssociation;

static BOOL YTKACEAutoSkipLiveShort(id sender) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LiveHidden")) return NO;
    if (sender == nil) return NO;

    CFTimeInterval now = CACurrentMediaTime();
    if (now - YTKACELastLiveAdvanceTime < 1.0) return NO;

    if ([sender isKindOfClass:UIView.class]) {
        UIView *v = (UIView *)sender;
        if (v.window == nil && v.superview == nil) return NO;
    } else if ([sender isKindOfClass:UIViewController.class]) {
        UIViewController *vc = (UIViewController *)sender;
        if (vc.isViewLoaded && vc.view.window == nil && vc.view.superview == nil) return NO;
    }

    NSArray<UIViewController *> *controllers = YTKACECollectShortsControllers(sender);
    UIViewController *topShorts = controllers.firstObject;
    if (topShorts != nil && [objc_getAssociatedObject(topShorts, YTKACEShortsLiveSkippedAssociation) boolValue]) {
        return NO;
    }

    BOOL isLive = NO;
    for (UIViewController *vc in controllers) {
        if (YTKACEShortsIsLivePlayback(vc, nil)) {
            isLive = YES;
            break;
        }
    }
    if (!isLive && [sender isKindOfClass:UIView.class]) {
        isLive = YTKACEShortsViewHasLiveBadge((UIView *)sender, 0);
    }
    if (!isLive && topShorts != nil && topShorts.isViewLoaded) {
        isLive = YTKACEShortsViewHasLiveBadge(topShorts.view, 0);
    }

    if (isLive) {
        YTKACELastLiveAdvanceTime = now;
        if (topShorts != nil) {
            objc_setAssociatedObject(topShorts, YTKACEShortsLiveSkippedAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEAdvanceShort(controllers, nil);
        });
        return YES;
    }
    return NO;
}

static void YTKACEShortsControllerLayout(UIViewController *receiver,
                                         SEL selector) {
    YTKACEInvokeShortsOriginal(receiver, selector);
    YTKACEConfigureReelView(receiver.view, YES);
    YTKACEAutoSkipLiveShort(receiver);
    if (![objc_getAssociatedObject(receiver,
            YTKACEShortsInitialRefreshAssociation) boolValue]) {
        objc_setAssociatedObject(receiver,
            YTKACEShortsInitialRefreshAssociation, @YES,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak UIViewController *weakReceiver = receiver;
        for (NSNumber *delay in @[@0.10, @0.30, @0.60, @1.00]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                    UIViewController *controller = weakReceiver;
                    if (controller.view.window != nil) {
                        YTKACEConfigureReelView(controller.view, YES);
                    }
                });
        }
    }
}

static void YTKACEPausedLayout(UIView *receiver, SEL selector) {
    YTKACEInvokeShortsOriginal(receiver, selector);
    BOOL hidden = YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.PauseCardHidden");
    YTKACESetShortsHidden(receiver, hidden);
}

static void YTKACEInteractiveStickerLayout(UIView *receiver, SEL selector) {
    YTKACEInvokeShortsOriginal(receiver, selector);
    NSString *token = [NSString stringWithFormat:@"%@ %@ %@",
        NSStringFromClass(receiver.class).lowercaseString,
        receiver.accessibilityIdentifier.lowercaseString ?: @"",
        receiver.description.lowercaseString ?: @""];
    BOOL product = YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden") &&
        ([token containsString:@"product"] ||
         [token containsString:@"shopping"]);
    BOOL stickerAd = YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.StickerAdsHidden") &&
        (([token containsString:@"sticker"] &&
          ([token containsString:@"sponsor"] ||
           [token containsString:@"promot"] ||
           [token containsString:@"brand"] ||
           [token containsString:@"product"])) ||
         [token containsString:@"shorts_ads_shopping"]);
    YTKACESetShortsHidden(receiver, product || stickerAd);
}

static void YTKACEInstallShortsLayout(NSString *className, IMP replacement) {
    Class cls = NSClassFromString(className);
    SEL selector = @selector(layoutSubviews);
    if (YTKACEShortsDirectMethod(cls, selector) == NULL) return;
    NSString *key = YTKACEShortsHookKey(cls, selector);
    if ([YTKACEShortsInstalledHooks containsObject:key]) return;
    IMP current = method_getImplementation(class_getInstanceMethod(cls, selector));
    if (YTKACEShortsIsReplacement(current)) return;
    IMP original = NULL;
    if (YTKACEInstallInstanceHook(className, @"layoutSubviews",
                                  replacement, &original) &&
        original != NULL && !YTKACEShortsIsReplacement(original)) {
        YTKACEShortsOriginals[key] =
            [NSValue valueWithPointer:(const void *)original];
        [YTKACEShortsInstalledHooks addObject:key];
    }
}

static void YTKACEInstallShortsController(NSString *className) {
    SEL selector = @selector(viewDidLayoutSubviews);
    Class cls = NSClassFromString(className);
    if (YTKACEShortsDirectMethod(cls, selector) == NULL) return;
    NSString *key = YTKACEShortsHookKey(cls, selector);
    if ([YTKACEShortsInstalledHooks containsObject:key]) return;
    IMP current = method_getImplementation(class_getInstanceMethod(cls, selector));
    if (YTKACEShortsIsReplacement(current)) return;
    IMP original = NULL;
    if (YTKACEInstallInstanceHook(className,
                                  NSStringFromSelector(selector),
                                  (IMP)YTKACEShortsControllerLayout,
                                  &original) && original != NULL &&
        !YTKACEShortsIsReplacement(original)) {
        YTKACEShortsOriginals[key] =
            [NSValue valueWithPointer:(const void *)original];
        [YTKACEShortsInstalledHooks addObject:key];
    }
}

static const void *YTKACEShortsLoopAssociation = &YTKACEShortsLoopAssociation;
static CFTimeInterval YTKACELastShortsAdvanceTime = 0.0;
static NSString *YTKACELastAdvancedShortsToken = nil;
static double YTKACEPrevShortsTime = 0.0;
static NSString *YTKACEPrevShortsToken = nil;

static IMP OriginalReelEnablePIPAutoAdvance;
static IMP OriginalReelShouldAutoAdvance;
static IMP OriginalReelShouldAutoAdvanceInPip;
static IMP OriginalReelContainerAutoAdvanceIfNeeded;
static IMP OriginalReelContainerHandleLoopBehavior;
static IMP OriginalReelPlayerHandleLoopBehavior;

static BOOL YTKACEReelEnablePIPAutoAdvance(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"autoSkipShorts")) return YES;
    return OriginalReelEnablePIPAutoAdvance != NULL
        ? ((BOOL (*)(id, SEL))OriginalReelEnablePIPAutoAdvance)(receiver, selector)
        : NO;
}

static BOOL YTKACEReelShouldAutoAdvance(id receiver, SEL selector) {
    if (YTKACEShortsLimitReached()) return NO;
    if (YTKACEFeatureEnabled(@"autoSkipShorts")) return YES;
    return OriginalReelShouldAutoAdvance != NULL
        ? ((BOOL (*)(id, SEL))OriginalReelShouldAutoAdvance)(receiver, selector)
        : NO;
}

static BOOL YTKACEReelShouldAutoAdvanceInPip(id receiver, SEL selector) {
    if (YTKACEShortsLimitReached()) return NO;
    if (YTKACEFeatureEnabled(@"autoSkipShorts")) return YES;
    return OriginalReelShouldAutoAdvanceInPip != NULL
        ? ((BOOL (*)(id, SEL))OriginalReelShouldAutoAdvanceInPip)(receiver, selector)
        : NO;
}

static BOOL YTKACEReelContainerAutoAdvanceIfNeeded(id receiver, SEL selector) {
    if (YTKACEShortsLimitReached()) return NO;
    if (OriginalReelContainerAutoAdvanceIfNeeded != NULL) {
        if (((BOOL (*)(id, SEL))OriginalReelContainerAutoAdvanceIfNeeded)(receiver, selector)) {
            YTKACELastShortsAdvanceTime = CACurrentMediaTime();
            return YES;
        }
    }
    if (!YTKACEFeatureEnabled(@"autoSkipShorts")) return NO;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - YTKACELastShortsAdvanceTime >= 1.0) {
        if (YTKACERequestNextReelFromController(receiver)) {
            YTKACELastShortsAdvanceTime = now;
        }
    }
    return YES;
}

static void YTKACEReelContainerHandleLoopBehavior(id receiver, SEL selector) {
    if (YTKACEShortsLimitReached()) return;
    if (!YTKACEFeatureEnabled(@"autoSkipShorts") &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LoopDisabled")) {
        SEL pause = NSSelectorFromString(@"pause");
        if ([receiver respondsToSelector:pause]) {
            ((void (*)(id, SEL))objc_msgSend)(receiver, pause);
        } else {
            id player = YTKACEShortsObject(receiver, @"player");
            if ([player respondsToSelector:pause]) {
                ((void (*)(id, SEL))objc_msgSend)(player, pause);
            }
        }
        return;
    }
    if (OriginalReelContainerHandleLoopBehavior != NULL) {
        ((void (*)(id, SEL))OriginalReelContainerHandleLoopBehavior)(receiver, selector);
    }
}

static void YTKACEReelPlayerHandleLoopBehavior(id receiver, SEL selector) {
    if (YTKACEShortsLimitReached()) return;
    if (YTKACEFeatureEnabled(@"autoSkipShorts")) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - YTKACELastShortsAdvanceTime >= 1.0) {
            if (YTKACERequestNextReelFromController(receiver)) {
                YTKACELastShortsAdvanceTime = now;
            }
        }
        return;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LoopDisabled")) {
        id player = YTKACEShortsObject(receiver, @"player");
        SEL pause = NSSelectorFromString(@"pause");
        if ([player respondsToSelector:pause]) {
            ((void (*)(id, SEL))objc_msgSend)(player, pause);
        }
        return;
    }
    if (OriginalReelPlayerHandleLoopBehavior != NULL) {
        ((void (*)(id, SEL))OriginalReelPlayerHandleLoopBehavior)(receiver, selector);
    }
}

// Comments (or the description) are open over the Short.
static BOOL YTKACEShortsPanelOpen(id shorts) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.AutoScrollWaitForComments")) return NO;
    UIWindow *window = [shorts isKindOfClass:UIViewController.class]
        ? ((UIViewController *)shorts).view.window : nil;
    if (window == nil) return NO;
    static Class panelClass;
    if (panelClass == Nil) panelClass = NSClassFromString(@"YTEngagementPanelView");
    if (panelClass == Nil) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    while (stack.count != 0) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (view.hidden || view.alpha < 0.01) continue;
        if ([view isKindOfClass:panelClass]) {
            CGRect frame = [view convertRect:view.bounds toView:nil];
            if (CGRectGetHeight(CGRectIntersection(frame, window.bounds)) > 40.0) return YES;
            continue;
        }
        [stack addObjectsFromArray:view.subviews];
    }
    return NO;
}

static void YTKACEShortsTimeChanged(NSNotification *notification) {
    id player = notification.object;
    NSArray<UIViewController *> *controllers = YTKACECollectShortsControllers(player);
    UIViewController *shorts = controllers.firstObject;
    if (shorts == nil) {
        return;
    }
    static CFTimeInterval lastLookup = 0.0;
    if (YTKACELatestShortsPlayerResponse == nil ||
        CACurrentMediaTime() - lastLookup > 1.0) {
        lastLookup = CACurrentMediaTime();
        id response = YTKACEShortsPlayerResponseFromObject(player);
        for (UIViewController *vc in controllers) {
            if (response != nil) break;
            response = YTKACEShortsPlayerResponseFromObject(vc);
        }
        if (response != nil) {
            YTKACELatestShortsPlayerResponse = response;
        }
    }
    double time = [notification.userInfo[@"time"] doubleValue];
    double duration = [notification.userInfo[@"duration"] doubleValue];
    if (duration <= 0.0) {
        id activeVideo = YTKACEShortsObject(player, @"activeVideo");
        duration = YTKACEShortsDouble(activeVideo, @[@"totalMediaTime", @"duration"]);
    }
    if (duration <= 0.0) {
        duration = YTKACEShortsDouble(player, @[
            @"currentVideoTotalMediaTime",
            @"currentVideoTotalTime",
            @"currentVideoDuration",
            @"totalMediaTime"
        ]);
    }
    if (duration <= 0.0) {
        duration = YTKACEShortsDouble(shorts, @[
            @"duration",
            @"totalMediaTime",
            @"currentVideoTotalMediaTime"
        ]);
    }
    YTKACELastShortsTime = time;
    YTKACELastShortsDuration = duration;
    YTKACEUpdateShortsProgress();

    if (YTKACEShortsLimitReached()) {
        return;
    }

    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LiveHidden")) {
        if (YTKACEAutoSkipLiveShort(shorts)) {
            return;
        }
    }

    if (shorts != nil) {
        objc_setAssociatedObject(shorts, YTKACEShortsLiveSkippedAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSString *videoID = YTKACECurrentShortsVideoID(player, controllers);
    NSString *token = videoID.length > 0
        ? videoID
        : [NSString stringWithFormat:@"%p-%.2f", shorts, duration];
    BOOL sameVideo = YTKACEPrevShortsToken != nil && [token isEqualToString:YTKACEPrevShortsToken];
    double prevTime = sameVideo ? YTKACEPrevShortsTime : 0.0;
    YTKACEPrevShortsToken = token;
    YTKACEPrevShortsTime = time;

    BOOL loopWrapped = sameVideo && duration > 1.0 &&
        prevTime >= MAX(1.0, duration - 1.5) &&
        time < 0.85 && time < prevTime - 0.5;

    if (!YTKACEFeatureEnabled(@"autoSkipShorts") && YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LoopDisabled") &&
        duration > 1.0) {
        if (time < duration * 0.5 && !loopWrapped) {
            objc_setAssociatedObject(shorts, YTKACEShortsLoopAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else if ((time >= duration - 0.35 || loopWrapped) &&
                   ![objc_getAssociatedObject(shorts, YTKACEShortsLoopAssociation) boolValue]) {
            objc_setAssociatedObject(shorts, YTKACEShortsLoopAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            SEL pause = NSSelectorFromString(@"pause");
            if ([player respondsToSelector:pause]) ((void (*)(id, SEL))objc_msgSend)(player, pause);
        }
        return;
    }
    if (!YTKACEFeatureEnabled(@"autoSkipShorts") || duration <= 1.0) {
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (time < duration * 0.5 && !loopWrapped && (now - YTKACELastShortsAdvanceTime > 0.8)) {
        objc_setAssociatedObject(shorts, YTKACEShortsSkipAssociation, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([token isEqualToString:YTKACELastAdvancedShortsToken]) {
            YTKACELastAdvancedShortsToken = nil;
        }
    }

    BOOL reachedEnd = (time >= duration - 0.30 && time > 0.4) || loopWrapped;
    BOOL alreadySkipped = [objc_getAssociatedObject(shorts, YTKACEShortsSkipAssociation) boolValue] &&
        [token isEqualToString:YTKACELastAdvancedShortsToken];
    if (!reachedEnd || alreadySkipped || now - YTKACELastShortsAdvanceTime < 1.0) return;
    // Hold off while comments are open; the next loop end tries again.
    if (YTKACEShortsPanelOpen(shorts)) return;
    objc_setAssociatedObject(shorts, YTKACEShortsSkipAssociation, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACELastShortsAdvanceTime = now;
    YTKACELastAdvancedShortsToken = token;
    id delayValue = YTKACEPreferenceObject(@"YTKACE.Preference.Shorts.AutoScrollDelay");
    const double delay = [delayValue respondsToSelector:@selector(doubleValue)]
        ? MAX(0.0, MIN([delayValue doubleValue], 5.0)) : 0.0;
    if (delay <= 0.0) {
        if (!YTKACEAdvanceShort(controllers, player)) {
            objc_setAssociatedObject(shorts, YTKACEShortsSkipAssociation, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACELastAdvancedShortsToken = nil;
        }
        return;
    }
    __weak id weakShorts = shorts;
    __weak id weakPlayer = player;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id strongShorts = weakShorts;
        id strongPlayer = weakPlayer;
        if (strongShorts == nil || strongPlayer == nil ||
            !YTKACEFeatureEnabled(@"autoSkipShorts")) {
            return;
        }
        // Skip if the user already moved to another Short.
        NSArray<UIViewController *> *current = YTKACECollectShortsControllers(strongPlayer);
        NSString *nowToken = YTKACECurrentShortsVideoID(strongPlayer, current);
        if (videoID.length > 0 && ![videoID isEqualToString:nowToken]) return;
        if (YTKACEShortsPanelOpen(strongShorts)) {
            objc_setAssociatedObject(strongShorts, YTKACEShortsSkipAssociation, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACELastAdvancedShortsToken = nil;
            return;
        }
        if (!YTKACEAdvanceShort(current, strongPlayer)) {
            objc_setAssociatedObject(strongShorts, YTKACEShortsSkipAssociation, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACELastAdvancedShortsToken = nil;
        }
    });
}

void YTKACEInstallShortsHooks(void) {
    YTKACEEnsureElementIconNames();
    if (YTKACEReelViews == nil) {
        YTKACEReelViews = [NSHashTable weakObjectsHashTable];
        YTKACEShortsOriginals = [NSMutableDictionary dictionary];
        YTKACEShortsInstalledHooks = [NSMutableSet set];
        [NSNotificationCenter.defaultCenter
            addObserverForName:@"YTKACEPlaybackTimeDidChange"
            object:nil
            queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *notification) {
                YTKACEShortsTimeChanged(notification);
            }];
    }
    YTKACEInstallInstanceHook(@"YTReelExperimentConfig",
                              @"enableReelsPIPAutoAdvance",
                              (IMP)YTKACEReelEnablePIPAutoAdvance,
                              &OriginalReelEnablePIPAutoAdvance);
    YTKACEInstallInstanceHook(@"YTReelAutoAdvanceController",
                              @"shouldAutoAdvance",
                              (IMP)YTKACEReelShouldAutoAdvance,
                              &OriginalReelShouldAutoAdvance);
    YTKACEInstallInstanceHook(@"YTReelAutoAdvanceController",
                              @"shouldAutoAdvanceInPip",
                              (IMP)YTKACEReelShouldAutoAdvanceInPip,
                              &OriginalReelShouldAutoAdvanceInPip);
    YTKACEInstallInstanceHook(@"YTReelContainerViewController",
                              @"autoAdvanceIfNeeded",
                              (IMP)YTKACEReelContainerAutoAdvanceIfNeeded,
                              &OriginalReelContainerAutoAdvanceIfNeeded);
    YTKACEInstallInstanceHook(@"YTReelContainerViewController",
                              @"handleLoopBehavior",
                              (IMP)YTKACEReelContainerHandleLoopBehavior,
                              &OriginalReelContainerHandleLoopBehavior);
    YTKACEInstallInstanceHook(@"YTReelPlayerViewController",
                              @"handleLoopBehavior",
                              (IMP)YTKACEReelPlayerHandleLoopBehavior,
                              &OriginalReelPlayerHandleLoopBehavior);
    for (NSString *className in @[
        @"YTReelContentView",
        @"YTReelPlayerView",
        @"YTShortsPlayerView",
        @"YTShortsPlayerViewControllerView",
        @"YTShortsPlayerViewSwift",
        @"YTReelLivePlayerOverlayView",
        @"YTReelLivePlaybackOverlayView",
        @"YTReelLiveItemCell",
        @"YTReelLiveItemView"
    ]) {
        YTKACEInstallShortsLayout(className, (IMP)YTKACEReelLayout);
    }
    YTKACEInstallInstanceHook(@"YTReelElementAsyncComponentView", @"layoutSubviews",
                              (IMP)YTKACEReelElementLayout, &OriginalReelElementLayout);
    YTKACEInstallInstanceHook(@"YTReelElementComponentView", @"updateElementRenderer:withParentResponder:",
                              (IMP)YTKACEElementUpdate, &OriginalElementUpdate);
    YTKACEInstallInstanceHook(@"YTReelElementAsyncComponentView",
                              @"updateElementRenderer:withParentResponder:asyncUpdateOnLoad:",
                              (IMP)YTKACEAsyncElementUpdate, &OriginalAsyncElementUpdate);
    YTKACEInstallShortsLayout(@"YTReelWatchPlaybackOverlayView",
                              (IMP)YTKACEReelOverlayLayout);
    for (NSString *className in @[
        @"YTAppReelWatchRootViewController",
        @"YTReelWatchRootViewController",
        @"YTReelContainerViewController",
        @"YTReelPlaybackViewController",
        @"YTReelPlayerViewController",
        @"YTShortsPlayerViewController",
        @"YTReelLivePlaybackViewController",
        @"YTReelLivePlayerViewController",
        @"YTReelLiveWatchRootViewController"
    ]) {
        YTKACEInstallShortsController(className);
    }
    for (NSString *className in @[
        @"YTReelPausedStateCarouselView",
        @"YTReelPlayerPausedStateView"
    ]) {
        YTKACEInstallShortsLayout(className, (IMP)YTKACEPausedLayout);
    }
    for (NSString *className in @[
        @"YTReelInteractiveStickerView",
        @"YTShortsStickersView",
        @"YTShortsStickersViewSwift"
    ]) {
        YTKACEInstallShortsLayout(className,
                                  (IMP)YTKACEInteractiveStickerLayout);
    }
}
