#include <string.h>
#import "PFMpvView.h"
#import "PFMediaSecurity.h"
#import <mpv/client.h>
#import <mpv/render.h>
#import <mpv/render_gl.h>
#import <OpenGL/gl3.h>
#import <dlfcn.h>

static void *getGLProc(void *context, const char *name) {
    (void)context;
    return dlsym(RTLD_DEFAULT, name);
}

@interface PFMpvView () {
    mpv_handle *_mpv;
    mpv_render_context *_renderer;
    NSTimer *_pollTimer;
    NSString *_loadedURL;
    NSString *_audioChoice;
    NSString *_secureFormat;
    double _pendingStart;
    BOOL _playing;
    BOOL _mediaOpened;
    BOOL _firstFrame;
    BOOL _audioStarted;
    BOOL _buffering;
    BOOL _endedNormally;
    NSString *_lastError;
    NSString *_subtitleError;
}
@end

@implementation PFMpvView

- (instancetype)initWithFrame:(NSRect)frameRect {
    NSOpenGLPixelFormatAttribute attrs[] = {
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion3_2Core,
        NSOpenGLPFAColorSize, 24,
        NSOpenGLPFAAlphaSize, 8,
        NSOpenGLPFADoubleBuffer,
        NSOpenGLPFAAccelerated,
        0
    };
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs];
    self = [super initWithFrame:frameRect pixelFormat:format];
    if (self) {
        self.wantsBestResolutionOpenGLSurface = YES;
        _audioChoice = @"Automatic";
        _lastError = @"";
    }
    return self;
}

- (void)prepareOpenGL {
    [super prepareOpenGL];
    GLint swap = 1;
    [self.openGLContext setValues:&swap forParameter:NSOpenGLCPSwapInterval];
    [self createPlayer];
}

- (BOOL)isOpaque { return YES; }
- (BOOL)playerReady { return _mpv != NULL && _renderer != NULL; }
- (BOOL)playing { return _playing; }
- (BOOL)mediaOpened { return _mediaOpened; }
- (BOOL)firstFrame { return _firstFrame; }
- (BOOL)audioStarted { return _audioStarted; }
- (BOOL)buffering { return _buffering; }
- (BOOL)endedNormally { return _endedNormally; }
- (NSString *)subtitleError { return _subtitleError ?: @""; }
- (NSString *)lastError { return _lastError ?: @""; }

- (void)createPlayer {
    if (_mpv) return;
    _lastError = @"";
    _mpv = mpv_create();
    if (!_mpv) { _lastError = @"Could not create libmpv"; [self notifyState]; return; }
    if (_secureFormat && !PFConfigureSecureMedia(_mpv)) {
        _lastError = @"Secure media restrictions could not be enabled";
        mpv_terminate_destroy(_mpv); _mpv = NULL; [self notifyState]; return;
    }
    mpv_set_option_string(_mpv, "vo", "libmpv");
    mpv_set_option_string(_mpv, "hwdec", "auto-safe");
    mpv_set_option_string(_mpv, "network-timeout", "60");
    // libmpv defaults certificate verification off. Fail closed if the installed
    // backend cannot enable it; never inherit that unsafe default for HTTPS.
    if (mpv_set_option_string(_mpv, "tls-verify", "yes") < 0) {
        _lastError = @"Secure media certificate verification could not be enabled";
        mpv_terminate_destroy(_mpv); _mpv = NULL; [self notifyState]; return;
    }
    mpv_set_option_string(_mpv, "ao", [_audioChoice isEqualToString:@"CoreAudio"] ? "coreaudio" : [_audioChoice isEqualToString:@"AVFoundation"] ? "avfoundation" : "avfoundation,coreaudio");
    mpv_set_option_string(_mpv, "audio-channels", "auto-safe");
    mpv_set_option_string(_mpv, "audio-fallback-to-null", "no");
    mpv_set_option_string(_mpv, "osd-level", "0");
    mpv_set_option_string(_mpv, "input-default-bindings", "no");
    mpv_set_option_string(_mpv, "input-vo-keyboard", "no");
    int result = mpv_initialize(_mpv);
    if (result < 0) {
        _lastError = [NSString stringWithUTF8String:mpv_error_string(result)];
        mpv_terminate_destroy(_mpv); _mpv = NULL; [self notifyState]; return;
    }
    [self.openGLContext makeCurrentContext];
    mpv_opengl_init_params glParams = {getGLProc, NULL};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &glParams},
        {MPV_RENDER_PARAM_INVALID, NULL}
    };
    result = mpv_render_context_create(&_renderer, _mpv, params);
    if (result < 0) {
        _lastError = [NSString stringWithUTF8String:mpv_error_string(result)];
        mpv_terminate_destroy(_mpv); _mpv = NULL; [self notifyState]; return;
    }
    __weak PFMpvView *weakSelf = self;
    mpv_render_context_set_update_callback(_renderer, renderUpdate, (__bridge void *)self);
    _pollTimer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
        [weakSelf pollPlayer];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_pollTimer forMode:NSRunLoopCommonModes];
    [self notifyState];
}

