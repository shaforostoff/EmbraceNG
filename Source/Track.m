// (c) 2014-2024 Ricci Adams
// MIT License (or) 1-clause BSD License

#import "Track.h"
#import "MusicAppManager.h"
#import "TrackKeys.h"
#import "AppDelegate.h"
#import "ScriptsManager.h"
#import "WorkerService.h"
#import "HugError.h"
#import "Preferences.h"

#import <AVFoundation/AVFoundation.h>

#include <os/lock.h>

NSString * const TrackDidModifyTitleNotificationName       = @"TrackDidModifyTitleNotificationName";
NSString * const TrackDidModifyExternalURLNotificationName = @"TrackDidModifyExternalURLNotificationName";
NSString * const TrackDidModifyDurationNotificationName    = @"TrackDidModifyDurationNotificationName";

#define DUMP_UNKNOWN_TAGS 0

// Whether a measured tempo, rhythm and key survive a relaunch.
//
// Off, which means every track is analysed once per launch rather than once
// ever.  The measurement rides a decode the worker performs anyway, so what
// this costs is the decode: a set list that was already scanned is scanned
// again in the background at startup, and a large one will have that running
// for a while after launch.
//
// It is off because a measurement is a guess about the file and a state file is
// not the file.  Keeping one means a bad reading is kept too -- a side the
// classifier got wrong stays wrong for as long as that track is in the set
// list, and there is nowhere in the interface to clear it.  Re-measuring each
// launch means a fix to the analysis reaches every track by being installed,
// with nothing to invalidate.  Turn it on when the analysis is settled and the
// startup cost is the thing that matters.
//
// Overridable from the build, so a scheme can flip it without touching this:
//     GCC_PREPROCESSOR_DEFINITIONS = $(inherited) PERSIST_DETECTED_BPM_AND_RHYTHM=1
//
#ifndef PERSIST_DETECTED_BPM_AND_RHYTHM
#define PERSIST_DETECTED_BPM_AND_RHYTHM 0
#endif

static NSString * const sLabelKey             = @"trackLabel";
static NSString * const sStopsAfterPlayingKey = @"stopsAfterPlaying";
static NSString * const sIgnoresAutoGapKey    = @"ignoresAutoGap";
static NSString * const sStatusKey            = @"trackStatus";
static NSString * const sPlayedTimeKey        = @"playedTime";


@interface Track ()
@property (nonatomic) NSUUID *UUID;
@property (nonatomic) NSString *title;
@property (nonatomic) NSString *artist;
@property (nonatomic) NSString *grouping;
@property (nonatomic) NSString *comments;
@property (nonatomic) NSInteger beatsPerMinute;
@property (nonatomic) double detectedBeatsPerMinute;
@property (nonatomic) NSString *detectedRhythm;
@property (nonatomic) NSString *detectedKey;
@property (nonatomic) NSTimeInterval startTime;
@property (nonatomic) NSTimeInterval stopTime;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) Tonality tonality;
@property (nonatomic) double trackLoudness;
@property (nonatomic) double trackPeak;
@property (nonatomic) NSData *overviewData;
@property (nonatomic) double  overviewRate;
@property (nonatomic) NSInteger databaseID;
@property (nonatomic) NSInteger energyLevel;
@property (nonatomic) NSString *genre;
@property (nonatomic) NSString *initialKey;

@property (atomic, getter=isCancelled) BOOL cancelled;
@end


@implementation Track {
    NSData         *_bookmark;
    TrackAnalyzer  *_trackAnalyzer;
    NSTimeInterval  _silenceAtStart;
    NSTimeInterval  _silenceAtEnd;

    NSTimeInterval  _startTimeInterval;

    NSMutableArray *_dirtyKeys;
    BOOL            _dirty;
    BOOL            _cleared;
    BOOL            _priorityAnalysisRequested;

    // What has already been asked of the worker for this track, so that the
    // same scan is not requested twice.  The worker keeps the same pair of
    // facts and would refuse a repeat anyway; this is here so the common case
    // -- a preference change arriving at a set list where every track is
    // already measured -- costs nothing at all rather than one XPC round trip
    // per track.
    BOOL            _analysisRequested;
    BOOL            _analysisMeasuresTempo;
}

@dynamic playDuration, silenceAtStart, silenceAtEnd, tonality;
@dynamic effectiveBeatsPerMinute, beatsPerMinuteWasMeasured, danceRhythm;
@dynamic effectiveInitialKey, effectiveTonality, initialKeyWasMeasured;


// Both of these are asked for once per track -- on the way in at launch, and
// again on every state save -- and each answer used to cost a walk through
// NSSearchPathForDirectoriesInDomains, a bundle infoDictionary lookup, a
// createDirectoryAtPath: and a fileExistsAtPath: before it produced a URL that
// never changes.  Measured, resolving it each time is 75us against 40us with
// the directory already in hand, so a 300 track set list spent about 10ms of
// its launch re-deriving the same two paths.
//
// The cache is dropped by +clearPersistedState, which is the one thing in the
// app that removes these directories out from under it.  Without that the next
// save would write into a directory that is no longer there, and
// -writeToURL:atomically: reports that by returning NO to a caller that does
// not look.

// Locked, because the two are not reached from the same thread: the state
// directory is main-thread work, the internal one is asked for on
// Track.resolve-bookmark, and +clearPersistedState invalidates both from the
// main thread.  Uncontended os_unfair_lock is a fraction of the 35us this is
// saving, and the unlocked version would be a data race the old code -- which
// shared nothing between calls -- did not have.

