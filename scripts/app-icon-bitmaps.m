// Replaces the 1024 px bitmaps actool adds for each alternate app icon with Home Screen sizes.
//
// Only iOS before 26 draws those bitmaps, at 180 px at most. iOS 26 and later draw the icon stack, which stays.
// An iPhone gets the iPhone sizes and an iPad the iPad sizes. actool gives both devices every size, packed into shared
// sheets, so the small sets are compiled once for each device and then added to the app's catalog.
// scripts/actool builds and runs this file. CoreUI is private: it runs on the build Mac and nothing from it ships.
//
//   app-icon-bitmaps compile <actool arguments>            what Xcode runs in place of actool
//   app-icon-bitmaps check <Xenon.app>                     fails unless every alternate has only small bitmaps
//   app-icon-bitmaps export <Assets.car> <xcassets> <Icon> writes <Icon>Small.appiconset from the square 1024 px bitmaps
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <sys/stat.h>

@interface CUIRenditionKey : NSObject
- (const uint16_t *)keyList;
@end
@interface CUIMutableCommonAssetStorage : NSObject
- (instancetype)initWithPath:(NSString *)path forWriting:(BOOL)writing;
- (NSArray<CUIRenditionKey *> *)allAssetKeys;
- (NSData *)assetForKey:(NSData *)key;
- (void)removeAssetForKey:(NSData *)key;
- (BOOL)setAsset:(NSData *)asset forKey:(NSData *)key;
- (BOOL)writeToDiskAndCompact:(BOOL)compact;
- (const uint32_t *)keyFormat;
@end
@interface CUIThemeRendition : NSObject
- (instancetype)initWithCSIData:(NSData *)data forKey:(const uint16_t *)key version:(unsigned)version;
- (NSString *)name;
- (CGImageRef)unslicedImage;
@end

// CoreUI's rendition attributes.
enum { kIdiom = 15, kName = 17 };

// Each device's name in assetutil, its name in actool, its idiom, and the pixel sizes of its Home Screen icons by the
// point size in an icon set.
static NSArray<NSArray *> *devices(void) {
    return @[ @[ @"phone", @"iphone", @1, @{ @"60x60" : @[ @120, @180 ] } ],
              @[ @"pad", @"ipad", @2, @{ @"76x76" : @[ @152 ], @"83.5x83.5" : @[ @167 ] } ] ];
}
static NSArray<NSNumber *> *sizes(NSArray *device) {
    return [[device[3] allValues] valueForKeyPath:@"@unionOfArrays.self"];
}
// File name, the catalog's appearance value and the appearance assetutil reports for bitmaps and icon stacks.
static NSArray<NSArray<NSString *> *> *appearances(void) {
    return @[ @[ @"light", @"", @"UIAppearanceAny", @"UIAppearanceLight" ],
              @[ @"dark", @"dark", @"UIAppearanceDark", @"UIAppearanceDark" ],
              @[ @"tinted", @"tinted", @"ISAppearanceTintable", @"ISAppearanceTintable" ] ];
}
static NSString *smallName(NSString *icon) { return [icon stringByAppendingString:@"Small"]; }

__attribute__((noreturn, format(__NSString__, 1, 2))) static void fail(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "error: app icons: %s\n", message.UTF8String);
    exit(1);
}

static int run(NSArray<NSString *> *arguments, NSData **output) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
    task.arguments = arguments;
    NSPipe *pipe = output ? [NSPipe pipe] : nil;
    if (pipe) task.standardOutput = pipe;
    NSError *error;
    if (![task launchAndReturnError:&error]) fail(@"could not run %@: %@", arguments[0], error.localizedDescription);
    if (pipe) *output = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return task.terminationStatus;
}