static void renderUpdate(void *context) {
    __weak PFMpvView *weakView = (__bridge PFMpvView *)context;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakView setNeedsDisplay:YES];
    });
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [self.openGLContext makeCurrentContext];
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    glClearColor(0, 0, 0, 1); glClear(GL_COLOR_BUFFER_BIT);
    if (_renderer && size.width > 0 && size.height > 0) {
        uint64_t updates = mpv_render_context_update(_renderer);
        mpv_opengl_fbo fbo = {0, (int)size.width, (int)size.height, 0};
        int flip = 1;
        mpv_render_param params[] = {
            {MPV_RENDER_PARAM_OPENGL_FBO, &fbo},
            {MPV_RENDER_PARAM_FLIP_Y, &flip},
            {MPV_RENDER_PARAM_INVALID, NULL}
        };
        mpv_render_context_render(_renderer, params);
        if ((updates & MPV_RENDER_UPDATE_FRAME) && _mediaOpened && !_firstFrame) {
            _firstFrame = YES;
            [self notifyState];
        }
    }
    [self.openGLContext flushBuffer];
    if (_renderer) mpv_render_context_report_swap(_renderer);
}

- (void)reshape { [super reshape]; [self setNeedsDisplay:YES]; }

- (void)pollPlayer {
    if (!_mpv) return;
    mpv_event *event;
    while ((event = mpv_wait_event(_mpv, 0))->event_id != MPV_EVENT_NONE) {
        if (event->event_id == MPV_EVENT_FILE_LOADED) _mediaOpened = YES;
        if (event->event_id == MPV_EVENT_FILE_LOADED && _pendingStart > 0) {
            [self seekTo:_pendingStart]; _pendingStart = 0;
        }
        if (event->event_id == MPV_EVENT_PLAYBACK_RESTART && _mediaOpened
            && self.activeAudioOutput.length && !self.seeking) _audioStarted = YES;
        if (event->event_id == MPV_EVENT_START_FILE) {
            _buffering = YES; _endedNormally = NO;
        } else if (event->event_id == MPV_EVENT_FILE_LOADED || event->event_id == MPV_EVENT_PLAYBACK_RESTART) {
            _buffering = NO; _playing = YES;
        } else if (event->event_id == MPV_EVENT_END_FILE) {
            _playing = NO; _buffering = NO;
            mpv_event_end_file *end = event->data;
            _endedNormally = end && end->reason == MPV_END_FILE_REASON_EOF;
            if (end && end->reason == MPV_END_FILE_REASON_ERROR) {
                _lastError = [NSString stringWithUTF8String:mpv_error_string(end->error)];
            }
        }
    }
    // Reconcile current properties after draining events. FILE_LOADED with a
    // resume seek must not bypass playing state; old event ordering is not the
    // authority for transport intent or power ownership.
    _buffering = [[self property:"paused-for-cache"] isEqualToString:@"yes"] || self.seeking;
    _playing = _mediaOpened && !self.idle && !self.paused && !_endedNormally && !_lastError.length;
    [self notifyState];
}

- (void)notifyState { if (self.stateDidChange) self.stateDidChange(); }

- (NSString *)property:(const char *)name {
    if (!_mpv) return @"";
    char *value = mpv_get_property_string(_mpv, name);
    if (!value) return @"";
    NSString *result = [NSString stringWithUTF8String:value] ?: @"";
    mpv_free(value);
    return result;
}

