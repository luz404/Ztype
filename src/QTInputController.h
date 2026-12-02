#import <InputMethodKit/InputMethodKit.h>

// 系统当前输入法变了（identifier 是新输入法的 ID）；切走 Ztype 后再回来时从中文开始。
FOUNDATION_EXPORT void QTInputSourceDidChange(NSString *identifier);

@interface QTInputController : IMKInputController
@end