static os_unfair_lock sDirectoryLock       = OS_UNFAIR_LOCK_INIT;
static NSURL         *sStateDirectoryURL    = nil;
static NSURL         *sInternalDirectoryURL = nil;

static NSURL *sFindOrCreateSubdirectory(NSString *name)
{
    NSFileManager *manager = [NSFileManager defaultManager];

    NSString *path = [GetApplicationSupportDirectory() stringByAppendingPathComponent:name];
    NSURL *result = [NSURL fileURLWithPath:path];

    if (![manager fileExistsAtPath:path]) {
        NSError *error = nil;
        [manager createDirectoryAtURL:result withIntermediateDirectories:YES attributes:nil error:&error];
    }

    return result;
}

static NSURL *sGetCachedSubdirectory(NSURL * __strong *slot, NSString *name)
{
    os_unfair_lock_lock(&sDirectoryLock);

    if (!*slot) *slot = sFindOrCreateSubdirectory(name);
    NSURL *result = *slot;

    os_unfair_lock_unlock(&sDirectoryLock);

    return result;
}

static NSURL *sGetStateDirectoryURL()
{
    return sGetCachedSubdirectory(&sStateDirectoryURL, @"Tracks");
}


static NSURL *sGetStateURLForUUID(NSUUID *UUID)
{
    if (!UUID) return nil;
    
    NSURL *result = [sGetStateDirectoryURL() URLByAppendingPathComponent:[UUID UUIDString]];
    result = [result URLByAppendingPathExtension:@"plist"];

    return result;
}


static NSURL *sGetInternalDirectoryURL()
{
    return sGetCachedSubdirectory(&sInternalDirectoryURL, @"Files");
}


static NSURL *sGetInternalURLForUUID(NSUUID *UUID, NSString *extension)
{
    if (!UUID) return nil;
    
    NSURL *result = [sGetInternalDirectoryURL() URLByAppendingPathComponent:[UUID UUIDString]];

    if (extension) {
        result = [result URLByAppendingPathExtension:extension];
    }

    return result;
}


// Whether a file is on a disk built into this Mac, which cannot go away during
// a set, so the track can play from the file itself.  Anything else -- a USB or
// Thunderbolt drive, an SD card, a disk image, a network share -- can vanish
// mid-set and is copied into the internal directory first.
//
// Asked of the volume rather than read off a /Volumes prefix: a second internal
// disk mounts there too, and so does a share.  A share has no answer to
// "internal", which reads as NO and so is copied.
//
static BOOL sIsOnFixedVolume(NSURL *url)
{
    NSNumber *isInternal  = nil;
    NSNumber *isEjectable = nil;

    [url getResourceValue:&isInternal  forKey:NSURLVolumeIsInternalKey  error:NULL];
    [url getResourceValue:&isEjectable forKey:NSURLVolumeIsEjectableKey error:NULL];

    return [isInternal boolValue] && ![isEjectable boolValue];
}


+ (NSSet *) keyPathsForValuesAffectingValueForKey:(NSString *)key
{
    NSSet *keyPaths = [super keyPathsForValuesAffectingValueForKey:key];
    NSArray *affectingKeys = nil;
 
    if ([key isEqualToString:@"playDuration"]) {
        affectingKeys = @[ @"duration", @"decodedDuration", @"stopTime", @"startTime" ];
    } else if ([key isEqualToString:@"silenceAtStart"]) {
        affectingKeys = @[ @"overviewData", @"startTime" ];
    } else if ([key isEqualToString:@"silenceAtEnd"]) {
        affectingKeys = @[ @"overviewData", @"stopTime" ];
    } else if ([key isEqualToString:@"tonality"]) {
        affectingKeys = @[ @"initialKey" ];
    } else if ([key isEqualToString:@"effectiveInitialKey"] ||
               [key isEqualToString:@"effectiveTonality"] ||
               [key isEqualToString:@"initialKeyWasMeasured"]) {
        affectingKeys = @[ @"initialKey", @"detectedKey" ];
    }

    if (affectingKeys) {
        keyPaths = [keyPaths setByAddingObjectsFromArray:affectingKeys];
    }
 
    return keyPaths;
}


+ (void) clearPersistedState
{
    NSError *error;
    [[NSFileManager defaultManager] removeItemAtURL:sGetStateDirectoryURL()    error:&error];
    [[NSFileManager defaultManager] removeItemAtURL:sGetInternalDirectoryURL() error:&error];

    // Both directories have just been removed, so the cached URLs now name
    // somewhere that does not exist.  Dropping them makes the next caller
    // create them again rather than write into nothing.
    os_unfair_lock_lock(&sDirectoryLock);
    sStateDirectoryURL    = nil;
    sInternalDirectoryURL = nil;
    os_unfair_lock_unlock(&sDirectoryLock);
}


+ (void) clearPersistedStateExceptForUUIDStrings:(NSArray<NSString *> *)UUIDStrings
{
    NSFileManager *manager = [NSFileManager defaultManager];
    NSMutableSet *namesToKeep = [NSMutableSet setWithArray:UUIDStrings];

    // -[TracksController copy:] hands out a track's private copy when the original
    // is gone, so a pasted track's own file may be one named for a deleted track
    for (NSString *UUIDString in UUIDStrings) {
        NSURL *stateURL = sGetStateURLForUUID([[NSUUID alloc] initWithUUIDString:UUIDString]);
        NSDictionary *state = stateURL ? [NSDictionary dictionaryWithContentsOfURL:stateURL] : nil;

        NSString *URLString = [state objectForKey:TrackKeyURL];
        NSString *name = [[[NSURL URLWithString:(URLString ?: @"")] lastPathComponent] stringByDeletingPathExtension];

        if (name) [namesToKeep addObject:name];
    }

    for (NSURL *directoryURL in @[ sGetStateDirectoryURL(), sGetInternalDirectoryURL() ]) {
        for (NSURL *fileURL in [manager contentsOfDirectoryAtURL:directoryURL includingPropertiesForKeys:nil options:0 error:NULL]) {
            NSString *name = [[fileURL lastPathComponent] stringByDeletingPathExtension];

            // Only what this class named itself
            if (![[NSUUID alloc] initWithUUIDString:name] || [namesToKeep containsObject:name]) continue;

            EmbraceLog(@"Track", @"Removing %@, its track is no longer in the set list", [fileURL lastPathComponent]);
            [manager removeItemAtURL:fileURL error:NULL];
        }
    }
}


