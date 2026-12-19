#pragma once
#import <Foundation/Foundation.h>
#include "ServerKitCore/transport.h"

// Move the allocation into immutable NSData, leaving the C buffer reusable.
static inline NSData *SKTakeBuffer(sk_buffer *buffer) {
    if (!buffer->length) {
        sk_dispose(buffer);
        return [NSData data];
    }
    NSData *result = [NSData dataWithBytesNoCopy:buffer->bytes length:buffer->length freeWhenDone:YES];
    *buffer = (sk_buffer){0};
    return result;
}
