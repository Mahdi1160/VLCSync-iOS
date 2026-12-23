// VLCSync: a minimal Syncplay client injected into VLC for iOS.
// The protocol handling and synchronisation rules are re-implemented from
// Syncplay (https://github.com/Syncplay/syncplay, Apache License 2.0).
// The only network connection is to the server you enter, and only after Start.
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

#ifndef VLCSYNC_VERSION
#define VLCSYNC_VERSION "dev"
#endif
static NSString *const kVersion = @VLCSYNC_VERSION;
static NSString *const kProjectURL = @"https://github.com/Mahdi1160/VLCSync-iOS";

// Values from syncplay/constants.py
static const double kSeekThreshold = 1.0;
static const double kRewindThreshold = 4.0;
static const double kForwardThreshold = 5.0;
static const double kForwardExtra = 0.25;
static const double kSlowThreshold = 1.5;
static const double kSlowReset = 0.1;
static const float kSlowRate = 0.95f;
static const double kTimeout = 12.5;
static const double kConnectGap = 5.0;       // minimum seconds between two joins
static const double kDurationTolerance = 2.5;

#pragma mark - VLC objects (resolved at run time)

@protocol VSTime
- (int)intValue;
- (instancetype)initWithInt:(int)value;
@end
@protocol VSMedia
- (id<VSTime>)length;
- (NSURL *)url;
@end
@protocol VSPlayer
- (BOOL)isPlaying;
- (id<VSMedia>)media;
- (id<VSTime>)time;
- (void)setTime:(id<VSTime>)time;
- (float)rate;
- (void)setRate:(float)rate;
@end
@protocol VSService
+ (instancetype)sharedInstance;
- (void)play;
- (void)pause;
@end

static id<VSService> Service(void) {
    Class c = NSClassFromString(@"VLCPlaybackService");
    return [c respondsToSelector:@selector(sharedInstance)] ? [(Class<VSService>)c sharedInstance] : nil;
}

static id<VSPlayer> Player(void) {
    id service = (id)Service();
    Ivar ivar = service ? class_getInstanceVariable([service class], "_mediaPlayer") : NULL;
    return ivar ? object_getIvar(service, ivar) : nil;
}

#pragma mark - Settings and safe JSON access

static NSUserDefaults *Defaults(void) { return NSUserDefaults.standardUserDefaults; }
static NSString *Setting(NSString *name, NSString *fallback) {
    NSString *v = [Defaults() stringForKey:[@"VLCSync." stringByAppendingString:name]];
    return v.length ? v : fallback;
}
static BOOL Flag(NSString *name) {   // all switches default to on
    NSNumber *v = [Defaults() objectForKey:[@"VLCSync." stringByAppendingString:name]];
    return v ? v.boolValue : YES;
}
static void Save(NSString *name, id value) {
    [Defaults() setObject:value forKey:[@"VLCSync." stringByAppendingString:name]];
}

// Server data is untrusted: check every type before using it.
static NSDictionary *Dict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : nil; }
static NSString *Str(id v) { return [v isKindOfClass:NSString.class] ? v : nil; }
static NSNumber *Num(id v) {
    return [v isKindOfClass:NSNumber.class] && isfinite([v doubleValue]) ? v : nil;
}

static NSString *MD5(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char out[CC_MD5_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(d.bytes, (CC_LONG)d.length, out);   // required by the Syncplay protocol
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", out[i]];
    return hex;
}

static double Now(void) { return CACurrentMediaTime(); }

// Manual correction: positive values keep this device ahead of the room.
static double Offset(void) { return [Defaults() doubleForKey:@"VLCSync.offset"]; }

// First 12 hex digits of SHA-256, as Syncplay uses for hidden names and sizes.
static NSString *ShortHash(NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, out);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < 6; i++) [hex appendFormat:@"%02x", out[i]];
    return hex;
}

static NSString *Stripped(NSString *name) {
    NSString *plain = name.stringByRemovingPercentEncoding ?: name;
    if ([plain containsString:@"://"]) plain = plain.lastPathComponent;
    NSCharacterSet *noise = [NSCharacterSet characterSetWithCharactersInString:@"-~_.[](): "];
    return [[plain componentsSeparatedByCharactersInSet:noise] componentsJoinedByString:@""];
}

// What differs between my file and another user's, following utils.py in Syncplay.
static NSString *Difference(NSDictionary *mine, NSDictionary *theirs) {
    if (!mine || !theirs) return nil;
    NSMutableArray *diff = [NSMutableArray array];
    NSString *a = Str(mine[@"name"]), *b = Str(theirs[@"name"]);
    if (a && b && ![b isEqualToString:@"**Hidden filename**"]) {
        NSString *x = Stripped(a), *y = Stripped(b);
        if ([x caseInsensitiveCompare:y] != NSOrderedSame &&
            ![y isEqualToString:ShortHash(x)]) [diff addObject:@"name"];
    }
    double d1 = Num(mine[@"duration"]).doubleValue, d2 = Num(theirs[@"duration"]).doubleValue;
    if (d1 > 0 && d2 > 0 && fabs(round(d1) - round(d2)) >= kDurationTolerance) [diff addObject:@"duration"];
    long long z1 = Num(mine[@"size"]).longLongValue, z2 = Num(theirs[@"size"]).longLongValue;
    NSString *hashed = Str(theirs[@"size"]);
    if (z1 && ((z2 && z1 != z2) ||
               (hashed && ![hashed isEqualToString:ShortHash([NSString stringWithFormat:@"%lld", z1])])))
        [diff addObject:@"size"];
    return diff.count ? [diff componentsJoinedByString:@", "] : nil;
}

#pragma mark - Sync engine (main thread only)

@interface VSEngine : NSObject
@property (nonatomic) BOOL running;
@property (nonatomic, copy) NSString *status;
@property (nonatomic, readonly) BOOL synced;
@property (nonatomic, copy) dispatch_block_t changed;
// Chat lines, newest last: @[user, text]
@property (nonatomic, readonly) NSMutableArray<NSArray<NSString *> *> *chat;
@property (nonatomic, readonly) BOOL chatAvailable;
@property (nonatomic, readonly) NSUInteger chatLimit;
@property (nonatomic, copy) void (^received)(BOOL mine);
- (void)sendChat:(NSString *)text;
@property (nonatomic, readonly) BOOL filesDiffer;
- (void)sendReady:(BOOL)ready;
- (void)offsetChanged;
@end

