#pragma once

#include "IOKit/iokit.h"

typedef struct {
    node **nodes;
    size_t count;
} node_list;

// The lock guards all that follow, except for those that take a node that the caller retains.
node *first_node(void);
void nodes_reset(void);

bool node_in_plane(const node *node, const char *plane);
node *node_parent(const node *child, const char *plane);
void append_node(node_list *list, node *node);
void append_relatives(node_list *list, const node *of, const char *plane, IOOptionBits options);
bool node_path(const node *node, const char *plane, char *path, size_t size);

const char *node_class(const node *node);
bool node_conforms(const node *node, const char *name);
void node_name(const node *node, io_name_t name);
bool node_location(const node *node, io_name_t location);
CFMutableDictionaryRef node_copy_properties(const node *node, CFAllocatorRef allocator);
CFTypeRef node_copy_property(const node *node, CFStringRef key, CFAllocatorRef allocator);

// Whether only the nodes of the container have the class, and not services of the host.
bool class_concerns_nodes(const char *name);
// Whether `matching` looks for what only the nodes of the container are, and not for services of the host.
bool matching_concerns_nodes(CFDictionaryRef matching);
bool node_matches(const node *node, CFDictionaryRef matching);

// Tell the objects that wait for changes.
void node_added(node *node);
void node_removed(node *node);
