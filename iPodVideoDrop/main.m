#import <Cocoa/Cocoa.h>

@interface DropView : NSView
@property(nonatomic, copy) void (^handler)(NSArray<NSURL *> *urls);
@property(nonatomic) BOOL highlighted;
@end

typedef NS_ENUM(NSInteger, ItemState) { ItemWaiting, ItemConverting, ItemDone, ItemFailed };

@interface QueueItem : NSObject
@property(nonatomic,strong) NSURL *url;
@property(nonatomic) ItemState state;
@property(nonatomic,copy) NSString *detail;
@end

@interface AppController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic,strong) NSWindow *window;
@property(nonatomic,strong) NSTextField *deviceLabel;
@property(nonatomic,strong) NSTextField *pathField;
@property(nonatomic,strong) NSTextField *statusLabel;
@property(nonatomic,strong) NSTextField *queueEmptyLabel;
@property(nonatomic,strong) NSProgressIndicator *progress;
@property(nonatomic,strong) NSTableView *queueTable;
@property(nonatomic,strong) DropView *drop;
// Main thread only.
@property(nonatomic,strong) NSMutableArray<QueueItem*> *queue;
@property(nonatomic) BOOL converting;
@property(nonatomic) BOOL installing;
@property(nonatomic) BOOL askingInstall;
@property(nonatomic) BOOL quitting;
// Shared with the worker thread; guarded by @synchronized(self).
@property(nonatomic,strong) NSTask *currentTask;
@property(nonatomic,strong) NSTask *installTask;
@property(nonatomic) BOOL cancelled;
@end

@implementation QueueItem
@end

@implementation DropView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        self.wantsLayer=YES;
    }
    return self;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    (void)sender;
    self.highlighted=YES;
    [self setNeedsDisplay:YES];
    return NSDragOperationCopy;
}
- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    self.highlighted=NO;
    [self setNeedsDisplay:YES];
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.highlighted=NO;
    [self setNeedsDisplay:YES];
    NSArray<NSURL*> *urls=[sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    if(urls.count && self.handler) self.handler(urls);
    return urls.count>0;
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect r=NSInsetRect(self.bounds,1,1);
    NSBezierPath *p=[NSBezierPath bezierPathWithRoundedRect:r xRadius:22 yRadius:22];
    NSColor *fill=self.highlighted ? [NSColor colorWithCalibratedRed:0.92 green:0.96 blue:1 alpha:1] : [NSColor colorWithCalibratedWhite:0.985 alpha:1];
    [fill setFill];
    [p fill];
    [[NSColor colorWithCalibratedRed:0.95 green:0.72 blue:0.08 alpha:1] setStroke];
    p.lineWidth=self.highlighted?2:1;
    [p stroke];
    NSDictionary *a=@{NSFontAttributeName:[NSFont systemFontOfSize:25 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:NSColor.labelColor};
    NSDictionary *b=@{NSFontAttributeName:[NSFont systemFontOfSize:14],NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
    NSString *t=@"Drop videos here";
    NSString *s=@"Conversion starts automatically · iPod nano 7 Movie format";
    NSSize ta=[t sizeWithAttributes:a], tb=[s sizeWithAttributes:b];
    [t drawAtPoint:NSMakePoint(NSMidX(self.bounds)-ta.width/2,NSMidY(self.bounds)+10) withAttributes:a];
    [s drawAtPoint:NSMakePoint(NSMidX(self.bounds)-tb.width/2,NSMidY(self.bounds)-20) withAttributes:b];
}
@end

@implementation AppController
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    self.queue=[NSMutableArray array];
    [self buildMenu];
    [self buildUI];
    [self checkTools];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)s { (void)s; return YES; }

// Closing the window quits the app, so a busy window asks the same question as Quit does.
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    if(!self.converting && !self.installing) return YES;
    [NSApp terminate:nil];
    return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)s {
    (void)s;
    if(self.quitting) return NSTerminateLater;
    if(!self.converting && !self.installing) return NSTerminateNow;

    NSAlert *a=[NSAlert new];
    a.alertStyle=NSAlertStyleWarning;
    if(self.converting){
        NSUInteger waiting=0;
        for(QueueItem *q in self.queue) if(q.state==ItemWaiting) waiting++;
        a.messageText=@"A conversion is still running";
        NSString *rest=waiting==0 ? @"" : [NSString stringWithFormat:@" %lu more file%@ in the queue will not be converted.",(unsigned long)waiting,waiting==1?@"":@"s"];
        a.informativeText=[NSString stringWithFormat:@"Quitting stops it and deletes the unfinished copy.%@ Files that are already done are kept.",rest];
        [a addButtonWithTitle:@"Keep Converting"];
    } else {
        a.messageText=@"The required tools are still being installed";
        a.informativeText=@"Quitting stops the installation. You will be asked to install them again on the next launch.";
        [a addButtonWithTitle:@"Keep Installing"];
    }
    [a addButtonWithTitle:@"Stop and Quit"];
    if([a runModal]!=NSAlertSecondButtonReturn) return NSTerminateCancel;
    // The work may have finished while the question was on screen.
    if(!self.converting && !self.installing) return NSTerminateNow;

    self.quitting=YES;
    self.statusLabel.textColor=NSColor.secondaryLabelColor;
    self.statusLabel.stringValue=@"Stopping…";
    [self stopTasks];
    return NSTerminateLater;
}

