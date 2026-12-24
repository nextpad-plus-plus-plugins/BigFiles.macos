// BigFiles — macOS port
// Original Windows plugin: "BigFiles" by Claudio Olmi (GPL v2+, Copyright 2020).
// https://github.com/snobu/BigFiles  (npp-plugins template by Don Ho)
//
// Preview / page through VERY large files by loading them in small chunks
// (default ~100 KB per "page") instead of opening the whole file, so huge files
// open instantly. The chunk-loading logic is ported verbatim from the Windows
// source (FileTracker.cpp / v3.cpp / Configuration.cpp / libmagic_alike.cpp);
// only the platform layer changes:
//
//   Win32 IFileOpenDialog              -> NSOpenPanel
//   ::SendMessage(scintilla, SCI_*)    -> nppData._sendMessage(sci, SCI_*, …)
//   ::SendMessage(npp, NPPM_*)         -> nppData._sendMessage(nppData._nppHandle, …)
//   GetPrivateProfileInt / INI         -> tiny hand parser over bigfile.conf
//   HBITMAP toolbar icons (5x)         -> NPPM_ADDTOOLBARICON_FORDARKMODE + PNGs
//   NPPM_SETSTATUSBAR page readout     -> floating AppKit "paging" panel (host
//                                         NPPM_SETSTATUSBAR is a no-op on macOS)
//
// File offsets use unsigned long long / std::streamoff end-to-end so multi-GB
// files page correctly (no 32-bit truncation).
//
// HOST NOTES (no host change):
//   * Trackers are pruned on NPPN_FILECLOSED (the host fires it on every
//     version we support), exactly like the Windows build; buffer ids are
//     editor POINTERS on macOS, so they are kept as intptr_t end-to-end and a
//     recycled pointer additionally overwrites any stale tracker on open.
//   * Hosts >= 1.1.4 honour _pShKey (Cmd/Ctrl chords), but the original
//     Alt+←/→/↑/↓ page shortcuts collide with macOS word/line motion — so no
//     default shortcuts are bound; navigation is via the toolbar, menu, and
//     the floating paging panel (Prev / Next / Start / End buttons).

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <dlfcn.h>
#include <cmath>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

// Scintilla message ids the host header may not export by name.
#ifndef SCI_SETTEXT
#define SCI_SETTEXT        2181
#endif
#ifndef SCI_APPENDTEXT
#define SCI_APPENDTEXT     2282
#endif
#ifndef SCI_CLEARALL
#define SCI_CLEARALL       2004
#endif
#ifndef SCI_GOTOLINE
#define SCI_GOTOLINE       2024
#endif
#ifndef SCI_GETLINECOUNT
#define SCI_GETLINECOUNT   2154
#endif
#ifndef SCI_SETREADONLY
#define SCI_SETREADONLY    2171
#endif
#ifndef SCI_EMPTYUNDOBUFFER
#define SCI_EMPTYUNDOBUFFER 2175
#endif
#ifndef SCI_SETSAVEPOINT
#define SCI_SETSAVEPOINT   2014
#endif

#ifndef IDM_FILE_NEW
#define IDM_FILE_NEW 41001
#endif

typedef unsigned long long u64;

static const char *PLUGIN_NAME = "BigFiles";
static const int   nbFunc      = 7;
static const int   DEFAULT_PAGE_SIZE = 100000;   // matches Windows default (100 KB)

// ── Command indices (mirror the Windows commandMenuInit order) ───────────────
enum {
    CMD_OPEN = 0,   // Open BigFile
    CMD_BACK,       // Backward  (page--)
    CMD_FORWARD,    // Forward   (page++)
    CMD_START,      // Move to Start
    CMD_END,        // Move to End
    CMD_SEP,        // ---
    CMD_CONFIG      // Change Config
};