static NSArray<NSDictionary *> *renditions(NSString *car) {
    NSData *json;
    int status = run(@[ @"assetutil", @"-I", car ], &json);
    NSArray *rows = status ? nil : [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    if (![rows isKindOfClass:NSArray.class] || rows.count < 2) fail(@"could not read %@", car);
    return [rows subarrayWithRange:NSMakeRange(1, rows.count - 1)];
}

static void validate(NSString *car) {
    NSData *report;
    if (run(@[ @"assetutil", @"-Z", car ], &report))
        fail(@"assetutil rejects %@\n%@", car, [[NSString alloc] initWithData:report encoding:NSUTF8StringEncoding]);
}

// Fails unless `name` has a bitmap for each appearance and size of `device`.
static void requireBitmaps(NSArray<NSDictionary *> *rows, NSString *name, NSString *icon, NSArray *device) {
    NSMutableSet *found = [NSMutableSet set];
    for (NSDictionary *row in rows) {
        if (![row[@"Name"] isEqual:name] || ![row[@"AssetType"] isEqual:@"Icon Image"]) continue;
        [found addObject:[NSString stringWithFormat:@"%@ %@ %@", row[@"Appearance"] ?: @"UIAppearanceAny",
                                                    row[@"Idiom"], row[@"PixelWidth"]]];
    }
    for (NSArray *appearance in appearances())
        for (NSNumber *size in sizes(device))
            if (![found containsObject:[NSString stringWithFormat:@"%@ %@ %@", appearance[2], device[0], size]])
                fail(@"%@ has no %@ %@ px %@ bitmap. Run `pnpm app-icons`", icon, appearance[0], size, device[0]);
}

static void requireStacks(NSArray<NSDictionary *> *rows, NSString *icon) {
    NSMutableSet *found = [NSMutableSet set];
    for (NSDictionary *row in rows)
        if ([row[@"Name"] isEqual:icon] && [row[@"AssetType"] isEqual:@"IconImageStack"])
            [found addObject:row[@"Appearance"] ?: @"UIAppearanceLight"];
    for (NSArray *appearance in appearances())
        if (![found containsObject:appearance[3]]) fail(@"%@ has no %@ icon stack", icon, appearance[0]);
}

static void requireShrunk(NSArray<NSDictionary *> *rows, NSArray<NSString *> *icons) {
    for (NSString *icon in icons) {
        requireStacks(rows, icon);
        for (NSArray *device in devices()) {
            requireBitmaps(rows, icon, icon, device);
            for (NSDictionary *row in rows)
                if ([row[@"Name"] isEqual:icon] && [row[@"AssetType"] isEqual:@"Icon Image"] &&
                    [row[@"Idiom"] isEqual:device[0]] && ![sizes(device) containsObject:row[@"PixelWidth"]])
                    fail(@"%@ still has a %@ px %@ bitmap", icon, row[@"PixelWidth"], device[0]);
        }
    }
}

// Everything except the alternates' own renditions and the sheets added for them, which the shrink must leave as
// actool wrote it.
static NSCountedSet *others(NSArray<NSDictionary *> *rows, NSArray<NSString *> *icons, NSSet *sheets) {
    NSCountedSet *result = [NSCountedSet set];
    for (NSDictionary *row in rows)
        if (![icons containsObject:row[@"Name"] ?: @""] && ![sheets containsObject:row]) [result addObject:row];
    return result;
}

static CUIMutableCommonAssetStorage *openCatalog(NSString *car, BOOL writing) {
    dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW);
    CUIMutableCommonAssetStorage *storage =
        [[NSClassFromString(@"CUIMutableCommonAssetStorage") alloc] initWithPath:car forWriting:writing];
    if (!storage) fail(@"CoreUI could not open %@", car);
    return storage;
}

// The stored form of a rendition key: one value for each attribute in the catalog's key format.
static NSMutableData *storedKey(CUIMutableCommonAssetStorage *storage, CUIRenditionKey *key, NSUInteger *nameIndex,
                                int *name, int *idiom) {
    const uint32_t *format = storage.keyFormat;
    uint32_t count = format[2];
    NSMutableData *stored = [NSMutableData dataWithLength:count * sizeof(uint16_t)];
    uint16_t *values = stored.mutableBytes;
    *nameIndex = NSNotFound, *name = *idiom = 0;
    for (const uint16_t *token = key.keyList; token[0]; token += 2) {
        if (token[0] == kName) *name = token[1];
        if (token[0] == kIdiom) *idiom = token[1];
        for (uint32_t i = 0; i < count; i++) if (format[3 + i] == token[0]) values[i] = token[1];
    }
    for (uint32_t i = 0; i < count; i++) if (format[3 + i] == kName) *nameIndex = i;
    if (*nameIndex == NSNotFound) fail(@"the catalog's key format has no name attribute");
    return stored;
}

static NSNumber *identifier(NSArray<NSDictionary *> *rows, NSString *name) {
    for (NSDictionary *row in rows)
        if ([row[@"Name"] isEqual:name] && [row[@"AssetType"] isEqual:@"Icon Image"]) return row[@"NameIdentifier"];
    fail(@"%@ has no bitmaps. Run `pnpm app-icons`", name);
}

