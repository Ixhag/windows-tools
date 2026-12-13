<#
    GPG-TUI  -  a keyboard-driven terminal UI for GnuPG (gpg.exe)

    Put this file (and GPG-TUI.cmd) in your portable GnuPG folder on the USB,
    either next to gpg.exe (GnuPG\bin) or one level up (GnuPG\).
    Then double-click GPG-TUI.cmd, or run:
        powershell -ExecutionPolicy Bypass -File gpg-tui.ps1

    Works with Windows PowerShell 5.1 (built into Windows 10/11) and PowerShell 7+.
    Every action prints the real gpg command it runs, so you learn the CLI as you go.
#>
[CmdletBinding()]
param(
    [string]$GpgPath,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Continue'
$script:AppVersion = '1.1'
$script:ScriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:Top        = 0
$script:LastCode   = 0
$script:Retry      = $false
$script:FlowCrumb  = ''
$script:FlowNotes  = New-Object System.Collections.ArrayList
$script:HomeArgs   = @()      # only used by -SelfTest (points gpg at a throwaway keyring)
$script:NoKeyOffer = $false   # set when the user chose "Not now" for the signer's key

# Self-test hooks. In normal use these stay $null / $false and do nothing.
$script:InputQueue = $null    # scripted keys / lines that replace the keyboard
$script:ScreenLog  = $null    # collects everything written to the screen
$script:TestMode   = $false   # clipboard goes to $script:LastClip instead of Windows
$script:LastClip   = ''
$script:LastImportFlags = 0

# Box drawing / symbols built from code points so the file stays plain ASCII
$script:C = @{
    H   = [string][char]0x2500; V  = [string][char]0x2502
    TL  = [string][char]0x250C; TR = [string][char]0x2510
    BL  = [string][char]0x2514; BR = [string][char]0x2518
    Dot = [string][char]0x2022; Ell = [string][char]0x2026
    Up  = [string][char]0x2191; Down = [string][char]0x2193
}

# =====================================================================
#  Black & white theme: every Write-Host in this script goes through here,
#  so colours are mapped in one place: all text is white.
# =====================================================================
function Get-MonoColor($c, [switch]$Background) {
    $n = [string]$c
    if ($Background) {
        if ($n -eq 'Cyan' -or $n -eq 'Gray') { return 'White' }     # highlighted menu row
        if ($n -eq 'Black') { return 'Black' }
        return $script:Bg                                           # no coloured bars
    }
    if ($n -eq 'Black') { return 'Black' }                          # text on the highlighted row
    return 'White'
}

function Write-Host {
    param([Parameter(Position = 0)] $Object = '', $ForegroundColor, $BackgroundColor, [switch]$NoNewline)
    if ($null -ne $script:ScreenLog) { [void]$script:ScreenLog.Add([string]$Object) }
    $p = @{ Object = $Object; NoNewline = $NoNewline }
    if ($ForegroundColor) { $p.ForegroundColor = Get-MonoColor $ForegroundColor }
    if ($BackgroundColor) { $p.BackgroundColor = Get-MonoColor $BackgroundColor -Background }
    Microsoft.PowerShell.Utility\Write-Host @p
}

# =====================================================================
#  Settings
# =====================================================================
$script:SettingsFile = Join-Path $script:ScriptDir 'gpg-tui.settings.json'
$script:S = [pscustomobject]@{
    Keyserver = 'hkps://keys.openpgp.org'
    Pinentry  = 'popup'      # popup | terminal
    StartDir  = ''
}

function Load-Settings {
    if (-not (Test-Path -LiteralPath $script:SettingsFile)) { return }
    try {
        $j = Get-Content -LiteralPath $script:SettingsFile -Raw | ConvertFrom-Json
        foreach ($p in 'Keyserver', 'Pinentry', 'StartDir') {
            if ($j.PSObject.Properties[$p] -and $j.$p) { $script:S.$p = [string]$j.$p }
        }
    } catch { }
}

function Save-Settings {
    try { $script:S | ConvertTo-Json | Set-Content -LiteralPath $script:SettingsFile -Encoding UTF8 } catch { }
}

# =====================================================================
#  Locate gpg.exe and work out portable mode
# =====================================================================
function Find-Gpg {
    $candidates = @()
    if ($GpgPath) { $candidates += $GpgPath }
    $candidates += (Join-Path $script:ScriptDir 'gpg.exe')
    $candidates += (Join-Path $script:ScriptDir 'bin\gpg.exe')
    $parent = Split-Path $script:ScriptDir -Parent
    if ($parent) { $candidates += (Join-Path $parent 'bin\gpg.exe') }

    $gpg = $null
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { $gpg = (Resolve-Path -LiteralPath $c).Path; break }
    }
    if (-not $gpg) {
        $cmd = Get-Command 'gpg.exe', 'gpg' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $gpg = $cmd.Source }
    }
    if (-not $gpg) { return $null }

    $bin = Split-Path $gpg -Parent
    $gpgconf = $null
    foreach ($n in 'gpgconf.exe', 'gpgconf') {
        $p = Join-Path $bin $n
        if (Test-Path -LiteralPath $p -PathType Leaf) { $gpgconf = $p; break }
    }
    $portable = Test-Path -LiteralPath (Join-Path $bin 'gpgconf.ctl')
    $root = if ((Split-Path $bin -Leaf) -ieq 'bin') { Split-Path $bin -Parent } else { $bin }

    # Portable mode needs ROOT\home and ROOT\usr\local\var\cache\gnupg to exist
    if ($portable) {
        foreach ($d in @((Join-Path $root 'home'), (Join-Path $root 'usr\local\var\cache\gnupg'))) {
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        }
    }

    # gpg-agent needs its socket folder to exist (in portable 2.5 that's ROOT\gnupg) and won't create it.
    if ($gpgconf) {
        try {
            $sd = [uri]::UnescapeDataString([string](& $gpgconf --list-dirs socketdir 2>$null | Select-Object -First 1))
            if ($sd -and -not (Test-Path -LiteralPath $sd)) { New-Item -ItemType Directory -Path $sd -Force | Out-Null }
        } catch { }
    }

    $ver = ''
    try { $ver = ((& $gpg --version 2>$null | Select-Object -First 1) -replace '^gpg \(GnuPG\)\s*', '') } catch { }
    $homeDir = ''
    if ($gpgconf) {
        try { $homeDir = [uri]::UnescapeDataString([string](& $gpgconf --list-dirs homedir 2>$null | Select-Object -First 1)) } catch { }
    }

    [pscustomobject]@{
        Gpg = $gpg; GpgConf = $gpgconf; Bin = $bin; Root = $root
        Portable = $portable; Version = $ver; Home = $homeDir
    }
}

# =====================================================================
#  Low-level drawing
# =====================================================================
function Get-W { [Math]::Max(40, [Console]::WindowWidth - 1) }
function Get-H { [Math]::Max(14, [Console]::WindowHeight) }
function Set-CursorVis([bool]$v) { try { [Console]::CursorVisible = $v } catch { } }

function Fit([string]$t, [int]$w) {
    if ($null -eq $t) { $t = '' }
    if ($t.Length -gt $w) {
        if ($w -le 1) { return $t.Substring(0, [Math]::Max(0, $w)) }
        return $t.Substring(0, $w - 1) + $script:C.Ell
    }
    return $t.PadRight($w)
}

# Selected menu row: white text on a near-black bar. Windows Terminal understands 24-bit colour
# codes, so the bar can be darker than the normal background; elsewhere it falls back to plain text.
$script:HighlightRGB = '20;20;20'
function Write-RowHighlight([int]$y, [string]$text) {
    try { [Console]::SetCursorPosition(0, $script:Top + $y) } catch { return }
    $body = Fit $text (Get-W)
    if ($null -ne $script:ScreenLog) { [void]$script:ScreenLog.Add($body) }
    if ($env:WT_SESSION) {
        $e = [char]27
        Microsoft.PowerShell.Utility\Write-Host ("$e[48;2;$($script:HighlightRGB)m$e[97m$body$e[0m") -NoNewline
    } else {
        Microsoft.PowerShell.Utility\Write-Host $body -ForegroundColor White -NoNewline
    }
}

function Write-Row([int]$y, [string]$text, [string]$fg = 'Gray', [string]$bg = '') {
    if (-not $bg) { $bg = $script:Bg }
    try { [Console]::SetCursorPosition(0, $script:Top + $y) } catch { return }
    Write-Host (Fit $text (Get-W)) -ForegroundColor $fg -BackgroundColor $bg -NoNewline
}

function Reset-Screen {
    Clear-Host
    try { $script:Top = [Console]::CursorTop } catch { $script:Top = 0 }
}

function Draw-Chrome([string]$Crumb, [string]$Hint) {
    $w = Get-W; $h = Get-H
    $mode = if ($script:Gp.Portable) { 'PORTABLE' } else { 'SYSTEM INSTALL' }
    $left = " GPG-TUI  $($script:C.Dot)  GnuPG $($script:Gp.Version)  $($script:C.Dot)  $mode"
    $right = "keys: $($script:Gp.Home) "
    $gap = $w - $left.Length - $right.Length
    $line = if ($gap -ge 2) { $left + (' ' * $gap) + $right } else { $left }
    Write-Row 0 $line 'White' 'DarkCyan'
    Write-Row 1 (" $Crumb") 'Cyan'
    Write-Row 2 ($script:C.H * $w) 'DarkGray'
    if ($Hint) {
        Write-Row ($h - 2) ($script:C.H * $w) 'DarkGray'
        Write-Row ($h - 1) (" $Hint") 'DarkGray'
    }
}

# =====================================================================
#  Menu widget (arrow keys, scrolling, quick numbers, type-to-filter)
# =====================================================================
function New-MenuItem([string]$Label, $Value, [string]$Hint = '', [string]$Fg = 'Gray') {
    [pscustomobject]@{ Label = $Label; Value = $Value; Hint = $Hint; Fg = $Fg; Sep = $false }
}
function New-MenuSep([string]$Label = '') {
    [pscustomobject]@{ Label = $Label; Value = $null; Hint = ''; Fg = 'DarkGray'; Sep = $true }
}

function Find-Selectable($view, [int]$start, [int]$dir) {
    $i = $start
    while ($i -ge 0 -and $i -lt $view.Count) { if (-not $view[$i].Sep) { return $i }; $i += $dir }
    $i = $start
    while ($i -ge 0 -and $i -lt $view.Count) { if (-not $view[$i].Sep) { return $i }; $i -= $dir }
    return -1
}

function Show-Menu {
    param(
        [string]$Crumb,
        [string]$Title,
        [object[]]$Info = @(),
        [object[]]$Items,
        [switch]$Filterable,
        [int]$Index = 0
    )
    $all = @($Items)
    $filter = ''
    $sel = $Index
    $scroll = 0
    $lastW = -1; $lastH = -1
    Set-CursorVis $false

    while ($true) {
        $w = Get-W; $h = Get-H
        if ($w -ne $lastW -or $h -ne $lastH) { Reset-Screen; $lastW = $w; $lastH = $h }

        if ($filter) {
            $view = @($all | Where-Object {
                (-not $_.Sep) -and (($_.Label + ' ' + $_.Hint).IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            })
        } else { $view = $all }

        if ($view.Count -eq 0) { $sel = -1 }
        else {
            if ($sel -lt 0) { $sel = 0 }
            if ($sel -ge $view.Count) { $sel = $view.Count - 1 }
            if ($view[$sel].Sep) { $sel = Find-Selectable $view $sel 1 }
        }

        $hint = "$($script:C.Up)$($script:C.Down) move   Enter select   Esc back"
        if ($Filterable) { $hint += '   type to filter' } else { $hint += '   1-9 quick pick' }
        Draw-Chrome $Crumb $hint

        $y = 3
        if ($Title) { Write-Row $y (" $Title") 'White'; $y++ }
        foreach ($i in $Info) {
            if ($i -is [string]) { Write-Row $y ("   $i") 'DarkGray' } else { Write-Row $y ('   ' + $i.T) $i.F }
            $y++
        }
        Write-Row $y ''; $y++
        if ($Filterable) {
            if ($filter) { Write-Row $y (" Filter: $filter" + '_') 'Yellow' }
            else { Write-Row $y ' Filter: (start typing to narrow the list)' 'DarkGray' }
            $y++
        }

        $listTop = $y
        $rows = [Math]::Max(1, ($h - 2) - $listTop)
        $cap = $rows
        if ($sel -ge 0) {
            if ($sel -lt $scroll) { $scroll = $sel }
            if ($sel -ge $scroll + $cap) { $scroll = $sel - $cap + 1 }
        }
        $maxScroll = [Math]::Max(0, $view.Count - $cap)
        if ($scroll -gt $maxScroll) { $scroll = $maxScroll }
        if ($scroll -lt 0) { $scroll = 0 }

        # quick-pick numbers
        $num = @{}
        if (-not $Filterable) {
            $n = 0
            for ($j = 0; $j -lt $view.Count; $j++) {
                if (-not $view[$j].Sep) { $n++; if ($n -le 9) { $num[$j] = $n } }
            }
        }

        $labelW = 10
        foreach ($it in $view) { if (-not $it.Sep -and $it.Label.Length + 2 -gt $labelW) { $labelW = $it.Label.Length + 2 } }
        $labelW = [Math]::Min($labelW, [Math]::Max(20, [int]($w * 0.55)))

        $line = 0
        $idx = $scroll
        while ($line -lt $rows) {
            if ($idx -ge $view.Count) {
                if ($line -eq 0 -and $view.Count -eq 0) { Write-Row $listTop '    (nothing here)' 'DarkGray' }
                else { Write-Row ($listTop + $line) '' }
                $line++
                continue
            }
            $it = $view[$idx]
            if ($it.Sep) {
                $t = if ($it.Label) { "    $($script:C.H)$($script:C.H) $($it.Label) $($script:C.H * 3)" } else { '' }
                Write-Row ($listTop + $line) $t 'DarkGray'
                $line++; $idx++
                continue
            }
            $k = if ($num.ContainsKey($idx)) { [string]$num[$idx] } else { ' ' }
            $lab = $it.Label
            if ($lab.Length -gt $labelW - 1) { $lab = $lab.Substring(0, $labelW - 2) + $script:C.Ell }
            $t = ("$k  " + $lab.PadRight($labelW) + $it.Hint).TrimEnd()
            if ($idx -eq $sel) {
                # selected option: > marker on a near-black bar
                Write-RowHighlight ($listTop + $line) ('  > ' + $t)
                $line++
            } else {
                Write-Row ($listTop + $line) ('    ' + $t) $it.Fg
                $line++
            }
            $idx++
        }

        if ($view.Count -gt $rows -and $sel -ge 0) {
            $pos = " $($sel + 1)/$($view.Count) "
            Write-Row ($h - 2) (($script:C.H * 3) + $pos + ($script:C.H * [Math]::Max(0, $w - 3 - $pos.Length))) 'DarkGray'
        }

        $key = Read-KeyInput
        switch ($key.Key) {
            'UpArrow'   { if ($sel -gt 0) { $s2 = Find-Selectable $view ($sel - 1) -1; if ($s2 -ge 0) { $sel = $s2 } } }
            'DownArrow' { if ($sel -lt $view.Count - 1) { $s2 = Find-Selectable $view ($sel + 1) 1; if ($s2 -ge 0) { $sel = $s2 } } }
            'PageUp'    { if ($view.Count) { $sel = Find-Selectable $view ([Math]::Max(0, $sel - $rows)) 1 } }
            'PageDown'  { if ($view.Count) { $sel = Find-Selectable $view ([Math]::Min($view.Count - 1, $sel + $rows)) -1 } }
            'Home'      { if ($view.Count) { $sel = Find-Selectable $view 0 1 } }
            'End'       { if ($view.Count) { $sel = Find-Selectable $view ($view.Count - 1) -1 } }
            'Enter'     { if ($sel -ge 0) { return $view[$sel] } }
            'Escape'    { if ($filter) { $filter = ''; $sel = 0 } else { return $null } }
            'Backspace' { if ($filter) { $filter = $filter.Substring(0, $filter.Length - 1); $sel = 0 } }
            default {
                $ch = $key.KeyChar
                if ($Filterable) {
                    if ($ch -ne [char]0 -and -not [char]::IsControl($ch)) { $filter += $ch; $sel = 0; $scroll = 0 }
                } elseif ([char]::IsDigit($ch) -and $ch -ne '0') {
                    $d = [int][string]$ch
                    foreach ($kv in $num.GetEnumerator()) { if ($kv.Value -eq $d) { return $view[$kv.Key] } }
                } elseif ($ch -eq 'q' -or $ch -eq 'Q') {
                    return $null
                }
            }
        }
    }
}

# =====================================================================
#  Scrollable text page
# =====================================================================
function New-Lines { return , (New-Object System.Collections.ArrayList) }
function AL($List, [string]$T = '', [string]$F = 'Gray') {
    foreach ($part in ($T -split "`r?`n")) { [void]$List.Add([pscustomobject]@{ T = $part; F = $F }) }
}

function Wrap-Lines($Lines, [int]$w) {
    $out = New-Object System.Collections.ArrayList
    if ($w -lt 20) { $w = 20 }
    foreach ($l in $Lines) {
        $t = [string]$l.T
        if ($t.Length -le $w) { [void]$out.Add($l); continue }
        $indent = ''
        if ($t -match '^(\s*)') { $indent = $Matches[1] }
        if ($indent.Length -gt $w - 10) { $indent = '' }
        while ($t.Length -gt $w) {
            $cut = $t.LastIndexOf(' ', $w)
            if ($cut -le $indent.Length) { $cut = $w }
            [void]$out.Add([pscustomobject]@{ T = $t.Substring(0, $cut); F = $l.F })
            $t = $indent + $t.Substring($cut).TrimStart()
        }
        [void]$out.Add([pscustomobject]@{ T = $t; F = $l.F })
    }
    return , $out
}

function Show-Page([string]$Crumb, [string]$Title, $Lines) {
    $scroll = 0; $lastW = -1; $lastH = -1; $wrapped = $null
    Set-CursorVis $false
    while ($true) {
        $w = Get-W; $h = Get-H
        if ($w -ne $lastW -or $h -ne $lastH) {
            Reset-Screen; $lastW = $w; $lastH = $h
            $wrapped = Wrap-Lines $Lines ($w - 4)
        }
        Draw-Chrome $Crumb "$($script:C.Up)$($script:C.Down) PgUp PgDn scroll   Esc / Enter back"
        $y = 3
        if ($Title) { Write-Row $y (" $Title") 'White'; $y++ }
        Write-Row $y ''; $y++
        $rows = [Math]::Max(1, ($h - 2) - $y)
        $max = [Math]::Max(0, $wrapped.Count - $rows)
        if ($scroll -gt $max) { $scroll = $max }
        if ($scroll -lt 0) { $scroll = 0 }
        for ($r = 0; $r -lt $rows; $r++) {
            $i = $scroll + $r
            if ($i -lt $wrapped.Count) { Write-Row ($y + $r) ('   ' + $wrapped[$i].T) $wrapped[$i].F }
            else { Write-Row ($y + $r) '' }
        }
        if ($wrapped.Count -gt $rows) {
            $pos = " lines $($scroll + 1)-$([Math]::Min($wrapped.Count, $scroll + $rows)) of $($wrapped.Count) "
            Write-Row ($h - 2) (($script:C.H * 3) + $pos + ($script:C.H * [Math]::Max(0, $w - 3 - $pos.Length))) 'DarkGray'
        }
        $key = Read-KeyInput
        switch ($key.Key) {
            'UpArrow'   { $scroll-- }
            'DownArrow' { $scroll++ }
            'PageUp'    { $scroll -= $rows }
            'PageDown'  { $scroll += $rows }
            'Spacebar'  { $scroll += $rows }
            'Home'      { $scroll = 0 }
            'End'       { $scroll = $max }
            'Escape'    { return }
            'Enter'     { return }
            'Backspace' { return }
            default     { if ($key.KeyChar -eq 'q' -or $key.KeyChar -eq 'Q') { return } }
        }
    }
}

# =====================================================================
#  "Flow" screens: header + questions + live gpg output
# =====================================================================
function Start-Flow([string]$Crumb) {
    $script:FlowCrumb = $Crumb
    $script:FlowNotes = New-Object System.Collections.ArrayList
    Restore-Flow
}

function Restore-Flow {
    Reset-Screen
    Draw-Chrome $script:FlowCrumb ''
    try { [Console]::SetCursorPosition(0, $script:Top + 4) } catch { }
    Set-CursorVis $true
    foreach ($n in $script:FlowNotes) { KV $n.K $n.V }
    if ($script:FlowNotes.Count) { Write-Host '' }
}

function Note-Silent([string]$K, [string]$V) { [void]$script:FlowNotes.Add([pscustomobject]@{ K = $K; V = $V }) }

function Say([string]$T = '', [string]$F = 'Gray') { Write-Host ('  ' + $T) -ForegroundColor $F }

function KV([string]$K, [string]$V, [string]$F = 'White') {
    Write-Host ('  {0,-13}' -f ($K + ':')) -ForegroundColor DarkGray -NoNewline
    Write-Host $V -ForegroundColor $F
}

function Banner([string]$Text, [string]$Color) {
    $mark = switch ($Color) { 'Green' { '[ OK ]' } 'Red' { '[FAIL]' } 'Yellow' { '[ !! ]' } default { '[INFO]' } }
    Write-Host ''
    Write-Host ('  ' + $mark + '  ' + $Text) -ForegroundColor White
    Write-Host ''
}

function Clear-KeyBuffer {
    if ($null -ne $script:InputQueue) { return }
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { }
}

# All keyboard input goes through these two, so -SelfTest can feed scripted keys and lines.
function Read-KeyInput {
    if ($null -ne $script:InputQueue) {
        if ($script:InputQueue.Count -eq 0) { throw 'scripted input ran out: the UI is waiting for a key' }
        $x = $script:InputQueue.Dequeue()
        if ($x -isnot [ConsoleKeyInfo]) { throw "the UI wants a key, but the next scripted input is the line '$x'" }
        return $x
    }
    return [Console]::ReadKey($true)
}

function Read-LineInput {
    if ($null -ne $script:InputQueue) {
        if ($script:InputQueue.Count -eq 0) { throw 'scripted input ran out: the UI is waiting for a line of text' }
        $x = $script:InputQueue.Dequeue()
        if ($x -is [ConsoleKeyInfo]) { throw "the UI wants a line of text, but the next scripted input is the key $($x.Key) '$($x.KeyChar)'" }
        Write-Host ([string]$x)
        return [string]$x
    }
    return Read-Host
}

function Wait-Key([string]$Msg = 'Press any key to go back') {
    Write-Host ''
    Write-Host "  $Msg" -ForegroundColor DarkGray -NoNewline
    Clear-KeyBuffer
    [void](Read-KeyInput)
}

function Ask([string]$Prompt, [string]$Default, [string]$Label) {
    $p = "  $Prompt"
    if ($Default) { $p += " [$Default]" }
    Write-Host ($p + ': ') -ForegroundColor Cyan -NoNewline
    Clear-KeyBuffer
    $r = Read-LineInput
    if ([string]::IsNullOrWhiteSpace($r)) { $r = $Default } else { $r = $r.Trim() }
    if ($Label -and $r) { Note-Silent $Label $r }
    return $r
}

function Confirm([string]$Question, [bool]$DefaultYes = $false) {
    $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    Write-Host "  $Question $hint " -ForegroundColor Cyan -NoNewline
    Clear-KeyBuffer
    while ($true) {
        $k = Read-KeyInput
        if ($k.Key -eq 'Enter') { $ans = $DefaultYes; break }
        if ($k.Key -eq 'Escape') { $ans = $false; break }
        if ($k.KeyChar -eq 'y' -or $k.KeyChar -eq 'Y') { $ans = $true; break }
        if ($k.KeyChar -eq 'n' -or $k.KeyChar -eq 'N') { $ans = $false; break }
    }
    if ($ans) { Write-Host 'yes' -ForegroundColor White } else { Write-Host 'no' -ForegroundColor White }
    return $ans
}

function Read-Choice([string]$Prompt, [string[]]$Options, [int]$Default = 0) {
    Write-Host ''
    Say $Prompt 'White'
    for ($i = 0; $i -lt $Options.Count; $i++) {
        $d = if ($i -eq $Default) { '   (default)' } else { '' }
        Write-Host ("    [{0}] " -f ($i + 1)) -ForegroundColor Cyan -NoNewline
        Write-Host ($Options[$i] + $d)
    }
    Write-Host '  Choice (Enter = default, Esc = cancel): ' -ForegroundColor Cyan -NoNewline
    Clear-KeyBuffer
    while ($true) {
        $k = Read-KeyInput
        if ($k.Key -eq 'Enter') { Write-Host ($Default + 1); return $Default }
        if ($k.Key -eq 'Escape') { Write-Host 'cancelled'; return -1 }
        if ([char]::IsDigit($k.KeyChar)) {
            $n = [int][string]$k.KeyChar - 1
            if ($n -ge 0 -and $n -lt $Options.Count) { Write-Host ($n + 1); return $n }
        }
    }
}

function Read-Block([string]$What = 'text', [string]$EndPattern) {
    Write-Host ''
    Say "Paste or type the $What below." 'White'
    if ($EndPattern) { Say 'It ends automatically after the -----END ... line, or finish with a line containing only a dot ( . )' 'DarkGray' }
    else { Say 'Finish with a line containing only a dot ( . )' 'DarkGray' }
    Write-Host ''
    Clear-KeyBuffer
    $lines = New-Object System.Collections.Generic.List[string]
    while ($true) {
        $l = Read-LineInput
        if ($l -eq '.') { break }
        $lines.Add($l)
        if ($EndPattern -and $l -match $EndPattern) { break }
    }
    return ($lines -join "`n")
}

function Copy-Text([string]$Text) {
    if ($script:TestMode) { $script:LastClip = $Text; return $true }
    try { Set-Clipboard -Value $Text -ErrorAction Stop; return $true } catch { }
    try { $Text | clip.exe; return $true } catch { return $false }
}

# =====================================================================
#  Files: path prompt + built-in file browser
# =====================================================================
function Format-Size([double]$b) {
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0} B' -f $b)
}

