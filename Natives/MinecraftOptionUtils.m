#import "MinecraftOptionUtils.h"
#import "environ.h"

@interface MinecraftOptionUtils ()
@property(nonatomic) NSString *optionsPath;
@property(nonatomic) NSMutableArray<NSString *> *lineList;
- (BOOL)loadWithError:(NSError **)error;
- (void)applyMCGuiScaleWithWidth:(int)width height:(int)height;
- (BOOL)saveWithError:(NSError **)error;
@end

@implementation MinecraftOptionUtils

+ (BOOL)setupOptionsAtGameDir:(NSString *)gameDir
                windowWidth:(int)width
               windowHeight:(int)height
           framebufferWidth:(int)framebufferWidth
          framebufferHeight:(int)framebufferHeight
                preferVulkan:(BOOL)preferVulkan
                        error:(NSError **)error {
    NSAssert(width > 0 && height > 0 && framebufferWidth > 0 && framebufferHeight > 0,
             @"Window and framebuffer dimensions must be positive");
    MinecraftOptionUtils *options = [MinecraftOptionUtils sharedInstance];
    options.optionsPath = [gameDir stringByAppendingPathComponent:@"options.txt"];
    if (![NSFileManager.defaultManager createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:error] ||
        ![options loadWithError:error]) {
        return NO;
    }
    [options applyMCGuiScaleWithWidth:framebufferWidth height:framebufferHeight];
    [options setKey:@"fullscreen" value:@"false"];
    [options setKey:@"overrideWidth" value:@(width).stringValue];
    [options setKey:@"overrideHeight" value:@(height).stringValue];
    if (preferVulkan) {
        [options setKey:@"preferredGraphicsBackend" value:@"\"vulkan\""];
    }
    // Default settings for performance
    [options setDefaultForKey:@"mipmapLevels" value:@"0"];
    [options setDefaultForKey:@"particles" value:@"1"];
    [options setDefaultForKey:@"renderDistance" value:@"2"];
    [options setDefaultForKey:@"simulationDistance" value:@"5"];
    return [options saveWithError:error];
}

+ (instancetype)sharedInstance {
    static MinecraftOptionUtils *sharedInstance = nil;
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        sharedInstance = [[MinecraftOptionUtils alloc] init];
    });

    return sharedInstance;
}

- (BOOL)loadWithError:(NSError **)error {
    NSAssert(self.optionsPath.length, @"optionsPath is not set");
    self.lineList = [NSMutableArray array];

    NSError *readError = nil;
    NSString *contents = [NSString stringWithContentsOfFile:self.optionsPath
                                                   encoding:NSUTF8StringEncoding
                                                      error:&readError];
    if (!contents) {
        if ([readError.domain isEqualToString:NSCocoaErrorDomain] &&
            (readError.code == NSFileReadNoSuchFileError || readError.code == NSFileNoSuchFileError)) {
            return YES;
        }
        if (error) *error = readError;
        return NO;
    }

    [contents enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        [self.lineList addObject:line];
    }];
    return YES;
}

- (void)ensureLoaded {
    NSAssert(self.lineList != nil, @"Uninitialized MinecraftOptionUtils");
}

- (void)setKey:(NSString *)key value:(NSString *)value {
    [self ensureLoaded];

    NSString *prefix = [key stringByAppendingString:@":"];

    for (NSUInteger i = 0; i < self.lineList.count; i++) {
        NSString *line = self.lineList[i];

        if ([line hasPrefix:prefix]) {
            self.lineList[i] = [NSString stringWithFormat:@"%@:%@", key, value];
            return;
        }
    }

    [self.lineList addObject:[NSString stringWithFormat:@"%@:%@", key, value]];
}

- (void)setDefaultForKey:(NSString *)key value:(NSString *)value {
    if ([self getValueForKey:key] == nil) {
        [self.lineList addObject:[NSString stringWithFormat:@"%@:%@", key, value]];
    }
}

- (nullable NSString *)getValueForKey:(NSString *)key {
    [self ensureLoaded];

    NSString *prefix = [key stringByAppendingString:@":"];

    for (NSString *line in self.lineList) {
        if ([line hasPrefix:prefix]) {
            NSRange range = [line rangeOfString:@":"];

            if (range.location != NSNotFound) {
                return [line substringFromIndex:range.location + 1];
            }
        }
    }

    return nil;
}

- (void)removeValueForKey:(NSString *)key {
    [self ensureLoaded];

    NSString *prefix = [key stringByAppendingString:@":"];

    NSIndexSet *indexes = [self.lineList indexesOfObjectsPassingTest:^BOOL(NSString *line, NSUInteger idx, BOOL *stop) {
        return [line hasPrefix:prefix];
    }];

    if (indexes.count > 0) {
        [self.lineList removeObjectsAtIndexes:indexes];
    }
}

- (void)updateMCGuiScale {
    NSError *error = nil;
    if (![self loadWithError:&error]) {
        NSLog(@"Could not load options.txt: %@", error);
    }
    [self applyMCGuiScaleWithWidth:windowWidth height:windowHeight];
    self.lineList = nil;
}

- (void)applyMCGuiScaleWithWidth:(int)width height:(int)height {
    guiScale = [self getValueForKey:@"guiScale"].intValue;

    int scale = MAX(MIN(width / 320, height / 240), 1);
    if(scale < guiScale || guiScale == 0){
        guiScale = scale;
    }
}

- (BOOL)saveWithError:(NSError **)error {
    [self ensureLoaded];
    NSString *result = [self.lineList componentsJoinedByString:@"\n"];
    BOOL success = [result writeToFile:self.optionsPath
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:error];
    self.lineList = nil;
    return success;
}

@end
