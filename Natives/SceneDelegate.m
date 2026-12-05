#import "SceneDelegate.h"
#import "JavaLauncher.h"
#import "PLProfiles.h"
#import "ShaderPackImporter.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

extern UIWindow *mainWindow;

@interface SceneDelegate ()
@property(nonatomic) BOOL reportedVulkanRestart;
- (void)importShaderPackURLs:(NSSet<UIOpenURLContext *> *)contexts;
@end

@implementation SceneDelegate


- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.frame = windowScene.coordinateSpace.bounds;
    mainWindow = self.window;
    launchInitialViewController(self.window);
    [self.window makeKeyAndVisible];
    [self importShaderPackURLs:connectionOptions.URLContexts];
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
    [self importShaderPackURLs:URLContexts];
}

- (void)importShaderPackURLs:(NSSet<UIOpenURLContext *> *)contexts {
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (UIOpenURLContext *context in contexts) {
        NSURL *url = context.URL;
        if (!url.isFileURL) continue;
        NSString *extension = url.pathExtension.lowercaseString;
        if ([extension isEqualToString:@"metal4pack"] || [extension isEqualToString:@"zip"]) {
            [files addObject:url];
        }
    }
    if (files.count == 0) return;

    NSString *gameDirectory = AMEShaderPackGameDirectory(PLProfiles.current.selectedProfile);
    AMEImportShaderPacks(files, gameDirectory, ^(NSUInteger imported, NSArray<NSString *> *errors) {
        AMEShowShaderPackImportResult(self.window.rootViewController, imported, errors);
    });
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    // Called as the scene is being released by the system.
    // This occurs shortly after the scene enters the background, or when its session is discarded.
    // Release any resources associated with this scene that can be re-created the next time the scene connects.
    // The scene may re-connect later, as its session was not neccessarily discarded (see `application:didDiscardSceneSessions` instead).
}


- (void)sceneDidBecomeActive:(UIScene *)scene {
    if (!RAYMinecraft26SetSceneActive(YES) && !self.reportedVulkanRestart) {
        self.reportedVulkanRestart = YES;
        showDialog(@"Vulkan restart required",
                   @"Rendering could not be suspended safely. Close Amethyst in the app switcher and reopen it.");
    }
}


- (void)sceneWillResignActive:(UIScene *)scene {
    RAYMinecraft26SetSceneActive(NO);
}


- (void)sceneWillEnterForeground:(UIScene *)scene {
    // Called as the scene transitions from the background to the foreground.
    // Use this method to undo the changes made on entering the background.
}


- (void)sceneDidEnterBackground:(UIScene *)scene {
    // Called as the scene transitions from the foreground to the background.
    // Use this method to save data, release shared resources, and store enough scene-specific state information
    // to restore the scene back to its current state.
    if (RAYMinecraft26RuntimeIsActive()) {
        RAYMinecraft26EnterBackground();
    } else {
        CallbackBridge_pauseGameIfNeed();
    }
}

@end