+ (instancetype) trackWithUUID:(NSUUID *)UUID
{
    NSURL *stateURL = sGetStateURLForUUID(UUID);
    NSDictionary *state = stateURL ? [NSDictionary dictionaryWithContentsOfURL:stateURL] : nil;
    
    if (!state) return nil;

#if !PERSIST_DETECTED_BPM_AND_RHYTHM
    // Gating the write alone would leave a state file written by a build that
    // had this on still being read by one that has it off -- and since an
    // already-loaded rhythm is exactly what -_handleResolvedExternalURL: reads
    // as "measured already", the old values would be used and never refreshed
    // until some other change happened to rewrite the file.  Dropping them here
    // makes off mean off whatever is on disk.
    //
    if ([state objectForKey:TrackKeyDetectedRhythm] ||
        [state objectForKey:TrackKeyDetectedBPM]    ||
        [state objectForKey:TrackKeyDetectedKey])
    {
        NSMutableDictionary *withoutMeasurement = [state mutableCopy];

        [withoutMeasurement removeObjectForKey:TrackKeyDetectedRhythm];
        [withoutMeasurement removeObjectForKey:TrackKeyDetectedBPM];
        [withoutMeasurement removeObjectForKey:TrackKeyDetectedKey];

        state = withoutMeasurement;
    }
#endif

    Track *track = [[Track alloc] _initWithUUID:UUID state:state];

    return track;
}


+ (instancetype) trackWithFileURL:(NSURL *)url
{
    NSUUID *UUID = [NSUUID UUID];
    return [[self alloc] _initWithUUID:UUID fileURL:url bookmark:nil state:nil];
}


+ (BOOL) automaticallyNotifiesObserversForKey:(NSString *)theKey
{
    // Player does a setTrackStatus: in each tick
    if ([theKey isEqualToString:@"trackStatus"]) {
        return NO;
    }

    return [super automaticallyNotifiesObserversForKey:theKey];
}


- (id) _initWithUUID:(NSUUID *)UUID fileURL:(NSURL *)url bookmark:(NSData *)bookmark state:(NSDictionary *)state
{
    if ((self = [super init])) {
        _UUID = UUID;

        _isResolvingURLs = YES;
        [self _resolveExternalURL:url bookmark:bookmark];
        
        [self _invalidateSilence];
        
        [self _updateState:state initialLoad:YES];
        [self _readMetadataViaManagerWithFileURL:url];
        
        EmbraceLog(@"Track", @"%@ is at memory address %p", self, self);
        
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleApplicationWillTerminate:) name:NSApplicationWillTerminateNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handlePreferencesDidChange:) name:PreferencesDidChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_handleDidUpdateLibraryMetadata:) name:MusicAppManagerDidUpdateLibraryMetadataNotification object:nil];
    }

    return self;
}


- (id) _initWithUUID:(NSUUID *)UUID state:(NSDictionary *)state
{
    NSString *urlString = [state objectForKey:TrackKeyURL];
    NSData   *bookmark  = [state objectForKey:TrackKeyBookmark];
    
    NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;

    return [self _initWithUUID:UUID fileURL:url bookmark:bookmark state:state];
}


- (NSString *) description
{
    NSString *friendlyString = [self title];
    
    if ([friendlyString length] == 0) {
        friendlyString = [[[self externalURL] path] lastPathComponent];
    }

    if ([friendlyString length]) {
        return [NSString stringWithFormat:@"<%@: \"%@\">", [self class], friendlyString];
    } else {
        return [super description];
    }
}


- (void) dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self _requestWorkerCancel];
}


- (void) cancelLoad
{
    [self setCancelled:YES];
    [self _requestWorkerCancel];
}


- (id) valueForUndefinedKey:(NSString *)key
{
    EmbraceLog(@"Track", @"-valueForUndefinedKey: %@", key);
    NSLog(@"-[Track valueForUndefinedKey:], key: %@", key);
    return nil;
}


- (void) setValue:(id)value forUndefinedKey:(NSString *)key
{
    EmbraceLog(@"Track", @"-setValue:forUndefinedKey: %@", key);
    NSLog(@"-[Track setValue:forUndefinedKey:], key: %@", key);
}


- (Track *) duplicatedTrack
{
    NSUUID *UUID = [NSUUID UUID];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    [self _writeStateToDictionary:state];

    Track *result = [[[self class] alloc] _initWithUUID:UUID state:state];
    result->_dirty = YES;
    
    [result setTrackStatus:TrackStatusQueued];
    
    return result;
}


#pragma mark - State

