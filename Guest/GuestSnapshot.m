#import "GuestSnapshot.h"

const NSUInteger GuestSnapshotLimit = 128 * 1024;
const NSUInteger GuestOutputLimit = 256 * 1024;

NSData *GuestDecodeBytes(id value) {
    if (![value isKindOfClass:NSString.class])
        return nil;
    return [[NSData alloc] initWithBase64EncodedString:value options:0];
}

BOOL GuestNoNUL(NSData *bytes) {
    return bytes && (bytes.length == 0 || !memchr(bytes.bytes, 0, bytes.length));
}

BOOL GuestValidName(NSData *bytes) {
    return bytes.length && GuestNoNUL(bytes) && !memchr(bytes.bytes, '=', bytes.length);
}

NSData *GuestBashProgram(NSData *command) {
    // A per-launch prefix keeps the trap's variables independent of guest variables.
    NSString *prefix = [@"__clanky_" stringByAppendingString:
        [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""]];
    NSString *template =
        @"@_snapshot() {\n"
         "  builtin set +eux\n"
         "  builtin local @_dir @_name @_declaration @_flags @_done\n"
         "  @_dir=$(builtin pwd -P && builtin printf .) || return\n"
         "  @_dir=${@_dir%$'\\n.'}\n"
         "  [[ $@_dir == /* ]] || return\n"
         "  builtin printf 'C\\0%s\\0' \"$@_dir\" || return\n"
         "  while IFS= builtin read -r @_name; do\n"
         "    if [[ $@_name == . ]]; then @_done=1; break; fi\n"
         "    case $@_name in\n"
         "      @_dir|@_name|@_declaration|@_flags|@_done) continue;;\n"
         "    esac\n"
         "    [[ $@_name =~ ^[a-zA-Z_][a-zA-Z_0-9]*$ ]] || return\n"
         "    @_declaration=$(builtin declare -p -- \"$@_name\") || return\n"
         "    @_flags=${@_declaration#declare -}; @_flags=${@_flags%% *}\n"
         "    case $@_flags in *[aAn]*) continue;; esac\n"
         "    [[ -v $@_name ]] || continue\n"
         "    if [[ $@_name == SHELLOPTS ]]; then\n"
         "      builtin printf 'E\\0%s\\0%s\\0' \"$@_name\" \"$1\" || return\n"
         "    else\n"
         "      builtin printf 'E\\0%s\\0%s\\0' \"$@_name\" \"${!@_name}\" || return\n"
         "    fi\n"
         "  done <<< \"$(builtin compgen -e; case $? in 0|1) builtin printf .;; esac)\"\n"
         "  [[ $@_done == 1 ]] && builtin printf 'D\\0'\n"
         "}\n"
         "builtin trap '@_snapshot \"$SHELLOPTS\" 2>/dev/null >&3 || :' EXIT\n";
    NSString *script = [template stringByReplacingOccurrencesOfString:@"@" withString:prefix];
    NSMutableData *program = [[script dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [program appendData:command];
    return program;
}

static NSData *ReadField(NSData *snapshot, NSUInteger *offset) {
    if (*offset >= snapshot.length)
        return nil;
    const char *start = (const char *)snapshot.bytes + *offset;
    const char *end = memchr(start, 0, snapshot.length - *offset);
    if (!end)
        return nil;
    NSUInteger length = end - start;
    *offset += length + 1;
    return [NSData dataWithBytes:start length:length];
}

static BOOL IsRecord(NSData *field, char record) {
    return field.length == 1 && *(const char *)field.bytes == record;
}

NSDictionary *GuestDecodeSnapshot(NSData *snapshot) {
    if (snapshot.length > GuestSnapshotLimit)
        return nil;
    NSUInteger offset = 0;
    if (!IsRecord(ReadField(snapshot, &offset), 'C'))
        return nil;
    NSData *directory = ReadField(snapshot, &offset);
    if (!directory.length || *(const char *)directory.bytes != '/')
        return nil;

    NSMutableSet *names = [NSMutableSet set];
    NSMutableArray *environment = [NSMutableArray array];
    while (offset < snapshot.length) {
        NSData *record = ReadField(snapshot, &offset);
        if (IsRecord(record, 'D') && offset == snapshot.length) {
            return @{@"directory": [directory base64EncodedStringWithOptions:0],
                     @"environment": environment};
        }
        if (!IsRecord(record, 'E'))
            return nil;
        NSData *name = ReadField(snapshot, &offset);
        NSData *value = ReadField(snapshot, &offset);
        if (!GuestValidName(name) || !value || [names containsObject:name])
            return nil;
        [names addObject:name];
        [environment addObject:@{@"name": [name base64EncodedStringWithOptions:0],
                                 @"value": [value base64EncodedStringWithOptions:0]}];
    }
    return nil;
}
