/*
 * V3 input bridge implementation.
 *
 * Status:
 * - Active development
 * - Works with some bugs:
 *  + Modded versions gives broken stuff..
 */

#import <UIKit/UIKit.h>
#import "AppDelegate.h"
#import "SurfaceViewController.h"
#import "MinecraftOptionUtils.h"

#include <assert.h>
#include <dlfcn.h>
#include <libgen.h>
#include <stdlib.h>
#include <stdatomic.h>

#include "jni.h"
#include "glfw_keycodes.h"
#include "ios_uikit_bridge.h"
#include "utils.h"

#include "JavaLauncher.h"

// SDL is bundled only in the Minecraft 26.3 IPA.
static void (*sdlResize)(void);
static void (*sdlFocus)(bool);
static void (*sdlKey)(int, bool);
static void (*sdlText)(const char *);
static void (*sdlMouseMotion)(bool, float, float);
static void (*sdlMouseButton)(int, bool);
static void (*sdlMouseWheel)(float, float);
static bool (*vulkanSetActive)(bool);
static void (*vulkanWillResignActive)(void);
static void (*vulkanEnterBackground)(void);
static void (*vulkanConfigureM0b)(const char *, bool);
static void (*vulkanConfigureM1)(const char *);
static void (*vulkanSetM1HitchTrace)(bool);
static NSString *const m1SafeStartKey = @"ray.m1.safeStart";

static void RAYM1Restart(void) {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:m1SafeStartKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            showDialog(@"Vulkan restart required",
                       @"Close Amethyst in the app switcher and reopen it to use Vulkan presentation.");
        }
    });
}

static void RAYSDLGrabChanged(bool grabbed) {
    if (isGrabbing != grabbed) {
        isGrabbing = grabbed;
        UIViewController *controller = UIWindow.mainWindow.rootViewController;
        if ([controller isKindOfClass:SurfaceViewController.class]) {
            [(SurfaceViewController *)controller updateGrabState];
        }
    }
}

BOOL RAYSDLPrepare(UIView *view, NSString *libraryPath, NSString **error) {
    if (!view.window || ![view.layer isKindOfClass:CAMetalLayer.class]) {
        *error = @"Minecraft 26.3 needs an attached Metal game view.";
        return NO;
    }

    void *library = dlopen(libraryPath.fileSystemRepresentation, RTLD_LOCAL | RTLD_NOW);
    if (!library) {
        *error = [NSString stringWithFormat:@"Could not load SDL 3.4.14: %s", dlerror()];
        return NO;
    }

    void (*attach)(void *, void (*)(bool)) = dlsym(library, "RAYSDL_AttachView");
    void (*mainReady)(void) = dlsym(library, "SDL_SetMainReady");
    sdlResize = dlsym(library, "RAYSDL_Resize");
    sdlFocus = dlsym(library, "RAYSDL_Focus");
    sdlKey = dlsym(library, "RAYSDL_Key");
    sdlText = dlsym(library, "RAYSDL_Text");
    sdlMouseMotion = dlsym(library, "RAYSDL_MouseMotion");
    sdlMouseButton = dlsym(library, "RAYSDL_MouseButton");
    sdlMouseWheel = dlsym(library, "RAYSDL_MouseWheel");
    if (!attach || !mainReady || !sdlResize || !sdlFocus || !sdlKey || !sdlText ||
        !sdlMouseMotion || !sdlMouseButton || !sdlMouseWheel) {
        // Keep the image loaded so any resolved pointers remain valid.
        *error = @"The bundled SDL is missing the RAYLauncher UIKit bridge.";
        return NO;
    }
    NSString *runtimeDirectory = libraryPath.stringByDeletingLastPathComponent;
    NSString *shimPath = [runtimeDirectory stringByAppendingPathComponent:@"libRAYVulkan.dylib"];
    NSString *driverPath = [runtimeDirectory stringByAppendingPathComponent:@"libMoltenVK.dylib"];
    void *shim = dlopen(shimPath.fileSystemRepresentation, RTLD_LOCAL | RTLD_NOW);
    if (!shim) {
        *error = [NSString stringWithFormat:@"Could not load the Vulkan shim: %s", dlerror()];
        return NO;
    }
    bool (*initializeVulkan)(const char *) = dlsym(shim, "RAYVulkanInitialize");
    bool (*setActive)(bool) = dlsym(shim, "RAYVulkanSetActive");
    void (*enterBackground)(void) = dlsym(shim, "RAYVulkanEnterBackground");
    if (!initializeVulkan || !setActive || !enterBackground || !initializeVulkan(driverPath.fileSystemRepresentation)) {
        *error = @"Could not initialize the bundled Vulkan shim and MoltenVK.";
        return NO;
    }
    vulkanSetActive = setActive;
    vulkanWillResignActive = dlsym(shim, "RAYVulkanWillResignActive");
    vulkanEnterBackground = enterBackground;
    vulkanConfigureM0b = dlsym(shim, "RAYVulkanConfigureM0b");
    vulkanConfigureM1 = dlsym(shim, "RAYVulkanConfigureM1");
    vulkanSetM1HitchTrace = dlsym(shim, "RAYVulkanM1SetHitchTrace");
    void (*setMetalHost)(void *, void (*)(void)) = dlsym(shim, "RAYVulkanM1SetHost");
    if (setMetalHost) setMetalHost((__bridge void *)view.layer, RAYM1Restart);
    if (!vulkanSetActive(view.window.windowScene.activationState == UISceneActivationStateForegroundActive)) {
        *error = @"Reopen the launcher to restart Vulkan after a background timeout.";
        return NO;
    }

    attach((__bridge void *)view, RAYSDLGrabChanged);
    mainReady();
    return YES;
}

