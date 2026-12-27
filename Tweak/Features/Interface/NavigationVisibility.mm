#import "OpenLink.h"
#import "NavigationVisibility.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <stdlib.h>

static IMP OriginalHeaderLogoLayout;
static IMP OriginalLogoViewLayout;
static IMP OriginalHeaderLogoSetHidden;
static IMP OriginalLogoViewSetHidden;
static IMP OriginalYTImageSetHidden;
static IMP OriginalQTMButtonLayout;
static IMP OriginalQTMButtonSetHidden;
static IMP OriginalQTMButtonSetIdentifier;
static IMP OriginalQTMButtonDidMoveToWindow;
static IMP OriginalQTMButtonSetTint;
static IMP OriginalQTMButtonSetImage;
static IMP OriginalNavigationImageSetTint;
static IMP OriginalNavigationImageSetImage;
static IMP OriginalYTImageViewLayout;
static IMP OriginalMainWindowTraitChanged;
static IMP OriginalRightNavigationTraitChanged;
static NSMutableDictionary<NSString *, NSValue *> *YTKACENavigationOriginals;
static const void *YTKACENavigationHiddenAssociation = &YTKACENavigationHiddenAssociation;
static BOOL YTKACENavigationObserverInstalled;
static NSHashTable<UIView *> *YTKACENavigationOwners;
static UIUserInterfaceStyle YTKACENavigationStyle = UIUserInterfaceStyleUnspecified;

static void YTKACEApplyNavigationWindows(void);
static void YTKACEApplyNavigationSelectors(id owner);
static BOOL YTKACEInsideRightNavigation(UIView *view);
static BOOL YTKACEIsNavigationIcon(UIView *view);
static UIView *YTKACENavigationValue(id owner, NSString *name);
static void YTKACEApplySearchOnlyFallback(UIView *nav);
static BOOL YTKACEIsSearchOnlyMode(void);
static BOOL YTKACEIsKeptNavigationView(UIView *view);
static BOOL YTKACEIsSearchNavigationView(UIView *view);

static NSValue *YTKACENavigationIMPValue(IMP implementation) {
    return [NSValue value:&implementation withObjCType:@encode(IMP)];
}

static IMP YTKACENavigationIMP(NSValue *value) {
    IMP implementation = NULL;
    [value getValue:&implementation];
    return implementation;
}

static NSString *YTKACENavigationHookKey(Class cls, SEL selector) {
    return [NSString stringWithFormat:@"%@|%@",
            NSStringFromClass(cls), NSStringFromSelector(selector)];
}

static IMP YTKACENavigationOriginal(id receiver, SEL selector) {
    for (Class cls = object_getClass(receiver); cls != Nil; cls = class_getSuperclass(cls)) {
        NSValue *value = YTKACENavigationOriginals[
            YTKACENavigationHookKey(cls, selector)
        ];
        if (value != nil) return YTKACENavigationIMP(value);
    }
    return NULL;
}