- (double)number:(const char *)name {
    if (!_mpv) return 0;
    double value = 0;
    return mpv_get_property(_mpv, name, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : 0;
}

- (NSArray<NSDictionary<NSString *, id> *> *)chapters {
    NSInteger count = MIN(2000, (NSInteger)[self number:"chapter-list/count"]);
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:MAX(0, count)];
    for (NSInteger i = 0; i < count; i++) {
        NSString *prefix = [NSString stringWithFormat:@"chapter-list/%ld", (long)i];
        double time = [self number:[prefix stringByAppendingString:@"/time"].UTF8String];
        NSString *title = [self property:[prefix stringByAppendingString:@"/title"].UTF8String];
        [result addObject:@{@"time": @(time), @"title": title}];
    }
    return result;
}

- (NSString *)audiobookDescription {
    for (NSString *key in @[@"description", @"synopsis", @"comment"]) {
        NSString *value = [self property:[@"metadata/by-key/" stringByAppendingString:key].UTF8String];
        if (value.length) return [value substringToIndex:MIN(value.length, 12000)];
    }
    return nil;
}

- (double)positionSeconds { return [self number:"time-pos"]; }
- (double)durationSeconds { return [self number:"duration"]; }
- (BOOL)seeking { return [[self property:"seeking"] isEqualToString:@"yes"]; }
- (BOOL)idle { return [[self property:"idle-active"] isEqualToString:@"yes"]; }
- (BOOL)paused { return [[self property:"pause"] isEqualToString:@"yes"]; }
- (NSInteger)volume { return (NSInteger)round([self number:"volume"]); }
- (NSString *)activeAudioOutput { return [self property:"current-ao"]; }
- (NSString *)inputAudioChannels { return [self property:"audio-params/channels"]; }
- (NSString *)outputAudioChannels { return [self property:"audio-out-params/channels"]; }
- (NSString *)videoDecoder { return [self property:"video-codec"]; }
- (NSString *)videoFormat { return [self property:"video-params/pixelformat"]; }
- (NSString *)hardwareDecoder { return [self property:"hwdec-current"]; }
- (NSInteger)droppedFrames { return (NSInteger)[self number:"frame-drop-count"] + (NSInteger)[self number:"decoder-frame-drop-count"]; }

- (NSArray<NSDictionary<NSString *, id> *> *)tracksOfType:(NSString *)type {
    if (!_mpv) return @[];
    mpv_node node;
    if (mpv_get_property(_mpv, "track-list", MPV_FORMAT_NODE, &node) < 0) return @[];
    NSMutableArray *result = [NSMutableArray array];
    if (node.format == MPV_FORMAT_NODE_ARRAY) {
        for (int i = 0; i < node.u.list->num; i++) {
            mpv_node item = node.u.list->values[i];
            if (item.format != MPV_FORMAT_NODE_MAP) continue;
            NSMutableDictionary *entry = [NSMutableDictionary dictionary];
            for (int j = 0; j < item.u.list->num; j++) {
                NSString *key = [NSString stringWithUTF8String:item.u.list->keys[j]];
                mpv_node value = item.u.list->values[j];
                if (value.format == MPV_FORMAT_STRING) entry[key] = [NSString stringWithUTF8String:value.u.string];
                else if (value.format == MPV_FORMAT_INT64) entry[key] = @(value.u.int64);
                else if (value.format == MPV_FORMAT_FLAG) entry[key] = @(value.u.flag);
            }
            if ([entry[@"type"] isEqual:type]) [result addObject:entry];
        }
    }
    mpv_free_node_contents(&node);
    return result;
}
- (NSArray *)audioTracks { return [self tracksOfType:@"audio"]; }
- (NSArray *)subtitleTracks { return [self tracksOfType:@"sub"]; }

#if PAKFLIX_GATEWAY_TEST
- (void)installSyntheticHeader:(NSString *)header { if (_mpv) mpv_set_property_string(_mpv,"http-header-fields",header.UTF8String); }
#endif
- (void)configureGatewayMedia:(NSString *)demuxer { _secureFormat = [demuxer copy]; }
- (NSDictionary *)mediaSecurityDiagnostics {
    return @{@"secure":@(_secureFormat != nil), @"headersEmpty":@([self property:"http-header-fields"].length == 0),
        @"pathIsGateway":@(PFIsGatewayURL(_loadedURL ?: @"")), @"demuxer":_secureFormat ?: @"existing"};
}