BOOL RAYMinecraft26SetSceneActive(BOOL active) {
    if (!RAYMinecraft26RuntimeIsActive() || !vulkanSetActive) return YES;
    if (active) {
        sdlResize();
        sdlFocus(true);
    } else {
        if (vulkanWillResignActive) vulkanWillResignActive();
        else vulkanSetActive(false);
        CallbackBridge_pauseGameIfNeed();
        sdlFocus(false);
        return YES;
    }
    return vulkanSetActive(true);
}

void RAYMinecraft26ConfigureM0b(NSString *mode, BOOL verifyReuse) {
    if (vulkanConfigureM0b) vulkanConfigureM0b(mode.UTF8String, verifyReuse);
}

NSString *RAYMinecraft26ConfigureM1(NSString *mode) {
    if (!vulkanConfigureM1) return @"off";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:m1SafeStartKey]) {
        [defaults removeObjectForKey:m1SafeStartKey];
        NSLog(@"[M1] Safe launch selected Vulkan after a presentation failure");
        mode = @"off";
    }
    vulkanConfigureM1(mode.UTF8String);
    return mode;
}

void RAYMinecraft26SetM1HitchTrace(BOOL enabled) {
    if (vulkanSetM1HitchTrace) vulkanSetM1HitchTrace(enabled);
}

void RAYMinecraft26EnterBackground(void) {
    if (RAYMinecraft26RuntimeIsActive() && vulkanEnterBackground) vulkanEnterBackground();
}