function Get-FileTag([string]$Name) {
    if ($Name -match '\.(sig|asc|sign|gpg|pgp)$') { return '[sig]' }
    if ($Name -match '(?i)(sha\d*sums|checksum|\.sha\d+$|\.md5$)') { return '[sums]' }
    if ($Name -match '\.(key|pub)$') { return '[key]' }
    return ''
}

function Get-Places {
    $list = @()
    if ($env:USERPROFILE) {
        foreach ($p in @(@('Downloads', 'Downloads'), @('Desktop', 'Desktop'), @('Documents', 'Documents'))) {
            $full = Join-Path $env:USERPROFILE $p[1]
            if (Test-Path -LiteralPath $full) { $list += [pscustomobject]@{ Name = $p[0]; Path = $full } }
        }
    }
    $list += [pscustomobject]@{ Name = 'GnuPG folder (this USB)'; Path = $script:Gp.Root }
    if ($script:Gp.Home -and (Test-Path -LiteralPath $script:Gp.Home)) {
        $list += [pscustomobject]@{ Name = 'GnuPG home (keyring)'; Path = $script:Gp.Home }
    }
    return $list
}

function Select-File([string]$Title = 'Pick a file') {
    $dir = $script:LastDir
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { $dir = '::places' }
    while ($true) {
        $items = New-Object System.Collections.ArrayList
        $index = 0
        if ($dir -eq '::places') {
            [void]$items.Add((New-MenuSep 'Quick places'))
            foreach ($pl in (Get-Places)) { [void]$items.Add((New-MenuItem $pl.Name @{ T = 'dir'; P = $pl.Path } $pl.Path 'Cyan')) }
            [void]$items.Add((New-MenuSep 'Drives'))
            foreach ($d in [IO.DriveInfo]::GetDrives()) {
                try {
                    if (-not $d.IsReady) { continue }
                    $hint = '{0}  {1}  {2} free' -f $d.VolumeLabel, $d.DriveType, (Format-Size $d.AvailableFreeSpace)
                    [void]$items.Add((New-MenuItem $d.Name @{ T = 'dir'; P = $d.RootDirectory.FullName } $hint 'Cyan'))
                } catch { }
            }
            $info = @('Choose where to look')
            $index = 1
        } else {
            $parent = Split-Path $dir -Parent
            $up = if ($parent) { $parent } else { '::places' }
            [void]$items.Add((New-MenuItem '..' @{ T = 'dir'; P = $up } 'up one folder' 'DarkGray'))
            [void]$items.Add((New-MenuItem '[places & drives]' @{ T = 'dir'; P = '::places' } '' 'DarkGray'))
            $dirs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)
            $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Sort-Object Name)
            foreach ($d in $dirs) { [void]$items.Add((New-MenuItem ($d.Name + '\') @{ T = 'dir'; P = $d.FullName } 'folder' 'Cyan')) }
            foreach ($f in $files) {
                $hint = '{0,10}   {1:yyyy-MM-dd HH:mm}   {2}' -f (Format-Size $f.Length), $f.LastWriteTime, (Get-FileTag $f.Name)
                [void]$items.Add((New-MenuItem $f.Name @{ T = 'file'; P = $f.FullName } $hint 'Gray'))
            }
            if ($files.Count) { $index = 2 + $dirs.Count } elseif ($dirs.Count) { $index = 2 }
            $info = @(
                [pscustomobject]@{ T = $dir; F = 'White' },
                [pscustomobject]@{ T = '[sig] = signature / encrypted file    [sums] = checksum list    [key] = key file'; F = 'DarkGray' }
            )
        }
        $c = Show-Menu -Crumb "$($script:FlowCrumb) > browse" -Title $Title -Info $info -Items $items -Filterable -Index $index
        if (-not $c) { return $null }
        if ($c.Value.T -eq 'dir') { $dir = $c.Value.P }
        else { $script:LastDir = Split-Path $c.Value.P -Parent; return $c.Value.P }
    }
}

function Clean-Path([string]$p) {
    $p = $p.Trim()
    if ($p.StartsWith('& ')) { $p = $p.Substring(2).Trim() }
    $p = $p.Trim('"').Trim("'")
    $p = [Environment]::ExpandEnvironmentVariables($p)
    if ($p.StartsWith('~') -and $env:USERPROFILE) { $p = $env:USERPROFILE + $p.Substring(1) }
    if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $script:LastDir $p }
    try { $p = [IO.Path]::GetFullPath($p) } catch { }
    return $p
}

function Ask-Path {
    param([string]$Prompt, [string]$Label = 'File', [string]$Default, [switch]$Save)
    while ($true) {
        Write-Host ''
        Say $Prompt 'White'
        if ($Save) { Say 'Enter = accept the suggestion, or type another path' 'DarkGray' }
        elseif ($Default) { Say 'Enter = use the suggestion    b = browse    or drag & drop / type a path' 'DarkGray' }
        else { Say 'Enter = browse    or drag & drop a file into this window / type a path' 'DarkGray' }
        $r = Ask 'Path' $Default
        if (-not $Save -and ((-not $r) -or $r -eq 'b')) {
            $r = Select-File -Title $Prompt
            Restore-Flow
            if (-not $r) { return $null }
        }
        if (-not $r) { return $null }
        $p = Clean-Path $r
        if (-not $Save -and -not (Test-Path -LiteralPath $p -PathType Leaf)) { Say "Not found: $p" 'Red'; continue }
        if ($Save) {
            $d = Split-Path $p -Parent
            if ($d -and -not (Test-Path -LiteralPath $d)) { Say "That folder does not exist: $d" 'Red'; continue }
        }
        $script:LastDir = Split-Path $p -Parent
        Note-Silent $Label $p
        Restore-Flow
        return $p
    }
}

# Returns @('--yes') if the user agrees to overwrite, @() if the file is new, $null to cancel
function Get-OverwriteArgs([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return , @() }
    if (Confirm "$([IO.Path]::GetFileName($Path)) already exists. Overwrite it?") { return , @('--yes') }
    return $null
}

# =====================================================================
#  Running gpg
# =====================================================================
function Get-CommonArgs {
    if ($script:S.Pinentry -eq 'terminal') { return @('--pinentry-mode', 'loopback') }
    return @()
}

function Format-Cmd([string[]]$a) {
    $parts = foreach ($x in $a) { if ($x -match '[\s"<>|&]' -or $x -eq '') { '"' + $x + '"' } else { $x } }
    return 'gpg ' + ($parts -join ' ')
}

# Runs gpg straight in the console (so prompts and passphrase dialogs work).
# Result code goes to $script:LastCode. Call it as a statement, never capture it.
function Invoke-GpgLive([string[]]$GpgArgs) {
    $a = @($script:HomeArgs) + @(Get-CommonArgs) + $GpgArgs
    Write-Host ''
    Write-Host ('  > ' + (Format-Cmd $GpgArgs)) -ForegroundColor DarkGray
    Write-Host ''
    & $script:Gp.Gpg @a
    $script:LastCode = $LASTEXITCODE
}

# Arguments put in front of every captured gpg call: the test keyring (self-test only) and the
# passphrase setting. With "typed in this terminal" gpg asks on the console itself, even though
# its output is being captured. Skipped if the caller already chose a --pinentry-mode.
function Get-CaptureArgs([string[]]$GpgArgs) {
    $pre = @($script:HomeArgs)
    if ($GpgArgs -notcontains '--pinentry-mode') { $pre += @(Get-CommonArgs) }
    return , $pre
}

# Runs gpg and captures its output (stdout in .Out, stderr in .Err)
function Invoke-GpgCapture {
    param([string[]]$GpgArgs, [string]$InputText)
    $pfx = Get-CaptureArgs $GpgArgs
    $a = @($pfx) + $GpgArgs
    $out = New-Object System.Collections.Generic.List[string]
    $err = New-Object System.Collections.Generic.List[string]
    $tf = $null
    if ($PSBoundParameters.ContainsKey('InputText')) {
        # gpg does not reliably read a stdin pipe here, so hand it a short-lived file instead.
        # It lives in GnuPG's own cache folder and is zeroed and deleted right after.
        $dir = Join-Path $script:Gp.Root 'usr\local\var\cache\gnupg'
        if (-not (Test-Path -LiteralPath $dir)) { $dir = [IO.Path]::GetTempPath() }
        $tf = Join-Path $dir ('gpgtui-' + [guid]::NewGuid().ToString('N') + '.txt')
        [IO.File]::WriteAllText($tf, (($InputText -replace "`r`n", "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $opt = @()
        foreach ($c in '--encrypt', '--clearsign', '--sign', '--symmetric', '--detach-sign') {
            if ($GpgArgs -contains $c) { $opt = @('--output', '-'); break }
        }
        $a = @($pfx) + $opt + $GpgArgs + @($tf)
    }
    try {
        $all = & $script:Gp.Gpg @a 2>&1
        $code = $LASTEXITCODE
    } finally {
        if ($tf -and (Test-Path -LiteralPath $tf)) {
            try { $len = (Get-Item -LiteralPath $tf).Length; [IO.File]::WriteAllBytes($tf, (New-Object byte[] $len)) } catch { }
            Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($x in @($all)) {
        if ($x -is [System.Management.Automation.ErrorRecord]) {
            $m = if ($x.Exception -and $x.Exception.Message) { $x.Exception.Message } else { $x.ToString() }
            $err.Add($m)
        } elseif ($null -ne $x) { $out.Add([string]$x) }
    }
    [pscustomobject]@{ Out = $out; Err = $err; Code = $code }
}

# Imports / fetches keys. Success = gpg reported IMPORT_OK for at least one key, whatever the
# exit code says: gpg also exits with an error for harmless side warnings (e.g. an agent hiccup).
function Invoke-GpgImport {
    param([string[]]$GpgArgs, [string]$InputText)
    Write-Host ''
    if ($PSBoundParameters.ContainsKey('InputText')) {
        Write-Host ('  > ' + (Format-Cmd $GpgArgs) + '   (text from the window)') -ForegroundColor DarkGray
        $r = Invoke-GpgCapture (@('--status-fd', '1') + $GpgArgs) -InputText $InputText
    } else {
        Write-Host ('  > ' + (Format-Cmd $GpgArgs)) -ForegroundColor DarkGray
        $r = Invoke-GpgCapture (@('--status-fd', '1') + $GpgArgs)
    }
    $oks = @($r.Out | Where-Object { $_ -match '^\[GNUPG:\] IMPORT_OK ' })
    $ok = $oks.Count -gt 0
    # IMPORT_OK <flags> <fpr>: 0 = nothing changed, 1 new key, 2 new user IDs, 4 new signatures,
    # 8 new subkeys, 16 contains a secret key. OR them together for the whole import.
    $script:LastImportFlags = 0
    foreach ($x in $oks) { if ($x -match 'IMPORT_OK (\d+)') { $script:LastImportFlags = $script:LastImportFlags -bor [int]$Matches[1] } }
    $script:LastCode = if ($ok) { 0 } elseif ($r.Code) { $r.Code } else { 1 }
    Show-GpgMessages $r.Err
    return $ok
}

# Like Report, but says what an import really did (gpg's "unchanged" is not an import)
function Report-Import([string]$Ok, [string]$Fail) {
    if ($script:LastCode -ne 0) { Banner $Fail 'Red'; return }
    $f = [int]$script:LastImportFlags
    if ($f -eq 0) { Banner 'KEY ALREADY IN YOUR KEYRING (unchanged)' 'Green'; return }
    if ($f -band 1) { Banner $Ok 'Green'; return }
    $what = @()
    if ($f -band 2) { $what += 'new user IDs' }
    if ($f -band 4) { $what += 'new signatures' }
    if ($f -band 8) { $what += 'new subkeys' }
    if ($f -band 16) { $what += 'secret key' }
    Banner ('KEY UPDATED  -  ' + ($what -join ', ')) 'Green'
}

function Report([string]$Ok, [string]$Fail) {
    if ($script:LastCode -eq 0) { Banner $Ok 'Green' } else { Banner $Fail 'Red' }
}

function Show-GpgMessages($Lines) {
    $l = @($Lines | Where-Object { $_ -and $_.Trim() })
    if (-not $l.Count) { return }
    Write-Host ''
    Say 'gpg said:' 'DarkGray'
    foreach ($x in $l) { Say ('  ' + $x) 'DarkGray' }
}

# =====================================================================
#  Keys: parsing gpg --with-colons
# =====================================================================
function Get-F($arr, [int]$i) { if ($i -lt $arr.Count) { return $arr[$i] }; return '' }

function ConvertFrom-GpgTime([string]$t) {
    if (-not $t) { return $null }
    if ($t -match '^\d+$') { return ([DateTimeOffset]::FromUnixTimeSeconds([long]$t)).LocalDateTime }
    if ($t -match '^\d{8}T\d{6}$') { return [datetime]::ParseExact($t, 'yyyyMMddTHHmmss', $null) }
    return $null
}

function Unescape-Colon([string]$s) {
    return [regex]::Replace($s, '\\x([0-9a-fA-F]{2})', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
}

function Format-Algo([string]$Algo, [string]$Len, [string]$Curve) {
    if ($Curve) { return $Curve }
    switch ($Algo) {
        '1'  { return "rsa$Len" }
        '16' { return "elg$Len" }
        '17' { return "dsa$Len" }
        '18' { return 'ecdh' }
        '19' { return 'ecdsa' }
        '22' { return 'eddsa' }
        default { return "algo$Algo/$Len" }
    }
}

function Format-Caps([string]$c) {
    $names = @()
    if ($c -cmatch 's') { $names += 'sign' }
    if ($c -cmatch 'c') { $names += 'certify' }
    if ($c -cmatch 'e') { $names += 'encrypt' }
    if ($c -cmatch 'a') { $names += 'auth' }
    if (-not $names.Count) { return '-' }
    return ($names -join ', ')
}

function Get-ValidityInfo([string]$v) {
    switch ($v) {
        'u' { return @{ T = 'ultimate (your own key)'; F = 'Green' } }
        'f' { return @{ T = 'full (certified)'; F = 'Green' } }
        'm' { return @{ T = 'marginal'; F = 'Yellow' } }
        'r' { return @{ T = 'REVOKED'; F = 'Red' } }
        'e' { return @{ T = 'EXPIRED'; F = 'Red' } }
        'i' { return @{ T = 'invalid'; F = 'Red' } }
        'd' { return @{ T = 'disabled'; F = 'DarkGray' } }
        'n' { return @{ T = 'never trusted'; F = 'Red' } }
        default { return @{ T = 'not certified by you'; F = 'Yellow' } }
    }
}

$script:ListArgs = @('--batch', '--with-colons', '--fixed-list-mode', '--with-fingerprint', '--with-subkey-fingerprint')

function Get-Keys([switch]$Secret) {
    $cmd = if ($Secret) { '--list-secret-keys' } else { '--list-keys' }
    $r = Invoke-GpgCapture ($script:ListArgs + @($cmd))
    $keys = ConvertFrom-GpgColons $r.Out
    return , $keys
}

# Keys inside a key file, without importing them
function Get-KeyFileKeys([string]$Path) {
    $r = Invoke-GpgCapture ($script:ListArgs + @('--show-keys', $Path))
    $keys = ConvertFrom-GpgColons $r.Out
    return , $keys
}

function ConvertFrom-GpgColons($Lines) {
    $keys = New-Object System.Collections.ArrayList
    $cur = $null; $last = $null
    foreach ($l in @($Lines)) {
        if (-not $l) { continue }
        $f = ([string]$l).Split(':')
        $rec = $f[0]
        if ($rec -eq 'pub' -or $rec -eq 'sec') {
            $cur = [pscustomobject]@{
                Fpr = ''; KeyId = (Get-F $f 4); Validity = (Get-F $f 1)
                Algo = (Format-Algo (Get-F $f 3) (Get-F $f 2) (Get-F $f 16))
                Created = (ConvertFrom-GpgTime (Get-F $f 5)); Expires = (ConvertFrom-GpgTime (Get-F $f 6))
                Caps = (Get-F $f 11)
                Uids = (New-Object System.Collections.ArrayList)
                Subs = (New-Object System.Collections.ArrayList)
                HasSecret = ($rec -eq 'sec')
            }
            [void]$keys.Add($cur); $last = $cur
        } elseif ($rec -eq 'sub' -or $rec -eq 'ssb') {
            if ($cur) {
                $s = [pscustomobject]@{
                    Fpr = ''; KeyId = (Get-F $f 4); Validity = (Get-F $f 1)
                    Algo = (Format-Algo (Get-F $f 3) (Get-F $f 2) (Get-F $f 16))
                    Created = (ConvertFrom-GpgTime (Get-F $f 5)); Expires = (ConvertFrom-GpgTime (Get-F $f 6))
                    Caps = (Get-F $f 11)
                }
                [void]$cur.Subs.Add($s); $last = $s
            }
        } elseif ($rec -eq 'fpr') {
            if ($last -and -not $last.Fpr) { $last.Fpr = (Get-F $f 9) }
        } elseif ($rec -eq 'uid') {
            if ($cur) { [void]$cur.Uids.Add((Unescape-Colon (Get-F $f 9))) }
            $last = $null
        }
    }
    return , $keys
}

function Get-AllKeys {
    $pub = Get-Keys
    $sec = Get-Keys -Secret
    $secF = @{}
    foreach ($k in $sec) { if ($k.Fpr) { $secF[$k.Fpr] = $true } }
    foreach ($k in $pub) { if ($secF.ContainsKey($k.Fpr)) { $k.HasSecret = $true } }
    return , $pub
}

function Find-Key([string]$Fpr) {
    $all = Get-AllKeys
    foreach ($k in $all) { if ($k.Fpr -eq $Fpr) { return $k } }
    return $null
}

function Format-Fpr([string]$f) {
    if (-not $f) { return '' }
    $g = @(for ($i = 0; $i -lt $f.Length; $i += 4) { $f.Substring($i, [Math]::Min(4, $f.Length - $i)) })
    if ($g.Count -eq 10) { return (($g[0..4] -join ' ') + '  ' + ($g[5..9] -join ' ')) }
    return ($g -join ' ')
}

function Key-Label($k) { if ($k.Uids.Count) { return [string]$k.Uids[0] }; return '(no user ID)' }

function Key-Short($k) {
    if ($k.Fpr.Length -ge 16) { return (Format-Fpr $k.Fpr.Substring($k.Fpr.Length - 16)) }
    return $k.KeyId
}

function Test-KeyExpired($k) {
    return ($k.Validity -eq 'e' -or ($k.Expires -and $k.Expires -lt (Get-Date)))
}

function Key-Hint($k) {
    $exp = if ($k.Expires) { 'exp ' + $k.Expires.ToString('yyyy-MM-dd') } else { 'no expiry' }
    $tags = @()
    if ($k.HasSecret) { $tags += 'YOURS' }
    if ($k.Validity -eq 'r') { $tags += 'REVOKED' }
    elseif (Test-KeyExpired $k) { $tags += 'EXPIRED' }
    elseif (-not $k.HasSecret) {
        # Only full validity counts as certified; marginal alone is not enough (gpg agrees).
        if ($k.Validity -eq 'f') { $tags += 'certified' }
        elseif ($k.Validity -eq 'm') { $tags += 'marginal' }
    }
    return ('{0,-10} {1}   {2,-14} {3}' -f $k.Algo, (Key-Short $k), $exp, ($tags -join ', '))
}

function Key-Color($k) {
    if ($k.Validity -eq 'r' -or $k.Validity -eq 'i' -or (Test-KeyExpired $k)) { return 'DarkGray' }
    if ($k.HasSecret) { return 'Green' }
    if ($k.Validity -eq 'f') { return 'Cyan' }
    return 'Gray'
}

function Safe-Name($k) {
    $n = ((Key-Label $k) -replace '<.*?>', '' -replace '\(.*?\)', '').Trim()
    $n = $n -replace '[^\w\-]+', '_'
    if (-not $n) { $n = 'key' }
    return ('{0}_{1}' -f $n, $k.Fpr.Substring([Math]::Max(0, $k.Fpr.Length - 8)))
}

function Select-Key([string]$Title, [switch]$Secret) {
    $keys = if ($Secret) { Get-Keys -Secret } else { Get-AllKeys }
    if ($keys.Count -eq 0) { return $null }
    $items = @(foreach ($k in $keys) { New-MenuItem (Key-Label $k) $k (Key-Hint $k) (Key-Color $k) })
    $c = Show-Menu -Crumb "$($script:FlowCrumb) > choose key" -Title $Title -Items $items -Filterable
    if ($c) { return $c.Value }
    return $null
}

function Pick-OwnKey([string]$Purpose = 'Use which of your keys?') {
    $sec = Get-Keys -Secret
    if ($sec.Count -eq 0) {
        Banner 'YOU DO NOT HAVE A KEY PAIR YET' 'Yellow'
        Say 'Create one first: Keys > Create a new key pair.' 'Gray'
        return $null
    }
    if ($sec.Count -eq 1) { $k = $sec[0] }
    else {
        $k = Select-Key $Purpose -Secret
        if (-not $k) { Restore-Flow; return $null }
    }
    Note-Silent 'Your key' (Key-Label $k)
    Restore-Flow
    return $k
}

# =====================================================================
#  VERIFY
# =====================================================================
function Parse-VerifyStatus($r) {
    $sigs = New-Object System.Collections.ArrayList
    $cur = $null; $nodata = $false
    $starters = @('GOODSIG', 'BADSIG', 'EXPSIG', 'EXPKEYSIG', 'REVKEYSIG', 'ERRSIG')

    foreach ($l in $r.Out) {
        if ($l -notmatch '^\[GNUPG:\] (\S+)\s*(.*)$') { continue }
        $kw = $Matches[1]; $rest = $Matches[2]
        $p = @($rest -split ' ')
        if ($kw -eq 'NEWSIG' -or (-not $cur -and $starters -contains $kw)) {
            $cur = [pscustomobject]@{ State = ''; KeyId = ''; Uid = ''; Fpr = ''; Date = ''; Trust = '' }
            [void]$sigs.Add($cur)
            if ($kw -eq 'NEWSIG') { continue }
        }
        $uid = ''
        if ($p.Count -gt 1) { $uid = [uri]::UnescapeDataString($rest.Substring($p[0].Length).Trim()) }
        switch ($kw) {
            'GOODSIG'   { $cur.State = 'GOOD';   $cur.KeyId = $p[0]; $cur.Uid = $uid }
            'BADSIG'    { $cur.State = 'BAD';    $cur.KeyId = $p[0]; $cur.Uid = $uid }
            'EXPSIG'    { $cur.State = 'EXPSIG'; $cur.KeyId = $p[0]; $cur.Uid = $uid }
            'EXPKEYSIG' { $cur.State = 'EXPKEY'; $cur.KeyId = $p[0]; $cur.Uid = $uid }
            'REVKEYSIG' { $cur.State = 'REVKEY'; $cur.KeyId = $p[0]; $cur.Uid = $uid }
            'ERRSIG' {
                if (-not $cur.State) { $cur.State = 'ERR' }
                $cur.KeyId = $p[0]
                if ($p.Count -gt 6 -and $p[6] -and $p[6] -ne '-') { $cur.Fpr = $p[6] }
                if ($p.Count -gt 4 -and $p[4] -match '^\d+$') { $cur.Date = (ConvertFrom-GpgTime $p[4]).ToString('yyyy-MM-dd HH:mm') }
            }
            'NO_PUBKEY' { if ($cur) { $cur.State = 'NOKEY'; $cur.KeyId = $p[0] } }
            'VALIDSIG' {
                if ($cur) {
                    $cur.Fpr = if ($p.Count -ge 10 -and $p[9]) { $p[9] } else { $p[0] }
                    if ($p.Count -gt 2 -and $p[2] -match '^\d+$') { $cur.Date = (ConvertFrom-GpgTime $p[2]).ToString('yyyy-MM-dd HH:mm') }
                    elseif ($p.Count -gt 1) { $cur.Date = $p[1] }
                }
            }
            'NODATA' { $nodata = $true }
            default { if ($cur -and $kw -like 'TRUST_*') { $cur.Trust = $kw.Substring(6) } }
        }
    }
    return [pscustomobject]@{ Sigs = $sigs; NoData = $nodata }
}

function Show-VerifyResult($r) {
    $script:Retry = $false
    $parsed = Parse-VerifyStatus $r
    $sigs = $parsed.Sigs
    $nodata = $parsed.NoData

    if ($sigs.Count -eq 0) {
        if ($nodata) {
            Banner 'NO SIGNATURE FOUND' 'Red'
            Say "That file doesn't contain an OpenPGP signature. Did you pick the right .sig / .asc?" 'Gray'
        } else {
            Banner 'COULD NOT CHECK THE SIGNATURE' 'Red'
        }
        Show-GpgMessages $r.Err
        return
    }

    foreach ($s in $sigs) {
        switch ($s.State) {
            'GOOD'   { Banner 'GOOD SIGNATURE' 'Green' }
            'BAD'    { Banner 'BAD SIGNATURE  -  DO NOT TRUST THIS FILE' 'Red' }
            'EXPKEY' { Banner 'GOOD SIGNATURE, BUT THE SIGNING KEY HAS EXPIRED' 'Yellow' }
            'EXPSIG' { Banner 'THE SIGNATURE ITSELF HAS EXPIRED' 'Yellow' }
            'REVKEY' { Banner 'SIGNED WITH A REVOKED KEY  -  DO NOT TRUST' 'Red' }
            'NOKEY'  { Banner "CAN'T CHECK YET: YOU DON'T HAVE THE SIGNER'S PUBLIC KEY" 'Yellow' }
            default  { Banner 'COULD NOT CHECK THE SIGNATURE' 'Red' }
        }
        Write-Host ''
        if ($s.Uid) { KV 'Signed by' $s.Uid }
        if ($s.Fpr) { KV 'Fingerprint' (Format-Fpr $s.Fpr) 'Cyan' } elseif ($s.KeyId) { KV 'Key ID' $s.KeyId 'Cyan' }
        if ($s.Date) { KV 'Signed on' $s.Date }

        if ($s.State -eq 'GOOD' -or $s.State -eq 'EXPKEY') {
            switch ($s.Trust) {
                'ULTIMATE' { KV 'Key trust' 'your own key' 'Green' }
                'FULLY'    { KV 'Key trust' 'certified - you already confirmed this key' 'Green' }
                'MARGINAL' { KV 'Key trust' 'marginal (partly trusted through the web of trust)' 'Yellow' }
                default    { KV 'Key trust' 'NOT CERTIFIED' 'Yellow' }
            }
        }
        if ($s.State -eq 'BAD') {
            Write-Host ''
            Say 'Either the file was changed after it was signed, the download is damaged,' 'Red'
            Say 'or this signature belongs to a different file. Delete it and download again' 'Red'
            Say 'from the official source.' 'Red'
        }
        if ($s.State -eq 'NOKEY') {
            $id = if ($s.Fpr) { $s.Fpr } else { $s.KeyId }
            Write-Host ''
            Say "Best: download the developer's public key from their official website and import it." 'Gray'
            Say 'Quicker: fetch it from a keyserver (then compare the fingerprint with the official one).' 'Gray'
            if ($script:NoKeyOffer) { continue }   # the user already said "Not now" in step 3
            $ch = Read-Choice 'Get the key now?' @("Fetch $id from $($script:S.Keyserver)", 'Import a key file I downloaded', 'Not now') 0
            if ($ch -eq 0) {
                [void](Invoke-GpgImport @('--keyserver', $script:S.Keyserver, '--recv-keys', $id))
                if ($script:LastCode -eq 0) { $script:Retry = $true; return }
                Banner 'COULD NOT FETCH THE KEY' 'Red'
                Say 'Try another keyserver under Settings, or import the key file from the official site.' 'Gray'
            } elseif ($ch -eq 1) {
                $kf = Ask-Path 'The public key file (.asc / .gpg / .key)' -Label 'Key file'
                if ($kf) {
                    [void](Invoke-GpgImport @('--import', $kf))
                    if ($script:LastCode -eq 0) { $script:Retry = $true; return }
                    Banner 'IMPORT FAILED' 'Red'
                }
            }
        }
    }
    Show-GpgMessages $r.Err
}

# True if the file is a detached OpenPGP signature: armored "BEGIN PGP SIGNATURE", or binary data
# whose first packet is a signature packet (tag 2). Encrypted .gpg files (tags 1/3) are not.
# Reads only the first bytes, so it is safe on huge files and never asks for a passphrase.
function Test-IsDetachedSig([string]$Path) {
    $buf = New-Object byte[] 64
    $n = 0
    try {
        $fs = [IO.File]::OpenRead($Path)
        try { $n = $fs.Read($buf, 0, 64) } finally { $fs.Dispose() }
    } catch { return $false }
    if ($n -lt 1) { return $false }
    $start = 0
    if ($n -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) { $start = 3 }
    $txt = [Text.Encoding]::ASCII.GetString($buf, $start, $n - $start).TrimStart()
    if ($txt.StartsWith('-----BEGIN PGP SIGNATURE-----')) { return $true }
    if ($txt.StartsWith('-----BEGIN')) { return $false }
    $b = [int]$buf[0]
    if (-not ($b -band 0x80)) { return $false }
    $tag = if ($b -band 0x40) { $b -band 0x3F } else { ($b -shr 2) -band 0x0F }
    return ($tag -eq 2)
}

# Which key made a signature: @{ Fpr; KeyId } read from the signature packet, or $null.
# The fingerprint is usually the signing SUBKEY's, not the primary key's.
function Get-SigIssuer([string]$SigFile) {
    $r = Invoke-GpgCapture @('--batch', '--list-packets', $SigFile)
    $fpr = ''; $kid = ''
    foreach ($l in $r.Out) {
        if (-not $fpr -and $l -match 'issuer fpr v\d+ ([0-9A-Fa-f]{40,64})') { $fpr = $Matches[1].ToUpper() }
        if (-not $kid -and $l -match ':signature packet:.*keyid ([0-9A-Fa-f]{16})') { $kid = $Matches[1].ToUpper() }
    }
    if (-not $fpr -and -not $kid) { return $null }
    return [pscustomobject]@{ Fpr = $fpr; KeyId = $kid }
}

# The key (primary or any subkey) that matches a signature issuer, or $null
function Find-KeyForIssuer($Keys, $Issuer) {
    if (-not $Issuer) { return $null }
    foreach ($k in @($Keys)) {
        if (-not $k) { continue }
        foreach ($x in (@($k) + @($k.Subs))) {
            if (-not $x) { continue }
            if ($Issuer.Fpr -and $x.Fpr -eq $Issuer.Fpr) { return $k }
            if ($Issuer.KeyId -and ($x.KeyId -eq $Issuer.KeyId -or ($x.Fpr -and $x.Fpr.EndsWith($Issuer.KeyId)))) { return $k }
        }
    }
    return $null
}

# A likely public-key file next to the download (e.g. tails-signing.key), newest first
function Find-KeyFileNear([string]$Dir, [string[]]$Exclude = @()) {
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return $null }
    $c = @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue | Where-Object {
            ($Exclude -notcontains $_.FullName) -and (
                $_.Name -match '\.(key|pub)$' -or
                ($_.Name -match '\.(asc|gpg|pgp)$' -and $_.Name -match '(?i)(key|pub|signing)'))
        } | Sort-Object LastWriteTime -Descending)
    if ($c.Count) { return $c[0].FullName }
    return $null
}

# Step 3 of "Check a signature": make sure we have the signer's public key.
# Returns $false only if the user pressed Esc to cancel the whole check.
function Ask-SignerKey([string]$Sig, [string]$File) {
    $iss = if (Test-IsDetachedSig $Sig) { Get-SigIssuer $Sig } else { $null }
    $have = if ($iss) { Find-KeyForIssuer (Get-AllKeys) $iss } else { $null }
    $id = ''
    if ($iss) { $id = if ($iss.Fpr) { $iss.Fpr } else { $iss.KeyId } }
    $ks = $script:S.Keyserver -replace '^hkps?://', ''

    Write-Host ''
    if ($have) {
        Say "The signer's public key is already in your keyring:" 'Gray'
        KV 'Key' (Key-Label $have)
        KV 'Fingerprint' (Format-Fpr $have.Fpr) 'Cyan'
        $acts = @('use', 'import', 'fetch')
        $opts = @('Use the key already in my keyring', 'Import a key file (.key / .asc) anyway', "Fetch it again from $ks")
    } elseif ($iss) {
        Say "Signed by key $id - it is not in your keyring yet." 'Yellow'
        Say "Best: import the key file from the project's official website. Quicker: fetch it from a keyserver." 'DarkGray'
        $acts = @('import', 'fetch', 'skip')
        $opts = @('Import a key file I downloaded (.key / .asc)', "Fetch it from $ks", 'Not now (check the signature anyway)')
    } else {
        Say "Couldn't tell which key made this signature (is it really a .sig / .asc?)." 'Yellow'
        $acts = @('import', 'skip')
        $opts = @('Import a key file I downloaded (.key / .asc)', 'Not now (check the signature anyway)')
    }
    $ch = Read-Choice "Step 3: the signer's public key" $opts 0
    if ($ch -lt 0) { return $false }

    switch ($acts[$ch]) {
        'import' {
            $near = Find-KeyFileNear (Split-Path $Sig -Parent) @($Sig, $File)
            $kf = Ask-Path "Step 3: the signer's public key file (.key / .asc)" -Label 'Key file' -Default $near
            if (-not $kf) { return $true }
            if ($iss -and -not (Find-KeyForIssuer (Get-KeyFileKeys $kf) $iss)) {
                Banner 'THAT KEY FILE DID NOT MAKE THIS SIGNATURE' 'Yellow'
                Say "The signature was made by key $id, which is not in $([IO.Path]::GetFileName($kf))." 'Gray'
                Say 'Importing it will not help check this file. Did you download the right key?' 'Gray'
                if (-not (Confirm 'Import it anyway?')) { return $true }
            }
            [void](Invoke-GpgImport @('--import', $kf))
            Report-Import 'KEY IMPORTED' 'IMPORT FAILED'
        }
        'fetch' {
            [void](Invoke-GpgImport @('--keyserver', $script:S.Keyserver, '--recv-keys', $id))
            Report-Import 'KEY FETCHED' 'COULD NOT FETCH THE KEY (try importing the key file instead)'
        }
        'skip' { $script:NoKeyOffer = $true }
    }
    return $true
}

# gpg 2.5 turns on --with-subkey-fingerprint by default, which prints the signer's fingerprints
# as bare hex. The standard gpg 2.5 option --without-subkey-fingerprint brings back the labelled
#   Primary key fingerprint: XXXX XXXX ...      Subkey fingerprint: XXXX XXXX ...
# gpg 2.4 and older already print those labels and reject the option, so it is only added for 2.5+.
function Get-VerifyOpts {
    $v = $null
    if ($script:Gp -and [version]::TryParse((([string]$script:Gp.Version) -replace '[^0-9.].*$', ''), [ref]$v) -and
        $v -ge [version]'2.5') { return , @('--without-subkey-fingerprint') }
    return , @()
}

function Run-Verify {
    param([string[]]$Files = @(), [string]$InputText)
    while ($true) {
        $a = @('--status-fd', '1') + (Get-VerifyOpts) + @('--verify') + $Files
        Write-Host ''
        Write-Host ('  > ' + (Format-Cmd ((Get-VerifyOpts) + @('--verify') + $Files))) -ForegroundColor DarkGray
        if ($PSBoundParameters.ContainsKey('InputText')) { $r = Invoke-GpgCapture $a -InputText $InputText }
        else { $r = Invoke-GpgCapture $a }
        Show-VerifyResult $r
        if ($script:Retry) {
            Write-Host ''
            Say 'Key imported - checking again...' 'Cyan'
            continue
        }
        break
    }
    $script:NoKeyOffer = $false
    Wait-Key
}

function Do-VerifyDetached {
    Start-Flow 'Verify > Check a signature'
    Say 'Proves a file was signed by the key holder and has not been changed since.' 'DarkGray'
    Say 'You need: the file, its signature (.sig/.asc), and the signer''s public key (.key/.asc, or fetch it).' 'DarkGray'
    $file = Ask-Path 'Step 1: the file you downloaded (not the signature)' -Label 'File'
    if (-not $file) { return }
    $sig = $null
    if ($file -match '\.(sig|asc|sign|gpg)$') {
        $base = $file -replace '\.(sig|asc|sign|gpg)$', ''
        # only pair it if it really is a signature (a .gpg next to its file may be an encrypted copy)
        if ((Test-Path -LiteralPath $base -PathType Leaf) -and (Test-IsDetachedSig $file)) {
            $sig = $file; $file = $base
            $script:FlowNotes.Clear()
            Note-Silent 'File' $file; Note-Silent 'Signature' $sig
            Restore-Flow
            Say 'You picked the signature, so I paired it with the file next to it.' 'Yellow'
        }
    }
    if (-not $sig) {
        $default = $null
        foreach ($ext in '.sig', '.asc', '.sign', '.gpg') {
            $cand = $file + $ext
            if ((Test-Path -LiteralPath $cand -PathType Leaf) -and (Test-IsDetachedSig $cand)) { $default = $cand; break }
        }
        $sig = Ask-Path 'Step 2: the signature file (.sig / .asc)' -Label 'Signature' -Default $default
        if (-not $sig) { return }
    }
    if (-not (Ask-SignerKey $sig $file)) { return }
    Run-Verify -Files @($sig, $file)
}

function Do-VerifySingle {
    Start-Flow 'Verify > Signed file'
    Say 'For a clearsigned / signed file (signature inside), or a .sig whose data file sits next to it.' 'DarkGray'
    $file = Ask-Path 'The signed file' -Label 'File'
    if (-not $file) { return }
    Run-Verify -Files @($file)
}

function Do-VerifyPaste {
    Start-Flow 'Verify > Pasted message'
    $text = Read-Block 'signed message (from -----BEGIN PGP SIGNED MESSAGE----- to the end)' '^-----END PGP SIGNATURE-----'
    if (-not $text.Trim()) { return }
    Run-Verify -InputText $text
}

function Get-AlgoForLength([int]$n) {
    switch ($n) { 32 { 'MD5' } 40 { 'SHA1' } 64 { 'SHA256' } 96 { 'SHA384' } 128 { 'SHA512' } default { $null } }
}

function Do-Checksum {
    Start-Flow 'Verify > Checksum'
    Say 'A checksum proves the file was not damaged or swapped - but only if the checksum itself' 'DarkGray'
    Say 'comes from a source you trust (best: a checksum file that is itself signed).' 'DarkGray'
    $file = Ask-Path 'File to hash' -Label 'File'
    if (-not $file) { return }
    $ch = Read-Choice 'Algorithm' @('SHA-256  (what most sites publish)', 'SHA-512', 'SHA-1  (weak, legacy only)', 'MD5  (broken, legacy only)') 0
    if ($ch -lt 0) { return }
    $algo = @('SHA256', 'SHA512', 'SHA1', 'MD5')[$ch]
    Write-Host ''
    Say ("Hashing {0}..." -f (Format-Size (Get-Item -LiteralPath $file).Length)) 'DarkGray'
    $hash = (Get-FileHash -LiteralPath $file -Algorithm $algo).Hash.ToLower()
    KV $algo $hash 'Cyan'
    # Deliberately NOT copied to the clipboard: pasting it back would just compare the file with itself.
    Write-Host ''
    Say "Now the PUBLISHED hash - from the project's checksum file or website, not the one above:" 'White'
    Say '  paste it   |   b = browse for the checksum file (.sha256, SHA256SUMS ...)   |   or drag that file in' 'DarkGray'
    $exp = Ask 'Expected hash (Enter to skip)'
    $src = $null
    if ($exp -eq 'b') {
        $src = Select-File -Title 'Checksum file (.sha256, SHA256SUMS, ...)'
        Restore-Flow
        KV $algo $hash 'Cyan'
        if (-not $src) { Wait-Key; return }
    } elseif ($exp -and $exp -notmatch '^\s*[0-9a-fA-F]{32,128}\b') {
        $p = Clean-Path $exp
        if (Test-Path -LiteralPath $p -PathType Leaf) { $src = $p }
    }
    if ($src) {
        KV 'From file' $src
        $exp = Get-ExpectedHashFromFile $src $file
        if (-not $exp) {
            Say ("No hash for {0} found in that file." -f [IO.Path]::GetFileName($file)) 'Red'
            Wait-Key; return
        }
    }
    if ($exp) {
        if ($exp -match '([0-9a-fA-F]{32,128})') {
            $e = $Matches[1].ToLower()
            $guess = Get-AlgoForLength $e.Length
            if ($guess -and $guess -ne $algo) {
                Say "That looks like a $guess hash, not $algo. Re-hashing with $guess..." 'Yellow'
                $algo = $guess
                $hash = (Get-FileHash -LiteralPath $file -Algorithm $algo).Hash.ToLower()
                KV $algo $hash 'Cyan'
            }
            if ($e -eq $hash) { Banner 'MATCH  -  the file is identical to what was published' 'Green' }
            else { Banner 'MISMATCH  -  do not use this file' 'Red'; KV 'Expected' $e 'Red'; KV 'Got' $hash 'Red' }
        } else { Say "That doesn't look like a hex hash." 'Red' }
    }
    Wait-Key
}

# Pull the expected hash for $Target out of a checksum file: a matching "hash  name" / BSD line,
# or the only hash in the file (single-file .sha256 downloads often have just the hash).
function Get-ExpectedHashFromFile([string]$SumsPath, [string]$Target) {
    try { if ((Get-Item -LiteralPath $SumsPath).Length -gt 1MB) { return $null } } catch { return $null }
    $name = [IO.Path]::GetFileName($Target)
    $found = @()
    foreach ($line in @(Get-Content -LiteralPath $SumsPath -ErrorAction SilentlyContinue)) {
        $h = $null; $n = $null
        if ($line -match '^\s*([0-9a-fA-F]{32,128})\s+\*?(.+?)\s*$') { $h = $Matches[1]; $n = $Matches[2] }
        elseif ($line -match '^\s*(SHA\d+|MD5)\s*\((.+)\)\s*=\s*([0-9a-fA-F]{32,128})\s*$') { $n = $Matches[2]; $h = $Matches[3] }
        elseif ($line -match '^\s*([0-9a-fA-F]{32,128})\s*$') { $h = $Matches[1] }
        if (-not $h) { continue }
        if ($n -and [IO.Path]::GetFileName(($n -replace '^\./', '')) -ieq $name) { return $h.ToLower() }
        $found += $h
    }
    if ($found.Count -eq 1) { return $found[0].ToLower() }
    return $null
}

function Do-ChecksumFile {
    Start-Flow 'Verify > Checksums file'
    Say 'Checks every file listed in a SHA256SUMS-style list that is in the same folder.' 'DarkGray'
    Say 'Tip: if the project signs the checksum list, check that signature first.' 'DarkGray'
    $sums = Ask-Path 'Checksum list (SHA256SUMS, *.sha256, ...)' -Label 'List'
    if (-not $sums) { return }
    $dir = Split-Path $sums -Parent
    $ok = 0; $bad = 0; $missing = 0
    Write-Host ''
    foreach ($line in (Get-Content -LiteralPath $sums)) {
        $hash = $null; $name = $null
        if ($line -match '^\s*([0-9a-fA-F]{32,128})\s+\*?(.+?)\s*$') { $hash = $Matches[1]; $name = $Matches[2] }
        elseif ($line -match '^\s*(SHA\d+|MD5)\s*\((.+)\)\s*=\s*([0-9a-fA-F]+)\s*$') { $name = $Matches[2]; $hash = $Matches[3] }
        else { continue }
        $algo = Get-AlgoForLength $hash.Length
        if (-not $algo) { continue }
        $name = $name -replace '^\./', ''
        $path = Join-Path $dir $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $missing++; continue }
        $got = (Get-FileHash -LiteralPath $path -Algorithm $algo).Hash
        if ($got -ieq $hash) { $ok++; Say ("OK        $name") 'Green' }
        else { $bad++; Say ("MISMATCH  $name") 'Red' }
    }
    if ($bad -gt 0) { Banner "$bad FILE(S) DO NOT MATCH  -  do not use them" 'Red' }
    elseif ($ok -gt 0) { Banner "ALL $ok FILE(S) MATCH" 'Green' }
    else { Banner 'NONE OF THE LISTED FILES ARE IN THIS FOLDER' 'Yellow' }
    if ($missing -gt 0) { Say "$missing listed file(s) not in this folder (skipped)." 'DarkGray' }
    Wait-Key
}

function Menu-Verify {
    $idx = 0
    while ($true) {
        $items = @(
            (New-MenuItem 'Check a signature' 'det' 'file + .sig/.asc  (most downloads)' 'White'),
            (New-MenuItem 'Check a signed file' 'single' 'clearsigned text, or a .sig next to its file'),
            (New-MenuItem 'Check a pasted signed message' 'paste' 'BEGIN PGP SIGNED MESSAGE ...'),
            (New-MenuSep 'Checksums'),
            (New-MenuItem 'Compute / compare a checksum' 'hash' 'SHA-256, SHA-512 ...'),
            (New-MenuItem 'Check a checksums file' 'sums' 'SHA256SUMS and friends')
        )
        $c = Show-Menu -Crumb 'Home > Verify' -Title 'Verify a download' -Items $items -Index $idx `
            -Info @('Signatures prove WHO made a file and that it was not changed. Checksums only detect changes.')
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) {
            'det'    { Do-VerifyDetached }
            'single' { Do-VerifySingle }
            'paste'  { Do-VerifyPaste }
            'hash'   { Do-Checksum }
            'sums'   { Do-ChecksumFile }
        }
    }
}

# =====================================================================
#  KEYS
# =====================================================================
function Show-KeyDetails($k) {
    $L = New-Lines
    $vi = Get-ValidityInfo $k.Validity
    AL $L 'USER IDS' 'White'
    foreach ($u in $k.Uids) { AL $L "  $u" 'Gray' }
    AL $L ''
    AL $L 'PRIMARY KEY' 'White'
    AL $L ("  Fingerprint   " + (Format-Fpr $k.Fpr)) 'Cyan'
    AL $L ("  Key ID        " + $k.KeyId)
    AL $L ("  Algorithm     " + $k.Algo)
    AL $L ("  Can           " + (Format-Caps $k.Caps.ToLower()))
    if ($k.Created) { AL $L ("  Created       " + $k.Created.ToString('yyyy-MM-dd')) }
    $exp = if ($k.Expires) { $k.Expires.ToString('yyyy-MM-dd') } else { 'never' }
    AL $L ("  Expires       " + $exp)
    AL $L ("  Validity      " + $vi.T) $vi.F
    AL $L ("  Secret key    " + $(if ($k.HasSecret) { 'yes - this is YOUR key pair' } else { 'no (public key only)' }))
    if ($k.Subs.Count) {
        AL $L ''
        AL $L 'SUBKEYS' 'White'
        foreach ($s in $k.Subs) {
            $se = if ($s.Expires) { $s.Expires.ToString('yyyy-MM-dd') } else { 'never' }
            $st = if ($s.Validity -eq 'r') { '  REVOKED' } elseif ($s.Validity -eq 'e') { '  EXPIRED' } else { '' }
            AL $L ("  {0,-10} {1,-22} expires {2}{3}" -f $s.Algo, (Format-Caps $s.Caps), $se, $st)
            AL $L ("             " + (Format-Fpr $s.Fpr)) 'DarkGray'
        }
    }
    AL $L ''
    AL $L 'Equivalent command:' 'DarkGray'
    AL $L ("  gpg --fingerprint " + $k.Fpr) 'DarkGray'
    Show-Page 'Keys > Browse > Details' (Key-Label $k) $L
}

function Do-Certify($k) {
    Start-Flow 'Keys > Certify'
    $own = Get-Keys -Secret
    if ($own.Count -eq 0) {
        Banner 'YOU NEED YOUR OWN KEY PAIR FIRST' 'Yellow'
        Say 'Certifying works by signing the key locally with your own key.' 'Gray'
        Say 'Create one under Keys > Create a new key pair, then come back.' 'Gray'
        Wait-Key; return
    }
    Say 'Only certify if this fingerprint EXACTLY matches the one the owner published' 'White'
    Say '(official website, release notes, their GitHub, ... ideally two independent places).' 'White'
    Write-Host ''
    KV 'Key' (Key-Label $k)
    KV 'Fingerprint' (Format-Fpr $k.Fpr) 'Cyan'
    Write-Host ''
    Say 'This is a LOCAL certification: it only affects your keyring and is never uploaded.' 'DarkGray'
    Write-Host ''
    $ans = Ask 'Type YES if the fingerprint matches'
    if ($ans -cne 'YES') { Say 'Not certified.' 'Yellow'; Wait-Key; return }
    $me = Pick-OwnKey 'Certify with which of your keys?'
    if (-not $me) { Wait-Key; return }
    Invoke-GpgLive @('--local-user', $me.Fpr, '--quick-lsign-key', $k.Fpr)
    Report 'KEY CERTIFIED  -  signatures from it will now show as trusted' 'CERTIFICATION FAILED'
    Wait-Key
}

function Do-ExportPublic($k) {
    Start-Flow 'Keys > Export public key'
    Say 'Your public key is safe to share - people need it to verify you or encrypt to you.' 'DarkGray'
    $out = Ask-Path 'Save public key as' -Label 'Output' -Default (Join-Path $script:LastDir ((Safe-Name $k) + '_public.asc')) -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Invoke-GpgLive (@('--armor', '--output', $out) + $y + @('--export', $k.Fpr))
    Report "EXPORTED  ->  $out" 'EXPORT FAILED'
    Wait-Key
}

function Do-CopyPublic($k) {
    Start-Flow 'Keys > Copy public key'
    $r = Invoke-GpgCapture @('--armor', '--export', $k.Fpr)
    if ($r.Code -eq 0 -and $r.Out.Count) {
        $txt = $r.Out -join "`r`n"
        if (Copy-Text $txt) { Banner 'PUBLIC KEY COPIED TO CLIPBOARD' 'Green' } else { Banner 'COULD NOT USE THE CLIPBOARD' 'Red' }
        Write-Host ''
        Say ("{0} lines, begins with -----BEGIN PGP PUBLIC KEY BLOCK-----" -f $r.Out.Count) 'DarkGray'
    } else { Banner 'EXPORT FAILED' 'Red'; Show-GpgMessages $r.Err }
    Wait-Key
}

function Do-BackupSecret($k) {
    Start-Flow 'Keys > Back up secret key'
    Banner 'THIS FILE WILL CONTAIN YOUR PRIVATE KEY' 'Yellow'
    Say 'It stays protected by your passphrase, but treat it like a password vault:' 'Gray'
    Say 'keep it offline (e.g. a second encrypted USB), never email or upload it.' 'Gray'
    $out = Ask-Path 'Save secret key backup as' -Label 'Output' -Default (Join-Path $script:LastDir ((Safe-Name $k) + '_SECRET.asc')) -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Invoke-GpgLive (@('--armor', '--output', $out) + $y + @('--export-secret-keys', $k.Fpr))
    Report "BACKED UP  ->  $out" 'BACKUP FAILED'
    Wait-Key
}

function Do-Revoke($k) {
    Start-Flow 'Keys > Revocation certificate'
    Say 'A revocation certificate lets you cancel this key if it is lost or stolen.' 'Gray'
    Say 'Make one now and store it somewhere safe and separate from the key.' 'Gray'
    if ($script:Gp.Home) {
        $auto = Join-Path $script:Gp.Home ('openpgp-revocs.d\' + $k.Fpr + '.rev')
        if (Test-Path -LiteralPath $auto) { Say "GnuPG already made one automatically: $auto" 'DarkGray' }
    }
    $out = Ask-Path 'Save revocation certificate as' -Label 'Output' -Default (Join-Path $script:LastDir ((Safe-Name $k) + '_revoke.asc')) -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Say 'gpg will ask a few questions (reason, description). Answer them below.' 'DarkGray'
    Invoke-GpgLive (@('--output', $out) + $y + @('--gen-revoke', $k.Fpr))
    Report "SAVED  ->  $out" 'NOT CREATED'
    Wait-Key
}

function Do-Expire($k) {
    Start-Flow 'Keys > Change expiry'
    $cur = if ($k.Expires) { $k.Expires.ToString('yyyy-MM-dd') } else { 'never' }
    KV 'Currently' $cur
    Say 'Examples: 1y  2y  6m  2028-12-31  never' 'DarkGray'
    $e = Ask 'New expiry' '2y'
    if (-not $e) { return }
    Invoke-GpgLive @('--quick-set-expire', $k.Fpr, $e)
    if ($script:LastCode -eq 0 -and $k.Subs.Count) { Invoke-GpgLive @('--quick-set-expire', $k.Fpr, $e, '*') }
    Report 'EXPIRY UPDATED  -  re-export / re-publish your public key so others see it' 'COULD NOT CHANGE EXPIRY'
    Wait-Key
}

function Do-KeyActions($k0) {
    $fpr = $k0.Fpr
    $idx = 0
    while ($true) {
        $k = Find-Key $fpr
        if (-not $k) { return }
        $vi = Get-ValidityInfo $k.Validity
        $exp = if ($k.Expires) { 'expires ' + $k.Expires.ToString('yyyy-MM-dd') } else { 'no expiry' }
        $info = @(
            [pscustomobject]@{ T = (Key-Label $k); F = 'White' },
            [pscustomobject]@{ T = (Format-Fpr $k.Fpr); F = 'Cyan' },
            [pscustomobject]@{ T = ('{0}   {1}   {2}' -f $k.Algo, $exp, $vi.T); F = $vi.F }
        )
        $items = New-Object System.Collections.ArrayList
        [void]$items.Add((New-MenuItem 'Show full details' 'details'))
        [void]$items.Add((New-MenuItem 'Copy fingerprint to clipboard' 'copyfpr'))
        if (-not $k.HasSecret) { [void]$items.Add((New-MenuItem 'Certify: I checked this fingerprint' 'certify' 'marks it as verified (local only)' 'White')) }
        [void]$items.Add((New-MenuItem 'Export public key to a file' 'export'))
        [void]$items.Add((New-MenuItem 'Copy public key to clipboard' 'copypub'))
        if ($k.HasSecret) {
            [void]$items.Add((New-MenuSep 'Your key pair'))
            [void]$items.Add((New-MenuItem 'Back up secret key to a file' 'backup'))
            [void]$items.Add((New-MenuItem 'Create revocation certificate' 'revoke'))
            [void]$items.Add((New-MenuItem 'Change expiry date' 'expire'))
            [void]$items.Add((New-MenuItem 'Change passphrase' 'passwd'))
            [void]$items.Add((New-MenuItem 'Publish public key to keyserver' 'send' $script:S.Keyserver))
        }
        [void]$items.Add((New-MenuSep 'More'))
        [void]$items.Add((New-MenuItem 'Update from keyserver' 'refresh' 'new expiry dates, revocations'))
        [void]$items.Add((New-MenuItem 'Open in gpg key editor' 'edit' 'the classic gpg> prompt'))
        [void]$items.Add((New-MenuItem 'Delete this key' 'delete' '' 'Red'))

        $c = Show-Menu -Crumb 'Keys > Browse > Key' -Title 'What do you want to do with this key?' -Info $info -Items $items -Index $idx
        if (-not $c) { return }
        $idx = $items.IndexOf($c)
        switch ($c.Value) {
            'details' { Show-KeyDetails $k }
            'copyfpr' {
                Start-Flow 'Keys > Copy fingerprint'
                if (Copy-Text $k.Fpr) { Banner 'FINGERPRINT COPIED' 'Green' } else { Banner 'COULD NOT USE THE CLIPBOARD' 'Red' }
                KV 'Fingerprint' $k.Fpr 'Cyan'
                Wait-Key
            }
            'certify' { Do-Certify $k }
            'export'  { Do-ExportPublic $k }
            'copypub' { Do-CopyPublic $k }
            'backup'  { Do-BackupSecret $k }
            'revoke'  { Do-Revoke $k }
            'expire'  { Do-Expire $k }
            'passwd' {
                Start-Flow 'Keys > Change passphrase'
                Invoke-GpgLive @('--passwd', $k.Fpr)
                Report 'PASSPHRASE CHANGED' 'NOT CHANGED'
                Wait-Key
            }
            'send' {
                Start-Flow 'Keys > Publish'
                Say "Keyservers are public. On keys.openpgp.org you'll get an email to confirm your address" 'Gray'
                Say 'before your name/email becomes searchable.' 'Gray'
                if (Confirm "Upload your PUBLIC key to $($script:S.Keyserver)?") {
                    Invoke-GpgLive @('--keyserver', $script:S.Keyserver, '--send-keys', $k.Fpr)
                    Report 'UPLOADED' 'UPLOAD FAILED'
                }
                Wait-Key
            }
            'refresh' {
                Start-Flow 'Keys > Update from keyserver'
                [void](Invoke-GpgImport @('--keyserver', $script:S.Keyserver, '--recv-keys', $k.Fpr))
                Report 'UPDATED' 'COULD NOT UPDATE (the keyserver may not have this key)'
                Wait-Key
            }
            'edit' {
                Start-Flow 'Keys > gpg key editor'
                Say "Type 'help' for commands. 'quit' leaves (answer y to save changes)." 'DarkGray'
                Invoke-GpgLive @('--edit-key', $k.Fpr)
                Wait-Key
            }
            'delete' {
                Start-Flow 'Keys > Delete'
                KV 'Key' (Key-Label $k)
                KV 'Fingerprint' (Format-Fpr $k.Fpr) 'Cyan'
                if ($k.HasSecret) {
                    Banner 'THIS IS YOUR KEY PAIR  -  DELETING IT CANNOT BE UNDONE' 'Red'
                    Say 'Without a backup you will lose access to everything encrypted to it.' 'Red'
                    $ans = Ask 'Type DELETE to remove it'
                    if ($ans -ceq 'DELETE') {
                        Invoke-GpgLive @('--delete-secret-and-public-key', $k.Fpr)
                        Report 'DELETED' 'NOT DELETED'
                    }
                } elseif (Confirm 'Remove this public key from your keyring?') {
                    Invoke-GpgLive @('--batch', '--yes', '--delete-keys', $k.Fpr)
                    Report 'DELETED' 'NOT DELETED'
                }
                Wait-Key
            }
        }
    }
}

function Do-KeyBrowser {
    $idx = 0
    while ($true) {
        $keys = Get-AllKeys
        if ($keys.Count -eq 0) {
            Start-Flow 'Keys > Browse'
            Banner 'YOUR KEYRING IS EMPTY' 'Yellow'
            Say 'Import someone''s public key, or create your own key pair, from the Keys menu.' 'Gray'
            Wait-Key; return
        }
        $own = @($keys | Where-Object { $_.HasSecret }).Count
        $items = @(foreach ($k in $keys) { New-MenuItem (Key-Label $k) $k (Key-Hint $k) (Key-Color $k) })
        $c = Show-Menu -Crumb 'Keys > Browse keyring' -Title ("{0} key(s), {1} of them yours" -f $keys.Count, $own) `
            -Info @('YOURS = your own key pairs   certified = you verified the fingerprint   marginal = partly trusted, not enough alone') -Items $items -Filterable -Index $idx
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        Do-KeyActions $c.Value
    }
}

function Show-ImportedHint {
    if ($script:LastCode -eq 0) {
        Say 'Before trusting it: compare its fingerprint (Keys > Browse) with the official one.' 'Yellow'
    }
}

function Do-ImportFile {
    Start-Flow 'Keys > Import from file'
    $f = Ask-Path 'Key file (.asc / .gpg / .key / .pub)' -Label 'Key file'
    if (-not $f) { return }
    [void](Invoke-GpgImport @('--import', $f))
    Report-Import 'IMPORTED' 'IMPORT FAILED'
    Show-ImportedHint
    Wait-Key
}

function Do-ImportPaste {
    Start-Flow 'Keys > Import pasted key'
    $text = Read-Block 'public key block' '^-----END PGP PUBLIC KEY BLOCK-----'
    if (-not $text.Trim()) { return }
    [void](Invoke-GpgImport @('--import') -InputText $text)
    Report-Import 'IMPORTED' 'IMPORT FAILED'
    Show-ImportedHint
    Wait-Key
}

function Do-FetchById {
    Start-Flow 'Keys > Fetch by fingerprint'
    Say "Paste the fingerprint from the project's website (spaces are fine)." 'DarkGray'
    $id = Ask 'Fingerprint or key ID'
    if (-not $id) { return }
    $id = ($id -replace '\s', '' -replace '^0x', '').ToUpper()
    if ($id -notmatch '^[0-9A-F]+$') { Say 'That is not a hex fingerprint.' 'Red'; Wait-Key; return }
    if ($id.Length -lt 16) {
        Say 'Short 8-character IDs can be faked with collisions. Prefer the full 40-character fingerprint.' 'Yellow'
        if (-not (Confirm 'Fetch anyway?')) { return }
    }
    [void](Invoke-GpgImport @('--keyserver', $script:S.Keyserver, '--recv-keys', $id))
    Report-Import 'KEY FETCHED' 'COULD NOT FETCH (try another keyserver in Settings)'
    if ($script:LastCode -eq 0) {
        foreach ($k in (Get-AllKeys)) {
            if ($k.Fpr.EndsWith($id)) { Write-Host ''; KV 'Key' (Key-Label $k); KV 'Fingerprint' (Format-Fpr $k.Fpr) 'Cyan' }
        }
        Show-ImportedHint
    }
    Wait-Key
}

function Do-FindByEmail {
    Start-Flow 'Keys > Find by email'
    Say "Looks up the address with the domain's own key directory (WKD), then the keyserver." 'DarkGray'
    $email = Ask 'Email address'
    if (-not $email) { return }
    [void](Invoke-GpgImport @('--auto-key-locate', 'clear,wkd,keyserver', '--keyserver', $script:S.Keyserver, '--locate-external-keys', $email))
    Report-Import 'KEY FOUND AND IMPORTED' 'NOTHING FOUND'
    Show-ImportedHint
    Wait-Key
}

function Do-SearchKeyserver {
    Start-Flow 'Keys > Search keyserver'
    Say 'gpg will list matches; type the number to import, or Q to quit.' 'DarkGray'
    $term = Ask 'Name, email or fingerprint'
    if (-not $term) { return }
    Invoke-GpgLive @('--keyserver', $script:S.Keyserver, '--search-keys', $term)
    Show-ImportedHint
    Wait-Key
}

function Do-CreateKey {
    Start-Flow 'Keys > Create a new key pair'
    Say 'Creates your own key pair with modern defaults. You will set a passphrase in a popup.' 'DarkGray'
    Write-Host ''
    $name = Ask 'Your name' -Label 'Name'
    if (-not $name) { return }
    $email = Ask 'Email (optional)' -Label 'Email'
    Say 'Expiry: you can extend it any time; it protects you if you lose the key.' 'DarkGray'
    $exp = Ask 'Expires (1y, 2y, 5y, never)' '2y' -Label 'Expires'
    $uid = if ($email) { "$name <$email>" } else { $name }
    Write-Host ''
    KV 'User ID' $uid
    KV 'Algorithm' "GnuPG's current default (modern elliptic-curve keys)"
    KV 'Expires' $exp
    Write-Host ''
    if (-not (Confirm 'Create this key?' $true)) { return }
    Invoke-GpgLive @('--quick-generate-key', $uid, 'default', 'default', $exp)
    Report 'KEY PAIR CREATED' 'KEY CREATION FAILED'
    if ($script:LastCode -eq 0) {
        $secNow = Get-Keys -Secret
        $new = $secNow | Where-Object { $_.Uids -contains $uid } | Select-Object -Last 1
        if ($new) { Write-Host ''; KV 'Fingerprint' (Format-Fpr $new.Fpr) 'Cyan' }
        Write-Host ''
        Say 'Next steps (Keys > Browse my keyring > your key):' 'White'
        Say '  1. Back up the secret key to a second safe place' 'Gray'
        Say '  2. Keep the revocation certificate somewhere safe' 'Gray'
        if ($script:Gp.Home) { Say ("     (GnuPG saved one in " + (Join-Path $script:Gp.Home 'openpgp-revocs.d') + ')') 'DarkGray' }
        Say '  3. Export your public key and share it' 'Gray'
    }
    Wait-Key
}

function Menu-Keys {
    $idx = 0
    while ($true) {
        $items = @(
            (New-MenuItem 'Browse my keyring' 'browse' 'details, certify, export, delete ...' 'White'),
            (New-MenuSep 'Get keys'),
            (New-MenuItem 'Import key from a file' 'importfile' '.asc .gpg .key'),
            (New-MenuItem 'Import a pasted key' 'importpaste' 'BEGIN PGP PUBLIC KEY BLOCK ...'),
            (New-MenuItem 'Fetch key by fingerprint' 'fetch' "from $($script:S.Keyserver -replace '^hkps?://', '')"),
            (New-MenuItem 'Find key by email' 'email' 'WKD + keyserver'),
            (New-MenuItem 'Search the keyserver' 'search' 'interactive gpg search'),
            (New-MenuItem 'Update all keys from keyserver' 'refreshall' 'expiry dates, revocations'),
            (New-MenuSep 'Your own key'),
            (New-MenuItem 'Create a new key pair' 'create' 'quick, modern defaults'),
            (New-MenuItem 'Create a new key (gpg wizard)' 'createadv' 'choose algorithm, size, ... yourself')
        )
        $c = Show-Menu -Crumb 'Home > Keys' -Title 'Keys' -Items $items -Index $idx
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) {
            'browse'      { Do-KeyBrowser }
            'importfile'  { Do-ImportFile }
            'importpaste' { Do-ImportPaste }
            'fetch'       { Do-FetchById }
            'email'       { Do-FindByEmail }
            'search'      { Do-SearchKeyserver }
            'refreshall' {
                Start-Flow 'Keys > Update all'
                Invoke-GpgLive @('--keyserver', $script:S.Keyserver, '--refresh-keys')
                Report 'DONE' 'SOME KEYS COULD NOT BE UPDATED'
                Wait-Key
            }
            'create' { Do-CreateKey }
            'createadv' {
                Start-Flow 'Keys > gpg key wizard'
                Invoke-GpgLive @('--full-generate-key')
                Report 'KEY PAIR CREATED' 'KEY CREATION FAILED'
                Wait-Key
            }
        }
    }
}

# =====================================================================
#  SIGN
# =====================================================================
function Do-SignFile {
    Start-Flow 'Sign > File'
    $file = Ask-Path 'File to sign' -Label 'File'
    if (-not $file) { return }
    $k = Pick-OwnKey 'Sign with which of your keys?'
    if (-not $k) { Wait-Key; return }
    $ch = Read-Choice 'Signature type' @(
        'Detached, armored (.asc)  - separate text file, easiest to share',
        'Detached, binary (.sig)   - separate small binary file',
        'Clearsigned (.asc)        - for text files; text stays readable'
    ) 0
    if ($ch -lt 0) { return }
    $ext = if ($ch -eq 1) { '.sig' } else { '.asc' }
    $mode = switch ($ch) { 0 { @('--armor', '--detach-sign') } 1 { @('--detach-sign') } 2 { @('--clearsign') } }
    $out = Ask-Path 'Save signature as' -Label 'Output' -Default ($file + $ext) -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Invoke-GpgLive (@('--local-user', $k.Fpr) + $y + @('--output', $out) + $mode + @($file))
    Report "SIGNED  ->  $out" 'SIGNING FAILED'
    if ($script:LastCode -eq 0 -and $ch -lt 2) { Say 'Share the file together with the signature and your public key.' 'DarkGray' }
    Wait-Key
}

function Do-SignText {
    Start-Flow 'Sign > Text message'
    $k = Pick-OwnKey 'Sign with which of your keys?'
    if (-not $k) { Wait-Key; return }
    $text = Read-Block 'message to sign'
    if (-not $text.Trim()) { return }
    Write-Host ''
    Write-Host ('  > ' + (Format-Cmd @('--local-user', $k.Fpr, '--clearsign'))) -ForegroundColor DarkGray
    $r = Invoke-GpgCapture @('--local-user', $k.Fpr, '--clearsign') -InputText $text
    if ($r.Code -eq 0) {
        $out = $r.Out -join "`r`n"
        Write-Host ''
        foreach ($l in $r.Out) { Write-Host "  $l" -ForegroundColor White }
        if (Copy-Text $out) { Banner 'SIGNED  -  copied to clipboard' 'Green' } else { Banner 'SIGNED' 'Green' }
    } else { Banner 'SIGNING FAILED' 'Red'; Show-GpgMessages $r.Err }
    Wait-Key
}

function Menu-Sign {
    $idx = 0
    while ($true) {
        $items = @(
            (New-MenuItem 'Sign a file' 'file' 'detached .asc/.sig or clearsigned' 'White'),
            (New-MenuItem 'Sign a text message' 'text' 'clearsigned, copied to clipboard')
        )
        $c = Show-Menu -Crumb 'Home > Sign' -Title 'Sign' -Items $items -Index $idx `
            -Info @('Signing proves something came from you and was not changed. It uses YOUR secret key.')
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) { 'file' { Do-SignFile } 'text' { Do-SignText } }
    }
}

# =====================================================================
#  ENCRYPT / DECRYPT
# =====================================================================
function Pick-Recipients {
    $list = New-Object System.Collections.ArrayList
    while ($true) {
        $title = if ($list.Count) { 'Add another recipient (Esc = done)' } else { 'Who should be able to decrypt it?' }
        $k = Select-Key $title
        Restore-Flow
        if (-not $k) { break }
        if ($k.Caps -cnotmatch 'E') { Say "$(Key-Label $k) has no usable encryption key (expired or revoked?)." 'Red'; continue }
        if (-not ($list | Where-Object { $_.Fpr -eq $k.Fpr })) { [void]$list.Add($k); Note-Silent 'Recipient' (Key-Label $k) }
        Restore-Flow
        if (-not (Confirm 'Add another recipient?')) { break }
    }
    if ($list.Count -eq 0) { return , $list }
    if (-not ($list | Where-Object { $_.HasSecret })) {
        $sec = Get-Keys -Secret
        if ($sec.Count -gt 0 -and (Confirm 'Also encrypt to YOUR key so you can open it later?' $true)) {
            $me = if ($sec.Count -eq 1) { $sec[0] } else { Select-Key 'Which of your keys?' -Secret }
            if ($me) { [void]$list.Add($me); Note-Silent 'Recipient' ((Key-Label $me) + '  (you)') }
            Restore-Flow
        }
    }
    return , $list
}

# Returns extra args, or $null if the user cancels
function Get-TrustArgs($Recipients) {
    $unsure = @($Recipients | Where-Object { $_.Validity -ne 'u' -and $_.Validity -ne 'f' })
    if (-not $unsure.Count) { return , @() }
    Write-Host ''
    Say 'These keys are not certified yet, so gpg cannot be sure who they belong to:' 'Yellow'
    foreach ($k in $unsure) { Say ("  {0}   {1}" -f (Key-Label $k), (Format-Fpr $k.Fpr)) 'Yellow' }
    if (Confirm 'I checked the fingerprints - encrypt to them anyway?') { return , @('--trust-model', 'always') }
    return $null
}

function Do-EncryptFile {
    Start-Flow 'Encrypt > File for someone'
    if ((Get-AllKeys).Count -eq 0) { Banner 'NO KEYS YET' 'Yellow'; Say "Import the recipient's public key first (Keys menu)." 'Gray'; Wait-Key; return }
    $file = Ask-Path 'File to encrypt' -Label 'File'
    if (-not $file) { return }
    $rcpt = Pick-Recipients
    if ($rcpt.Count -eq 0) { return }
    $armor = Confirm 'Text output (.asc) for pasting into email/chat? (No = smaller binary .gpg)'
    $default = $file + $(if ($armor) { '.asc' } else { '.gpg' })
    $out = Ask-Path 'Save encrypted file as' -Label 'Output' -Default $default -Save
    if (-not $out) { return }
    $t = Get-TrustArgs $rcpt; if ($null -eq $t) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    $a = @() + $t + $y + @('--output', $out)
    if ($armor) { $a += '--armor' }
    foreach ($k in $rcpt) { $a += @('--recipient', $k.Fpr) }
    $a += @('--encrypt', $file)
    Invoke-GpgLive $a
    Report "ENCRYPTED  ->  $out" 'ENCRYPTION FAILED'
    if ($script:LastCode -eq 0) { Say 'The original file is unchanged - delete it yourself if needed.' 'DarkGray' }
    Wait-Key
}

function Do-EncryptPassword {
    Start-Flow 'Encrypt > File with a password'
    Say 'No keys needed: anyone with the password can open it (AES-256).' 'DarkGray'
    $file = Ask-Path 'File to encrypt' -Label 'File'
    if (-not $file) { return }
    $out = Ask-Path 'Save encrypted file as' -Label 'Output' -Default ($file + '.gpg') -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Say 'You will be asked for the password twice.' 'DarkGray'
    Invoke-GpgLive (@() + $y + @('--output', $out, '--symmetric', '--cipher-algo', 'AES256', $file))
    Report "ENCRYPTED  ->  $out" 'ENCRYPTION FAILED'
    Wait-Key
}

function Do-EncryptText {
    Start-Flow 'Encrypt > Text message'
    if ((Get-AllKeys).Count -eq 0) { Banner 'NO KEYS YET' 'Yellow'; Say "Import the recipient's public key first (Keys menu)." 'Gray'; Wait-Key; return }
    $rcpt = Pick-Recipients
    if ($rcpt.Count -eq 0) { return }
    $t = Get-TrustArgs $rcpt; if ($null -eq $t) { return }
    $text = Read-Block 'message to encrypt'
    if (-not $text.Trim()) { return }
    $a = @() + $t + @('--armor')
    foreach ($k in $rcpt) { $a += @('--recipient', $k.Fpr) }
    $a += '--encrypt'
    Write-Host ''
    Write-Host ('  > ' + (Format-Cmd $a)) -ForegroundColor DarkGray
    $r = Invoke-GpgCapture $a -InputText $text
    if ($r.Code -eq 0) {
        Write-Host ''
        foreach ($l in $r.Out) { Write-Host "  $l" -ForegroundColor White }
        if (Copy-Text ($r.Out -join "`r`n")) { Banner 'ENCRYPTED  -  copied to clipboard' 'Green' } else { Banner 'ENCRYPTED' 'Green' }
    } else { Banner 'ENCRYPTION FAILED' 'Red'; Show-GpgMessages $r.Err }
    Wait-Key
}

function Do-DecryptFile {
    Start-Flow 'Decrypt > File'
    $file = Ask-Path 'Encrypted file (.gpg / .pgp / .asc)' -Label 'File'
    if (-not $file) { return }
    $default = if ($file -match '\.(gpg|pgp|asc)$') { $file -replace '\.(gpg|pgp|asc)$', '' } else { $file + '.decrypted' }
    $out = Ask-Path 'Save decrypted file as' -Label 'Output' -Default $default -Save
    if (-not $out) { return }
    $y = Get-OverwriteArgs $out; if ($null -eq $y) { return }
    Invoke-GpgLive (@() + $y + @('--output', $out, '--decrypt', $file))
    Report "DECRYPTED  ->  $out" 'DECRYPTION FAILED (wrong key or password?)'
    Wait-Key
}

function Do-DecryptText {
    Start-Flow 'Decrypt > Pasted message'
    $text = Read-Block 'encrypted message' '^-----END PGP MESSAGE-----'
    if (-not $text.Trim()) { return }
    Write-Host ''
    Write-Host '  > gpg --decrypt   (text from the window)' -ForegroundColor DarkGray
    $r = Invoke-GpgCapture @('--decrypt') -InputText $text
    if ($r.Code -eq 0) {
        Banner 'DECRYPTED' 'Green'
        Write-Host ''
        foreach ($l in $r.Out) { Write-Host "  $l" -ForegroundColor White }
        Show-GpgMessages $r.Err
        Write-Host ''
        if (Confirm 'Copy the message to the clipboard?') { [void](Copy-Text ($r.Out -join "`r`n")) }
    } else { Banner 'DECRYPTION FAILED' 'Red'; Show-GpgMessages $r.Err }
    Wait-Key
}

function Menu-Encrypt {
    $idx = 0
    while ($true) {
        $items = @(
            (New-MenuItem 'Encrypt a file for someone' 'file' "uses their public key" 'White'),
            (New-MenuItem 'Encrypt a file with a password' 'pass' 'no keys needed'),
            (New-MenuItem 'Encrypt a text message' 'text' 'armored, copied to clipboard')
        )
        $c = Show-Menu -Crumb 'Home > Encrypt' -Title 'Encrypt' -Items $items -Index $idx `
            -Info @("Encrypting uses the RECIPIENT's public key: only their secret key can open it.")
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) { 'file' { Do-EncryptFile } 'pass' { Do-EncryptPassword } 'text' { Do-EncryptText } }
    }
}

function Menu-Decrypt {
    $idx = 0
    while ($true) {
        $items = @(
            (New-MenuItem 'Decrypt a file' 'file' '.gpg .pgp .asc' 'White'),
            (New-MenuItem 'Decrypt a pasted message' 'text' 'BEGIN PGP MESSAGE ...')
        )
        $c = Show-Menu -Crumb 'Home > Decrypt' -Title 'Decrypt' -Items $items -Index $idx
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) { 'file' { Do-DecryptFile } 'text' { Do-DecryptText } }
    }
}

# =====================================================================
#  SETTINGS & TOOLS
# =====================================================================
function Split-Args([string]$line) {
    $res = @()
    foreach ($m in [regex]::Matches($line, '"([^"]*)"|''([^'']*)''|(\S+)')) {
        if ($m.Groups[1].Success) { $res += $m.Groups[1].Value }
        elseif ($m.Groups[2].Success) { $res += $m.Groups[2].Value }
        else { $res += $m.Groups[3].Value }
    }
    return , $res
}

function Do-GpgPrompt {
    Start-Flow 'Tools > gpg command prompt'
    Say 'Type gpg arguments (without "gpg"), e.g.:  --list-keys   or   --fingerprint alice@example.com' 'DarkGray'
    Say 'Empty line = back. Quotes work for paths with spaces.' 'DarkGray'
    while ($true) {
        Write-Host ''
        Write-Host '  gpg ' -ForegroundColor Cyan -NoNewline
        Clear-KeyBuffer
        $line = Read-LineInput
        if ([string]::IsNullOrWhiteSpace($line)) { return }
        $a = Split-Args $line
        if ($a.Count -gt 0 -and $a[0] -ieq 'gpg') { $a = @($a | Select-Object -Skip 1) }
        Invoke-GpgLive $a
        Write-Host ("  (exit code {0})" -f $script:LastCode) -ForegroundColor DarkGray
    }
}

function Show-Diagnostics {
    $L = New-Lines
    $e = $script:Gp
    AL $L 'GPG-TUI' 'White'
    AL $L ("  Version        $script:AppVersion")
    AL $L ("  Script         " + (Join-Path $script:ScriptDir 'gpg-tui.ps1'))
    AL $L ("  Settings file  " + $script:SettingsFile)
    AL $L ("  PowerShell     " + $PSVersionTable.PSVersion)
    AL $L ''
    AL $L 'GNUPG' 'White'
    AL $L ("  gpg            " + $e.Gpg)
    AL $L ("  gpgconf        " + $(if ($e.GpgConf) { $e.GpgConf } else { 'NOT FOUND' }))
    if ($e.Portable) { AL $L ("  Mode           PORTABLE (found " + (Join-Path $e.Bin 'gpgconf.ctl') + ')') 'Green' }
    else { AL $L '  Mode           SYSTEM INSTALL - keys live on this PC, not on the USB' 'Yellow'
           AL $L ("                 To go portable, create an empty file: " + (Join-Path $e.Bin 'gpgconf.ctl')) 'Yellow' }
    AL $L ("  Home (keys)    " + $e.Home)
    if ($e.GpgConf) {
        $sd = [uri]::UnescapeDataString([string](& $e.GpgConf --list-dirs socketdir 2>$null | Select-Object -First 1))
        AL $L ("  Agent sockets  " + $sd + $(if (Test-Path -LiteralPath $sd) { '' } else { '   (MISSING - gpg-agent cannot start)' }))
    }
    $writable = $false
    if ($e.Home -and (Test-Path -LiteralPath $e.Home)) {
        try { $t = Join-Path $e.Home ('.gpgtui-' + [guid]::NewGuid().ToString('N')); Set-Content -LiteralPath $t -Value 'x'; Remove-Item -LiteralPath $t -Force; $writable = $true } catch { }
    }
    AL $L ("  Home writable  " + $(if ($writable) { 'yes' } else { 'NO - gpg will fail to save keys' })) $(if ($writable) { 'Gray' } else { 'Red' })
    AL $L ("  Keyserver      " + $script:S.Keyserver)
    AL $L ("  Passphrase     " + $(if ($script:S.Pinentry -eq 'terminal') { 'typed in this terminal (loopback)' } else { 'popup window (pinentry)' }))
    AL $L ''
    AL $L 'gpg --version' 'White'
    foreach ($ln in (Invoke-GpgCapture @('--version')).Out) { AL $L "  $ln" 'DarkGray' }
    if ($e.GpgConf) {
        AL $L ''
        AL $L 'gpgconf --list-dirs' 'White'
        foreach ($ln in @(& $e.GpgConf --list-dirs 2>$null)) { AL $L ('  ' + [uri]::UnescapeDataString([string]$ln)) 'DarkGray' }
    }
    Show-Page 'Settings > Diagnostics' 'Diagnostics / portable status' $L
}

function Stop-Agent([switch]$Quiet) {
    if (-not $script:Gp.GpgConf) { return }
    try { & $script:Gp.GpgConf --kill all 2>$null | Out-Null } catch { }
    if (-not $Quiet) { Banner 'GPG-AGENT STOPPED  -  safe to remove the USB' 'Green' }
}

function Menu-Settings {
    $idx = 0
    while ($true) {
        $pin = if ($script:S.Pinentry -eq 'terminal') { 'typed in this terminal' } else { 'popup window' }
        $sd = if ($script:S.StartDir) { $script:S.StartDir } else { 'Downloads (default)' }
        $items = @(
            (New-MenuItem 'Keyserver' 'ks' $script:S.Keyserver),
            (New-MenuItem 'Passphrase prompt' 'pin' "$pin  (Enter to switch)"),
            (New-MenuItem 'Start folder for files' 'start' $sd),
            (New-MenuSep 'Tools'),
            (New-MenuItem 'gpg command prompt' 'prompt' 'run any gpg command, see raw output' 'White'),
            (New-MenuItem 'Diagnostics / portable status' 'diag' 'paths, version, home folder check'),
            (New-MenuItem 'Open keyring folder in Explorer' 'open' $script:Gp.Home),
            (New-MenuItem 'Stop gpg-agent' 'stop' 'do this before unplugging the USB')
        )
        $c = Show-Menu -Crumb 'Home > Settings & tools' -Title 'Settings & tools' -Items $items -Index $idx
        if (-not $c) { return }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) {
            'ks' {
                $opts = @(
                    (New-MenuItem 'keys.openpgp.org' 'hkps://keys.openpgp.org' 'recommended: verified emails, no spam'),
                    (New-MenuItem 'keyserver.ubuntu.com' 'hkps://keyserver.ubuntu.com' 'large keyserver, accepts any key (verify fingerprints!)'),
                    (New-MenuItem 'Custom...' 'custom' 'type your own hkps:// URL')
                )
                $k = Show-Menu -Crumb 'Settings > Keyserver' -Title 'Choose a keyserver' -Items $opts
                if ($k) {
                    if ($k.Value -eq 'custom') {
                        Start-Flow 'Settings > Keyserver'
                        $u = Ask 'Keyserver URL' $script:S.Keyserver
                        if ($u) { $script:S.Keyserver = $u }
                    } else { $script:S.Keyserver = $k.Value }
                    Save-Settings
                }
            }
            'pin' {
                $script:S.Pinentry = if ($script:S.Pinentry -eq 'terminal') { 'popup' } else { 'terminal' }
                Save-Settings
            }
            'start' {
                Start-Flow 'Settings > Start folder'
                Say 'File prompts and the file browser open here.' 'DarkGray'
                Say 'Enter = keep it    default = your Downloads folder    or type / drag a folder' 'DarkGray'
                KV 'Currently' $sd
                $u = Ask 'Start folder'
                if ($u) {
                    if ($u -ieq 'default') {
                        $script:S.StartDir = ''
                        Save-Settings
                        Banner 'START FOLDER RESET TO DOWNLOADS' 'Green'
                    } else {
                        $p = Clean-Path $u
                        if (Test-Path -LiteralPath $p -PathType Container) {
                            $script:S.StartDir = $p; $script:LastDir = $p
                            Save-Settings
                            Banner "START FOLDER  ->  $p" 'Green'
                        } else { Banner "NOT A FOLDER: $p" 'Red' }
                    }
                }
                Wait-Key
            }
            'prompt' { Do-GpgPrompt }
            'diag'   { Show-Diagnostics }
            'open'   { if ($script:Gp.Home -and (Test-Path -LiteralPath $script:Gp.Home)) { Start-Process explorer.exe -ArgumentList ('"' + $script:Gp.Home + '"') } }
            'stop'   { Start-Flow 'Tools > Stop gpg-agent'; Stop-Agent; Wait-Key }
        }
    }
}

