#import "MinecraftOptionUtils.h"
#import "environ.h"

static void require(BOOL condition, NSString *message) {
    if (!condition) {
        NSLog(@"%@", message);
        exit(1);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        require(argc == 2, @"Pass a temporary game directory");
        NSString *root = [NSString stringWithUTF8String:argv[1]];
        NSString *gameDir = [root stringByAppendingPathComponent:@"instances/test"];
        NSString *path = [gameDir stringByAppendingPathComponent:@"options.txt"];
        windowWidth = 2556;
        windowHeight = 1179;

        NSError *error = nil;
        BOOL success = [MinecraftOptionUtils setupOptionsAtGameDir:gameDir windowWidth:852 windowHeight:393
                                                     preferVulkan:YES error:&error];
        require(success, [NSString stringWithFormat:@"Fresh instance: %@", error]);
        NSString *fresh = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
        require([fresh containsString:@"preferredGraphicsBackend:\"vulkan\""], @"Vulkan missing on first launch");
        require([fresh containsString:@"overrideWidth:852\n"] && [fresh containsString:@"overrideHeight:393\n"],
                @"SDL window overrides must be in points");

        NSString *userOptions = @"guiScale:2\nrenderDistance:8\ncustomOption:kept\npreferredGraphicsBackend:\"opengl\"\n"
                                @"overrideWidth:2556\noverrideHeight:1178\n";
        require([userOptions writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error],
                @"Could not seed existing options");
        require([MinecraftOptionUtils setupOptionsAtGameDir:gameDir windowWidth:852 windowHeight:393
                                              preferVulkan:YES error:&error],
                @"Could not update existing options");
        NSString *updated = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&error];
        require(guiScale == 2 && [updated containsString:@"renderDistance:8"] &&
                [updated containsString:@"customOption:kept"] &&
                [updated containsString:@"overrideWidth:852\n"] && [updated containsString:@"overrideHeight:393\n"] &&
                [updated containsString:@"preferredGraphicsBackend:\"vulkan\""] &&
                ![updated containsString:@"preferredGraphicsBackend:\"opengl\""],
                @"Existing options or backend update were lost");

        NSString *legacy = [root stringByAppendingPathComponent:@"legacy"];
        require([MinecraftOptionUtils setupOptionsAtGameDir:legacy windowWidth:windowWidth windowHeight:windowHeight
                                              preferVulkan:NO error:&error],
                @"Could not prepare legacy options");
        NSString *legacyOptions = [NSString stringWithContentsOfFile:[legacy stringByAppendingPathComponent:@"options.txt"]
                                                             encoding:NSUTF8StringEncoding error:&error];
        require(legacyOptions && ![legacyOptions containsString:@"preferredGraphicsBackend:"],
                @"Legacy options unexpectedly selected a backend");
        require([legacyOptions containsString:@"overrideWidth:2556\n"] &&
                [legacyOptions containsString:@"overrideHeight:1179\n"], @"Legacy overrides must be in pixels");

        const unsigned char invalidBytes[] = {0xc3, 0x28};
        NSData *invalid = [NSData dataWithBytes:invalidBytes length:sizeof(invalidBytes)];
        require([invalid writeToFile:path atomically:YES], @"Could not seed invalid options");
        error = nil;
        require(![MinecraftOptionUtils setupOptionsAtGameDir:gameDir windowWidth:852 windowHeight:393
                                               preferVulkan:YES error:&error] && error,
                @"Invalid options did not report an error");
        require([[NSData dataWithContentsOfFile:path] isEqualToData:invalid], @"Invalid options were overwritten");
    }
    return 0;
}