namespace {

NppData  nppData;
FuncItem funcItem[nbFunc];

// ─────────────────────────────────────────────────────────────────────────────
//  libmagic_alike — first-bytes file-signature sniff (ported verbatim)
// ─────────────────────────────────────────────────────────────────────────────
#define MAX_SIGNATURE_BYTES 10

struct FileType { const char *name; const unsigned char *pat; unsigned len; };

// Signatures from the Windows libmagic_alike.cpp (ZIP/PDF/EXE/Video/JPG).
static const unsigned char SIG_ZIP[] = {0x50,0x4B,0x03,0x04};
static const unsigned char SIG_PDF[] = {0x25,0x50,0x44,0x46,0x2D};
static const unsigned char SIG_EXE[] = {0x4D,0x5A};
static const unsigned char SIG_VID[] = {0x00,0x00,0x00,0x18};
static const unsigned char SIG_JPG[] = {0xFF,0xD8,0xFF};

static const FileType kFileTypes[] = {
    {"ZIP",        SIG_ZIP, 4},
    {"PDF",        SIG_PDF, 5},
    {"Executable", SIG_EXE, 2},
    {"Video",      SIG_VID, 4},
    {"JPG Image",  SIG_JPG, 3},
};

// Returns the type name, or nullptr if no signature matches (i.e. treat as text).
const char *libmagicAlike(const unsigned char *buf, unsigned avail) {
    for (const FileType &ft : kFileTypes) {
        if (ft.len > avail) continue;
        if (memcmp(buf, ft.pat, ft.len) == 0) return ft.name;
    }
    return nullptr;
}

// ─────────────────────────────────────────────────────────────────────────────
//  Configuration — bigfile.conf in NPPM_GETPLUGINSCONFIGDIR  (ported)
// ─────────────────────────────────────────────────────────────────────────────
struct Configuration {
    int         page_size_bytes  = DEFAULT_PAGE_SIZE;
    std::string confFileNameFull;

    void resolveDir() {
        char dir[2048] = {0};
        nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                             (uintptr_t)sizeof(dir), (intptr_t)dir);
        confFileNameFull = std::string(dir) + "/bigfile.conf";
    }

    void writeDefaultIfMissing() {
        std::ifstream probe(confFileNameFull.c_str());
        if (probe.good()) return;
        probe.close();
        std::ofstream f(confFileNameFull.c_str());
        if (f) {
            f << "[BigFiles]\n"
                 "page_size_bytes=100000\n"
                 "isAdmin_warnings=0\n"
                 "BinaryFileType_warnings=1\n";
        }
    }

    // Minimal INI read: pull page_size_bytes from the [BigFiles] section.
    void load() {
        writeDefaultIfMissing();
        std::ifstream f(confFileNameFull.c_str());
        if (!f) return;
        std::string line;
        bool inSection = false;
        while (std::getline(f, line)) {
            // trim CR / whitespace
            while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t'))
                line.pop_back();
            size_t s = line.find_first_not_of(" \t");
            if (s == std::string::npos) continue;
            line = line.substr(s);
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line[0] == '[') { inSection = (line == "[BigFiles]"); continue; }
            if (!inSection) continue;
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string key = line.substr(0, eq);
            std::string val = line.substr(eq + 1);
            while (!key.empty() && (key.back() == ' ' || key.back() == '\t')) key.pop_back();
            size_t vs = val.find_first_not_of(" \t");
            if (vs != std::string::npos) val = val.substr(vs);
            if (key == "page_size_bytes") {
                long v = strtol(val.c_str(), nullptr, 10);
                if (v > 0) page_size_bytes = (int)v;
            }
        }
    }

    int getPageSizeBytes() const { return page_size_bytes; }
};

Configuration gConfig;
intptr_t      gConfigBufferID = 0;   // bufferID of the opened bigfile.conf tab

// ─────────────────────────────────────────────────────────────────────────────
//  Scintilla / Npp helpers
// ─────────────────────────────────────────────────────────────────────────────
NppHandle currentScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == 0) return nppData._scintillaMainHandle;
    if (which == 1) return nppData._scintillaSecondHandle;
    return 0;
}