static void YTKACESetNavigationHidden(UIView *view, BOOL hidden) {
    if (view == nil ||
        [view.accessibilityLabel hasPrefix:@"YTKACE"] ||
        [view.accessibilityIdentifier hasPrefix:@"YTKACE"]) {
        return;
    }
    NSNumber *baseline = objc_getAssociatedObject(
        view,
        YTKACENavigationHiddenAssociation
    );
    if (hidden) {
        if (baseline == nil) {
            objc_setAssociatedObject(view,
                                     YTKACENavigationHiddenAssociation,
                                     @(view.hidden),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    } else if (baseline != nil) {
        view.hidden = baseline.boolValue;
        view.userInteractionEnabled = YES;
        objc_setAssociatedObject(view,
                                 YTKACENavigationHiddenAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static BOOL YTKACEIsMessagesToken(NSString *token) {
    return [token containsString:@"id.connections.inbox.button"] ||
        [token containsString:@"connectionsinboxbutton"] ||
        [token containsString:@"connections_inbox"] ||
        [token containsString:@"messages_inbox"] ||
        [token containsString:@"messagebutton"] ||
        [token containsString:@"messages button"] ||
        [token containsString:@"chatbutton"] ||
        [token containsString:@"inboxbutton"];
}

static id YTKACENavigationButton(id receiver, SEL selector) {
    IMP original = YTKACENavigationOriginal(receiver, selector);
    id value = original == NULL
        ? nil
        : ((id (*)(id, SEL))original)(receiver, selector);
    if ([value isKindOfClass:UIView.class]) {
        NSString *selectorName = NSStringFromSelector(selector).lowercaseString;
        BOOL messages = YTKACEIsMessagesToken(selectorName) ||
            [selectorName isEqualToString:@"connectionsbutton"] ||
            [selectorName isEqualToString:@"messagesbutton"] ||
            [selectorName isEqualToString:@"messagebutton"] ||
            [selectorName isEqualToString:@"chatbutton"] ||
            [selectorName isEqualToString:@"inboxbutton"];
        YTKACESetNavigationHidden(
            value,
            YTKACEFeatureEnabled(messages
                ? @"YTKACE.Preference.Navigation.MessagesHidden"
                : @"YTKACE.Preference.Navigation.NotificationsHidden")
        );
    }
    return value;
}

static void YTKACEInstallNavigationMethodHooks(void) {
    if (YTKACENavigationOriginals == nil) {
        YTKACENavigationOriginals = [NSMutableDictionary dictionary];
    }
    NSString *version = NSBundle.mainBundle
        .infoDictionary[@"CFBundleShortVersionString"] ?: @"unknown";
    NSString *cacheKey =
        [@"YTKACENavigationHookTargets." stringByAppendingString:version];
    NSDictionary<NSString *, NSValue *> *replacements = @{
        @"notificationButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"newNotificationButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"connectionsButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"messagesButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"messageButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"chatButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton),
        @"inboxButton":
            YTKACENavigationIMPValue((IMP)YTKACENavigationButton)
    };
    void (^applyTargets)(NSArray<NSString *> *) =
        ^(NSArray<NSString *> *targets) {
            for (NSString *target in targets) {
                NSArray<NSString *> *parts =
                    [target componentsSeparatedByString:@"|"];
                if (parts.count != 2) continue;
                Class cls = NSClassFromString(parts[0]);
                SEL selector = NSSelectorFromString(parts[1]);
                Method method = class_getInstanceMethod(cls, selector);
                NSValue *replacement = replacements[parts[1]];
                if (method == NULL || replacement == nil) continue;
                IMP hook = YTKACENavigationIMP(replacement);
                IMP original = method_getImplementation(method);
                if (original == hook) continue;
                YTKACENavigationOriginals[
                    YTKACENavigationHookKey(cls, selector)
                ] = YTKACENavigationIMPValue(original);
                method_setImplementation(method, hook);
            }
        };
    applyTargets([NSUserDefaults.standardUserDefaults arrayForKey:cacheKey]);
}

static void YTKACEDiscoverNavigationMethodHooks(void) {
    NSSet<NSString *> *selectors = [NSSet setWithArray:@[
        @"notificationButton",
        @"newNotificationButton",
        @"connectionsButton",
        @"messagesButton",
        @"messageButton",
        @"chatButton",
        @"inboxButton"
    ]];
    NSMutableOrderedSet<NSString *> *targets = [NSMutableOrderedSet orderedSet];
    for (NSString *scanName in YTKACEAppClassNames()) {
        Class cls = NSClassFromString(scanName);
        if (cls == Nil) continue;
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        for (unsigned int methodIndex = 0; methodIndex < methodCount; methodIndex++) {
            Method method = methods[methodIndex];
            SEL selector = method_getName(method);
            NSString *selectorName = NSStringFromSelector(selector);
            if (![selectors containsObject:selectorName]) continue;
            [targets addObject:[NSString stringWithFormat:@"%@|%@",
                NSStringFromClass(cls), selectorName]];
        }
        free(methods);
    }

    NSString *version = NSBundle.mainBundle
        .infoDictionary[@"CFBundleShortVersionString"] ?: @"unknown";
    NSString *cacheKey =
        [@"YTKACENavigationHookTargets." stringByAppendingString:version];
    NSArray<NSString *> *result = targets.array;
    [NSUserDefaults.standardUserDefaults setObject:result forKey:cacheKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        YTKACEInstallNavigationMethodHooks();
        YTKACEApplyNavigationWindows();
    });
}

static BOOL YTKACEMatchesAncestorButton(UIView *view, NSString *accessor) {
    SEL selector = NSSelectorFromString(accessor);
    for (UIView *ancestor = view.superview; ancestor != nil;
         ancestor = ancestor.superview) {
        if (![ancestor respondsToSelector:selector]) continue;
        UIView *button = ((id (*)(id, SEL))objc_msgSend)(ancestor, selector);
        if (![button isKindOfClass:UIView.class]) return NO;
        return button == view || [view isDescendantOfView:button];
    }
    return NO;
}

static const void *YTKACEMoreButtonFlag = &YTKACEMoreButtonFlag;
static BOOL YTKACEIsAccountLikeView(UIView *view);

static BOOL YTKACENavigationShouldHide(UIView *view) {
    if (!YTKACEIsNavigationIcon(view)) return NO;
    NSString *token = [[NSString stringWithFormat:@"%@ %@ %@",
                        NSStringFromClass(view.class),
                        view.accessibilityIdentifier ?: @"",
                        view.accessibilityLabel ?: @""] lowercaseString];
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.AccountHidden") &&
        ([token containsString:@"account"] ||
         [token containsString:@"avatar"] ||
         [token containsString:@"profile"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.SearchHidden") &&
        [token containsString:@"search"]) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.CastHidden") &&
        ([token containsString:@"cast"] ||
         [token containsString:@"airplay"] ||
         [token containsString:@"routebutton"] ||
         YTKACEMatchesAncestorButton(view, @"MDXButton"))) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.NotificationsHidden") &&
        ([token containsString:@"notification"] ||
         [token containsString:@"bell"] ||
         [token containsString:@"通知"] ||
         [token containsString:@"铃铛"] ||
         [token containsString:@"鈴鐺"] ||
         [token containsString:@"提醒"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.MessagesHidden") &&
        YTKACEInsideRightNavigation(view) &&
        (YTKACEIsMessagesToken(token) ||
         [token containsString:@"connections"] ||
         [token containsString:@"消息"] ||
         [token containsString:@"訊息"] ||
         [token containsString:@"私信"])) {
        return YES;
    }
    if (YTKACEInsideRightNavigation(view)) {
        if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.CreateHidden") &&
            ([token containsString:@"creat"] ||
             [token containsString:@"camera"] ||
             [token containsString:@"upload"] ||
             [token containsString:@"创建"] ||
             [token containsString:@"拍摄"] ||
             [token containsString:@"上传"] ||
             [token containsString:@"录制"] ||
             [token containsString:@"创作"])) {
            return YES;
        }
        if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.MoreHidden") &&
            ([token containsString:@"overflow"] ||
             [token containsString:@"more"] ||
             [token containsString:@"menu"] ||
             [token containsString:@"更多"] ||
             [token containsString:@"菜单"] ||
             [token containsString:@"选项"] ||
             [token containsString:@"其他操作"] ||
             (objc_getAssociatedObject(view, YTKACEMoreButtonFlag) != nil &&
              !YTKACEIsAccountLikeView(view)))) {
            return YES;
        }
    }
    return NO;
}

static BOOL YTKACEIsNavigationIcon(UIView *view) {
    NSString *token = [[NSString stringWithFormat:@"%@ %@ %@",
                        NSStringFromClass(view.class),
                        view.accessibilityIdentifier ?: @"",
                        view.accessibilityLabel ?: @""] lowercaseString];
    if ([token containsString:@"account"] ||
        [token containsString:@"avatar"] ||
        [token containsString:@"profile"] ||
        [token containsString:@"logo"]) return NO;
    // Tab bar items (like a Notifications tab) aren't top bar buttons.
    if ([token containsString:@"pivotbar"]) return NO;
    for (UIView *ancestor = view.superview; ancestor != nil; ancestor = ancestor.superview) {
        if ([NSStringFromClass(ancestor.class) containsString:@"PivotBar"]) return NO;
    }
    if ([token containsString:@"notification"] ||
        [token containsString:@"bell"] ||
        [token containsString:@"search"] ||
        [token containsString:@"cast"] ||
        [token containsString:@"airplay"] ||
        [token containsString:@"routebutton"] ||
        (YTKACEInsideRightNavigation(view) && YTKACEIsMessagesToken(token))) {
        return YES;
    }
    if (![view isKindOfClass:UIButton.class] &&
        ![view isKindOfClass:UIImageView.class]) return NO;
    for (UIView *ancestor = view.superview; ancestor != nil;
         ancestor = ancestor.superview) {
        NSString *name = NSStringFromClass(ancestor.class).lowercaseString;
        if ([name containsString:@"rightnavigation"] ||
            [name containsString:@"headernavigation"] ||
            [name containsString:@"topbar"]) return YES;
    }
    return NO;
}

static UIColor *YTKACENavigationForeground(UIView *view) {
    if (YTKACEInsideRightNavigation(view)) {
        UIUserInterfaceStyle style = YTKACENavigationStyle;
        if (style == UIUserInterfaceStyleUnspecified) {
            style = view.window.traitCollection.userInterfaceStyle;
        }
        if (style == UIUserInterfaceStyleUnspecified) {
            style = view.traitCollection.userInterfaceStyle;
        }
        return style == UIUserInterfaceStyleDark
            ? UIColor.whiteColor : UIColor.blackColor;
    }
    for (UIView *current = view.superview; current != nil;
         current = current.superview) {
        UIColor *resolved = [current.backgroundColor
            resolvedColorWithTraitCollection:view.traitCollection];
        CGFloat red = 0.0, green = 0.0, blue = 0.0, alpha = 0.0;
        if ([resolved getRed:&red green:&green blue:&blue alpha:&alpha] &&
            alpha > 0.5) {
            CGFloat luminance = red * 0.2126 + green * 0.7152 + blue * 0.0722;
            return luminance < 0.5 ? UIColor.whiteColor : UIColor.blackColor;
        }
    }
    return view.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
        ? UIColor.whiteColor : UIColor.blackColor;
}

static BOOL YTKACEInsideRightNavigation(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class)
                isEqualToString:@"YTRightNavigationButtons"]) return YES;
    }
    return NO;
}