// Compiles the small sets with only the sizes `device` shows. No catalog is written when no set
// has any.
static NSString *compileSmall(NSArray *device, NSArray<NSString *> *icons, NSArray<NSString *> *catalogs,
                              NSArray<NSString *> *options, NSString *work) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *sets = [work stringByAppendingFormat:@"/%@.xcassets", device[0]];
    NSString *output = [work stringByAppendingPathComponent:device[0]];
    for (NSString *path in @[ sets, output ])
        if (![files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil])
            fail(@"could not create %@", path);
    NSMutableArray *command = [@[ @"actool", sets, @"--compile", output, @"--target-device", device[1],
        @"--output-partial-info-plist", [output stringByAppendingString:@".plist"] ] mutableCopy];
    [command addObjectsFromArray:options];
    for (NSString *icon in icons) {
        NSString *name = [smallName(icon) stringByAppendingString:@".appiconset"];
        for (NSString *catalog in catalogs) {
            NSString *set = [sets stringByAppendingPathComponent:name];
            if (![files copyItemAtPath:[catalog stringByAppendingPathComponent:name] toPath:set error:nil]) continue;
            NSString *path = [set stringByAppendingPathComponent:@"Contents.json"];
            NSMutableDictionary *contents = [NSJSONSerialization
                JSONObjectWithData:[NSData dataWithContentsOfFile:path] ?: NSData.data
                           options:NSJSONReadingMutableContainers error:nil];
            [contents[@"images"] filterUsingPredicate:[NSPredicate predicateWithFormat:@"%K IN %@", @"size",
                                                                                         [device[3] allKeys]]];
            NSData *data = contents ? [NSJSONSerialization dataWithJSONObject:contents options:0 error:nil] : nil;
            [files removeItemAtPath:path error:nil];
            if (![data writeToFile:path atomically:YES]) fail(@"could not read %@/%@", catalog, name);
            [command addObjectsFromArray:@[ @"--alternate-app-icon", smallName(icon) ]];
        }
    }
    NSData *report;
    if (run(command, &report))
        fail(@"actool could not compile the small sets\n%@",
             [[NSString alloc] initWithData:report encoding:NSUTF8StringEncoding]);
    return [output stringByAppendingPathComponent:@"Assets.car"];
}

static void shrink(NSString *car, NSArray<NSString *> *icons, NSArray<NSString *> *catalogs,
                   NSArray<NSString *> *options) {
    NSString *work = NSProcessInfo.processInfo.environment[@"APP_ICON_WORK"];
    if (!work) fail(@"run this through scripts/actool");
    NSArray *before = renditions(car);
    NSMutableSet *large = [NSMutableSet set];
    for (NSString *icon in icons) {
        requireStacks(before, icon);
        [large addObject:identifier(before, icon)];
    }

    CUIMutableCommonAssetStorage *storage = openCatalog(car, YES);
    NSUInteger nameIndex;
    int name, idiom;
    for (CUIRenditionKey *key in storage.allAssetKeys) {
        NSData *stored = storedKey(storage, key, &nameIndex, &name, &idiom);
        // Idiom 0 is universal: the icon stack.
        if (idiom && [large containsObject:@(name)]) [storage removeAssetForKey:stored];
    }
    NSMutableSet *sheets = [NSMutableSet set];
    for (NSArray *device in devices()) {
        NSString *small = compileSmall(device, icons, catalogs, options, work);
        NSArray *rows = [NSFileManager.defaultManager fileExistsAtPath:small] ? renditions(small) : @[];
        NSMutableDictionary *targets = [NSMutableDictionary dictionary];
        for (NSString *icon in icons) {
            requireBitmaps(rows, smallName(icon), icon, device);
            targets[identifier(rows, smallName(icon))] = identifier(before, icon);
        }
        for (NSDictionary *row in rows) if ([row[@"AssetType"] isEqual:@"PackedImage"]) [sheets addObject:row];
        CUIMutableCommonAssetStorage *source = openCatalog(small, NO);
        for (CUIRenditionKey *key in source.allAssetKeys) {
            NSData *asset = [source assetForKey:storedKey(source, key, &nameIndex, &name, &idiom)];
            NSMutableData *stored = storedKey(storage, key, &nameIndex, &name, &idiom);
            if (idiom != [device[2] intValue]) continue;
            // The bitmaps point at their sheet by its key, so a sheet keeps its own name.
            NSNumber *target = targets[@(name)] ?: @(name);
            ((uint16_t *)stored.mutableBytes)[nameIndex] = target.unsignedShortValue;
            if (!asset || [storage assetForKey:stored] || ![storage setAsset:asset forKey:stored])
                fail(@"CoreUI could not add a small bitmap to %@", car);
        }
    }
    if (![storage writeToDiskAndCompact:YES]) fail(@"CoreUI could not write %@", car);
    storage = nil;

    if (run(@[ @"assetutil", @"-U", car ], nil)) fail(@"assetutil could not index %@", car);
    validate(car);
    NSArray *after = renditions(car);
    requireShrunk(after, icons);
    if (![others(before, icons, sheets) isEqual:others(after, icons, sheets)])
        fail(@"other artwork in %@ changed", car);
}

