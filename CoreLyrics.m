#import <Network/Network.h>
#import "CoreLyrics.h"
#import "LyricsPreferences.h"
#import "ProviderModels.h"
#import "LyricsText.h"
#import "DateLyricsJSON.h"
#import "DateLyricsProviderOrder.h"
#import "DateLyricsFetchSettings.h"
#import "DateLyricsProviderTiming.h"
#import "CoreLyricsPaths.h"
#import "CoreLyricsDiagnostics.h"
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#import <ctype.h>
#import <float.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/resource.h>
#import <sys/xattr.h>

#define DateLyricsMusixmatchTask DLCoreProviderTask
#define DateLyricsTimedLine DLCoreLine
#define DateLyricsTimedWord DLCoreWord
#define DateLyricsDebugLog(...) do { if (gDateLyricsDebugLogging) DLCLog(__VA_ARGS__); } while (0)

@interface DLLyricsResult ()
@property (nonatomic, copy) NSArray<NSDictionary *> *lines;
@property (nonatomic, copy) NSString *provider;
@property (nonatomic) BOOL hasWordTiming;
@property (nonatomic) BOOL relaxedMatch, otherLength;
@property (nonatomic) BOOL savedOffline;
@end
@interface DLLyricsSubscription ()
@property (nonatomic, copy) dispatch_block_t cancellation;
@end
@class DLCSharedLease;
@interface DLCoreLookup : NSObject
@property (nonatomic, strong) DLCSharedLease *sharedLease;
@property (nonatomic, copy) NSString *cacheEpoch;
@property (nonatomic, strong) DLLyricsTrack *track;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, DLCoreProviderTask *> *tasks;
@property (nonatomic, copy) NSArray<NSString *> *providers;
@property (nonatomic) NSUInteger nextProvider;
@property (nonatomic) NSTimeInterval startedAt;
@property (nonatomic) double startedCPU;
@property (nonatomic) BOOL expandedWindow;
@property (nonatomic) NSUInteger requestCount;
@property (nonatomic) BOOL hasPublishedLines;
@property (nonatomic) BOOL waitingForRetry;
@property (nonatomic) NSUInteger retryRound;
@property (nonatomic, strong) NSMutableSet<NSString *> *retryProviders;
@property (nonatomic) NSUInteger hedgeGeneration;
@property (nonatomic) BOOL hadTransportFailure;
@property (nonatomic) BOOL wasOffline;
@property (nonatomic) NSUInteger timeouts;
@property (nonatomic, strong) NSMutableSet<NSString *> *answered;
@property (nonatomic, copy) NSString *failureReason;
@property (nonatomic, strong) DLLyricsResult *result;
@property (nonatomic, strong) NSMutableDictionary<NSString *, DLLyricsUpdate> *subscribers;
@end
@implementation DLCoreLookup
@end

static dispatch_queue_t gLyricsQueue;
static NSMutableDictionary<NSString *, DLCoreLookup *> *gLookups;
static NSMutableDictionary<NSNumber *, DLCoreLookup *> *gLookupIDs;
static NSMutableDictionary<NSString *, NSNumber *> *gRetryAfter;
static NSMutableDictionary<NSNumber *, NSString *> *gMusixmatchPendingTaskIDs;
static NSMutableArray<DLCoreProviderTask *> *gMusixmatchTokenWaiters;
static NSMutableDictionary<NSString *, NSURLSessionDataTask *> *gDateLyricsProviderRequests;
static NSURLSession *gDateLyricsProviderSession;
static BOOL gMusixmatchTokenRequestInFlight, gMusixmatchTokenCacheLoaded;
static NSString *gMusixmatchUserToken, *gDateLyricsMusixmatchCustomUserToken;
static NSTimeInterval gMusixmatchTokenFetchedAt;
static NSUInteger gDateLyricsMusixmatchGeneration, gTokenGeneration;
static NSInteger gNextLookupID;
static BOOL gDateLyricsDebugLogging = NO;
static BOOL gPerformanceLogging;
static BOOL gDateLyricsMusixmatchEnabled = YES, gDateLyricsWordHighlighting = YES;
static BOOL gDateLyricsRelaxedMatching;
static NSInteger gDateLyricsRequestTimeout = DateLyricsDefaultRequestTimeout;
// failed lookups stay failed until the user moves to another track and back.
static const NSTimeInterval kDLCStickyFailure = 1.0e12;
// a service that is down for longer than this is not worth keeping a lookup open for.
static const NSTimeInterval kDLCLongestRetryWait = 8;
// read and written on glyricsqueue; only the path monitor decides it, never a single failed request.
static BOOL gDLCOnline = YES, gDLCLowData;
static BOOL DLCErrorIsOffline(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
    return error.code == NSURLErrorNotConnectedToInternet || error.code == NSURLErrorDataNotAllowed ||
           error.code == NSURLErrorInternationalRoamingOff || error.code == NSURLErrorCallIsActive;
}
// clients in this process ask again for a song that ended offline.
static void DLCSetOnline(BOOL online) {
    BOOL returned = online && !gDLCOnline;
    gDLCOnline = online;
    if (returned) dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:@"com.shalamand3r.corelyrics/ConnectionReturned" object:nil];
    });
}
static void DLCStartReachability(void) {
#ifndef CORELYRICS_TESTING
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static nw_path_monitor_t monitor;
        monitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(monitor, gLyricsQueue);
        nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
            gDLCLowData = nw_path_is_constrained(path);
            DLCSetOnline(nw_path_get_status(path) != nw_path_status_unsatisfied);
        });
        nw_path_monitor_start(monitor);
    });
#endif
}
static NSArray<NSString *> *gDateLyricsProviderOrder;
static NSDictionary *gSavedProviderPreferences;

static NSString *DLCCacheRoot(void);
static NSData *DLCReadTokenCache(void);
static void DLCLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void DLCPruneCache(void);
static void DLCPruneCacheHourly(void);
static BOOL DLCPublishLines(NSInteger lookupID, NSArray<DLCoreLine *> *lines, BOOL relaxed);
static void DLCFinishTask(DLCoreProviderTask *task, NSString *reason);
static void DLCCompleteLookup(DLCoreLookup *lookup, NSString *reason);
static void DLCFillProviders(DLCoreLookup *lookup);
static void DLCArmHedge(DLCoreLookup *lookup);
static void DLCCancelLookup(DLCoreLookup *lookup);
static NSArray *DLCFetchConfiguration(void);
static void DateLyricsAssignCharacterRanges(DLCoreLine *line) { (void)line; }
static BOOL DateLyricsMusixmatchServiceEnabled(void) { return [gDateLyricsProviderOrder containsObject:@"musixmatch"]; }
static NSArray *DateLyricsActiveProviders(void) { return gDateLyricsMusixmatchEnabled ? gDateLyricsProviderOrder : @[]; }
#include "ProviderText.inc"
#include "ProviderHealth.inc"
#include "ProviderPipeline.inc"

@implementation DLLyricsTrack
+ (instancetype)trackWithTitle:(NSString *)title artist:(NSString *)artist duration:(NSTimeInterval)duration {
    DLLyricsTrack *track = [self new];
    track.title = title ?: @""; track.artist = artist ?: @""; track.album = @"";
    track.duration = isfinite(duration) && duration > 0 ? duration : 0;
    return track;
}
- (id)copyWithZone:(NSZone *)zone {
    DLLyricsTrack *track = [self.class trackWithTitle:self.title artist:self.artist duration:self.duration];
    track.album = self.album; track.catalogID = self.catalogID;
    track.hasNativeLineTiming = self.hasNativeLineTiming;
    return track;
}
- (NSString *)cacheKey {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@[
        DateLyricsMusixmatchNormalizedString(self.title), DateLyricsMusixmatchNormalizedString(self.artist),
        @(isfinite(self.duration) && self.duration > 0 ? round(self.duration) : 0)] options:0 error:nil];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *key = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [key appendFormat:@"%02x", digest[i]];
    return key;
}
@end

