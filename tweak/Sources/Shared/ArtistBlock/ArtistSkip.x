// Accepted reports establish occurrences on main. A queued skip still needs a matching live
// occurrence on the publishing player; a list edit can reconsider it, but never resend a command.
#import "Core/SGCore.h"
#import "ArtistBlock.h"
#import "Shared/Player/PlayerState.h"
#import "Headers/SPTNowPlayingPlaybackController.h"
#import "Shared/WireGuard/SGWGABI.h"
#import <os/lock.h>

static NSMapTable<id, SPTNowPlayingPlaybackControllerImplementation *> *controllers;
static os_unfair_lock controllerLock = OS_UNFAIR_LOCK_INIT;
static const NSUInteger kMaxSkips = 5;
static const NSTimeInterval kSkipWindowSeconds = 10;

NSArray<NSDictionary *> *SGPlayingArtists(void) {
    return SGArtistsOfTrack(SGPlayerState().track);
}

static NSSet<NSString *> *eligibleCredits(SPTPlayerTrack *track) {
    if (!SGFlag(SGKeyArtistBlock, NO)) return [NSSet set];
    NSMutableSet *credits = [NSMutableSet set];
    BOOL featured = SGFlag(SGKeyArtistBlockFeatured, NO);
    for (NSDictionary *artist in SGArtistsOfTrack(track)) {
        [credits addObject:artist[SGArtistURI]];
        if (!featured) break;
    }
    return credits;
}

static BOOL blocked(SPTPlayerTrack *track, NSString *songEdit, NSString *artistEdit) {
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return NO;
    if (songEdit) return [songEdit isEqual:uri] && SGSongBlocked(uri);
    if (!artistEdit && SGSongBlocked(uri)) return YES;
    for (NSString *credit in eligibleCredits(track)) {
        if ((!artistEdit || [artistEdit isEqual:credit]) && SGArtistBlocked(credit)) return YES;
    }
    return NO;
}