BOOL RAYSDLSubmitText(NSString *text) {
    if (!RAYMinecraft26RuntimeIsActive() || !sdlText) return NO;
    if (text.length && [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound) {
        sdlText(text.UTF8String);
    }
    return YES;
}

static int RAYSDLScancode(int key) {
    // SDL scancodes follow the USB HID keyboard usage page.
    if (key >= GLFW_KEY_A && key <= GLFW_KEY_Z) return 4 + key - GLFW_KEY_A;
    if (key >= GLFW_KEY_1 && key <= GLFW_KEY_9) return 30 + key - GLFW_KEY_1;
    if (key >= GLFW_KEY_F1 && key <= GLFW_KEY_F12) return 58 + key - GLFW_KEY_F1;
    if (key >= GLFW_KEY_F13 && key <= GLFW_KEY_F24) return 104 + key - GLFW_KEY_F13;
    if (key >= GLFW_KEY_NUMPAD_1 && key <= GLFW_KEY_NUMPAD_9) return 89 + key - GLFW_KEY_NUMPAD_1;

    switch (key) {
        case GLFW_KEY_0: return 39;
        case GLFW_KEY_ENTER: return 40;
        case GLFW_KEY_ESCAPE: return 41;
        case GLFW_KEY_BACKSPACE: return 42;
        case GLFW_KEY_TAB: return 43;
        case GLFW_KEY_SPACE: return 44;
        case GLFW_KEY_MINUS: return 45;
        case GLFW_KEY_EQUAL: return 46;
        case GLFW_KEY_LEFT_BRACKET: return 47;
        case GLFW_KEY_RIGHT_BRACKET: return 48;
        case GLFW_KEY_BACKSLASH: return 49;
        case GLFW_KEY_SEMICOLON: return 51;
        case GLFW_KEY_APOSTROPHE: return 52;
        case GLFW_KEY_GRAVE_ACCENT: return 53;
        case GLFW_KEY_COMMA: return 54;
        case GLFW_KEY_PERIOD: return 55;
        case GLFW_KEY_SLASH: return 56;
        case GLFW_KEY_CAPS_LOCK: return 57;
        case GLFW_KEY_PRINT_SCREEN: return 70;
        case GLFW_KEY_SCROLL_LOCK: return 71;
        case GLFW_KEY_PAUSE: return 72;
        case GLFW_KEY_INSERT: return 73;
        case GLFW_KEY_HOME: return 74;
        case GLFW_KEY_PAGE_UP: return 75;
        case GLFW_KEY_DELETE: return 76;
        case GLFW_KEY_END: return 77;
        case GLFW_KEY_PAGE_DOWN: return 78;
        case GLFW_KEY_DPAD_RIGHT: return 79;
        case GLFW_KEY_DPAD_LEFT: return 80;
        case GLFW_KEY_DPAD_DOWN: return 81;
        case GLFW_KEY_DPAD_UP: return 82;
        case GLFW_KEY_NUM_LOCK: return 83;
        case GLFW_KEY_NUMPAD_DIVIDE: return 84;
        case GLFW_KEY_NUMPAD_MULTIPLY: return 85;
        case GLFW_KEY_NUMPAD_SUBTRACT: return 86;
        case GLFW_KEY_NUMPAD_ADD: return 87;
        case GLFW_KEY_NUMPAD_ENTER: return 88;
        case GLFW_KEY_NUMPAD_0: return 98;
        case GLFW_KEY_NUMPAD_DECIMAL: return 99;
        case GLFW_KEY_MENU: return 101;
        case GLFW_KEY_NUMPAD_EQUAL: return 103;
        case GLFW_KEY_LEFT_CONTROL: return 224;
        case GLFW_KEY_LEFT_SHIFT: return 225;
        case GLFW_KEY_LEFT_ALT: return 226;
        case GLFW_KEY_LEFT_SUPER: return 227;
        case GLFW_KEY_RIGHT_CONTROL: return 228;
        case GLFW_KEY_RIGHT_SHIFT: return 229;
        case GLFW_KEY_RIGHT_ALT: return 230;
        case GLFW_KEY_RIGHT_SUPER: return 231;
        default: return 0;
    }
}

jint (*orig_ProcessImpl_forkAndExec)(JNIEnv *env, jobject process, jint mode, jbyteArray helperpath, jbyteArray prog, jbyteArray argBlock, jint argc, jbyteArray envBlock, jint envc, jbyteArray dir, jintArray std_fds, jboolean redirectErrorStream);
jlong (*orig_ProcessHandleImpl_isAlive0)(JNIEnv *env, jclass clazz, jlong jpid);

NSString* processPath(NSString* path) {
    if ([path hasPrefix:@"file:"]) {
        path = [path substringFromIndex:5].stringByRemovingPercentEncoding;
    }
    path = path.stringByResolvingSymlinksInPath;

    NSString *prefix = @"file";
    if ([UIApplication.sharedApplication canOpenURL:[NSURL URLWithString:@"shareddocuments://"]] &&
      ![path hasPrefix:@"/var/mobile/Documents"]) {
        // Prefer opening in Files if containerized
        prefix = @"shareddocuments";
    } else if ([UIApplication.sharedApplication canOpenURL:[NSURL URLWithString:@"filza://"]]) {
        // Open in Filza if installed
        prefix = @"filza";
    } else if ([UIApplication.sharedApplication canOpenURL:[NSURL URLWithString:@"santander://"]]) {
        // Open in Santander if installed
        prefix = @"santander";
    }

    return [NSString stringWithFormat:@"%@://%@", prefix, path];
}

void openURLGlobal(NSString *path) {
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([path hasPrefix:@"http"]) {
            openLink(UIWindow.mainWindow.rootViewController, [NSURL URLWithString:path]);
            dispatch_group_leave(group);
            return;
        }
        NSString *realPath = processPath(path);
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:realPath] options:@{} completionHandler:^(BOOL success) {
            if (success) {
                NSLog(@"Opened \"%@\"", realPath);
            } else {
                NSLog(@"Failed to open \"%@\"", realPath);
            }
            dispatch_group_leave(group);
        }];
    });

    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

/**
 * Hooked version of java.lang.UNIXProcess.forkAndExec()
 * which is used to handle the "open" command.
 */
jint
hooked_ProcessImpl_forkAndExec(JNIEnv *env, jobject process, jint mode, jbyteArray helperpath, jbyteArray prog, jbyteArray argBlock, jint argc, jbyteArray envBlock, jint envc, jbyteArray dir, jintArray std_fds, jboolean redirectErrorStream) {
    char *pProg = (char *)((*env)->GetByteArrayElements(env, prog, NULL));

    // Here we only handle the "open" command
    if (strcmp(basename(pProg), "open")) {
        (*env)->ReleaseByteArrayElements(env, prog, (jbyte *)pProg, 0);
        return orig_ProcessImpl_forkAndExec(env, process, mode, helperpath, prog, argBlock, argc, envBlock, envc, dir, std_fds, redirectErrorStream);
    }

    char *path = (char *)((*env)->GetByteArrayElements(env, argBlock, NULL));
    openURLGlobal(@(path));

    (*env)->ReleaseByteArrayElements(env, prog, (jbyte *)pProg, 0);
    (*env)->ReleaseByteArrayElements(env, argBlock, (jbyte *)path, 0);
    return 0;
}

/**
 * Hooked version of java.lang.ProcessHandleImpl.isAlive0()
 * which is used to ignore "Operation not permitted"
 */
