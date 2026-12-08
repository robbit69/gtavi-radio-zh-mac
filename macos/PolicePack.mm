#import "PolicePack.hpp"

#include "Recognition.hpp"

#include <stdexcept>

namespace {

bool fail(NSError** error, NSString* message) {
    if (error) *error = [NSError errorWithDomain:@"GTAVIRadioPolicePack" code:1
                                       userInfo:@{NSLocalizedDescriptionKey: message}];
    return false;
}

bool unzip(NSArray<NSString*>* arguments, NSFileHandle* output, NSMutableData* listing,
           unsigned long long limit, NSError** error) {
    NSPipe* pipe = [NSPipe pipe];
    NSTask* task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/unzip"];
    task.arguments = arguments;
    task.standardOutput = pipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.environment = @{@"PATH": @"/usr/bin:/bin", @"LC_ALL": @"C"};
    if (![task launchAndReturnError:error]) return false;

    NSFileHandle* reader = pipe.fileHandleForReading;
    unsigned long long total = 0;
    bool ok = true;
    while (true) {
        @autoreleasepool {
            NSError* readError = nil;
            NSData* chunk = [reader readDataUpToLength:1024 * 1024 error:&readError];
            if (!chunk) {
                if (readError) {
                    if (error) *error = readError;
                    ok = false;
                }
                break;
            }
            if (chunk.length == 0) break;
            total += chunk.length;
            if (total > limit) {
                ok = fail(error, @"ZIP 中的数据超过警用资源包大小限制。");
                break;
            }
            if (output && ![output writeData:chunk error:error]) {
                ok = false;
                break;
            }
            [listing appendData:chunk];
        }
    }
    [reader closeFile];
    if (!ok && task.running) [task terminate];
    [task waitUntilExit];
    if (!ok) return false;
    if (task.terminationStatus != 0) return fail(error, @"ZIP 读取失败，请检查资源包完整性。");
    return true;
}

bool extract(NSURL* zip, NSURL* staging, NSError** error) {
    NSArray<NSString*>* required = @[@"manifest.json", @"fp_index.bin", @"subtitles.sqlite",
        @"dct.entries.bin", @"dct.packets.bin"];
    NSArray<NSString*>* optional = @[@"spectral.entries.bin", @"spectral.packets.bin"];
    NSMutableData* listing = [NSMutableData data];
    if (!unzip(@[@"-Z1", zip.path], nil, listing, 256 * 1024, error)) return false;

    NSString* names = [[NSString alloc] initWithData:listing encoding:NSUTF8StringEncoding];
    if (!names) return fail(error, @"无法读取 ZIP 中的文件名。");
    NSCountedSet<NSString*>* entries = [[NSCountedSet alloc] initWithArray:
        [names componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]];
    for (NSString* name in required) {
        if ([entries countForObject:name] != 1) {
            return fail(error, [NSString stringWithFormat:@"ZIP 中缺少或重复包含 %@。", name]);
        }
    }
    if ([entries containsObject:optional[0]] != [entries containsObject:optional[1]]) {
        return fail(error, @"ZIP 中的频谱模板不完整。");
    }

    NSFileManager* manager = NSFileManager.defaultManager;
    for (NSString* name in [required arrayByAddingObjectsFromArray:optional]) {
        NSUInteger count = [entries countForObject:name];
        if (count == 0) continue;
        if (count != 1) return fail(error, [NSString stringWithFormat:@"ZIP 中有重复文件 %@。", name]);
        NSURL* path = [staging URLByAppendingPathComponent:name isDirectory:NO];
        if (![manager createFileAtPath:path.path contents:nil attributes:nil]) {
            return fail(error, [NSString stringWithFormat:@"无法创建 %@。", name]);
        }
        NSFileHandle* file = [NSFileHandle fileHandleForWritingToURL:path error:error];
        if (!file) return false;
        unsigned long long limit = [name isEqualToString:@"manifest.json"] ? 64 * 1024 : 2048ull * 1024 * 1024;
        bool ok = unzip(@[@"-p", zip.path, name], file, nil, limit, error);
        if (!ok) {
            [file closeFile];
            return false;
        }
        if (![file closeAndReturnError:error]) return false;
    }
    return true;
}

} // namespace

bool InstallPolicePack(NSURL* zip, NSURL* destination, NSError** error) {
    NSFileManager* manager = NSFileManager.defaultManager;
    NSURL* parent = [destination URLByDeletingLastPathComponent];
    if (![manager createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:error]) {
        return false;
    }
    NSURL* staging = [parent URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    if (![manager createDirectoryAtURL:staging withIntermediateDirectories:NO attributes:nil error:error]) {
        return false;
    }

    @try {
        if (!extract(zip, staging, error)) return false;
        NSData* data = [NSData dataWithContentsOfURL:[staging URLByAppendingPathComponent:@"manifest.json"]
                                            options:0 error:error];
        if (!data) return false;
        id manifest = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
        if (!manifest) return false;
        if (![manifest isKindOfClass:NSDictionary.class] || ![manifest[@"id"] isEqual:@"police"]) {
            return fail(error, @"请选择警用电台的 police_pack.zip。");
        }
        try {
            desktop::Recognition::validatePolicePack(staging.fileSystemRepresentation);
        } catch (const std::exception& ex) {
            NSString* detail = [NSString stringWithUTF8String:ex.what()];
            return fail(error, detail ?: @"无法读取警用电台资源。");
        }

        if ([manager fileExistsAtPath:destination.path]) {
            return [manager replaceItemAtURL:destination withItemAtURL:staging backupItemName:nil
                                     options:0 resultingItemURL:nullptr error:error];
        }
        return [manager moveItemAtURL:staging toURL:destination error:error];
    } @finally {
        [manager removeItemAtURL:staging error:nullptr];
    }
}
