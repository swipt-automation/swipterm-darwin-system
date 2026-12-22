#pragma once

#import <Foundation/Foundation.h>

#include "swipterm.h"

typedef id (^hook_factory)(IMP original);
void hook(Class cls, SEL selector, bool class_method, hook_factory factory);
void hook_cluster(NSArray<Class> *classes, SEL selector, bool class_method, hook_factory factory);
// The classes of the cluster of `cls` and its mutable variant (Nil for none), including the placeholders of both.
NSArray<Class> *cluster_classes(Class cls, Class mutable_class);
void hook_alloc(Class cls, Class replacement);

NSString *host_path(NSString *path, bool follow);
NSString *guest_path(NSString *host);
NSArray *guest_paths(NSArray *hosts);
NSURL *url_for_host_path(NSString *host, BOOL directory);

CFURLRef CFCopyHomeDirectoryURLForUser(CFStringRef user);

// Directories of the current process's user, as guest paths.
NSString *guest_home(void);
NSString *guest_user_name(void);
NSString *guest_full_user_name(void);
NSString *guest_temporary_directory(void);
NSArray<NSString *> *guest_search_paths(NSUInteger directory, NSUInteger domains, BOOL expand_tilde);
NSString *expand_tilde(NSString *path);

void paths_init(void);
void process_init(void);
void bundles_init(void);
void defaults_init(void);
