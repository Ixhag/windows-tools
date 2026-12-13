# windows-tools

Keyboard-driven terminal front-ends for two command-line tools on Windows. Each folder holds my wrapper script(s) plus the original upstream project as a git submodule, pinned to the exact release the script was built and tested with.

```
gpg/
  gpg-tui.ps1      GPG-TUI (my script)
  GPG-TUI.cmd      double-click launcher (my script)
  gnupg/           submodule -> github.com/gpg/gnupg @ gnupg-2.5.24
aria2/
  aria2.cmd        Aria2 Downloader (my script)
  aria2/           submodule -> github.com/aria2/aria2 @ release-1.37.0
```

Works on stock Windows 10/11 with Windows PowerShell 5.1 or PowerShell 7+. Nothing to install.

## Get it

```
git clone --recurse-submodules https://github.com/Ixhag/windows-tools.git
```

The submodules record the exact upstream source. To run the tools you need the official Windows binaries of that same release:

- **GnuPG 2.5.24** for Windows: https://gnupg.org/download/
- **aria2 1.37.0**: `aria2-1.37.0-win-64bit-build1.zip` from https://github.com/aria2/aria2/releases/tag/release-1.37.0

## GPG-TUI

A menu-driven terminal UI for GnuPG: create and manage keys, sign and verify, encrypt and decrypt (text, files, password-only), import, export, certify keys, and SHA-256 checksums. Every action prints the real `gpg` command it runs, so you learn the CLI as you go.

1. Set up GnuPG as a portable folder (`gpgconf.ctl` next to `gpg.exe` in `bin\`).
2. Copy `gpg-tui.ps1` and `GPG-TUI.cmd` into that GnuPG folder (next to `bin\`) or into `bin\`.
3. Double-click `GPG-TUI.cmd`.

`GPG-TUI.cmd` is only a launcher. It uses PowerShell 7 if installed, otherwise Windows PowerShell, and bypasses the execution policy for that one run. Without it, run:

```
powershell -NoProfile -ExecutionPolicy Bypass -File gpg-tui.ps1
```

Use `-GpgPath C:\path\to\gpg.exe` to point at a specific gpg. Settings (keyserver, passphrase prompt mode, start folder) are saved to `gpg-tui.settings.json` next to the script.

## Aria2 Downloader

Paste a magnet link, `.torrent` link or direct URL, pick a folder and connection count, and it downloads.

1. Unzip the aria2 Windows release.
2. Copy `aria2.cmd` next to `aria2c.exe` (or have `aria2c.exe` on your `PATH`).
3. Double-click `aria2.cmd`. Paste a link, press Enter for the default `Downloads` folder (or `B` to browse, or drag a folder in), and pick 1–16 connections.

| Built-in option | Why |
|---|---|
| `--seed-time=0` | Stop seeding and exit as soon as the download completes |
| `--file-allocation=none` | Start writing right away (falloc needs admin on Windows) |
| `--follow-torrent=mem` | No leftover `.torrent` file in the download folder |
| `--bt-max-peers=100` | More peers than the default 55 |
| `--bt-request-peer-speed-limit=10M` | Keep looking for faster peers until 10 MB/s |
| `--max-tries=5 --retry-wait=3` | Retry dropped connections |
| `--check-integrity=true` | Verify an existing file and only fetch missing or bad parts |
| `-k 1M` | 1 MiB minimum split size |
| `--summary-interval=0 --console-log-level=warn` | Clean output: just the live progress line |

## Updating an upstream pin

```
git -C aria2/aria2 fetch --depth 1 origin tag release-X.Y.Z
git -C aria2/aria2 checkout release-X.Y.Z
git add aria2/aria2
git commit -m "Bump aria2 to X.Y.Z"
```

## License

The wrapper scripts are mine. GnuPG (GPL-3.0+) and aria2 (GPL-2.0+) are separate projects under their own licenses. They are only referenced as submodules and are not redistributed.
