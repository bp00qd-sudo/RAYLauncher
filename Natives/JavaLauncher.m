#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <libgen.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "utils.h"

#import "ios_uikit_bridge.h"
#import "JavaLauncher.h"
#import "LauncherPreferences.h"
#import "MinecraftOptionUtils.h"
#import "PLLogOutputView.h"
#import "PLProfiles.h"
#import "SurfaceViewController.h"

#define fm NSFileManager.defaultManager

JLI_Launch_func *pJLI_Launch;

static atomic_flag jvmLaunchInProgress = ATOMIC_FLAG_INIT;
static _Atomic bool minecraft26RuntimeActive;
static _Atomic bool javaGUILaunchActive;

BOOL RAYMinecraft26RuntimeIsActive(void) {
    return atomic_load_explicit(&minecraft26RuntimeActive, memory_order_acquire);
}

BOOL RAYJavaGUILaunchIsActive(void) {
    return atomic_load_explicit(&javaGUILaunchActive, memory_order_acquire);
}

BOOL usesMinecraft26Runtime(id target) {
    if (![target isKindOfClass:NSDictionary.class]) return NO;
    NSString *version = target[@"amethystBaseVersion"] ?: target[@"inheritsFrom"] ?: target[@"id"];
    return [version isEqualToString:@"26.3"];
}

BOOL validateVirtualMemorySpace(size_t size) {
    size <<= 20; // convert to MB
    void *map = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    // check if process successfully maps and unmaps a contiguous range
    if(map == MAP_FAILED || munmap(map, size) != 0)
        return NO;
    return YES;
}

void init_loadDefaultEnv() {
    /* Define default env */

    // Silent Caciocavallo NPE error in locating Android-only lib
    setenv("LD_LIBRARY_PATH", "", 1);

    // Ignore mipmap for performance(?) seems does not affect iOS
    //setenv("LIBGL_MIPMAP", "3", 1);

    // Disable overloaded functions hack for Minecraft 1.17+
    setenv("LIBGL_NOINTOVLHACK", "1", 1);

    // Fix white color on banner and sheep, since GL4ES 1.1.5
    setenv("LIBGL_NORMALIZE", "1", 1);

    // Override OpenGL version to 4.1 for Zink
    setenv("MESA_GL_VERSION_OVERRIDE", "4.1", 1);

    // Runs JVM in a separate thread
    setenv("HACK_IGNORE_START_ON_FIRST_THREAD", "1", 1);
}

