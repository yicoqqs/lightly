#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <stdio.h>
#include <stdlib.h>

static WKWebView *VisibleWebView(NSView *view) {
  if (view.isHidden) return nil;
  if ([view isKindOfClass:WKWebView.class]) return (WKWebView *)view;
  for (NSView *child in view.subviews) {
    WKWebView *web = VisibleWebView(child);
    if (web) return web;
  }
  return nil;
}

static CGFloat PageTop(WKWebView *web) {
  NSView *parent = web.superview;
  return parent.isFlipped ? NSMinY(web.frame) : NSHeight(parent.bounds) - NSMaxY(web.frame);
}

static void PressBookmarkShortcut(NSWindow *window, NSView *flutterView) {
  [window makeKeyAndOrderFront:nil];
  [window makeFirstResponder:flutterView];
  for (NSNumber *type in @[@(NSEventTypeKeyDown), @(NSEventTypeKeyUp)]) {
    NSEvent *event = [NSEvent keyEventWithType:type.integerValue location:NSZeroPoint
        modifierFlags:NSEventModifierFlagControl | NSEventModifierFlagShift
        timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
        context:nil characters:@"B" charactersIgnoringModifiers:@"B" isARepeat:NO keyCode:11];
    [window sendEvent:event];
  }
}

__attribute__((constructor)) static void VerifyBookmarksBar(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *home = NSProcessInfo.processInfo.environment[@"HOME"];
    NSString *preference = [home stringByAppendingPathComponent:
        @"Library/Application Support/ClearDownload/bookmarks-bar.json"];
    __block NSUInteger ticks = 0;
    __block NSUInteger step = 0;
    __block CGFloat initialTop = 0;
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
      if (++ticks > 64) {
        fprintf(stderr, "BOOKMARKS_BAR_TIMEOUT step=%lu\n", (unsigned long)step);
        _Exit(3);
      }
      for (NSWindow *window in NSApp.windows) {
        if (!window.isVisible || ![NSStringFromClass(window.class) hasSuffix:@".MainFlutterWindow"]) continue;
        NSView *flutterView = window.contentViewController.view;
        WKWebView *web = VisibleWebView(flutterView);
        if (!web || web.isLoading || ![web.URL.host isEqualToString:@"127.0.0.1"] || PageTop(web) <= 0) continue;
        NSString *value = [NSString stringWithContentsOfFile:preference
            encoding:NSUTF8StringEncoding error:nil];
        if (step == 0) {
          initialTop = PageTop(web);
          step = 1;
          PressBookmarkShortcut(window, flutterView);
        } else if (step == 1 && [value isEqualToString:@"true"] && PageTop(web) == initialTop + 32) {
          printf("BOOKMARKS_BAR_SHOWN %.0f -> %.0f\n", initialTop, PageTop(web));
          fflush(stdout);
          step = 2;
          PressBookmarkShortcut(window, flutterView);
        } else if (step == 2 && [value isEqualToString:@"false"] && PageTop(web) == initialTop) {
          [timer invalidate];
          printf("BOOKMARKS_BAR_HIDDEN %.0f\n", PageTop(web));
          fflush(stdout);
          _Exit(0);
        }
        return;
      }
    }];
  });
}
