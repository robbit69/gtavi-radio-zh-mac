#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "PolicePack.hpp"
#include "Recognition.hpp"
#include "SubtitleShare.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <exception>
#include <memory>
#include <stdexcept>

namespace {

NSString* const policeEnabledKey = @"PoliceEnabled";

NSString* displayText(const std::string& text) {
    return [NSString stringWithUTF8String:text.c_str()] ?: @"";
}

NSURL* baseResources() {
    return [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"packs" isDirectory:YES];
}

NSURL* policeResources() {
    NSURL* support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                        inDomains:NSUserDomainMask].firstObject;
    return [support URLByAppendingPathComponent:@"GTAVIRadioSubtitles/police" isDirectory:YES];
}

NSTextField* label(NSString* text, CGFloat size, NSFontWeight weight, NSColor* color) {
    NSTextField* field = [NSTextField wrappingLabelWithString:text];
    field.alignment = NSTextAlignmentCenter;
    field.font = [NSFont systemFontOfSize:size weight:weight];
    field.textColor = color;
    return field;
}

double monotonicSeconds() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

std::string lanAddress() {
    NSDictionary* state = CFBridgingRelease(SCDynamicStoreCopyValue(nullptr, CFSTR("State:/Network/Global/IPv4")));
    const char* primary = [state[@"PrimaryInterface"] UTF8String];
    ifaddrs* interfaces = nullptr;
    if (getifaddrs(&interfaces) != 0) return {};
    std::unique_ptr<ifaddrs, decltype(&freeifaddrs)> addresses(interfaces, freeifaddrs);
    std::string fallback;
    for (auto* iface = interfaces; iface; iface = iface->ifa_next) {
        if (!iface->ifa_addr || iface->ifa_addr->sa_family != AF_INET ||
            !(iface->ifa_flags & IFF_UP) || !(iface->ifa_flags & IFF_RUNNING) ||
            std::strncmp(iface->ifa_name, "en", 2) != 0) continue;
        char text[INET_ADDRSTRLEN];
        const auto* address = reinterpret_cast<const sockaddr_in*>(iface->ifa_addr);
        if (!inet_ntop(AF_INET, &address->sin_addr, text, sizeof(text)) || !desktop::isPrivateIPv4(text)) continue;
        if (primary && std::strcmp(primary, iface->ifa_name) == 0) return text;
        if (fallback.empty()) fallback = text;
    }
    return fallback;
}

NSURL* sharePage() { return [NSBundle.mainBundle URLForResource:@"iphone" withExtension:@"html"]; }

std::string loadSharePage() {
    NSURL* url = sharePage();
    NSData* page = url ? [NSData dataWithContentsOfURL:url] : nil;
    if (!page.length) throw std::runtime_error("无法加载手机字幕网页，请重新安装 App。");
    return std::string(static_cast<const char*>(page.bytes), page.length);
}

void verifySharing() {
    desktop::SubtitleShare server("127.0.0.1", "smoke-test", loadSharePage());
    server.publish(R"({"chinese":"共享测试","original":"Sharing test"})");
    NSTask* curl = [NSTask new];
    NSPipe* output = [NSPipe pipe];
    curl.executableURL = [NSURL fileURLWithPath:@"/usr/bin/curl"];
    curl.arguments = @[@"--fail", @"--silent", @"--max-time", @"3", @"--noproxy", @"*",
                       displayText(server.url() + "state")];
    curl.standardOutput = output;
    if (![curl launchAndReturnError:nullptr]) throw std::runtime_error("Could not start sharing check");
    NSData* body = [output.fileHandleForReading readDataToEndOfFile];
    [curl waitUntilExit];
    NSDictionary* frame = [NSJSONSerialization JSONObjectWithData:body options:0 error:nullptr];
    if (curl.terminationStatus || ![frame[@"chinese"] isEqual:@"共享测试"] ||
        ![frame[@"original"] isEqual:@"Sharing test"]) {
        throw std::runtime_error("Local subtitle sharing check failed");
    }
}

} // namespace

@interface AppController : NSObject <NSApplicationDelegate>
@end