# =====================================================================
#  GUIDE
# =====================================================================
function Show-Guide {
    $L = New-Lines
    AL $L 'HOW PGP VERIFICATION WORKS' 'White'
    AL $L '  1. A developer has a key pair: a PRIVATE key (kept secret) and a PUBLIC key (shared).'
    AL $L '  2. They sign each release with the private key, so you get the file plus a .sig / .asc.'
    AL $L '  3. You import their public key and check the signature. GOOD SIGNATURE means the file'
    AL $L '     is exactly what the key holder signed - not one byte changed.'
    AL $L '  4. The weak point is the key itself: anyone can make a key with any name on it.'
    AL $L "     So compare the key's FULL fingerprint with the one on the official website,"
    AL $L '     ideally from two different places (site, GitHub, docs, release notes).'
    AL $L '  5. When it matches, certify the key (Keys > Browse > Certify). Later checks with that'
    AL $L '     key then show as trusted, and you never have to re-check the fingerprint.'
    AL $L ''
    AL $L 'VERIFYING A DOWNLOAD, STEP BY STEP' 'White'
    AL $L '  a) Download the file AND its signature (.sig / .asc) from the official site.'
    AL $L "  b) Get the developer's public key file (.key / .asc) from their site if they offer one."
    AL $L '  c) Home > Verify > Check a signature: pick the file, the signature, then (step 3)'
    AL $L '     import the key file, fetch the key from a keyserver, or use one you already have.'
    AL $L '  d) GOOD SIGNATURE + a fingerprint that matches the official one = safe to use.'
    AL $L '     BAD SIGNATURE = delete the file.'
    AL $L ''
    AL $L 'CHECKSUMS VS SIGNATURES' 'White'
    AL $L '  A checksum (SHA-256) only proves the file matches a published hash. If attackers control'
    AL $L '  the website, they can swap both. A signature cannot be forged without the private key.'
    AL $L '  Best of both: a signed SHA256SUMS file - verify its signature, then check the hashes.'
    AL $L ''
    AL $L 'YOUR OWN KEY' 'White'
    AL $L '  Make one under Keys > Create a new key pair. Then: back up the secret key, keep the'
    AL $L '  revocation certificate safe, use a strong passphrase, and share only the PUBLIC key.'
    AL $L ("  Your keys on this USB live in: " + $script:Gp.Home)
    AL $L '  Encrypt the USB itself (BitLocker To Go / VeraCrypt) if it holds your secret key.'
    AL $L ''
    AL $L 'KEYBOARD' 'White'
    AL $L '  Arrows move, Enter selects, Esc goes back, 1-9 jump straight to an item, and typing'
    AL $L '  filters long lists (files, keys). File prompts accept drag & drop from Explorer.'
    AL $L '  Every action prints the real gpg command it runs - read them to learn the CLI.'
    AL $L ''
    AL $L 'BEFORE UNPLUGGING THE USB' 'White'
    AL $L '  Quit GPG-TUI (it stops gpg-agent for you), or use Settings > Stop gpg-agent.'
    Show-Page 'Home > Quick guide' 'Quick guide' $L
}

