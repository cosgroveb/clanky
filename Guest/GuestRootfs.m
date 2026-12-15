// Adapted for Clanky from OpenMinis 1a71df0 on 2026-12-14. See Guest/README.md.
// SPDX-License-Identifier: GPL-3.0-only

#import "GuestRootfs.h"

#include <zlib.h>

static const NSUInteger RootfsLimit = 64 * 1024 * 1024;
static NSString *const ArchivePrefix = @"alpine-rootfs/";

static uint16_t LE16(const uint8_t *p) {
    return p[0] | (uint16_t)p[1] << 8;
}

static uint32_t LE32(const uint8_t *p) {
    return LE16(p) | (uint32_t)LE16(p + 2) << 16;
}

static BOOL InvalidArchive(NSError **error) {
    if (error) {
        *error = [NSError errorWithDomain:@"Clanky.guest.rootfs" code:1
                                userInfo:@{NSLocalizedDescriptionKey: @"The bundled Alpine archive is invalid."}];
    }
    return NO;
}

static BOOL HasLayout(NSURL *directory) {
    NSNumber *dataDirectory = nil;
    NSNumber *metaFile = nil;
    [[directory URLByAppendingPathComponent:@"data"] getResourceValue:&dataDirectory
                                                              forKey:NSURLIsDirectoryKey error:nil];
    [[directory URLByAppendingPathComponent:@"meta.db"] getResourceValue:&metaFile
                                                                forKey:NSURLIsRegularFileKey error:nil];
    return dataDirectory.boolValue && metaFile.boolValue;
}

static BOOL Extract(NSData *zip, NSURL *temporary, NSError **error) {
    const uint8_t *bytes = zip.bytes;
    if (zip.length < 22 || zip.length > RootfsLimit)
        return InvalidArchive(error);

    NSUInteger end = zip.length - 22;
    NSUInteger earliestEnd = end > UINT16_MAX ? end - UINT16_MAX : 0;
    while (LE32(bytes + end) != 0x06054b50 || LE16(bytes + end + 20) != zip.length - end - 22) {
        if (end == earliestEnd)
            return InvalidArchive(error);
        end--;
    }
    const uint8_t *endRecord = bytes + end;
    NSUInteger entry = LE32(endRecord + 16);
    NSUInteger count = LE16(endRecord + 10);
    if (LE32(endRecord + 4) || LE16(endRecord + 8) != count ||
        entry > end || LE32(endRecord + 12) != end - entry)
        return InvalidArchive(error);

    NSFileManager *files = NSFileManager.defaultManager;
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    NSUInteger expanded = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (end - entry < 46 || LE32(bytes + entry) != 0x02014b50)
            return InvalidArchive(error);
        const uint8_t *header = bytes + entry;
        uint16_t flags = LE16(header + 8);
        uint16_t method = LE16(header + 10);
        NSUInteger packed = LE32(header + 20);
        NSUInteger size = LE32(header + 24);
        NSUInteger nameSize = LE16(header + 28);
        NSUInteger centralHeaderSize = 46 + nameSize + LE16(header + 30) + LE16(header + 32);
        NSUInteger local = LE32(header + 42);
        if (centralHeaderSize > end - entry || local > end || end - local < 30 ||
            LE32(bytes + local) != 0x04034b50 || (flags & 1) ||
            (method != 0 && method != 8) || size > RootfsLimit - expanded)
            return InvalidArchive(error);
        NSUInteger localHeaderSize = 30 + LE16(bytes + local + 26) + LE16(bytes + local + 28);
        if (localHeaderSize > end - local || packed > end - local - localHeaderSize)
            return InvalidArchive(error);

        NSString *name = [[NSString alloc] initWithBytes:header + 46 length:nameSize
                                                encoding:NSUTF8StringEncoding];
        if (![name hasPrefix:ArchivePrefix] || memchr(header + 46, 0, nameSize) || [paths containsObject:name])
            return InvalidArchive(error);
        [paths addObject:name];
        entry += centralHeaderSize;
        expanded += size;

        NSString *relative = [name substringFromIndex:ArchivePrefix.length];
        if (!relative.length)
            continue;
        BOOL directory = [relative hasSuffix:@"/"];
        if (directory)
            relative = [relative substringToIndex:relative.length - 1];
        for (NSString *component in [relative componentsSeparatedByString:@"/"]) {
            if (!component.length || [component isEqual:@"."] || [component isEqual:@".."])
                return InvalidArchive(error);
        }
        NSURL *target = [temporary URLByAppendingPathComponent:relative isDirectory:directory];
        NSURL *parent = directory ? target : [target URLByDeletingLastPathComponent];
        if (![files createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:error])
            return NO;
        if (directory)
            continue;

        const uint8_t *content = bytes + local + localHeaderSize;
        NSData *file;
        if (method == 0 && packed == size) {
            file = [NSData dataWithBytes:content length:size];
        } else if (method == 8 && size > 0) {
            NSMutableData *decoded = [NSMutableData dataWithLength:size];
            z_stream stream = {.next_in = (Bytef *)content, .avail_in = (uInt)packed,
                               .next_out = decoded.mutableBytes, .avail_out = (uInt)size};
            if (inflateInit2(&stream, -MAX_WBITS) != Z_OK)
                return InvalidArchive(error);
            int status = inflate(&stream, Z_FINISH);
            inflateEnd(&stream);
            if (status != Z_STREAM_END || stream.total_out != size || stream.total_in != packed)
                return InvalidArchive(error);
            file = decoded;
        } else {
            return InvalidArchive(error);
        }
        if (crc32(0, file.bytes, (uInt)file.length) != LE32(header + 16))
            return InvalidArchive(error);
        if (![file writeToURL:target options:NSDataWritingWithoutOverwriting error:error])
            return NO;
    }
    return (entry == end && HasLayout(temporary)) || InvalidArchive(error);
}

BOOL GuestInstallRootfs(NSURL *archive, NSURL *destination, NSError **error) {
    if (HasLayout(destination))
        return YES;
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *parent = [destination URLByDeletingLastPathComponent];
    NSURL *temporary = [parent URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSData *data = [NSData dataWithContentsOfURL:archive options:NSDataReadingMappedIfSafe error:error];
    if (!data || ![files createDirectoryAtURL:temporary withIntermediateDirectories:YES attributes:nil error:error])
        return NO;
    BOOL installed = Extract(data, temporary, error);
    if (installed) {
        NSError *moveError = nil;
        installed = [files moveItemAtURL:temporary toURL:destination error:&moveError] || HasLayout(destination);
        if (!installed && error)
            *error = moveError;
    }
    [files removeItemAtURL:temporary error:nil];
    return installed;
}