- (void) _updateState:(NSDictionary *)state initialLoad:(BOOL)initialLoad
{
    BOOL postTitleChanged = NO;
    BOOL postDurationChanged = NO;

    for (NSString *key in state) {
        id oldValue = [self valueForKey:key];
        id newValue = [state objectForKey:key];
        
        if ([key isEqualToString:TrackKeyError] && [newValue isKindOfClass:[NSData class]]) {
            NSError *unarchiveError = nil;
            newValue = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSError class] fromData:newValue error:&unarchiveError];
        }
        
        if (![oldValue isEqual:newValue]) {
            // Transform NSNumbers to NSDates for various keys
            if ([@[ @"startDate" ] containsObject:key] && [newValue isKindOfClass:[NSNumber class]]) {
                newValue = [NSDate dateWithTimeIntervalSinceReferenceDate:[newValue doubleValue]];
            }

            [self setValue:newValue forKey:key];
            
            if (!_dirtyKeys) _dirtyKeys = [NSMutableArray array];
            [_dirtyKeys addObject:key];
            _dirty = YES;

            if ([@"title" isEqualToString:key]) {
                postTitleChanged = YES;
            }
            
            if ([@[ @"duration", @"decodedDuration", @"startTime", @"endTime" ] containsObject:key]) {
                postDurationChanged = YES;
            }
        }
    }

    NSData   *overviewData = [state objectForKey:TrackKeyOverviewData];
    NSNumber *startTime    = [state objectForKey:TrackKeyStartTime];
    NSNumber *stopTime     = [state objectForKey:TrackKeyStopTime];

    if (overviewData || startTime || stopTime) {
        [self _calculateSilence];
    }
    
    if (initialLoad) {
        [_dirtyKeys removeAllObjects];
        _dirty = NO;
    }

    if (_dirty && !initialLoad) {
        [self _saveStateImmediately:NO];
    }

    if (postTitleChanged) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:TrackDidModifyTitleNotificationName object:self];
        });
    }

    if (postDurationChanged) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:TrackDidModifyDurationNotificationName object:self];
        });
    }
}

- (void) _writeStateToDictionary:(NSMutableDictionary *)state
{
    // Never save the state until we have a bookmark
    if (!_bookmark) return;

    // This track is dead
    if (_cleared) return;

    if (_error) {
        NSData *errorData = [NSKeyedArchiver archivedDataWithRootObject:_error requiringSecureCoding:NO error:nil];
        [state setObject:errorData forKey:TrackKeyError];
    }

    NSString *externalURLString = [_externalURL absoluteString];
    if (externalURLString) [state setObject:externalURLString forKey:TrackKeyURL];

    if (_trackLabel)     [state setObject:@(_trackLabel)        forKey:sLabelKey];
    if (_trackStatus)    [state setObject:@(_trackStatus)       forKey:sStatusKey];
    if (_playedTime)     [state setObject:@(_playedTime)        forKey:sPlayedTimeKey];

    if (_stopsAfterPlaying) {
        [state setObject:@YES forKey:sStopsAfterPlayingKey];
    }

    if (_ignoresAutoGap) {
        [state setObject:@YES forKey:sIgnoresAutoGapKey];
    }

    if (_album)            [state setObject:_album                forKey:TrackKeyAlbum];
    if (_albumArtist)      [state setObject:_albumArtist          forKey:TrackKeyAlbumArtist];
    if (_artist)           [state setObject:_artist               forKey:TrackKeyArtist];
    if (_beatsPerMinute)   [state setObject:@(_beatsPerMinute)    forKey:TrackKeyBPM];
    if (_bookmark)         [state setObject:_bookmark             forKey:TrackKeyBookmark];
    if (_comments)         [state setObject:_comments             forKey:TrackKeyComments];
    if (_composer)         [state setObject:_composer             forKey:TrackKeyComposer];
    if (_databaseID)       [state setObject:@(_databaseID)        forKey:TrackKeyDatabaseID];
    if (_decodedDuration)  [state setObject:@(_decodedDuration)   forKey:TrackKeyDecodedDuration];
#if PERSIST_DETECTED_BPM_AND_RHYTHM
    if (_detectedRhythm)   [state setObject:_detectedRhythm       forKey:TrackKeyDetectedRhythm];
    if (_detectedBeatsPerMinute)
                           [state setObject:@(_detectedBeatsPerMinute) forKey:TrackKeyDetectedBPM];
    if (_detectedKey)      [state setObject:_detectedKey          forKey:TrackKeyDetectedKey];
#endif
    if (_duration)         [state setObject:@(_duration)          forKey:TrackKeyDuration];
    if (_energyLevel)      [state setObject:@(_energyLevel)       forKey:TrackKeyEnergyLevel];
    if (_expectedDuration) [state setObject:@(_expectedDuration)  forKey:TrackKeyExpectedDuration];
    if (_genre)            [state setObject:_genre                forKey:TrackKeyGenre];
    if (_grouping)         [state setObject:_grouping             forKey:TrackKeyGrouping];
    if (_initialKey)       [state setObject:  _initialKey         forKey:TrackKeyInitialKey];
    if (_overviewData)     [state setObject:  _overviewData       forKey:TrackKeyOverviewData];
    if (_overviewRate)     [state setObject:@(_overviewRate)      forKey:TrackKeyOverviewRate];
    if (_startTime)        [state setObject:@(_startTime)         forKey:TrackKeyStartTime];
    if (_stopTime)         [state setObject:@(_stopTime)          forKey:TrackKeyStopTime];
    if (_title)            [state setObject:_title                forKey:TrackKeyTitle];
    if (_trackLoudness)    [state setObject:@(_trackLoudness)     forKey:TrackKeyTrackLoudness];
    if (_trackPeak)        [state setObject:@(_trackPeak)         forKey:TrackKeyTrackPeak];
    if (_year)             [state setObject:@(_year)              forKey:TrackKeyYear];
    if (_recordedDate)     [state setObject:_recordedDate          forKey:TrackKeyRecordedDate];
}