jlong hooked_ProcessHandleImpl_isAlive0(JNIEnv *env, jclass clazz, jlong jpid) {
    jlong result = orig_ProcessHandleImpl_isAlive0(env, clazz, jpid);
    if ((*env)->ExceptionOccurred(env)) {
        (*env)->ExceptionClear(env);
    }
    return result;
}

// Part of awt_bridge
void CTCClipboard_nQuerySystemClipboard(JNIEnv *env, jclass clazz) {
    if(method_SystemClipboardDataReceived == NULL) {
        class_CTCClipboard = (*env)->NewGlobalRef(env, clazz);
        method_SystemClipboardDataReceived = (*env)->GetStaticMethodID(env, clazz, "systemClipboardDataReceived", "(Ljava/lang/String;Ljava/lang/String;)V");
    }
    // From Java_net_kdt_pojavlaunch_AWTInputBridge_nativeClipboardReceived
    // Note: we cannot use main_queue here as it will cause deadlock
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        JNIEnv *env;
        (*runtimeJavaVMPtr)->AttachCurrentThread(runtimeJavaVMPtr, &env, NULL);
        const char* mimeChars = "text/plain";
        (*env)->CallStaticVoidMethod(env, class_CTCClipboard, method_SystemClipboardDataReceived,
            UIKit_accessClipboard(env, CLIPBOARD_PASTE, NULL),
            (*env)->NewStringUTF(env, mimeChars));
        (*runtimeJavaVMPtr)->DetachCurrentThread(runtimeJavaVMPtr);
    });
}

void CTCClipboard_nPutClipboardData(JNIEnv* env, jclass clazz, jstring clipboardData, jstring clipboardDataMime) {
    // TODO: handle non-text data(?)
    UIKit_accessClipboard(env, CLIPBOARD_COPY, clipboardData);
}

void CTCDesktopPeer_openGlobal(JNIEnv *env, jclass clazz, jstring path) {
    const char* stringChars = (*env)->GetStringUTFChars(env, path, NULL);
    openURLGlobal(@(stringChars));
    (*env)->ReleaseStringUTFChars(env, path, stringChars);
}

void hackFix18LWJGL(void *addr) {
    addr = (void *)((uintptr_t)addr & ~PAGE_MASK);
    if(DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED)) return;
    if(!mprotect(addr, PAGE_SIZE, PROT_READ | PROT_EXEC)) return;
    // FIXME: For some reason the one page in liblwjgl.dylib is mapped as r-x/rwx (COW), and recent builds on iOS 18 switches it to r--/rw- causing codesign failure. Here we hack it to map anon page to get r-x back
    char tempPage[PAGE_SIZE];
    memcpy(tempPage, addr, PAGE_SIZE);
    void *result = mmap(addr, PAGE_SIZE, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(result != MAP_FAILED);
    memcpy(addr, tempPage, PAGE_SIZE);
    mprotect(addr, PAGE_SIZE, PROT_READ | PROT_EXEC);
}

void registerOpenHandler(JNIEnv *env) {
    jclass cls;

    // Hook forkAndExec
    orig_ProcessImpl_forkAndExec = dlsym(RTLD_DEFAULT, "Java_java_lang_UNIXProcess_forkAndExec");
    if (!orig_ProcessImpl_forkAndExec) {
        orig_ProcessImpl_forkAndExec = dlsym(RTLD_DEFAULT, "Java_java_lang_ProcessImpl_forkAndExec");
        cls = (*env)->FindClass(env, "java/lang/ProcessImpl");
    } else {
        cls = (*env)->FindClass(env, "java/lang/UNIXProcess");
    }
    JNINativeMethod forkAndExecMethod[] = {
        {"forkAndExec", "(I[B[B[BI[BI[B[IZ)I", (void *)&hooked_ProcessImpl_forkAndExec}
    };
    (*env)->RegisterNatives(env, cls, forkAndExecMethod, 1);

    // (Java 17 only) Hook isAlive0
    cls = (*env)->FindClass(env, "java/lang/ProcessHandleImpl");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 8
        (*env)->ExceptionClear(env);
    } else {
        orig_ProcessHandleImpl_isAlive0 = dlsym(RTLD_DEFAULT, "Java_java_lang_ProcessHandleImpl_isAlive0");
        JNINativeMethod isAlive0Method[] = {
            {"isAlive0", "(J)J", (void *)&hooked_ProcessHandleImpl_isAlive0}
        };
        (*env)->RegisterNatives(env, cls, isAlive0Method, 1);
    }

    // Register CTCClipboard natives
    cls = (*env)->FindClass(env, "net/java/openjdk/cacio/ctc/CTCClipboard");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 17
        (*env)->ExceptionClear(env);
        cls = (*env)->FindClass(env, "com/github/caciocavallosilano/cacio/ctc/CTCClipboard");
    }
    JNINativeMethod clipboardMethods[] = {
        {"nQuerySystemClipboard", "()V", (void *)&CTCClipboard_nQuerySystemClipboard},
        {"nPutClipboardData", "(Ljava/lang/String;Ljava/lang/String;)V", (void *)&CTCClipboard_nPutClipboardData}
    };
    (*env)->RegisterNatives(env, cls, clipboardMethods, 2);

    // Register CTCDesktopPeer natives
    cls = (*env)->FindClass(env, "net/java/openjdk/cacio/ctc/CTCDesktopPeer");
    if ((*env)->ExceptionOccurred(env)) {
        // Java 17, not available
        //(*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        return;
    }
    JNINativeMethod peerOpenMethods[] = {
        {"openFile", "(Ljava/lang/String;)V", (void *)&CTCDesktopPeer_openGlobal},
        {"openUri", "(Ljava/lang/String;)V", (void *)&CTCDesktopPeer_openGlobal}
    };
    (*env)->RegisterNatives(env, cls, peerOpenMethods, 2);
}

