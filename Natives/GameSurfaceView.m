#import "GameSurfaceView.h"
#import "LauncherPreferences.h"
#import "PLProfiles.h"
#import "utils.h"

@interface GameSurfaceView()
@end

@interface GameMetalSurfaceView : GameSurfaceView
@end

@implementation GameMetalSurfaceView
+ (Class)layerClass {
    return CAMetalLayer.class;
}
@end

@implementation GameSurfaceView

- (instancetype)initWithFrame:(CGRect)frame useMetal:(BOOL)useMetal {
    return useMetal ? [[GameMetalSurfaceView alloc] initWithFrame:frame] : [self initWithFrame:frame];
}

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    self.layer.drawsAsynchronously = YES;
    self.layer.opaque = YES;

    return self;
}

+ (Class)layerClass {
    if ([[PLProfiles resolveKeyForCurrentProfile:@"renderer"] hasPrefix:@"libOSMesa"]) {
        return CALayer.class;
    } else {
        return CAMetalLayer.class;
    }
}

@end
