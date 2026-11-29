#import "ShaderPackImporter.h"
#import "LauncherPreferences.h"
#import "UnzipKit.h"
#import "utils.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

NSString * const AMEMetal4PackTypeIdentifier = @"org.angelauramc.amethyst.metal4pack";
static NSString * const ShaderPackLibraryDidChange = @"AMEShaderPackLibraryDidChange";
static const NSUInteger MaxManifestBytes = 65536;

NSString *AMEShaderPackGameDirectory(NSDictionary *profile) {
    const char *applicationHome = getenv("AME_HOME");
    NSString *instance = getPrefObject(@"general.game_directory");
    if (!applicationHome || !*applicationHome || instance.length == 0) return nil;
    id customDirectory = profile[@"gameDir"];
    NSString *relativeDirectory = [customDirectory isKindOfClass:NSString.class] && [customDirectory length]
        ? customDirectory : @".";
    return [NSString stringWithFormat:@"%s/instances/%@/%@", applicationHome, instance, relativeDirectory]
        .stringByStandardizingPath;
}

static NSURL *Metal4PackDirectory(void) {
    const char *applicationHome = getenv("AME_HOME");
    if (!applicationHome || !*applicationHome) return nil;
    return [[NSURL fileURLWithPath:@(applicationHome) isDirectory:YES]
        URLByAppendingPathComponent:@"metal4packs" isDirectory:YES];
}

static NSError *ImportError(NSString *message) {
    return [NSError errorWithDomain:@"org.angelauramc.amethyst.shader-import" code:1
        userInfo:@{NSLocalizedDescriptionKey: localize(message, nil)}];
}

