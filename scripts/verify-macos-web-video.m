#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <stdio.h>
#include <stdlib.h>

static WKWebView *FixtureWebView(NSView *view) {
  if ([view isKindOfClass:WKWebView.class]) {
    WKWebView *web = (WKWebView *)view;
    if ([web.URL.host isEqualToString:@"127.0.0.1"] &&
        [web.URL.path isEqualToString:@"/fixture"]) return web;
    return nil;
  }
  for (NSView *child in view.subviews) {
    WKWebView *web = FixtureWebView(child);
    if (web) return web;
  }
  return nil;
}

__attribute__((constructor)) static void VerifyMediaToolbar(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    WKContentWorld *world = [WKContentWorld worldWithName:@"LightlyVideoControls"];
    __block NSUInteger phase = 0;
    __block NSUInteger ticks = 0;
    __block BOOL evaluating = NO;
    __block WKWebView *fixture = nil;
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
      if (++ticks > 160) {
        fprintf(stderr, "WEB_VIDEO_SMOKE_TIMEOUT phase=%lu\n", (unsigned long)phase);
        _Exit(3);
      }
      if (phase == 2) {
        if (fixture.isHidden) {
          [timer invalidate];
          puts("WEB_VIDEO_SMOKE_OK: WebKit controls, cast round trip and download handoff");
          fflush(stdout);
          _Exit(0);
        }
        return;
      }
      if (!fixture) {
        for (NSWindow *window in NSApp.windows) {
          if (![NSStringFromClass(window.class) hasSuffix:@".MainFlutterWindow"]) continue;
          fixture = FixtureWebView(window.contentViewController.view);
          if (fixture) break;
        }
      }
      if (!fixture || fixture.isLoading || fixture.isHidden || evaluating) return;
      NSString *script = phase == 0 ?
        @"(() => {"
        "const video = document.querySelector('video');"
        "if (!video || typeof window.__clearDownloadPlayer !== 'function') return false;"
        "Object.defineProperties(video, {paused:{value:false},readyState:{value:4},"
        "currentSrc:{value:new URL('/clip.mp4',location.href).href}});"
        "window.__clearDownloadPlayer();"
        "if (document.querySelectorAll('[data-clear-download-button] > button').length !== 2) return false;"
        "document.addEventListener('clear-download-cast-state', event => {"
        "  if(event.detail?.requestId==='fixture:1') window.webVideoFixtureReply=event.detail;"
        "});"
        "window.webkit.messageHandlers.lightlyVideoControls.postMessage({type:'cast',"
        "value:JSON.stringify({action:'discover',requestId:'fixture:1'})});"
        "return true;})()" :
        @"(() => {"
        "if (!window.webVideoFixtureReply) return false;"
        "const route='/.clear-download/direct-video?url='+encodeURIComponent(new URL('/clip.mp4',location.href).href);"
        "window.webkit.messageHandlers.lightlyVideoControls.postMessage({type:'download',value:route});"
        "return true;})()";
      evaluating = YES;
      [fixture evaluateJavaScript:script inFrame:nil inContentWorld:world
          completionHandler:^(id value, NSError *error) {
        evaluating = NO;
        if (error) {
          fprintf(stderr, "WEB_VIDEO_JAVASCRIPT_ERROR: %s\n", error.description.UTF8String);
          _Exit(4);
        }
        if ([value isKindOfClass:NSNumber.class] && [value boolValue]) ++phase;
      }];
    }];
  });
}