static NSString *DLCXMLText(NSString *text) {
    // nearly every word has nothing to clean or escape.
    static NSCharacterSet *special;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSMutableCharacterSet characterSetWithCharactersInString:@"&<>\"'"];
        [set addCharactersInRange:NSMakeRange(0, 0x20)]; [set addCharactersInRange:NSMakeRange(0xfffe, 2)];
        special = [set copy];
    });
    if (text && [text rangeOfCharacterFromSet:special].location == NSNotFound) return text;
    NSMutableString *safe = [NSMutableString stringWithCapacity:text.length];
    for (NSUInteger index = 0; index < text.length; index++) {
        unichar character = [text characterAtIndex:index];
        if ((character < 0x20 && character != '\t' && character != '\n' && character != '\r') || character >= 0xfffe) continue;
        [safe appendFormat:@"%C", character];
    }
    text = safe;
    for (NSArray *pair in @[@[@"&", @"&amp;"], @[@"<", @"&lt;"], @[@">", @"&gt;"], @[@"\"", @"&quot;"], @[@"'", @"&apos;"]])
        text = [text stringByReplacingOccurrencesOfString:pair[0] withString:pair[1]];
    return text ?: @"";
}
// a bracket can be all that stands between two words. whether a space takes the place of the ones in `range`:
// not before a comma, after a hyphen, or inside one word, as in "(be)cause" and "runnin(g)".
static BOOL DateLyricsBracketLeavesSpace(NSString *text, NSRange range) {
    if (!range.location || NSMaxRange(range) >= text.length) return NO;
    NSCharacterSet *letters = NSCharacterSet.alphanumericCharacterSet, *blank = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSCharacterSet *opens = [NSCharacterSet characterSetWithCharactersInString:@"([\uFF08\uFF3B"], *quotes = [NSCharacterSet characterSetWithCharactersInString:@"'\"\u2018\u2019\u201C\u201D"];
    unichar before = [text characterAtIndex:range.location - 1], after = [text characterAtIndex:NSMaxRange(range)];
    BOOL opening = [opens characterIsMember:[text characterAtIndex:NSMaxRange(range) - 1]];
    if ([blank characterIsMember:before] || [blank characterIsMember:after]) return NO;
    if (![letters characterIsMember:after] && !(opening && ([quotes characterIsMember:after] || after == 0xBF || after == 0xA1))) return NO;
    if ([@"-\u2010\u2011\u2013\u2014/\u201C\u2018\u00BF\u00A1" rangeOfString:[NSString stringWithCharacters:&before length:1]].length) return NO;
    // a quote that opens belongs to the word after it.
    if ([quotes characterIsMember:before] && (range.location < 2 || [blank characterIsMember:[text characterAtIndex:range.location - 2]])) return NO;
    if (![letters characterIsMember:before] || ![letters characterIsMember:after]) return YES;
    if (opening) {
        NSUInteger close = NSMaxRange(range) + 1;
        return !(range.length == 1 && close < text.length && [@")]\uFF09\uFF3D" rangeOfString:[text substringWithRange:NSMakeRange(close, 1)]].length &&
                 (close + 1 == text.length || ![letters characterIsMember:[text characterAtIndex:close + 1]]));
    }
    NSUInteger open = range.location;
    while (open && range.location - open < 3 && ![opens characterIsMember:[text characterAtIndex:open - 1]]) open--;
    BOOL part = open && range.length == 1 && range.location - open < 3 && [NSCharacterSet.lowercaseLetterCharacterSet characterIsMember:after] &&
        (open == 1 || [blank characterIsMember:[text characterAtIndex:open - 2]]);
    return !part;
}
// what stands between two words of one voice once the other voice is out: one comma or the like stays
// with the word before it, and quotes with nothing left between them go.
static NSString *DLCJoin(NSMutableArray<NSDictionary *> *voice, NSString *gap) {
    NSCharacterSet *blank = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *closing = @",.!?;:\u2026\u3001\u3002\uFF0C\uFF01\uFF1F\uFF1B\uFF1A", *quotes = @"\"'\u201C\u201D\u2018\u2019";
    NSMutableString *signs = [NSMutableString string], *rest = [NSMutableString string];
    BOOL over = NO;
    for (NSUInteger i = 0; i < gap.length; i++) {
        unichar c = [gap characterAtIndex:i];
        NSString *sign = [gap substringWithRange:NSMakeRange(i, 1)];
        if ([blank characterIsMember:c]) { over = signs.length > 0; continue; }
        if ([closing containsString:sign]) { if (!over && !rest.length) [signs appendString:sign]; continue; }
        if (rest.length && [quotes containsString:sign] && [quotes containsString:[rest substringFromIndex:rest.length - 1]]) [rest deleteCharactersInRange:NSMakeRange(rest.length - 1, 1)];
        else if (![rest hasSuffix:sign]) [rest appendString:sign];
    }
    NSString *before = voice.lastObject[@"t"];
    if (signs.length && before.length && ![closing containsString:[before substringFromIndex:before.length - 1]]) {
        NSMutableDictionary *last = [voice.lastObject mutableCopy];
        last[@"t"] = [before stringByAppendingString:signs];
        voice[voice.count - 1] = last;
    }
    return rest;
}

