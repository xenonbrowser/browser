// Replaces the 1024 px bitmaps actool adds for each alternate app icon with Home Screen sizes.
//
// Only iOS before 26 draws those bitmaps, at 180 px at most. iOS 26 and later draw the icon stack, which stays.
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

static NSArray<NSNumber *> *sizes(void) { return @[ @120, @152, @167, @180 ]; }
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

// Fails unless `name` has a bitmap for each idiom, appearance and size.
static void requireBitmaps(NSArray<NSDictionary *> *rows, NSString *name, NSString *icon) {
    NSMutableSet *found = [NSMutableSet set];
    for (NSDictionary *row in rows) {
        if (![row[@"Name"] isEqual:name] || ![row[@"AssetType"] isEqual:@"Icon Image"]) continue;
        [found addObject:[NSString stringWithFormat:@"%@ %@ %@", row[@"Appearance"] ?: @"UIAppearanceAny",
                                                    row[@"Idiom"], row[@"PixelWidth"]]];
    }
    for (NSArray *appearance in appearances())
        for (NSString *idiom in @[ @"phone", @"pad" ])
            for (NSNumber *size in sizes())
                if (![found containsObject:[NSString stringWithFormat:@"%@ %@ %@", appearance[2], idiom, size]])
                    fail(@"%@ has no %@ %@ px %@ bitmap. Run `pnpm app-icons`", icon, appearance[0], size, idiom);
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
        requireBitmaps(rows, icon, icon);
        for (NSDictionary *row in rows) {
            if ([row[@"Name"] isEqual:smallName(icon)]) fail(@"%@ is still in the catalog", row[@"Name"]);
            if ([row[@"Name"] isEqual:icon] && [row[@"PixelWidth"] intValue] > [sizes().lastObject intValue])
                fail(@"%@ still has a %@ px bitmap", icon, row[@"PixelWidth"]);
        }
    }
}

// Everything except the alternates' own renditions, which the shrink must leave as actool wrote them.
static NSCountedSet *others(NSArray<NSDictionary *> *rows, NSArray<NSString *> *icons) {
    NSMutableSet *names = [NSMutableSet setWithArray:icons];
    for (NSString *icon in icons) [names addObject:smallName(icon)];
    NSCountedSet *result = [NSCountedSet set];
    for (NSDictionary *row in rows) if (![names containsObject:row[@"Name"] ?: @""]) [result addObject:row];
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

static void shrink(NSString *car, NSArray<NSString *> *icons) {
    NSArray *before = renditions(car);
    NSMutableSet *large = [NSMutableSet set];
    NSMutableDictionary *targets = [NSMutableDictionary dictionary];
    for (NSString *icon in icons) {
        requireStacks(before, icon);
        requireBitmaps(before, smallName(icon), icon);
        NSNumber *target = identifier(before, icon);
        [large addObject:target];
        targets[identifier(before, smallName(icon))] = target;
    }

    CUIMutableCommonAssetStorage *storage = openCatalog(car, YES);
    NSMutableArray *moves = [NSMutableArray array];
    for (CUIRenditionKey *key in storage.allAssetKeys) {
        NSUInteger nameIndex;
        int name, idiom;
        NSMutableData *stored = storedKey(storage, key, &nameIndex, &name, &idiom);
        // Idiom 0 is universal: the icon stack.
        NSNumber *target = targets[@(name)];
        if (!idiom || (!target && ![large containsObject:@(name)])) continue;
        if (target) {
            NSData *asset = [[storage assetForKey:stored] copy];
            if (!asset) fail(@"CoreUI could not read a small bitmap in %@", car);
            NSMutableData *moved = [stored mutableCopy];
            ((uint16_t *)moved.mutableBytes)[nameIndex] = target.unsignedShortValue;
            [moves addObject:@[ moved, asset ]];
        }
        [storage removeAssetForKey:stored];
    }
    for (NSArray *move in moves)
        if (![storage setAsset:move[1] forKey:move[0]]) fail(@"CoreUI could not move a small bitmap in %@", car);
    if (![storage writeToDiskAndCompact:YES]) fail(@"CoreUI could not write %@", car);
    storage = nil;

    if (run(@[ @"assetutil", @"-U", car ], nil)) fail(@"assetutil could not index %@", car);
    validate(car);
    NSArray *after = renditions(car);
    requireShrunk(after, icons);
    if (![others(before, icons) isEqual:others(after, icons)]) fail(@"other artwork in %@ changed", car);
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
    NSMutableArray<NSString *> *icons = [NSMutableArray array];
    NSString *output, *plistPath;
    BOOL symbols = NO;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        NSString *argument = arguments[i], *value = i + 1 < arguments.count ? arguments[i + 1] : nil;
        // Building for one device would leave out the bitmaps other devices need, and the checks below need them all.
        if ([argument hasPrefix:@"--filter-for-"]) { i++; continue; }
        if ([argument hasPrefix:@"--generate-"]) symbols = YES;
        if ([argument isEqual:@"--compile"]) output = value;
        if ([argument isEqual:@"--output-partial-info-plist"]) plistPath = value;
        if ([argument isEqual:@"--alternate-app-icon"] && value) [icons addObject:value];
        [command addObject:argument];
    }
    if (!output || !icons.count) return run(command, nil);
    for (NSString *icon in icons) [command addObjectsFromArray:@[ @"--alternate-app-icon", smallName(icon) ]];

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
    if (!plistPath) fail(@"actool wrote no Info.plist entries for the alternate icons");

    shrink(car, icons);
    NSMutableDictionary *plist = readPlist(plistPath);
    for (NSString *key in infoKeys())
        for (NSString *icon in icons) [plist[key][@"CFBundleAlternateIcons"] removeObjectForKey:smallName(icon)];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListXMLFormat_v1_0
                                                             options:0 error:nil];
    if (![data writeToFile:plistPath atomically:YES]) fail(@"could not write %@", plistPath);
    return 0;
}

static void check(NSString *app) {
    NSDictionary *plist = readPlist([app stringByAppendingPathComponent:@"Info.plist"]);
    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:
        [NSData dataWithContentsOfFile:[app stringByAppendingPathComponent:@"AppIcons.json"]] ?: NSData.data
                                                             options:0 error:nil];
    NSMutableSet<NSString *> *icons = [NSMutableSet set];
    for (NSDictionary *category in manifest[@"categories"])
        for (NSDictionary *icon in category[@"icons"]) if (![icon[@"primary"] boolValue]) [icons addObject:icon[@"id"]];
    if (!icons.count) fail(@"could not read %@/AppIcons.json", app);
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
            if ([command isEqual:@"check"] && arguments.count == 1) return check(arguments[0]), 0;
            if ([command isEqual:@"export"] && arguments.count == 3)
                return export(arguments[0], arguments[1], arguments[2]), 0;
        } @catch (NSException *exception) {
            // A renamed CoreUI method lands here.
            fail(@"this Xcode or macOS changed the asset catalog format: %@", exception.reason);
        }
        fail(@"usage: app-icon-bitmaps compile <actool arguments> | check <app> | export <car> <xcassets> <icon>");
    }
}