static BOOL SafeArchivePath(NSString *path) {
    if (path.length == 0 || [path hasPrefix:@"/"] || [path containsString:@"\\"] ||
        [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        return NO;
    }
    for (NSString *component in [path componentsSeparatedByString:@"/"]) {
        if (component.length == 0 || [component isEqualToString:@"."] || [component isEqualToString:@".."]) {
            return NO;
        }
    }
    return YES;
}

static BOOL ManifestEntryExists(NSDictionary *manifest, NSDictionary<NSString *, UZKFileInfo *> *entries,
                                NSString *key, NSString *extension) {
    NSString *path = manifest[key];
    if (![path isKindOfClass:NSString.class] || !SafeArchivePath(path) ||
        ![path.pathExtension.lowercaseString isEqualToString:extension]) {
        return NO;
    }
    UZKFileInfo *entry = entries[path];
    return entry && !entry.isDirectory && entry.uncompressedSize > 0;
}

static NSString *ClassifyArchive(NSURL *url, NSError **error) {
    UZKArchive *archive = [[UZKArchive alloc] initWithURL:url error:error];
    if (!archive) return nil;
    NSArray<UZKFileInfo *> *files = [archive listFileInfo:error];
    if (!files) return nil;

    NSMutableDictionary<NSString *, UZKFileInfo *> *entries = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *canonicalNames = [NSMutableSet set];
    BOOL hasShaders = NO;
    for (UZKFileInfo *file in files) {
        NSString *path = file.filename;
        if (file.isDirectory && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
        NSString *canonical = path.precomposedStringWithCanonicalMapping;
        if (!SafeArchivePath(path) || file.isEncryptedWithPassword || [canonicalNames containsObject:canonical]) {
            *error = ImportError(@"The ZIP contains an invalid path, duplicate entry, or password-protected entry.");
            return nil;
        }
        [canonicalNames addObject:canonical];
        entries[path] = file;
        if (!file.isDirectory && [path hasPrefix:@"shaders/"]) hasShaders = YES;
    }

    UZKFileInfo *pipeline = entries[@"pipeline.json"];
    if (!pipeline && hasShaders) return @"zip";
    if (!pipeline || pipeline.isDirectory || pipeline.uncompressedSize == 0 ||
        pipeline.uncompressedSize > MaxManifestBytes || hasShaders) {
        *error = ImportError(@"Expected either a valid pipeline.json or a shaders/ directory at the ZIP root.");
        return nil;
    }

    NSMutableData *data = [NSMutableData dataWithCapacity:(NSUInteger)pipeline.uncompressedSize];
    NSProgress *progress = [NSProgress discreteProgressWithTotalUnitCount:(int64_t)pipeline.uncompressedSize];
    archive.progress = progress;
    BOOL extracted = [archive extractBufferedDataFromFile:@"pipeline.json" error:error
        action:^(NSData *chunk, CGFloat percent) {
            (void)percent;
            if (chunk.length > MaxManifestBytes - data.length) {
                [progress cancel];
                return;
            }
            [data appendData:chunk];
        }];
    if (!extracted || progress.cancelled) {
        if (!*error) *error = ImportError(@"Cannot read pipeline.json.");
        return nil;
    }

    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (![manifest isKindOfClass:NSDictionary.class]) {
        if (!*error) *error = ImportError(@"pipeline.json must contain a JSON object.");
        return nil;
    }
    id version = manifest[@"formatVersion"];
    if (![version isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)version) == CFBooleanGetTypeID() || ![version isEqualToNumber:@1]) {
        *error = ImportError(@"Only Metal 4 pack format version 1 is supported.");
        return nil;
    }

    id packageID = manifest[@"id"];
    id lightingEntry = manifest[@"lighting"];
    id requirements = manifest[@"requires"];
    if (![packageID isKindOfClass:NSString.class] || [packageID length] == 0 ||
        ![lightingEntry isKindOfClass:NSString.class] || [lightingEntry length] == 0 ||
        (requirements && ![requirements isKindOfClass:NSArray.class])) {
        *error = ImportError(@"The Metal 4 pack manifest has an invalid ID, entry point, or capability requirement.");
        return nil;
    }
    for (id capability in requirements ?: @[]) {
        if (![capability isEqual:@"rayTracing"]) {
            *error = ImportError(@"The Metal 4 pack requests an unrecognized rendering capability.");
            return nil;
        }
    }
    if (!ManifestEntryExists(manifest, entries, @"library", @"metallib") &&
        !ManifestEntryExists(manifest, entries, @"source", @"metal")) {
        *error = ImportError(@"The manifest must name an existing .metallib or .metal file.");
        return nil;
    }
    return @"metal4pack";
}

static BOOL CopyProviderFile(NSURL *source, NSURL *staged, NSError **error) {
    BOOL scoped = [source startAccessingSecurityScopedResource];
    __block BOOL copied = NO;
    __block NSError *copyError = nil;
    NSError *readError = nil;
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateReadingItemAtURL:source options:NSFileCoordinatorReadingWithoutChanges
        error:&readError byAccessor:^(NSURL *readable) {
            NSNumber *regular = nil;
            NSNumber *symlink = nil;
            if (![readable getResourceValue:&regular forKey:NSURLIsRegularFileKey error:&copyError] ||
                ![readable getResourceValue:&symlink forKey:NSURLIsSymbolicLinkKey error:&copyError]) {
                return;
            }
            if (!regular.boolValue || symlink.boolValue) {
                copyError = ImportError(@"Choose a shader pack file.");
                return;
            }
            copied = [NSFileManager.defaultManager copyItemAtURL:readable toURL:staged error:&copyError];
        }];
    if (scoped) [source stopAccessingSecurityScopedResource];
    if (!copied) *error = readError ?: copyError;
    return copied;
}

static BOOL InstallArchive(NSURL *staged, NSURL *source, NSString *gameDirectory, NSError **error) {
    NSString *extension = ClassifyArchive(staged, error);
    if (!extension) return NO;

    NSURL *destinationDirectory = nil;
    if ([extension isEqualToString:@"metal4pack"]) {
        destinationDirectory = Metal4PackDirectory();
    } else if (gameDirectory.length) {
        destinationDirectory = [[NSURL fileURLWithPath:gameDirectory isDirectory:YES]
            URLByAppendingPathComponent:@"shaderpacks" isDirectory:YES];
    }
    if (!destinationDirectory) {
        *error = ImportError(@"The selected game's shader pack directory is unavailable.");
        return NO;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files createDirectoryAtURL:destinationDirectory withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }

    NSString *baseName = source.lastPathComponent.stringByDeletingPathExtension;
    if (baseName.length == 0) baseName = @"shader";
    NSURL *destination = [destinationDirectory URLByAppendingPathComponent:[baseName stringByAppendingPathExtension:extension]];
    for (NSUInteger copy = 2; [files fileExistsAtPath:destination.path]; ++copy) {
        NSString *copyName = [NSString stringWithFormat:@"%@ (%lu).%@", baseName, (unsigned long)copy, extension];
        destination = [destinationDirectory URLByAppendingPathComponent:copyName];
    }
    return [files moveItemAtURL:staged toURL:destination error:error];
}