// JNI_OnLoad
void JNI_OnLoadGLFW() {
    vmGlfwClass = (*runtimeJNIEnvPtr)->NewGlobalRef(runtimeJNIEnvPtr, (*runtimeJNIEnvPtr)->FindClass(runtimeJNIEnvPtr, "org/lwjgl/glfw/GLFW"));
    method_internalWindowSizeChanged = (*runtimeJNIEnvPtr)->GetStaticMethodID(runtimeJNIEnvPtr, vmGlfwClass, "internalWindowSizeChanged", "(JII)V");
    jfieldID field_keyDownBuffer = (*runtimeJNIEnvPtr)->GetStaticFieldID(runtimeJNIEnvPtr, vmGlfwClass, "keyDownBuffer", "Ljava/nio/ByteBuffer;");
    jobject keyDownBufferJ = (*runtimeJNIEnvPtr)->GetStaticObjectField(runtimeJNIEnvPtr, vmGlfwClass, field_keyDownBuffer);
    keyDownBuffer = (*runtimeJNIEnvPtr)->GetDirectBufferAddress(runtimeJNIEnvPtr, keyDownBufferJ);
}

jint JNI_OnLoad(JavaVM* vm, void* reserved) {
    runtimeJavaVMPtr = vm;

    JNIEnv *env;
    (*runtimeJavaVMPtr)->GetEnv(runtimeJavaVMPtr, (void **)&env, JNI_VERSION_1_4);
    registerOpenHandler(env);
    runtimeJNIEnvPtr = env;
    if (!RAYJavaGUILaunchIsActive() && !RAYMinecraft26RuntimeIsActive()) {
        JNI_OnLoadGLFW();
    }

    return JNI_VERSION_1_4;
}

// Should be?
void JNI_OnUnload(JavaVM* vm, void* reserved) {
    runtimeJNIEnvPtr = NULL;
}

#define ADD_CALLBACK_WWIN(NAME) \
JNIEXPORT jlong JNICALL Java_org_lwjgl_glfw_GLFW_nglfwSet##NAME##Callback(JNIEnv * env, jclass cls, jlong window, jlong callbackptr) { \
    void** oldCallback = (void**) &GLFW_invoke_##NAME; \
    GLFW_invoke_##NAME = (GLFW_invoke_##NAME##_func*) (uintptr_t) callbackptr; \
    return (jlong) (uintptr_t) *oldCallback; \
}

ADD_CALLBACK_WWIN(Char)
ADD_CALLBACK_WWIN(CharMods)
ADD_CALLBACK_WWIN(CursorEnter)
ADD_CALLBACK_WWIN(CursorPos)
ADD_CALLBACK_WWIN(FramebufferSize)
ADD_CALLBACK_WWIN(Key)
ADD_CALLBACK_WWIN(MouseButton)
ADD_CALLBACK_WWIN(Scroll)
ADD_CALLBACK_WWIN(WindowPos)
ADD_CALLBACK_WWIN(WindowSize)

#undef ADD_CALLBACK_WWIN

void handleFramebufferSizeJava(void* window, int w, int h) {
    if(GLFW_invoke_CursorEnter)GLFW_invoke_CursorEnter(window, 1);
    if(GLFW_invoke_WindowPos)GLFW_invoke_WindowPos(window, 0, 0);
    (*runtimeJNIEnvPtr)->CallStaticVoidMethod(runtimeJNIEnvPtr, vmGlfwClass, method_internalWindowSizeChanged, (long)window, w, h);
}

