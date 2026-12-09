#ifndef SC_PROFILE_NAME_VALIDATION_INC
#define SC_PROFILE_NAME_VALIDATION_INC
// Shared by marker validation and the offline getter. The manager stores an
// already trimmed NFC name; native code rejects any marker that diverges.
static NSString *sm_profile_valid_name(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *name = value;
    if (!name.length || ![name isEqualToString:[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]] ||
        ![name isEqualToString:name.precomposedStringWithCanonicalMapping] ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSUInteger scalars = 0;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (CFStringIsSurrogateHighCharacter(c)) {
            if (++i >= name.length || !CFStringIsSurrogateLowCharacter([name characterAtIndex:i])) return nil;
        } else if (CFStringIsSurrogateLowCharacter(c)) return nil;
        if (++scalars > 40) return nil;
    }
    NSData *utf8 = [name dataUsingEncoding:NSUTF8StringEncoding];
    return utf8.length && utf8.length <= 160 ? name : nil;
}
#endif
