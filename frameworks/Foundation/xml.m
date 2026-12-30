#import "foundation.h"

#include <libxml/HTMLparser.h>
#include <libxml/parser.h>
#include <libxml/parserInternals.h>
#include <libxml/valid.h>
#include <libxml/xpath.h>
#include <libxml/xpathInternals.h>
#include <libxslt/transform.h>
#include <libxslt/xsltutils.h>

// The nodes own the content. libxml only reads documents and evaluates what works on a copy of the tree.
@class SwiptermXMLDocument, SwiptermXMLElement;
@interface SwiptermXMLNode : NSObject <NSCopying>
@property(readonly) NSXMLNodeKind kind;
@property NSUInteger options;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *URI;
@property(nonatomic, strong) id objectValue;
@property(nonatomic, copy) NSString *stringValue;
@property(weak) SwiptermXMLNode *parent;
@property(strong) NSMutableArray<SwiptermXMLNode *> *items;
@property(strong) NSMutableArray<SwiptermXMLNode *> *properties;
@property(strong) NSMutableArray<SwiptermXMLNode *> *bindings;
@property(copy) NSArray *children;
@property(copy) NSArray *attributes;
@property(copy) NSArray *namespaces;
// Ignorable white space of the source before the node and before the end of an element. Apple keeps
// it out of the tree, writes it back, and leaves it out of a pretty-printed document.
@property(copy) NSString *spaceBefore;
@property(copy) NSString *spaceAtEnd;
@property(readonly) NSString *localName;
@property(readonly) NSString *prefix;
- (instancetype)initWithKind:(NSXMLNodeKind)kind options:(NSUInteger)options;
- (void)addChild:(SwiptermXMLNode *)child;
- (void)addAttribute:(SwiptermXMLNode *)node;
- (void)addNamespace:(SwiptermXMLNode *)node;
- (void)detach;
- (SwiptermXMLNode *)resolveNamespaceForName:(NSString *)name;
@end

@interface SwiptermXMLElement : SwiptermXMLNode
- (instancetype)initWithName:(NSString *)name URI:(NSString *)uri;
- (instancetype)initWithName:(NSString *)name stringValue:(NSString *)value;
@end

// `stringValue` holds the declarations of the internal subset.
@interface SwiptermXMLDTD : SwiptermXMLNode
@property(copy) NSString *publicID;
@property(copy) NSString *systemID;
@end

@interface SwiptermXMLDocument : SwiptermXMLNode
@property(copy) NSString *version;
@property(copy) NSString *characterEncoding;
@property(copy) NSString *MIMEType;
@property(nonatomic, strong) SwiptermXMLDTD *DTD;
@property NSXMLDocumentContentKind documentContentKind;
@property(getter=isStandalone) BOOL standalone;
+ (Class)replacementClassForClass:(Class)cls;
- (instancetype)initWithRootElement:(SwiptermXMLElement *)root;
- (instancetype)initWithData:(NSData *)data options:(NSUInteger)options error:(NSError **)error;
- (instancetype)initWithXMLString:(NSString *)string options:(NSUInteger)options error:(NSError **)error;
- (SwiptermXMLElement *)rootElement;
@end

static NSString *xml_string(const xmlChar *bytes) {
    return bytes ? [NSString stringWithUTF8String:(const char *)bytes] : nil;
}

static const xmlChar *xml_bytes(NSString *string) {
    return (const xmlChar *)string.UTF8String;
}

@interface SwiptermXMLReader : NSObject
@property startElementNsSAX2Func startElement;
@property NSInteger code;
@property(strong) NSMutableString *message;
@end

@implementation SwiptermXMLReader

- (NSError *)error {
    return [NSError errorWithDomain:NSXMLParserErrorDomain
                               code:_code ?: NSXMLParserInternalError
                           userInfo:@{NSLocalizedDescriptionKey : _message ?: @"Invalid XML"}];
}

@end

static void read_error(void *context, const xmlError *error) {
    SwiptermXMLReader *reader = (__bridge id)((xmlParserCtxtPtr)context)->_private;
    if (error->level < XML_ERR_ERROR) {
        return;
    }
    if (!reader.message) {
        reader.message = [NSMutableString string];
        reader.code = error->code;
    }
    [reader.message appendFormat:@"Line %d: %s", error->line, error->message];
}

// How the source writes a node, which its tree does not tell.
enum { SOURCE_EMPTY_TAG = 1, SOURCE_SINGLE_QUOTES };

static void read_start(void *context, const xmlChar *name, const xmlChar *prefix, const xmlChar *uri, int bindings,
                       const xmlChar **namespaces, int count, int defaulted, const xmlChar **attributes) {
    xmlParserCtxtPtr parser = context;
    SwiptermXMLReader *reader = (__bridge id)parser->_private;
    xmlNodePtr parent = parser->node;
    reader.startElement(context, name, prefix, uri, bindings, namespaces, count, defaulted, attributes);
    if (!parser->node || parser->node == parent) {
        return;
    }
    if (parser->input->cur[0] == '/') {
        parser->node->_private = (void *)SOURCE_EMPTY_TAG;
    }
    for (int i = 0; i < count - defaulted; i++) {
        const xmlChar *value = attributes[i * 5 + 3];
        // Values with references are elsewhere in memory.
        bool raw = value > parser->input->base && value < parser->input->cur;
        xmlAttrPtr attribute =
            raw && value[-1] == '\'' ? xmlHasNsProp(parser->node, attributes[i * 5], attributes[i * 5 + 2]) : nullptr;
        if (attribute) {
            attribute->_private = (void *)SOURCE_SINGLE_QUOTES;
        }
    }
}

static bool is_blank(NSString *text) {
    static NSCharacterSet *content;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ content = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n"].invertedSet; });
    return [text rangeOfCharacterFromSet:content].location == NSNotFound;
}