@implementation VSEngine {
    NSURLSession *_session;
    NSURLSessionStreamTask *_task;
    NSMutableData *_buffer;
    NSTimer *_timer;
    NSString *_name, *_room;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_users;   // name -> file, ready
    NSDictionary *_myFile;
    double _lastConnect;
    BOOL _logged;
    double _lastReceive, _retryAt;

    // Room state as told by the server
    BOOL _haveGlobal, _globalPaused;
    double _globalPos, _globalAt;
    // Local player state
    BOOL _haveLocal, _localPaused;
    double _localPos, _localAt;

    NSInteger _clientIgnore, _serverIgnore;
    double _rtt, _avgRtt, _delay;

    NSString *_fileKey;          // media currently announced
    BOOL _needInit;              // new video: take the room's state before reporting ours
    BOOL _slowed;
    float _previousRate;
    double _behindSince;

    // Smoothing for VLC's coarse or late reports
    double _rawTime, _rawAt;
    double _seekTarget, _seekAt, _seekOld;
    BOOL _seeking;
    BOOL _paused, _candidate, _wanted;
    double _candidateAt, _wantedUntil;
    BOOL _serverChat;
}

- (instancetype)init {
    if ((self = [super init])) {
        _status = @"Stopped";
        _users = [NSMutableDictionary dictionary];
        _chat = [NSMutableArray array];
        _chatLimit = 150;
    }
    return self;
}

- (BOOL)synced { return _logged && _haveGlobal && _fileKey != nil; }

- (BOOL)chatAvailable { return _logged && _serverChat; }

- (void)sendChat:(NSString *)text {
    if (!self.chatAvailable || !text.length) return;
    [self send:@{@"Chat": text}];   // the server echoes it back to everyone
}

- (void)setState:(NSString *)status {
    _status = [status copy];
    if (self.changed) self.changed();
}

- (NSMutableDictionary *)user:(NSString *)name {
    if (!_users[name]) _users[name] = [NSMutableDictionary dictionary];
    return _users[name];
}

- (BOOL)filesDiffer {
    for (NSString *u in _users)
        if (![u isEqualToString:_name] && Difference(_myFile, _users[u][@"file"])) return YES;
    return NO;
}

- (void)sendReady:(BOOL)ready {
    if (_logged) [self send:@{@"Set": @{@"ready": @{@"isReady": @(ready), @"manuallyInitiated": @YES}}}];
}

// Move to the room's position again so a new offset takes effect at once.
- (void)offsetChanged {
    if (self.synced && !_needInit) [self seek:[self globalPosition]];
}

- (NSString *)userList {
    NSMutableString *s = [NSMutableString string];
    for (NSString *u in [_users.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)])
    {
        NSDictionary *info = _users[u];
        BOOL me = [u isEqualToString:_name];
        NSNumber *ready = info[@"ready"];
        NSString *icon = ready ? (ready.boolValue ? @"✅" : @"⏸") : @"•";
        [s appendFormat:@"\n%@ %@%@: %@", icon, u, me ? @" (you)" : @"",
                        Str(info[@"file"][@"name"]) ?: @"no video"];
        NSString *diff = me ? nil : Difference(_myFile, info[@"file"]);
        if (diff) [s appendFormat:@"\n   ⚠️ different %@", diff];
    }
    return s;
}

#pragma mark Connection

- (void)start {
    if (!Player()) {
        // The player object appears only after VLC has set up playback.
        if (!Service()) { [self setState:@"This VLC version is not supported"]; return; }
    }
    self.running = YES;
    _timer = [NSTimer timerWithTimeInterval:0.1 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    [self connect];
}

- (void)stop {
    self.running = NO;
    [_timer invalidate];
    _timer = nil;
    [self disconnect];
    [self setState:@"Stopped"];
}

- (void)disconnect {
    [self restoreRate];
    [_task cancel];
    [_session invalidateAndCancel];
    _task = nil;
    _session = nil;
    _logged = _haveGlobal = _haveLocal = NO;
    _clientIgnore = _serverIgnore = 0;
    _rtt = _avgRtt = _delay = 0;
    _fileKey = nil;
    _myFile = nil;
    [_users removeAllObjects];
}

- (void)retry:(NSString *)reason {
    [self disconnect];
    _retryAt = Now() + 5;
    [self setState:[reason stringByAppendingString:@" – retrying…"]];
}

- (void)fail:(NSString *)reason {
    [self stop];
    [self setState:reason];
}

- (void)connect {
    NSString *server = Setting(@"server", @"syncplay.pl:8997");
    NSRange colon = [server rangeOfString:@":" options:NSBackwardsSearch];
    NSString *host = colon.location == NSNotFound ? server : [server substringToIndex:colon.location];
    NSInteger port = colon.location == NSNotFound ? 8999 : [server substringFromIndex:colon.location + 1].integerValue;
    if (!host.length || port < 1 || port > 65535) { [self fail:@"Invalid server address"]; return; }

    _name = Setting(@"name", @"iOS");
    _room = Setting(@"room", @"");
    if (!_room.length) { [self fail:@"Enter a room name"]; return; }

    if (_lastConnect && Now() - _lastConnect < kConnectGap) {
        _retryAt = _lastConnect + kConnectGap;   // tick connects when it is time
        [self setState:@"Waiting a few seconds before connecting…"];
        return;
    }
    _lastConnect = Now();
    _buffer = [NSMutableData data];
    _retryAt = 0;
    _lastReceive = Now();
    _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                             delegate:nil delegateQueue:NSOperationQueue.mainQueue];
    _task = [_session streamTaskWithHostName:host port:port];
    [_task resume];
    [self setState:@"Connecting…"];
    [self send:@{@"TLS": @{@"startTLS": @"send"}}];
    [self read];
}

