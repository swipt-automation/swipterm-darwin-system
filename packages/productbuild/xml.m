#import "xml.h"

@implementation XMLElement {
    NSString *_name;
    NSMutableString *_attributes;
}

+ (instancetype)named:(NSString *)name {
    XMLElement *element = [self new];
    element->_name = name;
    element->_attributes = [NSMutableString string];
    element->_children = [NSMutableArray array];
    return element;
}

static NSString *escape(NSString *text) {
    text = [text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    text = [text stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    return [text stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
}

- (void)set:(NSString *)attribute to:(id)value {
    if (value) {
        NSString *text = [escape([value description]) stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
        [_attributes appendFormat:@" %@=\"%@\"", attribute, text];
    }
}

- (void)setAttributes:(NSDictionary *)attributes {
    for (NSString *attribute in attributes) {
        [self set:attribute to:attributes[attribute]];
    }
}

- (XMLElement *)add:(NSString *)name {
    XMLElement *child = [XMLElement named:name];
    [_children addObject:child];
    return child;
}

- (void)appendTo:(NSMutableString *)document indentation:(NSString *)indentation {
    [document appendFormat:@"%@<%@%@", indentation, _name, _attributes];
    if (_text) {
        [document appendFormat:@">%@</%@>", escape(_text), _name];
    } else if (_source) {
        NSString *source = [_source stringByReplacingOccurrencesOfString:@"]]>" withString:@"]]]]><![CDATA[>"];
        [document appendFormat:@"><![CDATA[%@]]></%@>", source, _name];
    } else if (_children.count) {
        [document appendString:@">"];
        for (XMLElement *child in _children) {
            [child appendTo:document indentation:[indentation stringByAppendingString:@"    "]];
        }
        [document appendFormat:@"%@</%@>", indentation, _name];
    } else {
        [document appendString:@"/>"];
    }
}

- (NSData *)document {
    NSMutableString *document = [@"<?xml version=\"1.0\" encoding=\"utf-8\"?>" mutableCopy];
    [self appendTo:document indentation:@"\n"];
    return [document dataUsingEncoding:NSUTF8StringEncoding];
}

@end
