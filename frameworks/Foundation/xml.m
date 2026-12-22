#import "foundation.h"

#include <libxml/HTMLparser.h>
#include <libxml/parser.h>
#include <libxml/xmlsave.h>
#include <libxml/xpath.h>
#include <libxml/xpathInternals.h>
#include <libxslt/transform.h>
#include <libxslt/xsltutils.h>

// Keep node identity and ownership on the Objective-C side. Build a transient
// libxml tree for XPath and serialization so detached nodes outlive the document.
@class SwiptermXMLDocument, SwiptermXMLElement;
@interface SwiptermXMLNode : NSObject <NSCopying>
@property NSXMLNodeKind kind;
@property NSUInteger options;
@property(copy) NSString *name;
@property(copy) NSString *URI;
@property(copy) NSString *value;
@property(weak) SwiptermXMLNode *parent;
@property(strong) SwiptermXMLNode *onlyChild;
@property(strong) NSMutableArray<SwiptermXMLNode *> *items;
@property(strong) NSMutableArray<SwiptermXMLNode *> *properties;
@property(strong) NSMutableArray<SwiptermXMLNode *> *bindings;
@property(copy) NSString *stringValue;
@property(copy) NSArray *children;
@property(copy) NSArray *attributes;
@property(copy) NSArray *namespaces;
@property(readonly) NSString *localName;
@property(readonly) NSString *prefix;
- (instancetype)initWithKind:(NSXMLNodeKind)kind options:(NSUInteger)options;
- (void)addChild:(SwiptermXMLNode *)child;
- (void)addAttribute:(SwiptermXMLNode *)node;
- (void)addNamespace:(SwiptermXMLNode *)node;
- (void)detach;
@end

@interface SwiptermXMLElement : SwiptermXMLNode
- (instancetype)initWithName:(NSString *)name URI:(NSString *)uri;
- (instancetype)initWithName:(NSString *)name stringValue:(NSString *)value;
@end

@interface SwiptermXMLDocument : SwiptermXMLNode
@property(copy) NSString *version;
@property(copy) NSString *characterEncoding;
@property(copy) NSString *MIMEType;
@property NSXMLDocumentContentKind documentContentKind;
@property(getter=isStandalone) BOOL standalone;
- (instancetype)initWithRootElement:(SwiptermXMLElement *)root;
- (instancetype)initWithData:(NSData *)data options:(NSUInteger)options error:(NSError **)error;
- (SwiptermXMLElement *)rootElement;
@end

static NSString *xml_string(const xmlChar *bytes) {
    return bytes ? [NSString stringWithUTF8String:(const char *)bytes] : nil;
}

static const xmlChar *xml_bytes(NSString *string) {
    return (const xmlChar *)string.UTF8String;
}

static void xml_error(NSError **error, NSInteger code, NSString *reason) {
    if (error) {
        *error = [NSError errorWithDomain:NSXMLParserErrorDomain
                                     code:code
                                 userInfo:@{NSLocalizedDescriptionKey : reason ?: @"Invalid XML"}];
    }
}

static SwiptermXMLNode *read_node(xmlNodePtr node) {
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
    Class cls = kind == NSXMLElementKind ? SwiptermXMLElement.class : SwiptermXMLNode.class;
    SwiptermXMLNode *result = [[cls alloc] initWithKind:kind
                                                options:node->type == XML_CDATA_SECTION_NODE ? NSXMLNodeIsCDATA : 0];
    if (kind == NSXMLElementKind || kind == NSXMLAttributeKind || kind == NSXMLProcessingInstructionKind) {
        result.name = xml_string(node->name);
        if (node->ns) {
            result.URI = xml_string(node->ns->href);
            if (node->ns->prefix) {
                result.name = [NSString stringWithFormat:@"%@:%@", xml_string(node->ns->prefix), result.name];
            }
        }
    }
    if (kind != NSXMLElementKind) {
        xmlChar *content = xmlNodeGetContent(node);
        result.value = xml_string(content);
        xmlFree(content);
        return result;
    }
    for (xmlNsPtr ns = node->nsDef; ns; ns = ns->next) {
        SwiptermXMLNode *binding = [[SwiptermXMLNode alloc] initWithKind:NSXMLNamespaceKind options:0];
        binding.name = xml_string(ns->prefix) ?: @"";
        binding.value = xml_string(ns->href);
        [result addNamespace:binding];
    }
    for (xmlAttrPtr attr = node->properties; attr; attr = attr->next) {
        [result addAttribute:read_node((xmlNodePtr)attr)];
    }
    for (xmlNodePtr child = node->children; child; child = child->next) {
        SwiptermXMLNode *item = read_node(child);
        if (item) {
            [result addChild:item];
        }
    }
    return result;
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
    if (!node.URI && !node.prefix) {
        return nullptr;
    }
    const xmlChar *prefix = xml_bytes(node.prefix);
    xmlNsPtr existing = xmlSearchNs(element->doc, element, prefix);
    if (existing && (!node.URI || xmlStrEqual(existing->href, xml_bytes(node.URI)))) {
        return existing;
    }
    return node.URI ? xmlNewNs(element, xml_bytes(node.URI), prefix) : nullptr;
}

