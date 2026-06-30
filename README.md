# BigFiles (macOS port)

A macOS port of the Notepad++ **BigFiles** plugin by Claudio Olmi, for
Nextpad++ (the macOS port of Notepad++). It lets you preview / page through
**very large files** by loading them in small chunks (~100 KB per page) instead
of opening the whole file, so multi-GB files open instantly.

The chunk-loading logic is ported verbatim from the original C++ source
(`FileTracker.cpp` / `v3.cpp` / `Configuration.cpp` / `libmagic_alike.cpp`).
Only the platform layer was rewritten: Win32 `IFileOpenDialog` → `NSOpenPanel`,
`::SendMessage(SCI_*/NPPM_*)` → `nppData._sendMessage`, the INI reader → a tiny
hand parser, the 5 HBITMAP toolbar icons → `NPPM_ADDTOOLBARICON_FORDARKMODE`
PNGs, and the status-bar readout → a floating AppKit **paging panel** (the host's
`NPPM_SETSTATUSBAR` is a no-op on macOS). File offsets are 64-bit
(`unsigned long long` / `std::streamoff`) so multi-GB files page correctly.

## Build (macOS)
```
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```
Produces a universal (arm64 + x86_64) `BigFiles.dylib`.

## Install (macOS)
Copy `BigFiles.dylib` and the ten toolbar PNGs (`open.png`, `back.png`,
`forward.png`, `up.png`, `down.png` and their `*_dark.png` variants) into:
```
~/Library/Application Support/Nextpad++/plugins/BigFiles/
```
(`cmake --install build` does this for you.) Restart Nextpad++.

## Use (macOS)
1. **Plugins → BigFiles → Open BigFile** (or the toolbar open icon) → pick a
   large file. It opens in a fresh tab showing only the first ~100 KB page.
2. Page with the toolbar **back / forward / start (up) / end (down)** icons, the
   matching **Plugins → BigFiles** menu items, or the **Prev / Next / Start /
   End** buttons on the floating *BigFiles — Paging* panel (which also shows the
   detected type, current page, and bytes remaining).
3. **Plugins → BigFiles → Change Config** opens `bigfile.conf` (in the plugin
   config dir) where you can change `page_size_bytes`; it is reloaded when saved.

### macOS differences vs. the Windows original
* The original `Alt+←/→/↑/↓` page shortcuts are **dropped** — the host ignores
  plugin shortcut keys, and `Alt+Arrow` collides with macOS word/line motion.
  Use the toolbar, menu, or paging panel instead.
* The Windows build pruned its per-file tracker on `NPPN_FILECLOSED`; the macOS
  host never fires that notification, so trackers are reconciled lazily (a closed
  tab simply stops matching, and a reopened buffer overwrites any stale entry).
* The paged buffer is kept editable like upstream, but a save point is set after
  each page load so the tab isn't flagged dirty (it is a read-only-style preview;
  don't save it back over the source).

---

# BigFiles (original Windows README)

Notepad++ Plugin for reading large files

# Compiling
Solution has been developed in Visual Studio 2019 with Windows XP compatibity x86 and x64

# How to install using PluginAdmin
0. Select in the main window top menu Plugins->PluginAdmin...
1. Scroll to "BigFiles - Open Very Large Files"
2. Select and Install

# How to install manually
0. Download the BigFiles.dll file for your specific platform and Notepad++ version
1. Open Notepad++ as Administrator
2. Select in the main window top menu Settings->Import->Import Plugin(s)
3. Select the file BigFiles.dll
At this point it should be installed in Notepad++ plugin subfolder.

# How to use it
1. Open Notepad++
2. Select in the main window top menu Plugins->BigFiles->Open BigFile or from the toolbar
3. Select file you want to open. Make sure it is a text file
4. Use ALT+LEFT_ARROW and ALT+RIGHT_ARROW to change page backward and forward respectively
5. Use ALT+UP_ARROW and ALT+DOWN_ARROW to jump to start or end of the file

# Structure
The plugin is developed based on the Plugin template from Don Ho at https://github.com/npp-plugins/plugintemplate
Big files are read using a small customizable 100kB per page. No files are kept open. An internal structure keeps track of page number for every file opened by the plugin.

# Minimum Scope of Work
1. Plugin must be able to preview very large files in Notepad++ independent of the language (Multi-Byte)
2. Plugin must be able to move viewable page changing page backward or forward, and to jump to start or end

# Current Version Change Log
- Fixed Error on closing bug
- Fixed reloading of updated configuration without restarting Notepad++

# Future Work v0.2.0.0
- Add settings dialog and bigfiles.ini for changing page size
- Improve classification of file type [Text, Binary, ZIP, PDF, etc.] and activate Hex-Editor if it is installed
- Open sequence of files. Ex: data1.csv + data2.csv + etc.
- Search for regex in the file by auto forwarding to next page
- (Maybe) Change behaviour when moving from page to page in a text file to truncate at \n\r.

## Helping URLs
- https://notepad-plus-plus.org/community/category/5/plugin-development
- https://github.com/npp-plugins/plugintemplate