- (void) _reallySaveState
{
    // Never save the state until we have a bookmark
    if (!_bookmark) return;

    // This track is dead
    if (_cleared) return;

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    [self _writeStateToDictionary:state];

    NSURL *url = _UUID ? sGetStateURLForUUID(_UUID) : nil;
    if (url) [state writeToURL:url atomically:YES];
    
    _dirty = NO;
    [_dirtyKeys removeAllObjects];
}


- (void) _saveStateImmediately:(BOOL)immediately
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_reallySaveState) object:nil];

    if (immediately) {
        [self _reallySaveState];
    } else {
        [self performSelector:@selector(_reallySaveState) withObject:nil afterDelay:10];
    }
}


- (void) _handleApplicationWillTerminate:(NSNotification *)note
{
    if (_dirty) {
        [self _reallySaveState];
    }
}


#pragma mark - Bookmarks

- (void) _handleResolvedExternalURL:(NSURL *)externalURL internalURL:(NSURL *)internalURL bookmark:(NSData *)bookmark
{
    EmbraceLog(@"Track", @"%@ resolved %@ to bookmark, internalURL: %@", self, externalURL, internalURL);

    if (![_bookmark isEqual:bookmark]) {
        _bookmark = bookmark;
        _dirty = YES;
    }

    BOOL postDidModifyExternalURL = (externalURL != _externalURL || (![externalURL isEqual:_externalURL]));

    _internalURL = internalURL;
    _externalURL = externalURL;

    [self _readMetadataViaManagerWithFileURL:externalURL];
    [self _requestWorkerCommand:WorkerTrackCommandReadMetadata];

    // The scan is not asked for here.  It used to be, on the line after this
    // one, which meant deciding whether to measure the tempo before reading
    // the tags that answer that question -- so a track whose file already
    // carried a BPM was decoded to measure one anyway.
    //
    // -_requestAnalysisIfNeeded is called from the metadata reply instead.
    // Waiting costs a tag parse against a decode that takes seconds, and only
    // for the first track: by the time the loudness queue has finished one,
    // the metadata queue is far ahead of it.  Should that reply never arrive,
    // the track stays unscanned until it is played, at which point the player
    // calls -startPriorityAnalysis, which does not wait for anything.
     
    if (_dirty) {
        [self _saveStateImmediately:YES];
    }
    
    if (postDidModifyExternalURL) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:TrackDidModifyExternalURLNotificationName object:self];
        });
    }
}


- (void) _resolveExternalURL:(NSURL *)inURL bookmark:(NSData *)inBookmark
{
    static dispatch_queue_t sResolverQueue = NULL;
    
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        sResolverQueue = dispatch_queue_create("Track.resolve-bookmark", NULL);
    });
    
    __block NSURL  *externalURL = inURL;
    __block NSData *bookmark    = inBookmark;

    NSUUID *UUID = _UUID;

    dispatch_async(sResolverQueue, ^{
        NSURL *internalURL;

        void (^setErrorToOpenFailed)() = ^{ 
           [self setError:[NSError errorWithDomain:HugErrorDomain code:HugErrorOpenFailed userInfo:nil]];
        };

        @try {
            if (!bookmark) {
                NSError *error = nil;

                bookmark = [externalURL bookmarkDataWithOptions: 0
                                 includingResourceValuesForKeys: nil
                                                  relativeToURL: nil
                                                          error: &error];

                if (error) {
                    EmbraceLog(@"Track", @"%@.  Error creating bookmark for %@: %@", self, externalURL, error);
                }
            }

            if (!bookmark) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    _isResolvingURLs = NO;
                    [self setTitle:[inURL lastPathComponent]];
                    setErrorToOpenFailed();
                });

                return;
            }

            BOOL isStale = NO;
            NSError *error = nil;
            NSURL *resolvedExternalURL = [NSURL URLByResolvingBookmarkData: bookmark
                                                                   options: 0
                                                             relativeToURL: nil
                                                       bookmarkDataIsStale: &isStale
                                                                     error: &error];

            if (error) {
                EmbraceLog(@"Track", @"%@.  Error resolving bookmark: %@", self, error);
            }

            if (resolvedExternalURL) {
                externalURL = resolvedExternalURL;
            }

            if (!externalURL) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    _isResolvingURLs = NO;
                    setErrorToOpenFailed();
                });

                return;
            }
          
            if (isStale) {
                EmbraceLog(@"Track", @"%@ bookmark is stale, refreshing", self);

                bookmark = [externalURL bookmarkDataWithOptions:0
                                 includingResourceValuesForKeys: nil
                                                  relativeToURL: nil
                                                          error: &error];

                if (error) {
                    EmbraceLog(@"Track", @"%@ error refreshing bookmark: %@", self, error);
                }
            }

            NSString *extension = [externalURL pathExtension];
            internalURL = sGetInternalURLForUUID(UUID, extension);

            // A copy made earlier -- by an older build, or while the file sat on
            // a drive that can go away -- is still the one to play.
            if (![[NSFileManager defaultManager] fileExistsAtPath:[internalURL path]]) {
                if (sIsOnFixedVolume(externalURL)) {
                    internalURL = externalURL;

                } else if (externalURL) {
                    if (![[NSFileManager defaultManager] copyItemAtURL:externalURL toURL:internalURL error:&error]) {
                        EmbraceLog(@"Track", @"%@, failed to copy to internal location: %@", self, error);

                        dispatch_async(dispatch_get_main_queue(), ^{
                            setErrorToOpenFailed();
                        });

                    } else {
                        EmbraceLog(@"Track", @"%@, copied %@ to internal location: %@", self, externalURL, internalURL);
                    }
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                _isResolvingURLs = NO;
                [self _handleResolvedExternalURL:externalURL internalURL:internalURL bookmark:bookmark];
            });
            
        } @catch (NSException *e) {
            EmbraceLog(@"Track", @"Resolving bookmark raised exception %@", e);
            externalURL = internalURL = nil;

            dispatch_async(dispatch_get_main_queue(), ^{
                _isResolvingURLs = NO;
                setErrorToOpenFailed();
            });
        }
    });
}


