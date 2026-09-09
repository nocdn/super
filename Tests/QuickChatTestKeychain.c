#include <Security/Security.h>

// Hosted UI tests link the real app. Never read a developer's production keys.
static OSStatus emptyKeychain(CFDictionaryRef query, CFTypeRef *result) {
    if (result) *result = NULL;
    return errSecItemNotFound;
}

static OSStatus rejectAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if (result) *result = NULL;
    return errSecNotAvailable;
}

static OSStatus rejectUpdate(CFDictionaryRef query, CFDictionaryRef attributes) {
    return errSecNotAvailable;
}

static OSStatus rejectDelete(CFDictionaryRef query) {
    return errSecNotAvailable;
}

int super_test_keychain_isolated(void) { return 1; }

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} keychainOverrides[] = {
    { (const void *)emptyKeychain, (const void *)SecItemCopyMatching },
    { (const void *)rejectAdd, (const void *)SecItemAdd },
    { (const void *)rejectUpdate, (const void *)SecItemUpdate },
    { (const void *)rejectDelete, (const void *)SecItemDelete },
};
