#import <UIKit/UIKit.h>
#import <sys/utsname.h>
#import <atomic>
#import <mutex>

#import "ProbeLog.h"
#if defined(AME_MSL41_PROBE)
#import "MSLProbe.h"
static NSString *const probeTitle = @"Amethyst MSL 4.1";
static NSString *const probeLogPrefix = @"MSL41";
#else
#import "MetalFXProbe.h"
#import "VulkanMetalProbe.h"
static NSString *const probeTitle = @"Amethyst M0a";
static NSString *const probeLogPrefix = @"M0a";
#endif

static std::atomic_bool probeRunningInForeground{false};
static std::mutex probeLogMutex;
static NSMutableArray<NSString *> *probeMessages;
static NSFileHandle *probeLogFile;
static NSError *probeLogError;

static NSError *LogError(NSError *error, NSInteger code, NSString *description) {
    return error ?: [NSError errorWithDomain:@"org.angelauramc.amethyst.m0a.log" code:code
        userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSURL *OpenProbeLog(NSString *mode) {
    std::lock_guard<std::mutex> lock(probeLogMutex);
    probeMessages = [NSMutableArray array];
    probeLogError = nil;

    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *error = nil;
    NSURL *documents = [manager URLForDirectory:NSDocumentDirectory inDomain:NSUserDomainMask
        appropriateForURL:nil create:YES error:&error];
    if (!documents) {
        probeLogError = LogError(error, 1, @"无法打开 Documents 文件夹。");
        return nil;
    }

    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"yyyyMMdd-HHmmss'Z'";
    NSString *fileName = [NSString stringWithFormat:@"%@-%@-%@-%@.log", probeLogPrefix,
        [formatter stringFromDate:NSDate.date], mode, NSUUID.UUID.UUIDString];
    NSURL *url = [documents URLByAppendingPathComponent:fileName];
    if (![NSData.data writeToURL:url options:NSDataWritingWithoutOverwriting error:&error]) {
        probeLogError = LogError(error, 2, @"无法创建日志文件。");
        return nil;
    }
    probeLogFile = [NSFileHandle fileHandleForWritingToURL:url error:&error];
    if (!probeLogFile) {
        probeLogError = LogError(error, 3, @"无法打开日志文件。");
        [manager removeItemAtURL:url error:nil];
        return nil;
    }
    return url;
}

static NSString *FinishProbeLog(NSURL *url, NSError **error) {
    std::lock_guard<std::mutex> lock(probeLogMutex);
    if (probeLogFile) {
        NSError *syncError = nil;
        if (![probeLogFile synchronizeAndReturnError:&syncError] && !probeLogError) {
            probeLogError = LogError(syncError, 4, @"无法同步日志文件。");
        }
        NSError *closeError = nil;
        if (![probeLogFile closeAndReturnError:&closeError] && !probeLogError) {
            probeLogError = LogError(closeError, 5, @"无法关闭日志文件。");
        }
        probeLogFile = nil;
    }
    if (probeLogError) {
        [probeMessages addObject:[NSString stringWithFormat:@"日志保存失败。%@", probeLogError.localizedDescription]];
    }
    if (url) {
        [probeMessages addObject:[NSString stringWithFormat:@"文件 → 我的 iPhone 或 iPad → %@ → %@",
            probeTitle, url.lastPathComponent]];
    }
    NSString *report = [probeMessages componentsJoinedByString:@"\n"];
    *error = probeLogError;
    probeMessages = nil;
    probeLogError = nil;
    return report;
}

bool AmethystM0ShouldRun(void) {
    return probeRunningInForeground.load();
}

void AmethystM0Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    {
        std::lock_guard<std::mutex> lock(probeLogMutex);
        [probeMessages addObject:message];
        if (probeLogFile && !probeLogError) {
            NSData *line = [[message stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            NSError *error = nil;
            if (![probeLogFile writeData:line error:&error]) {
                probeLogError = LogError(error, 6, @"无法写入日志文件。");
            }
        }
    }
    NSLog(@"%@", message);
}

@interface ProbeScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UIButton *run;
@property(nonatomic, strong) UIButton *share;
@property(nonatomic, strong) UISegmentedControl *mode;
@property(nonatomic, strong) UITextView *report;
@property(nonatomic, strong) NSURL *reportFileURL;
@property(nonatomic, strong) dispatch_group_t work;
@end

@implementation ProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.work = dispatch_group_create();
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.systemBackgroundColor;

    UILabel *title = [UILabel new];
    title.text = probeTitle;
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle];
    title.adjustsFontForContentSizeCategory = YES;

#if !defined(AME_MSL41_PROBE)
    self.mode = [[UISegmentedControl alloc] initWithItems:@[@"MetalFX", @"Vulkan 流水提交", @"Vulkan 等待完成"]];
    self.mode.selectedSegmentIndex = 0;
    self.mode.accessibilityLabel = @"探针模式";
#endif
    self.run = [UIButton buttonWithType:UIButtonTypeSystem];
    self.run.configuration = [UIButtonConfiguration filledButtonConfiguration];
    [self.run setTitle:@"运行 GPU 探针" forState:UIControlStateNormal];
    [self.run addTarget:self action:@selector(runProbes) forControlEvents:UIControlEventTouchUpInside];
    self.share = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.share setTitle:@"分享日志" forState:UIControlStateNormal];
    [self.share addTarget:self action:@selector(shareReport) forControlEvents:UIControlEventTouchUpInside];
    self.share.enabled = NO;

    self.report = [UITextView new];
    self.report.editable = NO;
    self.report.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.report.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.report.text = [NSString stringWithFormat:@"运行期间请保持应用在前台。日志保存在「文件」App 的 %@ 文件夹。", probeTitle];
    self.report.accessibilityLabel = @"探针报告";

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[self.run, self.share]];
    actions.spacing = 12;
    NSArray<UIView *> *sections = self.mode ? @[title, self.mode, actions, self.report] : @[title, actions, self.report];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:sections];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:stack];
    UILayoutGuide *safe = controller.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
    ]];

    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
}

