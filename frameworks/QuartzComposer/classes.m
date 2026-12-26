#import "appkit.h"
#import "type_only.h"

@interface NSController : NSObject
@end

TYPE_ONLY_CLASS(GFGraphBrowserView, NSView)
TYPE_ONLY_CLASS(GFGraphEditorView, NSView)
TYPE_ONLY_CLASS(QCCompositionParameterView, NSView)
TYPE_ONLY_CLASS(QCCompositionPickerView, NSView)
TYPE_ONLY_CLASS(QCPatchBrowserView, GFGraphBrowserView)
TYPE_ONLY_CLASS(QCPatchController, NSController)
TYPE_ONLY_CLASS(QCPatchEditorView, GFGraphEditorView)
TYPE_ONLY_CLASS(QCPatchParametersView, NSView)
TYPE_ONLY_CLASS(QCView, NSView)