// the words of a line as apple music takes them: the main voice and the background vocals apart, those without brackets.
// everything in brackets is a background vocal, also when a service does not say so.
static NSArray<NSArray<NSDictionary *> *> *DLCVoices(NSArray<NSDictionary *> *words) {
    NSCharacterSet *blank = NSCharacterSet.whitespaceAndNewlineCharacterSet, *alphanumeric = NSCharacterSet.alphanumericCharacterSet;
    NSString *closing = @",.!?;:\u2026\u3001\u3002\uFF0C\uFF01\uFF1F\uFF1B\uFF1A";
    NSMutableString *source = [NSMutableString string];
    NSMutableIndexSet *adlib = [NSMutableIndexSet indexSet];
    for (NSDictionary *word in words) {
        [source appendString:word[@"s"] ?: @""];
        if ([DateLyricsJSONNumber(word[@"bg"]) boolValue]) [adlib addIndexesInRange:NSMakeRange(source.length, [word[@"t"] length])];
        [source appendString:word[@"t"] ?: @""];
    }
    NSString *plain = source; // chinese, japanese and korean lyrics write brackets at full width
    for (NSString *wide in @[@"\uFF08(", @"\uFF09)", @"\uFF3B[", @"\uFF3D]"]) plain = [plain stringByReplacingOccurrencesOfString:[wide substringToIndex:1] withString:[wide substringFromIndex:1]];
    for (NSValue *range in DateLyricsBracketedRanges(plain, NO)) [adlib addIndexesInRange:range.rangeValue];
    if (!adlib.count) return @[words, @[]];
    // a word with letters outside of the brackets is the main voice's. what stands between two ad-libs is theirs.
    NSMutableIndexSet *behind = [NSMutableIndexSet indexSet];
    NSUInteger at = 0;
    for (NSUInteger i = 0; i < words.count; i++) {
        NSRange before = NSMakeRange(at, [words[i][@"s"] length]), letters = NSMakeRange(NSMaxRange(before), [words[i][@"t"] length]);
        at = NSMaxRange(letters);
        BOOL main = ![adlib intersectsIndexesInRange:letters];
        for (NSUInteger k = letters.location; !main && k < at; k++) main = ![adlib containsIndex:k] && [alphanumeric characterIsMember:[source characterAtIndex:k]];
        if (main) continue;
        [behind addIndex:i];
        if (i && [behind containsIndex:i - 1]) [adlib addIndexesInRange:before];
    }
    if (behind.count == words.count) [adlib addIndexesInRange:NSMakeRange(0, source.length)];
    BOOL (^gone)(NSUInteger) = ^BOOL(NSUInteger i) { return [adlib containsIndex:i] && [@"()[]\uFF08\uFF09\uFF3B\uFF3D" rangeOfString:[source substringWithRange:NSMakeRange(i, 1)]].length > 0; };
    NSString *(^kept)(NSUInteger) = ^NSString *(NSUInteger i) { // one letter, or what takes the place of a bracket
        if (!gone(i)) return [source substringWithRange:NSMakeRange(i, 1)];
        NSUInteger next = i + 1;
        while (next < source.length && gone(next)) next++;
        return i && !gone(i - 1) && DateLyricsBracketLeavesSpace(source, NSMakeRange(i, next - i)) ? @" " : @"";
    };
    NSArray<NSMutableArray<NSDictionary *> *> *voices = @[[NSMutableArray array], [NSMutableArray array]];
    NSArray<NSMutableString *> *gaps = @[[NSMutableString string], [NSMutableString string]];
    BOOL apart[2] = {NO, NO}; // the other voice came in between
    at = 0;
    for (NSUInteger i = 0; i < words.count; i++) {
        NSUInteger mine = [behind containsIndex:i], start = at + [words[i][@"s"] length], end = start + [words[i][@"t"] length];
        for (; at < start; at++) {
            NSUInteger whose = [adlib containsIndex:at];
            [gaps[whose] appendString:kept(at)];
            [gaps[!whose] appendString:@" "]; apart[!whose] = YES;
        }
        NSMutableString *text = [NSMutableString string], *gap = gaps[mine];
        for (; at < end; at++) [text appendString:kept(at)];
        [gaps[!mine] appendString:@" "]; apart[!mine] = YES;
        NSString *trimmed = [text stringByTrimmingCharactersInSet:blank];
        if (!trimmed.length) { [gap appendString:text]; continue; }
        if ([blank characterIsMember:[text characterAtIndex:0]]) [gap appendString:@" "];
        NSMutableArray<NSDictionary *> *voice = voices[mine];
        NSString *separator;
        if (apart[mine]) {
            NSString *rest = DLCJoin(voice, gap);
            BOOL sign = !rest.length && [closing containsString:[trimmed substringToIndex:1]];
            separator = !voice.count || sign ? rest : [@" " stringByAppendingString:rest];
        } else {
            NSString *signs = [gap stringByTrimmingCharactersInSet:blank];
            separator = !voice.count ? signs : signs.length ? [gap copy] : gap.length ? @" " : @"";
        }
        NSMutableDictionary *copy = [words[i] mutableCopy];
        copy[@"s"] = separator; copy[@"t"] = trimmed; copy[@"bg"] = @(mine > 0);
        [voice addObject:copy];
        [gap setString:[blank characterIsMember:[text characterAtIndex:text.length - 1]] ? @" " : @""];
        apart[mine] = NO;
    }
    for (NSUInteger i = 0; i < 2; i++) {
        if (!voices[i].count) continue;
        NSString *signs = apart[i] ? DLCJoin(voices[i], gaps[i]) : [gaps[i] stringByTrimmingCharactersInSet:blank];
        if (!signs.length) continue;
        if ([@"-\u2013\u2014" containsString:[signs substringToIndex:1]] && [blank characterIsMember:[gaps[i] characterAtIndex:0]]) signs = [@" " stringByAppendingString:signs];
        NSMutableDictionary *last = [voices[i].lastObject mutableCopy];
        last[@"t"] = [last[@"t"] stringByAppendingString:signs];
        voices[i][voices[i].count - 1] = last;
    }
    return voices;
}
/// who sings a line, or nil for the main singer and for marks apple does not use
static NSString *DLCLineSinger(NSDictionary *line) {
    NSString *singer = DateLyricsJSONString(line[@"singer"]);
    return [singer rangeOfString:@"^v[1-9][0-9]{0,4}$" options:NSRegularExpressionSearch].length && ![singer isEqualToString:@"v1"] ? singer : nil;
}
static NSString *DLCLineSingerType(NSDictionary *line) {
    NSString *type = DateLyricsJSONString(line[@"singerType"]);
    return [@[@"person", @"group", @"other"] containsObject:type ?: @""] ? type : @"person";
}
@implementation DLLyricsResult
- (NSData *)TTMLData {
    double duration = 0;
    for (NSDictionary *line in self.lines) duration = MAX(duration, [line[@"end"] doubleValue]);
    NSMutableString *singers = [NSMutableString string]; NSMutableSet *named = [NSMutableSet set];
    for (NSDictionary *line in self.lines) {
        NSString *singer = DLCLineSinger(line);
        if (!singer || [named containsObject:singer]) continue;
        [named addObject:singer];
        [singers appendFormat:@"<ttm:agent type=\"%@\" xml:id=\"%@\"/>", DLCLineSingerType(line), singer];
    }
    NSMutableString *xml = [NSMutableString stringWithFormat:@"<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" xml:lang=\"und\" itunes:timing=\"%@\"><head><metadata><ttm:agent type=\"person\" xml:id=\"v1\"/>%@</metadata></head><body dur=\"%.3f\"><div begin=\"0.000\" end=\"%.3f\">", self.hasWordTiming ? @"Word" : @"Line", singers, duration, duration];
    NSUInteger index = 0;
    for (NSDictionary *line in self.lines) {
        [xml appendFormat:@"<p begin=\"%.3f\" end=\"%.3f\" itunes:key=\"L%lu\" ttm:agent=\"%@\">", [line[@"begin"] doubleValue], [line[@"end"] doubleValue], (unsigned long)++index, DLCLineSinger(line) ?: @"v1"];
        NSArray *words = line[@"words"];
        if (!words.count) [xml appendString:DLCXMLText(line[@"text"])];
        NSArray<NSArray<NSDictionary *> *> *voices = words.count ? DLCVoices(words) : nil;
        NSArray<NSDictionary *> *main = voices.firstObject, *background = voices.lastObject;
        // the one that starts comes first, as in apple's own files.
        BOOL ahead = main.count && background.count && [background.firstObject[@"b"] doubleValue] < [main.firstObject[@"b"] doubleValue];
        for (NSArray<NSDictionary *> *voice in ahead ? @[background, main] : @[main ?: @[], background ?: @[]]) {
            if (!voice.count) continue;
            if (main.count && background.count && voice == (ahead ? main : background)) [xml appendString:@" "];
            if (voice == background) [xml appendString:@"<span ttm:role=\"x-bg\">"];
            for (NSDictionary *word in voice) {
                [xml appendString:DLCXMLText(word[@"s"] ?: @"")];
                [xml appendFormat:@"<span begin=\"%.3f\" end=\"%.3f\">%@</span>", [word[@"b"] doubleValue], [word[@"e"] doubleValue], DLCXMLText(word[@"t"])];
            }
            if (voice == background) [xml appendString:@"</span>"];
        }
        [xml appendString:@"</p>"];
    }
    [xml appendString:@"</div></body></tt>"];
    return [xml dataUsingEncoding:NSUTF8StringEncoding];
}
@end
@implementation DLLyricsSubscription
- (void)cancel {
    dispatch_block_t cancellation;
    @synchronized (self) { cancellation = self.cancellation; self.cancellation = nil; }
    if (cancellation) cancellation();
}
- (void)dealloc { [self cancel]; }
@end