void init_loadCustomEnv() {
    NSString *envvars = getPrefObject(@"java.env_variables");
    if (envvars == nil) return;
    NSLog(@"[JavaLauncher] Reading custom environment variables");
    for (NSString *line in [envvars componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (![line containsString:@"="]) {
            NSLog(@"[JavaLauncher] Warning: skipped empty value custom env variable: %@", line);
            continue;
        }
        NSRange range = [line rangeOfString:@"="];
        NSString *key = [line substringToIndex:range.location];
        NSString *value = [line substringFromIndex:range.location+range.length];
        setenv(key.UTF8String, value.UTF8String, 1);
        NSLog(@"[JavaLauncher] Added custom env variable: %@", line);
    }
}

static void appendCustomJvmFlags(NSMutableArray<NSString *> *arguments) {
    NSString *jvmargs = [PLProfiles resolveKeyForCurrentProfile:@"javaArgs"];
    if (jvmargs == nil) return;
    // Make the separator happy
    jvmargs = [jvmargs stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    jvmargs = [@" " stringByAppendingString:jvmargs];

    NSLog(@"[JavaLauncher] Reading custom JVM flags");
    NSArray *argsToPurge = @[@"Xms", @"Xmx", @"d32", @"d64"];
    for (NSString *arg in [jvmargs componentsSeparatedByString:@" -"]) {
        NSString *jvmarg = [arg stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (jvmarg.length == 0) continue;
        BOOL ignore = NO;
        for (NSString *argToPurge in argsToPurge) {
            if ([jvmarg hasPrefix:argToPurge]) {
                NSLog(@"[JavaLauncher] Ignored JVM flag: -%@", jvmarg);
                ignore = YES;
                break;
            }
        }
        if (ignore) continue;

        NSString *flag = [@"-" stringByAppendingString:jvmarg];
        [arguments addObject:flag];
        NSLog(@"[JavaLauncher] Added custom JVM flag: %@", flag);
    }
}

static const char *thermalStateName(NSProcessInfoThermalState state) {
    switch (state) {
        case NSProcessInfoThermalStateNominal: return "nominal";
        case NSProcessInfoThermalStateFair: return "fair";
        case NSProcessInfoThermalStateSerious: return "serious";
        case NSProcessInfoThermalStateCritical: return "critical";
    }
    return "unknown";
}

static id observeThermalState(void) {
    NSProcessInfo *processInfo = NSProcessInfo.processInfo;
    NSObject *lock = [NSObject new];
    __block NSInteger previousState = -1;
    void (^recordState)(void) = ^{
        @synchronized (lock) {
            NSProcessInfoThermalState state = processInfo.thermalState;
            if (state == previousState) return;
            previousState = state;
            long long epochMilliseconds = (long long)(NSDate.date.timeIntervalSince1970 * 1000.0);
            fprintf(stderr, "[M1 Hitch] thermal epoch-ms=%lld state=%s\n", epochMilliseconds, thermalStateName(state));
        }
    };
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification
        object:nil queue:nil usingBlock:^(NSNotification *notification) {
            recordState();
        }];
    recordState();
    return observer;
}

static int launchJVMInternal(NSString *username, id launchTarget, int width, int height, int minVersion) {
    NSLog(@"[JavaLauncher] Beginning JVM launch");

    init_loadDefaultEnv();
    init_loadCustomEnv();

    const BOOL minecraft26 = usesMinecraft26Runtime(launchTarget);
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    NSString *librariesPath = [bundlePath stringByAppendingPathComponent:@"libs"];
    NSString *java26Path = [librariesPath stringByAppendingPathComponent:@"minecraft26"];
    NSString *frameworksPath = [bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSString *native26Path = [frameworksPath stringByAppendingPathComponent:@"minecraft26"];
    NSString *agent26Path = [bundlePath stringByAppendingPathComponent:@"raylauncher-minecraft26-agent.jar"];
    NSString *vulkanShimPath = [native26Path stringByAppendingPathComponent:@"libRAYVulkan.dylib"];
    __block int optionWidth = width;
    __block int optionHeight = height;
    if (minecraft26) {
        if (![fm fileExistsAtPath:[java26Path stringByAppendingPathComponent:@"runtime.json"]] ||
            ![fm fileExistsAtPath:[native26Path stringByAppendingPathComponent:@"libSDL3.dylib"]] ||
            ![fm fileExistsAtPath:[native26Path stringByAppendingPathComponent:@"libjnidispatch.dylib"]] ||
            ![fm fileExistsAtPath:vulkanShimPath] ||
            ![fm fileExistsAtPath:agent26Path]) {
            UIKit_returnToSplitView();
            showDialog(localize(@"Error", nil), @"Minecraft 26.3 requires the RAYLauncher iOS runtime build.");
            return 1;
        }
        // Keep driver submission inside the Vulkan entries tracked by the shim.
        setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1);
        setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 1);
        setenv("SDL_VIDEO_DRIVER", "uikit", 1);
        setenv("SDL_VULKAN_LIBRARY", vulkanShimPath.fileSystemRepresentation, 1);
        __block NSString *sdlError = nil;
        void (^attachSDL)(void) = ^{
            GameSurfaceView *surface = SurfaceViewController.surface;
            NSString *error = nil;
            if (!RAYSDLPrepare(surface,
                               [native26Path stringByAppendingPathComponent:@"libSDL3.dylib"], &error)) {
                sdlError = error ?: @"Could not attach the SDL game view.";
                return;
            }
            // Minecraft's SDL window and pointer use points. The swapchain uses pixels.
            optionWidth = (int)surface.bounds.size.width;
            optionHeight = (int)surface.bounds.size.height;
            atomic_store_explicit(&minecraft26RuntimeActive, true, memory_order_release);
        };
        if (NSThread.isMainThread) {
            attachSDL();
        } else {
            dispatch_sync(dispatch_get_main_queue(), attachSDL);
        }
        if (sdlError) {
            NSLog(@"[AmethystM0a] SDL setup failed: %@", sdlError);
            UIKit_returnToSplitView();
            showDialog(localize(@"Error", nil), sdlError);
            return 1;
        }
    }

    DeviceGetJITFlags(YES); // refresh JIT flags right after loading env
    BOOL requiresTXMWorkaround = DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM);
    BOOL jit26AlwaysAttached = getPrefBool(@"debug.debug_always_attached_jit");
    if (requiresTXMWorkaround) {
        static void *result;
        if(!result) result = JIT26CreateRegionLegacy(getpagesize());
        if ((uint32_t)result != 0x690000E0) {
            munmap(result, getpagesize());
            // we can't continue since legacy script only allows calling breakpoint once
            NSString *inBundleScriptPath = [NSBundle.mainBundle pathForResource:@"UniversalJIT26" ofType:@"js"];
            NSString *lcAppInfoPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            NSMutableDictionary *lcAppInfo = [NSMutableDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
            if(lcAppInfo) {
                // if this is inside LiveContainer, we assign script ourselves and prompt user to restart Amethyst
                lcAppInfo[@"jitLaunchScriptJs"] = [[NSData dataWithContentsOfFile:inBundleScriptPath] base64EncodedStringWithOptions:0];
                if([lcAppInfo writeToFile:lcAppInfoPath atomically:YES]) {
                    showDialog(localize(@"Error", nil), @"Amethyst was launched with a legacy script. We have updated the script to Universal, please restart LiveContainer to continue.");
                    [PLLogOutputView handleExitCode:1];
                    return 1;
                }
            }
            [NSFileManager.defaultManager copyItemAtPath:inBundleScriptPath toPath:[NSString stringWithFormat:@"%s/UniversalJIT26.js", getenv("AME_HOME")] error:nil];
            showDialog(localize(@"Error", nil), @"Support for legacy script has been removed. Please switch to Universal JIT script. To import it, long-press on Amethyst when enabling JIT in StikDebug and tap \"Assign Script\", then go to Amethyst's Documents directory and pick it. (on sideloaded StikDebug, the builtin script is named Amethyst-MeloNX.js)");
            [PLLogOutputView handleExitCode:1];
            return 1;
        }
        JIT26SendJITScript([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"UniversalJIT26Extension" ofType:@"js"]]);
        JIT26SetDetachAfterFirstBr(!jit26AlwaysAttached);
        // make sure we don't get stuck in EXC_BAD_ACCESS
        task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, 0, EXCEPTION_DEFAULT, MACHINE_THREAD_STATE);
    }
    if (!requiresTXMWorkaround || jit26AlwaysAttached) {
        if (jit26AlwaysAttached) {
            // Only allow StikDebug to catch our breakpoints to prevent any stutters
            task_set_exception_ports(mach_task_self(), EXC_MASK_ALL & ~EXC_MASK_BREAKPOINT, 0,
                EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        }
        // Activate Library Validation bypass for external runtime and dylibs (JNA, etc)
        init_bypassDyldLibValidation();
    } else {
        NSLog(@"[DyldLVBypass] Hook disabled! Loading unsigned dylib will cause code signature error.");
    }

    BOOL launchJar = NO;
    NSString *gameDir;
    NSString *defaultJRETag;
    NSCAssert(launchTarget, @"Unexpected nil launchTarget");
    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        // Get preferred Java version from current profile
        int preferredJavaVersion = [PLProfiles resolveKeyForCurrentProfile:@"javaVersion"].intValue;
        if (!minecraft26 && preferredJavaVersion > 0) {
            if (minVersion > preferredJavaVersion) {
                NSLog(@"[JavaLauncher] Profile's preferred Java version (%d) does not meet the minimum version (%d), dropping request", preferredJavaVersion, minVersion);
            } else {
                NSDebugLog(@"[PLProfiles] Applying javaVersion");
                minVersion = preferredJavaVersion;
            }
        }
        if (minVersion <= 8) {
            defaultJRETag = @"1_16_5_older";
        } else {
            defaultJRETag = @"1_17_newer";
        }

        // Setup RENDERER
        NSString *renderer = [PLProfiles resolveKeyForCurrentProfile:@"renderer"];
        NSLog(@"[JavaLauncher] RENDERER is set to %@\n", renderer);
        setenv("RENDERER", renderer.UTF8String, 1);
        // Setup gameDir
        gameDir = [NSString stringWithFormat:@"%s/instances/%@/%@",
            getenv("AME_HOME"), getPrefObject(@"general.game_directory"),
            [PLProfiles resolveKeyForCurrentProfile:@"gameDir"]]
            .stringByStandardizingPath;
    } else {
        defaultJRETag = @"execute_jar";
        gameDir = @(getenv("GAME_DIR"));
        launchJar = YES;
    }
    NSLog(@"[JavaLauncher] Looking for Java %d or later", minVersion);
    NSString *javaHome = minecraft26
        ? [bundlePath stringByAppendingPathComponent:@"java_runtimes/java-25-openjdk"]
        : getSelectedJavaHome(defaultJRETag, minVersion);
    if (minecraft26 && ![fm fileExistsAtPath:[javaHome stringByAppendingPathComponent:@"lib/server/libjvm.dylib"]]) {
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @"The bundled iOS Java 25 runtime is missing.");
        return 1;
    }

    if (javaHome == nil) {
        UIKit_returnToSplitView();
        BOOL isExecuteJar = [defaultJRETag isEqualToString:@"execute_jar"];
        showDialog(localize(@"Error", nil), [NSString stringWithFormat:localize(@"java.error.missing_runtime", nil),
            isExecuteJar ? [launchTarget lastPathComponent] : PLProfiles.current.selectedProfile[@"lastVersionId"], minVersion]);
        return 1;
    } else if ([javaHome hasPrefix:@(getenv("AME_HOME"))]) {
        // Copy libawt_xawt.dylib
        NSString *dest = [NSString stringWithFormat:@"%@/lib/libawt_xawt.dylib", javaHome];
        NSString *source = [NSString stringWithFormat:@"%@/Frameworks/libawt_xawt.dylib", NSBundle.mainBundle.bundlePath];
        NSError *error;
        [fm removeItemAtPath:dest error:nil];
        [fm copyItemAtPath:source toPath:dest error:&error];
        if (error) {
            NSLog(@"[JavaLauncher] Copy libawt_xawt.dylib failed: %@", error.localizedDescription);
        }
    }

    setenv("JAVA_HOME", javaHome.UTF8String, 1);
    NSLog(@"[JavaLauncher] JAVA_HOME has been set to %@", javaHome);

    int allocmem;
    BOOL autoRam = getPrefBool(@"java.auto_ram");
    if (autoRam) {
        CGFloat autoRatio = getEntitlementValue(@"com.apple.private.memorystatus") ? 0.4 : 0.25;
        allocmem = roundf((NSProcessInfo.processInfo.physicalMemory >> 20) * autoRatio);
        if (minecraft26) allocmem = MIN(allocmem, 1536);
    } else {
        allocmem = getPrefInt(@"java.allocated_memory");
    }
    NSLog(@"[JavaLauncher] Effective JVM heap -Xmx%dM (%@)", allocmem, autoRam ? @"automatic" : @"manual");
    if (!validateVirtualMemorySpace(allocmem)) {
        UIKit_returnToSplitView();
        if (getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit")) {
            showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Lower memory allocation and try again.");
        } else {
            showDialog(localize(@"Error", nil), @"Insufficient contiguous virtual memory space. Increased Memory Limit entitlement is missing, please add it via GetMoreRam app.");
        }
        return 1;
    }

    // Setup options.txt
    NSError *optionsError = nil;
    if (![MinecraftOptionUtils setupOptionsAtGameDir:gameDir windowWidth:optionWidth windowHeight:optionHeight
                                  framebufferWidth:width framebufferHeight:height
                                       preferVulkan:minecraft26 error:&optionsError]) {
        NSString *message = [NSString stringWithFormat:@"Could not prepare options.txt in %@: %@", gameDir, optionsError.localizedDescription];
        NSLog(@"[JavaLauncher] %@", message);
        if (minecraft26) {
            UIKit_returnToSplitView();
            showDialog(localize(@"Error", nil), message);
            return 1;
        }
    }
    if (minecraft26) {
        NSLog(@"[RAYLauncher] SDL window %dx%d pt, drawable %dx%d px", optionWidth, optionHeight, width, height);
    }
    
    __attribute__((objc_precise_lifetime)) NSMutableArray<NSString *> *arguments = [NSMutableArray array];

    [arguments addObject:[NSString stringWithFormat:@"%@/bin/java", javaHome]];
    [arguments addObject:@"-XstartOnFirstThread"];
    if (!launchJar) {
        [arguments addObject:@"-Djava.system.class.loader=net.kdt.pojavlaunch.PojavClassLoader"];
    }
    [arguments addObject:@"-Xms128M"];
    [arguments addObject:[NSString stringWithFormat:@"-Xmx%dM", allocmem]];
    NSString *nativePath = minecraft26 ? [NSString stringWithFormat:@"%@:%@", native26Path, frameworksPath] : frameworksPath;
    if (!minecraft26) {
        [arguments addObject:[NSString stringWithFormat:@"-Djava.library.path=%@", nativePath]];
        [arguments addObject:@"-Dorg.lwjgl.system.allocator=system"];
    }
    [arguments addObject:[NSString stringWithFormat:@"-Duser.dir=%@", gameDir]];
    [arguments addObject:[NSString stringWithFormat:@"-Duser.home=%s", getenv("AME_HOME")]];
    [arguments addObject:[NSString stringWithFormat:@"-Duser.timezone=%@", NSTimeZone.localTimeZone.name]];
    NSURL *runLog = RAYLauncherLogURL();
    if (runLog) {
        [arguments addObject:[NSString stringWithFormat:@"-XX:ErrorFile=%@-hs_err_pid%%p.log",
                          runLog.URLByDeletingPathExtension.path]];
    }
    [arguments addObject:[NSString stringWithFormat:@"-DUIScreen.maximumFramesPerSecond=%d", (int)UIScreen.mainScreen.maximumFramesPerSecond]];
    [arguments addObject:@"-Dorg.lwjgl.glfw.checkThread0=false"];
    [arguments addObject:@"-Dlog4j2.formatMsgNoLookups=true"];

    // Preset OpenGL libname
    const char *glLibName = getenv("RENDERER");
    if (!minecraft26 && glLibName) {
        if (!strcmp(glLibName, "auto")) {
            // workaround only applies to 1.20.2+
            glLibName = RENDERER_NAME_MTL_ANGLE;
        }
        [arguments addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.opengl.libname=%s", glLibName]];
    }

    NSString *compatibilityAgent = minecraft26 ? agent26Path : [librariesPath stringByAppendingPathComponent:@"patchjna_agent.jar"];
    [arguments addObject:[NSString stringWithFormat:@"-javaagent:%@", compatibilityAgent]];
    if(getPrefBool(@"general.cosmetica")) {
        [arguments addObject:[NSString stringWithFormat:@"-javaagent:%@/arc_dns_injector.jar=23.95.137.176", librariesPath]];
    }

    // Workaround random stack guard allocation crashes
    [arguments addObject:@"-XX:+UnlockExperimentalVMOptions"];
    [arguments addObject:@"-XX:+DisablePrimordialThreadGuardPages"];

    // On iOS 26, use mirror mapped JIT by default
    if (@available(iOS 26.0, *)) {
        if (!minecraft26) [arguments addObject:@"-XX:+MirrorMappedCodeCache"];
    }

    // Disable Forge 1.16.x early progress window
    [arguments addObject:@"-Dfml.earlyprogresswindow=false"];

    NSString *java8JLIPath = [javaHome stringByAppendingPathComponent:@"lib/jli/libjli.dylib"];
    BOOL isJava8 = [fm fileExistsAtPath:java8JLIPath];

    // Setup Caciocavallo
    [arguments addObject:@"-Djava.awt.headless=false"];
    [arguments addObject:@"-Dcacio.font.fontmanager=sun.awt.X11FontManager"];
    [arguments addObject:@"-Dcacio.font.fontscaler=sun.font.FreetypeFontScaler"];
    [arguments addObject:[NSString stringWithFormat:@"-Dcacio.managed.screensize=%dx%d", width, height]];
    [arguments addObject:@"-Dswing.defaultlaf=javax.swing.plaf.metal.MetalLookAndFeel"];
    if (isJava8) {
        // Setup Caciocavallo
        [arguments addObject:@"-Dawt.toolkit=net.java.openjdk.cacio.ctc.CTCToolkit"];
        [arguments addObject:@"-Djava.awt.graphicsenv=net.java.openjdk.cacio.ctc.CTCGraphicsEnvironment"];
    } else {
        // Required by Cosmetica to inject DNS
        [arguments addObject:@"--add-opens=java.base/java.net=ALL-UNNAMED"];

        // Setup Caciocavallo
        [arguments addObject:@"-Dawt.toolkit=com.github.caciocavallosilano.cacio.ctc.CTCToolkit"];
        [arguments addObject:@"-Djava.awt.graphicsenv=com.github.caciocavallosilano.cacio.ctc.CTCGraphicsEnvironment"];

        // Required by Caciocavallo17 to access internal API
        [arguments addObject:@"--add-exports=java.desktop/java.awt=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/java.awt.peer=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.awt.image=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.java2d=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/java.awt.dnd.peer=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.awt=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.awt.event=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.awt.datatransfer=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.desktop/sun.font=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.base/sun.security.action=ALL-UNNAMED"];
        [arguments addObject:@"--add-opens=java.base/java.util=ALL-UNNAMED"];
        [arguments addObject:@"--add-opens=java.desktop/java.awt=ALL-UNNAMED"];
        [arguments addObject:@"--add-opens=java.desktop/sun.font=ALL-UNNAMED"];
        [arguments addObject:@"--add-opens=java.desktop/sun.java2d=ALL-UNNAMED"];
        [arguments addObject:@"--add-opens=java.base/java.lang.reflect=ALL-UNNAMED"];

        // TODO: workaround, will be removed once the startup part works without PLaunchApp
        [arguments addObject:@"--add-exports=cpw.mods.bootstraplauncher/cpw.mods.bootstraplauncher=ALL-UNNAMED"];
    }

    // Add Caciocavallo bootclasspath
    NSString *cacio_classpath = [NSString stringWithFormat:@"-Xbootclasspath/%s", isJava8 ? "p" : "a"];
    NSString *cacio_libs_path = [NSString stringWithFormat:@"%@/libs_caciocavallo%s", NSBundle.mainBundle.bundlePath, isJava8 ? "" : "17"];
    NSArray *files = [fm contentsOfDirectoryAtPath:cacio_libs_path error:nil];
    for(NSString *file in files) {
        if ([file hasSuffix:@".jar"]) {
            cacio_classpath = [NSString stringWithFormat:@"%@:%@/%@", cacio_classpath, cacio_libs_path, file];
        }
    }
    [arguments addObject:cacio_classpath];

    // FIXME: the JVM arg is deprecated; and it is currently broken for Java 25
    if (!minecraft26 && (!getenv("JVM_KEEP_UseCompressedClassPointers") ||
                        !getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing"))) {
        // In jailed environment, where extended virtual addressing entitlement isn't
        // present (for free dev account), allocating compressed space fails.
        // FIXME: does extended VA allow allocating compressed class space?
        [arguments addObject:@"-XX:-UseCompressedClassPointers"];
    }

    if ([launchTarget isKindOfClass:NSDictionary.class]) {
        for (NSString *arg in launchTarget[@"arguments"][@"jvm_processed"]) {
            if (minecraft26 && ([arg hasPrefix:@"-Xms"] || [arg hasPrefix:@"-Xmx"])) continue;
            [arguments addObject:arg];
        }
    }

    appendCustomJvmFlags(arguments);
    BOOL traceM1Hitches = NO;
    if (minecraft26) {
        NSString *m0bArgument = @"-Dray.m0b=";
        NSString *m1Argument = @"-Dray.m1.present=";
        NSString *reuseArgument = @"-Dray.m0b.verifyReuse=";
        NSString *traceProperty = @"-Dray.m1.traceHitches";
        NSString *traceArgument = @"-Dray.m1.traceHitches=";
        NSString *m0bMode = @"off";
        NSString *m1Mode = @"off";
        BOOL verifyReuse = NO;
        for (NSString *argument in arguments) {
            if ([argument hasPrefix:m0bArgument]) m0bMode = [argument substringFromIndex:m0bArgument.length];
            if ([argument hasPrefix:m1Argument]) m1Mode = [argument substringFromIndex:m1Argument.length];
            if ([argument hasPrefix:reuseArgument]) {
                verifyReuse = [[argument substringFromIndex:reuseArgument.length] isEqualToString:@"true"];
            }
            if ([argument isEqualToString:traceProperty]) {
                traceM1Hitches = NO;
            } else if ([argument hasPrefix:traceArgument]) {
                NSString *value = [argument substringFromIndex:traceArgument.length];
                traceM1Hitches = [value caseInsensitiveCompare:@"true"] == NSOrderedSame;
            }
        }
        RAYMinecraft26ConfigureM0b(m0bMode, verifyReuse);
        NSString *actualM1Mode = RAYMinecraft26ConfigureM1(m1Mode);
        if (![actualM1Mode isEqualToString:m1Mode]) {
            [arguments addObject:[m1Argument stringByAppendingString:actualM1Mode]];
        }
        if (traceM1Hitches) {
            [arguments addObject:@"-Xlog:gc=info,safepoint=info:stderr:time,uptime,tags"];
        }
        [arguments addObject:@"--enable-native-access=ALL-UNNAMED"];
        [arguments addObject:@"--add-exports=java.base/jdk.internal.misc=ALL-UNNAMED"];
        [arguments addObject:@"-XX:StackShadowPages=32"];
        [arguments addObject:@"-XX:+MirrorMappedCodeCache"];
        [arguments addObject:@"-XX:-UseCompressedClassPointers"];
        [arguments addObject:[NSString stringWithFormat:@"-Djava.library.path=%@", nativePath]];
        [arguments addObject:[NSString stringWithFormat:@"-Djna.boot.library.path=%@", native26Path]];
        [arguments addObject:@"-Djna.nosys=true"];
        [arguments addObject:@"-Djna.noclasspath=true"];
        [arguments addObject:@"-Dorg.lwjgl.system.allocator=system"];
        [arguments addObject:@"-Dorg.lwjgl.vulkan.explicitInit=true"];
        [arguments addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.vulkan.libname=%@", vulkanShimPath]];
        [arguments addObject:[NSString stringWithFormat:@"-Draylauncher.vulkanShim=%@", vulkanShimPath]];
        // Keep the app JNI directory on java.library.path and give LWJGL its dedicated runtime directory.
        [arguments addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.librarypath=%@", native26Path]];
        if (getPrefBool(@"general.debug_logging")) {
            [arguments addObject:@"-Dorg.lwjgl.util.Debug=true"];
            [arguments addObject:@"-Dorg.lwjgl.util.DebugLoader=true"];
            [arguments addObject:@"-Xlog:library=debug"];
            [arguments addObject:@"-Draylauncher.traceOpenGL=true"];
        }
        NSDictionary<NSString *, NSString *> *providers = @{
            @"org.lwjgl.libname": @"liblwjgl.dylib",
            @"org.lwjgl.sdl.libname": @"libSDL3.dylib",
            @"org.lwjgl.openal.libname": @"libopenal.dylib",
            @"org.lwjgl.freetype.libname": @"libfreetype.dylib",
            @"org.lwjgl.shaderc.libname": @"libshaderc.dylib",
            @"org.lwjgl.spvc.libname": @"libspirv-cross.dylib",
        };
        for (NSString *key in providers) {
            NSString *library = [native26Path stringByAppendingPathComponent:providers[key]];
            [arguments addObject:[NSString stringWithFormat:@"-D%@=%@", key, library]];
        }
        [arguments addObject:[NSString stringWithFormat:@"-Dorg.lwjgl.opengl.libname=%@/libmobileglues.dylib", frameworksPath]];
        NSLog(@"[AmethystM0a] launcher iOS=%@ Java=%@ JIT=%d MirrorMappedCodeCache=1 get-task-allow=%d increased-memory-limit=%d extended-virtual-addressing=%d",
              NSProcessInfo.processInfo.operatingSystemVersionString, javaHome, isJITEnabled(true),
              getEntitlementValue(@"get-task-allow"),
              getEntitlementValue(@"com.apple.developer.kernel.increased-memory-limit"),
              getEntitlementValue(@"com.apple.developer.kernel.extended-virtual-addressing"));
    }
    NSString *classpath = [NSString stringWithFormat:@"%@/*", librariesPath];
    if (minecraft26) {
        NSMutableArray<NSString *> *jars = [NSMutableArray array];
        for (NSString *directory in @[librariesPath, java26Path]) {
            NSArray<NSString *> *entries = [[fm contentsOfDirectoryAtPath:directory error:nil]
                                            sortedArrayUsingSelector:@selector(compare:)];
            for (NSString *entry in entries) {
                if ([entry hasSuffix:@".jar"] && ![entry isEqualToString:@"lwjgl.jar"]) {
                    [jars addObject:[directory stringByAppendingPathComponent:entry]];
                }
            }
        }
        // -javaagent alone adds the JAR to PojavClassLoader, whose parent also loads runtime libraries.
        [jars addObject:agent26Path];
        classpath = [jars componentsJoinedByString:@":"];
    }
    if (launchJar) {
        classpath = [classpath stringByAppendingFormat:@":%@", launchTarget];
    }
    [arguments addObject:@"-cp"];
    [arguments addObject:classpath];
    [arguments addObject:@"net.kdt.pojavlaunch.PojavLauncher"];

    NSString *entryPoint = launchJar ? @"-jar" : username;
    NSString *entryTarget = launchJar ? launchTarget : launchTarget[@"id"];
    if (!entryPoint || !entryTarget) {
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @"Missing the JVM launch target or Minecraft account.");
        return 1;
    }
    [arguments addObject:entryPoint];
    [arguments addObject:entryTarget];

    const char *margv[1000];
    const NSUInteger capacity = sizeof(margv) / sizeof(margv[0]);
    if (arguments.count >= capacity) {
        NSLog(@"[JavaLauncher] Refused %lu JVM arguments (limit %lu)",
              (unsigned long)arguments.count, (unsigned long)(capacity - 1));
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @"Too many JVM arguments. Reduce the custom JVM flags and try again.");
        return 1;
    }
    int margc = (int)arguments.count;
    for (int i = 0; i < margc; i++) {
        margv[i] = arguments[i].UTF8String;
        if (!margv[i]) {
            UIKit_returnToSplitView();
            showDialog(localize(@"Error", nil), @"A JVM argument could not be encoded as UTF-8.");
            return 1;
        }
    }
    margv[margc] = NULL;

    NSString *jliPath = isJava8 ? java8JLIPath : [javaHome stringByAppendingPathComponent:@"lib/libjli.dylib"];
    void *libjli = dlopen(jliPath.fileSystemRepresentation, RTLD_GLOBAL);
    if (!libjli) {
        const char *error = dlerror();
        NSLog(@"[Init] JLI lib = NULL: %s", error);
        UIKit_returnToSplitView();
        showDialog(localize(@"Error", nil), @(error));
        return 1;
    }

    pJLI_Launch = (JLI_Launch_func *)dlsym(libjli, "JLI_Launch");

    if (NULL == pJLI_Launch) {
        NSLog(@"[Init] JLI_Launch = NULL");
        return -2;
    }

    NSLog(@"[Init] Calling JLI_Launch");

    // Cr4shed known issue: exit after crash dump,
    // reset signal handler so that JVM can catch them
    signal(SIGSEGV, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    signal(SIGBUS, SIG_DFL);
    signal(SIGILL, SIG_DFL);
    signal(SIGFPE, SIG_DFL);

    // Free split VC
    tmpRootVC = nil;

    id thermalObserver = nil;
    if (traceM1Hitches) {
        RAYMinecraft26SetM1HitchTrace(YES);
        thermalObserver = observeThermalState();
    }

    int status = pJLI_Launch(margc, margv,
                   0, NULL, // sizeof(const_jargs) / sizeof(char *), const_jargs,
                   0, NULL, // sizeof(const_appclasspath) / sizeof(char *), const_appclasspath,
                   // These values are ignored in Java 17, so keep it anyways
                   "1.8.0-internal",
                   "1.8",

                   "java", "openjdk",
                   /* (const_jargs != NULL) ? JNI_TRUE : */ JNI_FALSE,
                   JNI_TRUE, JNI_FALSE, JNI_TRUE);
    if (traceM1Hitches) {
        [NSNotificationCenter.defaultCenter removeObserver:thermalObserver];
        RAYMinecraft26SetM1HitchTrace(NO);
    }
    return status;
}

int launchJVM(NSString *username, id launchTarget, int width, int height, int minVersion) {
    if (atomic_flag_test_and_set_explicit(&jvmLaunchInProgress, memory_order_acquire)) {
        NSLog(@"[JavaLauncher] A JVM launch is already in progress");
        return 1;
    }
    atomic_store_explicit(&javaGUILaunchActive, [launchTarget isKindOfClass:NSString.class], memory_order_release);
    int status = launchJVMInternal(username, launchTarget, width, height, minVersion);
    atomic_store_explicit(&minecraft26RuntimeActive, false, memory_order_release);
    atomic_store_explicit(&javaGUILaunchActive, false, memory_order_release);
    atomic_flag_clear_explicit(&jvmLaunchInProgress, memory_order_release);
    return status;
}