intptr_t sci(NppHandle h, uint32_t msg, u64 wp = 0, intptr_t lp = 0) {
    return nppData._sendMessage(h, msg, (uintptr_t)wp, lp);
}

// Buffer ids are EditorView pointers on macOS — keep the full width.
intptr_t currentBufferID() {
    return (intptr_t)nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTBUFFERID, 0, 0);
}

// ─────────────────────────────────────────────────────────────────────────────
//  FileTracker — one per file opened in chunk mode  (ported from FileTracker.cpp)
// ─────────────────────────────────────────────────────────────────────────────
struct FileTracker {
    std::string filename;          // UTF-8 path
    int   page_num_current = 1;
    int   page_num_max     = 0;
    int   page_size_bytes  = DEFAULT_PAGE_SIZE;
    u64   file_size_bytes  = 0;    // 64-bit: multi-GB files
    u64   file_size_left   = 0;
    bool  is_Binary        = false;
    intptr_t bufferID      = 0;   // editor pointer — never truncate to int
    std::string typeName;          // "" => treat as TEXT
    NppHandle scintilla    = 0;

    // Open stream (binary), measure size, recompute page count, sniff signature
    // on the first call.  Mirrors FileTracker::get_file_stats.
    bool getFileStats(bool firstTime) {
        std::ifstream f(filename.c_str(), std::ios::binary);
        if (!f) return false;
        f.seekg(0, std::ios::end);
        std::streampos endPos = f.tellg();             // 64-bit streampos
        file_size_bytes = (endPos > 0) ? (u64)endPos : 0;
        f.seekg(0, std::ios::beg);

        // page_num_max = floor(size / pageSize) + 1   (verbatim from Windows)
        long double pages = (long double)file_size_bytes / (long double)page_size_bytes;
        page_num_max = (int)std::floor((double)pages) + 1;

        if (firstTime) {
            file_size_left = file_size_bytes;
            unsigned char sigBuf[MAX_SIGNATURE_BYTES] = {0};
            f.read((char *)sigBuf, MAX_SIGNATURE_BYTES);
            unsigned got = (unsigned)f.gcount();
            const char *t = libmagicAlike(sigBuf, got);
            if (t) { typeName = t; is_Binary = true; }
            else   { typeName.clear(); is_Binary = false; }
        }
        return true;
    }

    // Read the current page into the Scintilla buffer.  Mirrors
    // FileTracker::updateBuffer (SCI_SETTEXT for text, CLEARALL+APPENDTEXT for
    // binary so embedded NULs still render).
    void updateBuffer(bool firstTime) {
        if (!firstTime) getFileStats(false);

        std::ifstream f(filename.c_str(), std::ios::binary);
        std::string buffer((size_t)page_size_bytes, '\0');

        // Calculate page offset with 64-bit math (page is 1-based).
        u64 filePos = (u64)(page_num_current - 1) * (u64)page_size_bytes;
        if (f) {
            f.seekg((std::streamoff)filePos, std::ios::beg);
            f.read(&buffer[0], page_size_bytes);
        }
        std::streamsize readN = f ? f.gcount() : 0;

        // Bytes left after this page (verbatim semantics).
        u64 maxRead = (u64)page_size_bytes * (u64)page_num_current;
        file_size_left = (file_size_bytes > maxRead) ? (file_size_bytes - maxRead) : 0;

        // Clear any read-only lock from a prior page before rewriting the buffer.
        sci(scintilla, SCI_SETREADONLY, 0, 0);

        if (is_Binary) {
            // Binary: CLEARALL + APPENDTEXT so embedded NULs render (verbatim).
            sci(scintilla, SCI_CLEARALL, 0, 0);
            u64 toAppend = (file_size_left > (u64)page_size_bytes)
                               ? (u64)page_size_bytes
                               : (u64)readN;   // last page: only what's left/read
            if (toAppend > (u64)readN) toAppend = (u64)readN;
            sci(scintilla, SCI_APPENDTEXT, toAppend, (intptr_t)buffer.data());
        } else {
            // Text: SCI_SETTEXT (NUL-terminated) — the exact Windows code path.
            sci(scintilla, SCI_SETTEXT, 0, (intptr_t)buffer.c_str());
        }

        // The Windows plugin leaves the page editable; we match that (caret/scroll
        // behave like a normal buffer). But a paged preview must never be saved
        // back over the source or nag on close, and macOS's host prompts on a
        // dirty-tab close — so we drop undo history and mark a save point so the
        // tab is "clean". The buffer stays editable (NOT read-only), as upstream.
        sci(scintilla, SCI_EMPTYUNDOBUFFER, 0, 0);
        sci(scintilla, SCI_SETSAVEPOINT, 0, 0);
    }