static void YTKACEApplyNavigationTint(UIView *view, UIColor *color) {
    view.tintColor = color;
    if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        for (NSNumber *stateValue in @[@(UIControlStateNormal),
                                        @(UIControlStateHighlighted),
                                        @(UIControlStateSelected)]) {
            UIControlState state = (UIControlState)stateValue.unsignedIntegerValue;
            UIImage *image = [button imageForState:state];
            if (image != nil) {
                [button setImage:[image imageWithRenderingMode:
                    UIImageRenderingModeAlwaysTemplate] forState:state];
            }
        }
    } else if ([view isKindOfClass:UIImageView.class]) {
        UIImageView *imageView = (UIImageView *)view;
        if (imageView.image != nil) {
            imageView.image = [imageView.image imageWithRenderingMode:
                UIImageRenderingModeAlwaysTemplate];
        }
    }
    for (UIView *subview in view.subviews) {
        YTKACEApplyNavigationTint(subview, color);
    }
}

static void YTKACEApplyNavigationTree(UIView *view) {
    BOOL rightNavigation =
        [NSStringFromClass(view.class) isEqualToString:@"YTRightNavigationButtons"];
    if (rightNavigation) {
        YTKACEApplyNavigationSelectors(view);
    }
    YTKACESetNavigationHidden(view, YTKACENavigationShouldHide(view));
    if (YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEIsNavigationIcon(view)) {
        YTKACEApplyNavigationTint(view, YTKACENavigationForeground(view));
    }
    for (UIView *subview in view.subviews) {
        YTKACEApplyNavigationTree(subview);
    }
    // Last resort for "Search only": hide every button in the right navigation
    // bar that isn't Search or one of the items that must stay (account avatar,
    // settings gear). This also catches the notifications bell whose label or
    // identifier changes with the app version and language.
    if (rightNavigation) YTKACEApplySearchOnlyFallback(view);
}

void YTKACERefreshNavigationAppearance(void) {
    if (!YTKACEFeatureEnabled(YTKACEOLEDKey)) return;
    YTKACEApplyNavigationWindows();
    for (UIView *owner in YTKACENavigationOwners.allObjects) {
        YTKACEApplyNavigationSelectors(owner);
    }
}

static void YTKACEApplyNavigationWindows(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden) YTKACEApplyNavigationTree(window);
        }
    }
}