@implementation AppController {
    NSWindow* _window;
    NSTextField* _primary;
    NSTextField* _secondary;
    NSTextField* _status;
    NSButton* _listenButton;
    NSButton* _importButton;
    NSButton* _policeButton;
    NSButton* _shareButton;
    NSButton* _copyButton;
    NSButton* _airDropButton;
    NSSharingService* _airDrop;
    NSURL* _shareURL;
    NSDictionary* _publishedFrame;
    std::unique_ptr<desktop::SubtitleShare> _share;
    AVAudioEngine* _audio;
    dispatch_queue_t _worker;
    dispatch_source_t _timer;
    std::shared_ptr<desktop::Recognition> _recognition;
    NSUInteger _generation;
    BOOL _busy;
}

- (void)applicationDidFinishLaunching:(NSNotification*)notification {
    _worker = dispatch_queue_create("gtavi.recognition", DISPATCH_QUEUE_SERIAL);

    NSMenu* menu = [NSMenu new];
    NSMenuItem* appItem = [NSMenuItem new];
    [menu addItem:appItem];
    NSMenu* appMenu = [NSMenu new];
    [appMenu addItemWithTitle:@"退出 GTAVI 电台字幕" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    NSApp.mainMenu = menu;

    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 380)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"GTAVI 电台字幕";
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = [NSColor colorWithWhite:0.055 alpha:1];
    _window.contentMinSize = NSMakeSize(520, 280);
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _window.releasedWhenClosed = NO;

    _primary = label(@"", 36, NSFontWeightSemibold, NSColor.labelColor);
    _secondary = label(@"", 20, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _status = label(@"就绪 · 点击开始监听使用 Mac 麦克风", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);

    _listenButton = [NSButton buttonWithTitle:@"开始监听" target:self action:@selector(toggleListening:)];
    _listenButton.keyEquivalent = @"\r";
    _policeButton = [NSButton checkboxWithTitle:@"警用电台" target:self action:@selector(togglePolice:)];
    _importButton = [NSButton buttonWithTitle:@"导入警用 ZIP…" target:self action:@selector(importPolice:)];
    _shareButton = [NSButton checkboxWithTitle:@"共享字幕到 iPhone" target:self action:@selector(toggleSharing:)];
    _copyButton = [NSButton buttonWithTitle:@"复制链接" target:self action:@selector(copySharingLink:)];
    _airDropButton = [NSButton buttonWithTitle:@"隔空投送链接…" target:self action:@selector(airDropSharingLink:)];

    NSStackView* subtitles = [NSStackView stackViewWithViews:@[_primary, _secondary]];
    subtitles.orientation = NSUserInterfaceLayoutOrientationVertical;
    subtitles.alignment = NSLayoutAttributeCenterX;
    subtitles.spacing = 12;
    subtitles.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView* controls = [NSStackView stackViewWithViews:@[_listenButton, _policeButton, _importButton]];
    controls.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    controls.alignment = NSLayoutAttributeCenterY;
    controls.spacing = 16;
    NSStackView* sharing = [NSStackView stackViewWithViews:@[_shareButton, _copyButton, _airDropButton]];
    sharing.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    sharing.alignment = NSLayoutAttributeCenterY;
    sharing.spacing = 16;
    NSStackView* actions = [NSStackView stackViewWithViews:@[controls, sharing]];
    actions.orientation = NSUserInterfaceLayoutOrientationVertical;
    actions.alignment = NSLayoutAttributeCenterX;
    actions.spacing = 12;
    actions.translatesAutoresizingMaskIntoConstraints = NO;
    _status.translatesAutoresizingMaskIntoConstraints = NO;

    NSView* content = _window.contentView;
    [content addSubview:subtitles];
    [content addSubview:_status];
    [content addSubview:actions];
    [NSLayoutConstraint activateConstraints:@[
        [subtitles.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:34],
        [subtitles.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-34],
        [_primary.widthAnchor constraintEqualToAnchor:subtitles.widthAnchor],
        [_secondary.widthAnchor constraintEqualToAnchor:subtitles.widthAnchor],
        [subtitles.centerYAnchor constraintEqualToAnchor:content.centerYAnchor constant:-41],
        [subtitles.topAnchor constraintGreaterThanOrEqualToAnchor:content.topAnchor constant:12],
        [subtitles.bottomAnchor constraintLessThanOrEqualToAnchor:_status.topAnchor constant:-14],
        [_status.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [_status.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [_status.bottomAnchor constraintEqualToAnchor:actions.topAnchor constant:-14],
        [actions.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18],
        [actions.centerXAnchor constraintEqualToAnchor:content.centerXAnchor]
    ]];
    [_primary setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                       forOrientation:NSLayoutConstraintOrientationVertical];
    [_secondary setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                         forOrientation:NSLayoutConstraintOrientationVertical];

    [self refreshControls];
    [_window center];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)application { return YES; }

- (void)applicationWillTerminate:(NSNotification*)notification {
    _share.reset();
    [self stopWithStatus:@""];
}

- (void)refreshControls {
    BOOL installed = [NSFileManager.defaultManager fileExistsAtPath:
        [policeResources() URLByAppendingPathComponent:@"manifest.json"].path];
    _listenButton.title = _audio ? @"暂停监听" : @"开始监听";
    _listenButton.enabled = !_busy;
    _importButton.enabled = !_busy;
    _importButton.title = installed ? @"更换警用 ZIP…" : @"导入警用 ZIP…";
    _policeButton.enabled = installed && !_busy;
    _policeButton.state = installed && [NSUserDefaults.standardUserDefaults boolForKey:policeEnabledKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    _shareButton.state = _share ? NSControlStateValueOn : NSControlStateValueOff;
    _copyButton.enabled = _share != nullptr;
    _airDropButton.enabled = _share != nullptr;
}

- (void)stopWithStatus:(NSString*)status {
    ++_generation;
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    if (_audio) {
        [NSNotificationCenter.defaultCenter removeObserver:self
            name:AVAudioEngineConfigurationChangeNotification object:_audio];
        [_audio stop];
        [_audio.inputNode removeTapOnBus:0];
        _audio = nil;
    }
    _recognition.reset();
    _primary.stringValue = @"";
    _secondary.stringValue = @"";
    _status.stringValue = status;
    [self publishSharingState:status];
    [self refreshControls];
}

- (void)showError:(NSString*)message {
    _status.stringValue = message;
    [self publishSharingState:message];
}

- (void)publishSharingState:(NSString*)status {
    if (!_share) return;
    NSDictionary* frame = @{@"status": status, @"chinese": _primary.stringValue,
                            @"original": _secondary.stringValue};
    if ([_publishedFrame isEqualToDictionary:frame]) return;
    NSData* json = [NSJSONSerialization dataWithJSONObject:frame options:0 error:nullptr];
    if (json.length) {
        _share->publish(std::string(static_cast<const char*>(json.bytes), json.length));
        _publishedFrame = frame;
    }
}

- (void)shareAlert:(NSString*)message {
    NSAlert* alert = [NSAlert new];
    alert.messageText = @"共享字幕到 iPhone";
    alert.informativeText = message;
    [alert beginSheetModalForWindow:_window completionHandler:nil];
}

- (void)toggleSharing:(id)sender {
    if (_share) {
        _share.reset();
        _shareURL = nil;
        _publishedFrame = nil;
    } else {
        const auto address = lanAddress();
        if (address.empty()) {
            [self refreshControls];
            [self shareAlert:@"请让 Mac 接入和 iPhone 相同的 Wi-Fi 或路由器，然后再开启共享。"];
            return;
        }
        try {
            _share = std::make_unique<desktop::SubtitleShare>(address, NSUUID.UUID.UUIDString.UTF8String,
                loadSharePage());
            _shareURL = [NSURL URLWithString:displayText(_share->url())];
            [self publishSharingState:_audio ? @"正在监听 Mac 麦克风" : @"等待 Mac 开始监听"];
        } catch (const std::exception& ex) {
            [self shareAlert:displayText(ex.what())];
        }
    }
    [self refreshControls];
}

- (void)copySharingLink:(id)sender {
    if (!_shareURL) return;
    NSPasteboard* pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setString:_shareURL.absoluteString forType:NSPasteboardTypeString];
    _copyButton.title = @"已复制";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        self->_copyButton.title = @"复制链接";
    });
}

- (void)airDropSharingLink:(id)sender {
    if (!_shareURL) return;
    _airDrop = [NSSharingService sharingServiceNamed:NSSharingServiceNameSendViaAirDrop];
    if (![_airDrop canPerformWithItems:@[_shareURL]]) {
        [self copySharingLink:sender];
        [self shareAlert:@"链接已复制，可以发到 iPhone 后用 Safari 打开。"];
        return;
    }
    [_airDrop performWithItems:@[_shareURL]];
}

- (void)toggleListening:(id)sender {
    if (_audio) {
        [self stopWithStatus:@"已暂停"];
        return;
    }
    [self requestStart];
}

- (void)requestStart {
    if (_busy || _audio) return;
    _busy = YES;
    _status.stringValue = @"正在准备麦克风…";
    [self refreshControls];
    AVAuthorizationStatus authorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (authorization == AVAuthorizationStatusAuthorized) {
        [self prepareAudio];
    } else if (authorization == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self prepareAudio];
                else [self microphoneDenied];
            });
        }];
    } else {
        [self microphoneDenied];
    }
}