static SwiptermXMLNode *read_node(xmlNodePtr node, NSUInteger options, Class documentClass) {
    NSXMLNodeKind kind;
    switch (node->type) {
    case XML_ELEMENT_NODE:
        kind = NSXMLElementKind;
        break;
    case XML_ATTRIBUTE_NODE:
        kind = NSXMLAttributeKind;
        break;
    case XML_COMMENT_NODE:
        kind = NSXMLCommentKind;
        break;
    case XML_PI_NODE:
        kind = NSXMLProcessingInstructionKind;
        break;
    case XML_TEXT_NODE:
    case XML_CDATA_SECTION_NODE:
    case XML_ENTITY_REF_NODE:
        kind = NSXMLTextKind;
        break;
    default:
        return nil;
    }
    NSUInteger style = node->type == XML_CDATA_SECTION_NODE ? NSXMLNodeIsCDATA : 0;
    if (node->_private == (void *)SOURCE_EMPTY_TAG && options & NSXMLNodePreserveEmptyElements) {
        style = NSXMLNodeCompactEmptyElement;
    } else if (node->_private == (void *)SOURCE_SINGLE_QUOTES &&
               (options & NSXMLNodePreserveQuotes) == NSXMLNodePreserveQuotes) {
        style = NSXMLNodeUseSingleQuotes;
    }
    Class cls = [documentClass
        replacementClassForClass:kind == NSXMLElementKind ? SwiptermXMLElement.class : SwiptermXMLNode.class];
    SwiptermXMLNode *result = [[cls alloc] initWithKind:kind options:style];
    if (kind == NSXMLElementKind || kind == NSXMLAttributeKind || kind == NSXMLProcessingInstructionKind) {
        result.name = xml_string(node->name);
    }
    if ((kind == NSXMLElementKind || kind == NSXMLAttributeKind) && node->ns) {
        result.URI = xml_string(node->ns->href);
        if (node->ns->prefix) {
            result.name = [NSString stringWithFormat:@"%s:%s", node->ns->prefix, node->name];
        }
    }
    if (kind != NSXMLElementKind) {
        xmlChar *content = xmlNodeGetContent(node);
        result.objectValue = xml_string(content);
        xmlFree(content);
        return result;
    }
    Class namespaceClass = [documentClass replacementClassForClass:SwiptermXMLNode.class];
    for (xmlNsPtr ns = node->nsDef; ns; ns = ns->next) {
        SwiptermXMLNode *binding = [[namespaceClass alloc] initWithKind:NSXMLNamespaceKind options:0];
        binding.name = xml_string(ns->prefix) ?: @"";
        binding.objectValue = xml_string(ns->href);
        [result addNamespace:binding];
    }
    for (xmlAttrPtr attr = node->properties; attr; attr = attr->next) {
        [result addAttribute:read_node((xmlNodePtr)attr, options, documentClass)];
    }
    NSString *space = nil;
    for (xmlNodePtr child = node->children; child; child = child->next) {
        SwiptermXMLNode *item = read_node(child, options, documentClass);
        if (item.kind == NSXMLTextKind && !(item.options & NSXMLNodeIsCDATA) && is_blank(item.stringValue)) {
            space = options & NSXMLNodePreserveWhitespace ? item.stringValue : nil;
        } else if (item) {
            item.spaceBefore = space;
            space = nil;
            [result addChild:item];
        }
    }
    result.spaceAtEnd = space;
    return result;
}

static SwiptermXMLDTD *read_dtd(xmlDtdPtr dtd, Class documentClass) {
    Class cls = [documentClass replacementClassForClass:SwiptermXMLDTD.class];
    SwiptermXMLDTD *result = [cls new];
    result.name = xml_string(dtd->name);
    result.publicID = xml_string(dtd->ExternalID);
    result.systemID = xml_string(dtd->SystemID);
    NSMutableString *declarations = [NSMutableString string];
    for (xmlNodePtr node = dtd->children; node; node = node->next) {
        xmlBufferPtr buffer = xmlBufferCreate();
        xmlNodeDump(buffer, dtd->doc, node, 0, 0);
        NSString *text = xml_string(xmlBufferContent(buffer));
        xmlBufferFree(buffer);
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        text = [text stringByReplacingOccurrencesOfString:@" , " withString:@", "];
        [declarations appendFormat:@"    %@\n", text];
    }
    result.objectValue = declarations;
    return result;
}

static void append_escaped(NSMutableString *output, NSString *text, unichar quote) {
    NSUInteger length = text.length, start = 0;
    unichar buffer[256];
    for (NSUInteger base = 0; base < length; base += 256) {
        NSUInteger count = MIN(length - base, 256u);
        [text getCharacters:buffer range:NSMakeRange(base, count)];
        for (NSUInteger i = 0; i < count; i++) {
            unichar c = buffer[i];
            NSString *entity = c == '&'                                         ? @"&amp;"
                               : c == '<'                                       ? @"&lt;"
                               : c == '>'                                       ? @"&gt;"
                               : c == quote && c == '"'                         ? @"&quot;"
                               : c == quote && c == '\''                        ? @"&apos;"
                               : c < ' ' && c != '\t' && c != '\n' && c != '\r' ? @""
                                                                                : nil;
            if (entity) {
                [output appendString:[text substringWithRange:NSMakeRange(start, base + i - start)]];
                [output appendString:entity];
                start = base + i + 1;
            }
        }
    }
    [output appendString:start ? [text substringFromIndex:start] : text];
}

static void append_break(NSMutableString *output, NSUInteger level) {
    [output appendString:@"\n"];
    for (NSUInteger i = 1; i < level; i++) {
        [output appendString:@"    "];
    }
}

static void append_node(NSMutableString *output, SwiptermXMLNode *node, NSUInteger level, NSUInteger options) {
    BOOL pretty = (options & NSXMLNodePrettyPrint) != 0;
    if (!pretty && node.spaceBefore) {
        [output appendString:node.spaceBefore];
    }
    switch (node.kind) {
    case NSXMLDocumentKind: {
        SwiptermXMLDocument *document = (SwiptermXMLDocument *)node;
        if (document.version || document.characterEncoding || document.standalone) {
            [output appendFormat:@"<?xml version=\"%@\"", document.version ?: @"1.0"];
            if (document.characterEncoding) {
                [output appendFormat:@" encoding=\"%@\"", document.characterEncoding];
            }
            [output appendString:document.standalone ? @" standalone=\"yes\"?>" : @"?>"];
        }
        SwiptermXMLDTD *dtd = document.DTD;
        if (dtd) {
            [output appendFormat:@"\n<!DOCTYPE %@", dtd.name];
            if (dtd.publicID) {
                [output appendFormat:@" PUBLIC \"%@\" \"%@\"", dtd.publicID, dtd.systemID ?: @""];
            } else if (dtd.systemID) {
                [output appendFormat:@" SYSTEM \"%@\"", dtd.systemID];
            }
            if (dtd.stringValue.length) {
                [output appendFormat:@" [\n%@]", dtd.stringValue];
            }
            [output appendString:@">\n"];
        }
        for (SwiptermXMLNode *child in node.items) {
            if (pretty) {
                [output appendString:@"\n"];
            }
            append_node(output, child, level + 1, options);
        }
        break;
    }
    case NSXMLElementKind: {
        [output appendFormat:@"<%@", node.name];
        for (SwiptermXMLNode *binding in node.bindings) {
            [output appendString:@" "];
            append_node(output, binding, level + 1, options);
        }
        for (SwiptermXMLNode *attribute in node.properties) {
            [output appendString:@" "];
            append_node(output, attribute, level + 1, options);
        }
        NSString *space = pretty ? nil : node.spaceAtEnd;
        if (!node.items.count && !space && (options | node.options) & NSXMLNodeCompactEmptyElement) {
            [output appendString:@"/>"];
            break;
        }
        [output appendString:@">"];
        // Text keeps its place next to what precedes and what follows it.
        BOOL text = !node.items.count || node.items.firstObject.kind == NSXMLTextKind;
        for (SwiptermXMLNode *child in node.items) {
            if (pretty && !text) {
                append_break(output, level + 1);
            }
            append_node(output, child, level + 1, options);
            text = child.kind == NSXMLTextKind;
        }
        if (pretty && !text) {
            append_break(output, level);
        }
        if (space) {
            [output appendString:space];
        }
        [output appendFormat:@"</%@>", node.name];
        break;
    }
    case NSXMLAttributeKind:
    case NSXMLNamespaceKind: {
        unichar quote = (options | node.options) & NSXMLNodeUseSingleQuotes ? '\'' : '"';
        if (node.kind == NSXMLAttributeKind) {
            [output appendFormat:@"%@=%C", node.name, quote];
        } else {
            [output appendFormat:node.name.length ? @"xmlns:%@=%C" : @"xmlns%@=%C", node.name, quote];
        }
        append_escaped(output, node.stringValue, quote);
        [output appendFormat:@"%C", quote];
        break;
    }
    case NSXMLTextKind:
        if (node.options & NSXMLNodeIsCDATA) {
            [output appendFormat:@"<![CDATA[%@]]>", node.stringValue];
        } else {
            append_escaped(output, node.stringValue, 0);
        }
        break;
    case NSXMLCommentKind:
        [output appendFormat:@"<!--%@-->", node.stringValue];
        break;
    case NSXMLProcessingInstructionKind:
        [output appendFormat:node.stringValue.length ? @"<?%@ %@?>" : @"<?%@%@?>", node.name, node.stringValue];
        break;
    case NSXMLDTDKind:
        [output appendString:node.stringValue];
        break;
    default:
        break;
    }
}

