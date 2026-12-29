#import "appkit.h"
#import "type_only.h"

@interface NSController : NSObject
@end
@interface NSSplitView : NSView
@end
@interface NSTextFieldCell : NSCell
@end
@interface NSTextView : NSView
@end

TYPE_ONLY_CLASS(OSADictionaryController, NSController)
TYPE_ONLY_CLASS(OSASplitView, NSSplitView)
TYPE_ONLY_CLASS(OSADictionaryView, OSASplitView)
TYPE_ONLY_CLASS(OSAImageTextCell, NSTextFieldCell)
TYPE_ONLY_CLASS(OSAScriptController, NSController)
TYPE_ONLY_CLASS(OSAScriptView, NSTextView)
TYPE_ONLY_CLASS(OSADefinition, NSObject)
TYPE_ONLY_CLASS(OSAClassDefinition, OSADefinition)
TYPE_ONLY_CLASS(OSASuiteDefinition, OSADefinition)