// Asks the running tools to stop (ffmpeg, AtomicParsley, brew) and kills whatever ignores the request.
- (void)stopTasks {
    NSMutableArray<NSTask*> *tasks=[NSMutableArray array];
    @synchronized(self){
        self.cancelled=YES;
        if(self.currentTask) [tasks addObject:self.currentTask];
        if(self.installTask) [tasks addObject:self.installTask];
    }
    for(NSTask *t in tasks) if(t.isRunning) [t terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(3*NSEC_PER_SEC)),dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        for(NSTask *t in tasks) if(t.isRunning) kill(t.processIdentifier,SIGKILL);
    });
}

- (void)finishQuitIfIdle {
    if(self.quitting && !self.converting && !self.installing) [NSApp replyToApplicationShouldTerminate:YES];
}

- (void)buildMenu {
    NSMenu *main=[[NSMenu alloc]initWithTitle:@"Main Menu"];
    NSMenuItem *item=[[NSMenuItem alloc]initWithTitle:@"iPod Video Drop" action:nil keyEquivalent:@""];
    NSMenu *menu=[[NSMenu alloc]initWithTitle:@"iPod Video Drop"];
    [menu addItemWithTitle:@"About iPod Video Drop" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit=[[NSMenuItem alloc]initWithTitle:@"Quit iPod Video Drop" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.keyEquivalentModifierMask=NSEventModifierFlagCommand;
    [menu addItem:quit];
    item.submenu=menu;
    [main addItem:item];
    [NSApp setMainMenu:main];
}

- (void)buildUI {
    CGFloat w=700,h=660;
    self.window=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,w,h)
                                           styleMask:(NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable)
                                             backing:NSBackingStoreBuffered defer:NO];
    self.window.title=@"iPod Video Drop";
    self.window.minSize=NSMakeSize(620,500);
    self.window.delegate=self;
    NSView *c=self.window.contentView;

    self.deviceLabel=[NSTextField labelWithString:@"●  iPod nano 7 Movie Converter"];
    self.deviceLabel.frame=NSMakeRect(32,h-58,w-64,26);
    self.deviceLabel.font=[NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    self.deviceLabel.textColor=NSColor.secondaryLabelColor;
    [c addSubview:self.deviceLabel];

    NSTextField *send=[NSTextField labelWithString:@"Output"];
    send.frame=NSMakeRect(32,h-105,70,28);
    send.font=[NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    [c addSubview:send];

    self.pathField=[NSTextField textFieldWithString:@"Same folder as original · _iPod.m4v"];
    self.pathField.frame=NSMakeRect(105,h-108,w-225,34);
    self.pathField.editable=NO;
    self.pathField.textColor=NSColor.secondaryLabelColor;
    [c addSubview:self.pathField];

    NSButton *info=[NSButton buttonWithTitle:@"Movie" target:self action:@selector(showInfo:)];
    info.frame=NSMakeRect(w-110,h-109,82,36);
    [c addSubview:info];

    self.drop=[[DropView alloc]initWithFrame:NSMakeRect(32,270,w-64,h-395)];
    __weak AppController *weak=self;
    self.drop.handler=^(NSArray<NSURL*> *u){ [weak enqueueURLs:u]; };
    [c addSubview:self.drop];

    // The queue: every dropped file with its state, also while a conversion is running.
    NSScrollView *scroll=[[NSScrollView alloc]initWithFrame:NSMakeRect(32,108,w-64,148)];
    scroll.borderType=NSBezelBorder;
    scroll.hasVerticalScroller=YES;
    scroll.autohidesScrollers=YES;
    self.queueTable=[[NSTableView alloc]initWithFrame:scroll.bounds];
    self.queueTable.headerView=nil;
    self.queueTable.rowHeight=22;
    self.queueTable.usesAlternatingRowBackgroundColors=YES;
    self.queueTable.columnAutoresizingStyle=NSTableViewLastColumnOnlyAutoresizingStyle;
    self.queueTable.focusRingType=NSFocusRingTypeNone;
    NSTableColumn *fileColumn=[[NSTableColumn alloc]initWithIdentifier:@"file"];
    fileColumn.width=380;
    fileColumn.editable=NO;
    NSTableColumn *stateColumn=[[NSTableColumn alloc]initWithIdentifier:@"state"];
    stateColumn.width=230;
    stateColumn.editable=NO;
    [self.queueTable addTableColumn:fileColumn];
    [self.queueTable addTableColumn:stateColumn];
    self.queueTable.dataSource=self;
    self.queueTable.delegate=self;
    scroll.documentView=self.queueTable;
    [c addSubview:scroll];

    self.queueEmptyLabel=[NSTextField labelWithString:@"Queue is empty · files dropped during a conversion wait here"];
    self.queueEmptyLabel.frame=NSMakeRect(32,172,w-64,20);
    self.queueEmptyLabel.alignment=NSTextAlignmentCenter;
    self.queueEmptyLabel.font=[NSFont systemFontOfSize:12];
    self.queueEmptyLabel.textColor=NSColor.tertiaryLabelColor;
    [c addSubview:self.queueEmptyLabel];

    self.progress=[[NSProgressIndicator alloc]initWithFrame:NSMakeRect(72,84,w-144,8)];
    self.progress.indeterminate=NO;
    self.progress.minValue=0;
    self.progress.maxValue=1;
    self.progress.doubleValue=0;
    self.progress.style=NSProgressIndicatorStyleBar;
    [c addSubview:self.progress];

    self.statusLabel=[NSTextField labelWithString:@"Ready · drop video files"];
    self.statusLabel.frame=NSMakeRect(32,48,w-64,26);
    self.statusLabel.alignment=NSTextAlignmentCenter;
    self.statusLabel.font=[NSFont systemFontOfSize:13];
    self.statusLabel.textColor=NSColor.secondaryLabelColor;
    self.statusLabel.lineBreakMode=NSLineBreakByTruncatingMiddle;
    [c addSubview:self.statusLabel];

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)showInfo:(id)sender {
    (void)sender;
    NSAlert *a=[NSAlert new];
    a.messageText=@"Movie metadata";
    a.informativeText=@"Output is .m4v with H.264 + AAC. AtomicParsley writes stik=value=9, which is Movie metadata.";
    [a runModal];
}

- (NSString *)tool:(NSString *)name {
    NSArray *p=@[[@"/opt/homebrew/bin/" stringByAppendingString:name],[@"/usr/local/bin/" stringByAppendingString:name],[@"/usr/bin/" stringByAppendingString:name]];
    for(NSString *x in p) if([[NSFileManager defaultManager] isExecutableFileAtPath:x]) return x;
    return nil;
}

- (BOOL)toolsReady {
    return [self tool:@"ffmpeg"] && [self tool:@"AtomicParsley"];
}

- (void)showToolsReady {
    self.deviceLabel.stringValue=@"●  Ready · FFmpeg + Movie metadata";
    self.deviceLabel.textColor=NSColor.systemGreenColor;
}

// Nothing is installed without a yes: the missing tools are named and the user decides.
- (void)checkTools {
    if([self toolsReady]){ [self showToolsReady]; return; }
    if(self.installing || self.askingInstall) return;
    self.deviceLabel.stringValue=@"●  FFmpeg / AtomicParsley missing";
    self.deviceLabel.textColor=NSColor.systemRedColor;
    if(![self tool:@"brew"]){
        self.statusLabel.stringValue=@"Install Homebrew (brew.sh), then relaunch";
        return;
    }
    NSAlert *a=[NSAlert new];
    a.messageText=@"Install FFmpeg and AtomicParsley?";
    a.informativeText=@"iPod Video Drop converts video with these two free tools, and they are not on this Mac yet. They can be installed with Homebrew (brew install ffmpeg atomicparsley). This downloads a few hundred megabytes and can take several minutes.";
    [a addButtonWithTitle:@"Install"];
    [a addButtonWithTitle:@"Not Now"];
    self.askingInstall=YES;
    [a beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r){
        self.askingInstall=NO;
        if(r==NSAlertFirstButtonReturn) [self installTools];
        else self.statusLabel.stringValue=@"Tools not installed · drop a file to be asked again";
    }];
}

// Runs brew in the background and shows what it is doing, line by line.
- (void)installTools {
    NSString *brew=[self tool:@"brew"];
    if(!brew || self.installing) return;
    NSTask *t=[NSTask new];
    t.executableURL=[NSURL fileURLWithPath:brew];
    t.arguments=@[@"install",@"ffmpeg",@"atomicparsley"];
    NSPipe *p=[NSPipe pipe];
    t.standardOutput=p;
    t.standardError=p;
    __block NSString *lastLine=nil;   // main thread only
    p.fileHandleForReading.readabilityHandler=^(NSFileHandle *h){
        NSData *d=h.availableData;
        if(d.length==0){ h.readabilityHandler=nil; return; }
        NSString *text=[[NSString alloc]initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        NSString *line=nil;
        for(NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]){
            NSString *trim=[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if([trim hasPrefix:@"==> "]) trim=[trim substringFromIndex:4];
            if(trim.length) line=trim;
        }
        if(!line) return;
        dispatch_async(dispatch_get_main_queue(),^{
            lastLine=line;
            if(self.installing && !self.quitting) self.statusLabel.stringValue=[@"Homebrew · " stringByAppendingString:line];
        });
    };
    t.terminationHandler=^(NSTask *done){
        BOOL ok=done.terminationStatus==0;
        dispatch_async(dispatch_get_main_queue(),^{
            @synchronized(self){ self.installTask=nil; }
            self.installing=NO;
            [self.progress stopAnimation:nil];
            self.progress.indeterminate=NO;
            self.progress.doubleValue=0;
            if(self.quitting){ [self finishQuitIfIdle]; return; }
            if(ok && [self toolsReady]){
                [self showToolsReady];
                self.statusLabel.stringValue=@"Ready · drop video files";
            } else {
                self.deviceLabel.stringValue=@"●  FFmpeg / AtomicParsley missing";
                self.deviceLabel.textColor=NSColor.systemRedColor;
                self.statusLabel.stringValue=[NSString stringWithFormat:@"Installation failed · %@",lastLine ?: @"brew gave no output"];
            }
        });
    };
    NSError *e=nil;
    if(![t launchAndReturnError:&e]){
        self.statusLabel.stringValue=[NSString stringWithFormat:@"Could not start Homebrew · %@",e.localizedDescription ?: @"unknown error"];
        return;
    }
    @synchronized(self){ self.installTask=t; }
    self.installing=YES;
    self.deviceLabel.stringValue=@"●  Installing FFmpeg + AtomicParsley…";
    self.deviceLabel.textColor=NSColor.systemOrangeColor;
    self.statusLabel.textColor=NSColor.secondaryLabelColor;
    self.statusLabel.stringValue=@"Homebrew · starting…";
    self.progress.indeterminate=YES;
    [self.progress startAnimation:nil];
}

- (BOOL)run:(NSString *)exe args:(NSArray<NSString*> *)args output:(NSString **)output {
    NSTask *t=[NSTask new];
    t.executableURL=[NSURL fileURLWithPath:exe];
    t.arguments=args;
    NSPipe *p=[NSPipe pipe];
    t.standardOutput=p;
    t.standardError=p;
    // Registered under the lock so a quit either sees the task and stops it, or stops it from starting.
    @synchronized(self){
        if(self.cancelled){
            if(output) *output=@"Cancelled";
            return NO;
        }
        NSError *e=nil;
        if(![t launchAndReturnError:&e]){
            if(output) *output=e.localizedDescription ?: @"Could not start tool";
            return NO;
        }
        self.currentTask=t;
    }
    NSData *data=[[p fileHandleForReading] readDataToEndOfFile];
    [t waitUntilExit];
    @synchronized(self){ self.currentTask=nil; }
    NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if(!text) text=[[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if(output) *output=text ?: @"";
    return t.terminationStatus==0;
}

- (NSString *)usefulError:(NSString *)text {
    if(text.length==0) return @"No diagnostic output";
    NSArray<NSString*> *lines=[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSMutableArray<NSString*> *nonempty=[NSMutableArray array];
    for(NSString *line in lines){
        NSString *trim=[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(trim.length>0 && ![trim hasPrefix:@"ffmpeg version"] && ![trim hasPrefix:@"built with"] && ![trim hasPrefix:@"configuration:"] && ![trim hasPrefix:@"libav"]) [nonempty addObject:trim];
    }
    if(nonempty.count==0) return @"Unknown conversion error";
    NSUInteger start=nonempty.count>2 ? nonempty.count-2 : 0;
    return [[nonempty subarrayWithRange:NSMakeRange(start, nonempty.count-start)] componentsJoinedByString:@" · "];
}

- (BOOL)isVerticalVideo:(NSString *)input {
    NSString *ffprobe=[self tool:@"ffprobe"];
    if(!ffprobe) return NO;

    NSString *probeOutput=nil;
    BOOL ok=[self run:ffprobe
                 args:@[@"-v",@"error",
                        @"-select_streams",@"v:0",
                        @"-show_entries",@"stream=width,height:stream_side_data=rotation:stream_tags=rotate",
                        @"-of",@"default=nw=1", input]
               output:&probeOutput];
    if(!ok) return NO;

    // Phone clips are usually stored landscape with a 90° rotation flag; FFmpeg
    // applies that rotation while decoding, so judge by the displayed size.
    NSInteger width=0, height=0, rotation=0;
    for(NSString *line in [probeOutput componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]){
        if([line hasPrefix:@"width="]) width=[line substringFromIndex:6].integerValue;
        else if([line hasPrefix:@"height="]) height=[line substringFromIndex:7].integerValue;
        else if([line hasPrefix:@"rotation="]) rotation=[line substringFromIndex:9].integerValue;
        else if([line hasPrefix:@"TAG:rotate="] && rotation==0) rotation=[line substringFromIndex:11].integerValue;
    }
    if(labs(rotation)%180==90){ NSInteger t=width; width=height; height=t; }
    return width>0 && height>width;
}

- (NSArray<NSString*> *)ffmpegArgsForInput:(NSString *)input output:(NSString *)output {
    BOOL vertical=[self isVerticalVideo:input];

    // Portrait video: rotate 90° counter-clockwise (to the left),
    // then scale to the iPod-compatible frame.
    NSString *filter = vertical
        ? @"transpose=2,scale=640:480:force_original_aspect_ratio=decrease:force_divisible_by=2"
        : @"scale=640:480:force_original_aspect_ratio=decrease:force_divisible_by=2";

    return @[
        @"-hide_banner", @"-loglevel", @"error", @"-nostdin", @"-y",
        @"-i", input,
        @"-map", @"0:v:0", @"-map", @"0:a:0?", @"-sn", @"-dn",
        @"-map_metadata", @"-1", @"-map_chapters", @"-1",
        @"-vf", filter,
        @"-r", @"30", @"-fps_mode", @"cfr",
        @"-c:v", @"libx264", @"-preset", @"medium", @"-crf", @"21",
        @"-profile:v", @"baseline", @"-level:v", @"3.0", @"-pix_fmt", @"yuv420p",
        @"-c:a", @"aac", @"-aac_pns", @"0", @"-b:a", @"160k", @"-ac", @"2", @"-ar", @"44100",
        @"-movflags", @"+faststart", @"-f", @"ipod", output
    ];
}

- (BOOL)writeMovieMetadata:(NSString *)path error:(NSString **)errorText {
    NSString *ap=[self tool:@"AtomicParsley"];
    NSString *out=nil;
    BOOL ok=[self run:ap args:@[path,@"--metaEnema",@"--stik",@"value=9",@"--overWrite"] output:&out];
    if(ok) return YES;
    NSString *firstError=[self usefulError:out];
    ok=[self run:ap args:@[path,@"--metaEnema",@"--stik",@"Movie",@"--overWrite"] output:&out];
    if(ok) return YES;
    if(errorText) *errorText=[NSString stringWithFormat:@"AtomicParsley: %@", firstError];
    return NO;
}

// The unfinished output, plus the scratch copy AtomicParsley keeps beside it while rewriting
// (<name>-temp-<number>.m4v) when it is stopped halfway.
- (void)removePartialFiles:(NSString *)tmp {
    NSFileManager *fm=NSFileManager.defaultManager;
    [fm removeItemAtPath:tmp error:nil];
    NSString *dir=tmp.stringByDeletingLastPathComponent;
    NSString *prefix=[tmp.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@"-temp-"];
    for(NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]){
        if([name hasPrefix:prefix]) [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
    }
}

- (BOOL)isCancelled {
    @synchronized(self){ return self.cancelled; }
}

// Worker thread. Converts one file; on failure or cancellation nothing unfinished stays on disk.
- (BOOL)convertFile:(NSURL *)u error:(NSString **)errorText {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *base=[[u URLByDeletingPathExtension] path];
    NSString *out=[base stringByAppendingString:@"_iPod.m4v"];
    NSString *tmp=[base stringByAppendingString:@"_iPod.tmp.m4v"];
    [self removePartialFiles:tmp];

    NSString *diagnostic=nil;
    BOOL ok=[self run:[self tool:@"ffmpeg"] args:[self ffmpegArgsForInput:u.path output:tmp] output:&diagnostic];
    if(ok){
        NSString *metaError=nil;
        ok=[self writeMovieMetadata:tmp error:&metaError];
        if(!ok) diagnostic=metaError;
    }
    if(ok && ![self isCancelled]){
        // Replace an earlier _iPod.m4v only once the new one is complete.
        NSError *moveError=nil;
        [fm removeItemAtPath:out error:nil];
        ok=[fm moveItemAtPath:tmp toPath:out error:&moveError];
        if(!ok) diagnostic=moveError.localizedDescription;
    } else if(ok){
        ok=NO;
    }
    if(!ok){
        [self removePartialFiles:tmp];
        if(errorText) *errorText=[self isCancelled] ? @"Stopped" : [self usefulError:diagnostic ?: @""];
    }
    return ok;
}

- (void)reloadQueue {
    [self.queueTable reloadData];
    self.queueEmptyLabel.hidden=self.queue.count>0;
    NSUInteger finished=0;
    NSInteger current=-1;
    for(NSUInteger i=0;i<self.queue.count;i++){
        ItemState st=self.queue[i].state;
        if(st==ItemDone || st==ItemFailed) finished++;
        if(st==ItemConverting) current=(NSInteger)i;
    }
    self.progress.doubleValue=self.queue.count ? (double)finished/(double)self.queue.count : 0;
    if(current>=0) [self.queueTable scrollRowToVisible:current];
}

// Files dropped at any moment join the queue; a running conversion just carries on to them.
- (void)enqueueURLs:(NSArray<NSURL*> *)urls {
    if(urls.count==0 || self.quitting) return;
    if(![self toolsReady]){
        if(self.installing) self.statusLabel.stringValue=@"Tools are still installing · drop the files again when it finishes";
        else [self checkTools];
        return;
    }
    if(!self.converting){
        // A new batch: the results of the previous one leave the list.
        [self.queue removeAllObjects];
        self.statusLabel.textColor=NSColor.secondaryLabelColor;
    }
    NSUInteger added=0;
    for(NSURL *u in urls){
        if(!u.isFileURL) continue;
        BOOL pending=NO;
        for(QueueItem *q in self.queue){
            if((q.state==ItemWaiting || q.state==ItemConverting) && [q.url.path isEqualToString:u.path]){ pending=YES; break; }
        }
        if(pending) continue;
        QueueItem *item=[QueueItem new];
        item.url=u;
        item.state=ItemWaiting;
        [self.queue addObject:item];
        added++;
    }
    [self reloadQueue];
    if(added==0) return;
    if(self.converting) [self showConvertingStatus];
    else [self startNext];
}

- (void)showConvertingStatus {
    NSUInteger finished=0;
    QueueItem *current=nil;
    for(QueueItem *q in self.queue){
        if(q.state==ItemDone || q.state==ItemFailed) finished++;
        if(q.state==ItemConverting) current=q;
    }
    if(!current || self.quitting) return;
    self.statusLabel.stringValue=[NSString stringWithFormat:@"Converting %@… (%lu of %lu)",current.url.lastPathComponent,(unsigned long)(finished+1),(unsigned long)self.queue.count];
}

- (void)startNext {
    QueueItem *item=nil;
    if(![self isCancelled]){
        for(QueueItem *q in self.queue) if(q.state==ItemWaiting){ item=q; break; }
    }
    if(!item){
        self.converting=NO;
        [self queueFinished];
        return;
    }
    self.converting=YES;
    item.state=ItemConverting;
    [self reloadQueue];
    [self showConvertingStatus];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSString *reason=nil;
        BOOL ok=[self convertFile:item.url error:&reason];
        dispatch_async(dispatch_get_main_queue(),^{
            item.state=ok ? ItemDone : ItemFailed;
            item.detail=reason;
            [self reloadQueue];
            [self startNext];
        });
    });
}

- (void)queueFinished {
    if(self.quitting){ [self finishQuitIfIdle]; return; }
    NSUInteger done=0, failed=0;
    QueueItem *firstFailure=nil;
    for(QueueItem *q in self.queue){
        if(q.state==ItemDone) done++;
        else if(q.state==ItemFailed){ failed++; if(!firstFailure) firstFailure=q; }
    }
    if(failed==0){
        self.statusLabel.stringValue=[NSString stringWithFormat:@"Done · %lu file%@ → .m4v · Movie (stik=9)",(unsigned long)done,done==1?@"":@"s"];
        self.statusLabel.textColor=NSColor.systemGreenColor;
    } else {
        self.statusLabel.stringValue=[NSString stringWithFormat:@"%lu failed · %@ — %@",(unsigned long)failed,firstFailure.url.lastPathComponent,firstFailure.detail ?: @"See source format"];
        self.statusLabel.textColor=NSColor.systemRedColor;
    }
}

#pragma mark Queue list

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)self.queue.count;
}

- (NSString *)stateTextForItem:(QueueItem *)item {
    switch(item.state){
        case ItemWaiting: return @"Waiting";
        case ItemConverting: return @"Converting…";
        case ItemDone: return @"Done";
        case ItemFailed: return item.detail.length ? [@"Failed · " stringByAppendingString:item.detail] : @"Failed";
    }
    return @"";
}

- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    (void)tableView;
    if(row<0 || (NSUInteger)row>=self.queue.count) return nil;
    QueueItem *item=self.queue[(NSUInteger)row];
    BOOL isFile=[column.identifier isEqualToString:@"file"];
    NSColor *color=NSColor.secondaryLabelColor;
    if(isFile) color=item.state==ItemWaiting ? NSColor.secondaryLabelColor : NSColor.labelColor;
    else if(item.state==ItemConverting) color=NSColor.controlAccentColor;
    else if(item.state==ItemDone) color=NSColor.systemGreenColor;
    else if(item.state==ItemFailed) color=NSColor.systemRedColor;
    NSMutableParagraphStyle *style=[NSMutableParagraphStyle new];
    style.lineBreakMode=isFile ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
    NSString *text=isFile ? item.url.lastPathComponent : [self stateTextForItem:item];
    return [[NSAttributedString alloc]initWithString:text ?: @"" attributes:@{
        NSForegroundColorAttributeName:color,
        NSFontAttributeName:[NSFont systemFontOfSize:12 weight:(item.state==ItemConverting && isFile) ? NSFontWeightSemibold : NSFontWeightRegular],
        NSParagraphStyleAttributeName:style}];
}

- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row {
    (void)tableView; (void)row;
    return NO;
}

- (NSString *)tableView:(NSTableView *)tableView toolTipForCell:(NSCell *)cell rect:(NSRectPointer)rect tableColumn:(NSTableColumn *)column row:(NSInteger)row mouseLocation:(NSPoint)mouseLocation {
    (void)tableView; (void)cell; (void)rect; (void)column; (void)mouseLocation;
    if(row<0 || (NSUInteger)row>=self.queue.count) return nil;
    QueueItem *item=self.queue[(NSUInteger)row];
    return [NSString stringWithFormat:@"%@\n%@",item.url.path,[self stateTextForItem:item]];
}
@end

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        NSApplication *app=[NSApplication sharedApplication];
        AppController *delegate=[AppController new];
        app.delegate=delegate;
        return NSApplicationMain(argc,argv);
    }
}
