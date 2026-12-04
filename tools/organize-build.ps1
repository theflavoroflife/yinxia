# 收拢 Windows 构建目录。保留原入口以兼容 CMake 缓存、Flutter 和 IDE。
# 用法：pwsh -File tools/organize-build.ps1 [-Local]
[CmdletBinding()]
param([switch]$Local)

$ErrorActionPreference = 'Stop'
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$external = 'G:\YinXia'
$localBuild = Join-Path $repo 'build'

function Test-ReparsePoint($Item) {
    return ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
}

function Assert-Below([string]$Path, [string]$Root) {
    $absolute = [IO.Path]::GetFullPath($Path)
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    if (!$absolute.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "目录不在预期范围内：$absolute"
    }
}

function New-BuildDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (!$item) {
        $item = New-Item -ItemType Directory -Path $Path
    }
    if (!$item.PSIsContainer -or (Test-ReparsePoint $item)) {
        throw "构建存储目录须为普通目录：$Path"
    }
    if ($item.FullName -ne [IO.Path]::GetFullPath($Path)) {
        throw "构建存储目录定位不一致：$Path"
    }
}

function Move-BuildDirectory([string]$Source, [string]$Destination, [string]$Storage) {
    Assert-Below $Source $repo
    Assert-Below $Destination $Storage
    # 检查源目录的父级，避免重解析点把移动引向其他工作区。
    $parent = Get-Item -LiteralPath (Split-Path -Parent $Source)
    while ($parent.FullName -ne $repo) {
        if (Test-ReparsePoint $parent) { throw "源码侧父目录为链接：$($parent.FullName)" }
        $parent = $parent.Parent
    }
    $item = Get-Item -LiteralPath $Source -Force -ErrorAction SilentlyContinue
    if ($item -and (Test-ReparsePoint $item)) {
        $target = $item.ResolveLinkTarget($true)
        if ($item.LinkType -ne 'Junction' -or !$target -or $target.FullName -ne $Destination) {
            throw "已有链接指向其他位置，请保留并检查：$Source"
        }
        return
    }
    if ($item) {
        if (!$item.PSIsContainer -or $item.FullName -ne $Source) {
            throw "源路径须为普通目录：$Source"
        }
        if (Test-Path -LiteralPath $Destination) {
            throw "两处都已有内容，请先核对：$Source 和 $Destination"
        }
        [IO.Directory]::Move($Source, $Destination)
        try {
            $null = New-Item -ItemType Junction -Path $Source -Target $Destination
        } catch {
            if (!(Get-Item -LiteralPath $Source -Force -ErrorAction SilentlyContinue)) {
                [IO.Directory]::Move($Destination, $Source)
            }
            throw
        }
    } else {
        New-BuildDirectory $Destination
        $null = New-Item -ItemType Junction -Path $Source -Target $Destination
    }
    Write-Output "$Source -> $Destination"
}

if (!$Local -and (Test-Path -LiteralPath $external -PathType Container)) {
    New-BuildDirectory $external
    $storage = Join-Path $external 'EvolMusic-build'
    Assert-Below $storage $external
    if (!(Get-Item -LiteralPath $storage -Force -ErrorAction SilentlyContinue)) {
        Move-BuildDirectory $localBuild $storage $external
    } else {
        New-BuildDirectory $storage
        Move-BuildDirectory $localBuild $storage $external
    }
} else {
    $existingBuild = Get-Item -LiteralPath $localBuild -Force -ErrorAction SilentlyContinue
    if ($existingBuild -and (Test-ReparsePoint $existingBuild)) {
        throw "build 已指向外部存储，请直接使用原布局：$($existingBuild.Target)"
    }
    New-BuildDirectory $localBuild
    $storage = $localBuild
}

$generated = Join-Path $storage 'generated'
New-BuildDirectory $generated
$directories = [ordered]@{
    'build-release' = 'core-release'
    'build-nocurl' = 'core-nocurl'
    'build-notaglib' = 'core-notaglib'
    'app\build' = 'flutter'
    'app\.dart_tool' = 'dart-tool'
    'app\android\.gradle' = 'android-gradle'
    'app\android\app\.cxx' = 'android-native'
    'app\windows\flutter\ephemeral' = 'windows-flutter'
    '.tooling' = 'local-tooling'
}
foreach ($entry in $directories.GetEnumerator()) {
    $source = Join-Path $repo $entry.Key
    $destination = Join-Path $generated $entry.Value
    # 同盘移动整个 build 后，已经整理过的 junction 仍指向 build\generated。
    # 这个原路径由 build 的新 junction 提供，原有缓存与链接都能继续使用。
    if ($storage -ne $localBuild) {
        $link = Get-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
        $oldDestination = Join-Path (Join-Path $localBuild 'generated') $entry.Value
        if ($link -and $link.LinkType -eq 'Junction' -and $link.Target -eq $oldDestination) {
            continue
        }
    }
    Move-BuildDirectory $source $destination $generated
}
Write-Output "构建文件存放在 $storage"