# =====================================================================
#  MAIN
# =====================================================================
function Main {
    $script:Gp = Find-Gpg
    if (-not $script:Gp) {
        Write-Host ''
        Write-Host '  gpg.exe was not found.' -ForegroundColor Red
        Write-Host '  Put gpg-tui.ps1 next to gpg.exe (GnuPG\bin) or in the GnuPG folder above it,' -ForegroundColor Gray
        Write-Host '  or run:  gpg-tui.ps1 -GpgPath E:\GnuPG\bin\gpg.exe' -ForegroundColor Gray
        Write-Host ''
        return
    }
    Load-Settings
    $dl = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'Downloads' } else { $null }
    if ($script:S.StartDir -and (Test-Path -LiteralPath $script:S.StartDir)) { $script:LastDir = $script:S.StartDir }
    elseif ($dl -and (Test-Path -LiteralPath $dl)) { $script:LastDir = $dl }
    else { $script:LastDir = $script:Gp.Root }

    $idx = 0
    while ($true) {
        $all = Get-AllKeys
        $own = @($all | Where-Object { $_.HasSecret }).Count
        $info = @([pscustomobject]@{ T = ("Keyring: {0} key(s), {1} of them your own" -f $all.Count, $own); F = 'DarkGray' })
        if (-not $script:Gp.Portable) {
            $info += [pscustomobject]@{ T = 'Not portable: keys are stored on THIS PC. See Settings > Diagnostics.'; F = 'Yellow' }
        }
        $items = @(
            (New-MenuItem 'Verify a download' 'verify' 'check a signature or checksum' 'White'),
            (New-MenuItem 'Keys' 'keys' 'browse, import, fetch, create, export'),
            (New-MenuItem 'Sign' 'sign' 'prove a file or message came from you'),
            (New-MenuItem 'Encrypt' 'encrypt' 'for someone, or with a password'),
            (New-MenuItem 'Decrypt' 'decrypt' 'files and pasted messages'),
            (New-MenuSep),
            (New-MenuItem 'Settings & tools' 'settings' 'keyserver, gpg prompt, diagnostics'),
            (New-MenuItem 'Quick guide' 'guide' 'how PGP verification works'),
            (New-MenuItem 'Quit' 'quit' 'also stops gpg-agent so the USB can be removed' 'DarkGray')
        )
        $c = Show-Menu -Crumb 'Home' -Title 'What do you want to do?' -Info $info -Items $items -Index $idx
        if (-not $c -or $c.Value -eq 'quit') { break }
        $idx = [array]::IndexOf($items, $c)
        switch ($c.Value) {
            'verify'   { Menu-Verify }
            'keys'     { Menu-Keys }
            'sign'     { Menu-Sign }
            'encrypt'  { Menu-Encrypt }
            'decrypt'  { Menu-Decrypt }
            'settings' { Menu-Settings }
            'guide'    { Show-Guide }
        }
    }
}

