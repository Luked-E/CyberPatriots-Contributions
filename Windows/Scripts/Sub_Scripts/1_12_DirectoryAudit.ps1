[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$WindowsVersion = "Windows 11"
)
 
$ErrorActionPreference = 'Stop'
$ThisScript = Split-Path -Leaf $PSCommandPath
$BaseDir = Split-Path -Parent $PSScriptRoot
 
# Invoke-Step comes from the module, so the import itself needs a plain try/catch
try {
    if (-not (Get-Command Invoke-Step -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $BaseDir "EngineUtils.psd1") -ArgumentList $WindowsVersion
    }
}
catch {
    Write-Host "[-] Could not load EngineUtils: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
 
# Logs its own error and throws if not elevated
Assert-AdminPrivileges | Out-Null
 
# A 32-bit process is silently redirected from System32 to SysWOW64
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    Write-ErrorLog -Message "Run this audit from 64-bit PowerShell." -ScriptName $ThisScript
    exit 1
}
 
if ($WindowsVersion -notlike "*Windows 11*") {
    Write-WarningLog -Message "Ok_audit lists are meant for Windows 11, but target is '$WindowsVersion'." -ScriptName $ThisScript
}
 
function Invoke-DirectoryAudit {
    param(
        [Parameter(Mandatory = $true)] [object[]]$Targets,
        [Parameter(Mandatory = $true)] [string]$OkDir,
        [Parameter(Mandatory = $true)] [string]$ReportPath
    )
 
    if (-not (Test-Path -LiteralPath $OkDir -PathType Container)) {
        Write-ErrorLog -Message "Ok_audit folder not found: $OkDir. Every item will be reported as unknown." -ScriptName $ThisScript
    }
 
    foreach ($target in $Targets) {
        Invoke-Step -Command "Audit $($target.Path)" -Action {
            if (-not (Test-Path -LiteralPath $target.Path -PathType Container)) {
                throw "Directory not found: $($target.Path)"
            }
 
            # Load the safe list. Section headers and blank lines are ignored.
            $safe = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            $okFile = Join-Path $OkDir $target.OkFile
 
            if (Test-Path -LiteralPath $okFile -PathType Leaf) {
                foreach ($line in Get-Content -LiteralPath $okFile -Encoding UTF8) {
                    if ([string]::IsNullOrWhiteSpace($line) -or $line -match '^=== .+ ===$') { continue }
                    [void]$safe.Add($line.TrimEnd())
                }
                if ($safe.Count -eq 0) {
                    Write-WarningLog -Message "Safe list is empty: $okFile" -ScriptName $ThisScript
                }
            }
            else {
                Write-WarningLog -Message "No safe list for $($target.Path). Expected: $okFile" -ScriptName $ThisScript
            }
 
            # -Force includes hidden and system items
            $listErrors = @()
            $items = Get-ChildItem -LiteralPath $target.Path -Force -Recurse:$target.Recurse `
                -ErrorAction SilentlyContinue -ErrorVariable listErrors
 
            foreach ($problem in $listErrors) {
                Write-WarningLog -Message "Incomplete listing of $($target.Path): $($problem.Exception.Message)" -ScriptName $ThisScript
            }
 
            # Names are relative to the audited folder; folders end with a backslash
            $prefixLength = $target.Path.TrimEnd('\', '/').Length + 1
            $unknown = @(
                foreach ($item in $items) {
                    $name = $item.FullName.Substring($prefixLength)
                    if ($item.PSIsContainer) { $name += '\' }
                    if (-not $safe.Contains($name)) { $name }
                }
            ) | Sort-Object
 
            $count = @($unknown).Count
            if ($count -gt 0) {
                $block = @("=== $($target.Path) ===") + @($unknown) + ""
                Add-Content -LiteralPath $ReportPath -Value $block -Encoding UTF8
                Write-WarningLog -Message "$count unknown item(s) in $($target.Path). See $ReportPath" -ScriptName $ThisScript
            }
        }
    }
}
 
$WinDir = $env:SystemRoot
$Drive = "$($env:SystemDrive)\"
 
# Recurse is on for the Tasks folders because scheduled tasks live in subfolders
$Targets = @(
    @{ Path = $WinDir;                                  OkFile = "Windows.txt";             Recurse = $false }
    @{ Path = (Join-Path $WinDir "System32");           OkFile = "System32.txt";            Recurse = $false }
    @{ Path = (Join-Path $WinDir "SysWOW64");           OkFile = "SysWOW64.txt";            Recurse = $false }
    @{ Path = (Join-Path $Drive "Program Files");       OkFile = "Program Files.txt";       Recurse = $false }
    @{ Path = (Join-Path $Drive "Program Files (x86)"); OkFile = "Program Files (x86).txt"; Recurse = $false }
    @{ Path = (Join-Path $WinDir "Tasks");              OkFile = "Windows_Tasks.txt";       Recurse = $true }
    @{ Path = (Join-Path $WinDir "System32\Tasks");     OkFile = "System32_Tasks.txt";      Recurse = $true }
)
 
$LogDir = Join-Path $BaseDir "Logs"
$ReportPath = Join-Path $LogDir ("DirectoryAudit_{0}.log" -f (Get-Date -Format "yyyy-MM-dd_HHmmss"))
 
Invoke-Step -Command "Ensure Logs folder exists" -Action {
    New-Item -ItemType Directory -Path $LogDir -Force
}
 
Invoke-DirectoryAudit -Targets $Targets -OkDir (Join-Path $BaseDir "Ok_audit") -ReportPath $ReportPath
 
# ===========================================================================
# MEDIA FILE SCAN (C:\Users and all subfolders)
# Report only: nothing is deleted.
# ===========================================================================
function Invoke-MediaScan {
    param(
        [Parameter(Mandatory = $true)] [string]$Root,
        [Parameter(Mandatory = $true)] [string]$IgnoreFile,
        [Parameter(Mandatory = $true)] [string]$ReportPath
    )
 
    $mediaExtensions = @(
        # Audio
        '.mp3', '.wav', '.flac', '.aac', '.m4a', '.ogg', '.opus', '.wma', '.aiff', '.mid', '.midi',
        # Video
        '.mp4', '.mov', '.avi', '.mkv', '.wmv', '.flv', '.webm', '.m4v', '.mpg', '.mpeg', '.3gp', '.vob',
        # Pictures
        '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.tif', '.tiff', '.webp', '.heic', '.svg',
        # Game ROMs, game data and disc images
        '.nes', '.smc', '.sfc', '.gb', '.gbc', '.gba', '.nds', '.3ds', '.n64', '.z64', '.v64',
        '.gcm', '.wbfs', '.iso', '.wad', '.pak', '.swf', '.jar'
    )
    # Possible portable games or installers; flagged only outside AppData to limit noise
    $programExtensions = @('.exe', '.msi')
 
    Invoke-Step -Command "Media scan of $Root" -Action {
        if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
            throw "Directory not found: $Root"
        }
 
        # Ignore list: exact files, folders ending in \, and *\ for "any user"
        $ignore = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        if (Test-Path -LiteralPath $IgnoreFile -PathType Leaf) {
            foreach ($line in Get-Content -LiteralPath $IgnoreFile -Encoding UTF8) {
                if ([string]::IsNullOrWhiteSpace($line) -or $line -match '^=== .+ ===$') { continue }
                [void]$ignore.Add($line.TrimEnd())
            }
        }
        else {
            Write-WarningLog -Message "No media ignore list. Expected: $IgnoreFile" -ScriptName $ThisScript
        }
 
        $isIgnored = {
            param([string]$Name)
            if ($ignore.Contains($Name)) { return $true }
            $slash = $Name.IndexOf('\')
            return ($slash -ge 0 -and $ignore.Contains('*' + $Name.Substring($slash)))
        }
 
        $prefixLength = $Root.TrimEnd('\').Length + 1
        $found = New-Object 'System.Collections.Generic.List[string]'
        $pending = New-Object 'System.Collections.Generic.Stack[string]'
        $pending.Push($Root)
 
        while ($pending.Count -gt 0) {
            $folder = $pending.Pop()
            $listErrors = @()
            $items = Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue -ErrorVariable listErrors
 
            foreach ($problem in $listErrors) {
                Write-WarningLog -Message "Could not scan ${folder}: $($problem.Exception.Message)" -ScriptName $ThisScript
            }
 
            foreach ($item in $items) {
                $name = $item.FullName.Substring($prefixLength)
 
                if ($item.PSIsContainer) {
                    # Skip Windows' built-in links ('All Users', 'My Music', etc.): hidden + system
                    # reparse points. OneDrive folders are not hidden + system, so they are scanned.
                    $linkFlags = [IO.FileAttributes]'ReparsePoint, Hidden, System'
                    if (($item.Attributes -band $linkFlags) -eq $linkFlags) { continue }
                    # Skip any other junctions/symlinks to avoid loops
                    if ($item.LinkType -in 'Junction', 'SymbolicLink') { continue }
                    if (-not (& $isIgnored "$name\")) { $pending.Push($item.FullName) }
                    continue
                }
 
                $isMatch = ($item.Extension -in $mediaExtensions) -or
                    ($item.Extension -in $programExtensions -and $name -notmatch '(^|\\)AppData\\')
 
                if ($isMatch -and -not (& $isIgnored $name)) { $found.Add($name) }
            }
        }
 
        if ($found.Count -gt 0) {
            $block = @("=== $Root ===") + @($found | Sort-Object) + ""
            Add-Content -LiteralPath $ReportPath -Value $block -Encoding UTF8
            Write-WarningLog -Message "$($found.Count) media/game file(s) in $Root. See $ReportPath" -ScriptName $ThisScript
        }
    }
}
 
Invoke-MediaScan -Root (Join-Path $Drive "Users") `
    -IgnoreFile (Join-Path $BaseDir "Ok_audit\Users.txt") `
    -ReportPath $ReportPath
 