static UIView *YTKACENavigationValue(id owner, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if ([owner respondsToSelector:selector]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(owner, selector);
        if ([value isKindOfClass:UIView.class]) return value;
    }
    @try {
        id value = [owner valueForKey:name];
        return [value isKindOfClass:UIView.class] ? value : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL YTKACEIsAccountLikeView(UIView *view) {
    if (view == nil) return NO;
    if ([view isKindOfClass:NSClassFromString(@"YTAccountAvatarButton")]) {
        return YES;
    }
    NSString *token = [[NSString stringWithFormat:@"%@ %@ %@",
                        NSStringFromClass(view.class),
                        view.accessibilityIdentifier ?: @"",
                        view.accessibilityLabel ?: @""] lowercaseString];
    return [token containsString:@"account"] ||
        [token containsString:@"avatar"] ||
        [token containsString:@"profile"] ||
        [token containsString:@"账号"] ||
        [token containsString:@"头像"];
}

// The ivar named by `name` on `owner` if it holds a view. Direct ivar reads
// also find buttons whose getters the app doesn't expose as selectors.
static UIView *YTKACENavigationIvarView(id owner, NSString *name) {
    if (owner == nil || name.length == 0) return nil;
    Ivar ivar = class_getInstanceVariable([owner class], name.UTF8String);
    if (ivar != NULL) {
        id value = object_getIvar(owner, ivar);
        if ([value isKindOfClass:UIView.class]) return value;
    }
    return YTKACENavigationValue(owner, name);
}

static NSString *YTKACENavigationToken(UIView *view) {
    if (view == nil) return @"";
    return [[NSString stringWithFormat:@"%@ %@ %@ %@",
             NSStringFromClass(view.class),
             view.accessibilityIdentifier ?: @"",
             view.accessibilityLabel ?: @"",
             view.accessibilityHint ?: @""] lowercaseString];
}

static BOOL YTKACEIsSearchNavigationView(UIView *view) {
    if (view == nil) return NO;
    NSString *token = YTKACENavigationToken(view);
    return [token containsString:@"search"] ||
        [token containsString:@"搜索"] ||
        [token containsString:@"搜尋"] ||
        [token containsString:@"搜寻"] ||
        [token containsString:@"magnif"];
}

// What stays visible when every other top bar switch is on: Search, the
// account avatar and the settings gear (YTKACE's own gear is labelled
// "YTKACE Settings").
static BOOL YTKACEIsKeptNavigationView(UIView *view) {
    if (view == nil) return NO;
    NSString *token = YTKACENavigationToken(view);
    if ([token containsString:@"ytkace"]) return YES;
    for (NSString *word in @[@"search", @"搜索", @"搜尋", @"搜寻", @"magnif",
                             @"settings", @"setting", @"gear", @"cog", @"齿轮", @"齒輪", @"设置", @"設定",
                             @"account", @"avatar", @"profile", @"账号", @"账号", @"账户", @"帳號",
                             @"头像", @"頭像", @"個人", @"个人"]) {
        if ([token containsString:word]) return YES;
    }
    return NO;
}

static BOOL YTKACEIsKeptViewControllerView(UIView *view) {
    if (view == nil) return NO;
    if ([view isKindOfClass:NSClassFromString(@"YTAccountAvatarButton")]) return YES;
    if ([view isKindOfClass:NSClassFromString(@"YTHeaderLogoView")]) return YES;
    return NO;
}

static BOOL YTKACEIsSearchOnlyMode(void) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.SearchHidden")) return NO;
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.NotificationsHidden") &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.MessagesHidden") &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.CreateHidden") &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.MoreHidden") &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.CastHidden");
}

static BOOL YTKACEViewContainsView(UIView *outer, UIView *inner) {
    for (UIView *current = inner; current != nil; current = current.superview) {
        if (current == outer) return YES;
    }
    return NO;
}

static BOOL YTKACENavigationSubtreeHasKept(UIView *view, UIView *searchButton, NSUInteger depth) {
    if (view == nil || depth > 6) return NO;
    if (YTKACEIsKeptNavigationView(view)) return YES;
    if (searchButton != nil && YTKACEViewContainsView(view, searchButton)) return YES;
    for (UIView *child in view.subviews) {
        if (YTKACENavigationSubtreeHasKept(child, searchButton, depth + 1)) return YES;
    }
    return NO;
}

static void YTKACEHideNonSearchChildren(UIView *container, UIView *searchButton, NSUInteger depth) {
    if (container == nil || depth > 6) return;
    for (UIView *child in [container.subviews copy]) {
        if (child == searchButton ||
            (searchButton != nil && YTKACEViewContainsView(searchButton, child))) {
            // The search button itself, or something inside it.
            continue;
        }
        BOOL containerOfKept = (searchButton != nil && YTKACEViewContainsView(child, searchButton)) ||
            YTKACENavigationSubtreeHasKept(child, searchButton, depth + 1);
        if (containerOfKept) {
            // Keep this wrapper, but hide its other children.
            YTKACEHideNonSearchChildren(child, searchButton, depth + 1);
            continue;
        }
        if (YTKACEIsSearchNavigationView(child) && child.subviews.count == 0) continue;
        if (YTKACEIsKeptNavigationView(child)) continue;
        if (YTKACEIsKeptViewControllerView(child)) continue;
        YTKACESetNavigationHidden(child, YES);
    }
}

static void YTKACEApplySearchOnlyFallback(UIView *nav) {
    if (nav == nil || !YTKACEIsSearchOnlyMode()) return;
    UIView *searchButton = YTKACENavigationValue(nav, @"searchButton");
    if (searchButton == nil) {
        NSMutableArray<UIView *> *queue = [nav.subviews mutableCopy] ?: [NSMutableArray array];
        NSUInteger scanned = 0;
        while (queue.count != 0 && scanned < 60) {
            UIView *candidate = queue.firstObject;
            [queue removeObjectAtIndex:0];
            scanned++;
            if (YTKACEIsSearchNavigationView(candidate)) {
                searchButton = candidate;
                break;
            }
            [queue addObjectsFromArray:candidate.subviews];
        }
    }
    // Without a recognisable Search button, leave the bar alone rather than
    // risk hiding it.
    if (searchButton == nil) return;
    YTKACEHideNonSearchChildren(nav, searchButton, 0);
}