// Foundation evaluates XPath as XQuery, where the default element namespace
// applies to unprefixed element tests, including those inside predicates.
static NSString *xpath_with_default_namespace(xmlXPathContextPtr xpath, NSString *path, const xmlChar *uri) {
    NSString *prefix = @"_default";
    while (xmlXPathNsLookup(xpath, xml_bytes(prefix)) || [path containsString:[prefix stringByAppendingString:@":"]]) {
        prefix = [prefix stringByAppendingString:@"_"];
    }
    xmlXPathRegisterNs(xpath, xml_bytes(prefix), uri);
    xmlXPathParserContextPtr parser = xmlXPathNewParserContext(xml_bytes(path), xpath);
    xmlBufferPtr output = xmlBufferCreate();
    const xmlChar *start = parser->cur;

    enum { element, otherName, operator} expected = element;

    while (*parser->cur) {
        const xmlChar *token = parser->cur;
        xmlChar *name = xmlXPathParseNCName(parser);
        if (name) {
            const xmlChar *next = parser->cur;
            while (*next && strchr(" \t\r\n", *next)) {
                next++;
            }
            if (next[0] == ':' && next[1] == ':') {
                expected = xmlStrEqual(name, BAD_CAST "attribute") || xmlStrEqual(name, BAD_CAST "namespace")
                               ? otherName
                               : element;
                parser->cur = next + 2;
            } else if (*next == ':') {
                expected = otherName;
                parser->cur = next + 1;
            } else if (expected == operator) {
                expected = element;
            } else {
                if (expected == element && *next != '(') {
                    xmlBufferAdd(output, start, (int)(token - start));
                    xmlBufferCat(output, xml_bytes(prefix));
                    xmlBufferCat(output, BAD_CAST ":");
                    start = token;
                }
                expected = operator;
            }
            xmlFree(name);
            continue;
        }
        xmlChar c = *parser->cur++;
        if (strchr(" \t\r\n", c)) {
            continue;
        }
        if (c == '\'' || c == '"') {
            while (*parser->cur && *parser->cur != c) {
                parser->cur++;
            }
            if (*parser->cur) {
                parser->cur++;
            }
            expected = operator;
        } else if (c == '@' || c == '$') {
            expected = otherName;
        } else if (strchr(".)]0123456789", c) || (c == '*' && expected != operator)) {
            expected = operator;
        } else {
            expected = element;
        }
    }
    xmlBufferCat(output, start);
    NSString *result = xml_string(xmlBufferContent(output));
    xmlBufferFree(output);
    xmlXPathFreeParserContext(parser);
    return result;
}

static xmlNsPtr namespace_for(xmlNodePtr element, SwiptermXMLNode *node) {
    NSString *prefix = node.prefix.length ? node.prefix : nil;
    if (!node.URI.length && !prefix) {
        return nullptr;
    }
    xmlNsPtr existing = xmlSearchNs(element->doc, element, xml_bytes(prefix));
    if (existing && (!node.URI || xmlStrEqual(existing->href, xml_bytes(node.URI)))) {
        return existing;
    }
    return node.URI ? xmlNewNs(element, xml_bytes(node.URI), xml_bytes(prefix)) : nullptr;
}