- (void)microphoneDenied {
    _busy = NO;
    [self refreshControls];
    [self showError:@"请在系统设置 → 隐私与安全性 → 麦克风中允许访问，再点击开始监听。"];
}

- (void)prepareAudio {
    AVAudioEngine* audio = [AVAudioEngine new];
    AVAudioFormat* format = [audio.inputNode outputFormatForBus:0];
    if (format.channelCount == 0 || format.sampleRate <= 0 ||
        format.commonFormat != AVAudioPCMFormatFloat32 || format.isInterleaved) {
        _busy = NO;
        [self refreshControls];
        [self showError:@"无法读取音频输入。请在系统设置 → 声音 → 输入中选择麦克风后重试。"];
        return;
    }
    int sampleRate = static_cast<int>(std::lround(format.sampleRate));
    NSURL* base = baseResources();
    NSURL* police = policeResources();
    BOOL enablePolice = [NSUserDefaults.standardUserDefaults boolForKey:policeEnabledKey];
    _status.stringValue = @"正在加载识别资源…";
    dispatch_async(_worker, ^{
        std::shared_ptr<desktop::Recognition> recognition;
        NSString* error = nil;
        NSString* policeError = nil;
        try {
            recognition = std::make_shared<desktop::Recognition>(base.fileSystemRepresentation, sampleRate);
            if (enablePolice) {
                try {
                    recognition->enablePolice(police.fileSystemRepresentation);
                } catch (const std::exception& ex) {
                    policeError = displayText(ex.what());
                }
            }
        } catch (const std::exception& ex) {
            error = displayText(ex.what());
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = NO;
            if (error) {
                [self refreshControls];
                [self showError:error];
                return;
            }
            if (policeError) [NSUserDefaults.standardUserDefaults setBool:NO forKey:policeEnabledKey];
            [self beginAudio:audio recognition:recognition];
            if (policeError && self->_audio) {
                [self showError:[@"警用库加载失败，请重新导入。" stringByAppendingString:policeError]];
                NSAlert* alert = [NSAlert new];
                alert.messageText = @"无法启用警用电台";
                alert.informativeText = policeError;
                [alert beginSheetModalForWindow:self->_window completionHandler:nil];
            }
        });
    });
}