    // page-- ; returns false if already at the first page.
    bool moveBackward() { if (page_num_current > 1)            { --page_num_current; return true; } return false; }
    // page++ ; returns false if already at the last page.
    bool moveForward()  { if (page_num_current < page_num_max) { ++page_num_current; return true; } return false; }
    bool moveToStart()  { if (page_num_current > 1)            { page_num_current = 1;            return true; } return false; }
    bool moveToEnd()    { if (page_num_current < page_num_max) { page_num_current = page_num_max; return true; } return false; }
};

std::vector<FileTracker> ftv;   // live trackers (one per chunk-mode tab)

int recordIndexForBuffer(intptr_t bufferID) {
    for (size_t i = 0; i < ftv.size(); ++i)
        if (ftv[i].bufferID == bufferID) return (int)i;
    return -1;
}

// ─────────────────────────────────────────────────────────────────────────────
//  Paging panel — the macOS surface that replaces the Windows status-bar readout
// ─────────────────────────────────────────────────────────────────────────────
} // namespace

@interface BFPagingPanel : NSObject
+ (instancetype)shared;
- (void)show;
- (void)updateForTracker:(const FileTracker *)ft;
- (void)clear;
@end

// Trampolines the paging-panel buttons call. The real command functions live in
// the anonymous namespace and are defined further down; these thin globals are
// defined right after them and just forward, keeping the panel (ObjC, global
// scope) decoupled from namespace name lookup.
static void bfNavStart();
static void bfNavBack();
static void bfNavForward();
static void bfNavEnd();

@implementation BFPagingPanel {
    NSPanel      *_panel;
    NSTextField  *_nameField;
    NSTextField  *_infoField;
    NSButton     *_startBtn, *_backBtn, *_fwdBtn, *_endBtn;
}

+ (instancetype)shared {
    static BFPagingPanel *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[BFPagingPanel alloc] init]; });
    return inst;
}

