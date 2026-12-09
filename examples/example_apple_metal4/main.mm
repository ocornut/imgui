// Dear ImGui: standalone example application for OSX + Metal 4.
// Uses CAMetalLayer directly (instead of MTKView) for glitch-free resizing.
// Based on Tristan Hume's MetalLayerView pattern with presentsWithTransaction.

// Learn about Dear ImGui:
// - FAQ                  https://dearimgui.com/faq
// - Getting Started      https://dearimgui.com/getting-started
// - Documentation        https://dearimgui.com/docs (same as your local docs/ folder).
// - Introduction, links and more at the top of imgui.cpp

#import <Foundation/Foundation.h>

#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#import <CoreVideo/CoreVideo.h>
#else
#import <UIKit/UIKit.h>
#endif

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "imgui.h"
#include "imgui_impl_metal4.h"
#if TARGET_OS_OSX
#include "imgui_impl_osx.h"
#endif

//-----------------------------------------------------------------------------------
// MetalLayerView
//-----------------------------------------------------------------------------------

typedef void (^RenderCallback)(CAMetalLayer* layer, CGSize viewSize, CGFloat scaleFactor);

#if TARGET_OS_OSX

@interface MetalLayerView : NSView <CALayerDelegate>
@property (nonatomic, strong) CAMetalLayer* metalLayer;
@property (nonatomic, copy) RenderCallback renderCallback;
@end

@implementation MetalLayerView

