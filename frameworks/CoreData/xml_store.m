#import <CoreData/CoreData.h>
#include "swipterm.h"

// The XML store of macOS, in which Xcode keeps mapping models.

SWIPTERM_EXPORT NSString *const NSXMLStoreType = @"XML";

static const unsigned long long format_version = 0x8040800;

// MARK: - Strings

// Besides the characters that XML cannot hold, the store escapes markup, backslashes and surrogates. The four digits of
// an escape are the bytes of the UTF-16 unit in memory order.
static bool plain(unichar character) {
    return character != '<' && character != '>' && character != '&' && character != '\\' &&
           (character >= 0x20 || character == '\t' || character == '\n' || character == '\r') &&
           (character < 0x7f || character > 0x9f) && (character < 0xd800 || character > 0xdfff) && character < 0xfffe;
}

static NSString *escaped(NSString *string) {
    NSMutableString *result = [NSMutableString string];
    for (NSUInteger index = 0; index < string.length; ++index) {
        unichar character = [string characterAtIndex:index];
        if (plain(character)) {
            [result appendFormat:@"%C", character];
        } else if (character == '\\') {
            [result appendString:@"\\\\"];
        } else {
            [result appendFormat:@"\\u%02x%02x", character & 0xff, character >> 8];
        }
    }
    return result;
}

static NSString *unescaped(NSString *string) {
    NSMutableString *result = [NSMutableString string];
    NSUInteger length = string.length;
    for (NSUInteger index = 0; index < length; ++index) {
        unichar character = [string characterAtIndex:index];
        if (character == '\\' && index + 1 < length) {
            unichar next = [string characterAtIndex:index + 1];
            unsigned value;
            if (next == '\\') {
                ++index;
            } else if (next == 'u' && index + 5 < length &&
                       [[NSScanner scannerWithString:[string substringWithRange:NSMakeRange(index + 2, 4)]]
                           scanHexInt:&value]) {
                character = CFSwapInt16((uint16_t)value);
                index += 5;
            }
        }
        [result appendFormat:@"%C", character];
    }
    return result;
}

// MARK: - Values

static NSString *type_name(NSAttributeType type) {
    switch (type) {
    case NSInteger16AttributeType:
        return @"int16";
    case NSInteger32AttributeType:
        return @"int32";
    case NSInteger64AttributeType:
        return @"int64";
    case NSDecimalAttributeType:
        return @"decimal";
    case NSDoubleAttributeType:
        return @"double";
    case NSFloatAttributeType:
        return @"float";
    case NSStringAttributeType:
        return @"string";
    case NSBooleanAttributeType:
        return @"bool";
    case NSDateAttributeType:
        return @"date";
    case NSBinaryDataAttributeType:
        return @"binary";
    case NSUUIDAttributeType:
        return @"UUID";
    case NSURIAttributeType:
        return @"URL";
    case NSTransformableAttributeType:
        return @"encodable";
    default:
        return nil;
    }
}

static NSValueTransformer *transformer(NSAttributeDescription *attribute, bool *unarchives) {
    NSString *name = attribute.valueTransformerName ?: NSSecureUnarchiveFromDataTransformerName;
    NSValueTransformer *transformer = [NSValueTransformer valueTransformerForName:name];
    // The transformers of Foundation go from data to objects, and those that apps write for Core Data the other way.
    *unarchives = [transformer isKindOfClass:NSSecureUnarchiveFromDataTransformer.class] ||
                  [name isEqualToString:@"NSKeyedUnarchiveFromData"] || [name isEqualToString:@"NSUnarchiveFromData"];
    return transformer;
}

static NSString *value_text(id value, NSAttributeDescription *attribute) {
    switch (attribute.attributeType) {
    case NSStringAttributeType:
        return escaped(value);
    case NSDateAttributeType:
        return [NSString stringWithFormat:@"%20.20f", [value timeIntervalSinceReferenceDate]];
    case NSUUIDAttributeType:
        return [value UUIDString];
    case NSURIAttributeType:
        return escaped([value absoluteString]);
    case NSTransformableAttributeType: {
        bool unarchives;
        NSValueTransformer *coder = transformer(attribute, &unarchives);
        value = unarchives ? [coder reverseTransformedValue:value] : [coder transformedValue:value];
        [[fallthrough]];
    }
    case NSBinaryDataAttributeType:
        return [value base64EncodedStringWithOptions:NSDataBase64Encoding76CharacterLineLength |
                                                     NSDataBase64EncodingEndLineWithLineFeed];
    default:
        return [value description];
    }
}