static NSString *instanceID(id object, NSString *name) {
    if (!SGWGMethodMatches(class_getInstanceMethod(object_getClass(object), NSSelectorFromString(name)), "@", @[])) return nil;
    id value = [object valueForKey:name];
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

static BOOL differs(NSString *a, NSString *b) { return a && b && ![a isEqual:b]; }

enum { confirmURI = 1, confirmPlayback = 2, confirmUID = 4 };

@interface SGSkipObserver : NSObject <SGPlayerStateObserver>
@end

@implementation SGSkipObserver {
    __weak id<SPTPlayer> _source;
    NSString *_uri, *_playback, *_uid;
    uint64_t _serial;
    BOOL _sent, _hasBlocks;
    unsigned _needsConfirmation;
    NSSet<NSString *> *_credits;
    NSMutableArray<NSNumber *> *_times;
}

- (void)considerSong:(NSString *)song artist:(NSString *)artist {
    if (_sent || !_uri || !blocked(SGPlayerState().track, song, artist)) return;
    uint64_t serial = _serial;
    dispatch_async(dispatch_get_main_queue(), ^{
        id<SPTPlayer> player = self->_source;
        if (serial != self->_serial || self->_sent || !player || player != SGPublishedPlayer()
            || !blocked(SGPlayerState().track, song, artist)) return;
        os_unfair_lock_lock(&controllerLock);
        SPTNowPlayingPlaybackControllerImplementation *controller = [controllers objectForKey:player];
        os_unfair_lock_unlock(&controllerLock);
        Class cls = object_getClass(player);
        dispatch_block_t command = nil;
        if (controller) {
            if (controller.canSkipNext) command = ^{ [controller skipToNextWhileDragging:NO]; };
        } else if (SGWGMethodMatches(class_getInstanceMethod(cls, @selector(skipToNextTrackWithOptions:)), "@", @[@"@"])) {
            command = ^{ [player skipToNextTrackWithOptions:nil]; };
        } else if (SGWGMethodMatches(class_getInstanceMethod(cls, @selector(skipToNextTrack)), "v", @[])) {
            command = ^{ [player skipToNextTrack]; };
        }
        if (![player respondsToSelector:@selector(state)]) return;
        SPTPlayerState *live = player.state;
        if (serial != self->_serial) return;
        if (![self->_uri isEqual:SGURIString(live.track.URI)]) {
            self->_needsConfirmation |= confirmURI;
            return;
        }
        self->_needsConfirmation &= ~confirmURI;
        NSString *playback = instanceID(live, @"playbackId"), *uid = instanceID(live.track, @"UID");
        if (differs(playback, self->_playback)) self->_needsConfirmation |= confirmPlayback;
        else if ([playback isEqual:self->_playback]) self->_needsConfirmation &= ~confirmPlayback;
        if (differs(uid, self->_uid)) self->_needsConfirmation |= confirmUID;
        else if ([uid isEqual:self->_uid]) self->_needsConfirmation &= ~confirmUID;
        if (self->_needsConfirmation) return;
        if (!command || !blocked(live.track, song, artist)) return;
        if (serial != self->_serial || self->_sent) return;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (!self->_times) self->_times = [NSMutableArray array];
        while (self->_times.count && now - self->_times.firstObject.doubleValue >= kSkipWindowSeconds)
            [self->_times removeObjectAtIndex:0];
        if (self->_times.count >= kMaxSkips) return;
        self->_sent = YES;
        [self->_times addObject:@(now)];
        command();
    });
}

- (void)listsChangedForSong:(NSString *)song artist:(NSString *)artist {
    _hasBlocks = SGBlockedSongs().count || SGBlockedArtists().count;
    if (!_hasBlocks) return;
    if (!_uri) [self playerStateDidReport:SGPlayerState()];
    else [self considerSong:song artist:artist];
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (!_hasBlocks) {
        if (_uri) {
            ++_serial;
            _uri = nil;
        }
        return;
    }
    id<SPTPlayer> source;
    if (!SGCurrentPlayerPublication(state, &source)) return;
    SPTPlayerTrack *track = state.track;
    NSString *uri = SGURIString(track.URI);
    NSString *playback = instanceID(state, @"playbackId"), *uid = instanceID(track, @"UID");
    BOOL boundary = source != _source || !(uri == _uri || [uri isEqual:_uri]) || differs(playback, _playback) || differs(uid, _uid);
    if (boundary) {
        ++_serial;
        _source = source;
        _uri = [uri copy];
        _uid = _playback = nil;
        _sent = _needsConfirmation = NO;
    }
    if (!_uri.length) return;
    if (playback) _playback = [playback copy];
    if (uid) _uid = [uid copy];
    if (_sent) return;
    NSSet *credits = eligibleCredits(track);
    BOOL changed = ![credits isEqual:_credits];
    _credits = credits;
    if (boundary || changed || _needsConfirmation) {
        _needsConfirmation &= ~confirmURI;
        if (playback) _needsConfirmation &= ~confirmPlayback;
        if (uid) _needsConfirmation &= ~confirmUID;
        [self considerSong:nil artist:nil];
    }
}

- (void)playerStateDidChange:(SPTPlayerState *)state {}
@end

static void onMain(dispatch_block_t work) {
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

%group SkipController
%hook SPTNowPlayingPlaybackControllerImplementation
- (id)initWithPlayer:(id)player testManager:(id)manager inStreamClient:(id)client {
    id controller = %orig;
    if (player && controller) {
        os_unfair_lock_lock(&controllerLock);
        if (!controllers) controllers = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                                              valueOptions:NSPointerFunctionsWeakMemory];
        [controllers setObject:controller forKey:player];
        os_unfair_lock_unlock(&controllerLock);
    }
    return controller;
}
%end
%end

%ctor {
    Class cls = NSClassFromString(@"SPTNowPlayingPlaybackControllerImplementation");
    if (SGWGMethodMatches(class_getInstanceMethod(cls, @selector(initWithPlayer:testManager:inStreamClient:)), "@", @[@"@", @"@", @"@"])
        && SGWGMethodMatches(class_getInstanceMethod(cls, @selector(canSkipNext)), @encode(BOOL), @[])
        && SGWGMethodMatches(class_getInstanceMethod(cls, @selector(skipToNextWhileDragging:)), "v", @[@(@encode(BOOL))])) {
        %init(SkipController);
    }
    onMain(^{
        static SGSkipObserver *observer;
        observer = [SGSkipObserver new];
        SGAddPlayerStateObserver(observer);
        [observer listsChangedForSong:nil artist:nil];
        for (NSString *name in @[SGBlockedSongsDidChangeNotification, SGBlockedArtistsDidChangeNotification]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                NSString *edit = [note.object copy];
                if (!edit.length) return;
                BOOL song = [name isEqual:SGBlockedSongsDidChangeNotification];
                onMain(^{ [observer listsChangedForSong:song ? edit : nil artist:song ? nil : edit]; });
            }];
        }
    });
}