- (void)send:(NSDictionary *)message {
    NSData *json = [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    if (!json || !_task) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\r\n" length:2];
    NSURLSessionStreamTask *task = _task;
    [task writeData:line timeout:10 completionHandler:^(NSError *error) {
        if (error && task == self->_task) [self retry:error.localizedDescription];
    }];
}

- (void)read {
    NSURLSessionStreamTask *task = _task;
    [task readDataOfMinLength:1 maxLength:65536 timeout:0
            completionHandler:^(NSData *data, BOOL atEOF, NSError *error) {
        if (task != self->_task) return;   // an old connection
        if (data) [self->_buffer appendData:data];
        NSData *newline = [NSData dataWithBytes:"\n" length:1];
        NSRange r;
        while (task == self->_task &&
               (r = [self->_buffer rangeOfData:newline options:0 range:NSMakeRange(0, self->_buffer.length)]).location != NSNotFound) {
            NSData *line = [self->_buffer subdataWithRange:NSMakeRange(0, r.location)];
            [self->_buffer replaceBytesInRange:NSMakeRange(0, r.location + 1) withBytes:NULL length:0];
            id message = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
            if (Dict(message)) [self handle:message];
        }
        if (task != self->_task) return;
        if (error || atEOF) [self retry:error ? error.localizedDescription : @"Server closed the connection"];
        else if (self->_buffer.length > 1 << 20) [self fail:@"Invalid data from server"];
        else [self read];
    }];
}

- (void)sendHello {
    NSMutableDictionary *hello = [@{
        @"username": _name,
        @"room": @{@"name": _room},
        @"version": @"1.2.255",
        @"realversion": @"1.7.7",
        @"features": @{@"sharedPlaylists": @NO, @"chat": @YES, @"featureList": @YES, @"readiness": @YES,
                       @"managedRooms": @YES, @"persistentRooms": @YES, @"uiMode": @"GUI"},
    } mutableCopy];
    NSString *password = Setting(@"password", nil);   // stored already hashed
    if (password) hello[@"password"] = password;
    [self send:@{@"Hello": hello}];
}

#pragma mark Messages

- (void)handle:(NSDictionary *)message {
    _lastReceive = Now();
    NSDictionary *m;
    if ((m = Dict(message[@"TLS"]))) {
        if ([Str(m[@"startTLS"]) containsString:@"true"]) {
            [_task startSecureConnection];   // certificate is verified by iOS
            [self sendHello];
        } else if (Flag(@"tls")) {
            [self fail:@"Server does not support TLS"];
        } else {
            [self sendHello];
        }
    }
    if ((m = Dict(message[@"Hello"]))) {
        _name = Str(m[@"username"]) ?: _name;   // the server may rename us
        _room = Str(Dict(m[@"room"])[@"name"]) ?: _room;
        _logged = YES;
        NSDictionary *features = Dict(m[@"features"]);
        _serverChat = !Num(features[@"chat"]) || Num(features[@"chat"]).boolValue;
        NSInteger limit = Num(features[@"maxChatMessageLength"]).integerValue;
        _chatLimit = limit > 0 ? limit : 150;
        [self send:@{@"Set": @{@"ready": @{@"isReady": @(Flag(@"ready")), @"manuallyInitiated": @NO}}}];
        [self send:@{@"List": NSNull.null}];
        [self setState:@"Connected"];
    }
    if ((m = Dict(message[@"Set"]))) [self handleSet:m];
    if ((m = Dict(message[@"List"]))) {
        [_users removeAllObjects];
        [Dict(m[_room]) enumerateKeysAndObjectsUsingBlock:^(id user, id info, BOOL *stop) {
            if (!Str(user)) return;
            NSMutableDictionary *entry = [self user:user];
            entry[@"file"] = Dict(Dict(info)[@"file"]);
            entry[@"ready"] = Num(Dict(info)[@"isReady"]);
        }];
        if (self.changed) self.changed();
    }
    if ((m = Dict(message[@"State"]))) [self handleState:m];
    if ((m = Dict(message[@"Chat"]))) {
        NSString *user = Str(m[@"username"]), *text = Str(m[@"message"]);
        if (user && text) {
            if (text.length > 500) text = [text substringToIndex:500];
            [_chat addObject:@[user, text]];
            if (_chat.count > 100) [_chat removeObjectAtIndex:0];
            if (self.received) self.received([user isEqualToString:_name]);
        }
    }
    if ((m = Dict(message[@"Error"]))) {
        NSString *text = Str(m[@"message"]) ?: @"Server error";
        if ([text containsString:@"startTLS"] && !_logged) {   // very old server
            if (Flag(@"tls")) [self fail:@"Server does not support TLS"];
            else [self sendHello];
        } else {
            [self fail:text];
        }
    }
}

- (void)handleSet:(NSDictionary *)set {
    [Dict(set[@"user"]) enumerateKeysAndObjectsUsingBlock:^(id user, id value, BOOL *stop) {
        NSDictionary *info = Dict(value);
        if (!Str(user) || !info) return;
        NSString *room = Str(Dict(info[@"room"])[@"name"]);
        if (Dict(info[@"event"])[@"left"] || (room && ![room isEqualToString:self->_room])) {
            [self->_users removeObjectForKey:user];
        } else {
            NSMutableDictionary *entry = [self user:user];
            if (Dict(info[@"file"])) entry[@"file"] = info[@"file"];
        }
    }];
    NSDictionary *ready = Dict(set[@"ready"]);
    NSString *who = Str(ready[@"username"]);
    if (who && _users[who]) _users[who][@"ready"] = Num(ready[@"isReady"]);
    if (self.changed) self.changed();
}

- (void)handleState:(NSDictionary *)state {
    NSDictionary *ignore = Dict(state[@"ignoringOnTheFly"]);
    if (Num(ignore[@"server"])) {
        _serverIgnore = Num(ignore[@"server"]).integerValue;
        _clientIgnore = 0;
    } else if (Num(ignore[@"client"]) && Num(ignore[@"client"]).integerValue == _clientIgnore) {
        _clientIgnore = 0;
    }

    NSDictionary *ping = Dict(state[@"ping"]);
    NSNumber *sent = Num(ping[@"clientLatencyCalculation"]), *serverRtt = Num(ping[@"serverRtt"]);
    if (sent) {
        _rtt = NSDate.date.timeIntervalSince1970 - sent.doubleValue;
        if (_rtt >= 0 && serverRtt.doubleValue >= 0) {
            _avgRtt = _avgRtt ? _avgRtt * 0.85 + _rtt * 0.15 : _rtt;
            _delay = _avgRtt / 2 + MAX(0, _rtt - serverRtt.doubleValue);
        }
    }

    NSDictionary *play = Dict(state[@"playstate"]);
    NSNumber *position = Num(play[@"position"]), *paused = Num(play[@"paused"]);
    if (position && paused && !_clientIgnore) {
        double p = position.doubleValue + (paused.boolValue ? 0 : _delay);
        [self applyPosition:p paused:paused.boolValue seek:Num(play[@"doSeek"]).boolValue setBy:Str(play[@"setBy"])];
    }

    // Reply with our own state.
    BOOL report = _haveGlobal && _haveLocal && !_needInit;
    BOOL pauseChange = NO, seeked = NO;
    if (report) [self compare:_localPaused position:[self localPosition] pause:&pauseChange seek:&seeked];
    [self sendState:report seek:seeked stateChange:pauseChange latency:Num(ping[@"latencyCalculation"])];
}

- (void)sendState:(BOOL)withPlaystate seek:(BOOL)seek stateChange:(BOOL)change latency:(NSNumber *)latency {
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    if (withPlaystate && (_clientIgnore == 0 || _serverIgnore != 0)) {
        NSMutableDictionary *play = [@{@"position": @(MAX(0, [self localPosition])),
                                       @"paused": _localPaused ? @YES : @NO} mutableCopy];
        if (seek) play[@"doSeek"] = @YES;
        state[@"playstate"] = play;
    }
    NSMutableDictionary *ping = [@{@"clientLatencyCalculation": @(NSDate.date.timeIntervalSince1970),
                                   @"clientRtt": @(_rtt)} mutableCopy];
    if (latency) ping[@"latencyCalculation"] = latency;
    state[@"ping"] = ping;
    if (change) _clientIgnore++;
    if (_serverIgnore || _clientIgnore) {
        NSMutableDictionary *ignore = [NSMutableDictionary dictionary];
        if (_serverIgnore) { ignore[@"server"] = @(_serverIgnore); _serverIgnore = 0; }
        if (_clientIgnore) ignore[@"client"] = @(_clientIgnore);
        state[@"ignoringOnTheFly"] = ignore;
    }
    [self send:@{@"State": state}];
}

#pragma mark Player

- (double)localPosition {
    return _localPos + (_localPaused ? 0 : Now() - _localAt);
}
- (double)globalPosition {
    return _globalPos + (_globalPaused ? 0 : Now() - _globalAt);
}

- (void)compare:(BOOL)paused position:(double)position pause:(BOOL *)pause seek:(BOOL *)seek {
    BOOL before = _haveLocal ? _localPaused : _globalPaused;
    *pause = before != paused && _globalPaused != paused;
    *seek = fabs([self localPosition] - position) > kSeekThreshold &&
            fabs([self globalPosition] - position) > kSeekThreshold;
}

// Current position of VLC in seconds, smoothed.
- (double)readPosition:(id<VSPlayer>)player paused:(BOOL)paused {
    double raw = [player time].intValue / 1000.0, now = Now();
    if (raw != _rawTime) { _rawTime = raw; _rawAt = now; }
    if (_seeking) {
        // VLC reports the old time for a while after a seek, and until resume when paused.
        BOOL stale = fabs(raw - _seekTarget) > 1.5 && (now - _seekAt < 2 || (paused && raw == _seekOld));
        if (stale) return _seekTarget + (paused ? 0 : now - _seekAt) - Offset();
        _seeking = NO;
    }
    // Positions are kept in room time, without the manual offset.
    return raw + (paused ? 0 : MIN(1.0, now - _rawAt) * [player rate]) - Offset();
}

// Pause state that ignores short glitches and waits for our own commands to take effect.
- (BOOL)readPaused:(id<VSPlayer>)player {
    BOOL raw = ![player isPlaying];
    double now = Now();
    if (now < _wantedUntil) {
        if (raw == _wanted) _wantedUntil = 0;
        return _paused = _candidate = _wanted;
    }
    if (raw != _candidate) { _candidate = raw; _candidateAt = now; }
    if (now - _candidateAt >= 0.3) _paused = _candidate;
    return _paused;
}

- (void)setPaused:(BOOL)paused {
    id<VSPlayer> player = Player();
    if (!player) return;
    _wanted = _paused = _candidate = paused;
    _wantedUntil = Now() + 1.5;
    // Only act on a real change: pause can behave as a toggle.
    if ([player isPlaying] == paused) paused ? [Service() pause] : [Service() play];
    _localPos = [self localPosition];
    _localAt = Now();
    _localPaused = paused;
}

- (void)seek:(double)position {
    id<VSPlayer> player = Player();
    Class time = NSClassFromString(@"VLCTime");
    if (!player || !time) return;
    double length = [[player media] length].intValue / 1000.0;
    position += Offset();                          // room time -> player time
    if (length > 1) position = MIN(position, length - 1);
    position = MAX(0, position);
    _seekOld = [player time].intValue / 1000.0;
    _seekTarget = position;
    _seekAt = Now();
    _seeking = YES;
    [player setTime:[(id<VSTime>)[time alloc] initWithInt:(int)(position * 1000)]];
    _localPos = position - Offset();
    _localAt = Now();
}

- (void)restoreRate {
    if (_slowed) [Player() setRate:_previousRate];
    _slowed = NO;
}

// The rules from SyncplayClient._changePlayerStateAccordingToGlobalState.
- (void)applyPosition:(double)position paused:(BOOL)paused seek:(BOOL)doSeek setBy:(NSString *)setBy {
    BOOL ready = _fileKey != nil && _haveLocal;
    BOOL pauseChanged = !_haveGlobal || paused != _globalPaused || (ready && paused != _localPaused);
    double diff = ready ? [self localPosition] - position : 0;
    BOOL mine = [setBy isEqualToString:_name];

    _haveGlobal = YES;
    _globalPos = position;
    _globalPaused = paused;
    _globalAt = Now();
    if (!ready) return;

    if (_needInit) {
        [self seek:position];
        [self setPaused:paused];
        _needInit = NO;
        return;
    }
    if (doSeek && !mine) [self seek:position];
    else if (diff > kRewindThreshold && !doSeek && !mine) [self seek:position];

    // In managed rooms ("+name") we cannot lead, so catch up when far behind.
    if ([_room hasPrefix:@"+"] && !doSeek && !paused && diff < -kForwardThreshold) {
        if (Now() - _behindSince > 3) { [self seek:position + kForwardExtra]; _behindSince = Now(); }
    }

    if (paused || doSeek || !Flag(@"slow")) {
        [self restoreRate];
    } else if (!_slowed && !mine && diff > kSlowThreshold) {
        _previousRate = [Player() rate];
        [Player() setRate:_previousRate * kSlowRate];
        _slowed = YES;
    } else if (_slowed && diff < kSlowReset) {
        [self restoreRate];
    }

    if (pauseChanged) {
        if (paused && !mine) [self seek:[self globalPosition]];
        [self setPaused:paused];
    }
}

- (void)announce:(id<VSMedia>)media length:(double)length {
    NSURL *url = [media url];
    // Only the file name is shared, never the full path, query or credentials.
    NSString *name = url.lastPathComponent.length ? url.lastPathComponent : @"stream";
    NSNumber *size = url.isFileURL
        ? [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:NULL][NSFileSize] : nil;
    _myFile = @{@"name": name, @"duration": @(length), @"size": size ?: @0};
    [self send:@{@"Set": @{@"file": _myFile}}];
    [self send:@{@"List": NSNull.null}];
}

- (void)tick {
    if (!self.running) return;
    if (_retryAt) {
        if (Now() >= _retryAt) [self connect];
        return;
    }
    if (Now() - _lastReceive > kTimeout) { [self retry:@"Server timed out"]; return; }
    if (!_logged) return;

    id<VSPlayer> player = Player();
    id<VSMedia> media = [player media];
    double length = [media length].intValue / 1000.0;
    if (!media || length <= 0) {   // no video open
        if (_fileKey) { _myFile = nil; if (self.changed) self.changed(); }
        _fileKey = nil;
        _haveLocal = NO;
        _slowed = NO;
        return;
    }
    NSString *key = [media url].absoluteString ?: @"?";
    if (![key isEqualToString:_fileKey]) {
        // Wait until VLC is really playing, otherwise the first seek is lost.
        if (![player isPlaying] || [player time].intValue <= 0) return;
        [self restoreRate];
        _fileKey = key;
        _needInit = YES;
        _haveLocal = _seeking = NO;
        _paused = _candidate = NO;
        _wantedUntil = 0;
        [self announce:media length:length];
    }

    BOOL paused = [self readPaused:player];
    double position = [self readPosition:player paused:paused];
    BOOL pauseChange = NO, seeked = NO;
    if (_haveLocal && _haveGlobal && !_needInit)
        [self compare:paused position:position pause:&pauseChange seek:&seeked];
    _haveLocal = YES;
    _localPos = position;
    _localPaused = paused;
    _localAt = Now();
    // The user paused, resumed or seeked: tell the room right away.
    if (pauseChange || seeked) {
        [self restoreRate];
        [self sendState:YES seek:seeked stateChange:YES latency:nil];
    }
}

@end

#pragma mark - Overlay

@interface VSWindow : UIWindow
@end
@implementation VSWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self || hit == self.rootViewController.view) ? nil : hit;
}
@end