- (void)build {
    if (_panel) return;
    NSRect frame = NSMakeRect(0, 0, 420, 96);
    _panel = [[NSPanel alloc] initWithContentRect:frame
                                        styleMask:(NSWindowStyleMaskTitled |
                                                   NSWindowStyleMaskClosable |
                                                   NSWindowStyleMaskUtilityWindow)
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = @"BigFiles — Paging";
    _panel.floatingPanel = YES;
    _panel.hidesOnDeactivate = NO;
    [_panel setReleasedWhenClosed:NO];
    [_panel setLevel:NSFloatingWindowLevel];

    NSView *cv = _panel.contentView;

    _nameField = [NSTextField labelWithString:@"No file open"];
    _nameField.frame = NSMakeRect(12, 66, 396, 18);
    _nameField.font = [NSFont boldSystemFontOfSize:12];
    _nameField.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [cv addSubview:_nameField];

    _infoField = [NSTextField labelWithString:@"Open a very large file to begin paging."];
    _infoField.frame = NSMakeRect(12, 44, 396, 16);
    _infoField.font = [NSFont systemFontOfSize:11];
    _infoField.textColor = [NSColor secondaryLabelColor];
    [cv addSubview:_infoField];

    NSButton *(^mkBtn)(NSString *, SEL, CGFloat) = ^NSButton *(NSString *t, SEL a, CGFloat x) {
        NSButton *b = [NSButton buttonWithTitle:t target:self action:a];
        b.frame = NSMakeRect(x, 10, 96, 26);
        b.bezelStyle = NSBezelStyleRounded;
        [cv addSubview:b];
        return b;
    };
    _startBtn = mkBtn(@"|◀ Start", @selector(onStart:),   12);
    _backBtn  = mkBtn(@"◀ Prev",   @selector(onBack:),    112);
    _fwdBtn   = mkBtn(@"Next ▶",   @selector(onForward:), 212);
    _endBtn   = mkBtn(@"End ▶|",   @selector(onEnd:),     312);

    [_panel center];
}

- (void)show {
    [self build];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)onStart:(id)s   { bfNavStart();   }
- (void)onBack:(id)s    { bfNavBack();    }
- (void)onForward:(id)s { bfNavForward(); }
- (void)onEnd:(id)s     { bfNavEnd();     }

- (void)updateForTracker:(const FileTracker *)ft {
    [self build];
    if (!ft) { [self clear]; return; }
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:ft->filename.c_str()];
        _nameField.stringValue = [path lastPathComponent] ?: path;
        _nameField.toolTip = path;

        const char *type = ft->typeName.empty() ? "TEXT" : ft->typeName.c_str();
        double leftKB = (ft->file_size_left > 0) ? (double)ft->file_size_left / 1024.0 : 0.0;
        _infoField.stringValue = [NSString stringWithFormat:
            @"Type: %s   ·   Page %d of %d   ·   %.2f kB left",
            type, ft->page_num_current, ft->page_num_max, leftKB];

        BOOL atStart = (ft->page_num_current <= 1);
        BOOL atEnd   = (ft->page_num_current >= ft->page_num_max);
        _startBtn.enabled = !atStart;
        _backBtn.enabled  = !atStart;
        _fwdBtn.enabled   = !atEnd;
        _endBtn.enabled   = !atEnd;
    }
}

- (void)clear {
    [self build];
    _nameField.stringValue = @"No file open";
    _infoField.stringValue = @"Open a very large file to begin paging.";
    _startBtn.enabled = _backBtn.enabled = _fwdBtn.enabled = _endBtn.enabled = NO;
}
@end