static xmlNodePtr write_node(xmlDocPtr doc, xmlNodePtr parent, SwiptermXMLNode *node, NSMapTable *mirror) {
    xmlNodePtr result = nullptr;
    NSString *value = node.kind == NSXMLElementKind || node.kind == NSXMLDocumentKind ? nil : node.stringValue;
    switch (node.kind) {
    case NSXMLDocumentKind:
        result = (xmlNodePtr)doc;
        break;
    case NSXMLElementKind:
        result = xmlNewDocNode(doc, nullptr, xml_bytes(node.localName), nullptr);
        break;
    case NSXMLTextKind:
        result =
            node.options & NSXMLNodeIsCDATA
                ? xmlNewCDataBlock(doc, xml_bytes(value), (int)[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
                : xmlNewDocText(doc, xml_bytes(value));
        break;
    case NSXMLCommentKind:
        result = xmlNewDocComment(doc, xml_bytes(value));
        break;
    case NSXMLProcessingInstructionKind:
        result = xmlNewDocPI(doc, xml_bytes(node.name), xml_bytes(value));
        break;
    case NSXMLAttributeKind:
        result =
            (xmlNodePtr)xmlSetNsProp(parent, namespace_for(parent, node), xml_bytes(node.localName), xml_bytes(value));
        break;
    default:
        return nullptr;
    }
    if (!result) {
        return nullptr;
    }
    if (node.kind != NSXMLDocumentKind && node.kind != NSXMLAttributeKind) {
        // xmlAddChild merges adjacent text.
        result->parent = parent;
        result->prev = parent->last;
        if (parent->last) {
            parent->last->next = result;
        } else {
            parent->children = result;
        }
        parent->last = result;
    }
    result->_private = (__bridge void *)node;
    NSMapInsert(mirror, (__bridge void *)node, result);
    if (node.kind == NSXMLElementKind) {
        for (SwiptermXMLNode *binding in node.bindings) {
            xmlNewNs(result, xml_bytes(binding.stringValue), binding.name.length ? xml_bytes(binding.name) : nullptr);
        }
        xmlSetNs(result, namespace_for(result, node));
        for (SwiptermXMLNode *attribute in node.properties) {
            write_node(doc, result, attribute, mirror);
        }
    }
    for (SwiptermXMLNode *item in node.items) {
        write_node(doc, result, item, mirror);
    }
    return result;
}

// The tree of `root` for libxml, until the tree changes.
@interface SwiptermXMLMirror : NSObject
@property(readonly) xmlDocPtr document;
@end

@implementation SwiptermXMLMirror {
    NSMapTable *_nodes;
}

- (instancetype)initWithRoot:(SwiptermXMLNode *)root {
    if ((self = [super init])) {
        _nodes =
            [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality
                                  valueOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
        _document = xmlNewDoc(BAD_CAST "1.0");
        write_node(_document, (xmlNodePtr)_document, root, _nodes);
    }
    return self;
}

- (xmlNodePtr)copyOf:(SwiptermXMLNode *)node {
    return NSMapGet(_nodes, (__bridge void *)node);
}

- (void)dealloc {
    xmlFreeDoc(_document);
}

@end

// Values take the canonical form of their XML Schema types.
static NSString *value_string(id value) {
    if ([value isKindOfClass:NSString.class]) {
        return value;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        double number = [value doubleValue];
        if (isnan(number) || isinf(number)) {
            return isnan(number) ? @"NaN" : number > 0 ? @"INF" : @"-INF";
        }
        char text[40];
        int precision = 0;
        do {
            snprintf(text, sizeof(text), "%.*e", precision++, number);
        } while (strtod(text, nullptr) != number);
        char *exponent = strchr(text, 'e');
        *exponent = '\0';
        return [NSString stringWithFormat:@"%sE%d", text, atoi(exponent + 1)];
    }
    if ([value isKindOfClass:NSDate.class]) {
        NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
        return [[formatter stringFromDate:value] stringByReplacingOccurrencesOfString:@"Z" withString:@""];
    }
    if ([value isKindOfClass:NSData.class]) {
        return [value base64EncodedStringWithOptions:0];
    }
    if ([value isKindOfClass:NSURL.class]) {
        return [value absoluteString];
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id item in value) {
            [parts addObject:value_string(item)];
        }
        return [parts componentsJoinedByString:@" "];
    }
    return value == NSNull.null ? @"" : [value description];
}

static bool same_nodes(NSArray<SwiptermXMLNode *> *left, NSArray<SwiptermXMLNode *> *right) {
    return left.count == right.count &&
           (!left.count || [[NSCountedSet setWithArray:left] isEqual:[NSCountedSet setWithArray:right]]);
}

@interface SwiptermXMLNode ()
@property(strong) SwiptermXMLMirror *mirror;
// Whether the node has held more than one child. Its children are nil while empty before that.
@property BOOL listed;
@end

@implementation SwiptermXMLNode {
    NSString *_URI;
    id _objectValue;
}

- (instancetype)initWithKind:(NSXMLNodeKind)kind options:(NSUInteger)options {
    if (self.class == SwiptermXMLNode.class) {
        Class specific = kind == NSXMLElementKind    ? SwiptermXMLElement.class
                         : kind == NSXMLDocumentKind ? SwiptermXMLDocument.class
                         : kind == NSXMLDTDKind      ? SwiptermXMLDTD.class
                                                     : nil;
        if (specific) {
            return (id)[[specific alloc] initWithKind:kind options:options];
        }
    }
    if ((self = [super init])) {
        _kind = kind;
        _options = options;
        _listed = kind == NSXMLDocumentKind;
    }
    return self;
}

- (instancetype)initWithKind:(NSXMLNodeKind)kind {
    return [self initWithKind:kind options:0];
}

+ (id)nodeWithKind:(NSXMLNodeKind)kind name:(NSString *)name URI:(NSString *)uri value:(NSString *)value {
    SwiptermXMLNode *node = [[SwiptermXMLNode alloc] initWithKind:kind];
    node.name = name;
    node.URI = uri;
    node.objectValue = value;
    return node;
}

+ (id)attributeWithName:(NSString *)name URI:(NSString *)uri stringValue:(NSString *)value {
    return [self nodeWithKind:NSXMLAttributeKind name:name URI:uri value:value];
}

+ (id)attributeWithName:(NSString *)name stringValue:(NSString *)value {
    return [self attributeWithName:name URI:nil stringValue:value];
}

+ (id)namespaceWithName:(NSString *)name stringValue:(NSString *)value {
    return [self nodeWithKind:NSXMLNamespaceKind name:name URI:nil value:value];
}

+ (id)textWithStringValue:(NSString *)value {
    return [self nodeWithKind:NSXMLTextKind name:nil URI:nil value:value];
}

+ (id)commentWithStringValue:(NSString *)value {
    return [self nodeWithKind:NSXMLCommentKind name:nil URI:nil value:value];
}

+ (id)processingInstructionWithName:(NSString *)name stringValue:(NSString *)value {
    return [self nodeWithKind:NSXMLProcessingInstructionKind name:name URI:nil value:value];
}

+ (id)elementWithName:(NSString *)name URI:(NSString *)uri {
    return [[SwiptermXMLElement alloc] initWithName:name URI:uri];
}

+ (id)elementWithName:(NSString *)name {
    return [self elementWithName:name URI:nil];
}

+ (id)elementWithName:(NSString *)name stringValue:(NSString *)value {
    return [[SwiptermXMLElement alloc] initWithName:name stringValue:value];
}

+ (id)elementWithName:(NSString *)name children:(NSArray *)children attributes:(NSArray *)attributes {
    SwiptermXMLElement *element = [self elementWithName:name];
    element.children = children;
    element.attributes = attributes;
    return element;
}

+ (id)documentWithRootElement:(SwiptermXMLElement *)root {
    return [[SwiptermXMLDocument alloc] initWithRootElement:root];
}

+ (id)document {
    return [SwiptermXMLDocument new];
}

+ (NSString *)localNameForName:(NSString *)name {
    return [name componentsSeparatedByString:@":"].lastObject;
}

+ (NSString *)prefixForName:(NSString *)name {
    NSRange colon = [name rangeOfString:@":"];
    return !name ? nil : colon.location == NSNotFound ? @"" : [name substringToIndex:colon.location];
}

+ (SwiptermXMLNode *)predefinedNamespaceForPrefix:(NSString *)prefix {
    return [prefix isEqual:@"xml"] ? [self namespaceWithName:prefix stringValue:@"http://www.w3.org/XML/1998/namespace"]
                                   : nil;
}

- (NSString *)localName {
    return [SwiptermXMLNode localNameForName:_name];
}

- (NSString *)prefix {
    return [SwiptermXMLNode prefixForName:_name];
}

- (NSString *)URI {
    if (_URI || (_kind != NSXMLElementKind && (_kind != NSXMLAttributeKind || !self.prefix.length))) {
        return _URI;
    }
    return [self resolveNamespaceForName:_name].stringValue;
}

- (void)changed {
    self.top.mirror = nil;
}

- (void)setName:(NSString *)name {
    _name = [name copy];
    [self changed];
}

- (void)setURI:(NSString *)uri {
    _URI = [uri copy];
    [self changed];
}

- (BOOL)container {
    return _kind == NSXMLElementKind || _kind == NSXMLDocumentKind;
}

- (NSString *)stringValue {
    if (!self.container) {
        return _objectValue ? value_string(_objectValue) : @"";
    }
    if (_items.count == 1) {
        return _items.firstObject.stringValue;
    }
    NSMutableString *result = [NSMutableString string];
    for (SwiptermXMLNode *child in _items) {
        [result appendString:child.stringValue];
    }
    return result;
}

- (void)setStringValue:(NSString *)value {
    self.objectValue = value;
}

- (void)setStringValue:(NSString *)value resolvingEntities:(BOOL)resolve {
    self.objectValue =
        resolve ? CFBridgingRelease(CFXMLCreateStringByUnescapingEntities(NULL, (__bridge CFStringRef)value, NULL))
                : value;
}

- (id)objectValue {
    return self.container ? self.stringValue : _objectValue;
}

- (void)setObjectValue:(id)value {
    if (self.container) {
        self.children = value ? @[ [SwiptermXMLNode textWithStringValue:value_string(value)] ] : nil;
    } else {
        _objectValue = value;
        [self changed];
    }
}

- (NSUInteger)childCount {
    return _items.count;
}

- (id)childAtIndex:(NSUInteger)index {
    return _items[index];
}

- (NSArray *)children {
    return [_items copy];
}

- (NSArray *)attributes {
    return [_properties copy];
}

- (NSArray *)namespaces {
    return [_bindings copy] ?: @[];
}

- (NSMutableArray *)siblings {
    return _kind == NSXMLAttributeKind   ? _parent.properties
           : _kind == NSXMLNamespaceKind ? _parent.bindings
                                         : _parent.items;
}

- (NSUInteger)index {
    return _parent ? [self.siblings indexOfObjectIdenticalTo:self] : 0;
}

- (NSUInteger)level {
    return _parent ? _parent.level + 1 : 0;
}

- (SwiptermXMLNode *)top {
    SwiptermXMLNode *top = self, *parent;
    while ((parent = top.parent)) {
        top = parent;
    }
    return top;
}

- (id)rootDocument {
    return self.top.kind == NSXMLDocumentKind ? self.top : nil;
}

- (id)previousSibling {
    NSUInteger index = self.index;
    return index > 0 ? self.siblings[index - 1] : nil;
}

- (id)nextSibling {
    NSArray *siblings = self.siblings;
    NSUInteger index = self.index;
    return index + 1 < siblings.count ? siblings[index + 1] : nil;
}

- (id)previousNode {
    if (_kind == NSXMLAttributeKind || _kind == NSXMLNamespaceKind) {
        return nil;
    }
    SwiptermXMLNode *node = self.previousSibling;
    if (!node) {
        return _parent;
    }
    while (node.items.count) {
        node = node.items.lastObject;
    }
    return node;
}

- (id)nextNode {
    if (_kind == NSXMLAttributeKind || _kind == NSXMLNamespaceKind) {
        return nil;
    }
    if (_items.count) {
        return _items.firstObject;
    }
    for (SwiptermXMLNode *node = self; node; node = node.parent) {
        SwiptermXMLNode *next = node.nextSibling;
        if (next) {
            return next;
        }
    }
    return nil;
}

- (NSString *)XPath {
    NSString *step;
    SwiptermXMLNode *parent = _parent;
    switch (_kind) {
    case NSXMLDocumentKind:
        return @"";
    case NSXMLAttributeKind:
        step = [@"@" stringByAppendingString:_name];
        break;
    case NSXMLNamespaceKind:
        step = [@"namespace::" stringByAppendingString:_name];
        break;
    case NSXMLElementKind: {
        if (!parent) {
            return _name;
        }
        NSUInteger position = 1;
        for (SwiptermXMLNode *item in parent.items) {
            if (item == self) {
                break;
            }
            position += item.kind == NSXMLElementKind && [item.name isEqual:_name];
        }
        step = [NSString stringWithFormat:@"%@[%lu]", _name, (unsigned long)position];
        break;
    }
    default:
        step = [NSString stringWithFormat:@"node()[%lu]", (unsigned long)self.index + 1];
        break;
    }
    return parent ? [NSString stringWithFormat:@"%@/%@", parent.XPath, step] : step;
}

- (void)detach {
    SwiptermXMLNode *parent = _parent;
    if (!parent) {
        return;
    }
    [self changed];
    [self.siblings removeObjectIdenticalTo:self];
    _parent = nil;
    if (!parent.items.count && !parent.listed) {
        parent.items = nil;
    }
    if (!parent.properties.count) {
        parent.properties = nil;
    }
}

- (void)insertChild:(SwiptermXMLNode *)child atIndex:(NSUInteger)index {
    if (!child) {
        return;
    }
    BOOL document = _kind == NSXMLDocumentKind;
    BOOL valid = child.kind == NSXMLElementKind || child.kind == NSXMLCommentKind ||
                 child.kind == NSXMLProcessingInstructionKind || (child.kind == NSXMLTextKind && !document);
    if (!valid) {
        [NSException raise:NSInternalInconsistencyException
                    format:document ? @"Documents can only have processing instructions, comments and a single "
                                       "element as children"
                                    : @"Elements can only have text, elements, processing instructions, and "
                                       "comments as children"];
    }
    if (child.parent) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Cannot add a child that has a parent; detach or copy first"];
    }
    if (document && child.kind == NSXMLElementKind && [(SwiptermXMLDocument *)self rootElement]) {
        [NSException raise:NSInternalInconsistencyException format:@"Cannot add a second element to a document"];
    }
    if (!_items) {
        _items = [NSMutableArray array];
    }
    [_items insertObject:child atIndex:index];
    _listed |= _items.count > 1;
    child.parent = self;
    child.mirror = nil;
    [self changed];
}

- (void)addChild:(SwiptermXMLNode *)child {
    [self insertChild:child atIndex:_items.count];
}

- (void)removeChildAtIndex:(NSUInteger)index {
    if (index < _items.count) {
        [_items[index] detach];
    }
}

- (void)replaceChildAtIndex:(NSUInteger)index withNode:(SwiptermXMLNode *)node {
    [self removeChildAtIndex:index];
    [self insertChild:node atIndex:index];
}

- (void)insertChildren:(NSArray *)children atIndex:(NSUInteger)index {
    for (SwiptermXMLNode *child in children) {
        [self insertChild:child atIndex:index++];
    }
}

- (void)setChildren:(NSArray *)children {
    for (SwiptermXMLNode *child in self.children) {
        [child detach];
    }
    [self insertChildren:children atIndex:0];
}

- (void)normalizeAdjacentTextNodesPreservingCDATA:(BOOL)preserve {
    SwiptermXMLNode *previous = nil;
    for (SwiptermXMLNode *child in self.children) {
        if (child.kind == NSXMLElementKind) {
            [child normalizeAdjacentTextNodesPreservingCDATA:preserve];
        }
        if (child.kind != NSXMLTextKind || (preserve && child.options & NSXMLNodeIsCDATA)) {
            previous = nil;
        } else if (!child.stringValue.length) {
            [child detach];
        } else if (previous) {
            previous.stringValue = [previous.stringValue stringByAppendingString:child.stringValue];
            [child detach];
        } else {
            previous = child;
            child.options &= ~NSXMLNodeIsCDATA;
        }
    }
}

- (SwiptermXMLNode *)attributeForName:(NSString *)name {
    for (SwiptermXMLNode *attr in _properties) {
        if ([attr.name isEqual:name]) {
            return attr;
        }
    }
    return nil;
}

- (SwiptermXMLNode *)attributeForLocalName:(NSString *)name URI:(NSString *)uri {
    for (SwiptermXMLNode *attr in _properties) {
        if ([attr.localName isEqual:name] && (attr.URI == uri || [attr.URI isEqual:uri])) {
            return attr;
        }
    }
    return nil;
}

- (void)removeAttributeForName:(NSString *)name {
    [[self attributeForName:name] detach];
}

- (void)addAttribute:(SwiptermXMLNode *)attr {
    if (attr.kind != NSXMLAttributeKind) {
        [NSException raise:NSInternalInconsistencyException format:@"Not an attribute"];
    }
    if (attr.parent) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Cannot add an attribute with a parent; detach or copy first"];
    }
    [self removeAttributeForName:attr.name];
    if (!_properties) {
        _properties = [NSMutableArray array];
    }
    [_properties addObject:attr];
    attr.parent = self;
    [self changed];
}

