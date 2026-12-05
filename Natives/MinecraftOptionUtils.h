#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MinecraftOptionUtils : NSObject

+ (BOOL)setupOptionsAtGameDir:(NSString *)gameDir
                windowWidth:(int)width
               windowHeight:(int)height
                preferVulkan:(BOOL)preferVulkan
                        error:(NSError **)error;
+ (instancetype)sharedInstance;

- (void)updateMCGuiScale;

@end

NS_ASSUME_NONNULL_END