- (void)beginAudio:(AVAudioEngine*)audio recognition:(std::shared_ptr<desktop::Recognition>)recognition {
    AVAudioInputNode* input = audio.inputNode;
    @try {
        [input installTapOnBus:0 bufferSize:2048 format:nil block:^(AVAudioPCMBuffer* buffer, AVAudioTime* time) {
            const float* const* channels = buffer.floatChannelData;
            if (channels) recognition->push(channels[0], buffer.frameLength);
        }];
    } @catch (NSException* exception) {
        [self refreshControls];
        [self showError:@"录音设备不可用，请检查系统输入设置后重试。"];
        return;
    }
    NSError* error = nil;
    if (![audio startAndReturnError:&error]) {
        [input removeTapOnBus:0];
        [self refreshControls];
        [self showError:error.localizedDescription ?: @"无法启动麦克风。"];
        return;
    }

    _audio = audio;
    _recognition = recognition;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(audioConfigurationChanged:)
        name:AVAudioEngineConfigurationChangeNotification object:audio];
    _status.stringValue = @"监听中";
    [self refreshControls];

    NSUInteger generation = ++_generation;
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _worker);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 8 * NSEC_PER_MSEC);
    __weak AppController* weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{
        NSString* error = nil;
        desktop::SubtitleFrame frame;
        try {
            frame = recognition->update(monotonicSeconds());
        } catch (const std::exception& ex) {
            error = displayText(ex.what());
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            AppController* self = weakSelf;
            if (!self || self->_generation != generation) return;
            if (error) [self stopWithStatus:error];
            else [self render:frame];
        });
    });
    dispatch_resume(_timer);
}