static NSArray<NSString *> *infoKeys(void) { return @[ @"CFBundleIcons", @"CFBundleIcons~ipad" ]; }

static NSMutableDictionary *readPlist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data
                                                                options:NSPropertyListMutableContainers
                                                                 format:nil error:nil] : nil;
    if (![plist isKindOfClass:NSMutableDictionary.class]) fail(@"could not read %@", path);
    return plist;
}

static int compile(NSArray<NSString *> *arguments) {
    NSMutableArray *command = [NSMutableArray arrayWithObject:@"actool"];
    NSMutableArray<NSString *> *icons = [NSMutableArray array], *catalogs = [NSMutableArray array];
    NSMutableArray<NSString *> *options = [NSMutableArray array];
    NSString *output;
    BOOL symbols = NO;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        NSString *argument = arguments[i], *value = i + 1 < arguments.count ? arguments[i + 1] : nil;
        // Building for one device would leave out the bitmaps other devices need, and the checks below need them all.
        if ([argument hasPrefix:@"--filter-for-"]) { i++; continue; }
        if ([argument hasPrefix:@"--generate-"]) symbols = YES;
        if ([argument isEqual:@"--compile"]) output = value;
        if ([argument isEqual:@"--alternate-app-icon"] && value) [icons addObject:value];
        if ([argument hasSuffix:@".xcassets"]) [catalogs addObject:argument];
        if ([@[ @"--platform", @"--minimum-deployment-target" ] containsObject:argument] && value)
            [options addObjectsFromArray:@[ argument, value ]];
        [command addObject:argument];
    }
    if (!output || !icons.count) return run(command, nil);

    NSString *car = [output stringByAppendingPathComponent:@"Assets.car"];
    struct stat old = {0}, new = {0};
    stat(car.fileSystemRepresentation, &old);
    int status = run(command, nil);
    if (status) return status;
    BOOL compiled = !stat(car.fileSystemRepresentation, &new) &&
        (old.st_ino != new.st_ino || old.st_mtimespec.tv_sec != new.st_mtimespec.tv_sec ||
         old.st_mtimespec.tv_nsec != new.st_mtimespec.tv_nsec);
    // Xcode passes the compile arguments again when it only wants Swift names for the assets.
    if (!compiled && symbols) return 0;
    if (!compiled) fail(@"actool did not write %@", car);
    shrink(car, icons, catalogs, options);
    return 0;
}

static void check(NSString *app, NSArray<NSString *> *inputs) {
    NSDictionary *plist = readPlist([app stringByAppendingPathComponent:@"Info.plist"]);
    // Xcode supplies the sandbox's declared inputs. A standalone check has
    // only the exported bundle and must discover its manifests there.
    NSArray *files = inputs.count ? inputs : [NSFileManager.defaultManager contentsOfDirectoryAtPath:app error:nil];
    NSMutableSet<NSString *> *icons = [NSMutableSet set];
    if (![files containsObject:@"AppIcons.json"]) fail(@"missing %@/AppIcons.json", app);
    for (NSString *file in files) {
        if (![file hasSuffix:@"AppIcons.json"]) continue;
        NSString *path = [app stringByAppendingPathComponent:file];
        NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:
            [NSData dataWithContentsOfFile:path] ?: NSData.data options:0 error:nil];
        if (![manifest[@"categories"] count]) fail(@"could not read %@", path);
        for (NSDictionary *category in manifest[@"categories"])
            for (NSDictionary *icon in category[@"icons"])
                if (![icon[@"primary"] boolValue]) [icons addObject:icon[@"id"]];
    }
    if (!icons.count) fail(@"no alternate app icons in %@", app);
    for (NSString *key in infoKeys())
        if (![[NSSet setWithArray:[plist[key][@"CFBundleAlternateIcons"] allKeys] ?: @[]] isEqual:icons])
            fail(@"%@ in %@/Info.plist does not list the alternates in AppIcons.json", key, app);
    NSString *car = [app stringByAppendingPathComponent:@"Assets.car"];
    requireShrunk(renditions(car), icons.allObjects);
    validate(car);
}