- (void)loadURL:(NSString *)url startSeconds:(double)seconds audioOutput:(NSString *)audioOutput {
    if (_secureFormat && !PFIsGatewayURL(url)) { _lastError = @"Media delivery was rejected"; [self notifyState]; return; }
    if (_mpv && ![_audioChoice isEqualToString:audioOutput]) [self stopAndDestroy];
    _audioChoice = [audioOutput copy];
    if (!_mpv) [self createPlayer];
    if (!_mpv) return;
    if (_secureFormat && !PFResetSecureMedia(_mpv, _secureFormat)) {
        _lastError = @"Secure media state could not be reset"; [self notifyState]; return;
    }
    // mpv retains pause across stop/loadfile. A fresh authorized playback
    // attempt must not inherit the previous session's paused transport state.
    if (_secureFormat && mpv_set_property_string(_mpv, "pause", "no") < 0) {
        _lastError = @"Playback state could not be reset"; [self notifyState]; return;
    }
    if (mpv_set_property_string(_mpv, "vid", self.audioOnly ? "no" : "auto") < 0) {
        _lastError = @"Media track selection could not be set"; [self notifyState]; return;
    }
    _audioStarted = NO;
    _loadedURL = [url copy]; _pendingStart = seconds; _lastError = @""; _subtitleError = @"";
    _playing = NO; _mediaOpened = NO; _firstFrame = NO; _buffering = YES; _endedNormally = NO; [self notifyState];
    const char *args[] = {"loadfile", url.UTF8String, "replace", NULL};
    int result = mpv_command(_mpv, args);
    if (result < 0) { _lastError = [NSString stringWithUTF8String:mpv_error_string(result)]; [self notifyState]; }
}

- (void)setAudioOutputAndReload:(NSString *)audioOutput {
    if ([_audioChoice isEqualToString:audioOutput]) return;
    NSString *url = _loadedURL; double position = self.positionSeconds;
    [self stopAndDestroy]; _audioChoice = [audioOutput copy];
    [self createPlayer];
    if (url.length) [self loadURL:url startSeconds:position audioOutput:audioOutput];
}

