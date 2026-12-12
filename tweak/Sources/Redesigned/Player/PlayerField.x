// Player redesign: the artwork field behind the full screen player, and what the switch forces.
//
// Tree (trees/clean/player/01.txt:449): NPVBackgroundViewController's view is a plane inside the NPV's
// own list (scrolling_npv_collection_view), painted the album color with Spotify's gradients
// (NPVGradientView) stacked on it. Its top stays at the top of the content and it grows as the list
// scrolls (874 at rest, 1495 and 2144 further down, 02.txt:757, 03.txt:861), so a field inside it
// scrolls with the cards and is laid out again on every scroll frame: the hook only compares a frame.
// The field goes on top of the plane's own subviews, so Spotify's gradients are covered rather than
// fought over, and nothing depends on a repaint hook.
//
// With Moving background on (SGRKeyPlayerMotion, the default) the field is the Kit's moving field of the
// artwork's colors (SGRFlow.h) rather than the still blurred artwork; a paused song holds it still.
//
// The picture comes from the Kit's now playing artwork, keyed on the picture the playing track names
// (SGRBridges.h, issue #58): the Kit's own fetch of it, the now playing bar's 40pt cover, published by
// the Kit, and the player's own 354pt cover, published by PlayerArtwork.x from the settled cell of the
// sideways list of covers (AccessibleCollectionView, 01.txt:28, one CoverArtCellImpl per queued track,
// the ones out of view hidden). Until the first picture has been read the field takes the color
// Spotify already has for the player, from -[NPVBackgroundViewController
// backgroundViewModel:didChangeColor:playerState:] (objc-methods.txt:57949).
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Player.h"
#import "Shared/AnimatedArtwork/AnimatedArtwork.h"
#import "Shared/Player/PlayerEvents.h"
#import "Redesigned/Kit/SGRAnimatedCovers.h"

// Past the plane's edges: above for the pull that dismisses the player, below for the bounce at the end
// of the cards.
static const UIEdgeInsets kBleed = {200, 0, 600, 0};
static char kFieldKey;
static __weak SGRArtworkField *sg_field;
// Spotify's color for the player, which can arrive before the plane has laid out once.
static UIColor *sg_spotifyColor;

NSNotificationName const SGRPlayerVisibilityDidChangeNotification = @"SGRPlayerVisibilityDidChangeNotification";
static BOOL sg_disappeared, sg_wasVisible;
static BOOL sg_appeared, sg_resigned;
static NSHashTable *sg_backgroundedScenes;
static __weak id sg_followedMorph;
static __weak UIWindow *sg_coveredWindow;
static CGRect sg_coveredRect;

static id fieldWindowScene(UIWindow *window) {
    return [window respondsToSelector:@selector(windowScene)] ? window.windowScene : nil;
}

static BOOL fieldSceneBackgrounded(UIWindow *window) {
    id scene = fieldWindowScene(window);
    if (!scene) return NO;
    if ([sg_backgroundedScenes containsObject:scene]) return YES;
    return [scene respondsToSelector:@selector(activationState)] &&
        [(UIWindowScene *)scene activationState] == UISceneActivationStateBackground;
}

BOOL SGRPlayerIsVisible(void) {
    UIWindow *window = sg_field.window;
    if (sg_disappeared || !window) return NO;
    for (UIView *view = sg_field; view; view = view.superview)
        if (view.hidden || view.alpha <= 0.01) return NO;
    return CGRectIntersectsRect(window.bounds, [sg_field convertRect:sg_field.bounds toView:window]);
}

CGRect SGRSettledPlayerRect(UIWindow *window) {
    return window && window == sg_coveredWindow ? sg_coveredRect : CGRectNull;
}

// The player's close has begun (viewWillDisappear) and is not over: a drag that may yet be let go, or a close on its
// way. Spotify's animator gives the player its end alpha as the drag starts, so the player reads as not visible for
// all of it. The close is over at viewDidDisappear, viewDidAppear (a drag let go back) or the coordinator's end,
// and each posts the visibility notification, so what waited for it (PlayerMotion.x) learns which it was.
static BOOL sg_closing, sg_wasClosing;

BOOL SGRPlayerClosePending(void) {
    return sg_closing && !sg_disappeared && sg_field.window != nil;
}