static void writeImage(CGImageRef image, int size, NSString *path) {
    // Full opaque squares. iOS rounds the corners itself, and a transparent corner would show as a dark edge.
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    BOOL gray = CGColorSpaceGetModel(space) == kCGColorSpaceModelMonochrome;
    CGContextRef context = CGBitmapContextCreate(NULL, size, size, 8, 0, space,
        gray ? (CGBitmapInfo)kCGImageAlphaNone : (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    if (!context) fail(@"could not draw %@", path);
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, CGRectMake(0, 0, size, size), image);
    CGImageRef scaled = CGBitmapContextCreateImage(context);
    CGImageDestinationRef file = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    if (!scaled || !file) fail(@"could not write %@", path);
    CGImageDestinationAddImage(file, scaled, NULL);
    if (!CGImageDestinationFinalize(file)) fail(@"could not write %@", path);
    CFRelease(file), CGImageRelease(scaled), CGContextRelease(context);
}

static void export(NSString *car, NSString *catalog, NSString *icon) {
    NSNumber *wanted = identifier(renditions(car), icon);
    CUIMutableCommonAssetStorage *storage = openCatalog(car, NO);
    NSString *set = [catalog stringByAppendingFormat:@"/%@.appiconset", smallName(icon)];
    NSFileManager *files = NSFileManager.defaultManager;
    [files removeItemAtPath:set error:nil];
    if (![files createDirectoryAtPath:set withIntermediateDirectories:YES attributes:nil error:nil])
        fail(@"could not create %@", set);
    NSMutableArray *images = [NSMutableArray array];
    for (NSArray<NSString *> *appearance in appearances()) {
        CUIThemeRendition *rendition;
        for (CUIRenditionKey *key in storage.allAssetKeys) {
            NSUInteger nameIndex;
            int name, idiom;
            NSData *stored = storedKey(storage, key, &nameIndex, &name, &idiom);
            if (name != wanted.intValue || !idiom) continue;
            CUIThemeRendition *candidate = [[NSClassFromString(@"CUIThemeRendition") alloc]
                initWithCSIData:[storage assetForKey:stored] forKey:key.keyList version:0];
            if ([candidate.name containsString:[NSString stringWithFormat:@"1024x1024_%@_", appearance[2]]])
                rendition = candidate;
        }
        CGImageRef image = rendition.unslicedImage;
        if (!image || CGImageGetWidth(image) != 1024) fail(@"%@ has no %@ 1024 px bitmap", icon, appearance[0]);
        for (NSArray *slot in @[ @[ @"60x60", @2, @120 ], @[ @"60x60", @3, @180 ], @[ @"76x76", @2, @152 ],
                                 @[ @"83.5x83.5", @2, @167 ] ]) {
            NSString *file = [NSString stringWithFormat:@"%@-%@-%@.png", smallName(icon), appearance[0], slot[2]];
            writeImage(image, [slot[2] intValue], [set stringByAppendingPathComponent:file]);
            NSMutableDictionary *entry = [@{ @"filename" : file, @"idiom" : @"universal", @"platform" : @"ios",
                @"size" : slot[0], @"scale" : [NSString stringWithFormat:@"%@x", slot[1]] } mutableCopy];
            if (appearance[1].length)
                entry[@"appearances"] = @[ @{ @"appearance" : @"luminosity", @"value" : appearance[1] } ];
            [images addObject:entry];
        }
    }
    NSData *contents = [NSJSONSerialization dataWithJSONObject:@{ @"images" : images,
        @"info" : @{ @"author" : @"xcode", @"version" : @1 } }
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    if (![contents writeToFile:[set stringByAppendingPathComponent:@"Contents.json"] atomically:YES])
        fail(@"could not write %@", set);
}

int main(int count, char **values) {
    @autoreleasepool {
        NSMutableArray<NSString *> *arguments = [NSMutableArray array];
        for (int i = 1; i < count; i++) [arguments addObject:@(values[i])];
        NSString *command = arguments.firstObject;
        if (command) [arguments removeObjectAtIndex:0];
        @try {
            if ([command isEqual:@"compile"]) return compile(arguments);
            if ([command isEqual:@"check"] && arguments.count) {
                NSString *app = arguments.firstObject;
                [arguments removeObjectAtIndex:0];
                check(app, arguments);
                return 0;
            }
            if ([command isEqual:@"export"] && arguments.count == 3)
                return export(arguments[0], arguments[1], arguments[2]), 0;
        } @catch (NSException *exception) {
            // A renamed CoreUI method lands here.
            fail(@"this Xcode or macOS changed the asset catalog format: %@", exception.reason);
        }
        fail(@"usage: app-icon-bitmaps compile <actool arguments> | check <app> [manifests...] | export <car> <xcassets> <icon>");
    }
}