void AMEImportShaderPacks(NSArray<NSURL *> *urls, NSString *gameDirectory,
                          void (^completion)(NSUInteger, NSArray<NSString *> *)) {
    static dispatch_queue_t importQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        importQueue = dispatch_queue_create("org.angelauramc.amethyst.shader-import", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(importQueue, ^{
        NSFileManager *manager = NSFileManager.defaultManager;
        NSUInteger imported = 0;
        NSMutableArray<NSString *> *errors = [NSMutableArray array];
        for (NSURL *url in urls) {
            @autoreleasepool {
                NSError *error = nil;
                NSURL *folder = [manager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
                NSURL *staged = [folder URLByAppendingPathComponent:@"shader.zip"];
                BOOL folderCreated = [manager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:&error];
                if (folderCreated && CopyProviderFile(url, staged, &error) &&
                    InstallArchive(staged, url, gameDirectory, &error)) {
                    ++imported;
                } else {
                    [errors addObject:[NSString stringWithFormat:@"%@ — %@", url.lastPathComponent,
                        error.localizedDescription ?: localize(@"Invalid ZIP.", nil)]];
                }
                if (folderCreated) [manager removeItemAtURL:folder error:nil];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (imported) {
                [NSNotificationCenter.defaultCenter postNotificationName:ShaderPackLibraryDidChange object:nil];
            }
            completion(imported, errors);
        });
    });
}

void AMEShowShaderPackImportResult(UIViewController *presenter, NSUInteger imported, NSArray<NSString *> *errors) {
    if (!presenter.viewIfLoaded.window) return;
    while (presenter.presentedViewController && !presenter.presentedViewController.isBeingDismissed) {
        presenter = presenter.presentedViewController;
    }
    NSString *message = [NSString stringWithFormat:localize(@"Imported %lu pack(s).", nil), (unsigned long)imported];
    if (errors.count) message = [@[message, [errors componentsJoinedByString:@"\n"]] componentsJoinedByString:@"\n\n"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"Import Shader Packs", nil)
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"OK", nil) style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static NSArray<NSString *> *PackNames(NSURL *directory, NSString *extension) {
    if (!directory) return @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
        includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    for (NSURL *file in files) {
        NSNumber *regular = nil;
        if ([file.pathExtension.lowercaseString isEqualToString:extension] &&
            [file getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] && regular.boolValue) {
            [names addObject:file.lastPathComponent];
        }
    }
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    return names;
}

@interface AMEShaderPackLibraryViewController ()
#if TARGET_OS_IOS
    <UIDocumentPickerDelegate, UIDropInteractionDelegate>
#endif
@property(nonatomic, copy) NSString *gameDirectory;
@property(nonatomic, copy) NSArray<NSArray<NSString *> *> *packs;
@property(nonatomic, assign) BOOL importing;
@end

@implementation AMEShaderPackLibraryViewController

- (instancetype)initWithGameDirectory:(NSString *)gameDirectory {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) _gameDirectory = [gameDirectory copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = localize(@"Shader Packs", nil);
#if TARGET_OS_IOS
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:localize(@"Import", nil) style:UIBarButtonItemStylePlain target:self action:@selector(importPacks)];
    [self.view addInteraction:[[UIDropInteraction alloc] initWithDelegate:self]];
#endif
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(libraryDidChange:)
        name:ShaderPackLibraryDidChange object:nil];
    [self reloadPacks];
}

- (void)libraryDidChange:(NSNotification *)notification {
    [self reloadPacks];
}