- (void)togglePause { if (_mpv) mpv_set_property_string(_mpv, "pause", self.paused ? "no" : "yes"); }
- (void)seekTo:(double)seconds {
    if (!_mpv) return;
    NSString *value = [NSString stringWithFormat:@"%.3f", MAX(0, seconds)];
    const char *args[] = {"seek", value.UTF8String, "absolute", NULL}; mpv_command(_mpv, args);
}
- (void)seekBy:(double)seconds { [self seekTo:self.positionSeconds + seconds]; }
- (void)setPlayerVolume:(NSInteger)volume {
    if (!_mpv) return;
    NSString *value = [NSString stringWithFormat:@"%ld", (long)MAX(0, MIN(100, volume))];
    mpv_set_property_string(_mpv, "volume", value.UTF8String);
}
- (void)setPlaybackSpeed:(double)speed {
    if (!_mpv) return;
    NSString *value = [NSString stringWithFormat:@"%.2f", speed];
    mpv_set_property_string(_mpv, "speed", value.UTF8String);
}
- (void)selectAudioTrack:(NSInteger)trackID {
    if (!_mpv) return;
    NSString *value = [NSString stringWithFormat:@"%ld", (long)trackID];
    mpv_set_property_string(_mpv, "aid", value.UTF8String);
}
- (void)selectSubtitleTrack:(NSInteger)trackID {
    if (!_mpv) return;
    NSString *value = trackID < 0 ? @"no" : [NSString stringWithFormat:@"%ld", (long)trackID];
    _subtitleError = @"";
    int result = mpv_set_property_string(_mpv, "sid", value.UTF8String);
    if (result < 0) _subtitleError = [@"Native subtitle selection failed: " stringByAppendingString:[NSString stringWithUTF8String:mpv_error_string(result)]];
    [self notifyState];
}
- (void)selectSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)sourceOrdinal type:(NSString *)type property:(const char *)property {
    NSArray *tracks = [self tracksOfType:type];
    NSDictionary *selected = nil;
    for (NSDictionary *track in tracks) {
        NSNumber *index = track[@"ff-index"];
        if (index && index.integerValue == sourceIndex) { selected = track; break; }
    }
    if (!selected && sourceOrdinal >= 0 && sourceOrdinal < tracks.count) selected = tracks[(NSUInteger)sourceOrdinal];
    NSNumber *trackID = selected[@"id"];
    int result = trackID ? mpv_set_property_string(_mpv, property, trackID.stringValue.UTF8String) : MPV_ERROR_PROPERTY_UNAVAILABLE;
    if (strcmp(property, "sid") == 0) { _subtitleError = result < 0 ? [NSString stringWithUTF8String:mpv_error_string(result)] : @""; [self notifyState]; }
}
- (void)selectAudioSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal {
    [self selectSourceIndex:sourceIndex ordinal:ordinal type:@"audio" property:"aid"];
}
- (void)selectSubtitleSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal {
    [self trySelectSubtitleSourceIndex:sourceIndex ordinal:ordinal preferOrdinal:NO];
}
- (BOOL)trySelectSubtitleSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal preferOrdinal:(BOOL)preferOrdinal {
    if (!_mpv) return NO;
    NSArray *tracks = [self tracksOfType:@"sub"];
    NSDictionary *selected = nil;
    if (!preferOrdinal) {
        for (NSDictionary *track in tracks) {
            NSNumber *index = track[@"ff-index"];
            if (index && index.integerValue == sourceIndex) { selected = track; break; }
        }
    }
    if (!selected && ordinal >= 0 && ordinal < tracks.count) selected = tracks[(NSUInteger)ordinal];
    NSNumber *trackID = selected[@"id"];
    _subtitleError = @"";
    if (!trackID) return NO; // Discovery pending/absent, not a failed sid call.
    [self selectSubtitleTrack:trackID.integerValue];
    return !_subtitleError.length;
}
- (void)addExternalSubtitle:(NSString *)url {
    if (!_mpv) return;
    if (_secureFormat && ![[NSURL URLWithString:url] isFileURL]) { _subtitleError = @"A local session subtitle is required"; [self notifyState]; return; }
    _subtitleError = @"";
    if (_secureFormat) {
        NSString *ext=[[[NSURL URLWithString:url] pathExtension] lowercaseString];
        NSString *format=[ext isEqual:@"ass"] || [ext isEqual:@"ssa"] ? @"ass" : [ext isEqual:@"vtt"] ? @"webvtt" : @"srt";
        if (mpv_set_property_string(_mpv,"access-references","no") < 0 || mpv_set_property_string(_mpv,"demuxer-lavf-format",format.UTF8String) < 0) {
            _subtitleError=@"Secure subtitle preparation failed";[self notifyState];return;
        }
    }
    const char *args[] = {"sub-add", url.UTF8String, "select", NULL};
    int result = mpv_command(_mpv, args);
    if (_secureFormat && !PFResetSecureMedia(_mpv,_secureFormat)) result=MPV_ERROR_OPTION_ERROR;
    if (result < 0) { _subtitleError = [@"Local subtitle attachment failed: " stringByAppendingString:[NSString stringWithUTF8String:mpv_error_string(result)]]; [self notifyState]; }
}
- (void)stopPlayback {
    if (_mpv) { const char *args[] = {"stop", NULL}; mpv_command(_mpv, args); }
    _loadedURL = nil; _playing = NO; _mediaOpened = NO; _firstFrame = NO; _audioStarted = NO; _endedNormally = NO; [self notifyState];
}

- (void)stopAndDestroy {
    [_pollTimer invalidate]; _pollTimer = nil;
    if (_renderer) {
        mpv_render_context_set_update_callback(_renderer, NULL, NULL);
        [self.openGLContext makeCurrentContext];
        mpv_render_context_free(_renderer); _renderer = NULL;
    }
    if (_mpv) { mpv_terminate_destroy(_mpv); _mpv = NULL; }
    _playing = NO;
}

- (void)dealloc { [self stopAndDestroy]; }
@end
