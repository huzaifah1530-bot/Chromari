// BEProbe: checks, on a real device, whether the pieces the unentitled Blink
// build relies on work without BrowserEngineKit or JIT entitlements.
//
// Sections:
//   Environment    iOS version, memory limit, code-signing flags (debugger?)
//   Address space  how much virtual memory V8/PartitionAlloc could reserve
//   JIT            whether executable memory can be created and run
//   Display        IOSurface -> CALayer.contents (the unentitled display path)
//   BrowserEngine  BELayerHierarchy / hosting view / BETextInteraction
//   Text input     tap the boxes and type: BETextInput vs plain UIKeyInput

#import <BrowserEngineKit/BrowserEngineKit.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <libkern/OSByteOrder.h>
#import <libkern/OSCacheControl.h>
#import <mach/mach.h>
#import <mach/mach_error.h>
#import <objc/runtime.h>
#import <os/proc.h>
#import <sys/mman.h>
#import <sys/utsname.h>

#include <errno.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

// Private but exported by libsystem; used only to read our own flags.
extern int csops(pid_t pid, unsigned int ops, void* useraddr, size_t usersize);
#define PROBE_CS_OPS_STATUS 0
#define PROBE_CS_OPS_ENTITLEMENTS_BLOB 7
#define PROBE_CS_GET_TASK_ALLOW 0x00000004
#define PROBE_CS_DEBUGGED 0x10000000

@interface ProbeViewController : UIViewController
- (void)refreshLog;
@end

static NSMutableString* gReport;
static __weak ProbeViewController* gController;

