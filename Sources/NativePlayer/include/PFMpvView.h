#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface PFMpvView : NSOpenGLView
@property (nonatomic, copy, nullable) void (^stateDidChange)(void);
@property (nonatomic, readonly) BOOL playerReady;
@property (nonatomic, readonly) BOOL playing;
@property (nonatomic, readonly) BOOL mediaOpened;
@property (nonatomic, readonly) BOOL firstFrame;
@property (nonatomic, readonly) BOOL audioStarted;
@property (nonatomic, readonly, copy, nullable) NSString *audiobookDescription;
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *chapters;
@property (nonatomic) BOOL audioOnly;
@property (nonatomic, readonly) BOOL paused;
@property (nonatomic, readonly) BOOL buffering;
@property (nonatomic, readonly) BOOL seeking;
@property (nonatomic, readonly) BOOL idle;
@property (nonatomic, readonly) BOOL endedNormally;
@property (nonatomic, readonly) double positionSeconds;
@property (nonatomic, readonly) double durationSeconds;
@property (nonatomic, readonly) NSInteger volume;
@property (nonatomic, readonly, copy) NSString *activeAudioOutput;
@property (nonatomic, readonly, copy) NSString *inputAudioChannels;
@property (nonatomic, readonly, copy) NSString *outputAudioChannels;
@property (nonatomic, readonly, copy) NSString *videoDecoder;
@property (nonatomic, readonly, copy) NSString *videoFormat;
@property (nonatomic, readonly, copy) NSString *hardwareDecoder;
@property (nonatomic, readonly) NSInteger droppedFrames;
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *audioTracks;
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *subtitleTracks;
@property (nonatomic, readonly, copy) NSString *lastError;
@property (nonatomic, readonly, copy) NSString *subtitleError;

#if PAKFLIX_GATEWAY_TEST
- (void)installSyntheticHeader:(NSString *)header;
#endif
- (void)configureGatewayMedia:(NSString *)demuxer;
- (NSDictionary<NSString *, id> *)mediaSecurityDiagnostics;
- (void)loadURL:(NSString *)url startSeconds:(double)seconds audioOutput:(NSString *)audioOutput;
- (void)setAudioOutputAndReload:(NSString *)audioOutput;
- (void)togglePause;
- (void)seekTo:(double)seconds;
- (void)seekBy:(double)seconds;
- (void)setPlayerVolume:(NSInteger)volume;
- (void)setPlaybackSpeed:(double)speed;
- (void)selectAudioTrack:(NSInteger)trackID;
- (void)selectSubtitleTrack:(NSInteger)trackID;
- (void)selectAudioSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal;
- (void)selectSubtitleSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal;
- (BOOL)trySelectSubtitleSourceIndex:(NSInteger)sourceIndex ordinal:(NSInteger)ordinal preferOrdinal:(BOOL)preferOrdinal;
- (void)addExternalSubtitle:(NSString *)url;
- (void)stopPlayback;
@end

NS_ASSUME_NONNULL_END
