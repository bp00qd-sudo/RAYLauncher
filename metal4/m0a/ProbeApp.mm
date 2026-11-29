#import <UIKit/UIKit.h>
#import <sys/utsname.h>
#import <atomic>

#import "MetalFXProbe.h"
#import "ProbeLog.h"
#import "VulkanMetalProbe.h"

static std::atomic_bool probeRunningInForeground{false};
static NSMutableArray<NSString *> *probeMessages;

bool AmethystM0ShouldRun(void) {
    return probeRunningInForeground.load();
}

void AmethystM0Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [probeMessages addObject:message];
    NSLog(@"%@", message);
}

@interface ProbeScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UIButton *run;
@property(nonatomic, strong) UIButton *share;
@property(nonatomic, strong) UISegmentedControl *mode;
@property(nonatomic, strong) UITextView *report;
@property(nonatomic, strong) dispatch_group_t work;
@end

@implementation ProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.work = dispatch_group_create();
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.systemBackgroundColor;

    UILabel *title = [UILabel new];
    title.text = @"Amethyst M0a";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle];
    title.adjustsFontForContentSizeCategory = YES;

    self.mode = [[UISegmentedControl alloc] initWithItems:@[@"MetalFX", @"Vulkan 流水提交", @"Vulkan 等待完成"]];
    self.mode.selectedSegmentIndex = 0;
    self.mode.accessibilityLabel = @"探针模式";
    self.run = [UIButton buttonWithType:UIButtonTypeSystem];
    self.run.configuration = [UIButtonConfiguration filledButtonConfiguration];
    [self.run setTitle:@"运行 GPU 探针" forState:UIControlStateNormal];
    [self.run addTarget:self action:@selector(runProbes) forControlEvents:UIControlEventTouchUpInside];
    self.share = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.share setTitle:@"分享报告" forState:UIControlStateNormal];
    [self.share addTarget:self action:@selector(shareReport) forControlEvents:UIControlEventTouchUpInside];
    self.share.enabled = NO;

    self.report = [UITextView new];
    self.report.editable = NO;
    self.report.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.report.backgroundColor = UIColor.secondarySystemBackgroundColor;
    self.report.text = @"运行期间请保持应用在前台。";
    self.report.accessibilityLabel = @"探针报告";

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[self.run, self.share]];
    actions.spacing = 12;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.mode, actions, self.report]];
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
    self.report.text = @"正在运行 GPU 探针。";
    const NSInteger mode = self.mode.selectedSegmentIndex;
    NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString;
    NSBundle *bundle = NSBundle.mainBundle;
    probeRunningInForeground.store(true);
    dispatch_group_async(self.work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            probeMessages = [NSMutableArray array];
            struct utsname device = {};
            uname(&device);
            AmethystM0Log(@"[M0a] %@ | %s | %@ | build %@ | Xcode %@ | SDK %@",
                          NSDate.date, device.machine, os, bundle.infoDictionary[@"ProbeRevision"],
                          bundle.infoDictionary[@"DTXcodeBuild"], bundle.infoDictionary[@"DTSDKName"]);
            NSString *name = @[@"MetalFX", @"Vulkan pipelined", @"Vulkan wait-for-producer"][mode];
            int status = -1;
            if (AmethystM0ShouldRun()) {
                AmethystM0Log(@"[M0a] Running %@", name);
                status = mode == 0 ? AmethystRunMetalFXProbe() : AmethystRunVulkanMetalProbe(mode == 2);
            }
            BOOL interrupted = !probeRunningInForeground.exchange(false);
            BOOL canRepeat = mode == 0 ? status >= 0 : status < 2;
            AmethystM0Log(@"[M0a] %@ status=%d interrupted=%@", name, status, interrupted ? @"yes" : @"no");
            if (!canRepeat) AmethystM0Log(@"请关闭应用后重新打开再运行探针。");
            NSString *report = [probeMessages componentsJoinedByString:@"\n"];
            probeMessages = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                self.report.text = report;
                self.share.enabled = YES;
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
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[self.report.text]
                                                                          applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.share;
    activity.popoverPresentationController.sourceRect = self.share.bounds;
    [self.window.rootViewController presentViewController:activity animated:YES completion:nil];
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