-(instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device
{
    self = [super initWithFrame:frame];
    if (self)
    {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        self.layerContentsPlacement = NSViewLayerContentsPlacementScaleAxesIndependently;

        _metalLayer = (CAMetalLayer*)self.layer;
        _metalLayer.device = device;
        _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _metalLayer.delegate = self;
        _metalLayer.allowsNextDrawableTimeout = NO;
        _metalLayer.autoresizingMask = kCALayerHeightSizable | kCALayerWidthSizable;
        _metalLayer.needsDisplayOnBoundsChange = YES;
        // Only during a live resize, see renderWithLayer:
        _metalLayer.presentsWithTransaction = NO;
    }
    return self;
}

-(CALayer*)makeBackingLayer
{
    CAMetalLayer* layer = [CAMetalLayer layer];
    return layer;
}

-(BOOL)wantsUpdateLayer { return YES; }

-(void)setFrameSize:(NSSize)newSize
{
    [super setFrameSize:newSize];
    _metalLayer.drawableSize = [self convertSizeToBacking:newSize];
}

-(void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    if (self.window)
    {
        _metalLayer.contentsScale = self.window.backingScaleFactor;
        // A scale change with no size change doesn't call setFrameSize:
        _metalLayer.drawableSize = [self convertSizeToBacking:self.bounds.size];
    }
}

-(void)displayLayer:(CALayer*)layer
{
    if (_renderCallback)
    {
        CGFloat scale = self.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor;
        _renderCallback(_metalLayer, self.bounds.size, scale);
    }
}

@end

#else // iOS

@interface MetalLayerView : UIView
@property (nonatomic, strong) CAMetalLayer* metalLayer;
@property (nonatomic, copy) RenderCallback renderCallback;
@property (nonatomic, strong) CADisplayLink* displayLink;
@end

@implementation MetalLayerView

+(Class)layerClass
{
    return [CAMetalLayer class];
}

-(instancetype)initWithFrame:(CGRect)frame device:(id<MTLDevice>)device
{
    self = [super initWithFrame:frame];
    if (self)
    {
        _metalLayer = (CAMetalLayer*)self.layer;
        _metalLayer.device = device;
        _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _metalLayer.framebufferOnly = YES;
        self.contentScaleFactor = UIScreen.mainScreen.scale;
        _metalLayer.drawableSize = CGSizeMake(frame.size.width * self.contentScaleFactor,
                                               frame.size.height * self.contentScaleFactor);
    }
    return self;
}

-(void)layoutSubviews
{
    [super layoutSubviews];
    _metalLayer.drawableSize = CGSizeMake(self.bounds.size.width * self.contentScaleFactor,
                                           self.bounds.size.height * self.contentScaleFactor);
}

-(void)startDisplayLink
{
    _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkFired:)];
    [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

-(void)stopDisplayLink
{
    [_displayLink invalidate];
    _displayLink = nil;
}

-(void)displayLinkFired:(CADisplayLink*)link
{
    if (_renderCallback)
    {
        CGFloat scale = self.contentScaleFactor;
        _renderCallback(_metalLayer, self.bounds.size, scale);
    }
}

@end

#endif

//-----------------------------------------------------------------------------------
// AppViewController
//-----------------------------------------------------------------------------------

#if TARGET_OS_OSX
@interface AppViewController : NSViewController<NSWindowDelegate>
@end
#else
@interface AppViewController : UIViewController
@end
#endif

@interface AppViewController ()
@property (nonatomic, strong) MetalLayerView* metalView;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTL4CommandQueue> commandQueue;
@property (nonatomic, strong) NSArray<id<MTL4CommandAllocator>>* commandAllocators;
@property (nonatomic, strong) id<MTLSharedEvent> frameEvent;
@property (nonatomic, assign) uint64_t frameValue;
@property (nonatomic, strong) dispatch_semaphore_t inFlightSemaphore;
@property (nonatomic, strong) MTLSharedEventListener* frameListener;
@property (nonatomic, assign) uint64_t frameCount;
#if TARGET_OS_OSX
@property (nonatomic, assign) CVDisplayLinkRef displayLink;
#endif
@end

#define FRAMES_IN_FLIGHT 2

@implementation AppViewController

-(instancetype)initWithNibName:(nullable NSString *)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil
{
    self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];

    _device = MTLCreateSystemDefaultDevice();
    _commandQueue = [_device newMTL4CommandQueue];

    NSMutableArray<id<MTL4CommandAllocator>>* commandAllocators = [NSMutableArray array];
    for (NSUInteger i = 0; i < FRAMES_IN_FLIGHT; i++)
        [commandAllocators addObject:[_device newCommandAllocator]];
    _commandAllocators = commandAllocators;

    _frameEvent = [_device newSharedEvent];
    _frameValue = 0;
    _frameCount = 0;

    // Keeps the CPU at most FRAMES_IN_FLIGHT frames ahead of the GPU, so per-frame resources can be reused.
    dispatch_queue_t listenerQueue = dispatch_queue_create("imgui.metal4.frameListener", DISPATCH_QUEUE_SERIAL);
    _frameListener = [[MTLSharedEventListener alloc] initWithDispatchQueue:listenerQueue];
    _inFlightSemaphore = dispatch_semaphore_create(FRAMES_IN_FLIGHT);

    if (!self.device)
    {
        NSLog(@"Metal is not supported");
        abort();
    }

    // Setup Dear ImGui context
    // FIXME: This example doesn't have proper cleanup...
    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO(); (void)io;
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;     // Enable Keyboard Controls
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableGamepad;      // Enable Gamepad Controls
    io.ConfigFlags |= ImGuiConfigFlags_DockingEnable;         // Enable Docking
    io.ConfigFlags |= ImGuiConfigFlags_ViewportsEnable;       // Enable Multi-Viewport / Platform Windows

    // Setup Dear ImGui style
    ImGuiStyle& style = ImGui::GetStyle();
    ImGui::StyleColorsDark();
    //ImGui::StyleColorsLight();
    //style.FontSizeBase = 16.0f;           // Default to 13.0f when unspecified, which allows crisp legacy font for non-4K screens.
    style.FrameRounding = 3.0f;
    style.GrabRounding = 3.0f;

    // When viewports are enabled we tweak WindowRounding/WindowBg so platform windows can look identical to regular ones.
    if (io.ConfigFlags & ImGuiConfigFlags_ViewportsEnable)
    {
        style.WindowRounding = 0.0f;
        style.Colors[ImGuiCol_WindowBg].w = 1.0f;
    }

    // Setup Renderer backend
    ImGui_ImplMetal4_Init(_device, _commandQueue, FRAMES_IN_FLIGHT);

    // Load Fonts
    // - If fonts are not explicitly loaded, Dear ImGui will select an embedded font: either AddFontDefaultVector() or AddFontDefaultBitmap().
    //   This selection is based on (style.FontSizeBase * style.FontScaleMain * style.FontScaleDpi) reaching a threshold.
    // - You can load multiple fonts and use ImGui::PushFont()/PopFont() to select them.
    // - If a file cannot be loaded, AddFont functions will return a nullptr. Please handle those errors in your code (e.g. use an assertion, display an error and quit).
    // - Read 'docs/FONTS.md' for more instructions and details.
    // - Use '#define IMGUI_ENABLE_FREETYPE' in your imconfig file to use FreeType for higher quality font rendering.
    // - Remember that in C/C++ if you want to include a backslash \ in a string literal you need to write a double backslash \\ !
    //io.Fonts->AddFontDefaultVector();
    //io.Fonts->AddFontDefaultBitmap();
    //io.Fonts->AddFontFromFileTTF("c:\\Windows\\Fonts\\segoeui.ttf");
    //io.Fonts->AddFontFromFileTTF("../../misc/fonts/DroidSans.ttf");
    //io.Fonts->AddFontFromFileTTF("../../misc/fonts/Roboto-Medium.ttf");
    //io.Fonts->AddFontFromFileTTF("../../misc/fonts/Cousine-Regular.ttf");
    //ImFont* font = io.Fonts->AddFontFromFileTTF("c:\\Windows\\Fonts\\ArialUni.ttf");
    //IM_ASSERT(font != nullptr);

    return self;
}

