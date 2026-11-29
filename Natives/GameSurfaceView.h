#import <MetalKit/MetalKit.h>
#import <UIKit/UIKit.h>

@interface GameSurfaceView : UIView
- (instancetype)initWithFrame:(CGRect)frame useMetal:(BOOL)useMetal;
@end
