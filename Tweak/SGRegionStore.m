#import "SGRegionStore.h"
#import <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <sys/file.h>
#include <unistd.h>

static BOOL SGRegionStoreBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL SGRegionStoreValidRecords(id records) {
    if (![records isKindOfClass:NSDictionary.class]) return NO;
    for (id identifier in records) {
        if (![identifier isKindOfClass:NSString.class]) return NO;
        id record = records[identifier];
        if (![record isKindOfClass:NSDictionary.class] || [record count] != 6) return NO;
        for (NSString *key in @[@"latitude", @"longitude", @"radius"]) {
            id value = record[key];
            if (![value isKindOfClass:NSNumber.class] || SGRegionStoreBoolean(value) || !isfinite([value doubleValue]))
                return NO;
        }
        if (fabs([record[@"latitude"] doubleValue]) > 90 || fabs([record[@"longitude"] doubleValue]) > 180 ||
            [record[@"radius"] doubleValue] <= 0 || !SGRegionStoreBoolean(record[@"notifyOnEntry"]) ||
            !SGRegionStoreBoolean(record[@"notifyOnExit"])) return NO;
        id token = record[@"token"];
        if (![token isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:token]) return NO;
    }
    return YES;
}

static BOOL SGRegionStoreWrite(NSDictionary *records, NSURL *url) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:records
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) return NO;
    NSURL *temporary = [url.URLByDeletingLastPathComponent
        URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".tmp"]];
    int fd = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    close(fd);
    BOOL written = [data writeToURL:temporary options:NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:NULL];
    if (written) written = [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600,
        NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:temporary.path error:NULL];
    if (written) written = !rename(temporary.fileSystemRepresentation, url.fileSystemRepresentation);
    if (!written) [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
    return written;
}

static NSDictionary<NSString *, NSDictionary *> *SGRegionStoreAccess(NSURL *directory,
    BOOL (^change)(NSMutableDictionary<NSString *, NSDictionary *> *records)) {
    if (!directory.isFileURL) return nil;
    // Lock a separate inode so that replacing the ledger preserves the lock.
    NSURL *lockURL = [directory URLByAppendingPathComponent:@"regions.lock"];
    int lock = open(lockURL.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lock < 0) return nil;
    @try {
        if (flock(lock, change ? LOCK_EX : LOCK_SH)) return nil;
        NSURL *url = [directory URLByAppendingPathComponent:@"regions.plist"];
        NSError *error;
        NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&error];
        id records = nil;
        if (data) {
            records = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
            if (!SGRegionStoreValidRecords(records)) return nil;
        } else {
            if (![error.domain isEqual:NSCocoaErrorDomain] || error.code != NSFileReadNoSuchFileError) return nil;
            records = @{};
        }
        if (change) {
            NSMutableDictionary *edited = [records mutableCopy];
            if (change(edited) && (!SGRegionStoreValidRecords(edited) || !SGRegionStoreWrite(edited, url))) return nil;
        }
        return records;
    } @finally { close(lock); }
}

NSDictionary<NSString *, NSDictionary *> *SGRegionStoreRead(NSURL *directory) {
    return SGRegionStoreAccess(directory, nil);
}

BOOL SGRegionStoreChange(NSURL *directory, BOOL (^change)(NSMutableDictionary<NSString *, NSDictionary *> *records)) {
    return SGRegionStoreAccess(directory, change) != nil;
}
