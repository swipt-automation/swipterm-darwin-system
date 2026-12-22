#pragma once

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

static NSData *encode_png(CGImageRef image) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    if (!dest) {
        return nil;
    }
    CGImageDestinationAddImage(dest, image, NULL);
    bool success = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return success ? data : nil;
}

// macOS uses ic04 and ic05 for 16 and 32 point single-scale images.
// These hold four straight-alpha planes with an ICNS-specific PackBits variant.
static NSData *encode_argb(CGImageRef image) {
    unsigned width = (unsigned)CGImageGetWidth(image);
    unsigned length = width * width;
    uint8_t pixels[32 * 32 * 4];
    CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels, width, width, 8, width * 4, color,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(color);
    if (!ctx) {
        return nil;
    }
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, width), image);
    CGContextRelease(ctx);
    NSMutableData *data = [NSMutableData dataWithBytes:"ARGB" length:4];
    for (unsigned channel = 0; channel < 4; ++channel) {
        uint8_t plane[32 * 32];
        for (unsigned j = 0; j < length; ++j) {
            unsigned alpha = pixels[4 * j];
            unsigned value = pixels[4 * j + channel];
            plane[j] = channel && alpha ? (255 * value + alpha / 2) / alpha : value;
        }
        unsigned i = 0;
        while (i < length) {
            unsigned start = i++;
            if (i + 1 < length && plane[start] == plane[i] && plane[i] == plane[i + 1]) {
                while (i < length && i - start < 130 && plane[i] == plane[start]) {
                    ++i;
                }
                uint8_t run[] = {i - start + 125, plane[start]};
                [data appendBytes:run length:2];
            } else {
                while (i < length && i - start < 128) {
                    if (i + 2 < length && plane[i] == plane[i + 1] && plane[i] == plane[i + 2]) {
                        break;
                    }
                    ++i;
                }
                uint8_t literal = i - start - 1;
                [data appendBytes:&literal length:1];
                [data appendBytes:&plane[start] length:i - start];
            }
        }
    }
    return data;
}

static NSData *icns_data(uint32_t type, NSDictionary<NSNumber *, NSData *> *chunks) {
    if (!chunks.count) {
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithLength:8];
    for (NSNumber *key in chunks) {
        NSData *chunk = chunks[key];
        if (out.length + 8 + chunk.length > UINT32_MAX) {
            return nil;
        }
        uint32_t header[] = {CFSwapInt32HostToBig(key.unsignedIntValue),
                             CFSwapInt32HostToBig((uint32_t)(8 + chunk.length))};
        [out appendBytes:header length:8];
        [out appendData:chunk];
    }
    uint32_t header[] = {CFSwapInt32HostToBig(type), CFSwapInt32HostToBig((uint32_t)out.length)};
    memcpy(out.mutableBytes, header, sizeof(header));
    return out;
}