static void updateFieldVisibility(BOOL visible) {
    // A close dragged and not over still shows the player under the finger, though the animator's end alpha makes it
    // read as not visible: the field goes on drawing until the close ends (viewDidDisappear, the coordinator's end or
    // the field leaving its window), each of which calls visibilityChanged again. A separate window can hide the
    // portrait player while its own view stays onscreen.
    sg_field.offscreen = (!visible && !SGRPlayerClosePending()) || SGRPlayerLandscapeCovers(sg_field.window);
    BOOL sampling = visible && !sg_field.offscreen && sg_appeared && !sg_resigned &&
        !fieldSceneBackgrounded(sg_field.window) &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    SGRBackdropInkSetSource(sampling ? sg_field : nil, sampling && !sg_field.backdropCovered &&
        (sg_field.artworkMoving || SGRPlayerMotionMoving() || SGRPlayerVisualiserMoving()));
}

static void visibilityChanged(void) {
    BOOL visible = SGRPlayerIsVisible();
    updateFieldVisibility(visible);
    UIWindow *window = sg_appeared && visible && !sg_followedMorph ? sg_field.window : nil;
    CGRect rect = window ? SGRVisibleRectInWindow(sg_field) : CGRectNull;
    BOOL closing = SGRPlayerClosePending();
    if (visible == sg_wasVisible && closing == sg_wasClosing && window == sg_coveredWindow &&
        (!window || CGRectEqualToRect(rect, sg_coveredRect))) return;
    sg_wasVisible = visible;
    sg_wasClosing = closing;
    sg_coveredWindow = window;
    sg_coveredRect = rect;
    SGRBackdropInkFollow(0);
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerVisibilityDidChangeNotification object:nil];
}

SGRArtworkField *SGRPlayerField(void) {
    return sg_field;
}

// CompactOverlayTransition's follower can still transform the field after didAppear and
// the coordinator's completion. Neither applying nor removing a sublayerTransform lays
// the field out. Only publish coverage after the owner restores its geometry.
%group SGRFieldMorphCoverage
%hook SGRPlayerMorph
- (void)follow {
    sg_followedMorph = self;
    visibilityChanged();
    %orig;
}
- (void)tearDown {
    %orig;
    if (sg_followedMorph == self) {
        sg_followedMorph = nil;
        visibilityChanged();
    }
}
%end
%end

SGRPlayerBackgroundKind SGRPlayerBackground(void) {
    NSInteger kind = SGInt(SGRKeyPlayerBackground, SGEnabled(SGRKeyPlayerMotion) ? SGRPlayerBackgroundColours : SGRPlayerBackgroundStill);
    return kind >= SGRPlayerBackgroundStill && kind <= SGRPlayerBackgroundPhoto ? kind : SGRPlayerBackgroundColours;
}

static NSUInteger sg_backgroundGeneration;

static void reconcileField(BOOL motionChanged) {
    if (!sg_field) return;
    if (SGRPlayerBackgroundFromArtwork(SGRPlayerBackground())) SGRPlayerHoldField();
    SGRPlayerBackdropLaidOut(sg_field);
    if (motionChanged) SGRPlayerBackgroundDidChange();
    SGRPlayerMotionFieldLaidOut();
    SGRPlayerVisualiserUpdate();
    SGRPlayerHoldField();
}

static void commitBackground(SGRPlayerBackgroundKind kind, dispatch_block_t changed) {
    SGRPlayerBackgroundKind old = SGRPlayerBackground();
    if (old == kind) return;
    if (!SGRPlayerBackgroundFromArtwork(kind) && SGRPlayerBackgroundFromArtwork(old))
        SGSetInt(SGRKeyPlayerArtworkBackground, old);
    SGSetInt(SGRKeyPlayerBackground, kind);
    BOOL motionChanged = kind == SGRPlayerBackgroundAnimated || old == SGRPlayerBackgroundAnimated;
    if (sg_field.window) reconcileField(motionChanged);
    else if (motionChanged) SGRPlayerBackgroundDidChange();
    SGRBackdropInkFollow(0);
    if (changed) changed();
}

