#pragma once

#import <Foundation/Foundation.h>

// The identity of a virtual Mac that the user's Xcode signs in to Apple with, for hosts that keep their own identity to
// themselves. The one-time passwords that prove it to Apple take software of macOS, which an anisette server runs. The
// server gets the identity with each request and keeps nothing.

// The headers that name the Mac, or nil if the user has no identity.
NSDictionary<NSString *, NSString *> *anisette_identity(void);
// Those headers and the ones that prove them. Registers the Mac with Apple if there is none yet or `renew` is set.
NSDictionary<NSString *, NSString *> *anisette_headers(bool renew, NSError **error);

NSDictionary *anisette_status(NSError **error);
bool anisette_set_server(NSString *server, NSError **error);