namespace {

// Update the floating panel for a tracker (or clear it).
void refreshPanel(const FileTracker *ft) {
    [[BFPagingPanel shared] updateForTracker:ft];
}

// ─────────────────────────────────────────────────────────────────────────────
//  Commands (ported from v3.cpp)
// ─────────────────────────────────────────────────────────────────────────────

// Load `filename` (UTF-8) into a fresh tab in chunk mode.
//
// IMPORTANT (macOS timing): the host runs NPPM_MENUCOMMAND(IDM_FILE_NEW) via
// dispatch_async on the main queue, so the new tab is NOT active until the
// current call stack unwinds. We therefore split: request the new tab, then
// finish (capture bufferID + load page 1 + show panel) in a follow-up main-queue
// block that is guaranteed to run AFTER the new-tab block (FIFO ordering).
void finishOpenChunked(const std::string &path, intptr_t prevBuf, int attempt);

void openBigFileChunked(const std::string &path) {
    // Ask the host to create a new document tab, then finish once the CURRENT
    // BUFFER actually changed — filling "whatever is current" could otherwise
    // SCI_SETTEXT over the user's document if the host needs more than one
    // main-queue hop to create the tab.
    intptr_t prevBuf = currentBufferID();
    nppData._sendMessage(nppData._nppHandle, NPPM_MENUCOMMAND, 0, IDM_FILE_NEW);
    finishOpenChunked(path, prevBuf, 0);
}

void finishOpenChunked(const std::string &path, intptr_t prevBuf, int attempt) {
    std::string captured = path;
    dispatch_async(dispatch_get_main_queue(), ^{
        intptr_t cur = currentBufferID();
        if (cur == prevBuf || cur == 0) {
            if (attempt < 20) finishOpenChunked(captured, prevBuf, attempt + 1);
            return;   // give up silently rather than stomp the user's tab
        }
        FileTracker ft;
        ft.filename        = captured;
        ft.page_num_current = 1;
        ft.page_num_max     = 0;
        ft.page_size_bytes  = gConfig.getPageSizeBytes();
        ft.scintilla        = currentScintilla();
        ft.bufferID         = currentBufferID();
        if (!ft.scintilla) return;

        if (!ft.getFileStats(true)) {
            @autoreleasepool {
                NSAlert *a = [[NSAlert alloc] init];
                a.messageText = @"BigFiles";
                a.informativeText = [NSString stringWithFormat:@"Could not open file:\n%s",
                                     captured.c_str()];
                [a runModal];
            }
            return;
        }
        ft.updateBuffer(true);

        // Replace any stale tracker that happens to share this bufferID
        // (belt-and-braces beside the FILECLOSED pruning), else append.
        int existing = recordIndexForBuffer(ft.bufferID);
        if (existing >= 0) ftv[existing] = ft;
        else               ftv.push_back(ft);

        const FileTracker &stored = (existing >= 0) ? ftv[existing] : ftv.back();
        refreshPanel(&stored);
        [[BFPagingPanel shared] show];
    });
}

void openBigFileDlg() {
    @autoreleasepool {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = NO;
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.title = @"Open BigFile (paged preview)";
        panel.message = @"Choose a very large file to preview in pages.";
        if ([panel runModal] == NSModalResponseOK) {
            NSURL *url = panel.URLs.firstObject;
            if (url && url.path)
                openBigFileChunked(std::string(url.path.UTF8String));
        }
    }
}

// Shared tail for the four navigation commands.
// `did` was the page actually changed? `atFront`/`atBack` pick the Scintilla
// caret fallback when we're already at an edge (mirrors v3.cpp).
void navApply(int idx, bool did) {
    FileTracker &ft = ftv[idx];
    if (did) {
        ft.updateBuffer(false);
        refreshPanel(&ft);
    }
}

void moveBackward() {
    int i = recordIndexForBuffer(currentBufferID());
    if (i < 0) return;
    if (ftv[i].moveBackward()) navApply(i, true);
    else sci(ftv[i].scintilla, SCI_GOTOLINE, 0, 0);          // already first page → top
}

void moveForward() {
    int i = recordIndexForBuffer(currentBufferID());
    if (i < 0) return;
    if (ftv[i].moveForward()) navApply(i, true);
    else {                                                    // already last page → bottom
        u64 lines = (u64)sci(ftv[i].scintilla, SCI_GETLINECOUNT) - 1;
        sci(ftv[i].scintilla, SCI_GOTOLINE, lines, 0);
    }
}

void moveToStart() {
    int i = recordIndexForBuffer(currentBufferID());
    if (i < 0) return;
    bool did = ftv[i].moveToStart();
    if (did) navApply(i, true);
    sci(ftv[i].scintilla, SCI_GOTOLINE, 0, 0);               // always land on first line
}

void moveToEnd() {
    int i = recordIndexForBuffer(currentBufferID());
    if (i < 0) return;
    if (ftv[i].moveToEnd()) navApply(i, true);
    else {
        u64 lines = (u64)sci(ftv[i].scintilla, SCI_GETLINECOUNT) - 1;
        sci(ftv[i].scintilla, SCI_GOTOLINE, lines, 0);
    }
}

// "Change Config": open bigfile.conf in the editor (reloaded on save — see
// beNotified/NPPN_FILESAVED), mirroring openConfigFile().
void openConfigFile() {
    @autoreleasepool {
        gConfig.resolveDir();
        gConfig.writeDefaultIfMissing();
        nppData._sendMessage(nppData._nppHandle, NPPM_DOOPEN, 0,
                             (intptr_t)gConfig.confFileNameFull.c_str());
        // Remember the conf tab so we can reload settings when it is saved.
        // (DOOPEN is async on macOS; capture the resulting bufferID next loop.)
        dispatch_async(dispatch_get_main_queue(), ^{
            gConfigBufferID = currentBufferID();
        });
    }
}

void setCommand(int index, const char *name, PFUNCPLUGINCMD fn) {
    strncpy(funcItem[index]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
    funcItem[index]._pFunc     = fn;
    funcItem[index]._init2Check = false;
    funcItem[index]._pShKey    = nullptr;   // no defaults; see header note
}

// Register all five toolbar icons (open / back / forward / start / end). Each
// passes its own PNG basename; the host probes "<base>_dark.png" in dark mode.
void registerToolbarIcons() {
    nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                         (uintptr_t)funcItem[CMD_OPEN]._cmdID,    (intptr_t)"open.png");
    nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                         (uintptr_t)funcItem[CMD_START]._cmdID,   (intptr_t)"up.png");
    nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                         (uintptr_t)funcItem[CMD_BACK]._cmdID,    (intptr_t)"back.png");
    nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                         (uintptr_t)funcItem[CMD_FORWARD]._cmdID, (intptr_t)"forward.png");
    nppData._sendMessage(nppData._nppHandle, NPPM_ADDTOOLBARICON_FORDARKMODE,
                         (uintptr_t)funcItem[CMD_END]._cmdID,     (intptr_t)"down.png");
}

} // namespace