void SGRSelectPlayerBackground(SGRPlayerBackgroundKind kind, UIViewController *host, dispatch_block_t changed) {
    NSUInteger token = ++sg_backgroundGeneration;
    if (kind != SGRPlayerBackgroundPhoto || kind == SGRPlayerBackground()) {
        commitBackground(kind, changed);
        return;
    }
    __weak UIViewController *weakHost = host;
    SGRPlayerLoadPhoto(^(BOOL available) {
        if (token != sg_backgroundGeneration) return;
        if (available) {
            commitBackground(kind, changed);
            return;
        }
        UIViewController *page = weakHost;
        if (!page.viewIfLoaded.window || page.presentedViewController || page.navigationController.presentedViewController || page.isBeingDismissed ||
            page.navigationController.isBeingDismissed || page.isMovingFromParentViewController ||
            (page.navigationController && page.navigationController.topViewController != page)) return;
        SGRPlayerPickPhoto(page, ^(BOOL stored) {
            if (stored && token == sg_backgroundGeneration) commitBackground(kind, changed);
        });
    });
}

SGRPlayerBackgroundKind SGRPlayerArtworkBackground(void) {
    SGRPlayerBackgroundKind kind = SGRPlayerBackground();
    if (SGRPlayerBackgroundFromArtwork(kind)) return kind;
    NSInteger last = SGInt(SGRKeyPlayerArtworkBackground, SGRPlayerBackgroundColours);
    return last >= SGRPlayerBackgroundStill && last <= SGRPlayerBackgroundVisualiser ? last : SGRPlayerBackgroundColours;
}

static SGRPlayerBackgroundKind noClipKind(NSInteger value) {
    return value >= SGRPlayerBackgroundStill && value <= SGRPlayerBackgroundFluid ? value : SGRPlayerBackgroundFluid;
}

SGRPlayerBackgroundKind SGRPlayerNoClipBackground(void) {
    return noClipKind(SGInt(SGRKeyPlayerNoClipBackground, SGRPlayerBackgroundFluid));
}

void SGRSetPlayerNoClipBackground(SGRPlayerBackgroundKind kind) {
    SGSetInt(SGRKeyPlayerNoClipBackground, noClipKind(kind));
    SGRPlayerHoldField();
}

// What the field shows for a song without a clip. The full-screen cover and the Visualizer are choices of their own on
// the same menu (PlayerSettings.m, pickNoClip) that leave an earlier Still or Colors stored: under them the field is
// Fluid, the Visualizer's hills drawn over it and the cover over it where the full-screen still cannot be shown.
static SGRPlayerBackgroundKind noClipFieldKind(void) {
    return SGRPlayerStillOn() || SGRPlayerAnimatedVisualiserOn() ? SGRPlayerBackgroundFluid : SGRPlayerNoClipBackground();
}

void SGRPlayerConfigureField(SGRArtworkField *field, BOOL withoutClip) {
    SGRPlayerBackgroundKind kind = SGRPlayerArtworkBackground();
    if (kind == SGRPlayerBackgroundAnimated) kind = withoutClip ? noClipFieldKind() : SGRPlayerBackgroundFluid;
    field.flows = kind == SGRPlayerBackgroundColours;
    field.fluid = kind == SGRPlayerBackgroundFluid || kind == SGRPlayerBackgroundVisualiser;
}

NSArray<NSString *> *SGRPlayerBackgroundNames(void) {
    return @[SGL(@"settings.player.background.still", @"Still"), SGL(@"settings.player.background.colors", @"Colors"),
             SGL(@"settings.player.background.fluid", @"Fluid"), SGL(@"settings.player.background.animated", @"Animated"),
             SGL(@"settings.player.background.visualizer", @"Visualizer")];
}

BOOL SGRPlayerNoClipHoldEnabled(void) {
    return SGHidden(SGRKeyPlayerHoldNoClip) && SGRPlayerBackground() == SGRPlayerBackgroundAnimated &&
        !SGRPlayerStillOn() && !SGRPlayerAnimatedVisualiserOn() && SGRPlayerNoClipBackground() != SGRPlayerBackgroundStill;
}

// A paused song holds the colors still, the way it rests the cover (PlayerArtwork.x), and so does what lies over
// the field: an animated artwork's clip, which covers it (PlayerMotion.x), or the Visualizer's hills, which are
// the one thing moving.
static BOOL fieldHeld(BOOL withoutClip) {
    return sg_field.offscreen || SGPlayerState().isPaused ||
        SGRPlayerMotionShowing() || SGRPlayerVisualiserShowing() || SGRPlayerBackdropShowing() ||
        (withoutClip && SGRPlayerNoClipHoldEnabled());
}