# =====================================================================
#  SELF-TEST  (gpg-tui.ps1 -SelfTest)  - uses throwaway keyrings in %TEMP%,
#  never touches your real keys. Writes selftest-ps<N>.log next to the script.
# =====================================================================
function ST-Log([string]$m) { $script:STLines.Add($m); Write-Host $m }
function ST-Check([string]$Name, [bool]$Cond, [string]$Detail = '') {
    if ($Cond) { ST-Log "PASS  $Name" } else { $script:STFails++; ST-Log "FAIL  $Name   $Detail" }
}

# ---- UI test harness: scripted keyboard + screen capture
# STK 'Enter' / 'Escape' / 'DownArrow' ... = a named key;  STK 'y' = a typed character.
function STK([string]$Name) {
    $named = @{
        Enter = [char]13; Escape = [char]27; Backspace = [char]8; Spacebar = ' '
        UpArrow = [char]0; DownArrow = [char]0; PageUp = [char]0; PageDown = [char]0; Home = [char]0; End = [char]0
    }
    if ($named.ContainsKey($Name)) {
        return [ConsoleKeyInfo]::new([char]$named[$Name], [ConsoleKey]$Name, $false, $false, $false)
    }
    return [ConsoleKeyInfo]::new([char]$Name[0], [ConsoleKey]::NoName, $false, $false, $false)
}
# Typing a word into a filterable list: one key per character
function STType([string]$Text) { return @(foreach ($ch in $Text.ToCharArray()) { STK ([string]$ch) }) }

