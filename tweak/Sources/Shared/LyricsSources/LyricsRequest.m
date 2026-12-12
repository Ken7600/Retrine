#import "LyricsSources.h"
#import <os/lock.h>
#import <stdatomic.h>

static os_unfair_lock sg_hostRateLimitLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSNumber *> *sg_hostRateLimits;
static const NSUInteger kMaxRateLimitedHosts = 64;
// -1 unknown, 0 inactive/background, 1 active. Written on main; safe to read from any queue.
static _Atomic int sg_appActiveState = -1;

// Standalone host checks that omit Core/SGOptionalWork.m link against this fallback.
__attribute__((weak)) BOOL SGOptionalWorkPathKnownUnsatisfied(void) { return NO; }

static void ensureAppStateObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&sg_appActiveState, 1);
        }];
        [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&sg_appActiveState, 0);
        }];
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&sg_appActiveState, 0);
        }];
    });
}

__attribute__((constructor)) static void registerAppStateObserver(void) {
    ensureAppStateObserver();
}

static BOOL lyricsAppActive(void) {
    ensureAppStateObserver();
    if (NSThread.isMainThread) {
        BOOL active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
        atomic_store(&sg_appActiveState, active ? 1 : 0);
        return active;
    }
    int cached = atomic_load(&sg_appActiveState);
    return cached < 0 ? YES : cached == 1;
}

static NSString *normalizedHost(NSString *host) {
    NSString *lower = host.lowercaseString;
    return lower.length ? lower : nil;
}

static void noteHostRateLimit(NSString *host, NSTimeInterval until) {
    NSString *key = normalizedHost(host);
    if (!key || until <= 0) return;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (until <= now) return;
    os_unfair_lock_lock(&sg_hostRateLimitLock);
    if (!sg_hostRateLimits) sg_hostRateLimits = [NSMutableDictionary dictionary];
    for (NSString *existing in [sg_hostRateLimits.allKeys copy]) {
        if (sg_hostRateLimits[existing].doubleValue <= now) [sg_hostRateLimits removeObjectForKey:existing];
    }
    if (!sg_hostRateLimits[key] && sg_hostRateLimits.count >= kMaxRateLimitedHosts) {
        NSString *earliestKey = nil;
        NSTimeInterval earliest = DBL_MAX;
        for (NSString *existing in sg_hostRateLimits) {
            NSTimeInterval deadline = sg_hostRateLimits[existing].doubleValue;
            if (deadline < earliest) { earliest = deadline; earliestKey = existing; }
        }
        if (earliestKey) [sg_hostRateLimits removeObjectForKey:earliestKey];
    }
    NSTimeInterval current = sg_hostRateLimits[key].doubleValue;
    sg_hostRateLimits[key] = @(MAX(current, until));
    os_unfair_lock_unlock(&sg_hostRateLimitLock);
}

NSTimeInterval SGLyricsHostRateLimitUntil(NSString *host) {
    NSString *key = normalizedHost(host);
    if (!key) return 0;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    os_unfair_lock_lock(&sg_hostRateLimitLock);
    NSNumber *stored = sg_hostRateLimits[key];
    NSTimeInterval until = stored.doubleValue;
    if (stored && until <= now) {
        [sg_hostRateLimits removeObjectForKey:key];
        until = 0;
    }
    os_unfair_lock_unlock(&sg_hostRateLimitLock);
    return until;
}

BOOL SGLyricsHostCooldownActive(NSString *host, BOOL bulk) {
    if (bulk || lyricsAppActive()) return NO;
    return SGLyricsHostRateLimitUntil(host) > 0;
}

BOOL SGLyricsSkipRateLimitedHost(SGLyricsRequestContext *context, NSURL *url) {
    if (context.bulk || lyricsAppActive()) return NO;
    NSTimeInterval until = SGLyricsHostRateLimitUntil(url.host);
    if (until <= 0) return NO;
    [context noteFailure:YES];
    context.rateLimitUntil = MAX(context.rateLimitUntil, until);
    return YES;
}

BOOL SGLyricsRemotePathBlocked(void) {
    return SGOptionalWorkPathKnownUnsatisfied();
}