static id text_value(NSString *text, NSAttributeDescription *attribute) {
    switch (attribute.attributeType) {
    case NSInteger16AttributeType:
    case NSInteger32AttributeType:
    case NSInteger64AttributeType:
        return @(text.longLongValue);
    case NSBooleanAttributeType:
        return @(text.boolValue);
    case NSDecimalAttributeType:
        return [NSDecimalNumber decimalNumberWithString:text
                                                 locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
    case NSDoubleAttributeType:
        return @(text.doubleValue);
    case NSFloatAttributeType:
        return @(text.floatValue);
    case NSStringAttributeType:
        return unescaped(text);
    case NSDateAttributeType:
        return [NSDate dateWithTimeIntervalSinceReferenceDate:text.doubleValue];
    case NSUUIDAttributeType:
        return [[NSUUID alloc] initWithUUIDString:text];
    case NSURIAttributeType:
        return [NSURL URLWithString:unescaped(text)];
    case NSBinaryDataAttributeType:
    case NSTransformableAttributeType: {
        NSData *data = [[NSData alloc] initWithBase64EncodedString:text
                                                           options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (attribute.attributeType == NSBinaryDataAttributeType) {
            return data;
        }
        bool unarchives;
        NSValueTransformer *coder = transformer(attribute, &unarchives);
        return unarchives ? [coder transformedValue:data] : [coder reverseTransformedValue:data];
    }
    default:
        return nil;
    }
}

// MARK: - Documents

static NSError *corrupt(NSURL *url, NSString *reason) {
    return [NSError errorWithDomain:NSCocoaErrorDomain
                               code:NSFileReadCorruptFileError
                           userInfo:@{@"reason" : reason, NSURLErrorKey : url}];
}

@interface SwiptermStoredProperty : NSObject
@property(copy) NSString *name;
@property(copy) NSString *text;
// Of a relationship.
@property(copy) NSArray<NSString *> *references;
@end

@implementation SwiptermStoredProperty
@end

@interface SwiptermStoredObject : NSObject
@property(copy) NSString *identifier;
@property(copy) NSString *type;
@property(readonly) NSMutableArray<SwiptermStoredProperty *> *properties;
@end

@implementation SwiptermStoredObject

- (instancetype)init {
    if ((self = [super init])) {
        _properties = [NSMutableArray array];
    }
    return self;
}

@end

@interface SwiptermStoreDocument : NSObject <NSXMLParserDelegate>
@property(readonly) NSMutableArray<SwiptermStoredObject *> *objects;
@property(copy) NSDictionary *metadata;
@property(copy) NSString *uuid;
@property unsigned long long nextIdentifier;
@end

@implementation SwiptermStoreDocument {
    NSMutableString *_text;
    NSUInteger _depth;
    BOOL _isStore;
}

- (instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [super init])) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (!data) {
        return nil;
    }
    _objects = [NSMutableArray array];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
    parser.delegate = self;
    if (![parser parse] || !_isStore) {
        if (error) {
            *error = corrupt(url, @"Document does not contain a Core Data persistent store");
        }
        return nil;
    }
    _metadata = [self metadataIn:data];
    return self;
}