@interface VSController : UIViewController <UITextFieldDelegate>
@end

@implementation VSController {
    VSEngine *_engine;
    UIButton *_button, *_start, *_chatButton;
    UIView *_dock, *_dot, *_warning, *_chatBar;
    UILabel *_offsetLabel;
    UITextView *_chatLog;
    UITextField *_chatField;
    UIScrollView *_panel;
    UILabel *_info;
    NSMutableDictionary<NSString *, UITextField *> *_fields;
    CGFloat _keyboard;
    __weak UIWindow *_appWindow;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _engine = [VSEngine new];
    __weak VSController *weak = self;
    _engine.changed = ^{ [weak refresh]; };

    _engine.received = ^(BOOL mine) { [weak chatArrived:mine]; };

    // Two round buttons stuck together; they move as one.
    _dock = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 72, 36)];
    _button = [self roundButton:@"⚙️" x:0 action:@selector(togglePanel)];
    _chatButton = [self roundButton:@"💬" x:36 action:@selector(toggleChat)];
    _dot = [[UIView alloc] initWithFrame:CGRectMake(62, 0, 10, 10)];
    _dot.backgroundColor = UIColor.systemRedColor;
    _dot.layer.cornerRadius = 5;
    _dot.userInteractionEnabled = NO;
    _dot.hidden = YES;
    [_dock addSubview:_dot];
    _warning = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];   // files differ
    _warning.backgroundColor = UIColor.systemYellowColor;
    _warning.layer.cornerRadius = 5;
    _warning.userInteractionEnabled = NO;
    _warning.hidden = YES;
    [_dock addSubview:_warning];
    _dock.center = [Defaults() objectForKey:@"VLCSync.x"]
        ? CGPointMake([Defaults() doubleForKey:@"VLCSync.x"], [Defaults() doubleForKey:@"VLCSync.y"])
        : CGPointMake(48, 180);
    [_dock addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [self.view addSubview:_dock];
    [self refresh];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboard:)
                                               name:UIKeyboardWillChangeFrameNotification object:nil];
}