- (void)setAttributes:(NSArray *)attributes {
    for (SwiptermXMLNode *attr in self.attributes) {
        [attr detach];
    }
    for (SwiptermXMLNode *attr in attributes) {
        [self addAttribute:attr];
    }
}

- (void)setAttributesAsDictionary:(NSDictionary *)attributes {
    self.attributes = nil;
    for (NSString *name in attributes) {
        SwiptermXMLNode *attribute = [SwiptermXMLNode attributeWithName:name stringValue:nil];
        attribute.objectValue = attributes[name];
        [self addAttribute:attribute];
    }
}

- (void)setAttributesWithDictionary:(NSDictionary<NSString *, NSString *> *)attributes {
    [self setAttributesAsDictionary:attributes];
}

- (SwiptermXMLNode *)namespaceForPrefix:(NSString *)prefix {
    for (SwiptermXMLNode *ns in _bindings) {
        if ([ns.name isEqual:prefix]) {
            return ns;
        }
    }
    return nil;
}

- (SwiptermXMLNode *)resolveNamespaceForName:(NSString *)name {
    NSString *prefix = [SwiptermXMLNode prefixForName:name];
    for (SwiptermXMLNode *node = self; node; node = node.parent) {
        SwiptermXMLNode *binding = [node namespaceForPrefix:prefix];
        if (binding) {
            return binding;
        }
    }
    return [SwiptermXMLNode predefinedNamespaceForPrefix:prefix];
}