# Runs one UI test. $STInputs is the exact keyboard script: ConsoleKeyInfo items are key presses
# (STK), strings are lines typed at a prompt. The test FAILS if the UI asks for a different kind of
# input than scripted, runs out of input (it would wait forever), or finishes with input left over
# (it ended early). $STCheck gets ($result, $screenText) and must return $true.
function ST-UI([string]$STName, [object[]]$STInputs, [scriptblock]$STAction, [scriptblock]$STCheck) {
    $script:InputQueue = New-Object System.Collections.Queue
    foreach ($stI in $STInputs) { $script:InputQueue.Enqueue($stI) }
    $script:ScreenLog = New-Object System.Collections.Generic.List[string]
    $stRes = $null; $stErr = $null
    try { $stRes = & $STAction } catch { $stErr = $_.Exception.Message + '  (line ' + $_.InvocationInfo.ScriptLineNumber + ')' }
    $stLeft = $script:InputQueue.Count
    $stScreen = $script:ScreenLog -join "`n"
    $script:InputQueue = $null; $script:ScreenLog = $null
    if ($stErr) { ST-Check $STName $false $stErr; return }
    if ($stLeft) { ST-Check $STName $false "the flow ended with $stLeft scripted input(s) unused"; return }
    $stOk = $false; $stDetail = ''
    try { $stOk = [bool](& $STCheck $stRes $stScreen) } catch { $stDetail = $_.Exception.Message }
    if (-not $stOk -and -not $stDetail) {
        $tail = ($stScreen -replace '\s+', ' ').Trim()
        if ($tail.Length -gt 300) { $tail = '...' + $tail.Substring($tail.Length - 300) }
        $stDetail = 'screen ended with: ' + $tail
    }
    ST-Check $STName $stOk $stDetail
}

# An unprotected test key (no passphrase), so live gpg calls from the UI never pop up a prompt.
# Uses --quick-generate-key like the rest of the self-test. The empty passphrase comes from an empty
# file because PowerShell 5.1 silently drops '' arguments, so --passphrase '' cannot be passed.
# Returns '' on success, otherwise what went wrong (gpg's own messages included).
function ST-NewOpenKey([string]$HomeDir, [string]$Name, [string]$Email) {
    $script:HomeArgs = @('--homedir', $HomeDir)
    $empty = Join-Path $HomeDir 'empty-passphrase.txt'
    [IO.File]::WriteAllBytes($empty, [byte[]]@())
    $r = Invoke-GpgCapture @('--batch', '--pinentry-mode', 'loopback', '--passphrase-file', $empty,
        '--quick-generate-key', "$Name <$Email>", 'default', 'default', '1d')
    Remove-Item -LiteralPath $empty -Force -ErrorAction SilentlyContinue
    if ($r.Code -ne 0) { return ('key generation failed: ' + ($r.Err -join ' | ')) }
    # prove no passphrase is needed: --pinentry-mode error makes any passphrase prompt fail
    $t = Invoke-GpgCapture @('--batch', '--pinentry-mode', 'error', '--local-user', "<$Email>", '--clearsign') 'probe'
    if ($t.Code -ne 0) { return ('key was created but still asks for a passphrase: ' + ($t.Err -join ' | ')) }
    return ''
}