- (UIButton *)roundButton:(NSString *)title x:(CGFloat)x action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(x, 0, 36, 36);
    b.layer.cornerRadius = 18;
    b.titleLabel.font = [UIFont boldSystemFontOfSize:17];
    b.backgroundColor = [UIColor colorWithWhite:0.25 alpha:0.7];
    [b setTitle:title forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [_dock addSubview:b];
    return b;
}

- (void)refresh {
    UIColor *color = !_engine.running ? UIColor.grayColor
                   : _engine.synced ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
    _button.backgroundColor = [color colorWithAlphaComponent:0.7];
    [_start setTitle:_engine.running ? @"Stop" : @"Start" forState:UIControlStateNormal];
    _info.text = [_engine.status stringByAppendingString:[_engine userList]];
    _warning.hidden = !_engine.filesDiffer;
    if (_chatBar) [self showChat];
    [self.view setNeedsLayout];
}

- (void)clampButton {
    CGRect r = CGRectInset(UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets), 36, 18);
    CGPoint c = _dock.center;
    _dock.center = CGPointMake(MIN(MAX(c.x, CGRectGetMinX(r)), CGRectGetMaxX(r)),
                               MIN(MAX(c.y, CGRectGetMinY(r)), CGRectGetMaxY(r)));
}