// The right navigation bar owner, YTHeaderViewController, keeps the camera and
// overflow buttons in ivars. Find it up the responder chain from the bar.
static void YTKACEApplyHeaderControllerNavigation(id owner) {
    if (![owner isKindOfClass:UIView.class]) return;
    UIResponder *responder = ((UIView *)owner).nextResponder;
    for (NSUInteger depth = 0; responder != nil && depth < 30; depth++) {
        if ([NSStringFromClass(responder.class)
                isEqualToString:@"YTHeaderViewController"]) {
            BOOL hideCreate = YTKACEFeatureEnabled(
                @"YTKACE.Preference.Navigation.CreateHidden");
            for (NSString *name in @[@"creationButton", @"cameraButton",
                                      @"createButton", @"_cameraButton",
                                      @"_creationButton", @"_createButton",
                                      @"_plusButton", @"plusButton"]) {
                UIView *target = YTKACENavigationIvarView(responder, name);
                YTKACESetNavigationHidden(target, hideCreate);
            }
            BOOL hideMore = YTKACEFeatureEnabled(
                @"YTKACE.Preference.Navigation.MoreHidden");
            for (NSString *name in @[@"overflowButton", @"moreButton",
                                      @"_overflowButton", @"_moreButton",
                                      @"_shoppingCartButton", @"shoppingCartButton"]) {
                UIView *target = YTKACENavigationIvarView(responder, name);
                YTKACESetNavigationHidden(target, hideMore);
            }
            BOOL hideNotifications = YTKACEFeatureEnabled(
                @"YTKACE.Preference.Navigation.NotificationsHidden");
            for (NSString *name in @[@"notificationButton", @"newNotificationButton",
                                      @"notificationBellButton", @"notificationBellView",
                                      @"_notificationButton", @"_newNotificationButton",
                                      @"_notificationBellButton", @"_notificationBellView"]) {
                UIView *target = YTKACENavigationIvarView(responder, name);
                YTKACESetNavigationHidden(target, hideNotifications);
            }
            BOOL hideMessages = YTKACEFeatureEnabled(
                @"YTKACE.Preference.Navigation.MessagesHidden");
            for (NSString *name in @[@"connectionsInboxButton", @"connectionsButton",
                                      @"messagesButton", @"messageButton", @"chatButton",
                                      @"inboxButton", @"_connectionsInboxButton",
                                      @"_connectionsButton", @"_messagesButton",
                                      @"_messageButton", @"_chatButton", @"_inboxButton"]) {
                UIView *target = YTKACENavigationIvarView(responder, name);
                YTKACESetNavigationHidden(target, hideMessages);
            }
            BOOL hideCast = YTKACEFeatureEnabled(
                @"YTKACE.Preference.Navigation.CastHidden");
            for (NSString *name in @[@"MDXButton", @"_MDXButton", @"castButton", @"_castButton"]) {
                UIView *target = YTKACENavigationIvarView(responder, name);
                YTKACESetNavigationHidden(target, hideCast);
            }
            return;
        }
        if ([responder isKindOfClass:UIWindow.class]) break;
        responder = responder.nextResponder;
    }
}

static void YTKACEApplyNavigationSelectors(id owner) {
    NSDictionary<NSString *, NSArray<NSString *> *> *groups = @{
        @"YTKACE.Preference.Navigation.NotificationsHidden": @[
            @"notificationButton", @"newNotificationButton",
            @"notificationBellButton", @"notificationBellView",
            @"_notificationButton"
        ],
        @"YTKACE.Preference.Navigation.MessagesHidden": @[
            @"connectionsInboxButton", @"connectionsButton", @"messagesButton",
            @"messageButton", @"chatButton", @"inboxButton",
            @"connectionsInboxButton", @"_connectionsInboxButton"
        ],
        @"YTKACE.Preference.Navigation.SearchHidden": @[@"searchButton"],
        @"YTKACE.Preference.Navigation.CastHidden": @[@"castButton", @"MDXButton", @"_MDXButton"],
        @"YTKACE.Preference.Navigation.AccountHidden": @[@"accountButton", @"avatarButton"],
        @"YTKACE.Preference.Navigation.CreateHidden": @[
            @"creationButton", @"createButton", @"cameraButton", @"_cameraButton",
            @"plusButton"
        ],
        @"YTKACE.Preference.Navigation.MoreHidden": @[
            @"overflowButton", @"moreButton", @"_overflowButton"
        ]
    };
    for (NSString *key in groups) {
        BOOL hidden = YTKACEFeatureEnabled(key);
        for (NSString *name in groups[key]) {
            UIView *target = YTKACENavigationValue(owner, name);
            YTKACESetNavigationHidden(target, hidden);
            if (target != nil && !hidden &&
                YTKACEFeatureEnabled(YTKACEOLEDKey)) {
                YTKACEApplyNavigationTint(
                    target, YTKACENavigationForeground(target));
            }
        }
    }
    // The main top bar's right button is the account avatar or the overflow
    // button depending on the server. Hide it only when it isn't the account.
    BOOL hideMore = YTKACEFeatureEnabled(
        @"YTKACE.Preference.Navigation.MoreHidden");
    UIView *rightButton = YTKACENavigationValue(owner, @"rightButton");
    if (rightButton != nil) {
        BOOL hideRight = hideMore && !YTKACEIsAccountLikeView(rightButton);
        if (hideRight) {
            objc_setAssociatedObject(rightButton, YTKACEMoreButtonFlag, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            objc_setAssociatedObject(rightButton, YTKACEMoreButtonFlag, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        YTKACESetNavigationHidden(rightButton, hideRight);
    }
    YTKACEApplyHeaderControllerNavigation(owner);
}

void YTKACEApplyRightNavigationVisibility(UIView *view) {
    if (YTKACENavigationOwners == nil) {
        YTKACENavigationOwners = [NSHashTable weakObjectsHashTable];
    }
    [YTKACENavigationOwners addObject:view];
    YTKACEApplyNavigationSelectors(view);
    YTKACEAttachOpenLink(YTKACENavigationValue(view, @"searchButton"));
    YTKACEApplyNavigationTree(view);
}

static void YTKACEHeaderLogoLayout(UIView *receiver, SEL selector) {
    if (OriginalHeaderLogoLayout != NULL) {
        ((void (*)(id, SEL))OriginalHeaderLogoLayout)(receiver, selector);
    }
    YTKACESetNavigationHidden(
        receiver,
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.LogoHidden")
    );
}

static void YTKACELogoViewLayout(UIView *receiver, SEL selector) {
    if (OriginalLogoViewLayout != NULL) {
        ((void (*)(id, SEL))OriginalLogoViewLayout)(receiver, selector);
    }
    YTKACESetNavigationHidden(
        receiver,
        YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.LogoHidden")
    );
}

static void YTKACEHeaderLogoSetHidden(UIView *receiver,
                                      SEL selector,
                                      BOOL hidden) {
    if (hidden || !YTKACEFeatureEnabled(
            @"YTKACE.Preference.Navigation.LogoHidden")) {
        if (OriginalHeaderLogoSetHidden != NULL) {
            ((void (*)(id, SEL, BOOL))OriginalHeaderLogoSetHidden)(
                receiver, selector, hidden);
        }
        return;
    }
    if (OriginalHeaderLogoSetHidden != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalHeaderLogoSetHidden)(
            receiver, selector, YES);
    }
}

static void YTKACELogoViewSetHidden(UIView *receiver,
                                    SEL selector,
                                    BOOL hidden) {
    if (hidden || !YTKACEFeatureEnabled(
            @"YTKACE.Preference.Navigation.LogoHidden")) {
        if (OriginalLogoViewSetHidden != NULL) {
            ((void (*)(id, SEL, BOOL))OriginalLogoViewSetHidden)(
                receiver, selector, hidden);
        }
        return;
    }
    if (OriginalLogoViewSetHidden != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalLogoViewSetHidden)(
            receiver, selector, YES);
    }
}

static void YTKACEYTImageSetHidden(UIView *receiver,
                                   SEL selector,
                                   BOOL hidden) {
    NSString *label = receiver.accessibilityLabel;
    if (hidden ||
        (![receiver.accessibilityIdentifier isEqualToString:@"id.youtube.logo"] &&
         !(label.length != 0 &&
           [label caseInsensitiveCompare:@"YouTube"] == NSOrderedSame)) ||
        !YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.LogoHidden")) {
        if (OriginalYTImageSetHidden != NULL) {
            ((void (*)(id, SEL, BOOL))OriginalYTImageSetHidden)(
                receiver, selector, hidden);
        }
        return;
    }
    if (OriginalYTImageSetHidden != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalYTImageSetHidden)(
            receiver, selector, YES);
    }
}