void pojavPumpEvents(void* window) {
    static BOOL setInputReady = NO;
    if(!setInputReady) {
        setInputReady = YES;
        CallbackBridge_nativeSetInputReady(YES);
    }
    //__android_log_print(ANDROID_LOG_INFO, "input_bridge_v3", "pojavPumpevents %d", eventCounter);
    size_t counter = atomic_load_explicit(&eventCounter, memory_order_acquire);
    if((cLastX != cursorX || cLastY != cursorY) && GLFW_invoke_CursorPos) {
        cLastX = cursorX;
        cLastY = cursorY;
        if (isUseStackQueueCall)
            GLFW_invoke_CursorPos(window, cursorX, cursorY);
    }
    for(size_t i = 0; i < counter; i++) {
        GLFWInputEvent event = events[i];
        switch(event.type) {
            case EVENT_TYPE_CHAR:
                if(GLFW_invoke_Char) GLFW_invoke_Char(window, event.i1);
                break;
            case EVENT_TYPE_CHAR_MODS:
                if(GLFW_invoke_CharMods) GLFW_invoke_CharMods(window, event.i1, event.i2);
                break;
            case EVENT_TYPE_KEY:
                if(GLFW_invoke_Key) GLFW_invoke_Key(window, event.i1, event.i2, event.i3, event.i4);
                break;
            case EVENT_TYPE_MOUSE_BUTTON:
                if(GLFW_invoke_MouseButton) GLFW_invoke_MouseButton(window, event.i1, event.i2, event.i3);
                break;
            case EVENT_TYPE_SCROLL:
                if(GLFW_invoke_Scroll) GLFW_invoke_Scroll(window, event.f1, event.f2);
                break;
            case EVENT_TYPE_FRAMEBUFFER_SIZE:
                handleFramebufferSizeJava(window, event.i1, event.i2);
                if(GLFW_invoke_FramebufferSize) GLFW_invoke_FramebufferSize(window, event.i1, event.i2);
                break;
            case EVENT_TYPE_WINDOW_SIZE:
                handleFramebufferSizeJava(window, event.i1, event.i2);
                if(GLFW_invoke_WindowSize) GLFW_invoke_WindowSize(window, event.i1, event.i2);
                break;
        }
    }
    atomic_store_explicit(&eventCounter, counter, memory_order_release);
}
void pojavRewindEvents() {
    atomic_store_explicit(&eventCounter, 0, memory_order_release);
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_nglfwGetCursorPos(JNIEnv *env, jclass clazz, jlong window, jobject xpos,
                                          jobject ypos) {
    *(double*)(*env)->GetDirectBufferAddress(env, xpos) = cursorX;
    *(double*)(*env)->GetDirectBufferAddress(env, ypos) = cursorY;
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_nglfwGetCursorPosA(JNIEnv *env, jclass clazz, jlong window,
                                            jdoubleArray xpos, jdoubleArray ypos) {
    (*env)->SetDoubleArrayRegion(env, xpos, 0,1, &cursorX);
    (*env)->SetDoubleArrayRegion(env, ypos, 0,1, &cursorY);
}

JNIEXPORT void JNICALL
Java_org_lwjgl_glfw_GLFW_glfwSetCursorPos(JNIEnv *env, jclass clazz, jlong window, jdouble xpos,
                                          jdouble ypos) {
    cLastX = cursorX = xpos;
    cLastY = cursorY = ypos;
}

void sendData(short type, int i1, int i2, short i3, short i4) {
    size_t counter = atomic_load_explicit(&eventCounter, memory_order_acquire);
    if (counter < 7999) {
        GLFWInputEvent *event = &events[counter++];
        event->type = type;
        event->i1 = i1;
        event->i2 = i2;
        event->i3 = i3;
        event->i4 = i4;
    }
    atomic_store_explicit(&eventCounter, counter, memory_order_release);
}

void sendDataFloat(short type, float i1, float i2, short i3, short i4) {
    size_t counter = atomic_load_explicit(&eventCounter, memory_order_acquire);
    if (counter < 7999) {
        GLFWInputEvent *event = &events[counter++];
        event->type = type;
        event->f1 = i1;
        event->f2 = i2;
        event->i3 = i3;
        event->i4 = i4;
    }
    atomic_store_explicit(&eventCounter, counter, memory_order_release);
}

void closeGLFWWindow() {
    NSLog(@"Closing GLFW window");

    /*
    jclass glfwClazz = (*runtimeJNIEnvPtr)->FindClass(runtimeJNIEnvPtr, "org/lwjgl/glfw/GLFW");
    assert(glfwClazz != NULL);
    jmethodID glfwMethod = (*runtimeJNIEnvPtr)->GetStaticMethodID(runtimeJNIEnvPtr, glfwMethod, "glfwSetWindowShouldClose", "(JZ)V");
    assert(glfwMethod != NULL);
    
    (*runtimeJNIEnvPtr)->CallStaticVoidMethod(
        runtimeJNIEnvPtr,
        glfwClazz, glfwMethod,
        (jlong) showingWindow, JNI_TRUE
    );
    */
    exit(-1);
}

const int hotbarKeys[9] = {
    GLFW_KEY_1, GLFW_KEY_2, GLFW_KEY_3,
    GLFW_KEY_4, GLFW_KEY_5, GLFW_KEY_6,
    GLFW_KEY_7, GLFW_KEY_8, GLFW_KEY_9
};
int mcscale(CGFloat input) {
    return (int)((guiScale * input)/resolutionScale);
}
int callback_SurfaceViewController_touchHotbar(CGFloat x, CGFloat y) {
    if (isGrabbing == JNI_FALSE) {
        return -1;
    }

    int barHeight = mcscale(20);
    int barY = physicalHeight - barHeight;
    if (y < barY) return -1;

    int barWidth = mcscale(180);
    int barX = (physicalWidth / 2) - (barWidth / 2);
    if (x < barX || x >= barX + barWidth) return -1;

    return hotbarKeys[(int) MathUtils_map(x, barX, barX + barWidth, 0, 9)];
}

JNIEXPORT jstring JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeClipboard(JNIEnv* env, jclass clazz, jint action, jstring copySrc) {
    NSDebugLog(@"Debug: Clipboard access is going on\n");
    return UIKit_accessClipboard(env, action, copySrc);
}

JNIEXPORT void JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeSetGrabbing(JNIEnv* env, jclass clazz, jboolean grabbing, jfloat xset, jfloat yset) {
    isGrabbing = grabbing;
    
    if(grabbing) {
        [MinecraftOptionUtils.sharedInstance updateMCGuiScale];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        SurfaceViewController *vc = ((SurfaceViewController *)UIWindow.mainWindow.rootViewController);
        [vc updateGrabState];
    });
}

JNIEXPORT jboolean JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeIsGrabbing(JNIEnv* env, jclass clazz) {
    return isGrabbing;
}

void CallbackBridge_nativeSetInputReady(BOOL inputReady) {
    isInputReady = inputReady;
    if (inputReady) {
        if (GLFW_invoke_FramebufferSize) {
            hackFix18LWJGL(GLFW_invoke_FramebufferSize);
            GLFW_invoke_FramebufferSize((void*) showingWindow, windowWidth, windowHeight);
        }
        if (GLFW_invoke_WindowSize) {
            GLFW_invoke_FramebufferSize((void*) showingWindow, windowWidth, windowHeight);
        }
    }
}

BOOL CallbackBridge_nativeSendChar(jchar codepoint /* jint codepoint */) {
    if (GLFW_invoke_Char && isInputReady) {
        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_CHAR, codepoint, 0, 0, 0);
        } else {
            GLFW_invoke_Char((void*) showingWindow, (unsigned int) codepoint);
            // return lwjgl2_triggerCharEvent(codepoint);
        }
        return YES;
    }
    return NO;
}