static void ProbeLog(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
static void ProbeLog(NSString* format, ...) {
  va_list args;
  va_start(args, format);
  NSString* line = [[NSString alloc] initWithFormat:format arguments:args];
  va_end(args);
  NSLog(@"[BEProbe] %@", line);
  void (^append)(void) = ^{
    [gReport appendFormat:@"%@\n", line];
    [gController refreshLog];
  };
  if (NSThread.isMainThread) {
    append();
  } else {
    dispatch_async(dispatch_get_main_queue(), append);
  }
}

#pragma mark - Environment

static void RunEnvironment(void) {
  ProbeLog(@"== Environment ==");
  struct utsname info;
  uname(&info);
  ProbeLog(@"device %s, iOS %@", info.machine,
           UIDevice.currentDevice.systemVersion);
  ProbeLog(@"physical RAM %.1f GB, available to this app now %.0f MB",
           NSProcessInfo.processInfo.physicalMemory / 1073741824.0,
           os_proc_available_memory() / 1048576.0);
  uint32_t flags = 0;
  if (csops(getpid(), PROBE_CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
    ProbeLog(@"code-sign flags 0x%08x: get-task-allow=%@, debugger attached=%@",
             flags, (flags & PROBE_CS_GET_TASK_ALLOW) ? @"yes" : @"no",
             (flags & PROBE_CS_DEBUGGED) ? @"YES (JIT may work)" : @"no");
  } else {
    ProbeLog(@"csops failed: %s", strerror(errno));
  }
}

// Reads the entitlements the kernel actually sees for this process (after any
// re-signing by the sideloading tool).
static void RunEntitlements(void) {
  ProbeLog(@"\n== Granted entitlements ==");
  // A too-small buffer returns the blob header, which holds the total length.
  uint8_t header[8] = {0};
  csops(getpid(), PROBE_CS_OPS_ENTITLEMENTS_BLOB, header, sizeof(header));
  uint32_t length_be = 0;
  memcpy(&length_be, header + 4, sizeof(length_be));
  uint32_t length = OSSwapBigToHostInt32(length_be);
  if (length <= 8 || length > (1u << 20)) {
    ProbeLog(@"no entitlements blob (length %u)", length);
    return;
  }
  NSMutableData* blob = [NSMutableData dataWithLength:length];
  if (csops(getpid(), PROBE_CS_OPS_ENTITLEMENTS_BLOB, blob.mutableBytes,
            length) != 0) {
    ProbeLog(@"reading entitlements failed: %s", strerror(errno));
    return;
  }
  NSData* xml = [blob subdataWithRange:NSMakeRange(8, length - 8)];
  NSError* error = nil;
  id parsed = [NSPropertyListSerialization propertyListWithData:xml
                                                        options:0
                                                         format:NULL
                                                          error:&error];
  if (![parsed isKindOfClass:[NSDictionary class]]) {
    ProbeLog(@"could not parse entitlements: %@", error.localizedDescription);
    return;
  }
  NSDictionary* entitlements = parsed;
  for (NSString* key in
       [entitlements.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    ProbeLog(@"  %@ = %@", key, entitlements[key]);
  }
  for (NSString* key in @[
         @"com.apple.developer.kernel.extended-virtual-addressing",
         @"com.apple.developer.kernel.increased-memory-limit"
       ]) {
    ProbeLog(@"%@: %@", key,
             [entitlements[key] boolValue] ? @"GRANTED" : @"missing");
  }
}

#pragma mark - Address space

static void RunAddressSpace(void) {
  ProbeLog(@"\n== Address space (V8 and PartitionAlloc reserve big ranges) ==");
  const uint64_t kGB = 1ull << 30;
  const uint64_t sizes[] = {1, 4, 8, 16, 32, 64};
  for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
    void* p = mmap(NULL, sizes[i] * kGB, PROT_NONE, MAP_PRIVATE | MAP_ANON,
                   -1, 0);
    if (p == MAP_FAILED) {
      ProbeLog(@"reserve %llu GB in one block: FAIL (%s)", sizes[i],
               strerror(errno));
    } else {
      ProbeLog(@"reserve %llu GB in one block: ok", sizes[i]);
      munmap(p, sizes[i] * kGB);
    }
  }
  void* chunks[64];
  int count = 0;
  for (; count < 64; ++count) {
    void* p = mmap(NULL, 4 * kGB, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) {
      break;
    }
    chunks[count] = p;
  }
  ProbeLog(@"total reservable at once (4 GB chunks): %d GB%@", count * 4,
           count == 64 ? @"+" : @"");
  for (int i = 0; i < count; ++i) {
    munmap(chunks[i], 4 * kGB);
  }
}

#pragma mark - JIT

static const size_t kJitSize = 16384;
static void* gJitRWX;
static void* gJitRW;
static void* gJitRX;
static NSString* const kJitPendingKey = @"BEProbeJitPending";

static void RunJIT(void) {
  ProbeLog(@"\n== JIT memory (V8 runs --jitless if nothing here works) ==");

  void* rwx = mmap(NULL, kJitSize, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
  if (rwx == MAP_FAILED) {
    ProbeLog(@"mmap RWX + MAP_JIT: FAIL (%s)", strerror(errno));
  } else {
    ProbeLog(@"mmap RWX + MAP_JIT: ok");
    gJitRWX = rwx;
  }

  void* plain = mmap(NULL, kJitSize, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANON, -1, 0);
  if (plain != MAP_FAILED) {
    if (mprotect(plain, kJitSize, PROT_READ | PROT_EXEC) == 0) {
      ProbeLog(@"mprotect anonymous RW -> RX: ok (running it may still fail)");
    } else {
      ProbeLog(@"mprotect anonymous RW -> RX: FAIL (%s)", strerror(errno));
    }
    munmap(plain, kJitSize);
  }

  void* rw = mmap(NULL, kJitSize, PROT_READ | PROT_WRITE,
                  MAP_PRIVATE | MAP_ANON, -1, 0);
  if (rw == MAP_FAILED) {
    ProbeLog(@"dual mapping: mmap RW FAIL (%s)", strerror(errno));
  } else {
    vm_address_t rx = 0;
    vm_prot_t cur = 0;
    vm_prot_t max = 0;
    kern_return_t kr =
        vm_remap(mach_task_self(), &rx, kJitSize, 0, VM_FLAGS_ANYWHERE,
                 mach_task_self(), (vm_address_t)rw, FALSE, &cur, &max,
                 VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
      ProbeLog(@"dual mapping: vm_remap FAIL (%s)", mach_error_string(kr));
      munmap(rw, kJitSize);
    } else if (mprotect((void*)rx, kJitSize, PROT_READ | PROT_EXEC) != 0) {
      ProbeLog(@"dual mapping: mprotect alias -> RX FAIL (%s)",
               strerror(errno));
      munmap(rw, kJitSize);
      vm_deallocate(mach_task_self(), rx, kJitSize);
    } else {
      ProbeLog(@"dual mapping (RW alias + RX alias via vm_remap): ok");
      gJitRW = rw;
      gJitRX = (void*)rx;
    }
  }
  ProbeLog(@"Tap 'Exec JIT' to try running generated code. If the app "
           @"crashes, reopen it and it will report that.");
}

static void ReportPreviousJitCrash(void) {
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  NSString* pending = [defaults stringForKey:kJitPendingKey];
  if (pending) {
    ProbeLog(@"!! Last 'Exec JIT' (%@) crashed the app: running generated "
             @"code is NOT allowed in this setup.",
             pending);
    [defaults removeObjectForKey:kJitPendingKey];
  }
}

static void ExecuteJIT(void) {
  // arm64: mov w0, #42 ; ret
  static const uint32_t kCode[] = {0x52800540, 0xD65F03C0};
  void* write_ptr = NULL;
  void* exec_ptr = NULL;
  NSString* method = nil;
  if (gJitRW && gJitRX) {
    write_ptr = gJitRW;
    exec_ptr = gJitRX;
    method = @"dual mapping";
  } else if (gJitRWX) {
    write_ptr = exec_ptr = gJitRWX;
    method = @"RWX MAP_JIT";
  }
  if (!method) {
    ProbeLog(@"Exec JIT: no executable mapping was created, nothing to run.");
    return;
  }
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  [defaults setObject:method forKey:kJitPendingKey];
  [defaults synchronize];

  memcpy(write_ptr, kCode, sizeof(kCode));
  sys_icache_invalidate(exec_ptr, sizeof(kCode));
  int (*fn)(void) = (int (*)(void))exec_ptr;
  int result = fn();

  [defaults removeObjectForKey:kJitPendingKey];
  [defaults synchronize];
  ProbeLog(@"Exec JIT via %@: returned %d -> %@", method, result,
           result == 42 ? @"JIT WORKS" : @"unexpected result");
}

#pragma mark - Display (IOSurface)

static void RunDisplay(UIView* host) {
  ProbeLog(@"\n== Display path (IOSurface as CALayer contents) ==");
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  ProbeLog(@"Metal device: %@", device ? device.name : @"NONE");

  const int kSize = 256;
  NSDictionary* props = @{
    (__bridge NSString*)kIOSurfaceWidth : @(kSize),
    (__bridge NSString*)kIOSurfaceHeight : @(kSize),
    (__bridge NSString*)kIOSurfaceBytesPerElement : @4,
    (__bridge NSString*)kIOSurfacePixelFormat : @(0x42475241),  // 'BGRA'
  };
  IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
  if (!surface) {
    ProbeLog(@"IOSurfaceCreate: FAIL");
    return;
  }
  IOSurfaceLock(surface, 0, NULL);
  uint8_t* base = (uint8_t*)IOSurfaceGetBaseAddress(surface);
  size_t row_bytes = IOSurfaceGetBytesPerRow(surface);
  for (int y = 0; y < kSize; ++y) {
    uint8_t* row = base + y * row_bytes;
    for (int x = 0; x < kSize; ++x) {
      row[x * 4 + 0] = (uint8_t)x;          // B
      row[x * 4 + 1] = (uint8_t)y;          // G
      row[x * 4 + 2] = (uint8_t)(255 - x);  // R
      row[x * 4 + 3] = 255;                 // A
    }
  }
  IOSurfaceUnlock(surface, 0, NULL);
  ProbeLog(@"IOSurfaceCreate + write pixels: ok (id %u)",
           IOSurfaceGetID(surface));

  // Chromium passes the surface as a mach port even in-process.
  IOSurfaceRef shown = surface;
  mach_port_t port = IOSurfaceCreateMachPort(surface);
  IOSurfaceRef looked_up = IOSurfaceLookupFromMachPort(port);
  mach_port_deallocate(mach_task_self(), port);
  if (looked_up && IOSurfaceGetID(looked_up) == IOSurfaceGetID(surface)) {
    ProbeLog(@"IOSurface mach port round trip: ok");
    shown = looked_up;
  } else {
    ProbeLog(@"IOSurface mach port round trip: FAIL");
  }

  CALayer* layer = [CALayer layer];
  layer.frame = host.bounds;
  layer.contentsGravity = kCAGravityResizeAspect;
  layer.contents = (__bridge id)shown;
  [host.layer addSublayer:layer];
  ProbeLog(@"-> Look at the square bottom-left. A red/blue/green gradient "
           @"means the display path works.");

  if (looked_up) {
    CFRelease(looked_up);
  }
  CFRelease(surface);
}

#pragma mark - BrowserEngineKit

// Set when the BETextInput box is created (before the first report run).
static NSString* gTextInteractionStatus = @"not created";

static void RunBrowserEngineKit(void) {
  ProbeLog(@"\n== BrowserEngineKit without entitlements ==");
  if (@available(iOS 17.4, *)) {
    for (NSString* name in @[
           @"BELayerHierarchy", @"BELayerHierarchyHostingView",
           @"BETextInteraction", @"BEWebContentProcess"
         ]) {
      ProbeLog(@"class %@: %@", name,
               NSClassFromString(name) ? @"present" : @"MISSING");
    }

    @try {
      NSError* error = nil;
      BELayerHierarchy* hierarchy =
          [BELayerHierarchy layerHierarchyWithError:&error];
      if (hierarchy) {
        hierarchy.layer = [CALayer layer];
        xpc_object_t rep = [hierarchy.handle createXPCRepresentation];
        ProbeLog(@"BELayerHierarchy create: ok, XPC handle %@",
                 rep ? @"ok" : @"nil");
        [hierarchy invalidate];
      } else {
        ProbeLog(@"BELayerHierarchy create: FAIL (%@)",
                 error.localizedDescription ?: @"no error");
      }
    } @catch (NSException* e) {
      ProbeLog(@"BELayerHierarchy create: EXCEPTION %@: %@", e.name, e.reason);
    }

    @try {
      BELayerHierarchyHostingView* hosting =
          [[BELayerHierarchyHostingView alloc] init];
      ProbeLog(@"BELayerHierarchyHostingView init: %@",
               hosting ? @"ok" : @"nil");
    } @catch (NSException* e) {
      ProbeLog(@"BELayerHierarchyHostingView init: EXCEPTION %@: %@", e.name,
               e.reason);
    }
    ProbeLog(@"BETextInteraction init + addInteraction: %@",
             gTextInteractionStatus);
  } else {
    ProbeLog(@"BrowserEngineKit needs iOS 17.4+, skipped.");
  }
}

#pragma mark - Text positions

@interface ProbePosition : UITextPosition
@property(nonatomic) NSInteger offset;
+ (instancetype)at:(NSInteger)offset;
@end

@implementation ProbePosition
+ (instancetype)at:(NSInteger)offset {
  ProbePosition* p = [[ProbePosition alloc] init];
  p.offset = offset;
  return p;
}
@end

@interface ProbeRange : UITextRange
@property(nonatomic) ProbePosition* from;
@property(nonatomic) ProbePosition* to;
@end

@implementation ProbeRange
- (UITextPosition*)start {
  return self.from;
}
- (UITextPosition*)end {
  return self.to;
}
- (BOOL)isEmpty {
  return self.from.offset == self.to.offset;
}
@end

static ProbeRange* MakeRange(NSInteger from, NSInteger to) {
  ProbeRange* r = [[ProbeRange alloc] init];
  r.from = [ProbePosition at:from];
  r.to = [ProbePosition at:to];
  return r;
}

#pragma mark - Plain UIKeyInput box (fallback if BETextInput fails)

@interface ProbeKeyInputView : UIView <UIKeyInput>
@property(nonatomic) UILabel* label;
@property(nonatomic) NSMutableString* text;
@end

@implementation ProbeKeyInputView
- (instancetype)initWithFrame:(CGRect)frame {
  if ((self = [super initWithFrame:frame])) {
    _text = [NSMutableString string];
    _label = [[UILabel alloc] init];
    _label.text = @"Tap & type (UIKeyInput)";
    _label.numberOfLines = 0;
    _label.font = [UIFont systemFontOfSize:12];
    [self addSubview:_label];
    self.layer.borderWidth = 1;
    self.layer.borderColor = UIColor.systemGrayColor.CGColor;
  }
  return self;
}
- (void)layoutSubviews {
  [super layoutSubviews];
  self.label.frame = CGRectInset(self.bounds, 6, 6);
}
- (BOOL)canBecomeFirstResponder {
  return YES;
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  ProbeLog(@"UIKeyInput box: becomeFirstResponder -> %@",
           [self becomeFirstResponder] ? @"yes" : @"NO");
}
- (BOOL)hasText {
  return self.text.length > 0;
}
- (void)insertText:(NSString*)text {
  [self.text appendString:text];
  self.label.text = self.text;
  ProbeLog(@"UIKeyInput insertText: \"%@\" -> plain text input works", text);
}
- (void)deleteBackward {
  if (self.text.length) {
    [self.text deleteCharactersInRange:NSMakeRange(self.text.length - 1, 1)];
  }
  self.label.text = self.text;
}
@end

#pragma mark - BETextInput box (what Chromium's web view uses)

static const char* TypesInProtocol(Protocol* protocol, SEL selector) {
  for (int required = 1; required >= 0; --required) {
    for (int instance = 1; instance >= 0; --instance) {
      struct objc_method_description d =
          protocol_getMethodDescription(protocol, selector, required, instance);
      if (d.types) {
        return d.types;
      }
    }
  }
  unsigned int count = 0;
  Protocol* __unsafe_unretained* list =
      protocol_copyProtocolList(protocol, &count);
  const char* found = NULL;
  for (unsigned int i = 0; i < count && !found; ++i) {
    found = TypesInProtocol(list[i], selector);
  }
  free(list);
  return found;
}

// Same property set as Chromium's IOSExtendedTextInputTraits.
API_AVAILABLE(ios(17.4))
@interface ProbeTextInputTraits : NSObject <BEExtendedTextInputTraits>
@property(nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property(nonatomic) UITextAutocorrectionType autocorrectionType;
@property(nonatomic) UITextSpellCheckingType spellCheckingType;
@property(nonatomic) UITextSmartQuotesType smartQuotesType;
@property(nonatomic) UITextSmartDashesType smartDashesType;
@property(nonatomic) UITextInlinePredictionType inlinePredictionType;
@property(nonatomic) UIKeyboardType keyboardType;
@property(nonatomic) UIKeyboardAppearance keyboardAppearance;
@property(nonatomic) UIReturnKeyType returnKeyType;
@property(nonatomic, getter=isSecureTextEntry) BOOL secureTextEntry;
@property(nonatomic, getter=isSingleLineDocument) BOOL singleLineDocument;
@property(nonatomic, getter=isTypingAdaptationEnabled)
    BOOL typingAdaptationEnabled;
@property(nonatomic, copy) UITextContentType textContentType;
@property(nonatomic, copy) UITextInputPasswordRules* passwordRules;
@property(nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@property(nonatomic) BOOL enablesReturnKeyAutomatically;
@property(nonatomic, strong) UIColor* insertionPointColor;
@property(nonatomic, strong) UIColor* selectionHandleColor;
@property(nonatomic, strong) UIColor* selectionHighlightColor;
@end

API_AVAILABLE(ios(17.4))
@implementation ProbeTextInputTraits
@end

// Declared like Chromium's RenderWidgetUIView: <BETextInput, UITextInput>.
API_AVAILABLE(ios(17.4))
@interface ProbeBETextView : UIView <BETextInput, UITextInput>
@end

API_AVAILABLE(ios(17.4))
@implementation ProbeBETextView {
  BETextInteraction* _interaction;
  UILabel* _label;
  NSMutableString* _text;
  __weak id<BETextInputDelegate> _asyncInputDelegate;
  __weak id<UITextInputDelegate> _inputDelegate;
  UITextInputStringTokenizer* _tokenizer;
  NSDictionary* _markedTextStyle;
  ProbeTextInputTraits* _traits;
}

- (instancetype)initWithFrame:(CGRect)frame {
  if ((self = [super initWithFrame:frame])) {
    _text = [NSMutableString string];
    _label = [[UILabel alloc] init];
    _label.text = @"Tap & type (BETextInput)";
    _label.numberOfLines = 0;
    _label.font = [UIFont systemFontOfSize:12];
    [self addSubview:_label];
    self.layer.borderWidth = 1;
    self.layer.borderColor = UIColor.systemBlueColor.CGColor;
    @try {
      _interaction = [[BETextInteraction alloc] init];
      [self addInteraction:_interaction];
      gTextInteractionStatus = _interaction ? @"ok" : @"nil";
    } @catch (NSException* e) {
      gTextInteractionStatus =
          [NSString stringWithFormat:@"EXCEPTION %@: %@", e.name, e.reason];
    }
  }
  return self;
}

- (void)layoutSubviews {
  [super layoutSubviews];
  _label.frame = CGRectInset(self.bounds, 6, 6);
}

- (BOOL)canBecomeFirstResponder {
  return YES;
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  ProbeLog(@"BETextInput box: becomeFirstResponder -> %@",
           [self becomeFirstResponder] ? @"yes" : @"NO");
}

// Anything the keyboard system calls that isn't implemented below is logged
// instead of crashing, so the report shows which calls arrive.
- (NSMethodSignature*)methodSignatureForSelector:(SEL)selector {
  NSMethodSignature* signature = [super methodSignatureForSelector:selector];
  if (signature) {
    return signature;
  }
  const char* types = TypesInProtocol(@protocol(BETextInput), selector);
  if (!types) {
    types = TypesInProtocol(@protocol(UITextInput), selector);
  }
  return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
}

- (void)forwardInvocation:(NSInvocation*)invocation {
  ProbeLog(@"BETextInput: unimplemented -%@ called (ignored)",
           NSStringFromSelector(invocation.selector));
  NSUInteger length = invocation.methodSignature.methodReturnLength;
  if (length) {
    void* zero = calloc(1, length);
    [invocation setReturnValue:zero];
    free(zero);
  }
}

// BETextInput
- (id<BETextInputDelegate>)asyncInputDelegate {
  return _asyncInputDelegate;
}
- (void)setAsyncInputDelegate:(id<BETextInputDelegate>)delegate {
  _asyncInputDelegate = delegate;
  ProbeLog(@"BETextInput: system set asyncInputDelegate (%@)",
           delegate ? @"non-nil" : @"nil");
}
- (BETextInteraction*)textInteraction {
  return _interaction;
}
- (BOOL)isEditable {
  return YES;
}
- (UIView*)textInputView {
  return self;
}
- (UIView*)unscaledView {
  return self;
}
- (CGRect)unobscuredContentRect {
  return self.bounds;
}
- (CGRect)selectionClipRect {
  return self.bounds;
}
- (CGRect)textFirstRect {
  return CGRectMake(6, 6, 1, 16);
}
- (CGRect)textLastRect {
  return CGRectMake(6, 6, 1, 16);
}
- (BOOL)automaticallyPresentEditMenu {
  return NO;
}
- (BOOL)isSelectionAtDocumentStart {
  return _text.length == 0;
}
- (NSString*)selectedText {
  return @"";
}
- (NSString*)markedText {
  return @"";
}
- (NSAttributedString*)attributedMarkedText {
  return [[NSAttributedString alloc] init];
}
- (BOOL)hasMarkedText {
  return NO;
}
- (void)handleKeyEntry:(BEKeyEntry*)entry
    withCompletionHandler:
        (void (^)(BEKeyEntry* theEvent, BOOL wasHandled))completionHandler {
  ProbeLog(@"BETextInput handleKeyEntry: \"%@\" (hardware key path works)",
           entry.key.characters);
  completionHandler(entry, NO);
}
- (void)shiftKeyStateChangedFromState:(BEKeyModifierFlags)oldState
                              toState:(BEKeyModifierFlags)newState {
}

// These four were called in the BEProbe 2 run. The two context requests take
// completion handlers that must be called, or the keyboard waits forever.
// Each one answers the way Chromium's RenderWidgetUIView does.
- (id<BEExtendedTextInputTraits>)extendedTextInputTraits {
  if (!_traits) {
    _traits = [[ProbeTextInputTraits alloc] init];
    _traits.keyboardType = UIKeyboardTypeDefault;
    _traits.returnKeyType = UIReturnKeyDefault;
    _traits.autocorrectionType = UITextAutocorrectionTypeDefault;
    _traits.insertionPointColor = UIColor.systemBlueColor;
  }
  return _traits;
}
- (void)requestTextContextForAutocorrectionWithCompletionHandler:
    (void (^)(BETextDocumentContext* context))completionHandler {
  ProbeLog(@"BETextInput: requestTextContextForAutocorrection -> nil");
  completionHandler(nil);
}
- (void)requestDocumentContext:(BETextDocumentRequest*)request
             completionHandler:
                 (void (^)(BETextDocumentContext*))completionHandler {
  ProbeLog(@"BETextInput: requestDocumentContext -> nil");
  completionHandler(nil);
}
- (BOOL)textInteractionGesture:(BEGestureType)gestureType
            shouldBeginAtPoint:(CGPoint)point {
  return NO;
}

// UIKeyInput
- (BOOL)hasText {
  return _text.length > 0;
}
- (void)insertText:(NSString*)text {
  [_text appendString:text];
  _label.text = _text;
  ProbeLog(@"BETextInput insertText: \"%@\" -> BE text input WORKS", text);
}
- (void)deleteBackward {
  if (_text.length) {
    [_text deleteCharactersInRange:NSMakeRange(_text.length - 1, 1)];
  }
  _label.text = _text;
}

// UITextInput (minimal: a caret at the end, no selection)
- (id<UITextInputDelegate>)inputDelegate {
  return _inputDelegate;
}
- (void)setInputDelegate:(id<UITextInputDelegate>)inputDelegate {
  _inputDelegate = inputDelegate;
}
- (id<UITextInputTokenizer>)tokenizer {
  if (!_tokenizer) {
    _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
  }
  return _tokenizer;
}
- (NSDictionary*)markedTextStyle {
  return _markedTextStyle;
}
- (void)setMarkedTextStyle:(NSDictionary*)markedTextStyle {
  _markedTextStyle = markedTextStyle;
}
- (UITextRange*)selectedTextRange {
  return MakeRange(_text.length, _text.length);
}
- (void)setSelectedTextRange:(UITextRange*)range {
}
- (UITextRange*)markedTextRange {
  return nil;
}
- (UITextPosition*)beginningOfDocument {
  return [ProbePosition at:0];
}
- (UITextPosition*)endOfDocument {
  return [ProbePosition at:_text.length];
}
- (NSString*)textInRange:(UITextRange*)range {
  NSInteger from = ((ProbePosition*)range.start).offset;
  NSInteger to = ((ProbePosition*)range.end).offset;
  from = MAX(0, MIN(from, (NSInteger)_text.length));
  to = MAX(from, MIN(to, (NSInteger)_text.length));
  return [_text substringWithRange:NSMakeRange(from, to - from)];
}
- (void)replaceRange:(UITextRange*)range withText:(NSString*)text {
  [self insertText:text];
}
- (void)setMarkedText:(NSString*)markedText selectedRange:(NSRange)range {
  ProbeLog(@"BETextInput setMarkedText: \"%@\"", markedText);
}
- (void)unmarkText {
}
- (UITextRange*)textRangeFromPosition:(UITextPosition*)from
                           toPosition:(UITextPosition*)to {
  return MakeRange(((ProbePosition*)from).offset, ((ProbePosition*)to).offset);
}
- (UITextPosition*)positionFromPosition:(UITextPosition*)position
                                 offset:(NSInteger)offset {
  NSInteger value = ((ProbePosition*)position).offset + offset;
  if (value < 0 || value > (NSInteger)_text.length) {
    return nil;
  }
  return [ProbePosition at:value];
}
- (UITextPosition*)positionFromPosition:(UITextPosition*)position
                            inDirection:(UITextLayoutDirection)direction
                                 offset:(NSInteger)offset {
  BOOL back = direction == UITextLayoutDirectionLeft ||
              direction == UITextLayoutDirectionUp;
  return [self positionFromPosition:position offset:back ? -offset : offset];
}
- (NSComparisonResult)comparePosition:(UITextPosition*)position
                           toPosition:(UITextPosition*)other {
  NSInteger a = ((ProbePosition*)position).offset;
  NSInteger b = ((ProbePosition*)other).offset;
  return a < b ? NSOrderedAscending
               : (a > b ? NSOrderedDescending : NSOrderedSame);
}
- (NSInteger)offsetFromPosition:(UITextPosition*)from
                     toPosition:(UITextPosition*)to {
  return ((ProbePosition*)to).offset - ((ProbePosition*)from).offset;
}
- (UITextPosition*)positionWithinRange:(UITextRange*)range
                   farthestInDirection:(UITextLayoutDirection)direction {
  BOOL back = direction == UITextLayoutDirectionLeft ||
              direction == UITextLayoutDirectionUp;
  return back ? range.start : range.end;
}
- (UITextRange*)characterRangeByExtendingPosition:(UITextPosition*)position
                                      inDirection:
                                          (UITextLayoutDirection)direction {
  NSInteger offset = ((ProbePosition*)position).offset;
  return MakeRange(offset, offset);
}
- (NSWritingDirection)baseWritingDirectionForPosition:(UITextPosition*)position
                                          inDirection:
                                              (UITextStorageDirection)direction {
  return NSWritingDirectionLeftToRight;
}
- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection
                       forRange:(UITextRange*)range {
}
- (CGRect)firstRectForRange:(UITextRange*)range {
  return CGRectMake(6, 6, 1, 16);
}
- (CGRect)caretRectForPosition:(UITextPosition*)position {
  return CGRectMake(6, 6, 1, 16);
}
- (NSArray<UITextSelectionRect*>*)selectionRectsForRange:(UITextRange*)range {
  return @[];
}
- (UITextPosition*)closestPositionToPoint:(CGPoint)point {
  return [ProbePosition at:_text.length];
}
- (UITextPosition*)closestPositionToPoint:(CGPoint)point
                              withinRange:(UITextRange*)range {
  return range.end;
}
- (UITextRange*)characterRangeAtPoint:(CGPoint)point {
  return MakeRange(_text.length, _text.length);
}
@end

#pragma mark - UI

@implementation ProbeViewController {
  UITextView* _logView;
  UIView* _surfaceHost;
  BOOL _ranOnce;
}

- (UIButton*)buttonWithTitle:(NSString*)title action:(SEL)action {
  UIButtonConfiguration* config = [UIButtonConfiguration filledButtonConfiguration];
  config.title = title;
  UIButton* button = [UIButton buttonWithConfiguration:config primaryAction:nil];
  [button addTarget:self
                action:action
      forControlEvents:UIControlEventTouchUpInside];
  return button;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;

  _logView = [[UITextView alloc] init];
  _logView.editable = NO;
  _logView.font = [UIFont monospacedSystemFontOfSize:11
                                              weight:UIFontWeightRegular];

  UIStackView* buttons = [[UIStackView alloc] initWithArrangedSubviews:@[
    [self buttonWithTitle:@"Run again" action:@selector(runAll)],
    [self buttonWithTitle:@"Exec JIT" action:@selector(execJit)],
    [self buttonWithTitle:@"Copy report" action:@selector(copyReport)],
  ]];
  buttons.distribution = UIStackViewDistributionFillEqually;
  buttons.spacing = 8;

  _surfaceHost = [[UIView alloc] init];
  _surfaceHost.layer.borderWidth = 1;
  _surfaceHost.layer.borderColor = UIColor.systemGrayColor.CGColor;

  NSMutableArray<UIView*>* boxes = [NSMutableArray arrayWithObject:_surfaceHost];
  if (@available(iOS 17.4, *)) {
    [boxes addObject:[[ProbeBETextView alloc] init]];
  }
  [boxes addObject:[[ProbeKeyInputView alloc] init]];
  UIStackView* bottom = [[UIStackView alloc] initWithArrangedSubviews:boxes];
  bottom.distribution = UIStackViewDistributionFillEqually;
  bottom.spacing = 8;

  UIStackView* stack = [[UIStackView alloc]
      initWithArrangedSubviews:@[ _logView, buttons, bottom ]];
  stack.axis = UILayoutConstraintAxisVertical;
  stack.spacing = 8;
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:stack];

  UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor
                                        constant:8],
    [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor
                                         constant:-8],
    [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
    [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor
                                       constant:-8],
    [bottom.heightAnchor constraintEqualToConstant:120],
  ]];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  if (!_ranOnce) {
    _ranOnce = YES;
    [self runAll];
  }
}

- (void)refreshLog {
  _logView.text = gReport;
  if (gReport.length) {
    [_logView scrollRangeToVisible:NSMakeRange(gReport.length - 1, 1)];
  }
}

- (void)runAll {
  [gReport setString:@"BEProbe 3 report (paste this back to Kiro)\n\n"];
  ReportPreviousJitCrash();
  RunEnvironment();
  RunEntitlements();
  RunAddressSpace();
  RunJIT();
  for (CALayer* layer in [_surfaceHost.layer.sublayers copy]) {
    [layer removeFromSuperlayer];
  }
  RunDisplay(_surfaceHost);
  RunBrowserEngineKit();
  ProbeLog(@"\n== Text input ==");
  ProbeLog(@"Tap the blue box and type a few letters, then the grey box. "
           @"Then tap 'Copy report'.");
}

- (void)execJit {
  ExecuteJIT();
}

- (void)copyReport {
  UIPasteboard.generalPasteboard.string = gReport;
  ProbeLog(@"(report copied to clipboard)");
}

@end

#pragma mark - App

@interface ProbeAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic) UIWindow* window;
@end

@implementation ProbeAppDelegate
- (BOOL)application:(UIApplication*)application
    didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
  gReport = [NSMutableString string];
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  ProbeViewController* controller = [[ProbeViewController alloc] init];
  gController = controller;
  self.window.rootViewController = controller;
  [self.window makeKeyAndVisible];
  return YES;
}
@end

int main(int argc, char* argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil,
                             NSStringFromClass([ProbeAppDelegate class]));
  }
}