// The setting that hides this top bar button, if any. Ids first, since
// labels change with the app language.
static NSString *YTKACEQTMButtonHideKey(UIView *receiver) {
    NSString *identifier = receiver.accessibilityIdentifier.lowercaseString ?: @"";
    NSString *label = receiver.accessibilityLabel.lowercaseString ?: @"";
    NSString *hint = receiver.accessibilityHint.lowercaseString ?: @"";
    NSString *token = [NSString stringWithFormat:@"%@ %@ %@", identifier, label, hint];
    if ([identifier isEqualToString:@"id.connections.inbox.button"] ||
        [label isEqualToString:@"messages"] ||
        [label isEqualToString:@"message"] ||
        [label isEqualToString:@"chat"] ||
        [label isEqualToString:@"inbox"]) {
        return @"YTKACE.Preference.Navigation.MessagesHidden";
    }
    if ([identifier isEqualToString:@"id.ui.navigation.search.button"] ||
        [label isEqualToString:@"search"]) {
        return @"YTKACE.Preference.Navigation.SearchHidden";
    }
    if ([label isEqualToString:@"notifications"] ||
        [label isEqualToString:@"notification"]) {
        return @"YTKACE.Preference.Navigation.NotificationsHidden";
    }
    if (YTKACEInsideRightNavigation(receiver)) {
        // Localized labels (Chinese and others) and variants whose label or id
        // didn't match the exact English names above. Only inside the right
        // navigation bar, so the same words elsewhere (settings pages, search
        // suggestions) are never touched.
        if ([label containsString:@"消息"] ||
            [label containsString:@"訊息"] ||
            [label containsString:@"私信"] ||
            [token containsString:@"connectionsinbox"] ||
            [token containsString:@"connections_inbox"]) {
            return @"YTKACE.Preference.Navigation.MessagesHidden";
        }
        if ([label containsString:@"搜索"] ||
            [label containsString:@"搜尋"] ||
            [label containsString:@"搜寻"]) {
            return @"YTKACE.Preference.Navigation.SearchHidden";
        }
        if ([token containsString:@"notification"] ||
            [token containsString:@"bell"] ||
            [token containsString:@"通知"] ||
            [token containsString:@"铃铛"] ||
            [token containsString:@"鈴鐺"] ||
            [token containsString:@"提醒"]) {
            return @"YTKACE.Preference.Navigation.NotificationsHidden";
        }
        if ([identifier containsString:@"creat"] ||
            [identifier containsString:@"camera"] ||
            [label containsString:@"create"] ||
            [label containsString:@"camera"] ||
            [label containsString:@"创建"] ||
            [label containsString:@"建立"] ||
            [label containsString:@"创建"] ||
            [label containsString:@"拍摄"] ||
            [label containsString:@"拍攝"] ||
            [label containsString:@"上传"] ||
            [label containsString:@"上傳"] ||
            [label containsString:@"录制"] ||
            [label containsString:@"錄製"]) {
            return @"YTKACE.Preference.Navigation.CreateHidden";
        }
        if ([identifier containsString:@"overflow"] ||
            [label containsString:@"more"] ||
            [label containsString:@"overflow"] ||
            [label containsString:@"更多"] ||
            [label containsString:@"其他操作"] ||
            [label isEqualToString:@"action menu"] ||
            [label containsString:@"菜单"] ||
            [label containsString:@"選單"] ||
            [label containsString:@"选项"] ||
            [label containsString:@"選項"]) {
            return @"YTKACE.Preference.Navigation.MoreHidden";
        }
    }
    return nil;
}

static void YTKACEQTMButtonLayout(UIView *receiver, SEL selector) {
    if (OriginalQTMButtonLayout != NULL) {
        ((void (*)(id, SEL))OriginalQTMButtonLayout)(receiver, selector);
    }
    NSString *key = YTKACEQTMButtonHideKey(receiver);
    if (key != nil) YTKACESetNavigationHidden(receiver, YTKACEFeatureEnabled(key));
    if (YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEIsNavigationIcon(receiver)) {
        YTKACEApplyNavigationTint(receiver,
                                  YTKACENavigationForeground(receiver));
    }
}