- (void)drag:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.view];
    _dock.center = CGPointMake(_dock.center.x + t.x, _dock.center.y + t.y);
    [g setTranslation:CGPointZero inView:self.view];
    [self clampButton];
    if (g.state == UIGestureRecognizerStateEnded) {
        [Defaults() setDouble:_dock.center.x forKey:@"VLCSync.x"];
        [Defaults() setDouble:_dock.center.y forKey:@"VLCSync.y"];
    }
}

#pragma mark Chat

- (void)rememberAppWindow {
    for (UIWindow *w in self.view.window.windowScene.windows)
        if (w.isKeyWindow && ![w isKindOfClass:VSWindow.class]) _appWindow = w;
}

- (void)toggleChat {
    if (_chatBar) {
        [self.view endEditing:YES];
        [_chatBar removeFromSuperview];
        _chatBar = nil;
        _chatLog = nil;
        _chatField = nil;
        [_appWindow makeKeyWindow];
        return;
    }
    if (_panel) [self togglePanel];
    [self rememberAppWindow];
    _dot.hidden = YES;

    _chatBar = [UIView new];
    _chatBar.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.75];
    _chatBar.layer.cornerRadius = 10;
    _chatBar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _chatLog = [UITextView new];
    _chatLog.backgroundColor = UIColor.clearColor;
    _chatLog.editable = NO;
    _chatLog.selectable = NO;
    _chatLog.textContainerInset = UIEdgeInsetsMake(2, 2, 2, 2);
    [_chatBar addSubview:_chatLog];
    _chatField = [UITextField new];
    _chatField.borderStyle = UITextBorderStyleRoundedRect;
    _chatField.font = [UIFont systemFontOfSize:14];
    _chatField.returnKeyType = UIReturnKeySend;
    _chatField.delegate = self;
    [_chatBar addSubview:_chatField];
    UIButton *send = [UIButton buttonWithType:UIButtonTypeSystem];
    send.tag = 1;
    [send setTitle:@"Send" forState:UIControlStateNormal];
    [send addTarget:self action:@selector(sendMessage) forControlEvents:UIControlEventTouchUpInside];
    [_chatBar addSubview:send];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.tag = 2;
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(toggleChat) forControlEvents:UIControlEventTouchUpInside];
    [_chatBar addSubview:close];
    [self.view insertSubview:_chatBar belowSubview:_dock];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self showChat];   // again, now that it has a size, to scroll to the newest line
}

- (void)showChat {
    NSMutableAttributedString *log = [NSMutableAttributedString new];
    for (NSArray<NSString *> *line in _engine.chat) {
        // Right-to-left messages (e.g. Persian) are aligned to the right.
        NSString *first = [line[1] stringByTrimmingCharactersInSet:
                           [NSCharacterSet.letterCharacterSet invertedSet]];
        unichar ch = first.length ? [first characterAtIndex:0] : 0;
        BOOL rtl = (ch >= 0x0590 && ch <= 0x08FF) || (ch >= 0xFB1D && ch <= 0xFEFC);
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.baseWritingDirection = rtl ? NSWritingDirectionRightToLeft : NSWritingDirectionLeftToRight;
        style.alignment = rtl ? NSTextAlignmentRight : NSTextAlignmentLeft;
        NSString *text = [NSString stringWithFormat:@"%@\u2068%@\u2069: \u2068%@\u2069",
                          log.length ? @"\n" : @"", line[0], line[1]];
        [log appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:@{
            NSForegroundColorAttributeName: UIColor.whiteColor,
            NSFontAttributeName: [UIFont systemFontOfSize:14],
            NSParagraphStyleAttributeName: style}]];
    }
    _chatLog.attributedText = log;
    BOOL ok = _engine.chatAvailable;
    _chatField.enabled = ok;
    _chatField.placeholder = ok ? @"Message" : @"Chat is not available";
    [_chatBar layoutIfNeeded];
    if (log.length) [_chatLog scrollRangeToVisible:NSMakeRange(log.length - 1, 1)];
}

- (void)chatArrived:(BOOL)mine {
    if (_chatBar) [self showChat];
    else if (!mine) _dot.hidden = NO;
}

- (void)sendMessage {
    NSString *text = [_chatField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!_engine.chatAvailable || !text.length) return;
    if (text.length > _engine.chatLimit)   // do not cut an emoji in half
        text = [text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:_engine.chatLimit].location];
    [_engine sendChat:text];
    _chatField.text = @"";
}

- (void)layoutChat {
    if (!_chatBar) return;
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat w = MIN(area.size.width - 16, 500);
    _chatBar.frame = CGRectMake(CGRectGetMidX(area) - w / 2, area.origin.y + 6, w, 82);
    _chatLog.frame = CGRectMake(6, 4, w - 12, 40);   // two lines; scroll for older ones
    _chatField.frame = CGRectMake(8, 46, w - 100, 30);
    [_chatBar viewWithTag:1].frame = CGRectMake(w - 88, 46, 48, 30);
    [_chatBar viewWithTag:2].frame = CGRectMake(w - 38, 46, 32, 30);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self clampButton];
    [self layoutChat];
    if (!_panel) return;
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat w = 300, top = area.origin.y + 8;
    CGFloat y = _info.frame.origin.y;
    CGFloat textHeight = ceil([_info sizeThatFits:CGSizeMake(w - 24, CGFLOAT_MAX)].height);
    _info.frame = CGRectMake(12, y, w - 24, textHeight);
    _panel.contentSize = CGSizeMake(w, y + textHeight + 12);
    CGFloat room = MIN(CGRectGetMaxY(area), self.view.bounds.size.height - _keyboard) - top - 8;
    _panel.frame = CGRectMake(CGRectGetMidX(area) - w / 2, top, w, MIN(_panel.contentSize.height, room));
}