#pragma mark - Metadata

- (void) _invalidateSilence
{
    _silenceAtEnd = _silenceAtStart = NAN;
}


- (void) _calculateSilence
{
    if (!_overviewData || !_overviewRate) return;

    UInt8     *buffer      = (UInt8 *)[_overviewData bytes];
    NSUInteger length      = [_overviewData length];
    UInt8      threshold   = 4;

    // Calculate silence at start
    {
        NSInteger startIndex = 0;
        NSInteger sampleCount = 0;

        if (_startTime) {
            startIndex = (_overviewRate * _startTime);
        }

        for (NSInteger i = startIndex; i < length; i++) {
            if (buffer[i] > threshold) {
                break;
            }
            
            sampleCount++;
        }
    
        _silenceAtStart = sampleCount / _overviewRate;
    }

    // Calculate silence at end
    {
        NSInteger maxIndex    = (length - 1);
        NSInteger startIndex  = maxIndex;
        NSInteger sampleCount = 0;
        
        if (_stopTime) {
            startIndex = (_overviewRate * _stopTime);
        }
        
        if (startIndex > maxIndex) {
            startIndex = maxIndex;
        }

        for (NSInteger i = startIndex; i >= 0; i--) {
            if (buffer[i] > threshold) {
                break;
            }

            sampleCount++;
        }
        
        _silenceAtEnd = sampleCount / _overviewRate;
    }
}


- (void) _requestWorkerCancel
{
    id<WorkerProtocol> worker = [GetAppDelegate() workerProxyWithErrorHandler:^(NSError *error) {
        EmbraceLog(@"Track", @"Received error for worker cancel: %@", error);
    }];

    [worker cancelUUID:[self UUID]];
}


- (void) _requestWorkerCommand:(WorkerTrackCommand)command
{
    [self _requestWorkerCommand:command measuresTempo:NO];
}


- (void) _requestWorkerCommand:(WorkerTrackCommand)command measuresTempo:(BOOL)measuresTempo
{
    __weak Track *weakSelf = self;

    NSUUID *UUID        = [self UUID];
    NSURL  *internalURL = [self internalURL];
    NSURL  *externalURL = [self externalURL];

    EmbraceLog(@"Track", @"%@ requesting worker command %ld%@", self, (long)command,
        measuresTempo ? @" (measuring tempo)" : @"");

    id<WorkerProtocol> worker = [GetAppDelegate() workerProxyWithErrorHandler:^(NSError *error) {
        EmbraceLog(@"Track", @"Received error for worker command %ld: %@", command, error);

        if (command == WorkerTrackCommandReadMetadata) return;

        // The worker died with this scan in flight, so no reply is coming.  Both
        // flags are what stop a second request going out, and the player waits
        // on the overview by asking -startPriorityAnalysis every 0.1s -- left
        // set, it would wait forever.  Cleared, its next ask resends.
        dispatch_async(dispatch_get_main_queue(), ^{
            Track *strongSelf = weakSelf;
            if (!strongSelf) return;

            strongSelf->_analysisRequested         = NO;
            strongSelf->_priorityAnalysisRequested = NO;
        });
    }];
    
    
    NSError *error = nil;
    NSData  *bookmarkData = [internalURL bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&error];

    NSString *originalFilename = [externalURL lastPathComponent];
    
    [worker performTrackCommand:command UUID:UUID bookmarkData:bookmarkData originalFilename:originalFilename measuresTempo:measuresTempo reply: ^(NSDictionary *dictionary) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id strongSelf = weakSelf;
        
            if (command == WorkerTrackCommandReadMetadata) {
                EmbraceLog(@"Track", @"%@ received metadata from worker: %@", self, dictionary);
            } else if (command == WorkerTrackCommandReadLoudness) {
                EmbraceLog(@"Track", @"%@ received loudness from worker", self);
            } else if (command == WorkerTrackCommandReadLoudnessImmediate) {
                EmbraceLog(@"Track", @"%@ received immediate loudness from worker", self);
            }

            [strongSelf _updateState:dictionary initialLoad:NO];
            
            if (command == WorkerTrackCommandReadMetadata) {
                // The tags are in, so what a scan could still add is now a
                // question with an answer.
                [strongSelf _requestAnalysisIfNeeded];

                [[ScriptsManager sharedInstance] callMetadataAvailableWithTrack:strongSelf];
            }
        });
    }];
}


- (void) _readMetadataViaManagerWithFileURL:(NSURL *)fileURL
{
    if (!fileURL) {
        return;
    }

    MusicAppPasteboardMetadata *pasteboardMetadata = [[MusicAppManager sharedInstance] pasteboardMetadataForFileURL:fileURL];
    
    if (pasteboardMetadata) {
        NSString      *title      = [pasteboardMetadata title];
        NSString      *artist     = [pasteboardMetadata artist];
        NSTimeInterval duration   = [pasteboardMetadata duration];
        NSInteger      databaseID = [pasteboardMetadata databaseID];

        EmbraceLog(@"Track", @"%@ has pasteboard metadata: title=%@, artist=%@, duration=%g, databaseID=%ld", self, title, artist, duration, databaseID);
        
        if (!_title)      [self setTitle:title];
        if (!_artist)     [self setArtist:artist];
        if (!_duration)   [self setDuration:duration];
        if (!_databaseID) [self setDatabaseID:databaseID];
    }

    if ([[MusicAppManager sharedInstance] didParseLibrary]) {
        MusicAppLibraryMetadata *libraryMetadata = [[MusicAppManager sharedInstance] libraryMetadataForFileURL:fileURL];

        NSTimeInterval startTime = [libraryMetadata startTime];
        NSTimeInterval stopTime  = [libraryMetadata stopTime];
        
        EmbraceLog(@"Track", @"%@ has library metadata: startTime=%g, stopTime=%g", self, startTime, stopTime);
        
        [self setStartTime:startTime];
        [self setStopTime: stopTime];
    }
}