BOOL CallbackBridge_nativeSendCharMods(jchar codepoint, int mods) {
    if (GLFW_invoke_CharMods && isInputReady) {
        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_CHAR_MODS, (unsigned int) codepoint, mods, 0, 0);
        } else {
            GLFW_invoke_CharMods((void*) showingWindow, codepoint, mods);
        }
        return YES;
    }
    return NO;
}
/*
JNIEXPORT void JNICALL Java_org_lwjgl_glfw_CallbackBridge_nativeSendCursorEnter(JNIEnv* env, jclass clazz, jint entered) {
    if (GLFW_invoke_CursorEnter && isInputReady) {
        GLFW_invoke_CursorEnter(showingWindow, entered);
    }
}
*/
void CallbackBridge_nativeSendCursorPos(char event, CGFloat x, CGFloat y) {
    if (RAYMinecraft26RuntimeIsActive()) {
        void (^sendMotion)(void) = ^{
            GameSurfaceView *view = SurfaceViewController.surface;
            BOOL relative = event == ACTION_MOVE_MOTION && isGrabbing;
            CGFloat scale = isGrabbing ? view.window.screen.scale : view.layer.contentsScale;
            if (sdlMouseMotion && scale > 0 && (!isGrabbing || relative)) {
                sdlMouseMotion(relative, x / scale, y / scale);
            }
        };
        if (NSThread.isMainThread) sendMotion();
        else dispatch_async(dispatch_get_main_queue(), sendMotion);
        return;
    }
    if (!GLFW_invoke_CursorPos || !isInputReady) return;

    switch (event) {
        case ACTION_DOWN:
        case ACTION_UP:
            if (!isGrabbing) {
                cursorX = x;
                cursorY = y;
            }
            break;

        case ACTION_MOVE:
            if (isGrabbing) {
                cursorX += x - cLastX;
                cursorY += y - cLastY;
            } else {
                cursorX = x;
                cursorY = y;
            }
            break;

        case ACTION_MOVE_MOTION:
            cursorX += x;
            cursorY += y;
            break;
    }

    if (!isUseStackQueueCall) {
        GLFW_invoke_CursorPos((void*) showingWindow, (double) cursorX, (double) cursorY);
    }
}