- (void)keyboard:(NSNotification *)n {
    CGRect frame = [self.view convertRect:[n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromView:nil];
    _keyboard = MAX(0, self.view.bounds.size.height - frame.origin.y);
    [self.view setNeedsLayout];
}

#pragma mark Menu

- (UILabel *)label:(NSString *)text y:(CGFloat)y {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 170, 31)];
    l.text = text;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:14];
    [_panel addSubview:l];
    return l;
}

- (void)togglePanel {
    if (_panel) {
        [self saveFields];
        [self.view endEditing:YES];
        [_panel removeFromSuperview];
        _panel = nil;
        _start = nil;
        _info = nil;
        _fields = nil;
        _offsetLabel = nil;
        [_appWindow makeKeyWindow];   // give the keyboard focus back to VLC
        return;
    }
    if (_chatBar) [self toggleChat];
    [self rememberAppWindow];

    _panel = [UIScrollView new];
    _panel.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.96];
    _panel.layer.cornerRadius = 12;
    _panel.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self.view addSubview:_panel];
    _fields = [NSMutableDictionary dictionary];
    CGFloat w = 300, y = 8;

    [self label:[@"VLCSync " stringByAppendingString:kVersion] y:y];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(w - 72, y, 64, 30);
    [close setTitle:@"Close" forState:UIControlStateNormal];
    [close addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:close];
    UIButton *link = [UIButton buttonWithType:UIButtonTypeSystem];
    link.frame = CGRectMake(w - 142, y, 66, 30);
    [link setTitle:@"GitHub" forState:UIControlStateNormal];
    [link addTarget:self action:@selector(openProject) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:link];
    y += 38;

    NSArray *fields = @[@[@"server", @"Server", @"syncplay.pl:8997"], @[@"room", @"Room", @"room name"],
                        @[@"name", @"Name", @"your name"], @[@"password", @"Password", @"server password (optional)"]];
    for (NSArray<NSString *> *f in fields) {
        [self label:f[1] y:y];
        UITextField *t = [[UITextField alloc] initWithFrame:CGRectMake(90, y, w - 102, 31)];
        t.borderStyle = UITextBorderStyleRoundedRect;
        t.autocapitalizationType = UITextAutocapitalizationTypeNone;
        t.autocorrectionType = UITextAutocorrectionTypeNo;
        t.returnKeyType = UIReturnKeyDone;
        t.delegate = self;
        t.font = [UIFont systemFontOfSize:14];
        if ([f[0] isEqualToString:@"password"]) {
            t.secureTextEntry = YES;
            t.placeholder = Setting(@"password", nil) ? @"•••••• (saved)" : f[2];
        } else {
            t.placeholder = f[2];
            t.text = Setting(f[0], [f[0] isEqualToString:@"server"] ? f[2] : @"");
        }
        _fields[f[0]] = t;
        [_panel addSubview:t];
        y += 38;
    }

    UIButton *forget = [UIButton buttonWithType:UIButtonTypeSystem];
    forget.frame = CGRectMake(90, y, w - 102, 28);
    [forget setTitle:@"Forget password" forState:UIControlStateNormal];
    [forget addTarget:self action:@selector(forget) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:forget];
    y += 34;

    NSArray *switches = @[@[@"tls", @"Require TLS (encryption)"], @[@"ready", @"I am ready"],
                          @[@"slow", @"Slow down to stay in sync"]];
    for (NSUInteger i = 0; i < switches.count; i++, y += 38) {
        [self label:switches[i][1] y:y].frame = CGRectMake(12, y, w - 80, 31);
        UISwitch *s = [[UISwitch alloc] initWithFrame:CGRectMake(w - 63, y, 51, 31)];
        s.on = Flag(switches[i][0]);
        s.accessibilityIdentifier = switches[i][0];
        [s addTarget:self action:@selector(switched:) forControlEvents:UIControlEventValueChanged];
        [_panel addSubview:s];
    }

    _offsetLabel = [self label:@"" y:y];
    UIStepper *stepper = [[UIStepper alloc] initWithFrame:CGRectMake(w - 106, y, 94, 32)];
    stepper.minimumValue = -10;
    stepper.maximumValue = 10;
    stepper.stepValue = 0.25;
    stepper.value = Offset();
    [stepper addTarget:self action:@selector(offsetStepped:) forControlEvents:UIControlEventValueChanged];
    [_panel addSubview:stepper];
    [self showOffset];
    y += 34;
    UILabel *hint = [self label:@"+ plays this phone further ahead" y:y];
    hint.frame = CGRectMake(12, y, w - 24, 18);
    hint.font = [UIFont systemFontOfSize:11];
    hint.textColor = UIColor.lightGrayColor;
    y += 26;

    _start = [UIButton buttonWithType:UIButtonTypeSystem];
    _start.frame = CGRectMake(12, y, w - 24, 38);
    _start.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    _start.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1];
    _start.layer.cornerRadius = 8;
    [_start addTarget:self action:@selector(startStop) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:_start];
    y += 46;

    UIButton *keep = [UIButton buttonWithType:UIButtonTypeSystem];
    keep.frame = CGRectMake(12, y, w - 24, 30);
    [keep setTitle:@"Save this server" forState:UIControlStateNormal];
    [keep addTarget:self action:@selector(saveProfile) forControlEvents:UIControlEventTouchUpInside];
    [_panel addSubview:keep];
    y += 34;

    NSArray<NSDictionary *> *profiles = [self profiles];
    for (NSUInteger i = 0; i < profiles.count; i++, y += 36) {
        NSDictionary *profile = profiles[i];
        UIButton *use = [UIButton buttonWithType:UIButtonTypeSystem];
        use.frame = CGRectMake(12, y, w - 64, 32);
        use.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
        use.layer.cornerRadius = 6;
        use.titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        use.tag = i;
        [use setTitle:[NSString stringWithFormat:@"%@ @ %@%@", Str(profile[@"room"]), Str(profile[@"server"]),
                       profile[@"password"] ? @" 🔒" : @""] forState:UIControlStateNormal];
        [use addTarget:self action:@selector(useProfile:) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:use];
        UIButton *remove = [UIButton buttonWithType:UIButtonTypeSystem];
        remove.frame = CGRectMake(w - 46, y, 34, 32);
        remove.tag = i;
        [remove setTitle:@"✕" forState:UIControlStateNormal];
        [remove addTarget:self action:@selector(removeProfile:) forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:remove];
    }

    _info = [self label:@"" y:y];
    _info.numberOfLines = 0;
    [self refresh];
}