- (void) _handleDidUpdateLibraryMetadata:(NSNotification *)note
{
    MusicAppLibraryMetadata *metadata = [[MusicAppManager sharedInstance] libraryMetadataForFileURL:[self externalURL]];
    
    NSTimeInterval startTime = [metadata startTime];
    NSTimeInterval stopTime  = [metadata stopTime];
    
    EmbraceLog(@"Track", @"%@ updated startTime=%g, stopTime=%g with %@", self, startTime, stopTime, metadata);
    
    [self setStartTime:startTime];
    [self setStopTime: stopTime];
}


#pragma mark - Public Methods

- (void) clearAndCleanup
{
    NSError *error = nil;
    [[NSFileManager defaultManager] removeItemAtURL:sGetStateURLForUUID(_UUID) error:&error];
    // Only a copy this app made.  A track on an internal disk plays the user's
    // own file, and its internalURL is that file.
    NSURL *copyURL = sGetInternalURLForUUID(_UUID, [_internalURL pathExtension]);

    if (_internalURL && [[_internalURL path] isEqualToString:[copyURL path]]) {
        [[NSFileManager defaultManager] removeItemAtURL:_internalURL error:&error];
    }

    _cleared = YES;
}


- (void) startPriorityAnalysis
{
    if (!_priorityAnalysisRequested) {
        _priorityAnalysisRequested = YES;
        
        if ([self internalURL]) {
            // Deliberately not -_requestAnalysisIfNeeded.  The player is
            // blocked on the overview at this point and this request is how it
            // gets unblocked, so it goes out whether or not a background scan
            // was already asked for -- that is the whole difference between
            // the two queues.  It does not wait for the tags either: if they
            // are not in yet, the track is measured as though it had none,
            // which is the right way round to be wrong.
            BOOL measuresTempo = [self _wantsMeasurement];

            _analysisRequested     = YES;
            _analysisMeasuresTempo = _analysisMeasuresTempo || measuresTempo;

            [self _requestWorkerCommand: WorkerTrackCommandReadLoudnessImmediate
                          measuresTempo: _analysisMeasuresTempo];
        }
    }
}


// The rules are GetWantsTempoMeasurement and GetWantsKeyMeasurement, in
// DanceRhythm.m, which is where they can be tested; this reads the facts out
// of the track and the preferences.  One scan answers both, so either one
// wanting it is enough.
- (BOOL) _wantsMeasurement
{
    Preferences *preferences = [Preferences sharedInstance];

    BOOL wantsTempo = GetWantsTempoMeasurement(
        [preferences showsBPM],
        _detectedRhythm,
        _beatsPerMinute,
        [self genre]
    );

    BOOL wantsKey = GetWantsKeyMeasurement(
        [preferences showsKeySignature],
        _detectedKey,
        [self initialKey]
    );

    return wantsTempo || wantsKey;
}


- (void) _requestAnalysisIfNeeded
{
    if (![self internalURL] || _cancelled) {
        return;
    }

    // The overview is not optional the way the measurement is: the player
    // refuses to start a track without one, so a missing overview is asked for
    // whatever the BPM and key columns are set to.  A track carrying an
    // overview but no rhythm or no key was scanned by a build, or a launch,
    // that did not measure one.
    BOOL needsOverview = !_overviewData;
    BOOL wantsMeasure  = [self _wantsMeasurement];

    if (!needsOverview && !wantsMeasure) {
        return;
    }

    if (_analysisRequested && (!wantsMeasure || _analysisMeasuresTempo)) {
        return;
    }

    _analysisRequested     = YES;
    _analysisMeasuresTempo = _analysisMeasuresTempo || wantsMeasure;

    [self _requestWorkerCommand: (_priorityAnalysisRequested ?
                                    WorkerTrackCommandReadLoudnessImmediate :
                                    WorkerTrackCommandReadLoudness)
                  measuresTempo: _analysisMeasuresTempo];
}


- (void) _handlePreferencesDidChange:(NSNotification *)note
{
    // Switching the BPM or key column back on is what this is for: every track
    // that was passed over while it was off becomes one that wants measuring,
    // and there is nothing else that would ask again.  The notification does not
    // say which preference moved, so this runs on all of them -- it is a few
    // property reads and returns without asking the worker anything in every
    // case but the one it is here for.
    [self _requestAnalysisIfNeeded];
}


#pragma mark - Accessors

- (NSDate *) playedTimeDate
{
    return _playedTime ? [NSDate dateWithTimeIntervalSinceReferenceDate:_playedTime] : nil;
}


- (NSDate *) estimatedEndTimeDate
{
    NSTimeInterval endTime = _estimatedEndTime;
    
    if (endTime < (60 * 60 * 24 * 7)) {
        return [NSDate dateWithTimeIntervalSinceNow:endTime];
    } else {
        return [NSDate dateWithTimeIntervalSinceReferenceDate:endTime];
    }
}