void SGRPlayerHoldField(void) {
    if (!sg_field) return;
    BOOL withoutClip = SGRPlayerTrackHasNoClip();
    updateFieldVisibility(SGRPlayerIsVisible());
    SGRPlayerConfigureField(sg_field, withoutClip);
    sg_field.motionHeld = fieldHeld(withoutClip);
}

#pragma mark - the field

// Follow the cover: the most colorful of the cover's five colors (its quarters and the whole), once per artwork. A
// white wall behind a pink subject has the wall as the whole's color, too gray to give an accent.
static UIImage *sg_deferredCover;
static NSString *sg_followedCoverID;
static NSUInteger sg_coverGeneration;

static BOOL fieldAppIsActive(void) {
    return !sg_resigned && SGRArtworkAppIsActive();
}

static void readCoverAccent(UIImage *image) {
    NSUInteger generation = sg_coverGeneration;
    [SGRPalette paletteForImage:image request:(SGRPaletteRequest){.flow = YES} completion:^(SGRPalette *palette) {
        if (generation != sg_coverGeneration) return;
        if (!fieldAppIsActive()) {
            sg_deferredCover = image;
            return;
        }
        UIColor *best = nil;
        CGFloat bestSaturation = -1;
        for (UIColor *color in palette.flowColors) {
            CGFloat h, saturation, v, a;
            if ([color getHue:&h saturation:&saturation brightness:&v alpha:&a] && saturation > bestSaturation) {
                best = color;
                bestSaturation = saturation;
            }
        }
        SGRPlayerSetCoverAccent(best);
    }];
}

static void followCover(UIImage *image, NSString *identity) {
    if (!SGRPlayerFollowsCover()) return;
    if (!sg_deferredCover && identity && [identity isEqualToString:sg_followedCoverID]) return;
    sg_followedCoverID = [identity copy];
    sg_coverGeneration++;
    if (!image) {
        sg_deferredCover = nil;
        SGRPlayerSetCoverAccent(nil);
        return;
    }
    if (!fieldAppIsActive()) {
        sg_deferredCover = image;
        return;
    }
    sg_deferredCover = nil;
    readCoverAccent(image);
}

static void resumeCoverAccent(void) {
    if (sg_deferredCover && fieldAppIsActive()) followCover(sg_deferredCover, sg_followedCoverID);
}

static void showArtwork(SGRArtworkField *field, BOOL animated) {
    NSString *owner = nil, *identity = nil;
    UIImage *image = SGRNowPlayingArtwork(&owner, &identity);
    NSString *playing = SGURIString(SGPlayerState().track.URI);
    if ((SGRPlayerPageOpen() || SGRPlayerTwoColumns()) && playing && ![owner isEqualToString:playing]) {
        image = nil;
        identity = nil;
    }
    if (image) [field setArtwork:image identity:identity animated:animated];
    else [field clearArtwork];
    followCover(image, identity);
}

void SGRPlayerRefreshFieldArtwork(void) {
    if (sg_field) showArtwork(sg_field, YES);
}