- (void)reloadPacks {
    NSMutableArray<NSString *> *nativePacks = [PackNames(Metal4PackDirectory(), @"metal4pack") mutableCopy];
    NSURL *example = [NSBundle.mainBundle URLForResource:@"amethyst.sun-shadow" withExtension:@"metal4pack"];
    if (example) {
        [nativePacks insertObject:[NSString stringWithFormat:localize(@"%@ (Built-in)", nil),
            example.lastPathComponent] atIndex:0];
    }
    NSURL *irisFolder = self.gameDirectory.length ?
        [[NSURL fileURLWithPath:self.gameDirectory isDirectory:YES] URLByAppendingPathComponent:@"shaderpacks" isDirectory:YES] :
        nil;
    self.packs = @[nativePacks, PackNames(irisFolder, @"zip")];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return localize(section == 0 ? @"Metal 4 Native Packs" : @"Iris Packs", nil);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return localize(@"All instances share native packs. Native rendering is pending device validation.", nil);
    }
    return localize(@"Iris ZIP files are stored in this profile's shaderpacks directory.", nil);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX(self.packs[section].count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"pack"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"pack"];
    NSArray<NSString *> *rows = self.packs[indexPath.section];
    cell.textLabel.text = rows.count ? rows[indexPath.row] : localize(@"No Shader Packs", nil);
    cell.textLabel.textColor = rows.count && indexPath.section == 1 ? UIColor.labelColor : UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

#if TARGET_OS_IOS

static NSArray<UTType *> *PickerTypes(void) {
    UTType *metal4Type = [UTType typeWithIdentifier:AMEMetal4PackTypeIdentifier];
    return metal4Type ? @[metal4Type, UTTypeZIP] : @[UTTypeZIP];
}

- (void)setImporting:(BOOL)importing {
    _importing = importing;
    self.navigationItem.rightBarButtonItem.enabled = !importing;
}

- (void)importPacks {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:PickerTypes() asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    [self importURLs:urls providerErrors:@[] fromDrop:NO];
}

- (void)importURLs:(NSArray<NSURL *> *)urls providerErrors:(NSArray<NSString *> *)providerErrors fromDrop:(BOOL)fromDrop {
    self.importing = YES;
    AMEImportShaderPacks(urls, self.gameDirectory, ^(NSUInteger imported, NSArray<NSString *> *errors) {
        if (fromDrop) {
            for (NSURL *url in urls) [NSFileManager.defaultManager removeItemAtURL:url.URLByDeletingLastPathComponent error:nil];
        }
        self.importing = NO;
        AMEShowShaderPackImportResult(self, imported, [providerErrors arrayByAddingObjectsFromArray:errors]);
    });
}

static NSString *ShaderTypeForProvider(NSItemProvider *provider) {
    for (UTType *type in PickerTypes()) {
        if ([provider hasItemConformingToTypeIdentifier:type.identifier]) return type.identifier;
    }
    return nil;
}

- (BOOL)dropInteraction:(UIDropInteraction *)interaction canHandleSession:(id<UIDropSession>)session {
    if (self.importing) return NO;
    for (UIDragItem *item in session.items) {
        if (ShaderTypeForProvider(item.itemProvider)) return YES;
    }
    return NO;
}

- (UIDropProposal *)dropInteraction:(UIDropInteraction *)interaction sessionDidUpdate:(id<UIDropSession>)session {
    return [[UIDropProposal alloc] initWithDropOperation:self.importing ? UIDropOperationCancel : UIDropOperationCopy];
}

- (void)dropInteraction:(UIDropInteraction *)interaction performDrop:(id<UIDropSession>)session {
    if (self.importing) return;
    self.importing = YES;
    dispatch_group_t pending = dispatch_group_create();
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    for (UIDragItem *item in session.items) {
        NSItemProvider *provider = item.itemProvider;
        NSString *type = ShaderTypeForProvider(provider);
        if (!type) continue;
        dispatch_group_enter(pending);
        [provider loadFileRepresentationForTypeIdentifier:type completionHandler:^(NSURL *url, NSError *providerError) {
            NSFileManager *manager = NSFileManager.defaultManager;
            NSURL *folder = [manager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            NSURL *staged = nil;
            NSError *error = providerError;
            if (url && [manager createDirectoryAtURL:folder withIntermediateDirectories:NO attributes:nil error:&error]) {
                // The provider URL expires when this callback returns.
                staged = [folder URLByAppendingPathComponent:url.lastPathComponent];
                if (![manager copyItemAtURL:url toURL:staged error:&error]) {
                    [manager removeItemAtURL:folder error:nil];
                    staged = nil;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (staged) {
                    [files addObject:staged];
                } else {
                    [errors addObject:error.localizedDescription ?: localize(@"The dropped file could not be opened.", nil)];
                }
                dispatch_group_leave(pending);
            });
        }];
    }
    dispatch_group_notify(pending, dispatch_get_main_queue(), ^{
        [self importURLs:files providerErrors:errors fromDrop:YES];
    });
}

#endif

@end