- (void) setTrackStatus:(TrackStatus)trackStatus
{
    if (_trackStatus != trackStatus) {
        [self willChangeValueForKey:@"trackStatus"];

        // Update played time for: (Queued -> Non-Queued) or (Preparing -> Playing)
        if ((_trackStatus == TrackStatusQueued    && trackStatus != TrackStatusQueued) ||
            (_trackStatus == TrackStatusPreparing && trackStatus == TrackStatusPlaying))
        {
            _playedTime = [NSDate timeIntervalSinceReferenceDate];

        // Clear playedTime if we become re-queued
        } else if (trackStatus == TrackStatusQueued) {
            _playedTime = 0;
        }
    
        _trackStatus = trackStatus;
        _dirty = YES;
        [self _saveStateImmediately:YES];

        [self didChangeValueForKey:@"trackStatus"];
    }
}


- (void) setTitle:(NSString *)title
{
    if (_title != title) {
        _title = [title precomposedStringWithCanonicalMapping];
        _titleForSimilarTitleDetection = GetSimplifiedString(title);
        _dirty = YES;
        [self _saveStateImmediately:NO];
    }
}


- (void) setTrackLabel:(TrackLabel)trackLabel
{
    if (_trackLabel != trackLabel) {
        _trackLabel = trackLabel;
        _dirty = YES;
        [self _saveStateImmediately:NO];
    }
}


- (void) setStopsAfterPlaying:(BOOL)stopsAfterPlaying
{
    if (_stopsAfterPlaying != stopsAfterPlaying) {
        _stopsAfterPlaying = stopsAfterPlaying;
        
        if (stopsAfterPlaying) {
            [self setIgnoresAutoGap:NO];
        }
        
        _dirty = YES;
        [self _saveStateImmediately:NO];
    }
}



- (void) setIgnoresAutoGap:(BOOL)ignoresAutoGap
{
    if (_ignoresAutoGap != ignoresAutoGap) {
        _ignoresAutoGap = ignoresAutoGap;
        
        if (ignoresAutoGap) {
            [self setStopsAfterPlaying:NO];
        }
        
        _dirty = YES;
        [self _saveStateImmediately:NO];
    }
}


// -detectDuplicates walks the whole set list and assigns this on every track
// every time anything about the list changes -- which is almost always the
// value it already held.  Each of those is a KVO notification, and every
// visible cell observes this key and answers one by rebuilding its whole
// contents: fonts, constraints, four joined attribute strings and a date
// format.  On a long set list that is the difference between an edit being
// instant and being felt.
//
// A guard in the setter is not enough on its own.  Automatic KVO swizzles the
// setter from outside, so will/didChange fire around it whatever the body
// does or does not do -- measured at 100 notifications for 100 no-op writes.
// Turning the automatic notification off and posting it by hand inside the
// guard is what actually makes an unchanged write cost nothing.
//
+ (BOOL) automaticallyNotifiesObserversOfDuplicate
{
    return NO;
}


- (void) setDuplicate:(BOOL)duplicate
{
    if (_duplicate == duplicate) return;

    [self willChangeValueForKey:@"duplicate"];
    _duplicate = duplicate;
    [self didChangeValueForKey:@"duplicate"];
}


- (void) setError:(NSError *)error
{
    if (_error != error) {
        EmbraceLog(@"Track", @"%@ setting error to %@", self, error);

        _error = error;
        _dirty = YES;
        [self _saveStateImmediately:NO];
    }
}

- (void) setExpectedDuration:(NSTimeInterval)expectedDuration
{
    if (_expectedDuration != expectedDuration) {
        _expectedDuration = expectedDuration;
        _dirty = YES;
        [self _saveStateImmediately:NO];

        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:TrackDidModifyDurationNotificationName object:self];
        });
    }
}


- (NSTimeInterval) playDuration
{
    NSTimeInterval duration = _decodedDuration ? _decodedDuration : _duration;
    NSTimeInterval stopTime = _stopTime ? _stopTime : duration;
    return stopTime - _startTime;
}


- (NSTimeInterval) silenceAtStart
{
    if (isnan(_silenceAtStart)) {
        [self _calculateSilence];
    }
    
    return isnan(_silenceAtStart) ? 0 : _silenceAtStart;
}


- (NSTimeInterval) silenceAtEnd
{
    if (isnan(_silenceAtEnd)) {
        [self _calculateSilence];
    }
    
    return isnan(_silenceAtEnd) ? 0 : _silenceAtEnd;
}


- (BOOL) didAnalyzeLoudness
{
    return (_overviewData != nil);
}


- (Tonality) tonality
{
    return GetTonalityForString([self initialKey]);
}


- (NSInteger) effectiveBeatsPerMinute
{
    if (_beatsPerMinute) return _beatsPerMinute;

    return (NSInteger)llround(_detectedBeatsPerMinute);
}


- (BOOL) beatsPerMinuteWasMeasured
{
    // Only where there is a number to attribute.  A measurement that rounds to
    // nothing shows nothing, and nothing is not worth marking.
    if (_beatsPerMinute) return NO;

    return llround(_detectedBeatsPerMinute) != 0;
}


- (DanceRhythm) danceRhythm
{
    return GetDanceRhythm([self genre], _detectedRhythm);
}


- (NSString *) effectiveInitialKey
{
    if ([_initialKey length]) return _initialKey;
    if ([_detectedKey length]) return _detectedKey;

    return nil;
}


- (Tonality) effectiveTonality
{
    return GetTonalityForString([self effectiveInitialKey]);
}


- (BOOL) initialKeyWasMeasured
{
    return ![_initialKey length] && [_detectedKey length];
}


@end