static NSString *DLCCacheRoot(void) {
#ifdef CORELYRICS_TESTING
    NSString *test = NSProcessInfo.processInfo.environment[@"CORELYRICS_TEST_CACHE"];
    NSCAssert(test.length, @"Test cache directory is required");
    return test;
#else
    // music's folder moves only when music is reinstalled, so ask again only when it is gone.
    static NSString *library;
    @synchronized (DLLyricsEngine.class) {
        if (library && access(library.fileSystemRepresentation, F_OK) == 0) return [library stringByAppendingPathComponent:@"CoreLyrics"];
        NSString *music = DLCMusicCacheDirectory(NSClassFromString(@"LSApplicationProxy"));
        if (music.length) library = music.stringByDeletingLastPathComponent;
        return music ?: DLCLocalCacheDirectory();
    }
#endif
}
static NSString *DLCCachePath(DLLyricsTrack *track) { return [DLCCacheRoot() stringByAppendingPathComponent:[track.cacheKey stringByAppendingString:@".json"]]; }
static NSData *DLCReadTokenCache(void) {
    NSString *music = DLCMusicCacheDirectory(NSClassFromString(@"LSApplicationProxy"));
    NSMutableArray *roots = [NSMutableArray arrayWithArray:@[DLCCacheRoot(),
        @"/var/mobile/Library/CoreLyrics", @"/var/jb/var/mobile/Library/CoreLyrics",
        @"/var/mobile/Library/DateLyrics", @"/var/jb/var/mobile/Library/DateLyrics",
        @"/var/mobile/Library/DateLyrics/External"]];
    if (music.length) [roots addObject:[music.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"DateLyrics"]];
    for (NSString *root in roots) {
        if (!root.length) continue;
        NSString *path = [root stringByAppendingPathComponent:@"musixmatch-token.json"];
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (![attributes.fileType isEqualToString:NSFileTypeRegular] || attributes.fileSize > 8192) continue;
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length) return data;
    }
    return nil;
}
static void DLCLog(NSString *format, ...) {
    va_list arguments; va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments]; va_end(arguments);
    CLDiagnosticAppend(DLCCacheRoot(), @"CoreLyrics", NO, message);
}
static double DLCProcessCPU(void) {
    struct rusage usage; if (getrusage(RUSAGE_SELF, &usage) != 0) return 0;
    return usage.ru_utime.tv_sec + usage.ru_utime.tv_usec/1e6 + usage.ru_stime.tv_sec + usage.ru_stime.tv_usec/1e6;
}
static void DLCPerformance(NSString *event, DLCoreLookup *lookup) {
    if (!gPerformanceLogging) return;
    CLDiagnosticAppend(DLCCacheRoot(), @"CoreLyrics", YES,
        [NSString stringWithFormat:@"event=%@ elapsed=%.3f activeProviders=%lu subscribers=%lu lines=%lu words=%d requests=%lu retries=%lu processCpuDelta=%.6f", event,
            lookup.startedAt > 0 ? CACurrentMediaTime() - lookup.startedAt : 0,
            (unsigned long)lookup.tasks.count, (unsigned long)lookup.subscribers.count,
            (unsigned long)lookup.result.lines.count, lookup.result.hasWordTiming, (unsigned long)lookup.requestCount, (unsigned long)lookup.retryRound, lookup.startedCPU > 0 ? MAX(0, DLCProcessCPU()-lookup.startedCPU) : 0]);
}
static NSArray *DLCValidatedLines(id raw) {
    if (![raw isKindOfClass:NSArray.class] || ![raw count] || [raw count] > 4000) return nil;
    NSMutableArray *lines = [NSMutableArray array];
    for (id value in raw) {
        NSDictionary *line = DateLyricsJSONDictionary(value);
        double begin = DateLyricsJSONDouble(line[@"begin"], -1), end = DateLyricsJSONDouble(line[@"end"], -1);
        NSString *text = DateLyricsJSONString(line[@"text"]);
        if (!text.length || text.length > 8192 || begin < 0 || end <= begin) return nil;
        NSMutableDictionary *valid = [@{@"begin":@(begin), @"end":@(end), @"text":text} mutableCopy];
        id rawWords = line[@"words"];
        if (rawWords && ![rawWords isKindOfClass:NSArray.class]) return nil;
        NSMutableArray *words = [NSMutableArray array]; NSMutableString *assembled = [NSMutableString string];
        if ([rawWords count] > 4000) return nil;
        for (id item in rawWords) {
            NSDictionary *word = DateLyricsJSONDictionary(item);
            NSString *fragment = DateLyricsJSONString(word[@"t"]), *separator = DateLyricsJSONString(word[@"s"]) ?: @"";
            double b = DateLyricsJSONDouble(word[@"b"], -1), e = DateLyricsJSONDouble(word[@"e"], -1);
            if (!fragment.length || b < begin || e <= b || e > end) return nil;
            // Reject an impossible reconstruction before allocating oversized intermediate text.
            NSUInteger remaining = text.length - assembled.length;
            if (separator.length > remaining || fragment.length > remaining - separator.length) return nil;
            [assembled appendString:separator]; [assembled appendString:fragment];
            [words addObject:@{@"b":@(b), @"e":@(e), @"t":fragment, @"s":separator, @"bg":@([DateLyricsJSONNumber(word[@"bg"]) boolValue])}];
        }
        if (words.count) {
            if (![assembled isEqualToString:text]) return nil;
            valid[@"words"] = words;
        }
        if (DLCLineSinger(line)) { valid[@"singer"] = DLCLineSinger(line); valid[@"singerType"] = DLCLineSingerType(line); }
        [lines addObject:valid];
    }
    return lines;
}
// a cache entry holds the lyrics, if any, and what each service last said about the song.
static NSDictionary *DLCReadEntry(DLLyricsTrack *track) {
    NSString *path = DLCCachePath(track);
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (![attributes.fileType isEqualToString:NSFileTypeRegular] || attributes.fileSize > 4 * 1024 * 1024) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *json = data ? DateLyricsJSONDictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) : nil;
    return [DateLyricsJSONString(json[@"key"]) isEqualToString:track.cacheKey] && [json[@"schema"] isEqual:@1] ? json : nil;
}
static DLLyricsResult *DLCEntryResult(NSDictionary *json) {
    NSArray *lines = DLCValidatedLines(json[@"lines"]);
    if (!lines.count || (!gDateLyricsRelaxedMatching && [DateLyricsJSONNumber(json[@"relaxed"]) boolValue])) return nil;
    DLLyricsResult *result = [DLLyricsResult new]; result.lines = lines;
    result.provider = DateLyricsJSONString(json[@"provider"]) ?: @"";
    result.relaxedMatch = [DateLyricsJSONNumber(json[@"relaxed"]) boolValue];
    result.savedOffline = [DateLyricsJSONNumber(json[@"saved"]) boolValue];
    result.otherLength = [DateLyricsJSONNumber(json[@"otherLength"]) boolValue];
    for (NSDictionary *line in lines) result.hasWordTiming |= [line[@"words"] count] > 0;
    return result;
}
// a copy of another length is better than nothing, but not better than apple's own lines.
static DLLyricsResult *DLCUsableResult(DLLyricsTrack *track, NSDictionary *entry) {
    DLLyricsResult *result = DLCEntryResult(entry);
    return result.otherLength && track.hasNativeLineTiming ? nil : result;
}
static DLLyricsResult *DLCReadCache(DLLyricsTrack *track) { return DLCUsableResult(track, DLCReadEntry(track)); }
// raise the number when matching improves, so songs that were refused before are looked up again.
static NSString *DLCSearchMode(void) { return gDateLyricsRelaxedMatching ? @"relaxed-2" : @"strict-2"; }
static NSDictionary *DLCSearchedServices(NSDictionary *entry) {
    NSDictionary *searched = DateLyricsJSONDictionary(entry[@"searched"]);
    return [DateLyricsJSONString(searched[@"mode"]) isEqualToString:DLCSearchMode()] ? DateLyricsJSONDictionary(searched[@"services"]) : nil;
}
static BOOL DLCAnsweredRecently(NSDictionary *services, NSString *provider) {
    NSArray *answer = DateLyricsJSONArray(services[provider]);
    if (answer.count != 2) return NO;
    double age = NSDate.date.timeIntervalSince1970 - DateLyricsJSONDouble(answer[0], 0);
    return age >= 0 && age < DateLyricsJSONDouble(answer[1], 0);
}
// a search on top of apple's lines is stricter, so its answers say nothing about a full search.
static NSString *DLCWordsOnlyKey(NSString *name) { return [name stringByAppendingString:@"/words"]; }
// the user's own musixmatch account may be shown more, so its answers are kept apart.
static NSString *DLCAnswerKey(NSString *provider) {
    return [provider isEqualToString:@"musixmatch"] && gDateLyricsMusixmatchCustomUserToken.length ? @"musixmatch/own" : provider;
}
static NSString *DLCMissKey(DLLyricsTrack *track) { return track.hasNativeLineTiming ? DLCWordsOnlyKey(track.cacheKey) : track.cacheKey; }
static BOOL DLCFailedAlready(DLLyricsTrack *track) {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    return [gRetryAfter[track.cacheKey] doubleValue] > now || [gRetryAfter[DLCMissKey(track)] doubleValue] > now;
}
// the services that could still improve what is known about a song.
static NSArray<NSString *> *DLCProvidersToAsk(DLLyricsTrack *track, DLLyricsResult *cached, NSDictionary *services) {
    BOOL wordsOnly = cached || track.hasNativeLineTiming;
    NSMutableArray *providers = [NSMutableArray array];
    // words must come from a copy of the same length. without a length nothing could be accepted.
    if (wordsOnly && track.duration <= 0) return providers;
    for (NSString *provider in DateLyricsActiveProviders()) {
        // once there are lines only word timing is left to find, and low data mode does without it.
        if (wordsOnly && (gDLCLowData || !DateLyricsProviderHasWordTiming(provider))) continue;
        NSString *key = DLCAnswerKey(provider);
        if (DLCAnsweredRecently(services, key) || (wordsOnly && DLCAnsweredRecently(services, DLCWordsOnlyKey(key)))) continue;
        [providers addObject:provider];
    }
    return providers;
}
static int DLCLockCache(NSString *root) {
    if (![NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil]) return -1;
    int lock = open([root stringByAppendingPathComponent:@".write-lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lock < 0) return -1;
    // ios can freeze the other app while it holds the lock, so never wait for it without a limit.
    for (NSUInteger attempt = 0; flock(lock, LOCK_EX | LOCK_NB) != 0; attempt++) {
        if (attempt >= 20 || (errno != EWOULDBLOCK && errno != EINTR)) { close(lock); return -1; }
        usleep(25000);
    }
    return lock;
}
static void DLCUnlockCache(int lock) { flock(lock, LOCK_UN); close(lock); }
static NSString *DLCCacheEpoch(void) {
    return [NSString stringWithContentsOfFile:[DLCCacheRoot() stringByAppendingPathComponent:@".fetch-generation"] encoding:NSUTF8StringEncoding error:nil] ?: @"0";
}
static void DLCAdvanceCacheEpoch(void) {
    [NSUUID.UUID.UUIDString writeToFile:[DLCCacheRoot() stringByAppendingPathComponent:@".fetch-generation"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
// saved lyrics also carry a file attribute, so cleaning up does not have to open every file.
static const char *const kDLCSavedAttribute = "com.shalamand3r.corelyrics.saved";
static void DLCMarkSaved(NSString *path, BOOL saved) {
    if (saved) setxattr(path.fileSystemRepresentation, kDLCSavedAttribute, "1", 1, 0, 0);
    else removexattr(path.fileSystemRepresentation, kDLCSavedAttribute, 0);
}
static BOOL DLCFileIsSaved(NSString *path) {
    if (getxattr(path.fileSystemRepresentation, kDLCSavedAttribute, NULL, 0, 0, 0) > 0) return YES;
    @autoreleasepool {
        NSDictionary *json = DateLyricsJSONDictionary([NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] ?: NSData.data options:0 error:nil]);
        if (![DateLyricsJSONNumber(json[@"saved"]) boolValue]) return NO;
    }
    DLCMarkSaved(path, YES);
    return YES;
}
static BOOL DLCWriteEntry(DLLyricsTrack *track, NSDictionary *json) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    NSString *path = DLCCachePath(track);
    if (data.length > 4 * 1024 * 1024 || ![data writeToFile:path options:NSDataWritingAtomic error:nil]) return NO;
    DLCMarkSaved(path, [DateLyricsJSONNumber(json[@"saved"]) boolValue]);
    return YES;
}
static NSMutableDictionary *DLCEntryForResult(DLLyricsTrack *track, DLLyricsResult *result) {
    return [@{@"schema":@1, @"key":track.cacheKey, @"title":track.title, @"artist":track.artist,
        @"duration":@(track.duration), @"provider":result.provider ?: @"", @"relaxed":@(result.relaxedMatch),
        @"saved":@(result.savedOffline), @"otherLength":@(result.otherLength), @"lines":result.lines ?: @[]} mutableCopy];
}
static BOOL DLCWriteCacheForEpoch(DLLyricsTrack *track, DLLyricsResult *result, BOOL preserveSaved, NSString *epoch) {
    int lock = DLCLockCache(DLCCacheRoot());
    if (lock < 0) return NO;
    if (epoch && ![epoch isEqual:DLCCacheEpoch()]) { DLCUnlockCache(lock); return NO; }
    NSDictionary *entry = DLCReadEntry(track);
    DLLyricsResult *existing = DLCEntryResult(entry);
    if (preserveSaved && existing.savedOffline) result.savedOffline = YES;
    if (existing.hasWordTiming && !result.hasWordTiming) {
        result.lines = existing.lines; result.provider = existing.provider;
        result.hasWordTiming = YES; result.relaxedMatch = existing.relaxedMatch; result.otherLength = existing.otherLength;
    }
    NSMutableDictionary *json = DLCEntryForResult(track, result);
    if (!result.hasWordTiming) json[@"searched"] = DateLyricsJSONDictionary(entry[@"searched"]);
    BOOL written = DLCWriteEntry(track, json);
    DLCUnlockCache(lock);
    return written;
}
// a service that had nothing better is left alone for a day, then for longer each time, up to two weeks.
static void DLCRecordAnswers(DLCoreLookup *lookup) {
    if (!lookup.answered.count || lookup.result.hasWordTiming) return;
    int lock = DLCLockCache(DLCCacheRoot());
    if (lock < 0) return;
    if (!lookup.cacheEpoch || [lookup.cacheEpoch isEqual:DLCCacheEpoch()]) {
        DLLyricsTrack *track = lookup.track;
        NSDictionary *entry = DLCReadEntry(track);
        // if saving the lines failed earlier, try once more. never remember "nothing found" instead of them.
        BOOL unsaved = lookup.result && !DLCEntryResult(entry);
        NSMutableDictionary *json = unsaved ? DLCEntryForResult(track, lookup.result) : [entry mutableCopy] ?: DLCEntryForResult(track, nil);
        NSMutableDictionary *services = [DLCSearchedServices(entry) mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSString *provider in lookup.answered) {
            NSString *key = track.hasNativeLineTiming ? DLCWordsOnlyKey(DLCAnswerKey(provider)) : DLCAnswerKey(provider);
            double last = DateLyricsJSONDouble(DateLyricsJSONArray(services[key]).lastObject, 0);
            services[key] = @[@(floor(NSDate.date.timeIntervalSince1970)), @(last > 0 ? MIN(last * 2, 14 * 86400.0) : 86400.0)];
        }
        json[@"searched"] = @{@"mode":DLCSearchMode(), @"services":services};
        DLCWriteEntry(track, json);
    }
    DLCUnlockCache(lock);
    DLCPruneCacheHourly();
}
static BOOL DLCWriteCache(DLLyricsTrack *track, DLLyricsResult *result, BOOL preserveSaved) {
    return DLCWriteCacheForEpoch(track, result, preserveSaved, nil);
}
static void DLCNotify(DLCoreLookup *lookup, BOOL finished, NSError *error) {
    DLLyricsResult *result = lookup.result;
    for (DLLyricsUpdate update in lookup.subscribers.allValues)
        dispatch_async(dispatch_get_main_queue(), ^{ update(result, finished, error); });
}
// All miss publication paths share expiry cleanup and a fixed memory bound.
static void DLCRecordMiss(NSString *key) {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    for (NSString *entry in gRetryAfter.allKeys)
        if ([gRetryAfter[entry] doubleValue] <= now) [gRetryAfter removeObjectForKey:entry];
    if (!gRetryAfter[key] && gRetryAfter.count >= 256) {
        NSString *oldest = [gRetryAfter keysSortedByValueUsingSelector:@selector(compare:)].firstObject;
        [gRetryAfter removeObjectForKey:oldest];
    }
    gRetryAfter[key] = @(kDLCStickyFailure);
}
#include "SharedLookup.inc"
static BOOL DLCPublishLines(NSInteger lookupID, NSArray<DLCoreLine *> *lines, BOOL relaxed) {
    DLCoreLookup *lookup = gLookupIDs[@(lookupID)];
    if (!lookup || !DLCSharedHasConsumers(lookup)) return NO;
    if (![lookup.cacheEpoch isEqual:DLCCacheEpoch()]) { DLCSharedAbort(lookup); return NO; }
    NSMutableArray *serialized = [NSMutableArray array];
    for (DLCoreLine *line in lines) {
        NSMutableDictionary *item = [@{@"begin":@(line.begin), @"end":@(line.end), @"text":line.text ?: @""} mutableCopy];
        NSMutableArray *words = [NSMutableArray array];
        for (DLCoreWord *word in line.words)
            [words addObject:@{@"b":@(word.begin), @"e":@(word.end), @"t":word.text ?: @"", @"s":word.separatorBefore ?: @"", @"bg":@(word.isBackground)}];
        if (words.count) item[@"words"] = words;
        if (line.singer) { item[@"singer"] = line.singer; item[@"singerType"] = line.singerType; }
        [serialized addObject:item];
    }
    NSArray *valid = DLCValidatedLines(serialized);
    if (!valid.count) return NO;
    DLLyricsResult *result = [DLLyricsResult new]; result.lines = valid; result.provider = lookup.tasks[@(lookupID)].provider ?: @"";
    result.relaxedMatch = relaxed; result.otherLength = lookup.tasks[@(lookupID)].otherLength; result.savedOffline = lookup.result.savedOffline;
    for (NSDictionary *line in valid) result.hasWordTiming |= [line[@"words"] count] > 0;
    if (lookup.result.hasWordTiming || (lookup.result && !result.hasWordTiming)) return NO;
    // words from a longer or shorter recording must not replace lines that fit.
    if (lookup.result && !lookup.result.otherLength && result.otherLength) return NO;
    lookup.result = result;
    lookup.hasPublishedLines = YES;
    DLCPerformance(result.hasWordTiming ? @"word-upgrade" : @"first-lines", lookup);
    BOOL written = DLCWriteCacheForEpoch(lookup.track, result, YES, lookup.cacheEpoch);
    if (!written && ![lookup.cacheEpoch isEqual:DLCCacheEpoch()]) { DLCSharedAbort(lookup); return NO; }
    if (written) {
        DLCSharedPublish(lookup, NO, nil);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.shalamand3r.corelyrics/CacheUpdated"), NULL, NULL, YES);
    }
    DLCNotify(lookup, NO, nil);
    for (DLCoreProviderTask *task in lookup.tasks.allValues) {
        task.hasUsableLines = YES;
        task.hasWordTiming = result.hasWordTiming;
    }
    DLCProviderHealthy(result.provider);
    if (result.hasWordTiming) DLCCompleteLookup(lookup, nil);
    DLCPruneCacheHourly();
    if (!result.hasWordTiming) {
        lookup.expandedWindow = NO; // the head start for words begins now, however long the lines took
        DLCArmHedge(lookup);
        // another line-only response cannot improve the result already on screen.
        for (DLCoreProviderTask *task in [lookup.tasks.allValues copy]) {
            if (!gDLCLowData && DateLyricsProviderHasWordTiming(task.provider)) continue;
            DateLyricsCancelProviderLookup(task.storeID);
            [lookup.tasks removeObjectForKey:@(task.storeID)];
            [gLookupIDs removeObjectForKey:@(task.storeID)];
        }
        DLCFillProviders(lookup);
    }
    return YES;
}
static void DLCCancelLookup(DLCoreLookup *lookup) {
    DLCPerformance(@"cancel-remaining", lookup);
    for (DLCoreProviderTask *task in lookup.tasks.allValues) {
        DateLyricsCancelProviderLookup(task.storeID);
        [gLookupIDs removeObjectForKey:@(task.storeID)];
    }
    [lookup.tasks removeAllObjects];
    DLCSharedClose(lookup);
    [gLookups removeObjectForKey:lookup.track.cacheKey];
}
static BOOL DLCScheduleRetry(DLCoreLookup *lookup) {
    if (lookup.retryRound >= 1 || !gDLCOnline || lookup.wasOffline || !lookup.retryProviders.count || lookup.result.hasWordTiming || !DLCSharedHasConsumers(lookup)) return NO;
    NSMutableArray<NSString *> *providers = [NSMutableArray array];
    NSTimeInterval now = CACurrentMediaTime(), earliest = DBL_MAX;
    for (NSString *provider in lookup.providers) {
        if (![lookup.retryProviders containsObject:provider]) continue;
        if (lookup.result.lines.count && !DateLyricsProviderHasWordTiming(provider)) continue;
        [providers addObject:provider];
        DLCProviderHealth *health = DLCHealth(provider);
        earliest = MIN(earliest, MAX(now, health.retryAt));
    }
    if (!providers.count) return NO;
    NSTimeInterval delay = MAX(2, earliest - now);
    // a service that is down for longer gets its chance with the next play instead of holding this lookup open.
    if (delay > kDLCLongestRetryWait) return NO;
    lookup.waitingForRetry = YES;
    ++lookup.retryRound; ++lookup.hedgeGeneration;
    lookup.providers = providers; lookup.nextProvider = 0;
    [lookup.retryProviders removeAllObjects];
    DateLyricsDebugLog(@"[Lookup:RETRY] scheduled round=%lu providers=%lu delay=%.1fs", (unsigned long)lookup.retryRound, (unsigned long)providers.count, delay);
    DLCPerformance(@"retry-scheduled", lookup);
    __weak DLCoreLookup *weakLookup = lookup;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), gLyricsQueue, ^{
        DLCoreLookup *active = weakLookup;
        if (!active || gLookups[active.track.cacheKey] != active) return;
        if (!DLCSharedHasConsumers(active)) { DLCCancelLookup(active); return; }
        active.waitingForRetry = NO; active.expandedWindow = NO;
        DLLyricsResult *cached = DLCReadCache(active.track);
        if (cached && (cached.hasWordTiming || !active.result)) {
            active.result = cached; active.hasPublishedLines = YES;
            DLCNotify(active, NO, nil);
            if (cached.hasWordTiming) { DLCCompleteLookup(active, nil); return; }
        }
        DLCPerformance(@"retry-start", active);
        DLCArmHedge(active); DLCFillProviders(active);
    });
    return YES;
}
static void DLCCompleteLookup(DLCoreLookup *lookup, NSString *reason) {
    if (!lookup || gLookups[lookup.track.cacheKey] != lookup) return;
    if (!lookup.result && !gDLCOnline) lookup.wasOffline = YES;
    if (lookup.waitingForRetry || DLCScheduleRetry(lookup)) return;
    DLCRecordAnswers(lookup);
    DLCSharedPublish(lookup, YES, reason);
    if (reason.length && !lookup.result && !lookup.wasOffline) DLCRecordMiss(DLCMissKey(lookup.track));
    NSError *error = reason.length && !lookup.result ? [NSError errorWithDomain:@"CoreLyrics" code:lookup.wasOffline ? 4 : 1 userInfo:@{NSLocalizedDescriptionKey:reason}] : nil;
    DLCPerformance(error ? @"finished-no-result" : @"finished", lookup);
    DateLyricsDebugLog(@"[Lookup:FINISH] result=%d transportFailure=%d", lookup.result != nil, lookup.hadTransportFailure);
    DLCNotify(lookup, YES, error);
    DLCCancelLookup(lookup);
    [lookup.subscribers removeAllObjects];
}
static void DLCArmHedge(DLCoreLookup *lookup) {
    if (lookup.expandedWindow) return;
    NSUInteger generation = ++lookup.hedgeGeneration;
    __weak DLCoreLookup *weakLookup = lookup;
    // two providers start immediately; a third joins only if work is still pending.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), gLyricsQueue, ^{
        DLCoreLookup *active = weakLookup;
        if (!active || gLookups[active.track.cacheKey] != active || active.hedgeGeneration != generation) return;
        DLCPerformance(@"start-overlap", active);
        active.expandedWindow = YES;
        DLCFillProviders(active);
    });
}
static void DLCFillProviders(DLCoreLookup *lookup) {
    if (gLookups[lookup.track.cacheKey] != lookup || lookup.waitingForRetry || DLCSharedIsFollower(lookup)) return;
    // keep existing word requests, but give their fast upgrade a head start before adding more.
    NSUInteger limit = lookup.expandedWindow ? 3 : (lookup.hasPublishedLines ? 1 : 2);
    // a service that times out may be blocked or down, or the connection may be dead. wait for the
    // others already asked, then ask the rest. only when all of them stay silent is it the connection.
    BOOL silent = lookup.timeouts && !lookup.answered.count && !lookup.result;
    if (silent && lookup.tasks.count) return;
    if (lookup.wasOffline) {
        lookup.nextProvider = lookup.providers.count;
        [lookup.retryProviders removeAllObjects];
    }
    BOOL native = lookup.track.hasNativeLineTiming;
    while (lookup.tasks.count < limit && lookup.nextProvider < lookup.providers.count) {
        NSString *provider = lookup.providers[lookup.nextProvider++];
        if ((lookup.result.lines.count || native) && (gDLCLowData || lookup.track.duration <= 0 || !DateLyricsProviderHasWordTiming(provider))) continue;
        DLCoreProviderTask *task = [DLCoreProviderTask new]; task.storeID = ++gNextLookupID;
        task.title = lookup.track.title; task.artist = lookup.track.artist; task.album = lookup.track.album;
        task.duration = lookup.track.duration;
        // apple's own line timing only leaves room for words, and those must come from the same recording.
        task.appleTier = native ? DateLyricsSyncTierLine : DateLyricsSyncTierNone;
        task.hasUsableLines = lookup.result.lines.count > 0 || native; task.hasWordTiming = lookup.result.hasWordTiming;
        task.musixmatchGeneration = gDateLyricsMusixmatchGeneration; task.taskID = NSUUID.UUID.UUIDString;
        task.provider = provider;
        if (!DLCProviderAcquire(provider, task.taskID)) {
            lookup.hadTransportFailure = YES;
            [lookup.retryProviders addObject:provider];
            DateLyricsDebugLog(@"[Provider:COOLDOWN] skipped provider=%@", provider);
            continue;
        }
        lookup.tasks[@(task.storeID)] = task; gLookupIDs[@(task.storeID)] = lookup;
        gMusixmatchPendingTaskIDs[@(task.storeID)] = task.taskID;
        DateLyricsStartProvider(task);
        if (gLookups[lookup.track.cacheKey] != lookup) return;
    }
    if (lookup.tasks.count) return;
    if (silent && lookup.timeouts >= 2 && !lookup.retryProviders.count) lookup.wasOffline = YES;
    DLCCompleteLookup(lookup, lookup.result ? nil : (lookup.failureReason ?: @"All lyric providers exhausted"));
}
static void DLCFinishTask(DLCoreProviderTask *task, NSString *reason) {
    if (!DateLyricsMusixmatchTaskIsCurrent(task)) return;
    DLCoreLookup *lookup = gLookupIDs[@(task.storeID)];
    DateLyricsDebugLog(@"[Provider:FINISH] request=%ld provider=%@ failed=%d transportFailure=%d", (long)task.storeID, task.provider, reason.length > 0, task.hadTransportFailure);
    lookup.hadTransportFailure |= task.hadTransportFailure;
    lookup.wasOffline |= task.wasOffline;
    if (task.answered && !task.unclear && !task.hadTransportFailure && !task.wasOffline) [lookup.answered addObject:task.provider];
    // asking again right after a timeout only repeats the wait.
    if (task.timedOut) ++lookup.timeouts;
    else if (task.hadTransportFailure) [lookup.retryProviders addObject:task.provider];
    if (!task.hadTransportFailure && !task.wasOffline) DLCProviderHealthy(task.provider);
    if (reason.length) lookup.failureReason = reason;
    DateLyricsCancelProviderLookup(task.storeID);
    [lookup.tasks removeObjectForKey:@(task.storeID)]; [gLookupIDs removeObjectForKey:@(task.storeID)];
    DLCFillProviders(lookup);
}