- (NSString *)resolvePrefixForNamespaceURI:(NSString *)uri {
    for (SwiptermXMLNode *node = self; node; node = node.parent) {
        for (SwiptermXMLNode *binding in node.bindings) {
            if ([binding.stringValue isEqual:uri]) {
                return binding.name;
            }
        }
    }
    return nil;
}

- (void)removeNamespaceForPrefix:(NSString *)prefix {
    [[self namespaceForPrefix:prefix] detach];
}

- (void)addNamespace:(SwiptermXMLNode *)ns {
    [self removeNamespaceForPrefix:ns.name];
    if (!_bindings) {
        _bindings = [NSMutableArray array];
    }
    [_bindings addObject:ns];
    ns.parent = self;
    [self changed];
}

- (void)setNamespaces:(NSArray *)namespaces {
    for (SwiptermXMLNode *ns in self.namespaces) {
        [ns detach];
    }
    for (SwiptermXMLNode *ns in namespaces) {
        [self addNamespace:ns];
    }
}

- (NSArray *)elementsForName:(NSString *)name {
    NSMutableArray *result = [NSMutableArray array];
    for (SwiptermXMLNode *item in _items) {
        if (item.kind == NSXMLElementKind && [item.name isEqual:name]) {
            [result addObject:item];
        }
    }
    return result;
}

- (NSArray *)elementsForLocalName:(NSString *)name URI:(NSString *)uri {
    NSMutableArray *result = [NSMutableArray array];
    for (SwiptermXMLNode *item in _items) {
        if (item.kind == NSXMLElementKind && [item.localName isEqual:name] &&
            (item.URI == uri || [item.URI isEqual:uri])) {
            [result addObject:item];
        }
    }
    return result;
}

- (id)copyWithZone:(NSZone *)zone {
    SwiptermXMLNode *copy = [[self.class allocWithZone:zone] initWithKind:_kind options:_options];
    copy.name = _name;
    copy.URI = _URI;
    copy->_objectValue = _objectValue;
    copy.spaceBefore = _spaceBefore;
    copy.spaceAtEnd = _spaceAtEnd;
    for (SwiptermXMLNode *item in _items) {
        [copy addChild:[item copy]];
    }
    for (SwiptermXMLNode *attr in _properties) {
        [copy addAttribute:[attr copy]];
    }
    for (SwiptermXMLNode *ns in _bindings) {
        [copy addNamespace:[ns copy]];
    }
    return copy;
}