- (void)audioConfigurationChanged:(NSNotification*)notice {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (notice.object == self->_audio) [self stopWithStatus:@"音频输入已改变，请重新开始监听。"];
    });
}

- (void)render:(const desktop::SubtitleFrame&)frame {
    _primary.stringValue = displayText(frame.chinese.empty() ? frame.original : frame.chinese);
    _secondary.stringValue = frame.chinese.empty() ? @"" : displayText(frame.original);
    NSString* state;
    switch (frame.state) {
        case gamesub::TrackerState::LOCKED: {
            NSArray<NSString*>* names = @[@"电台节目", @"电台音乐", @"NPC 对话", @"警用电台"];
            state = frame.library < names.count ? names[frame.library] : @"识别成功";
            break;
        }
        case gamesub::TrackerState::SWITCHING: state = @"正在重新匹配"; break;
        case gamesub::TrackerState::LOST: state = @"信号丢失"; break;
        default: state = @"监听中"; break;
    }
    _status.stringValue = [NSString stringWithFormat:@"%@ · %.0f dBFS · 识别 %.0f ms",
        state, frame.levelDb, frame.stepMs];
    [self publishSharingState:state];
}

- (void)togglePolice:(id)sender {
    BOOL enable = _policeButton.state == NSControlStateValueOn;
    if (!_recognition) {
        [NSUserDefaults.standardUserDefaults setBool:enable forKey:policeEnabledKey];
        return;
    }
    _busy = YES;
    [self refreshControls];
    auto recognition = _recognition;
    NSURL* pack = policeResources();
    dispatch_async(_worker, ^{
        NSString* error = nil;
        try {
            if (enable) recognition->enablePolice(pack.fileSystemRepresentation);
            else recognition->disablePolice();
        } catch (const std::exception& ex) {
            error = displayText(ex.what());
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!error) [NSUserDefaults.standardUserDefaults setBool:enable forKey:policeEnabledKey];
            self->_busy = NO;
            [self refreshControls];
            if (error) {
                NSAlert* alert = [NSAlert new];
                alert.messageText = @"无法启用警用电台";
                alert.informativeText = error;
                [alert beginSheetModalForWindow:self->_window completionHandler:nil];
            }
        });
    });
}

- (void)importPolice:(id)sender {
    NSOpenPanel* picker = [NSOpenPanel openPanel];
    picker.allowedContentTypes = @[UTTypeZIP];
    picker.canChooseFiles = YES;
    picker.canChooseDirectories = NO;
    picker.allowsMultipleSelection = NO;
    picker.prompt = @"导入";
    [picker beginSheetModalForWindow:_window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        BOOL wasListening = self->_audio != nil;
        self->_busy = YES;
        [self stopWithStatus:@"正在导入警用电台资源，请稍候…"];
        NSURL* zip = picker.URL;
        NSURL* destination = policeResources();
        dispatch_async(self->_worker, ^{
            NSError* error = nil;
            bool installed = InstallPolicePack(zip, destination, &error);
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_busy = NO;
                if (installed) [NSUserDefaults.standardUserDefaults setBool:YES forKey:policeEnabledKey];
                [self refreshControls];
                if (installed) self->_status.stringValue = @"警用电台已导入";
                else {
                    NSAlert* alert = [NSAlert new];
                    alert.messageText = @"导入失败";
                    alert.informativeText = error.localizedDescription ?: @"无法读取警用电台资源包。";
                    [alert beginSheetModalForWindow:self->_window completionHandler:nil];
                    self->_status.stringValue = @"导入失败";
                }
                if (wasListening) [self requestStart];
            });
        });
    }];
}

@end

int main(int argc, const char* argv[]) {
    @autoreleasepool {
        if (argc > 1 && std::strcmp(argv[1], "--verify-packs") == 0) {
            try {
                desktop::Recognition recognition(baseResources().fileSystemRepresentation, 48000);
                verifySharing();
                if (argc > 2) recognition.enablePolice(argv[2]);
                recognition.update(monotonicSeconds());
                if (argc > 2) recognition.disablePolice();
                std::puts("Bundled packs and local subtitle sharing verified");
                return 0;
            } catch (const std::exception& ex) {
                std::fprintf(stderr, "%s\n", ex.what());
                return 1;
            }
        }
        NSApplication* app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppController* controller = [AppController new];
        app.delegate = controller;
        [app run];
    }
    return 0;
}