// Trampoline definitions (declared above the paging panel). Anonymous-namespace
// members are reachable from global scope in the same translation unit.
static void bfNavStart()   { moveToStart();  }
static void bfNavBack()    { moveBackward(); }
static void bfNavForward() { moveForward();  }
static void bfNavEnd()     { moveToEnd();    }

// ─────────────────────────────────────────────────────────────────────────────
//  Plugin exports
// ─────────────────────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    memset(funcItem, 0, sizeof(funcItem));

    setCommand(CMD_OPEN,    "Open BigFile",  openBigFileDlg);
    setCommand(CMD_BACK,    "Backward",      moveBackward);
    setCommand(CMD_FORWARD, "Forward",       moveForward);
    setCommand(CMD_START,   "Move to Start", moveToStart);
    setCommand(CMD_END,     "Move to End",   moveToEnd);
    // CMD_SEP: leave zeroed (empty name + null _pFunc => separator)
    setCommand(CMD_CONFIG,  "Change Config", openConfigFile);

    gConfig.resolveDir();
    gConfig.load();
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = nbFunc; return funcItem; }

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_TBMODIFICATION:
            registerToolbarIcons();
            break;

        case NPPN_FILESAVED: {
            // If the user saved bigfile.conf, reload settings (Windows parity).
            intptr_t bufId = (intptr_t)n->nmhdr.idFrom;
            if (gConfigBufferID != 0 && bufId == gConfigBufferID)
                gConfig.load();
            break;
        }

        case NPPN_BUFFERACTIVATED: {
            // Refresh the paging panel for the activated tab (if it's a bigfile).
            int idx = recordIndexForBuffer((intptr_t)n->nmhdr.idFrom);
            refreshPanel(idx >= 0 ? &ftv[idx] : nullptr);
            break;
        }

        case NPPN_FILECLOSED: {
            // Prune the tracker for a closed tab (Windows parity; buffer
            // pointers can be recycled by a later allocation).
            intptr_t bufId = (intptr_t)n->nmhdr.idFrom;
            int idx = recordIndexForBuffer(bufId);
            if (idx >= 0) {
                ftv.erase(ftv.begin() + idx);
                if (currentBufferID() == bufId || recordIndexForBuffer(currentBufferID()) < 0)
                    refreshPanel(nullptr);
            }
            if (gConfigBufferID == bufId) gConfigBufferID = 0;
            break;
        }

        case NPPN_SHUTDOWN:
            ftv.clear();
            break;

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
