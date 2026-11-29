#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MinecraftOptionUtils : NSObject

+ (BOOL)setupOptionsAtGameDir:(NSString *)gameDir
                preferVulkan:(BOOL)preferVulkan
                        error:(NSError **)error;
+ (instancetype)sharedInstance;

- (void)updateMCGuiScale;

@end

NS_ASSUME_NONNULL_END