static id DLCPreference(NSString *key) {
    // one provider-settings domain keeps the sister tweaks consistent.
    return DLLyricsPreferenceValue(@"com.shalamand3r.datelyrics", key, gSavedProviderPreferences);
}
static BOOL DLCPreferenceBool(NSString *key, BOOL fallback) {
    id value = DLCPreference(key);
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : fallback;
}
static void DLCLoadPreferences(void) {
    gSavedProviderPreferences = DLLyricsSavedPreferences(@"com.shalamand3r.datelyrics");
    NSMutableArray *active = [NSMutableArray array];
    NSDictionary *keys = @{@"lrclib":@"LRCLIBEnabled", @"megalobiz":@"MegalobizEnabled", @"netease":@"NetEaseEnabled", @"qqmusic":@"QQMusicEnabled"};
    for (NSString *provider in DateLyricsSanitizedProviderOrder(DLCPreference(@"LyricsProviderOrder")))
        if (!keys[provider] || DLCPreferenceBool(keys[provider], YES)) [active addObject:provider];
    gDateLyricsProviderOrder = active;
    gDateLyricsMusixmatchEnabled = DLCPreferenceBool(@"MusixmatchEnabled", YES);
    gDateLyricsRelaxedMatching = DLCPreferenceBool(@"RelaxedMatching", NO);
    gDateLyricsRequestTimeout = DateLyricsSanitizedRequestTimeout(DLCPreference(@"LyricsRequestTimeout"));
    NSDictionary *bridge = DLLyricsSavedPreferences(@"com.shalamand3r.lyricbridge");
    id bridgeDebug = DLLyricsPreferenceValue(@"com.shalamand3r.lyricbridge", @"DebugLogging", bridge);
    gDateLyricsDebugLogging = DLCPreferenceBool(@"DebugLogging", NO) || ([bridgeDebug isKindOfClass:NSNumber.class] && [bridgeDebug boolValue]);
    gPerformanceLogging = gDateLyricsDebugLogging;
    NSString *token = DateLyricsJSONString(DLCPreference(@"MusixmatchUserToken"));
    token = [token stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![token ?: @"" isEqualToString:gDateLyricsMusixmatchCustomUserToken ?: @""]) {
        gDateLyricsMusixmatchCustomUserToken = token.length ? token : nil;
        gMusixmatchUserToken = nil; gMusixmatchTokenCacheLoaded = NO;
    }
}
static NSArray *DLCFetchConfiguration(void) {
    return @[gDateLyricsProviderOrder ?: @[], @(gDateLyricsMusixmatchEnabled),
        @(gDateLyricsRelaxedMatching), @(gDateLyricsRequestTimeout), gDateLyricsMusixmatchCustomUserToken ?: @""];
}
static void DLCPreferencesChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    [DLLyricsEngine.sharedEngine reloadPreferences];
}
static BOOL DLCCacheFilename(NSString *name) {
    if (name.length != 69 || ![name hasSuffix:@".json"]) return NO;
    return [[name substringToIndex:64] rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet].location == NSNotFound;
}
static const NSUInteger kDLCMaximumLyrics = 500, kDLCMaximumEmptyEntries = 1000;
// the lock is held while every file is looked at, so do it the quick way.
static BOOL DLCCacheFile(NSString *path, struct stat *info) {
    return lstat(path.fileSystemRepresentation, info) == 0 && S_ISREG(info->st_mode) && info->st_size <= 4 * 1024 * 1024;
}
static void DLCPruneCacheHourly(void) {
    static NSTimeInterval next;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now < next) return;
    next = now + 3600;
    DLCPruneCache();
}
static void DLCPruneCache(void) {
    NSString *root = DLCCacheRoot(); NSMutableArray *files = [NSMutableArray array];
    int lock = DLCLockCache(root);
    if (lock < 0) return;
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
        if (!DLCCacheFilename(name)) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        struct stat info;
        if (!DLCCacheFile(path, &info)) continue;
        [files addObject:@{@"path":path, @"date":@(info.st_mtimespec.tv_sec + info.st_mtimespec.tv_nsec / 1e9), @"size":@(info.st_size)}];
    }
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }];
    // entries without lyrics are a few hundred bytes, so they have a limit of their own.
    NSUInteger lyrics = 0, empty = 0;
    for (NSDictionary *file in files) {
        BOOL small = [file[@"size"] unsignedLongLongValue] < 1024;
        if (small ? ++empty <= kDLCMaximumEmptyEntries : ++lyrics <= kDLCMaximumLyrics) continue;
        if (!DLCFileIsSaved(file[@"path"])) [NSFileManager.defaultManager removeItemAtPath:file[@"path"] error:nil];
    }
    DLCUnlockCache(lock);
}
static void DLCInvalidateLookups(void) {
    ++gDateLyricsMusixmatchGeneration; ++gTokenGeneration;
    DateLyricsCancelAllProviderRequests();
    for (DLCProviderHealth *health in gProviderHealth.allValues) health.probeID = nil;
    [gMusixmatchPendingTaskIDs removeAllObjects]; [gMusixmatchTokenWaiters removeAllObjects];
    gMusixmatchTokenRequestInFlight = NO;
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
    for (DLCoreLookup *lookup in gLookups.allValues) { DLCSharedClose(lookup); lookup.result = nil; DLCNotify(lookup, YES, error); }
    [gLookups removeAllObjects]; [gLookupIDs removeAllObjects]; [gRetryAfter removeAllObjects];
}
static void DLCClearCacheFiles(NSString *root, BOOL keepSaved) {
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
        if (!DLCCacheFilename(name)) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        struct stat info;
        if (!DLCCacheFile(path, &info)) continue;
        if (keepSaved && DLCFileIsSaved(path)) continue;
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
}
static NSUInteger DLCCacheGeneration(id value) {
    return [value isKindOfClass:NSNumber.class] ? [value unsignedIntegerValue] : 0;
}
static void DLCApplyRequestedCacheReset(void) {
    NSUInteger requested = DLCCacheGeneration(DLCPreference(@"CacheGeneration"));
    NSString *root = DLCCacheRoot();
    int lock = DLCLockCache(root);
    if (lock < 0) return;
    NSString *marker = [root stringByAppendingPathComponent:@".cache-generation.plist"];
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:marker];
    NSUInteger processed = state ? DLCCacheGeneration(state[@"generation"]) :
        DLCCacheGeneration(DLCPreference(@"MusicProcessedCacheGeneration"));
    BOOL reset = requested > processed;
    if (reset) {
        DLCAdvanceCacheEpoch();
        DLCClearCacheFiles(root, NO);
    }
    if (!state || reset) [@{@"generation":@(MAX(requested, processed))} writeToFile:marker atomically:YES];
    DLCUnlockCache(lock);
    // another process may have cleared the files already; this one still has to forget its failed songs.
    static NSUInteger seen;
    static BOOL started;
    if (reset || (started && requested > seen)) DLCInvalidateLookups();
    seen = MAX(seen, requested); started = YES;
}
static void DLCCacheResetRequested(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    [DLLyricsEngine.sharedEngine reloadPreferences];
}
@implementation DLLyricsEngine
+ (instancetype)sharedEngine {
    static DLLyricsEngine *engine; static dispatch_once_t once;
    dispatch_once(&once, ^{
        engine = [DLLyricsEngine new];
        gLyricsQueue = dispatch_queue_create("com.shalamand3r.corelyrics.providers", DISPATCH_QUEUE_SERIAL);
        gLookups = [NSMutableDictionary dictionary]; gLookupIDs = [NSMutableDictionary dictionary]; gRetryAfter = [NSMutableDictionary dictionary];
        gMusixmatchPendingTaskIDs = [NSMutableDictionary dictionary]; gMusixmatchTokenWaiters = [NSMutableArray array];
        DLCLoadPreferences();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, DLCSharedChanged, CFSTR("com.shalamand3r.corelyrics/LookupUpdated"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        dispatch_async(gLyricsQueue, ^{ DLCApplyRequestedCacheReset(); });
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, DLCCacheResetRequested, CFSTR("com.shalamand3r.datelyrics/ClearCaches"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, DLCPreferencesChanged, CFSTR("com.shalamand3r.datelyrics/ReloadPrefs"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, DLCPreferencesChanged, CFSTR("com.shalamand3r.corelyrics/ReloadPrefs"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    });
    return engine;
}
- (DLLyricsSubscription *)fetchTrack:(DLLyricsTrack *)track client:(NSString *)client update:(DLLyricsUpdate)update {
    DLLyricsSubscription *subscription = [DLLyricsSubscription new];
    NSString *token = NSUUID.UUID.UUIDString;
    DLLyricsTrack *selection = [track copy]; NSString *key = selection.cacheKey;
    __weak DLLyricsSubscription *weakSubscription = subscription;
    DLLyricsUpdate delivery = ^(DLLyricsResult *result, BOOL finished, NSError *error) {
        DLLyricsSubscription *active = weakSubscription;
        BOOL deliver;
        @synchronized (active) { deliver = active.cancellation != nil; }
        if (deliver) update(result, finished, error);
    };
    subscription.cancellation = ^{
        dispatch_async(gLyricsQueue, ^{
            DLCoreLookup *lookup = gLookups[key];
            if (!lookup) return;
            [lookup.subscribers removeObjectForKey:token];
            if (!lookup.subscribers.count) {
                DLCSharedDropParticipant(lookup);
                if (!DLCSharedHasConsumers(lookup)) DLCCancelLookup(lookup);
            }
        });
    };
    dispatch_async(gLyricsQueue, ^{
        NSTimeInterval requestedAt = CACurrentMediaTime();
        DLLyricsSubscription *active = weakSubscription;
        @synchronized (active) { if (!active.cancellation) return; }
        if (!DateLyricsMusixmatchNormalizedString(selection.title).length || !DateLyricsMusixmatchNormalizedString(selection.artist).length) {
            dispatch_async(dispatch_get_main_queue(), ^{ delivery(nil, YES, [NSError errorWithDomain:@"CoreLyrics" code:2 userInfo:@{NSLocalizedDescriptionKey:@"Song title and artist are required."}]); });
            return;
        }
        // leaving a failed track and coming back is what re-arms its lookup.
        for (NSString *failedKey in [gRetryAfter.allKeys copy]) if (![failedKey hasPrefix:key]) [gRetryAfter removeObjectForKey:failedKey];
        static NSString *previousKey;
        static NSTimeInterval previousChange = -1000;
        BOOL skipping = previousKey && ![previousKey isEqualToString:key] && requestedAt - previousChange < 2;
        if (![previousKey isEqualToString:key]) { previousKey = key; previousChange = requestedAt; }
        DLCoreLookup *lookup = gLookups[key];
        NSMutableDictionary<NSString *, DLLyricsUpdate> *subscribers = [NSMutableDictionary dictionaryWithObject:delivery forKey:token];
        if (lookup && !lookup.result && lookup.track.hasNativeLineTiming && !selection.hasNativeLineTiming) {
            // the running search looks for words only, which is not enough for a client without lines of its own.
            [subscribers addEntriesFromDictionary:lookup.subscribers];
            [lookup.subscribers removeAllObjects];
            DLCCancelLookup(lookup);
            lookup = nil;
        }
        if (lookup) {
            lookup.subscribers[token] = delivery;
            DLCSharedAddParticipant(lookup);
            DLLyricsResult *current = lookup.result;
            if (current) dispatch_async(dispatch_get_main_queue(), ^{ delivery(current, NO, nil); });
            return;
        }
        NSDictionary *entry = DLCReadEntry(selection);
        DLLyricsResult *cached = DLCUsableResult(selection, entry);
        NSArray *providers = cached.hasWordTiming ? @[] : DLCProvidersToAsk(selection, cached, DLCSearchedServices(entry));
        DateLyricsDebugLog(@"[Cache:READ] hit=%d words=%d durationKnown=%d servicesToAsk=%lu", cached != nil, cached.hasWordTiming, selection.duration > 0, (unsigned long)providers.count);
        // nothing left to ask, or this song just failed: answer from the cache without a search.
        BOOL settled = !providers.count || DLCFailedAlready(selection);
        if (!settled) DLCStartReachability();
        if (settled || !gDLCOnline) {
            // offline is not a failure: do not try, do not show loading, and let the client ask again later.
            NSError *error = cached ? nil : settled ? [NSError errorWithDomain:@"CoreLyrics" code:3 userInfo:@{NSLocalizedDescriptionKey:@"No lyrics are available for this song."}] :
                [NSError errorWithDomain:@"CoreLyrics" code:4 userInfo:@{NSLocalizedDescriptionKey:@"Offline."}];
            dispatch_async(dispatch_get_main_queue(), ^{ for (DLLyricsUpdate waiting in subscribers.allValues) waiting(cached, YES, error); }); return;
        }
        lookup = [DLCoreLookup new]; lookup.startedAt = requestedAt; lookup.startedCPU = gPerformanceLogging ? DLCProcessCPU() : 0;
        lookup.track = selection; lookup.result = cached; lookup.providers = providers; lookup.subscribers = subscribers;
        lookup.tasks = [NSMutableDictionary dictionary];
        lookup.retryProviders = [NSMutableSet set]; lookup.answered = [NSMutableSet set];
        DLCPerformance(@"lookup-start", lookup);
        gLookups[key] = lookup;
        if (cached) DLCNotify(lookup, NO, nil);
        if (!skipping) { DLCSharedStart(lookup); return; }
        // someone is skipping through songs: search only for the one they stop at.
        __weak DLCoreLookup *weakLookup = lookup;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), gLyricsQueue, ^{
            DLCoreLookup *settledOn = weakLookup;
            if (settledOn && gLookups[key] == settledOn) DLCSharedStart(settledOn);
        });
    });
    return subscription;
}
- (void)cachedTrack:(DLLyricsTrack *)track completion:(void (^)(DLLyricsResult *))completion {
    DLLyricsTrack *selection = [track copy];
    dispatch_async(gLyricsQueue, ^{ DLLyricsResult *cached = DLCReadCache(selection); dispatch_async(dispatch_get_main_queue(), ^{ completion(cached); }); });
}
- (void)importCachedLines:(NSArray<NSDictionary *> *)lines forTrack:(DLLyricsTrack *)track relaxedMatch:(BOOL)relaxed {
    DLLyricsTrack *selection = [track copy]; NSArray *snapshot = [lines copy];
    dispatch_async(gLyricsQueue, ^{
        if (relaxed && !gDateLyricsRelaxedMatching) return;
        NSArray *valid = DLCValidatedLines(snapshot);
        if (!valid.count) return;
        DLLyricsResult *existing = DLCReadCache(selection);
        DLLyricsResult *result = [DLLyricsResult new]; result.lines = valid;
        result.provider = @"cached"; result.relaxedMatch = relaxed; result.savedOffline = existing.savedOffline;
        for (NSDictionary *line in valid) result.hasWordTiming |= [line[@"words"] count] > 0;
        if (existing.hasWordTiming || (existing && !result.hasWordTiming)) return;
        DLCWriteCache(selection, result, YES);
    });
}
- (void)setSavedOffline:(BOOL)saved forTrack:(DLLyricsTrack *)track completion:(void (^)(BOOL))completion {
    DLLyricsTrack *selection = [track copy];
    dispatch_async(gLyricsQueue, ^{
        DLLyricsResult *cached = DLCReadCache(selection); cached.savedOffline = saved;
        BOOL success = cached && DLCWriteCache(selection, cached, NO);
        DLCoreLookup *active = gLookups[selection.cacheKey];
        if (success && active.result) {
            DLLyricsResult *replacement = [DLLyricsResult new];
            replacement.lines = active.result.lines; replacement.provider = active.result.provider;
            replacement.hasWordTiming = active.result.hasWordTiming;
            replacement.relaxedMatch = active.result.relaxedMatch; replacement.otherLength = active.result.otherLength; replacement.savedOffline = saved;
            active.result = replacement;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(success); });
    });
}
- (void)clearCacheKeepingSaved:(BOOL)keepSaved completion:(dispatch_block_t)completion {
    dispatch_async(gLyricsQueue, ^{
        DLCInvalidateLookups();
        NSString *root = DLCCacheRoot();
        int lock = DLCLockCache(root);
        if (lock < 0) { dispatch_async(dispatch_get_main_queue(), completion); return; }
        DLCAdvanceCacheEpoch();
        DLCClearCacheFiles(root, keepSaved);
        DLCUnlockCache(lock);
        dispatch_async(dispatch_get_main_queue(), completion);
    });
}
- (void)reloadPreferences {
    dispatch_async(gLyricsQueue, ^{
        NSArray *previous = DLCFetchConfiguration();
        DLCLoadPreferences();
        if (![previous isEqual:DLCFetchConfiguration()]) DLCInvalidateLookups();
        DLCApplyRequestedCacheReset();
    });
}
@end
