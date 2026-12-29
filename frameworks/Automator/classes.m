#import "appkit.h"
#import "type_only.h"

@interface NSBox : NSView
@end
@interface NSController : NSObject
@end
@interface NSPopUpButton : NSControl
@end
@interface NSPopUpButtonCell : NSCell
@end
@interface NSTokenField : NSControl
@end
@interface NSTokenFieldCell : NSCell
@end

TYPE_ONLY_CLASS(AMGroupBox, NSBox)
TYPE_ONLY_CLASS(_AMVariablePopUpButton, NSPopUpButton)
TYPE_ONLY_CLASS(AMPathPopUpButton, _AMVariablePopUpButton)
TYPE_ONLY_CLASS(AMPopUpButton, NSPopUpButton)
TYPE_ONLY_CLASS(AMTokenField, NSTokenField)
TYPE_ONLY_CLASS(AMTokenFieldCell, NSTokenFieldCell)
TYPE_ONLY_CLASS(AMWorkflowController, NSController)
TYPE_ONLY_CLASS(AMWorkflowView, NSView)
TYPE_ONLY_CLASS(_AMVariablePopUpButtonCell, NSPopUpButtonCell)