function Invoke-SelfTest {
    $script:STLines = New-Object System.Collections.Generic.List[string]
    $script:STFails = 0
    $log = Join-Path $script:ScriptDir ('selftest-ps{0}.log' -f $PSVersionTable.PSVersion.Major)
    $tmp = $null
    $homes = @()
    $script:TestMode = $true       # clipboard -> $script:LastClip
    try {
        $script:Gp = Find-Gpg
        # drawing smoke test
        $script:FlowCrumb = 'Self-test'
        Reset-Screen
        Draw-Chrome 'Self-test' 'drawing test'
        Write-Row 4 '   drawing works' 'Green'
        Start-Sleep -Milliseconds 600
        Clear-Host

        ST-Log ('GPG-TUI {0} self-test   PowerShell {1}   {2}' -f $script:AppVersion, $PSVersionTable.PSVersion, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        ST-Check 'gpg.exe found' ($null -ne $script:Gp)
        if (-not $script:Gp) { throw 'gpg.exe not found' }
        ST-Log ('      gpg      = ' + $script:Gp.Gpg)
        ST-Log ('      version  = ' + $script:Gp.Version)
        ST-Log ('      home     = ' + $script:Gp.Home)
        ST-Check 'portable mode (gpgconf.ctl)' $script:Gp.Portable
        ST-Check 'home folder resolved and exists' ([bool]$script:Gp.Home -and (Test-Path -LiteralPath $script:Gp.Home))
        ST-Check 'console drawing (header/rows)' $true
        try { ST-Log ('      drive    = ' + ([IO.DriveInfo]::new($script:Gp.Root.Substring(0, 3))).DriveFormat + ' (' + $script:Gp.Root.Substring(0, 2) + ')') } catch { }
        $gca = Join-Path $script:Gp.Bin 'gpg-connect-agent.exe'
        if (Test-Path -LiteralPath $gca) {
            $ao = @(& $gca '/bye' 2>&1 | ForEach-Object { [string]$_ })
            ST-Check 'gpg-agent starts for your real keyring' ($LASTEXITCODE -eq 0 -and -not ($ao -match 'error|failed|can.t')) ($ao -join ' | ')
            try { & $script:Gp.GpgConf --kill gpg-agent 2>$null | Out-Null } catch { }
        }

        # ---- pure helpers
        ST-Check 'Format-Fpr' ((Format-Fpr '0429D5DC8689363109831B20466B71623352BACA') -eq '0429 D5DC 8689 3631 0983  1B20 466B 7162 3352 BACA')
        $sa = Split-Args '--verify "C:\a b\f.sig" plain'
        ST-Check 'Split-Args quoting' ($sa.Count -eq 3 -and $sa[1] -eq 'C:\a b\f.sig') ($sa -join '|')
        $script:LastDir = [IO.Path]::GetTempPath()
        ST-Check 'Clean-Path strips quotes' ((Clean-Path '"C:\x y\z.txt"') -eq 'C:\x y\z.txt')
        ST-Check 'Clean-Path PowerShell drag-drop' ((Clean-Path "& 'C:\x y\z.txt'") -eq 'C:\x y\z.txt')
        $wl = New-Lines; AL $wl ('word ' * 40)
        $ww = Wrap-Lines $wl 50
        $long = @($ww | Where-Object { $_.T.Length -gt 50 }).Count
        ST-Check 'Wrap-Lines' ($ww.Count -ge 4 -and $long -eq 0) "lines=$($ww.Count) long=$long"
        ST-Check 'Get-AlgoForLength' ((Get-AlgoForLength 64) -eq 'SHA256' -and (Get-AlgoForLength 128) -eq 'SHA512')
        $menuItem = New-MenuItem 'Label' 'val' 'hint'
        ST-Check 'New-MenuItem (no alias clash)' ($menuItem.Value -eq 'val' -and -not $menuItem.Sep)

        # ---- throwaway keyrings
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('gpgtui-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $homeA = Join-Path $tmp 'a'; $homeB = Join-Path $tmp 'b'
        New-Item -ItemType Directory -Force -Path $homeA, $homeB | Out-Null
        $homes = @($homeA, $homeB)
        $script:SettingsFile = Join-Path $tmp 'gpg-tui.settings.json'   # never touch your real settings
        $pw = @('--batch', '--pinentry-mode', 'loopback', '--passphrase', 'selftest')
        $uid = 'Self Test <selftest@example.invalid>'

        $script:HomeArgs = @('--homedir', $homeA)
        $r = Invoke-GpgCapture ($pw + @('--quick-generate-key', $uid, 'default', 'default', '1d'))
        ST-Check 'create key pair' ($r.Code -eq 0) ($r.Err -join ' | ')
        $keys = Get-AllKeys
        ST-Check 'list keys: 1 key' ($keys.Count -eq 1) "count=$($keys.Count)"
        $k = $keys[0]
        ST-Check 'fingerprint parsed' ($k.Fpr -match '^([0-9A-F]{40}|[0-9A-F]{64})$') $k.Fpr
        ST-Check 'user ID parsed' ((Key-Label $k) -eq $uid) (Key-Label $k)
        ST-Check 'secret key detected' $k.HasSecret
        ST-Check 'expiry parsed' ($null -ne $k.Expires)
        ST-Check 'subkey parsed' ($k.Subs.Count -ge 1) "subs=$($k.Subs.Count)"
        ST-Check 'encryption capability' ($k.Caps -cmatch 'E') $k.Caps
        ST-Check 'validity = ultimate' ($k.Validity -eq 'u') $k.Validity
        ST-Log ('      key: ' + (Key-Label $k) + '  |  ' + (Key-Hint $k))
        $sk = Get-Keys -Secret
        ST-Check 'list secret keys' ($sk.Count -eq 1)

        $f = Join-Path $tmp 'data.txt'
        Set-Content -LiteralPath $f -Value 'hello' -Encoding ASCII
        $sig = $f + '.asc'
        $r = Invoke-GpgCapture ($pw + @('--local-user', $k.Fpr, '--armor', '--output', $sig, '--detach-sign', $f))
        ST-Check 'sign file (detached .asc)' ($r.Code -eq 0 -and (Test-Path -LiteralPath $sig)) ($r.Err -join ' | ')

        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig, $f))
        $s0 = if ($v.Sigs.Count) { $v.Sigs[0] } else { $null }
        ST-Check 'verify: GOOD' ($s0 -and $s0.State -eq 'GOOD') ($(if ($s0) { $s0.State } else { 'no sigs' }))
        ST-Check 'verify: trust ULTIMATE' ($s0 -and $s0.Trust -eq 'ULTIMATE') ($(if ($s0) { $s0.Trust }))
        ST-Check 'verify: fingerprint' ($s0 -and $s0.Fpr -eq $k.Fpr) ($(if ($s0) { $s0.Fpr }))
        ST-Check 'verify: signer user ID' ($s0 -and $s0.Uid -eq $uid) ($(if ($s0) { $s0.Uid }))
        ST-Check 'verify: date' ($s0 -and $s0.Date -match '^\d{4}-\d{2}-\d{2}') ($(if ($s0) { $s0.Date }))

        Add-Content -LiteralPath $f -Value 'tampered'
        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig, $f))
        ST-Check 'verify: BAD after tampering' ($v.Sigs.Count -and $v.Sigs[0].State -eq 'BAD') ($(if ($v.Sigs.Count) { $v.Sigs[0].State }))
        Set-Content -LiteralPath $f -Value 'hello' -Encoding ASCII

        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig))
        ST-Check 'verify: .sig alone finds its data file' ($v.Sigs.Count -and $v.Sigs[0].State -eq 'GOOD')

        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $f))
        ST-Check 'verify: plain file = no signature' ($v.Sigs.Count -eq 0 -and $v.NoData)

        $script:HomeArgs = @('--homedir', $homeB)
        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig, $f))
        $ok = $v.Sigs.Count -and $v.Sigs[0].State -eq 'NOKEY' -and ($v.Sigs[0].Fpr -eq $k.Fpr -or $k.Fpr.EndsWith($v.Sigs[0].KeyId))
        ST-Check 'verify: missing key detected (NOKEY)' $ok ($(if ($v.Sigs.Count) { $v.Sigs[0].State + ' ' + $v.Sigs[0].Fpr }))

        $script:HomeArgs = @('--homedir', $homeA)
        $pub = Invoke-GpgCapture @('--armor', '--export', $k.Fpr)
        ST-Check 'export public key (text)' ($pub.Code -eq 0 -and $pub.Out.Count -gt 3 -and $pub.Out[0] -eq '-----BEGIN PGP PUBLIC KEY BLOCK-----')
        $pubFile = Join-Path $tmp 'pub.asc'
        $r = Invoke-GpgCapture @('--armor', '--output', $pubFile, '--export', $k.Fpr)
        ST-Check 'export public key (file)' ($r.Code -eq 0 -and (Test-Path -LiteralPath $pubFile))

        $script:HomeArgs = @('--homedir', $homeB)
        $imp = Invoke-GpgCapture @('--import') -InputText ($pub.Out -join "`n")
        ST-Check 'import pasted key' ($imp.Code -eq 0) ($imp.Err -join ' | ')
        ST-Check 'Invoke-GpgImport sees IMPORT_OK' (Invoke-GpgImport @('--import', $pubFile))
        ST-Check 'importing a key you already have = unchanged (flags 0)' ($script:LastImportFlags -eq 0) "flags=$script:LastImportFlags"
        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig, $f))
        $s0 = if ($v.Sigs.Count) { $v.Sigs[0] } else { $null }
        ST-Check 'verify: GOOD but NOT certified' ($s0 -and $s0.State -eq 'GOOD' -and $s0.Trust -ne 'ULTIMATE' -and $s0.Trust -ne 'FULLY') ($(if ($s0) { $s0.State + '/' + $s0.Trust }))
        $vl = Invoke-GpgCapture (@('--status-fd', '1') + (Get-VerifyOpts) + @('--verify', $sig, $f))
        ST-Check 'verify output has the labelled "Primary key fingerprint:" line' (($vl.Err -join "`n") -match 'Primary key fingerprint: [0-9A-F]{4} ') ($vl.Err -join ' | ')
        $kb = Find-Key $k.Fpr
        ST-Check 'imported key validity = not certified' ($kb -and $kb.Validity -ne 'f' -and $kb.Validity -ne 'u' -and -not $kb.HasSecret) ($(if ($kb) { $kb.Validity }))

        $r = Invoke-GpgCapture ($pw + @('--quick-generate-key', 'Second Key <second@example.invalid>', 'default', 'default', '1d'))
        ST-Check 'create second key pair' ($r.Code -eq 0)
        $me = (Get-Keys -Secret)[0]
        $r = Invoke-GpgCapture ($pw + @('--local-user', $me.Fpr, '--quick-lsign-key', $k.Fpr))
        ST-Check 'certify (local sign) key' ($r.Code -eq 0) ($r.Err -join ' | ')
        $kb = Find-Key $k.Fpr
        ST-Check 'certified key validity = full' ($kb -and $kb.Validity -eq 'f') ($(if ($kb) { $kb.Validity }))
        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify', $sig, $f))
        ST-Check 'verify: GOOD + trust FULLY after certify' ($v.Sigs.Count -and $v.Sigs[0].Trust -eq 'FULLY') ($(if ($v.Sigs.Count) { $v.Sigs[0].Trust }))

        $script:HomeArgs = @('--homedir', $homeA)
        $msg = "line one`nUnicode: caf" + [char]0xE9 + ' ' + [char]0x2713 + "`nlast line"
        $enc = Invoke-GpgCapture @('--armor', '--trust-model', 'always', '--recipient', $k.Fpr, '--encrypt') -InputText $msg
        ST-Check 'encrypt text message' ($enc.Code -eq 0 -and $enc.Out.Count -gt 2 -and $enc.Out[0] -eq '-----BEGIN PGP MESSAGE-----') ($enc.Err -join ' | ')
        $dec = Invoke-GpgCapture ($pw + @('--decrypt')) -InputText ($enc.Out -join "`n")
        $plain = $dec.Out -join "`n"
        ST-Check 'decrypt text round-trip (with unicode)' ($dec.Code -eq 0 -and $plain -eq $msg) ('got: ' + $plain)

        $cs = Invoke-GpgCapture ($pw + @('--local-user', $k.Fpr, '--clearsign')) -InputText 'signed text'
        ST-Check 'clearsign text message' ($cs.Code -eq 0 -and $cs.Out.Count -gt 3 -and $cs.Out[0] -eq '-----BEGIN PGP SIGNED MESSAGE-----')
        $v = Parse-VerifyStatus (Invoke-GpgCapture @('--status-fd', '1', '--verify') -InputText ($cs.Out -join "`n"))
        ST-Check 'verify pasted clearsigned message' ($v.Sigs.Count -and $v.Sigs[0].State -eq 'GOOD')

        $encF = $f + '.gpg'; $outF = Join-Path $tmp 'roundtrip.txt'
        $r = Invoke-GpgCapture ($pw + @('--trust-model', 'always', '--recipient', $k.Fpr, '--output', $encF, '--encrypt', $f))
        ST-Check 'encrypt file to key' ($r.Code -eq 0 -and (Test-Path -LiteralPath $encF)) ($r.Err -join ' | ')
        $r = Invoke-GpgCapture ($pw + @('--output', $outF, '--decrypt', $encF))
        ST-Check 'decrypt file' ($r.Code -eq 0 -and ((Get-Content -LiteralPath $outF -Raw) -eq (Get-Content -LiteralPath $f -Raw))) ($r.Err -join ' | ')

        $symF = $f + '.sym.gpg'; $outS = Join-Path $tmp 'sym.txt'
        $r = Invoke-GpgCapture @('--batch', '--pinentry-mode', 'loopback', '--passphrase', 'pw123', '--output', $symF, '--symmetric', '--cipher-algo', 'AES256', $f)
        ST-Check 'encrypt file with password' ($r.Code -eq 0) ($r.Err -join ' | ')
        $r = Invoke-GpgCapture @('--batch', '--pinentry-mode', 'loopback', '--passphrase', 'pw123', '--output', $outS, '--decrypt', $symF)
        ST-Check 'decrypt password file' ($r.Code -eq 0 -and (Test-Path -LiteralPath $outS)) ($r.Err -join ' | ')

        ST-Check 'auto revocation certificate exists' (Test-Path -LiteralPath (Join-Path $homeA ('openpgp-revocs.d\' + $k.Fpr + '.rev')))

        $r = Invoke-GpgCapture ($pw + @('--quick-set-expire', $k.Fpr, '2y'))
        $kx = Find-Key $k.Fpr
        ST-Check 'change expiry' ($r.Code -eq 0 -and $kx.Expires -gt (Get-Date).AddDays(300)) ($r.Err -join ' | ')

        $h1 = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
        ST-Check 'SHA-256 checksum' ($h1.Length -eq 64)
        $sumA = Join-Path $tmp 'SHA256SUMS'
        Set-Content -LiteralPath $sumA -Value @(('0' * 64) + '  other.iso', ($h1 + ' *data.txt')) -Encoding ASCII
        $sumB = Join-Path $tmp 'data.txt.sha256'
        Set-Content -LiteralPath $sumB -Value $h1 -Encoding ASCII
        ST-Check 'checksum file: picks the line for this file' ((Get-ExpectedHashFromFile $sumA $f) -eq $h1)
        ST-Check 'checksum file: single bare hash' ((Get-ExpectedHashFromFile $sumB $f) -eq $h1)
        ST-Check 'checksum file: no match = nothing' ($null -eq (Get-ExpectedHashFromFile $sumA (Join-Path $tmp 'missing.iso')))

        # =============================================================
        #  Helpers behind the fixes in 1.1
        # =============================================================
        ST-Log ''
        ST-Log '---- helpers'
        $script:HomeArgs = @('--homedir', $homeA)
        $script:S.Pinentry = 'terminal'
        $ca = Get-CaptureArgs @('--decrypt')
        ST-Check 'terminal passphrase mode reaches captured gpg calls' (($ca -join ' ') -match '--pinentry-mode loopback') ($ca -join ' ')
        $ca = Get-CaptureArgs @('--pinentry-mode', 'loopback', '--decrypt')
        ST-Check 'no duplicate --pinentry-mode' (@($ca | Where-Object { $_ -eq '--pinentry-mode' }).Count -eq 0) ($ca -join ' ')
        $script:S.Pinentry = 'popup'
        $ca = Get-CaptureArgs @('--decrypt')
        ST-Check 'popup mode adds no loopback' (-not (($ca -join ' ') -match 'loopback')) ($ca -join ' ')

        $fake = [pscustomobject]@{ Fpr = ('AB' * 20); KeyId = ('AB' * 8); Validity = 'm'; Algo = 'ed25519'; Expires = $null
            HasSecret = $false; Uids = @('Marginal <m@example.invalid>'); Subs = @() }
        $hint = Key-Hint $fake
        ST-Check 'marginal key is labelled marginal, not certified' ($hint -match 'marginal' -and $hint -notmatch 'certified') $hint
        $fake.Validity = 'f'
        ST-Check 'fully valid key is labelled certified' ((Key-Hint $fake) -match 'certified') (Key-Hint $fake)
        $fake.Validity = 'e'; $fake.HasSecret = $true; $fake.Expires = (Get-Date).AddDays(-3)
        $hint = Key-Hint $fake
        ST-Check 'your own expired key shows YOURS and EXPIRED' ($hint -match 'YOURS' -and $hint -match 'EXPIRED') $hint
        $fake.Validity = 'u'
        ST-Check 'expiry date in the past shows EXPIRED even if gpg says u' ((Key-Hint $fake) -match 'EXPIRED') (Key-Hint $fake)

        ST-Check 'armored .asc is a detached signature' (Test-IsDetachedSig $sig)
        $binSig = $f + '.sig'
        $r = Invoke-GpgCapture ($pw + @('--local-user', $k.Fpr, '--output', $binSig, '--detach-sign', $f))
        ST-Check 'binary .sig is a detached signature' ($r.Code -eq 0 -and (Test-IsDetachedSig $binSig)) ($r.Err -join ' | ')
        ST-Check 'encrypted .gpg is NOT taken for a signature' (-not (Test-IsDetachedSig $encF))
        ST-Check 'password-encrypted file is NOT a signature' (-not (Test-IsDetachedSig $symF))
        ST-Check 'plain text file is NOT a signature' (-not (Test-IsDetachedSig $f))
        ST-Check 'public key file is NOT a signature' (-not (Test-IsDetachedSig $pubFile))

        $iss = Get-SigIssuer $sig
        ST-Check 'Get-SigIssuer reads the signing key' ($iss -and ($iss.Fpr -or $iss.KeyId)) ($(if ($iss) { "$($iss.Fpr) / $($iss.KeyId)" } else { 'null' }))
        ST-Check 'issuer matched to its key (primary or subkey)' ((Find-KeyForIssuer (Get-AllKeys) $iss).Fpr -eq $k.Fpr)
        ST-Check 'Get-SigIssuer on binary .sig' ((Find-KeyForIssuer (Get-AllKeys) (Get-SigIssuer $binSig)).Fpr -eq $k.Fpr)
        $kfk = Get-KeyFileKeys $pubFile
        ST-Check 'Get-KeyFileKeys reads a key file without importing' ($kfk.Count -eq 1 -and $kfk[0].Fpr -eq $k.Fpr) "count=$($kfk.Count)"
        ST-Check 'key file contains the signer' ($null -ne (Find-KeyForIssuer $kfk $iss))
        ST-Check 'subkey fingerprints parsed' (@($k.Subs | Where-Object { $_.Fpr }).Count -ge 1)
        $script:HomeArgs = @('--homedir', $homeB)
        $kfb = Get-KeyFileKeys $pubFile
        ST-Check 'second key file check (other keyring)' ($kfb.Count -eq 1)

        $kd = Join-Path $tmp 'keynear'; New-Item -ItemType Directory -Force -Path $kd | Out-Null
        foreach ($n in 'tails-amd64.img', 'tails-amd64.img.sig', 'notes.txt') { Set-Content -LiteralPath (Join-Path $kd $n) -Value 'x' }
        ST-Check 'no key file nearby = no suggestion' ($null -eq (Find-KeyFileNear $kd @()))
        Set-Content -LiteralPath (Join-Path $kd 'tails-signing.key') -Value 'x'
        ST-Check 'suggests tails-signing.key next to the download' ((Find-KeyFileNear $kd @()) -like '*tails-signing.key')
        ST-Check 'never suggests the signature itself' ((Find-KeyFileNear $kd @((Join-Path $kd 'tails-signing.key'))) -eq $null)

        # =============================================================
        #  UI tests: the real menus, driven by scripted key presses
        # =============================================================
        ST-Log ''
        ST-Log '---- UI widgets'
        $E = STK 'Enter'; $X = STK 'Escape'; $D = STK 'DownArrow'; $U = STK 'UpArrow'

        $mi = @((New-MenuItem 'Alpha' 'a'), (New-MenuSep 'group'), (New-MenuItem 'Bravo' 'b'), (New-MenuItem 'Charlie' 'c'))
        ST-UI 'menu: Down skips the separator' @($D, $E) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $r.Value -eq 'b' }
        ST-UI 'menu: Down Down Up' @($D, $D, $U, $E) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $r.Value -eq 'b' }
        ST-UI 'menu: quick pick 3' @((STK '3')) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $r.Value -eq 'c' }
        ST-UI 'menu: End / Home' @((STK 'End'), (STK 'Home'), $E) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $r.Value -eq 'a' }
        ST-UI 'menu: Esc = back' @($X) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $null -eq $r }
        ST-UI 'menu: q = back' @((STK 'q')) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $null -eq $r }
        ST-UI 'menu: highlighted row is drawn' @($D, $E) { Show-Menu -Crumb 'T' -Items $mi } { param($r, $s) $s -match '> .*Bravo' }
        ST-UI 'filter list: typing narrows it' (@(STType 'arl') + @($E)) { Show-Menu -Crumb 'T' -Items $mi -Filterable } { param($r, $s) $r.Value -eq 'c' }
        ST-UI 'filter list: Backspace edits the filter' (@(STType 'brx') + @((STK 'Backspace'), $E)) { Show-Menu -Crumb 'T' -Items $mi -Filterable } { param($r, $s) $r.Value -eq 'b' }
        ST-UI 'filter list: Esc clears filter, 2nd Esc = back' (@(STType 'zz') + @($X, $X)) { Show-Menu -Crumb 'T' -Items $mi -Filterable } { param($r, $s) $null -eq $r -and $s -match '\(nothing here\)' }
        ST-UI 'filter list: digits are text, not quick picks' (@(STType '9') + @($X, $X)) { Show-Menu -Crumb 'T' -Items $mi -Filterable } { param($r, $s) $null -eq $r }

        ST-UI 'confirm: y' @((STK 'y')) { Confirm 'Q?' } { param($r, $s) $r -eq $true }
        ST-UI 'confirm: Enter = default no' @($E) { Confirm 'Q?' } { param($r, $s) $r -eq $false }
        ST-UI 'confirm: Enter = default yes' @($E) { Confirm 'Q?' $true } { param($r, $s) $r -eq $true }
        ST-UI 'confirm: Esc = no, other keys ignored' @((STK 'x'), $X) { Confirm 'Q?' $true } { param($r, $s) $r -eq $false }
        ST-UI 'choice: digit picks' @((STK '2')) { Read-Choice 'P' @('one', 'two', 'three') 0 } { param($r, $s) $r -eq 1 }
        ST-UI 'choice: out-of-range digit ignored' @((STK '7'), (STK '3')) { Read-Choice 'P' @('one', 'two', 'three') 0 } { param($r, $s) $r -eq 2 }
        ST-UI 'choice: Enter = default' @($E) { Read-Choice 'P' @('one', 'two') 1 } { param($r, $s) $r -eq 1 }
        ST-UI 'choice: Esc = cancel' @($X) { Read-Choice 'P' @('one', 'two') 0 } { param($r, $s) $r -eq -1 }
        ST-UI 'ask: empty line = default' @('') { Ask 'Name' 'dflt' } { param($r, $s) $r -eq 'dflt' }
        ST-UI 'ask: input is trimmed' @('  hi  ') { Ask 'Name' 'dflt' } { param($r, $s) $r -eq 'hi' }
        ST-UI 'paste block: ends at a dot' @('a', 'b', '.') { Read-Block 'text' } { param($r, $s) $r -eq "a`nb" }
        ST-UI 'paste block: ends at the END line by itself' @('-----BEGIN X-----', '', 'zz', '-----END PGP MESSAGE-----') { Read-Block 'msg' '^-----END PGP MESSAGE-----' } { param($r, $s) ($r -split "`n").Count -eq 4 }
        ST-UI 'page: q goes back' @($D, (STK 'PageDown'), (STK 'q')) { $pl = New-Lines; for ($i = 0; $i -lt 200; $i++) { AL $pl "line $i" }; Show-Page 'T' 'Long page' $pl } { param($r, $s) $s -match 'lines \d+-\d+ of 200' }

        $script:FlowCrumb = 'T'
        $missing = Join-Path $tmp 'nope.txt'
        ST-UI 'path: missing file rejected, then accepted' @($missing, ('"' + $f + '"')) { Ask-Path 'File' } { param($r, $s) $r -eq $f -and $s -match 'Not found' }
        ST-UI 'path: PowerShell drag & drop form' @("& '$f'") { Ask-Path 'File' } { param($r, $s) $r -eq $f }
        ST-UI 'path: save into a missing folder rejected' @((Join-Path $tmp 'no\such\out.txt'), (Join-Path $tmp 'out.txt')) { Ask-Path 'Out' -Save -Default 'x' } { param($r, $s) $r -eq (Join-Path $tmp 'out.txt') -and $s -match 'does not exist' }
        ST-UI 'overwrite prompt: n cancels' @((STK 'n')) { Get-OverwriteArgs $f } { param($r, $s) $null -eq $r }
        ST-UI 'overwrite prompt: y adds --yes' @((STK 'y')) { Get-OverwriteArgs $f } { param($r, $s) ($r -join ' ') -eq '--yes' }

        # ---- whole app, started from the home screen, against throwaway keyrings
        ST-Log ''
        ST-Log '---- UI flows (whole app from the home screen)'
        $ui = Join-Path $tmp 'ui'
        $homeC = Join-Path $tmp 'c'; $homeD = Join-Path $tmp 'd'; $homeE = Join-Path $tmp 'e'; $homeF = Join-Path $tmp 'f'
        New-Item -ItemType Directory -Force -Path $ui, $homeC, $homeD, $homeE, $homeF | Out-Null
        $homes += @($homeC, $homeD, $homeE, $homeF)
        $why = ST-NewOpenKey $homeC 'UI Owner' 'owner@example.invalid'
        ST-Check 'create UI owner key (no passphrase)' (-not $why) $why
        $ownerOk = -not $why
        $owner = if ($ownerOk) { (Get-Keys -Secret)[0] } else { $null }
        $rel = Join-Path $ui 'release.txt'
        [IO.File]::WriteAllText($rel, "release 1.0`n")
        $ownerKey = Join-Path $ui 'owner-signing.key'
        $Q = STK 'q'
        function UIHome($h) { $script:HomeArgs = @('--homedir', $h) }

        # Settings first: the start folder makes every later file prompt open in $ui
        UIHome $homeC
        ST-UI 'Settings > Start folder is saved' @((STK '6'), (STK '3'), $ui, $E, $X, $Q) { Main } {
            param($r, $s) $script:S.StartDir -eq $ui -and (Get-Content -LiteralPath $script:SettingsFile -Raw) -match 'StartDir' }
        ST-UI 'Settings > Start folder rejects a non-folder' @((STK '6'), (STK '3'), $f, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'NOT A FOLDER' -and $script:S.StartDir -eq $ui }
        ST-UI 'Settings > Passphrase prompt toggles and is saved' @((STK '6'), (STK '2'), $X, $Q) { Main } {
            param($r, $s) $script:S.Pinentry -eq 'terminal' -and (Get-Content -LiteralPath $script:SettingsFile -Raw) -match 'terminal' }
        $script:S.Pinentry = 'popup'; Save-Settings
        ST-UI 'Settings > Diagnostics page opens' @((STK '6'), (STK '5'), $X, $X, $Q) { Main } { param($r, $s) $s -match 'Home writable' }
        ST-UI 'Settings > gpg command prompt runs gpg' @((STK '6'), (STK '4'), '--list-keys', '', $X, $Q) { Main } { param($r, $s) $s -match 'exit code 0' }
        ST-UI 'Quick guide opens and mentions step 3' @((STK '7'), $X, $Q) { Main } { param($r, $s) $s -match 'HOW PGP VERIFICATION WORKS' -and $s -match 'step 3' }
        if (-not $ownerOk) {
            ST-Check 'UI flows that need a key' $false 'SKIPPED - the test key above could not be created, see its message'
        } else {
        ST-UI 'home screen shows the key count' @($Q) { Main } { param($r, $s) $s -match 'Keyring: 1 key' }

        ST-UI 'Sign > Sign a file (detached .asc)' @((STK '3'), (STK '1'), $rel, $E, '', $E, $X, $Q) { Main } {
            param($r, $s) (Test-Path -LiteralPath ($rel + '.asc')) -and $s -match 'SIGNED' }
        ST-UI 'Keys > Browse > Export public key' @((STK '2'), (STK '1'), $E, (STK '3'), $ownerKey, $E, $X, $X, $X, $Q) { Main } {
            param($r, $s) (Test-Path -LiteralPath $ownerKey) -and $s -match 'EXPORTED' }
        ST-UI 'Keys > Import a key you already have says unchanged' @((STK '2'), (STK '2'), $ownerKey, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'KEY ALREADY IN YOUR KEYRING \(unchanged\)' -and $s -notmatch '\]\s+IMPORTED' }
        ST-UI 'Keys > Browse > Details + Copy fingerprint' @((STK '2'), (STK '1'), $E, (STK '1'), $X, (STK '2'), $E, $X, $X, $X, $Q) { Main } {
            param($r, $s) $script:LastClip -eq $owner.Fpr -and $s -match 'PRIMARY KEY' }
        ST-UI 'Keys > Browse > Copy public key' @((STK '2'), (STK '1'), $E, (STK '4'), $E, $X, $X, $X, $Q) { Main } {
            param($r, $s) $script:LastClip -like '-----BEGIN PGP PUBLIC KEY BLOCK-----*' }

        # The flow from the screenshot: file, signature, then step 3 for the signer's key
        ST-UI 'Verify: step 3 shows the key is already in the keyring' @((STK '1'), (STK '1'), $rel, '', $E, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'already in your keyring' -and $s -match 'GOOD SIGNATURE' }
        ST-UI 'Verify: Esc at step 3 cancels the check' @((STK '1'), (STK '1'), $rel, '', $X, $X, $Q) { Main } {
            param($r, $s) $s -match 'Step 3' -and $s -notmatch 'GOOD SIGNATURE' }

        UIHome $homeD
        ST-UI 'Verify: step 3 imports the .key found next to the file' @((STK '1'), (STK '1'), $rel, '', $E, '', $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'not in your keyring yet' -and $s -match 'KEY IMPORTED' -and $s -match 'GOOD SIGNATURE' -and
            $s -notmatch 'you have not confirmed' -and
            $s -match 'NOT CERTIFIED' -and $null -ne (Find-Key $owner.Fpr) }

        UIHome $homeE
        ST-UI 'Verify: wrong key file is caught, then the right one from the NOKEY prompt' @(
            (STK '1'), (STK '1'), $rel, '', $E, $pubFile, (STK 'n'), (STK '2'), $ownerKey, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'DID NOT MAKE THIS SIGNATURE' -and $s -match "CAN'T CHECK YET" -and $s -match 'checking again' -and $s -match 'GOOD SIGNATURE' }

        UIHome $homeF
        ST-UI 'Verify: Not now at step 3 = no second key prompt' @((STK '1'), (STK '1'), $rel, '', (STK '3'), $E, $X, $Q) { Main } {
            param($r, $s) $s -match "CAN'T CHECK YET" -and $s -notmatch 'Get the key now' }
        $ownerText = @(([IO.File]::ReadAllText($ownerKey)).TrimEnd() -split "`r?`n")
        ST-UI 'Keys > Import a pasted key' (@((STK '2'), (STK '3')) + @($ownerText) + @($E, $X, $Q)) { Main } {
            param($r, $s) $s -match 'IMPORTED' -and $null -ne (Find-Key $owner.Fpr) }

        UIHome $homeC
        $bad = Join-Path $ui 'tampered.txt'
        [IO.File]::WriteAllText($bad, "release 1.0`nsneaky change`n")
        Copy-Item -LiteralPath ($rel + '.asc') -Destination ($bad + '.asc')
        ST-UI 'Verify: tampered file = BAD SIGNATURE' @((STK '1'), (STK '1'), $bad, '', $E, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'BAD SIGNATURE' }
        $r = Invoke-GpgCapture @('--batch', '--local-user', $owner.Fpr, '--output', ($rel + '.gpg'), '--detach-sign', $rel)
        ST-UI 'Verify: picking a .gpg signature first pairs it with its file' @((STK '1'), (STK '1'), ($rel + '.gpg'), $E, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'paired it' -and $s -match 'GOOD SIGNATURE' }
        $encUi = Join-Path $ui 'secret.txt'
        [IO.File]::WriteAllText($encUi, "hidden`n")
        $r = Invoke-GpgCapture @('--batch', '--recipient', $owner.Fpr, '--output', ($encUi + '.gpg'), '--encrypt', $encUi)
        ST-UI 'Verify: an encrypted .gpg is NOT paired as a signature' @((STK '1'), (STK '1'), ($encUi + '.gpg'), '', $X, $X, $Q) { Main } {
            param($r, $s) $s -notmatch 'paired it' -and $s -match 'Step 2' }
        ST-UI 'Verify > Check a signed file (.sig next to its file)' @((STK '1'), (STK '2'), ($rel + '.asc'), $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'GOOD SIGNATURE' }

        # file browser (Enter at an empty path prompt) + checksum compare
        $good = (Get-FileHash -LiteralPath $rel -Algorithm SHA256).Hash.ToLower()
        ST-UI 'Verify > Checksum via the file browser: mismatch' (@((STK '1'), (STK '4'), '') + @(STType 'release.txt') + @($E, $E, ('ab' * 32), $E, $X, $Q)) { Main } {
            param($r, $s) $s -match 'MISMATCH' -and $script:LastClip -eq $good }
        ST-UI 'Verify > Checksum: match' @((STK '1'), (STK '4'), $rel, $E, $good.ToUpper(), $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'MATCH  -  the file is identical' }
        ST-UI 'Verify > Checksum: SHA-512 hash detected and re-hashed' @((STK '1'), (STK '4'), $rel, $E, (Get-FileHash -LiteralPath $rel -Algorithm SHA512).Hash, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'looks like a SHA512' -and $s -match 'MATCH  -  the file is identical' }
        $sums = Join-Path $ui 'SHA256SUMS'
        [IO.File]::WriteAllText($sums, "$good  release.txt`n$('cd' * 32) *tampered.txt`n$('ef' * 32)  missing.iso`n")
        ST-UI 'Verify > Checksums file' @((STK '1'), (STK '5'), $sums, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'OK\s+release.txt' -and $s -match 'MISMATCH\s+tampered.txt' -and $s -match '1 FILE\(S\) DO NOT MATCH' -and $s -match '1 listed file' }

        # text messages: encrypt -> decrypt, sign -> verify (terminal passphrase mode)
        ST-UI 'Encrypt > Text message' @((STK '4'), (STK '3'), $E, (STK 'n'), 'hello from the UI test', 'second line', '.', $E, $X, $Q) { Main } {
            param($r, $s) $script:LastClip -like '-----BEGIN PGP MESSAGE-----*' }
        $encLines = @($script:LastClip -split "`r`n")
        ST-UI 'Decrypt > Pasted message (round trip)' (@((STK '5'), (STK '2')) + $encLines + @((STK 'y'), $E, $X, $Q)) { Main } {
            param($r, $s) $s -match 'DECRYPTED' -and $script:LastClip -eq "hello from the UI test`r`nsecond line" }
        $script:S.Pinentry = 'terminal'; Save-Settings     # Main reloads settings on start
        ST-UI 'Sign > Text message (terminal passphrase mode)' @((STK '3'), (STK '2'), 'signed by the UI test', '.', $E, $X, $Q) { Main } {
            param($r, $s) $script:LastClip -like '-----BEGIN PGP SIGNED MESSAGE-----*' }
        $script:S.Pinentry = 'popup'; Save-Settings
        $csLines = @($script:LastClip -split "`r`n")
        ST-UI 'Verify > Pasted signed message' (@((STK '1'), (STK '3')) + $csLines + @($E, $X, $Q)) { Main } {
            param($r, $s) $s -match 'GOOD SIGNATURE' }

        # files: encrypt to a key, decrypt, password encryption needs a popup so is tested above only
        ST-UI 'Encrypt > File for someone (.gpg)' @((STK '4'), (STK '1'), $rel, $E, (STK 'n'), $E, (Join-Path $ui 'release.enc'), $E, $X, $Q) { Main } {
            param($r, $s) (Test-Path -LiteralPath (Join-Path $ui 'release.enc')) -and $s -match 'ENCRYPTED' }
        ST-UI 'Decrypt > File' @((STK '5'), (STK '1'), (Join-Path $ui 'release.enc'), (Join-Path $ui 'release.out.txt'), $E, $X, $Q) { Main } {
            param($r, $s) (Test-Path -LiteralPath (Join-Path $ui 'release.out.txt')) -and
            ([IO.File]::ReadAllText((Join-Path $ui 'release.out.txt')) -eq [IO.File]::ReadAllText($rel)) }
        ST-UI 'Decrypt > File: existing output, overwrite declined' @((STK '5'), (STK '1'), (Join-Path $ui 'release.enc'), (Join-Path $ui 'release.out.txt'), (STK 'n'), $X, $Q) { Main } {
            param($r, $s) $s -match 'already exists' -and $s -notmatch 'DECRYPTED  ->' }

        # certify and delete
        UIHome $homeD
        $why = ST-NewOpenKey $homeD 'UI Receiver' 'receiver@example.invalid'
        ST-Check 'create receiver key in keyring D' (-not $why) $why
        ST-UI 'Keys > Browse (filtered) > Certify' (@((STK '2'), (STK '1')) + @(STType 'UI Owner') + @($E, (STK '3'), 'YES', $E, $X, $X, $X, $Q)) { Main } {
            param($r, $s) $s -match 'KEY CERTIFIED' -and (Find-Key $owner.Fpr).Validity -eq 'f' }
        ST-UI 'Keys > Browse: certified key is labelled certified' @((STK '2'), (STK '1'), $X, $X, $Q) { Main } {
            param($r, $s) $s -match 'UI Owner.*certified' }
        ST-UI 'Verify after certify: trust is full' @((STK '1'), (STK '1'), $rel, '', $E, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'GOOD SIGNATURE' -and $s -match 'certified - you already confirmed' }
        ST-UI 'Keys > Certify: anything but YES does nothing' (@((STK '2'), (STK '1')) + @(STType 'UI Owner') + @($E, (STK '3'), 'yes', $E, $X, $X, $X, $Q)) { Main } {
            param($r, $s) $s -match 'Not certified' }

        UIHome $homeE
        ST-UI 'Keys > Browse > Delete a public key' @((STK '2'), (STK '1'), $E, (STK '8'), (STK 'y'), $E, $E, $X, $Q) { Main } {
            param($r, $s) $s -match 'DELETED' -and $s -match 'KEYRING IS EMPTY' -and $null -eq (Find-Key $owner.Fpr) }
        ST-UI 'Encrypt with an empty keyring says so' @((STK '4'), (STK '1'), $E, $X, $Q) { Main } { param($r, $s) $s -match 'NO KEYS YET' }
        ST-UI 'Sign with no key pair says so' @((STK '3'), (STK '2'), $E, $X, $Q) { Main } { param($r, $s) $s -match 'DO NOT HAVE A KEY PAIR' }
        }   # end of flows that need the owner key

        $script:HomeArgs = @('--homedir', $homeA)
        $left = @(Get-ChildItem -LiteralPath (Join-Path $script:Gp.Root 'usr\local\var\cache\gnupg') -Filter 'gpgtui-*' -ErrorAction SilentlyContinue).Count
        ST-Check 'no temp text files left behind' ($left -eq 0) "found $left"

        Write-Host ''
        Write-Host '  live gpg call (output should appear directly below):' -ForegroundColor DarkGray
        Invoke-GpgLive @('--version')
        ST-Check 'live gpg call' ($script:LastCode -eq 0)
    } catch {
        $script:STFails++
        ST-Log ('ERROR ' + $_.Exception.Message + '   (line ' + $_.InvocationInfo.ScriptLineNumber + ')')
    } finally {
        $script:HomeArgs = @()
        $script:InputQueue = $null; $script:ScreenLog = $null; $script:TestMode = $false
        foreach ($h in $homes) { try { & $script:Gp.GpgConf --homedir $h --kill all 2>$null | Out-Null } catch { } }
        Start-Sleep -Milliseconds 500
        if ($tmp) { try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { ST-Log "note: could not delete $tmp" } }
    }
    $passed = @($script:STLines | Where-Object { $_ -like 'PASS  *' }).Count
    ST-Log ''
    if ($script:STFails -eq 0) { ST-Log ("RESULT: ALL {0} TESTS PASSED" -f $passed) }
    else { ST-Log ("RESULT: {0} FAILED, {1} passed" -f $script:STFails, $passed) }
    # the UI tests redraw the screen, so print the whole report again at the end
    try { Clear-Host } catch { }
    foreach ($l in $script:STLines) { Microsoft.PowerShell.Utility\Write-Host $l }
    if ($script:STFails) {
        Microsoft.PowerShell.Utility\Write-Host ''
        foreach ($l in $script:STLines) { if ($l -like 'FAIL  *' -or $l -like 'ERROR *') { Microsoft.PowerShell.Utility\Write-Host $l } }
    }
    try { $script:STLines | Set-Content -LiteralPath $log -Encoding UTF8; Write-Host "Log saved: $log" -ForegroundColor DarkGray } catch { }
}

