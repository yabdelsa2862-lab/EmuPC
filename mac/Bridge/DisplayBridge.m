// SPDX-License-Identifier: GPL-3.0-or-later
//
// Lets DXMT (DirectX 11 on Metal) draw into Wine's windows.
//
// DXMT looks up a table named macdrv_functions, which only Wine builds made for it
// export. The Wine that EmuPC downloads keeps those functions private, so this library
// offers the same table, on top of the Objective-C classes of Wine's Mac driver
// (dlls/winemac.drv/cocoa_window.m). EmuPC loads it into every game with
// DYLD_INSERT_LIBRARIES. AppKit is not linked: the driver brings it, and programs
// without windows never need it.

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

@interface NSWindow (Wine)
- (void *)hwnd;
@end
@interface NSView (Wine)
- (NSView *)newMetalViewWithDevice:(id<MTLDevice>)device;
@end

// The part of Wine's window data that DXMT reads.
struct window_data { void *hwnd; NSWindow *window; NSView *view; NSView *client_view; };

static void on_main(dispatch_block_t block) {
    if (NSThread.isMainThread) block(); else dispatch_sync(dispatch_get_main_queue(), block);
}

static struct window_data *get_win_data(void *hwnd) {
    struct window_data *data = calloc(1, sizeof(*data));
    data->hwnd = hwnd;
    on_main(^{
        NSApplication *app = [NSClassFromString(@"NSApplication") sharedApplication];
        NSWindow *found = nil;
        for (NSWindow *window in app.windows) {
            if (![window respondsToSelector:@selector(hwnd)]) continue;
            if (window.hwnd == hwnd) { found = window; break; }
            // A child window has no Mac window of its own: its parent is the visible one.
            if (!found && window.isVisible) found = window;
        }
        data->window = found;
        data->view = data->client_view = found.contentView;
    });
    if (!data->client_view) fprintf(stderr, "[display] no window for %p\n", hwnd);
    return data;
}

static void release_win_data(struct window_data *data) { free(data); }

// Wine keeps one Metal view per window and returns it again when asked twice,
// so the uses are counted here. Only touched on the main thread.
static NSCountedSet *uses;

static void *create_view(NSView *view, id<MTLDevice> device) {
    if (![view respondsToSelector:@selector(newMetalViewWithDevice:)]) return NULL;
    __block NSView *metal = nil;
    on_main(^{
        if (!uses) uses = [NSCountedSet new];
        metal = [view newMetalViewWithDevice:device];
        if (metal) [uses addObject:[NSValue valueWithNonretainedObject:metal]];
    });
    fprintf(stderr, "[display] view %s\n", metal ? "ready" : "failed");
    return metal;
}

static void *get_layer(NSView *metal) {
    __block CALayer *layer = nil;
    on_main(^{ layer = metal.layer; });
    return layer;
}

static void release_view(NSView *metal) {
    on_main(^{
        NSValue *key = [NSValue valueWithNonretainedObject:metal];
        [uses removeObject:key];
        if ([uses countForObject:key]) return;
        [metal removeFromSuperview];
        [metal release];
    });
}

// DXMT's struct macdrv_functions_t. It uses only the functions set here.
__attribute__((visibility("default"))) struct {
    void *init_display_devices;
    struct window_data *(*get_win_data)(void *);
    void (*release_win_data)(struct window_data *);
    void *get_cocoa_window, *create_metal_device, *release_metal_device;
    void *(*create_view)(NSView *, id<MTLDevice>);
    void *(*get_layer)(NSView *);
    void (*release_view)(NSView *);
    void (*on_main_thread)(dispatch_block_t);
} macdrv_functions = {
    .get_win_data = get_win_data, .release_win_data = release_win_data,
    .create_view = create_view, .get_layer = get_layer, .release_view = release_view, .on_main_thread = on_main,
};