#pragma mark Saved servers

- (NSArray<NSDictionary *> *)profiles {
    NSMutableArray *list = [NSMutableArray array];
    for (id p in [Defaults() arrayForKey:@"VLCSync.profiles"])
        if (Str(Dict(p)[@"server"]) && Str(Dict(p)[@"room"])) [list addObject:p];
    return list;
}

- (void)rebuildPanel {
    CGPoint offset = _panel.contentOffset;
    [self togglePanel];
    [self togglePanel];
    [self.view layoutIfNeeded];
    _panel.contentOffset = offset;
}

- (void)saveProfile {
    [self saveFields];
    NSString *server = Setting(@"server", @"syncplay.pl:8997"), *room = Setting(@"room", nil);
    if (!room) { _info.text = @"Enter a room name first"; [self.view setNeedsLayout]; return; }
    NSMutableDictionary *profile = [@{@"server": server, @"room": room, @"name": Setting(@"name", @"")} mutableCopy];
    profile[@"password"] = Setting(@"password", nil);
    profile[@"tls"] = @(Flag(@"tls"));
    NSMutableArray *list = [[self profiles] mutableCopy];
    NSUInteger old = [list indexOfObjectPassingTest:^BOOL(NSDictionary *p, NSUInteger i, BOOL *stop) {
        return [p[@"server"] isEqual:server] && [p[@"room"] isEqual:room];
    }];
    if (old == NSNotFound) [list addObject:profile]; else list[old] = profile;
    Save(@"profiles", list);
    [self rebuildPanel];
}

- (void)useProfile:(UIButton *)b {
    NSArray<NSDictionary *> *list = [self profiles];
    if ((NSUInteger)b.tag >= list.count) return;
    NSDictionary *profile = list[b.tag];
    for (NSString *key in @[@"server", @"room", @"name"]) {
        _fields[key].text = Str(profile[key]);
        Save(key, Str(profile[key]));
    }
    Save(@"password", Str(profile[@"password"]));
    Save(@"tls", Num(profile[@"tls"]) ?: @YES);
    _fields[@"password"].text = @"";
    BOOL running = _engine.running;
    if (running) [_engine stop];
    [self rebuildPanel];
    if (running) [_engine start];
}

- (void)removeProfile:(UIButton *)b {
    [self saveFields];
    NSMutableArray *list = [[self profiles] mutableCopy];
    if ((NSUInteger)b.tag >= list.count) return;
    [list removeObjectAtIndex:b.tag];
    Save(@"profiles", list);
    [self rebuildPanel];
}

- (void)saveFields {
    for (NSString *key in @[@"server", @"room", @"name"])
        Save(key, [_fields[key].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]);
    if (_fields[@"password"].text.length) {
        Save(@"password", MD5(_fields[@"password"].text));
        _fields[@"password"].text = @"";
        _fields[@"password"].placeholder = @"•••••• (saved)";
    }
}

- (void)forget {
    Save(@"password", nil);
    _fields[@"password"].text = @"";
    _fields[@"password"].placeholder = @"server password (optional)";
}

- (void)showOffset {
    _offsetLabel.text = [NSString stringWithFormat:@"Time offset: %+.2f s", Offset()];
}

- (void)offsetStepped:(UIStepper *)stepper {
    Save(@"offset", @(stepper.value));
    [self showOffset];
    [_engine offsetChanged];
}

- (void)openProject {
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:kProjectURL] options:@{} completionHandler:nil];
}

- (void)switched:(UISwitch *)s {
    Save(s.accessibilityIdentifier, @(s.on));
    if ([s.accessibilityIdentifier isEqualToString:@"ready"]) [_engine sendReady:s.on];
}

- (void)startStop {
    [self saveFields];
    [self.view endEditing:YES];
    if (_engine.running) [_engine stop]; else [_engine start];
    [self refresh];
}

- (BOOL)textFieldShouldReturn:(UITextField *)field {
    if (field == _chatField && field.text.length) {
        [self sendMessage];   // keep the keyboard open for the next message
        return NO;
    }
    [field resignFirstResponder];
    return YES;
}

#pragma mark Follow VLC's orientation and status bar

- (UIViewController *)appController {
    UIWindow *app = _appWindow;
    for (UIWindow *w in self.view.window.windowScene.windows)
        if (w.isKeyWindow && ![w isKindOfClass:VSWindow.class]) app = w;
    UIViewController *c = app.rootViewController;
    while (c.presentedViewController && !c.presentedViewController.isBeingDismissed) c = c.presentedViewController;
    return c;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIViewController *c = [self appController];
    return c ? c.supportedInterfaceOrientations : UIInterfaceOrientationMaskAll;
}
- (BOOL)prefersStatusBarHidden {
    UIViewController *c = [self appController];
    while (c.childViewControllerForStatusBarHidden) c = c.childViewControllerForStatusBarHidden;
    return c.prefersStatusBarHidden;
}
- (UIStatusBarStyle)preferredStatusBarStyle {
    UIViewController *c = [self appController];
    while (c.childViewControllerForStatusBarStyle) c = c.childViewControllerForStatusBarStyle;
    return c ? c.preferredStatusBarStyle : UIStatusBarStyleDefault;
}
@end

static VSWindow *gWindow;

static void ShowOverlay(void) {
    if (gWindow) return;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        gWindow = [[VSWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
        gWindow.windowLevel = UIWindowLevelAlert - 3;
        gWindow.rootViewController = [VSController new];
        gWindow.hidden = NO;
        return;
    }
}

__attribute__((constructor)) static void VLCSyncInit(void) {
    @autoreleasepool {
        if ([NSBundle.mainBundle.bundlePath hasSuffix:@".appex"]) return;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { ShowOverlay(); }];
        dispatch_async(dispatch_get_main_queue(), ^{ ShowOverlay(); });
    }
}