static SGRArtworkField *fieldIn(UIView *plane) {
    SGRArtworkField *field = objc_getAssociatedObject(plane, &kFieldKey);
    if (field) return field;
    field = [[SGRArtworkField alloc] initWithFrame:plane.bounds];
    field.offscreen = YES;
    field.backdropCovered = !SGRPlayerBackgroundFromArtwork(SGRPlayerBackground());
    field.showsBackdrop = YES;
    // Under black or a photo the field is made as the artwork's last choice, so going back to it needs no restart.
    BOOL withoutClip = SGRPlayerTrackHasNoClip();
    SGRPlayerConfigureField(field, withoutClip);
    field.motionHeld = fieldHeld(withoutClip);
    field.bleed = kBleed;
    objc_setAssociatedObject(plane, &kFieldKey, field, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    sg_field = field;
    __weak SGRArtworkField *weakField = field;
    field.backdropChanged = ^(NSTimeInterval duration) {
        if (weakField != sg_field) return;
        updateFieldVisibility(SGRPlayerIsVisible());
        SGRBackdropInkFollow(duration);
    };
    SGRObserveVisibility(field, ^{ visibilityChanged(); });
    [field setProvisionalColor:sg_spotifyColor];
    // Made while the player is about to open: whatever is read lands in the first frames of the
    // animation, where a crossfade would only add work.
    showArtwork(field, NO);
    SGLog(@"redesign player: field in the background plane %.0fx%.0f, artwork %@", plane.bounds.size.width, plane.bounds.size.height, SGRNowPlayingArtwork(NULL, NULL) ? @"ready" : @"not read yet");
    return field;
}

%hook _TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController
- (void)viewWillAppear:(BOOL)animated {
    [SGRExtraCovers() playerWillChange:(UIViewController *)self opening:YES];
    %orig;
    sg_disappeared = NO;
    visibilityChanged();
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [SGRExtraCovers() playerDidChange:(UIViewController *)self visible:YES];
    sg_appeared = YES;
    sg_closing = NO;
    visibilityChanged();
}
- (void)viewWillDisappear:(BOOL)animated {
    [SGRExtraCovers() playerWillChange:(UIViewController *)self opening:NO];
    sg_appeared = NO;
    sg_closing = YES;
    visibilityChanged();
    %orig;
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    sg_disappeared = YES;
    [SGRExtraCovers() playerDidChange:(UIViewController *)self visible:NO];
    sg_closing = NO;
    visibilityChanged();
}
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *plane = ((UIViewController *)self).viewIfLoaded;
    if (!plane || plane.bounds.size.height < 200) return;
    SGRArtworkField *field = fieldIn(plane);
    sg_field = field;
    if (field.superview != plane) {
        // didMoveToWindow can resume a deferred cover during addSubview:. Give the field
        // its opaque backdrop (or the clip's actual fade state) before it reaches the window.
        if (!field.covered && SGRPlayerMotionShowing()) SGRPlayerMotionFieldLaidOut();
        [plane addSubview:field];
    } else if (plane.subviews.lastObject != field) [plane bringSubviewToFront:field];
    if (!CGRectEqualToRect(field.frame, plane.bounds)) {
        field.frame = plane.bounds;
        SGRBackdropInkFollow(0);
    }
    visibilityChanged();
    reconcileField(NO);
}

- (void)backgroundViewModel:(id)model didChangeColor:(id)color playerState:(id)state {
    %orig;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: Spotify's color %@ (%@), state %@", color, [color class], [state class]); });
    if (![color isKindOfClass:UIColor.class]) return;
    sg_spotifyColor = color;
    NSString *owner = nil;
    SGRNowPlayingArtwork(&owner, NULL);
    NSString *playing = SGURIString(SGPlayerState().track.URI);
    if ((SGRPlayerPageOpen() || SGRPlayerTwoColumns()) && playing && ![owner isEqualToString:playing]) return;
    UIView *plane = ((UIViewController *)self).viewIfLoaded;
    SGRArtworkField *field = plane ? objc_getAssociatedObject(plane, &kFieldKey) : nil;
    [field setProvisionalColor:color];
}
%end

#pragma mark - Canvas

// The artwork is the picture; Spotify's Canvas video would cover the field and the corners. The player makes
// its Canvas cell (CanvasNowPlayingCell) only for a track whose metadata names a Canvas, so the keys move under
// SGMotionHiddenCanvas. ios-feature-canvas.canvas_enabled stays on: forced off, it also took the Canvas off the
// share sheet's story card (issue #87), which finds it without these keys.
static char kTrackMetadataKey;

%hook SPTPlayerTrack
- (NSDictionary *)metadata {
    NSDictionary *metadata = %orig;
    if (!metadata) return nil;
    // Read for every track many times a second, so the stripped copy is kept beside the dictionary it copies,
    // as LyricsHook.x does. A local file's edit (LocalFileInfo.x) hands out a new one, which is looked at again.
    NSArray *cached = objc_getAssociatedObject(self, &kTrackMetadataKey);
    if (cached.firstObject == metadata) return cached.lastObject;
    NSMutableDictionary *stripped = nil;
    for (NSString *key in metadata) {
        if (![key hasPrefix:@"canvas."]) continue;
        if (!stripped) stripped = [metadata mutableCopy];
        stripped[[SGMotionHiddenCanvas stringByAppendingString:key]] = metadata[key];
        [stripped removeObjectForKey:key];
    }
    NSDictionary *result = stripped ? [stripped copy] : metadata;   // handed out again, so unchangeable
    objc_setAssociatedObject(self, &kTrackMetadataKey, @[metadata, result], OBJC_ASSOCIATION_RETAIN);
    return result;
}
%end