- (NSDictionary *)metadataIn:(NSData *)data {
    NSRange (^find)(const char *, NSUInteger) = ^NSRange(const char *text, NSUInteger start) {
        return [data rangeOfData:[NSData dataWithBytesNoCopy:(void *)text length:strlen(text) freeWhenDone:NO]
                         options:0
                           range:NSMakeRange(start, data.length - start)];
    };
    NSRange section = find("<metadata>", 0);
    NSRange start = section.length ? find("<plist", NSMaxRange(section)) : section;
    NSRange end = start.length ? find("</plist>", start.location) : start;
    if (!end.length) {
        return @{};
    }
    NSData *list = [data subdataWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
    id values = [NSPropertyListSerialization propertyListWithData:list options:0 format:NULL error:NULL];
    return [values isKindOfClass:NSDictionary.class] ? values : @{};
}

- (void)parser:(NSXMLParser *)parser
    didStartElement:(NSString *)element
       namespaceURI:(NSString *)namespace
      qualifiedName:(NSString *)qualified
         attributes:(NSDictionary<NSString *, NSString *> *)attributes {
    (void)parser, (void)namespace, (void)qualified;
    ++_depth;
    _text = [NSMutableString string];
    if (_depth == 1) {
        _isStore = [element isEqualToString:@"database"];
    } else if (_depth == 2 && [element isEqualToString:@"object"]) {
        SwiptermStoredObject *object = [SwiptermStoredObject new];
        object.identifier = attributes[@"id"];
        object.type = attributes[@"type"];
        [_objects addObject:object];
    } else if (_depth == 3 &&
               ([element isEqualToString:@"attribute"] || [element isEqualToString:@"relationship"])) {
        SwiptermStoredProperty *property = [SwiptermStoredProperty new];
        property.name = attributes[@"name"];
        if ([element isEqualToString:@"relationship"]) {
            property.references = [[attributes[@"idrefs"] componentsSeparatedByString:@" "]
                                      filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
                                      ?: @[];
        }
        [_objects.lastObject.properties addObject:property];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)characters {
    (void)parser;
    [_text appendString:characters];
}

- (void)parser:(NSXMLParser *)parser
    didEndElement:(NSString *)element
     namespaceURI:(NSString *)namespace
    qualifiedName:(NSString *)qualified {
    (void)parser, (void)namespace, (void)qualified;
    if (_depth == 3) {
        if ([element isEqualToString:@"attribute"]) {
            _objects.lastObject.properties.lastObject.text = _text;
        } else if ([element isEqualToString:@"UUID"]) {
            self.uuid = _text;
        } else if ([element isEqualToString:@"nextObjectID"]) {
            self.nextIdentifier = strtoull(_text.UTF8String, NULL, 10);
        }
    }
    --_depth;
}

@end

static NSDictionary *full_metadata(SwiptermStoreDocument *document) {
    NSMutableDictionary *metadata = [NSMutableDictionary dictionaryWithDictionary:document.metadata ?: @{}];
    metadata[NSStoreTypeKey] = NSXMLStoreType;
    metadata[NSStoreUUIDKey] = document.uuid ?: NSUUID.UUID.UUIDString;
    return metadata;
}

static NSString *database_information(NSDictionary *metadata, unsigned long long next, NSError **error) {
    NSMutableDictionary *values = [metadata mutableCopy];
    [values removeObjectsForKeys:@[ NSStoreTypeKey, NSStoreUUIDKey ]];
    NSString *list = @"";
    if (values.count) {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:values
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:error];
        if (!data) {
            return nil;
        }
        list = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        list = [list substringFromIndex:[list rangeOfString:@"<plist"].location];
    }
    return [NSString stringWithFormat:@"    <databaseInfo>\n        <version>%llu</version>\n        <UUID>%@</UUID>\n"
                                       "        <nextObjectID>%llu</nextObjectID>\n        <metadata>\n%@"
                                       "        </metadata>\n    </databaseInfo>\n",
                                      format_version, metadata[NSStoreUUIDKey], next, list];
}

// MARK: - Store

@interface SwiptermXMLStore : NSAtomicStore
@end

@implementation SwiptermXMLStore {
    unsigned long long _nextIdentifier;
    // The nodes of inserted objects, which the store learns of one at a time but which refer to each other.
    NSMutableDictionary<NSManagedObjectID *, NSAtomicStoreCacheNode *> *_inserted;
}

+ (void)load {
    [NSPersistentStoreCoordinator registerStoreClass:self forStoreType:NSXMLStoreType];
}

- (instancetype)initWithPersistentStoreCoordinator:(NSPersistentStoreCoordinator *)coordinator
                                 configurationName:(NSString *)configuration
                                               URL:(NSURL *)url
                                           options:(NSDictionary *)options {
    if ((self = [super initWithPersistentStoreCoordinator:coordinator
                                        configurationName:configuration
                                                      URL:url
                                                  options:options])) {
        _nextIdentifier = 101;
        _inserted = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)type {
    return NSXMLStoreType;
}

- (NSString *)identifier {
    return self.metadata[NSStoreUUIDKey];
}

- (SwiptermStoreDocument *)documentOrError:(NSError **)error {
    if ([self.URL checkResourceIsReachableAndReturnError:NULL]) {
        return [[SwiptermStoreDocument alloc] initWithURL:self.URL error:error];
    }
    return [SwiptermStoreDocument new];
}

- (BOOL)loadMetadata:(NSError **)error {
    SwiptermStoreDocument *document = [self documentOrError:error];
    if (!document) {
        return NO;
    }
    self.metadata = full_metadata(document);
    return YES;
}

+ (NSDictionary *)metadataForPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
    SwiptermStoreDocument *document = [[SwiptermStoreDocument alloc] initWithURL:url error:error];
    return document ? full_metadata(document) : nil;
}

+ (BOOL)setMetadata:(NSDictionary *)metadata forPersistentStoreWithURL:(NSURL *)url error:(NSError **)error {
    SwiptermStoreDocument *document = [[SwiptermStoreDocument alloc] initWithURL:url error:error];
    NSMutableString *text = document ? [NSMutableString stringWithContentsOfURL:url
                                                                       encoding:NSUTF8StringEncoding
                                                                          error:error]
                                     : nil;
    if (!text) {
        return NO;
    }
    NSMutableDictionary *values = [metadata mutableCopy] ?: [NSMutableDictionary dictionary];
    values[NSStoreUUIDKey] = values[NSStoreUUIDKey] ?: document.uuid;
    NSString *information = database_information(values, document.nextIdentifier, error);
    if (!information) {
        return NO;
    }
    NSRange start = [text rangeOfString:@"<databaseInfo>"];
    NSRange end = [text rangeOfString:@"</databaseInfo>"];
    if (!start.length || !end.length) {
        if (error) {
            *error = corrupt(url, @"Document does not contain a Core Data persistent store");
        }
        return NO;
    }
    [text replaceCharactersInRange:NSUnionRange(start, end)
                        withString:[information stringByTrimmingCharactersInSet:NSCharacterSet
                                                                                    .whitespaceAndNewlineCharacterSet]];
    return [text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:error];
}

- (NSArray<NSEntityDescription *> *)entities {
    NSManagedObjectModel *model = self.persistentStoreCoordinator.managedObjectModel;
    // The coordinator names the default configuration although a model does not list it.
    return [model entitiesForConfiguration:self.configurationName] ?: model.entities;
}

- (BOOL)load:(NSError **)error {
    SwiptermStoreDocument *document = [self documentOrError:error];
    if (!document) {
        return NO;
    }
    _nextIdentifier = MAX(_nextIdentifier, document.nextIdentifier);

    // The document has the names of entities in upper case and those of properties in lower case.
    NSMutableDictionary<NSString *, NSEntityDescription *> *entities = [NSMutableDictionary dictionary];
    for (NSEntityDescription *entity in self.entities) {
        entities[entity.name.uppercaseString] = entity;
    }
    NSMutableDictionary<NSString *, NSAtomicStoreCacheNode *> *nodes = [NSMutableDictionary dictionary];
    for (SwiptermStoredObject *object in document.objects) {
        NSEntityDescription *entity = entities[object.type];
        if (!entity || object.identifier.length < 2) {
            if (error) {
                *error = corrupt(self.URL, [NSString stringWithFormat:@"Can't find entity for node %@", object.type]);
            }
            return NO;
        }
        NSNumber *reference = @(strtoull([object.identifier substringFromIndex:1].UTF8String, NULL, 10));
        nodes[object.identifier] =
            [[NSAtomicStoreCacheNode alloc] initWithObjectID:[self objectIDForEntity:entity referenceObject:reference]];
    }

    for (SwiptermStoredObject *object in document.objects) {
        NSAtomicStoreCacheNode *node = nodes[object.identifier];
        NSMutableDictionary<NSString *, NSPropertyDescription *> *properties = [NSMutableDictionary dictionary];
        for (NSPropertyDescription *property in entities[object.type].properties) {
            properties[property.name.lowercaseString] = property;
        }
        for (SwiptermStoredProperty *stored in object.properties) {
            NSPropertyDescription *property = properties[stored.name.lowercaseString];
            if (!stored.references) {
                if ([property isKindOfClass:NSAttributeDescription.class]) {
                    [node setValue:text_value(stored.text, (NSAttributeDescription *)property) forKey:property.name];
                }
                continue;
            }
            if (![property isKindOfClass:NSRelationshipDescription.class]) {
                continue;
            }
            NSRelationshipDescription *relationship = (NSRelationshipDescription *)property;
            NSMutableOrderedSet *targets = [NSMutableOrderedSet orderedSet];
            for (NSString *identifier in stored.references) {
                if (nodes[identifier]) {
                    [targets addObject:nodes[identifier]];
                }
            }
            if (relationship.isToMany) {
                [node setValue:relationship.isOrdered ? targets : [NSMutableSet setWithSet:targets.set]
                        forKey:property.name];
            } else {
                [node setValue:targets.firstObject forKey:property.name];
            }
        }
    }
    [self addCacheNodes:[NSSet setWithArray:nodes.allValues]];
    return YES;
}

- (id)newReferenceObjectForManagedObject:(NSManagedObject *)__unused object {
    return @(++_nextIdentifier);
}

- (NSAtomicStoreCacheNode *)nodeForObjectID:(NSManagedObjectID *)identifier {
    NSAtomicStoreCacheNode *node = [self cacheNodeForObjectID:identifier] ?: _inserted[identifier];
    if (!node) {
        node = [[NSAtomicStoreCacheNode alloc] initWithObjectID:identifier];
        _inserted[identifier] = node;
    }
    return node;
}

- (NSAtomicStoreCacheNode *)newCacheNodeForManagedObject:(NSManagedObject *)object {
    NSAtomicStoreCacheNode *node = [self nodeForObjectID:object.objectID];
    [self updateCacheNode:node fromManagedObject:object];
    return node;
}

- (void)updateCacheNode:(NSAtomicStoreCacheNode *)node fromManagedObject:(NSManagedObject *)object {
    for (NSPropertyDescription *property in object.entity.properties) {
        if (property.isTransient) {
            continue;
        }
        id value = [object valueForKey:property.name];
        if ([property isKindOfClass:NSRelationshipDescription.class]) {
            NSRelationshipDescription *relationship = (NSRelationshipDescription *)property;
            if (relationship.isToMany) {
                id targets = relationship.isOrdered ? [NSMutableOrderedSet orderedSet] : [NSMutableSet set];
                for (NSManagedObject *target in value) {
                    [targets addObject:[self nodeForObjectID:target.objectID]];
                }
                value = targets;
            } else if (value) {
                value = [self nodeForObjectID:[value objectID]];
            }
        }
        [node setValue:value forKey:property.name];
    }
}

- (NSString *)identifierOfNode:(NSAtomicStoreCacheNode *)node {
    return [NSString stringWithFormat:@"z%@", [self referenceObjectForObjectID:node.objectID]];
}

- (NSString *)textOfNode:(NSAtomicStoreCacheNode *)node {
    NSEntityDescription *entity = node.objectID.entity;
    NSMutableString *text = [NSMutableString stringWithFormat:@"    <object type=\"%@\" id=\"%@\">\n",
                                                              entity.name.uppercaseString, [self identifierOfNode:node]];
    for (NSPropertyDescription *property in entity.properties) {
        id value = property.isTransient ? nil : [node valueForKey:property.name];
        if ([property isKindOfClass:NSAttributeDescription.class] && value) {
            NSAttributeDescription *attribute = (NSAttributeDescription *)property;
            [text appendFormat:@"        <attribute name=\"%@\" type=\"%@\">%@</attribute>\n",
                               property.name.lowercaseString, type_name(attribute.attributeType),
                               value_text(value, attribute)];
        } else if ([property isKindOfClass:NSRelationshipDescription.class] && !property.isTransient) {
            NSRelationshipDescription *relationship = (NSRelationshipDescription *)property;
            NSMutableArray *identifiers = [NSMutableArray array];
            for (NSAtomicStoreCacheNode *target in relationship.isToMany ? value : value ? @[ value ] : @[]) {
                [identifiers addObject:[self identifierOfNode:target]];
            }
            NSString *references =
                identifiers.count
                    ? [NSString stringWithFormat:@" idrefs=\"%@\"", [identifiers componentsJoinedByString:@" "]]
                    : @"";
            [text appendFormat:
                      @"        <relationship name=\"%@\" type=\"%lu/%lu\" destination=\"%@\"%@></relationship>\n",
                      property.name.lowercaseString, (unsigned long)relationship.minCount,
                      (unsigned long)relationship.maxCount, relationship.destinationEntity.name.uppercaseString,
                      references];
        }
    }
    [text appendString:@"    </object>\n"];
    return text;
}

- (BOOL)save:(NSError **)error {
    NSString *information = database_information(self.metadata, _nextIdentifier, error);
    if (!information) {
        return NO;
    }
    NSMutableString *text = [NSMutableString
        stringWithFormat:@"<?xml version=\"1.0\"?>\n<!DOCTYPE database SYSTEM "
                          "\"file:///System/Library/DTDs/CoreData.dtd\">\n\n<database>\n%@",
                         information];
    for (NSAtomicStoreCacheNode *node in self.cacheNodes) {
        [text appendString:[self textOfNode:node]];
    }
    [text appendString:@"</database>"];
    if (![text writeToURL:self.URL atomically:YES encoding:NSUTF8StringEncoding error:error]) {
        return NO;
    }
    [_inserted removeAllObjects];
    return YES;
}

@end