static xmlNodePtr write_node(xmlDocPtr doc, xmlNodePtr parent, SwiptermXMLNode *node, SwiptermXMLNode *target,
                             xmlNodePtr *context) {
    xmlNodePtr result = nullptr;
    switch (node.kind) {
    case NSXMLDocumentKind:
        result = (xmlNodePtr)doc;
        break;
    case NSXMLElementKind:
        result = xmlNewDocNode(doc, nullptr, xml_bytes(node.localName), nullptr);
        break;
    case NSXMLTextKind:
        result = node.options & NSXMLNodeIsCDATA
                     ? xmlNewCDataBlock(doc, xml_bytes(node.value),
                                        (int)[node.value lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
                     : xmlNewDocText(doc, xml_bytes(node.value));
        break;
    case NSXMLCommentKind:
        result = xmlNewDocComment(doc, xml_bytes(node.value));
        break;
    case NSXMLProcessingInstructionKind:
        result = xmlNewDocPI(doc, xml_bytes(node.name), xml_bytes(node.value));
        break;
    case NSXMLAttributeKind:
        result = (xmlNodePtr)xmlSetNsProp(parent, namespace_for(parent, node), xml_bytes(node.localName),
                                          xml_bytes(node.value));
        break;
    default:
        return nullptr;
    }
    if (result && node.kind != NSXMLDocumentKind && node.kind != NSXMLAttributeKind) {
        result = xmlAddChild(parent, result);
    }
    if (!result) {
        return nullptr;
    }
    result->_private = (__bridge void *)node;
    if (target == node) {
        *context = result;
    }
    if (node.kind == NSXMLElementKind) {
        for (SwiptermXMLNode *binding in node.bindings) {
            xmlNewNs(result, xml_bytes(binding.value), binding.name.length ? xml_bytes(binding.name) : nullptr);
        }
        xmlSetNs(result, namespace_for(result, node));
        for (SwiptermXMLNode *attribute in node.properties) {
            write_node(doc, result, attribute, target, context);
        }
    }
    for (SwiptermXMLNode *item in node.children) {
        write_node(doc, result, item, target, context);
    }
    return result;
}

@implementation SwiptermXMLNode

- (instancetype)initWithKind:(NSXMLNodeKind)kind options:(NSUInteger)options {
    if ((self = [super init])) {
        _kind = kind;
        _options = options;
        _properties = [NSMutableArray array];
        _bindings = [NSMutableArray array];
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
    node.value = value;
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
    SwiptermXMLElement *result = [self elementWithName:name];
    result.children = children;
    result.attributes = attributes;
    return result;
}

+ (id)documentWithRootElement:(SwiptermXMLElement *)root {
    return [[SwiptermXMLDocument alloc] initWithRootElement:root];
}

+ (id)document {
    return [self documentWithRootElement:nil];
}

+ (NSString *)localNameForName:(NSString *)name {
    return [name componentsSeparatedByString:@":"].lastObject;
}

+ (NSString *)prefixForName:(NSString *)name {
    NSRange colon = [name rangeOfString:@":"];
    return colon.location == NSNotFound ? nil : [name substringToIndex:colon.location];
}

- (NSString *)localName {
    return [SwiptermXMLNode localNameForName:_name];
}

- (NSString *)prefix {
    return [SwiptermXMLNode prefixForName:_name];
}

- (NSString *)stringValue {
    if (_kind != NSXMLElementKind && _kind != NSXMLDocumentKind) {
        return _value ?: @"";
    }
    NSMutableString *result = [NSMutableString string];
    for (SwiptermXMLNode *child in self.children) {
        if (child.kind == NSXMLElementKind || child.kind == NSXMLTextKind) {
            [result appendString:child.stringValue];
        }
    }
    return result;
}

- (void)setStringValue:(NSString *)value {
    if (_kind == NSXMLElementKind || _kind == NSXMLDocumentKind) {
        self.children = value ? @[ [SwiptermXMLNode textWithStringValue:value] ] : @[];
    } else {
        self.value = value;
    }
}

- (id)objectValue {
    return self.stringValue;
}

- (void)setObjectValue:(id)value {
    self.stringValue = [value description];
}

- (NSUInteger)childCount {
    return _onlyChild ? 1 : _items.count;
}

- (id)childAtIndex:(NSUInteger)index {
    return _onlyChild ? @[ _onlyChild ][index] : _items[index];
}

- (NSArray *)children {
    return _onlyChild ? @[ _onlyChild ] : [_items copy];
}

- (NSArray *)attributes {
    return [_properties copy];
}

- (NSArray *)namespaces {
    return [_bindings copy];
}

- (NSUInteger)index {
    NSArray *siblings = _kind == NSXMLAttributeKind   ? _parent.properties
                        : _kind == NSXMLNamespaceKind ? _parent.bindings
                                                      : _parent.items;
    return [siblings indexOfObjectIdenticalTo:self];
}

- (NSUInteger)level {
    return _parent ? _parent.level + 1 : 0;
}

- (SwiptermXMLNode *)top {
    return _parent ? _parent.top : self;
}

- (id)rootDocument {
    return self.top.kind == NSXMLDocumentKind ? self.top : nil;
}

- (id)previousSibling {
    return self.index > 0 ? _parent.items[self.index - 1] : nil;
}

- (id)nextSibling {
    return self.index + 1 < _parent.items.count ? _parent.items[self.index + 1] : nil;
}

- (void)detach {
    SwiptermXMLNode *parent = _parent;
    _parent = nil;
    if (parent.onlyChild == self) {
        parent.onlyChild = nil;
    } else if (_kind == NSXMLAttributeKind) {
        [parent.properties removeObjectIdenticalTo:self];
    } else if (_kind == NSXMLNamespaceKind) {
        [parent.bindings removeObjectIdenticalTo:self];
    } else {
        [parent.items removeObjectIdenticalTo:self];
    }
}

- (void)insertChild:(SwiptermXMLNode *)child atIndex:(NSUInteger)index {
    if (!child) {
        return;
    }
    for (SwiptermXMLNode *ancestor = self; ancestor; ancestor = ancestor.parent) {
        if (ancestor == child) {
            [NSException raise:NSInvalidArgumentException format:@"Cyclic XML tree"];
        }
    }
    if (index && child.parent == self && index == self.childCount) {
        index--;
    }
    [child detach];
    // Foundation returns nil after removing an element's sole child, but an empty
    // array once the element has held multiple children. Documents always use an array.
    if (_kind == NSXMLElementKind && !_items && !_onlyChild && index == 0) {
        _onlyChild = child;
    } else {
        if (!_items) {
            _items = _onlyChild ? [NSMutableArray arrayWithObject:_onlyChild] : [NSMutableArray array];
            _onlyChild = nil;
        }
        [_items insertObject:child atIndex:index];
    }
    child.parent = self;
}

- (void)addChild:(SwiptermXMLNode *)child {
    [self insertChild:child atIndex:self.childCount];
}

- (void)removeChildAtIndex:(NSUInteger)index {
    if (_onlyChild && index == 0) {
        [_onlyChild detach];
    } else {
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
    [attr detach];
    [self removeAttributeForName:attr.name];
    [_properties addObject:attr];
    attr.parent = self;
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
        [self addAttribute:[SwiptermXMLNode attributeWithName:name stringValue:[attributes[name] description]]];
    }
}

- (SwiptermXMLNode *)namespaceForPrefix:(NSString *)prefix {
    for (SwiptermXMLNode *ns in _bindings) {
        if ([ns.name isEqual:prefix]) {
            return ns;
        }
    }
    return nil;
}

- (void)removeNamespaceForPrefix:(NSString *)prefix {
    [[self namespaceForPrefix:prefix] detach];
}

- (void)addNamespace:(SwiptermXMLNode *)ns {
    [ns detach];
    [self removeNamespaceForPrefix:ns.name];
    [_bindings addObject:ns];
    ns.parent = self;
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
    for (SwiptermXMLNode *item in self.children) {
        if (item.kind == NSXMLElementKind && [item.name isEqual:name]) {
            [result addObject:item];
        }
    }
    return result;
}

- (NSArray *)elementsForLocalName:(NSString *)name URI:(NSString *)uri {
    NSMutableArray *result = [NSMutableArray array];
    for (SwiptermXMLNode *item in self.children) {
        if (item.kind == NSXMLElementKind && [item.localName isEqual:name] &&
            (item.URI == uri || [item.URI isEqual:uri])) {
            [result addObject:item];
        }
    }
    return result;
}

- (id)copyWithZone:(NSZone *)zone {
    SwiptermXMLNode *copy = [[[self class] allocWithZone:zone] initWithKind:_kind options:_options];
    copy.name = _name;
    copy.URI = _URI;
    copy.value = _value;
    for (SwiptermXMLNode *item in self.children) {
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

- (NSArray *)nodesForXPath:(NSString *)path error:(NSError **)error {
    xmlDocPtr doc = xmlNewDoc(BAD_CAST "1.0");
    xmlNodePtr context = nullptr;
    SwiptermXMLNode *root = self.top;
    write_node(doc, (xmlNodePtr)doc, root, self, &context);
    xmlXPathContextPtr xpath = xmlXPathNewContext(doc);
    xpath->node = context;
    SwiptermXMLNode *scope = self.kind == NSXMLDocumentKind ? [(SwiptermXMLDocument *)self rootElement] : self;
    NSString *defaultURI = nil;
    for (SwiptermXMLNode *node = scope; node; node = node.parent) {
        for (SwiptermXMLNode *binding in node.bindings) {
            if (!binding.name.length) {
                defaultURI = defaultURI ?: binding.value;
            } else if (!xmlXPathNsLookup(xpath, xml_bytes(binding.name))) {
                xmlXPathRegisterNs(xpath, xml_bytes(binding.name), xml_bytes(binding.value));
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
    } else {
        xml_error(error, XML_XPATH_EXPR_ERROR, @"XPath must select nodes");
    }
    xmlXPathFreeObject(result);
    xmlXPathFreeContext(xpath);
    xmlFreeDoc(doc);
    return nodes;
}

- (NSData *)XMLDataWithOptions:(NSUInteger)options {
    BOOL document = _kind == NSXMLDocumentKind;
    SwiptermXMLDocument *source = document ? (SwiptermXMLDocument *)self : nil;
    xmlDocPtr doc = xmlNewDoc(xml_bytes(source.version ?: @"1.0"));
    if (source.standalone) {
        doc->standalone = 1;
    }
    xmlNodePtr context = nullptr;
    write_node(doc, (xmlNodePtr)doc, self.top, self, &context);
    xmlBufferPtr buffer = xmlBufferCreate();
    int flags = options & NSXMLNodePrettyPrint ? XML_SAVE_FORMAT : 0;
    if (options & NSXMLNodeExpandEmptyElement) {
        flags |= XML_SAVE_NO_EMPTY;
    }
    xmlSaveCtxtPtr save = xmlSaveToBuffer(buffer, source.characterEncoding.UTF8String, flags);
    if (save) {
        if (document) {
            xmlSaveDoc(save, doc);
        } else if (context) {
            xmlSaveTree(save, context);
        }
        xmlSaveClose(save);
    }
    NSData *data = [NSData dataWithBytes:xmlBufferContent(buffer) length:xmlBufferLength(buffer)];
    xmlBufferFree(buffer);
    xmlFreeDoc(doc);
    return data;
}

- (NSData *)XMLData {
    return [self XMLDataWithOptions:0];
}

- (NSString *)XMLStringWithOptions:(NSUInteger)options {
    NSData *bytes = [self XMLDataWithOptions:options];
    NSStringEncoding encoding = NSUTF8StringEncoding;
    if (_kind == NSXMLDocumentKind) {
        NSString *name = ((SwiptermXMLDocument *)self).characterEncoding;
        if (name) {
            encoding = CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)name));
        }
    }
    return [[NSString alloc] initWithData:bytes encoding:encoding];
}

- (NSString *)XMLString {
    return [self XMLStringWithOptions:0];
}

- (NSString *)description {
    return self.XMLString;
}

@end

@implementation SwiptermXMLElement

- (NSString *)URI {
    NSString *uri = super.URI;
    if (uri || self.prefix) {
        return uri;
    }
    for (SwiptermXMLNode *node = self; node; node = node.parent) {
        SwiptermXMLNode *binding = [node namespaceForPrefix:@""];
        if (binding) {
            return binding.value.length ? binding.value : nil;
        }
    }
    return nil;
}

- (instancetype)initWithName:(NSString *)name URI:(NSString *)uri {
    if ((self = [super initWithKind:NSXMLElementKind])) {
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
    SwiptermXMLDocument *doc = [[SwiptermXMLDocument alloc] initWithData:[string dataUsingEncoding:NSUTF8StringEncoding]
                                                                 options:0
                                                                   error:error];
    self = doc.rootElement;
    [self detach];
    return self;
}

@end

@implementation SwiptermXMLDocument

- (instancetype)initWithRootElement:(SwiptermXMLElement *)root {
    if ((self = [super initWithKind:NSXMLDocumentKind])) {
        _version = @"1.0";
        if (root) {
            [self addChild:root];
        }
    }
    return self;
}

- (instancetype)init {
    return [self initWithRootElement:nil];
}

- (instancetype)initWithDocument:(xmlDocPtr)doc options:(NSUInteger)options {
    if ((self = [self init])) {
        _version = xml_string(doc->version) ?: @"1.0";
        _characterEncoding = xml_string(doc->encoding);
        _standalone = doc->standalone == 1;
        self.options = options;
        for (xmlNodePtr item = doc->children; item; item = item->next) {
            SwiptermXMLNode *child = read_node(item);
            if (child) {
                [self addChild:child];
            }
        }
    }
    return self;
}

- (instancetype)initWithData:(NSData *)data options:(NSUInteger)options error:(NSError **)error {
    if (!data.length || data.length > INT_MAX) {
        xml_error(error, XML_ERR_DOCUMENT_EMPTY, @"Missing or oversized XML document");
        return nil;
    }
    int flags = XML_PARSE_NONET | XML_PARSE_NOERROR | XML_PARSE_NOWARNING;
    if (!(options & NSXMLNodePreserveWhitespace)) {
        flags |= XML_PARSE_NOBLANKS;
    }
    if (!(options & NSXMLNodePreserveCDATA)) {
        flags |= XML_PARSE_NOCDATA;
    }
    if (options & NSXMLDocumentTidyXML) {
        flags |= XML_PARSE_RECOVER;
    }
    xmlDocPtr doc = options & NSXMLDocumentTidyHTML
                        ? htmlReadMemory(data.bytes, (int)data.length, nullptr, nullptr,
                                         HTML_PARSE_NONET | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING)
                        : xmlReadMemory(data.bytes, (int)data.length, nullptr, nullptr, flags);
    if (!doc) {
        const xmlError *failure = xmlGetLastError();
        xml_error(error, failure ? failure->code : XML_ERR_INTERNAL_ERROR,
                  failure && failure->message ? [NSString stringWithUTF8String:failure->message] : nil);
        return nil;
    }
    self = [self initWithDocument:doc options:options];
    xmlFreeDoc(doc);
    return self;
}

- (id)objectByApplyingXSLTString:(NSString *)string
                       arguments:(NSDictionary<NSString *, NSString *> *)arguments
                           error:(NSError **)error {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > INT_MAX) {
        return nil;
    }
    xmlDocPtr sheet = xmlReadMemory(data.bytes, (int)data.length, nullptr, "UTF-8", XML_PARSE_NONET);
    if (!sheet) {
        return nil;
    }
    xsltStylesheetPtr style = xsltParseStylesheetDoc(sheet);
    if (!style) {
        xmlFreeDoc(sheet);
        return nil;
    }
    const char **params = calloc(arguments.count * 2 + 1, sizeof(*params));
    NSUInteger index = 0;
    for (NSString *key in arguments) {
        params[index++] = key.UTF8String;
        params[index++] = arguments[key].UTF8String;
    }
    xmlDocPtr input = xmlNewDoc(xml_bytes(self.version ?: @"1.0"));
    write_node(input, (xmlNodePtr)input, self, nil, nullptr);
    xmlDocPtr output = xsltApplyStylesheet(style, input, params);
    free(params);
    id result = nil;
    if (output) {
        if (xmlDocGetRootElement(output)) {
            result = [[SwiptermXMLDocument alloc] initWithDocument:output options:0];
        } else {
            xmlChar *bytes = nullptr;
            int length = 0;
            if (xsltSaveResultToString(&bytes, &length, output, style) == 0) {
                result = [NSData dataWithBytes:bytes length:length];
            }
            xmlFree(bytes);
        }
        xmlFreeDoc(output);
    }
    xmlFreeDoc(input);
    xsltFreeStylesheet(style);
    return result;
}

- (instancetype)initWithXMLString:(NSString *)string options:(NSUInteger)options error:(NSError **)error {
    return [self initWithData:[string dataUsingEncoding:NSUTF8StringEncoding] options:options error:error];
}

- (instancetype)initWithContentsOfURL:(NSURL *)url options:(NSUInteger)options error:(NSError **)error {
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:error];
    return data ? [self initWithData:data options:options error:error] : nil;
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
    if (!root) {
        return;
    }
    SwiptermXMLElement *current = self.rootElement;
    if (current) {
        [self replaceChildAtIndex:current.index withNode:root];
    } else {
        [self addChild:root];
    }
}

@end