-(void)loadView
{
#if TARGET_OS_OSX
    self.metalView = [[MetalLayerView alloc] initWithFrame:CGRectMake(0, 0, 1200, 800) device:self.device];
#else
    self.metalView = [[MetalLayerView alloc] initWithFrame:UIScreen.mainScreen.bounds device:self.device];
#endif
    self.view = self.metalView;
}

-(void)viewDidLoad
{
    [super viewDidLoad];

#if TARGET_OS_OSX
    ImGui_ImplOSX_Init(self.view);
#endif

    __weak AppViewController* weakSelf = self;
    self.metalView.renderCallback = ^(CAMetalLayer* layer, CGSize viewSize, CGFloat scaleFactor) {
        [weakSelf renderWithLayer:layer viewSize:viewSize scaleFactor:scaleFactor];
    };

#if TARGET_OS_OSX
    CVDisplayLinkCreateWithActiveCGDisplays(&_displayLink);
    CVDisplayLinkSetOutputCallback(_displayLink, &displayLinkCallback, (__bridge void*)self.metalView);
    CVDisplayLinkStart(_displayLink);
#else
    [self.metalView startDisplayLink];
#endif
}

#if TARGET_OS_OSX
static CVReturn displayLinkCallback(CVDisplayLinkRef displayLink,
                                     const CVTimeStamp* now,
                                     const CVTimeStamp* outputTime,
                                     CVOptionFlags flagsIn,
                                     CVOptionFlags* flagsOut,
                                     void* context)
{
    MetalLayerView* view = (__bridge MetalLayerView*)context;
    dispatch_async(dispatch_get_main_queue(), ^{
        // During a live resize AppKit redraws the layer in its resize transaction. A redraw from here would present
        // in a transaction that never commits and starve the drawable pool.
        if (!view.inLiveResize)
            [view setNeedsDisplay:YES];
    });
    return kCVReturnSuccess;
}
#endif

-(void)renderWithLayer:(CAMetalLayer*)layer viewSize:(CGSize)viewSize scaleFactor:(CGFloat)scaleFactor
{
    dispatch_semaphore_wait(self.inFlightSemaphore, DISPATCH_TIME_FOREVER);
    NSUInteger slot = self.frameCount % FRAMES_IN_FLIGHT;
    self.frameCount++;

    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize.x = viewSize.width;
    io.DisplaySize.y = viewSize.height;
    io.DisplayFramebufferScale = ImVec2(scaleFactor, scaleFactor);

#if TARGET_OS_OSX
    // Present in AppKit's resize transaction during a live resize, so the content follows the window frame
    // (see displayLinkCallback). Async otherwise, to not stall every frame.
    layer.presentsWithTransaction = self.metalView.inLiveResize;
#endif

    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable)
    {
        // Give back the slot taken above, or a later wait deadlocks.
        dispatch_semaphore_signal(self.inFlightSemaphore);
        return;
    }

    [self.commandAllocators[slot] reset];
    id<MTL4CommandBuffer> commandBuffer = [self.device newCommandBuffer];
    [commandBuffer beginCommandBufferWithAllocator:self.commandAllocators[slot]];

    MTL4RenderPassDescriptor* renderPassDescriptor = [[MTL4RenderPassDescriptor alloc] init];
    renderPassDescriptor.colorAttachments[0].texture = drawable.texture;
    renderPassDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
    renderPassDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

    // Start the Dear ImGui frame
    ImGui_ImplMetal4_NewFrame(renderPassDescriptor, (int)slot);