void SGLyricsResetHostRateLimits(void) {
    os_unfair_lock_lock(&sg_hostRateLimitLock);
    [sg_hostRateLimits removeAllObjects];
    os_unfair_lock_unlock(&sg_hostRateLimitLock);
}

BOOL SGLyricsReplyFailed(NSURLResponse *response, NSError *error) {
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    return error || (status && (status < 200 || status >= 300) && status != 404);
}

@implementation SGLyricsRequestContext {
    BOOL _failed;
    BOOL _nameSearchFailed;
    SGLyricsAsk _emptyNameSearch;
    NSMutableArray<NSURLSessionTask *> *_tasks;
    BOOL _cancelled;
    BOOL _finished;
    NSMutableArray<dispatch_block_t> *_cancellations;
}
- (BOOL)failed { @synchronized (self) { return _failed; } }
- (BOOL)cancelled { @synchronized (self) { return _cancelled; } }
- (SGLyricsAsk)emptyNameSearch { @synchronized (self) { return _nameSearchFailed ? nil : _emptyNameSearch; } }
- (void)setEmptyNameSearch:(SGLyricsAsk)search { @synchronized (self) { _emptyNameSearch = [search copy]; } }
- (void)noteFailure:(BOOL)failed { if (failed) @synchronized (self) { _failed = YES; } }
- (BOOL)trackTask:(NSURLSessionTask *)task {
    BOOL cancelled;
    @synchronized (self) {
        cancelled = _cancelled || _finished;
        if (!cancelled) {
            if (!_tasks) _tasks = [NSMutableArray array];
            [_tasks addObject:task];
        }
    }
    if (cancelled) [task cancel];
    return !cancelled;
}
- (void)cancelRequests {
    NSArray *tasks;
    NSArray<dispatch_block_t> *actions;
    @synchronized (self) {
        if (_cancelled || _finished) return;
        _cancelled = YES;
        _failed = YES;
        tasks = [_tasks copy];
        _tasks = nil;
        actions = [_cancellations copy];
        _cancellations = nil;
    }
    for (NSURLSessionTask *task in tasks) [task cancel];
    for (dispatch_block_t action in actions) action();
}
- (void)onCancel:(dispatch_block_t)action {
    BOOL cancelled;
    @synchronized (self) {
        cancelled = _cancelled;
        if (!cancelled && !_finished) {
            if (!_cancellations) _cancellations = [NSMutableArray array];
            [_cancellations addObject:[action copy]];
        }
    }
    if (cancelled) action();
}
- (void)finishRequests {
    @synchronized (self) {
        _finished = YES;
        _tasks = nil;
        _cancellations = nil;
    }
}
- (void)noteResponse:(NSURLResponse *)response error:(NSError *)error {
    [self noteFailure:SGLyricsReplyFailed(response, error)];
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    if (error || (status && (status < 200 || status >= 300) && status != 404))
        @synchronized (self) { _nameSearchFailed = YES; }
    if (!error && (status == 429 || (!self.bulk && status >= 500 && status < 600))) {
        NSString *value = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Retry-After"];
        NSTimeInterval now = NSDate.date.timeIntervalSince1970, deadline = now + 60;
        if (value.length) {
            NSScanner *scanner = [NSScanner scannerWithString:value];
            long long seconds;
            if ([scanner scanLongLong:&seconds] && scanner.isAtEnd && seconds >= 0) deadline = now + seconds;
            else {
                NSDateFormatter *format = NSDateFormatter.new;
                format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                format.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
                NSDate *date = [format dateFromString:value];
                if (date) deadline = date.timeIntervalSince1970;
            }
        }
        NSTimeInterval until = MAX(now + 1, deadline);
        if (status == 429) self.rateLimitUntil = MAX(self.rateLimitUntil, until);
        if (!self.bulk) noteHostRateLimit(response.URL.host, until);
    }
}
@end

@implementation SGLyricsLease {
    BOOL _retired;
}
- (void)invalidate { @synchronized (self) { _retired = YES; } }
- (BOOL)isCurrent { @synchronized (self) { return !_retired; } }
@end
