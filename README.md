# appify

Turn TUI apps into real macOS applications.

On Linux, terminal apps are just... apps. They get their own windows, their own Alt+Tab entries, their own launcher icons. On macOS, they're second-class citizens—buried in terminal tabs, invisible to Cmd+Tab, forgotten by Spotlight.

**appify fixes that.** Generate native `.app` bundles from any TUI. Your `btop` becomes a proper System Monitor. Your `weechat` gets its own Dock icon. GPU-accelerated rendering via an embedded Ghostty terminal engine—no existing Ghostty installation required.

<img width="2152" height="1104" alt="CleanShot 2026-01-18 at 17 33 41@2x" src="https://github.com/user-attachments/assets/a5aa481f-02ae-4486-bce7-d59aa09d05ef" />


## Features

- **Zero Dependencies**: Single binary. Generated apps embed their own terminal engine—no Ghostty installation required.
- **Native Experience**: Real macOS applications (Swift + GhosttyKit), not shell script wrappers.
- **GPU Accelerated**: Ghostty's Metal-based renderer under the hood.
- **Customizable**: Custom names, bundle IDs, and icons (.icns or .png).

## Installation

### Homebrew

```bash
brew install --cask mattrobenolt/stuff/appify
```

### Build from source

```bash
zig build -Doptimize=fast -p /usr/local
```

## Usage

```bash
appify [options] <command> [command-args...]
appify [options] -- <command> [args...]
```

### Options

- `-n, --name <n>` - App name for Cmd+Tab/Dock (default: derived from command)
- `-o, --output <path>` - Output directory (default: current directory)
- `-i, --icon <path>` - Path to icon file (.icns or .png)
- `-b, --bundle-id <id>` - Bundle identifier (default: `com.withmatt.appify.<n>`)
- `--cwd <path>` - Working directory for the command
- `--width <points>` - Initial window width in points
- `--height <points>` - Initial window height in points
- `--ghostty-config <path>` - Ghostty config file to bundle with the app
- `--shell` - Run command through `sh -c` for shell features
- `--standalone` - Copy the command into the app, so the target machine does not need it
- `-h, --help` - Show help message
- `-v, --version` - Show version

Notes:
- Options accept `--opt=value`. Use `--` to pass through args that look like options.
- Shell mode requires quoting the command string.

### Standalone apps

`--standalone` copies the program into the app bundle. Use it when you built
the TUI yourself and want to hand the app to someone else. The app runs the
bundled copy, so the target machine does not need the program installed.

```bash
appify --standalone ./zig-out/bin/mytool --name "My Tool"
```

The program and its non-system shared libraries are copied to
`Contents/Resources/bin`. Their load commands are rewritten to resolve beside
the executable, and each modified binary is signed ad-hoc, because arm64
refuses to run a binary whose signature was invalidated. Universal binaries are
thinned to arm64.

appify refuses what it cannot carry honestly:

- wrapper scripts, such as the ones Nix and Homebrew install; bundle the binary
  the script execs
- frameworks (`.framework`), which need their bundle structure preserved
- language runtime trees, such as Python or Node applications
- libraries a program loads at run time with `dlopen`

What the app carries is the program, not its ecosystem. If it runs `git` or a
helper tool, that tool still has to exist on the target machine. When you
distribute the app through Homebrew, declare those dependencies in the cask.

Standalone apps start in the user's home directory. Pass `--cwd` to pin a
different working directory; a path starting with `~/` is resolved on the
machine that runs the app.

### Examples

```bash
# Simple usage
appify btop

# With custom name and icon
appify btop --name "System Monitor" --icon ./monitor.icns

# Full customization
appify weechat --name "WeeChat" --bundle-id "com.matt.weechat" --output ~/Applications

# Pass arguments to the command
appify nvim -u init.vim
appify --name "WeeChat" -- weechat --dir ~/irc

# Shell features
appify --shell 'cd /dir && ./run'
```

## Good Candidates

Apps that work best are **destinations**, not context-dependent tools:

- **System monitors**: `btop`, `bottom`, `htop`, `zenith`
- **Chat/IRC**: `weechat`, `irssi`, `gomuks`
- **Email**: `aerc`, `neomutt`
- **Music**: `cmus`, `ncmpcpp`, `spotify-tui`
- **RSS readers**: `newsboat`
- **Calendar/TODO**: `calcurse`

Apps that need a working directory context (like `lazygit` or `nvim`) are less ideal since appified apps launch from Finder/Spotlight without that context.

## Requirements

**Generated apps require:**
- macOS 11.0+

**Building from source requires:**
- Zig 0.17.1
- Xcode

## License

MIT