- (BOOL)isEqual:(SwiptermXMLNode *)other {
    if (self == other) {
        return YES;
    }
    if (![other isKindOfClass:SwiptermXMLNode.class] || other.kind != _kind ||
        !(_name == other.name || [_name isEqual:other.name]) || _items.count != other.items.count ||
        !same_nodes(_properties, other.properties) || !same_nodes(_bindings, other.bindings)) {
        return NO;
    }
    return self.container ? !_items.count || [_items isEqual:other.items]
                          : [self.stringValue isEqual:other.stringValue];
}

- (NSUInteger)hash {
    return _kind ^ _name.hash ^ (self.container ? _items.count : self.stringValue.hash);
}

- (NSArray *)nodesForXPath:(NSString *)path error:(NSError **)error {
    SwiptermXMLNode *top = self.top;
    @synchronized(top) {
        if (!top.mirror) {
            top.mirror = [[SwiptermXMLMirror alloc] initWithRoot:top];
        }
        xmlXPathContextPtr xpath = xmlXPathNewContext(top.mirror.document);
        xpath->node = [top.mirror copyOf:self];
        SwiptermXMLNode *scope = _kind == NSXMLDocumentKind ? [(SwiptermXMLDocument *)self rootElement] : self;
        NSString *defaultURI = nil;
        for (SwiptermXMLNode *node = scope; node; node = node.parent) {
            for (SwiptermXMLNode *binding in node.bindings) {
                if (!binding.name.length) {
                    defaultURI = defaultURI ?: binding.stringValue;
                } else if (!xmlXPathNsLookup(xpath, xml_bytes(binding.name))) {
                    xmlXPathRegisterNs(xpath, xml_bytes(binding.name), xml_bytes(binding.stringValue));
                }
            }
        }
        if (defaultURI.length) {
            path = xpath_with_default_namespace(xpath, path, xml_bytes(defaultURI));
        }
        xmlXPathObjectPtr result = xmlXPathEvalExpression(xml_bytes(path), xpath);
        NSMutableArray *nodes = nil;
        if (result && result->type == XPATH_NODESET) {
            nodes = [NSMutableArray array];
            xmlNodeSetPtr set = result->nodesetval;
            for (int i = 0; set && i < set->nodeNr; i++) {
                xmlNodePtr node = set->nodeTab[i];
                if (node->type != XML_NAMESPACE_DECL && node->_private) {
                    [nodes addObject:(__bridge id)node->_private];
                }
            }
        } else if (!result && error) {
            *error = [NSError errorWithDomain:@"XQueryErrorDomain" code:3 userInfo:nil];
        }
        xmlXPathFreeObject(result);
        xmlXPathFreeContext(xpath);
        return nodes;
    }
}

- (NSString *)XMLStringWithOptions:(NSUInteger)options {
    NSMutableString *output = [NSMutableString string];
    append_node(output, self, self.level, options);
    return output;
}

- (NSString *)XMLString {
    return [self XMLStringWithOptions:0];
}

- (NSString *)description {
    return self.XMLString;
}

@end

@implementation SwiptermXMLElement

- (instancetype)init {
    return [super initWithKind:NSXMLElementKind options:0];
}

- (instancetype)initWithName:(NSString *)name URI:(NSString *)uri {
    if ((self = [self init])) {
        self.name = name;
        self.URI = uri;
    }
    return self;
}

- (instancetype)initWithName:(NSString *)name {
    return [self initWithName:name URI:nil];
}

- (instancetype)initWithName:(NSString *)name stringValue:(NSString *)value {
    if ((self = [self initWithName:name])) {
        self.stringValue = value;
    }
    return self;
}

- (instancetype)initWithXMLString:(NSString *)string error:(NSError **)error {
    SwiptermXMLDocument *doc = [[SwiptermXMLDocument alloc] initWithXMLString:string options:0 error:error];
    self = doc.rootElement;
    [self detach];
    return self;
}

@end

@implementation SwiptermXMLDTD

- (instancetype)init {
    return [super initWithKind:NSXMLDTDKind options:0];
}

- (id)copyWithZone:(NSZone *)zone {
    SwiptermXMLDTD *copy = [super copyWithZone:zone];
    copy.publicID = _publicID;
    copy.systemID = _systemID;
    return copy;
}

@end

@implementation SwiptermXMLDocument

+ (Class)replacementClassForClass:(Class)cls {
    return cls;
}

- (instancetype)init {
    return [super initWithKind:NSXMLDocumentKind options:0];
}

- (instancetype)initWithRootElement:(SwiptermXMLElement *)root {
    if ((self = [self init])) {
        [self addChild:root];
    }
    return self;
}

- (instancetype)initWithDocument:(xmlDocPtr)doc options:(NSUInteger)options {
    if ((self = [self init])) {
        _version = xml_string(doc->version);
        _characterEncoding = xml_string(doc->encoding);
        // libxml reports -2 for a declaration without a standalone attribute, which counts as set.
        _standalone = doc->standalone == 1 || doc->standalone == -2;
        self.options = options;
        if (doc->intSubset) {
            _DTD = read_dtd(doc->intSubset, self.class);
        }
        for (xmlNodePtr item = doc->children; item; item = item->next) {
            [self addChild:read_node(item, options, self.class)];
        }
    }
    return self;
}

- (instancetype)initWithData:(NSData *)data
                     options:(NSUInteger)options
                    encoding:(const char *)encoding
                       error:(NSError **)error {
    SwiptermXMLReader *reader = [SwiptermXMLReader new];
    xmlDocPtr doc = nullptr;
    if (!data.length || data.length > INT_MAX) {
        reader.code = NSXMLParserEmptyDocumentError;
        reader.message = [(data.length ? @"oversized data" : @"zero length data") mutableCopy];
    } else if (options & NSXMLDocumentTidyHTML) {
        doc = htmlReadMemory(data.bytes, (int)data.length, nullptr, encoding,
                             HTML_PARSE_NONET | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING);
    } else {
        int flags = XML_PARSE_NONET | XML_PARSE_NOENT | XML_PARSE_HUGE;
        if (!(options & NSXMLNodePreserveCDATA)) {
            flags |= XML_PARSE_NOCDATA;
        }
        if (options & NSXMLDocumentTidyXML) {
            flags |= XML_PARSE_RECOVER;
        }
        xmlParserCtxtPtr parser = xmlNewParserCtxt();
        parser->_private = (__bridge void *)reader;
        parser->sax->serror = (xmlStructuredErrorFunc)read_error;
        reader.startElement = parser->sax->startElementNs;
        parser->sax->startElementNs = read_start;
        doc = xmlCtxtReadMemory(parser, data.bytes, (int)data.length, nullptr, encoding, flags);
        if (doc && !(options & NSXMLDocumentTidyXML) && !(parser->wellFormed && parser->nsWellFormed)) {
            xmlFreeDoc(doc);
            doc = nullptr;
        }
        xmlFreeParserCtxt(parser);
    }
    if (!doc) {
        if (error) {
            *error = reader.error;
        }
        return nil;
    }
    self = [self initWithDocument:doc options:options];
    xmlFreeDoc(doc);
    return self;
}