- (void)runProbes {
    if (self.window.windowScene.activationState != UISceneActivationStateForegroundActive) return;
    self.run.enabled = NO;
    self.mode.enabled = NO;
    self.share.enabled = NO;
    self.reportFileURL = nil;
    self.report.text = @"正在运行 GPU 探针。";
#if !defined(AME_MSL41_PROBE)
    const NSInteger mode = self.mode.selectedSegmentIndex;
#endif
    NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString;
    NSBundle *bundle = NSBundle.mainBundle;
    probeRunningInForeground.store(true);
    dispatch_group_async(self.work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
#if defined(AME_MSL41_PROBE)
            NSString *modeName = @"compare";
            NSString *name = @"MSL 4.0 / 4.1";
#else
            NSString *modeName = @[@"MetalFX", @"Vulkan-pipelined", @"Vulkan-wait-for-producer"][mode];
            NSString *name = @[@"MetalFX", @"Vulkan pipelined", @"Vulkan wait-for-producer"][mode];
#endif
            NSURL *logURL = OpenProbeLog(modeName);
            struct utsname device = {};
            uname(&device);
            AmethystM0Log(@"[%@] %@ | %s | %@ | build %@ | Xcode %@ | SDK %@",
                          probeLogPrefix, NSDate.date, device.machine, os, bundle.infoDictionary[@"ProbeRevision"],
                          bundle.infoDictionary[@"DTXcodeBuild"], bundle.infoDictionary[@"DTSDKName"]);
            int status = -1;
            if (AmethystM0ShouldRun()) {
                AmethystM0Log(@"[%@] Running %@", probeLogPrefix, name);
#if defined(AME_MSL41_PROBE)
                status = AmethystRunMSLProbe();
#else
                status = mode == 0 ? AmethystRunMetalFXProbe() : AmethystRunVulkanMetalProbe(mode == 2);
#endif
            }
            BOOL interrupted = !probeRunningInForeground.exchange(false);
#if defined(AME_MSL41_PROBE)
            BOOL canRepeat = status >= 0;
#else
            BOOL canRepeat = mode == 0 ? status >= 0 : status < 2;
#endif
            AmethystM0Log(@"[%@] %@ status=%d interrupted=%@", probeLogPrefix, name, status, interrupted ? @"yes" : @"no");
            if (!canRepeat) AmethystM0Log(@"请关闭应用后重新打开再运行探针。");
            NSError *logError = nil;
            NSString *report = FinishProbeLog(logURL, &logError);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.report.text = report;
                self.reportFileURL = logURL;
                self.share.enabled = logURL != nil;
                if (logError) [self showLogError:logError];
                if (canRepeat) {
                    self.mode.enabled = YES;
                    self.run.enabled = YES;
                }
            });
        }
    });
}

- (void)sceneWillResignActive:(UIScene *)scene {
    probeRunningInForeground.store(false);
    dispatch_group_wait(self.work, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
}

- (void)shareReport {
    NSURL *url = self.reportFileURL;
    if (!url) return;
    NSError *error = nil;
    if (![url checkResourceIsReachableAndReturnError:&error]) {
        [self showLogError:LogError(error, 7, @"无法读取日志文件。")];
        return;
    }
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                          applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.share;
    activity.popoverPresentationController.sourceRect = self.share.bounds;
    [self.window.rootViewController presentViewController:activity animated:YES completion:nil];
}

- (void)showLogError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法访问日志文件"
        message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self.window.rootViewController presentViewController:alert animated:YES completion:nil];
}
@end

@interface ProbeApp : UIResponder <UIApplicationDelegate>
@end

@implementation ProbeApp
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeApp.class));
    }
}
