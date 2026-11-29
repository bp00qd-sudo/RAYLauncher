#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const AMEMetal4PackTypeIdentifier;
FOUNDATION_EXPORT NSString * _Nullable AMEShaderPackGameDirectory(NSDictionary * _Nullable profile);
FOUNDATION_EXPORT void AMEImportShaderPacks(NSArray<NSURL *> *urls, NSString * _Nullable gameDirectory,
    void (^completion)(NSUInteger imported, NSArray<NSString *> *errors));
FOUNDATION_EXPORT void AMEShowShaderPackImportResult(UIViewController * _Nullable presenter,
    NSUInteger imported, NSArray<NSString *> *errors);

@interface AMEShaderPackLibraryViewController : UITableViewController
- (instancetype)initWithGameDirectory:(NSString * _Nullable)gameDirectory;
@end

NS_ASSUME_NONNULL_END