#if TARGET_OS_OSX
    ImGui_ImplOSX_NewFrame(self.view);
#endif
    ImGui::NewFrame();

    // Our state (make them static = more or less global) as a convenience to keep the example terse.
    static bool show_demo_window = true;
    static bool show_another_window = false;
    static ImVec4 clear_color = ImVec4(0.45f, 0.55f, 0.60f, 1.00f);

    // 1. Show the big demo window (Most of the sample code is in ImGui::ShowDemoWindow()! You can browse its code to learn more about Dear ImGui!).
    if (show_demo_window)
        ImGui::ShowDemoWindow(&show_demo_window);

    // 2. Show a simple window that we create ourselves. We use a Begin/End pair to create a named window.
    {
        static float f = 0.0f;
        static int counter = 0;

        ImGui::Begin("Hello, world!");                          // Create a window called "Hello, world!" and append into it.

        ImGui::Text("This is some useful text.");               // Display some text (you can use format strings too)
        ImGui::Checkbox("Demo Window", &show_demo_window);      // Edit bools storing our window open/close state
        ImGui::Checkbox("Another Window", &show_another_window);

        ImGui::SliderFloat("float", &f, 0.0f, 1.0f);            // Edit 1 float using a slider from 0.0f to 1.0f
        ImGui::ColorEdit3("clear color", (float*)&clear_color); // Edit 3 floats representing a color

        if (ImGui::Button("Button"))                            // Buttons return true when clicked (most widgets return true when edited/activated)
            counter++;
        ImGui::SameLine();
        ImGui::Text("counter = %d", counter);

        ImGui::Text("Application average %.3f ms/frame (%.1f FPS)", 1000.0f / io.Framerate, io.Framerate);
        ImGui::End();
    }

    // 3. Show another simple window.
    if (show_another_window)
    {
        ImGui::Begin("Another Window", &show_another_window);   // Pass a pointer to our bool variable (the window will have a closing button that will clear the bool when clicked)
        ImGui::Text("Hello from another window!");
        if (ImGui::Button("Close Me"))
            show_another_window = false;
        ImGui::End();
    }

    // Rendering
    ImGui::Render();
    ImDrawData* draw_data = ImGui::GetDrawData();

    renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(clear_color.x * clear_color.w, clear_color.y * clear_color.w, clear_color.z * clear_color.w, clear_color.w);
    id <MTL4RenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:renderPassDescriptor];
    [renderEncoder pushDebugGroup:@"Dear ImGui rendering"];
    ImGui_ImplMetal4_RenderDrawData(draw_data, commandBuffer, renderEncoder);
    [renderEncoder popDebugGroup];
    [renderEncoder endEncoding];
    [commandBuffer endCommandBuffer];

    // Present
    [self.commandQueue waitForDrawable:drawable];
    [self.commandQueue commit:&commandBuffer count:1];
    [self.commandQueue signalDrawable:drawable];
    // In a transaction (live resize), present once the GPU work is done (below), or it lands in a later
    // CATransaction than the window's new size.
    if (!layer.presentsWithTransaction)
        [drawable present];

    // Update and Render additional Platform Windows
    if (io.ConfigFlags & ImGuiConfigFlags_ViewportsEnable)
    {
        ImGui::UpdatePlatformWindows();
        ImGui::RenderPlatformWindowsDefault();
    }

    // Free the slot once the frame's GPU work, secondary viewports included, is done (capture the semaphore, not self).
    uint64_t v = ++self.frameValue;
    [self.commandQueue signalEvent:self.frameEvent value:v];
    dispatch_semaphore_t sema = self.inFlightSemaphore;
    [self.frameEvent notifyListener:self.frameListener atValue:v block:^(id<MTLSharedEvent>, uint64_t){
        dispatch_semaphore_signal(sema);
    }];
    if (layer.presentsWithTransaction)
    {
        [self.frameEvent waitUntilSignaledValue:v timeoutMS:UINT64_MAX];
        [drawable present];
    }
}