@interface SGRPlayerCoverWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerCoverWatcher {
    NSString *_track;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    SGRPlayerHoldField();
    NSString *track = SGURIString(state.track.URI);
    if (track && ![track isEqualToString:_track]) {
        _track = track;
        if (sg_field && (SGRPlayerPageOpen() || SGRPlayerTwoColumns())) showArtwork(sg_field, YES);
    }
}

@end

static SGRPlayerCoverWatcher *sg_coverWatcher;

%ctor {
    // Registered whatever the switch says: the flag rows elsewhere lock to these while it is on.
    NSMutableDictionary<NSString *, id> *flags = [@{
        // The header, slider and sheets the trees were recorded with (trees/clean/player/01.txt:122
        // id=Context menu, :216 SPTNowPlayingSliderV2).
        @"ios-feature-nowplaying.new_redesign_header_with_context_menu_enabled": @YES,
        @"ios-feature-encoreexperiments.new_npv_slider_enabled": @YES,
        @"ios-feature-nowplaying.bottom_sheet_queue_enabled": @YES,
        @"ios-feature-nowplaying-elements.enable_connect_bottom_sheet": @YES,
        @"ios-feature-nowplaying.sheet_style_npv": @YES,
        // Art around the play disc would sit under a bare glyph.
        @"ios-feature-nowplaying-elements.mixing_play_button": @NO,
    } mutableCopy];
    for (NSString *egg in @[@"ariana_petal_play_button_easter_egg", @"attack_on_titan_easter_egg_enabled", @"barbie_easter_egg_enabled",
                            @"black_panther_easter_egg_enabled", @"demogorgon_easter_egg", @"harry_potter_play_button_surround_easter_egg",
                            @"luma_easter_egg", @"pokemon_easter_egg_enabled", @"sanremo_easter_egg_enabled", @"sanrio_easter_egg_enabled",
                            @"spiderman_easter_egg_enabled", @"star_easter_egg", @"wednesday_easter_egg", @"wicked_easter_egg_enabled",
                            @"world_cup_easter_egg"]) {
        flags[[@"ios-feature-nowplaying." stringByAppendingString:egg]] = @NO;
    }
    SGRedesignForceFlags(@"player", flags);
    if (!SGRedesignedUI()) return;
    %init;
    %init(SGRFieldMorphCoverage);
    for (NSNotificationName name in @[UIApplicationWillResignActiveNotification, UIApplicationDidEnterBackgroundNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            sg_resigned = YES;
            SGRBackdropInkSetSource(nil, NO);
        }];
    }
    // Whatever the appearance callbacks said, a close the coordinator has ended is over, a drag let go back included.
    [NSNotificationCenter.defaultCenter addObserverForName:SGPlayerTransitionEndedNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        sg_closing = NO;
        visibilityChanged();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        sg_resigned = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            visibilityChanged();
            resumeCoverAccent();
        });
    }];
    for (NSNotificationName name in @[UISceneDidEnterBackgroundNotification, UISceneWillEnterForegroundNotification, UISceneDidActivateNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            id scene = note.object;
            if (!scene) return;
            BOOL backgrounded = [note.name isEqualToString:UISceneDidEnterBackgroundNotification];
            dispatch_block_t apply = ^{
                if (!sg_backgroundedScenes) sg_backgroundedScenes = [NSHashTable weakObjectsHashTable];
                if (backgrounded) [sg_backgroundedScenes addObject:scene];
                else [sg_backgroundedScenes removeObject:scene];
                if (fieldWindowScene(sg_field.window) != scene) return;
                if (backgrounded) SGRBackdropInkSetSource(nil, NO);
                else {
                    visibilityChanged();
                    resumeCoverAccent();
                }
            };
            if (NSThread.isMainThread) apply();
            else dispatch_async(dispatch_get_main_queue(), apply);
        }];
    }
    sg_coverWatcher = [SGRPlayerCoverWatcher new];
    SGAddPlayerStateObserver(sg_coverWatcher);
    [NSNotificationCenter.defaultCenter addObserverForName:SGRPlayerVisibilityDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        SGRPlayerHoldField();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        showArtwork(sg_field, YES);
    }];
    SGRequireClasses(@[
        @"_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController",
        @"_TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView",
    ]);
}