char getKeyModifiers(int key, int action) {
    static char currMods;
    char mod;
    switch (key) {
        case GLFW_KEY_LEFT_SHIFT:
            mod = GLFW_MOD_SHIFT;
            break;
        case GLFW_KEY_LEFT_CONTROL:
            mod = GLFW_MOD_CONTROL;
            break;
        case GLFW_KEY_LEFT_ALT:
            mod = GLFW_MOD_ALT;
            break;
        case GLFW_KEY_CAPS_LOCK:
            mod = GLFW_MOD_CAPS_LOCK;
            break;
        case GLFW_KEY_NUM_LOCK:
            mod = GLFW_MOD_NUM_LOCK;
            break;
        default:
            return currMods;
    }
    if (action) {
        currMods |= mod;
    } else {
        currMods &= ~mod;
    }
    return currMods;
}

void CallbackBridge_nativeSendKey(int key, int scancode, int action, int mods) {
    if (RAYMinecraft26RuntimeIsActive()) {
        void (^sendKey)(void) = ^{
            if (sdlKey) sdlKey(key == 0 ? scancode : RAYSDLScancode(key), action != 0);
        };
        if (NSThread.isMainThread) sendKey();
        else dispatch_async(dispatch_get_main_queue(), sendKey);
        return;
    }
    if (GLFW_invoke_Key && isInputReady) {
        keyDownBuffer[MAX(0, key-31)]=(jbyte)action;
        if (mods == 0) {
            mods = getKeyModifiers(key, action);
        }

        if (isUseStackQueueCall) {
            sendData(EVENT_TYPE_KEY, key, scancode, action, mods);
        } else {
            GLFW_invoke_Key((void*) showingWindow, key, scancode, action, mods);
        }
    }

    // On macOS, Minecraft expects the Command key
    if (key == GLFW_KEY_LEFT_CONTROL) {
        CallbackBridge_nativeSendKey(GLFW_KEY_LEFT_SUPER, 0, action, mods);
    } else if (key == GLFW_KEY_RIGHT_CONTROL) {
        CallbackBridge_nativeSendKey(GLFW_KEY_RIGHT_SUPER, 0, action, mods);
    }
}

void CallbackBridge_nativeSendMouseButton(int button, int action, int mods) {
    if (RAYMinecraft26RuntimeIsActive()) {
        static const int sdlButtons[] = {1, 3, 2, 4, 5};
        if (sdlMouseButton && button >= 0 && button < (int)(sizeof(sdlButtons) / sizeof(sdlButtons[0]))) {
            void (^sendButton)(void) = ^{
                sdlMouseButton(sdlButtons[button], action != 0);
            };
            if (NSThread.isMainThread) sendButton();
            else dispatch_async(dispatch_get_main_queue(), sendButton);
        }
        return;
    }
    if (isInputReady) {
        if (button == -1) {
        } else if (GLFW_invoke_MouseButton) {
            if (mods == 0) {
                mods = getKeyModifiers(0, action);
            }

            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_MOUSE_BUTTON, button, action, mods, 0);
            } else {
                GLFW_invoke_MouseButton((void*) showingWindow, button, action, mods);
            }
        }
    }
}

void CallbackBridge_nativeSendScreenSize(int width, int height) {
    windowWidth = width;
    windowHeight = height;
    if (RAYMinecraft26RuntimeIsActive()) {
        if (sdlResize) sdlResize();
        return;
    }

    if (isInputReady) {
        if (GLFW_invoke_FramebufferSize) {
            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_FRAMEBUFFER_SIZE, width, height, 0, 0);
            } else {
                GLFW_invoke_FramebufferSize((void*) showingWindow, width, height);
            }
        }
        if (GLFW_invoke_WindowSize) {
            if (isUseStackQueueCall) {
                sendData(EVENT_TYPE_WINDOW_SIZE, width, height, 0, 0);
            } else {
                GLFW_invoke_WindowSize((void*) showingWindow, width, height);
            }
        }
    }
    
    // return (isInputReady && (GLFW_invoke_FramebufferSize || GLFW_invoke_WindowSize));
}

void CallbackBridge_nativeSendScroll(CGFloat xoffset, CGFloat yoffset) {
    if (RAYMinecraft26RuntimeIsActive()) {
        void (^sendScroll)(void) = ^{
            if (sdlMouseWheel) sdlMouseWheel(xoffset, yoffset);
        };
        if (NSThread.isMainThread) sendScroll();
        else dispatch_async(dispatch_get_main_queue(), sendScroll);
        return;
    }
    if (GLFW_invoke_Scroll && isInputReady) {
        if (isUseStackQueueCall) {
            sendDataFloat(EVENT_TYPE_SCROLL, xoffset, yoffset, 0, 0);
        } else {
            GLFW_invoke_Scroll((void*) showingWindow, (double) xoffset, (double) yoffset);
        }
    }
}

JNIEXPORT void JNICALL Java_org_lwjgl_glfw_GLFW_nglfwSetShowingWindow(JNIEnv* env, jclass clazz, jlong window) {
    showingWindow = (long) window;
}

void CallbackBridge_pauseGameIfNeed() {
    if (isGrabbing) {
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 1, 0);
        CallbackBridge_nativeSendKey(GLFW_KEY_ESCAPE, 0, 0, 0);
    }
}