# ---------------------------------------------------------------- start
$script:OrigOutEnc = $null
$script:OrigPipeEnc = $OutputEncoding
try { $script:OrigOutEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
$global:OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$script:Bg = 'Black'
try {
    $b = $Host.UI.RawUI.BackgroundColor
    if ([Enum]::IsDefined([ConsoleColor], $b)) { $script:Bg = [string]$b }
} catch { }
try { $Host.UI.RawUI.WindowTitle = 'GPG-TUI' } catch { }

if ($SelfTest) {
    try { Invoke-SelfTest } finally {
        Set-CursorVis $true
        if ($script:OrigOutEnc) { try { [Console]::OutputEncoding = $script:OrigOutEnc } catch { } }
        $global:OutputEncoding = $script:OrigPipeEnc
    }
    return
}

try {
    Main
} finally {
    if ($script:Gp) { Stop-Agent -Quiet }
    Set-CursorVis $true
    try { Clear-Host } catch { }
    if ($script:OrigOutEnc) { try { [Console]::OutputEncoding = $script:OrigOutEnc } catch { } }
    $global:OutputEncoding = $script:OrigPipeEnc
    Write-Host ''
    Write-Host '  GPG-TUI closed. gpg-agent stopped - safe to remove the USB.' -ForegroundColor Green
    Write-Host ''
}