// Some tabs (You) show their top bar buttons again after layout, so keep
// hidden buttons hidden here too.
static void YTKACEQTMButtonSetHidden(UIView *receiver, SEL selector, BOOL hidden) {
    if (!hidden && YTKACEInsideRightNavigation(receiver)) {
        if (YTKACEIsSearchOnlyMode() &&
            !YTKACEIsKeptNavigationView(receiver) &&
            !YTKACEIsSearchNavigationView(receiver)) {
            hidden = YES;
        } else {
            NSString *key = YTKACEQTMButtonHideKey(receiver);
            if (key != nil && YTKACEFeatureEnabled(key)) hidden = YES;
        }
    }
    ((void (*)(id, SEL, BOOL))OriginalQTMButtonSetHidden)(receiver, selector, hidden);
}

// YouTube sets the id after the button is laid out, so check again then.
static void YTKACEQTMButtonSetIdentifier(UIView *receiver, SEL selector, NSString *value) {
    ((void (*)(id, SEL, id))OriginalQTMButtonSetIdentifier)(receiver, selector, value);
    NSString *key = YTKACEQTMButtonHideKey(receiver);
    if (key != nil && YTKACEFeatureEnabled(key) && YTKACEInsideRightNavigation(receiver)) {
        YTKACESetNavigationHidden(receiver, YES);
    }
}

static void YTKACEQTMButtonDidMoveToWindow(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalQTMButtonDidMoveToWindow)(receiver, selector);
    if (receiver.window == nil) return;
    NSString *key = YTKACEQTMButtonHideKey(receiver);
    if (key != nil && YTKACEFeatureEnabled(key) && YTKACEInsideRightNavigation(receiver)) {
        YTKACESetNavigationHidden(receiver, YES);
    }
}

static void YTKACEQTMButtonSetTint(UIView *receiver,
                                   SEL selector,
                                   UIColor *color) {
    if (YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEInsideRightNavigation(receiver)) {
        color = YTKACENavigationForeground(receiver);
    }
    if (OriginalQTMButtonSetTint != NULL) {
        ((void (*)(id, SEL, id))OriginalQTMButtonSetTint)(
            receiver, selector, color);
    }
}

static void YTKACENavigationImageSetTint(UIView *receiver,
                                         SEL selector,
                                         UIColor *color) {
    if (YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEInsideRightNavigation(receiver)) {
        color = YTKACENavigationForeground(receiver);
    }
    if (OriginalNavigationImageSetTint != NULL) {
        ((void (*)(id, SEL, id))OriginalNavigationImageSetTint)(
            receiver, selector, color);
    }
}