- (instancetype)initWithData:(NSData *)data options:(NSUInteger)options error:(NSError **)error {
    return [self initWithData:data options:options encoding:nullptr error:error];
}

- (instancetype)initWithXMLString:(NSString *)string options:(NSUInteger)options error:(NSError **)error {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    if ((self = [self initWithData:data options:options encoding:"UTF-8" error:error])) {
        // What the declaration says does not matter for a string, but remains.
        NSRange declaration = [string rangeOfString:@"^\\s*<\\?xml\\s[^>]*?\\sencoding\\s*=\\s*[\"'][^\"']+"
                                            options:NSRegularExpressionSearch];
        NSString *encoding = nil;
        if (declaration.location != NSNotFound) {
            encoding = [string substringWithRange:declaration];
            NSCharacterSet *quotes = [NSCharacterSet characterSetWithCharactersInString:@"\"'"];
            encoding = [encoding componentsSeparatedByCharactersInSet:quotes].lastObject;
        }
        _characterEncoding = encoding ?: @"UTF-8";
    }
    return self;
}

- (instancetype)initWithContentsOfURL:(NSURL *)url options:(NSUInteger)options error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    if (!data) {
        return nil;
    }
    if ((self = [self initWithData:data options:options error:error])) {
        self.URI = url.absoluteString;
    }
    return self;
}

- (SwiptermXMLElement *)rootElement {
    for (SwiptermXMLNode *node in self.items) {
        if (node.kind == NSXMLElementKind) {
            return (SwiptermXMLElement *)node;
        }
    }
    return nil;
}

- (void)setRootElement:(SwiptermXMLElement *)root {
    if (root) {
        [self.rootElement detach];
        [self addChild:root];
    }
}

- (id)copyWithZone:(NSZone *)zone {
    SwiptermXMLDocument *copy = [super copyWithZone:zone];
    copy.version = _version;
    copy.characterEncoding = _characterEncoding;
    copy.standalone = _standalone;
    copy.MIMEType = _MIMEType;
    copy.documentContentKind = _documentContentKind;
    return copy;
}

- (NSData *)XMLDataWithOptions:(NSUInteger)options {
    NSString *text = [self XMLStringWithOptions:options];
    NSStringEncoding encoding = NSUTF8StringEncoding;
    CFStringEncoding named = _characterEncoding
                                 ? CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)_characterEncoding)
                                 : kCFStringEncodingInvalidId;
    if (named != kCFStringEncodingInvalidId) {
        encoding = CFStringConvertEncodingToNSStringEncoding(named);
    }
    if (![text canBeConvertedToEncoding:encoding]) {
        NSMutableString *escaped = [NSMutableString string];
        for (NSUInteger i = 0; i < text.length;) {
            NSUInteger count = CFStringIsSurrogateHighCharacter([text characterAtIndex:i]) ? 2 : 1;
            NSString *character = [text substringWithRange:NSMakeRange(i, count)];
            if ([character canBeConvertedToEncoding:encoding]) {
                [escaped appendString:character];
            } else {
                NSData *scalar = [character dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
                [escaped appendFormat:@"&#%u;", *(const uint32_t *)scalar.bytes];
            }
            i += count;
        }
        text = escaped;
    }
    return [text dataUsingEncoding:encoding allowLossyConversion:YES];
}

- (NSData *)XMLData {
    return [self XMLDataWithOptions:0];
}

- (BOOL)validateAndReturnError:(NSError **)error {
    if (!_DTD) {
        return YES;
    }
    NSData *data = [[self XMLStringWithOptions:0] dataUsingEncoding:NSUTF8StringEncoding];
    SwiptermXMLReader *reader = [SwiptermXMLReader new];
    xmlParserCtxtPtr parser = xmlNewParserCtxt();
    parser->_private = (__bridge void *)reader;
    parser->sax->serror = (xmlStructuredErrorFunc)read_error;
    xmlDocPtr doc =
        xmlCtxtReadMemory(parser, data.bytes, (int)data.length, nullptr, "UTF-8", XML_PARSE_NONET | XML_PARSE_DTDVALID);
    BOOL valid = doc && parser->valid;
    xmlFreeDoc(doc);
    xmlFreeParserCtxt(parser);
    if (!valid && error) {
        *error = reader.error;
    }
    return valid;
}

- (id)objectByApplyingXSLT:(NSData *)data
                 arguments:(NSDictionary<NSString *, NSString *> *)arguments
                     error:(NSError **)error {
    SwiptermXMLReader *reader = [SwiptermXMLReader new];
    xmlDocPtr sheet = data.length > INT_MAX ? nullptr
                                            : xmlReadMemory(data.bytes, (int)data.length, nullptr, nullptr,
                                                            XML_PARSE_NONET | XSLT_PARSE_OPTIONS);
    xsltStylesheetPtr style = sheet ? xsltParseStylesheetDoc(sheet) : nullptr;
    if (!style) {
        xmlFreeDoc(sheet);
        if (error) {
            *error = reader.error;
        }
        return nil;
    }
    const char **params = calloc(arguments.count * 2 + 1, sizeof(*params));
    NSUInteger index = 0;
    for (NSString *key in arguments) {
        params[index++] = key.UTF8String;
        params[index++] = arguments[key].UTF8String;
    }
    SwiptermXMLMirror *input = [[SwiptermXMLMirror alloc] initWithRoot:self];
    xmlDocPtr output = xsltApplyStylesheet(style, input.document, params);
    free(params);
    id result = nil;
    if (output && xmlDocGetRootElement(output)) {
        result = [[SwiptermXMLDocument alloc] initWithDocument:output options:0];
    } else if (output) {
        xmlChar *bytes = nullptr;
        int length = 0;
        if (xsltSaveResultToString(&bytes, &length, output, style) == 0) {
            result = [NSData dataWithBytes:bytes length:length];
        }
        xmlFree(bytes);
    } else if (error) {
        *error = reader.error;
    }
    xmlFreeDoc(output);
    xsltFreeStylesheet(style);
    return result;
}

- (id)objectByApplyingXSLTString:(NSString *)string arguments:(NSDictionary *)arguments error:(NSError **)error {
    return [self objectByApplyingXSLT:[string dataUsingEncoding:NSUTF8StringEncoding] arguments:arguments error:error];
}

- (id)objectByApplyingXSLTAtURL:(NSURL *)url arguments:(NSDictionary *)arguments error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    return data ? [self objectByApplyingXSLT:data arguments:arguments error:error] : nil;
}

@end
