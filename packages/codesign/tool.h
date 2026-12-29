#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Security/SecCodePriv.h>
#import <kern/cs_blobs.h>

#include <err.h>
#include <stdio.h>
#include <sysexits.h>

#define KEY(key) ((__bridge NSString *)(key))

NSURL *file_url(const char *path);
NSData *read_data(const char *path);
void write_data(const char *path, NSData *data);
NSString *status_message(OSStatus status);
NSData *serialize_der(NSDictionary *dictionary);
void print_constraint(NSData *data, int depth);
NSData *query_der(NSData *data, bool raw, char **statements, FILE *pretty, bool xml);