static void YTKACEQTMButtonSetImage(UIButton *receiver,
                                    SEL selector,
                                    UIImage *image,
                                    UIControlState state) {
    BOOL styled = YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEInsideRightNavigation(receiver);
    if (styled && image != nil) {
        image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    if (OriginalQTMButtonSetImage != NULL) {
        ((void (*)(id, SEL, id, UIControlState))OriginalQTMButtonSetImage)(
            receiver, selector, image, state);
    }
    if (styled && OriginalQTMButtonSetTint != NULL) {
        ((void (*)(id, SEL, id))OriginalQTMButtonSetTint)(
            receiver, @selector(setTintColor:),
            YTKACENavigationForeground(receiver));
    }
}

static void YTKACENavigationImageSetImage(UIImageView *receiver,
                                          SEL selector,
                                          UIImage *image) {
    BOOL styled = YTKACEFeatureEnabled(YTKACEOLEDKey) &&
        YTKACEInsideRightNavigation(receiver);
    if (styled && image != nil) {
        image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    if (OriginalNavigationImageSetImage != NULL) {
        ((void (*)(id, SEL, id))OriginalNavigationImageSetImage)(
            receiver, selector, image);
    }
    if (styled && OriginalNavigationImageSetTint != NULL) {
        ((void (*)(id, SEL, id))OriginalNavigationImageSetTint)(
            receiver, @selector(setTintColor:),
            YTKACENavigationForeground(receiver));
    }
}

static void YTKACEMainWindowTraitChanged(UIWindow *receiver,
                                         SEL selector,
                                         UITraitCollection *previous) {
    if (OriginalMainWindowTraitChanged != NULL) {
        ((void (*)(id, SEL, id))OriginalMainWindowTraitChanged)(
            receiver, selector, previous);
    }
    UIUserInterfaceStyle style = receiver.traitCollection.userInterfaceStyle;
    if (style == UIUserInterfaceStyleUnspecified ||
        style == previous.userInterfaceStyle) return;
    YTKACENavigationStyle = style;
    if (YTKACEFeatureEnabled(YTKACEOLEDKey)) {
        YTKACERefreshNavigationAppearance();
    }
}

static void YTKACERightNavigationTraitChanged(UIView *receiver,
                                              SEL selector,
                                              UITraitCollection *previous) {
    if (OriginalRightNavigationTraitChanged != NULL) {
        ((void (*)(id, SEL, id))OriginalRightNavigationTraitChanged)(
            receiver, selector, previous);
    }
    UIUserInterfaceStyle style = receiver.traitCollection.userInterfaceStyle;
    if (style != UIUserInterfaceStyleUnspecified) {
        YTKACENavigationStyle = style;
    }
    if (YTKACEFeatureEnabled(YTKACEOLEDKey)) {
        YTKACEApplyRightNavigationVisibility(receiver);
    }
}

static void YTKACEYTImageViewLayout(UIView *receiver, SEL selector) {
    if (OriginalYTImageViewLayout != NULL) {
        ((void (*)(id, SEL))OriginalYTImageViewLayout)(receiver, selector);
    }
    NSString *label = receiver.accessibilityLabel;
    if ([receiver.accessibilityIdentifier isEqualToString:@"id.youtube.logo"] ||
        (label.length != 0 &&
         [label caseInsensitiveCompare:@"YouTube"] == NSOrderedSame)) {
        YTKACESetNavigationHidden(
            receiver,
            YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.LogoHidden")
        );
    }
}

static IMP OriginalRightNavLayout;
static IMP OriginalRightNavMoveToWindow;
static IMP OriginalRightNavDidAddSubview;

static void YTKACERightNavLayout(UIView *receiver, SEL selector) {
    if (OriginalRightNavLayout != NULL) {
        ((void (*)(id, SEL))OriginalRightNavLayout)(receiver, selector);
    }
    YTKACEApplyNavigationTree(receiver);
}

static void YTKACERightNavMoveToWindow(UIView *receiver, SEL selector) {
    if (OriginalRightNavMoveToWindow != NULL) {
        ((void (*)(id, SEL))OriginalRightNavMoveToWindow)(receiver, selector);
    }
    if (receiver.window != nil) YTKACEApplyNavigationTree(receiver);
}

static void YTKACERightNavDidAddSubview(UIView *receiver, SEL selector, UIView *subview) {
    if (OriginalRightNavDidAddSubview != NULL) {
        ((void (*)(id, SEL, id))OriginalRightNavDidAddSubview)(receiver, selector, subview);
    }
    YTKACEApplyNavigationTree(receiver);
}

void YTKACEInstallNavigationVisibilityHooks(void) {
    YTKACEInstallNavigationMethodHooks();
    YTKACEInstallInstanceHook(@"YTRightNavigationButtons",
                              @"layoutSubviews",
                              (IMP)YTKACERightNavLayout,
                              &OriginalRightNavLayout);
    YTKACEInstallInstanceHook(@"YTRightNavigationButtons",
                              @"didMoveToWindow",
                              (IMP)YTKACERightNavMoveToWindow,
                              &OriginalRightNavMoveToWindow);
    YTKACEInstallInstanceHook(@"YTRightNavigationButtons",
                              @"didAddSubview:",
                              (IMP)YTKACERightNavDidAddSubview,
                              &OriginalRightNavDidAddSubview);
    YTKACEInstallInstanceHook(@"YTHeaderLogoView",
                              @"layoutSubviews",
                              (IMP)YTKACEHeaderLogoLayout,
                              &OriginalHeaderLogoLayout);
    YTKACEInstallInstanceHook(@"YTHeaderLogoView",
                              @"setHidden:",
                              (IMP)YTKACEHeaderLogoSetHidden,
                              &OriginalHeaderLogoSetHidden);
    YTKACEInstallInstanceHook(@"YTLogoView",
                              @"layoutSubviews",
                              (IMP)YTKACELogoViewLayout,
                              &OriginalLogoViewLayout);
    YTKACEInstallInstanceHook(@"YTLogoView",
                              @"setHidden:",
                              (IMP)YTKACELogoViewSetHidden,
                              &OriginalLogoViewSetHidden);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"layoutSubviews",
                              (IMP)YTKACEQTMButtonLayout,
                              &OriginalQTMButtonLayout);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"setHidden:",
                              (IMP)YTKACEQTMButtonSetHidden,
                              &OriginalQTMButtonSetHidden);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"setAccessibilityIdentifier:",
                              (IMP)YTKACEQTMButtonSetIdentifier,
                              &OriginalQTMButtonSetIdentifier);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"didMoveToWindow",
                              (IMP)YTKACEQTMButtonDidMoveToWindow,
                              &OriginalQTMButtonDidMoveToWindow);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"setTintColor:",
                              (IMP)YTKACEQTMButtonSetTint,
                              &OriginalQTMButtonSetTint);
    YTKACEInstallInstanceHook(@"YTQTMButton",
                              @"setImage:forState:",
                              (IMP)YTKACEQTMButtonSetImage,
                              &OriginalQTMButtonSetImage);
    YTKACEInstallInstanceHook(@"UIImageView",
                              @"setTintColor:",
                              (IMP)YTKACENavigationImageSetTint,
                              &OriginalNavigationImageSetTint);
    YTKACEInstallInstanceHook(@"UIImageView",
                              @"setImage:",
                              (IMP)YTKACENavigationImageSetImage,
                              &OriginalNavigationImageSetImage);
    YTKACEInstallInstanceHook(@"YTImageView",
                              @"layoutSubviews",
                              (IMP)YTKACEYTImageViewLayout,
                              &OriginalYTImageViewLayout);
    YTKACEInstallInstanceHook(@"YTImageView",
                              @"setHidden:",
                              (IMP)YTKACEYTImageSetHidden,
                              &OriginalYTImageSetHidden);
    YTKACEInstallInstanceHook(@"YTMainWindow",
                              @"traitCollectionDidChange:",
                              (IMP)YTKACEMainWindowTraitChanged,
                              &OriginalMainWindowTraitChanged);
    YTKACEInstallInstanceHook(@"YTRightNavigationButtons",
                              @"traitCollectionDidChange:",
                              (IMP)YTKACERightNavigationTraitChanged,
                              &OriginalRightNavigationTraitChanged);
    YTKACEApplyNavigationWindows();
    if (!YTKACENavigationObserverInstalled) {
        YTKACENavigationObserverInstalled = YES;
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *notification) {
                NSString *version = NSBundle.mainBundle
                    .infoDictionary[@"CFBundleShortVersionString"] ?: @"unknown";
                NSString *cacheKey = [@"YTKACENavigationHookTargets."
                    stringByAppendingString:version];
                if ([NSUserDefaults.standardUserDefaults
                        arrayForKey:cacheKey].count == 0) {
                    static dispatch_once_t discoveryToken;
                    dispatch_once(&discoveryToken, ^{
                        dispatch_async(
                            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                YTKACEDiscoverNavigationMethodHooks();
                            }
                        );
                    });
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        YTKACEApplyNavigationWindows();
                    });
            }];
    }
}