-(void)shutdown
{
#if TARGET_OS_OSX
    if (_displayLink)
    {
        CVDisplayLinkStop(_displayLink);
        CVDisplayLinkRelease(_displayLink);
        _displayLink = NULL;
    }
#else
    [self.metalView stopDisplayLink];
#endif

    ImGui_ImplMetal4_Shutdown();
#if TARGET_OS_OSX
    ImGui_ImplOSX_Shutdown();
#endif
    ImGui::DestroyContext();
}

-(void)dealloc
{
    [self shutdown];
}

//-----------------------------------------------------------------------------------
// Input processing
//-----------------------------------------------------------------------------------

#if TARGET_OS_OSX

-(void)viewWillAppear
{
    [super viewWillAppear];
    self.view.window.delegate = self;
}

-(void)windowWillClose:(NSNotification *)notification
{
    // Quit, or torn-off viewport windows stay behind (as in the GLFW example).
    [NSApp terminate:nil];
}

#else

// This touch mapping is super cheesy/hacky. We treat any touch on the screen
// as if it were a depressed left mouse button, and we don't bother handling
// multitouch correctly at all. This causes the "cursor" to behave very erratically
// when there are multiple active touches. But for demo purposes, single-touch
// interaction actually works surprisingly well.
-(void)updateIOWithTouchEvent:(UIEvent *)event
{
    UITouch *anyTouch = event.allTouches.anyObject;
    CGPoint touchLocation = [anyTouch locationInView:self.view];
    ImGuiIO &io = ImGui::GetIO();
    io.AddMouseSourceEvent(ImGuiMouseSource_TouchScreen);
    io.AddMousePosEvent(touchLocation.x, touchLocation.y);

    BOOL hasActiveTouch = NO;
    for (UITouch *touch in event.allTouches)
    {
        if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled)
        {
            hasActiveTouch = YES;
            break;
        }
    }
    io.AddMouseButtonEvent(0, hasActiveTouch);
}

-(void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event      { [self updateIOWithTouchEvent:event]; }
-(void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event      { [self updateIOWithTouchEvent:event]; }
-(void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event  { [self updateIOWithTouchEvent:event]; }
-(void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event      { [self updateIOWithTouchEvent:event]; }

#endif

@end

//-----------------------------------------------------------------------------------
// AppDelegate
//-----------------------------------------------------------------------------------

#if TARGET_OS_OSX

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@end

@implementation AppDelegate

-(void)applicationDidFinishLaunching:(NSNotification *)notification
{
    NSMenu* mainMenuBar = [[NSMenu alloc] init];
    NSMenu* appMenu = [[NSMenu alloc] initWithTitle:@"Dear ImGui OSX+Metal4 Example"];
    NSMenuItem* quitMenuItem = [appMenu addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
    [quitMenuItem setTarget:NSApp];
    [quitMenuItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];

    NSMenuItem* appMenuItem = [[NSMenuItem alloc] init];
    [appMenuItem setSubmenu:appMenu];
    [mainMenuBar addItem:appMenuItem];
    [NSApp setMainMenu:mainMenuBar];

    [NSApp activateIgnoringOtherApps:YES];
}

-(BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
    return YES;
}

-(instancetype)init
{
    if (self = [super init])
    {
        NSViewController *rootViewController = [[AppViewController alloc] initWithNibName:nil bundle:nil];
        self.window = [[NSWindow alloc] initWithContentRect:NSZeroRect
                                                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        self.window.title = @"Dear ImGui OSX+Metal4 Example";
        self.window.contentViewController = rootViewController;
        [self.window center];
        [self.window makeKeyAndOrderFront:self];
    }
    return self;
}

@end

#else

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate

-(BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary<UIApplicationLaunchOptionsKey,id> *)launchOptions
{
    UIViewController *rootViewController = [[AppViewController alloc] init];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = rootViewController;
    [self.window makeKeyAndVisible];
    return YES;
}

@end

#endif

//-----------------------------------------------------------------------------------
// Application main() function
//-----------------------------------------------------------------------------------

#if TARGET_OS_OSX

int main(int, const char**)
{
    @autoreleasepool
    {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        AppDelegate *appDelegate = [[AppDelegate alloc] init];   // creates window
        [NSApp setDelegate:appDelegate];

        [NSApp run];
    }
    return 0;
}

#else

int main(int argc, char * argv[])
{
    @autoreleasepool
    {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}

#endif
