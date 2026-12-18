# 本机 Windows Release 构建。中间产物和可运行文件都放在 G:\YinXia\PC 下。
# 用法：pwsh -File tools/build-windows.ps1 [-FlutterSdk <目录>] [-NoPub] [-SkipWeb] [-SkipFfmpeg]
#   -SkipWeb：不编网页端（省一分钟）；这时交付目录里的 web\ 保持上一次的样子。
#   -SkipFfmpeg：不准备随包 ffmpeg.exe / ffprobe.exe。
[CmdletBinding()]
param([string]$FlutterSdk, [switch]$NoPub, [switch]$SkipWeb, [switch]$SkipFfmpeg)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$app = Join-Path $repo 'app'
$outputRoot = 'G:\YinXia'
$portable = Join-Path $outputRoot 'PC'
$appExe = Join-Path $portable 'yinxia.exe'
$compileRoot = Join-Path $portable '.flutter-build'
$relativeBuild = [IO.Path]::GetRelativePath($app, $compileRoot)
$projectBuild = Join-Path $app 'build'
$previousBuild = Join-Path $compileRoot 'previous-project-build'
if ($FlutterSdk) { $FlutterSdk = (Resolve-Path -LiteralPath $FlutterSdk).Path }
$envNames = 'APPDATA', 'LOCALAPPDATA', 'TEMP', 'TMP', 'FLUTTER_ROOT', 'YINXIA_QQMUSIC_BUNDLE_DIR'
$previousEnv = @{}
foreach ($name in $envNames) {
    $previousEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

Push-Location -LiteralPath $app
$redirectedBuild = $false
$savedBuild = $false
try {
    # Flutter 在 Windows 下从 APPDATA 读构建路径。独立配置只作用于本次构建。
    $env:APPDATA = Join-Path $compileRoot 'roaming'
    $env:LOCALAPPDATA = Join-Path $compileRoot 'local'
    $env:TEMP = Join-Path $compileRoot 'tmp'
    $env:TMP = $env:TEMP
    foreach ($path in $env:APPDATA, $env:LOCALAPPDATA, $env:TEMP) {
        [IO.Directory]::CreateDirectory($path) | Out-Null
    }
    if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'X64') {
        $env:YINXIA_QQMUSIC_BUNDLE_DIR = & (Join-Path $PSScriptRoot 'prepare-qqmusic-downloader.ps1') `
            -BuildDir (Join-Path $compileRoot 'qqmusic-downloads')
    }

    $flutter = if ($FlutterSdk) { Join-Path $FlutterSdk 'bin/flutter.bat' } else {
        (Get-Command flutter -CommandType Application).Source
    }
    $flutterArgs = @()
    if ($FlutterSdk -and $NoPub) {
        # 受限会话可用已准备好的 SDK 缓存直接运行 Flutter 工具。
        $env:FLUTTER_ROOT = $FlutterSdk
        $flutter = Join-Path $env:FLUTTER_ROOT 'bin/cache/dart-sdk/bin/dart.exe'
        $flutterArgs = @((Join-Path $env:FLUTTER_ROOT 'bin/cache/flutter_tools.snapshot'), '--no-version-check')
    }

    & $flutter @flutterArgs config "--build-dir=$relativeBuild"
    if ($LASTEXITCODE -ne 0) { throw 'Flutter 构建路径设置失败。' }

    # Windows 的 Flutter assemble 固定输出到 app/build。构建期间把这个入口
    # 接到同一目录，结束后恢复，让测试和 Android 使用原有目录。
    if (Test-Path -LiteralPath $previousBuild) {
        throw "上一次构建还有待恢复的目录：$previousBuild"
    }
    $originalBuild = Get-Item -LiteralPath $projectBuild -Force -ErrorAction SilentlyContinue
    if ($originalBuild) {
        foreach ($path in $app, $outputRoot, $portable, $compileRoot) {
            if ((Get-Item -LiteralPath $path -Force).LinkType) {
                throw "构建目录的父级不能是链接：$path"
            }
        }
        [IO.Directory]::Move($projectBuild, $previousBuild)
        $savedBuild = $true
    }
    New-Item -ItemType Junction -Path $projectBuild -Target $compileRoot | Out-Null
    $redirectedBuild = $true

    $buildArgs = @('build', 'windows', '--release')
    # 构建期密钥（百度网盘 AppKey 等，design.md §19.2 #25）：本机有
    # app/dart_defines.local.json（已 gitignore）就带上，没有就不传——
    # 那种构建里「连接百度网盘」显示「此构建未配置」。
    $defines = Join-Path $app 'dart_defines.local.json'
    if (Test-Path -LiteralPath $defines) { $buildArgs += "--dart-define-from-file=$defines" }
    if ($NoPub) { $buildArgs += '--no-pub' }
    & $flutter @flutterArgs @buildArgs
    if ($LASTEXITCODE -ne 0) { throw 'Windows Release 构建失败。' }

    # 网页端的文件（design.md §23.5）：放在 yinxia.exe 旁边的 web\ 里，App 里的
    # 「网页访问」从这个目录发。--wasm 出两份产物（WASM，外加给 Chrome / Edge
    # 之外的浏览器用的 dart2js 版本），不需要另装 Emscripten。--no-web-resources-cdn：
    # 渲染器随产物一起出，没有外网的局域网里也打得开。
    if (!$SkipWeb) {
        & $flutter @flutterArgs build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn
        if ($LASTEXITCODE -ne 0) { throw '网页端构建失败。' }
    }

    $arch = switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
        'X64' { 'x64' }
        'Arm64' { 'arm64' }
        default { throw '未知的 Windows 架构。' }
    }
    $release = Join-Path $compileRoot "windows/$arch/runner/Release"
    if (!(Test-Path -LiteralPath (Join-Path $release 'yinxia.exe') -PathType Leaf)) {
        throw "没有在指定目录找到构建产物：$release"
    }

    # 仅关闭交付目录的实例，先让播放器正常收尾。
    foreach ($instance in (Get-Process -Name yinxia -ErrorAction SilentlyContinue)) {
        if ($instance.Path -ine $appExe) { continue }
        $null = $instance.CloseMainWindow()
        if (!$instance.WaitForExit(3000)) {
            Stop-Process -InputObject $instance -Force
            if (!$instance.WaitForExit(5000)) { throw '音匣退出超时。' }
        }
    }

    robocopy $release $portable /E /XJ /R:0 /W:0 /NFL /NDL /NJH /NJS /NP
    if ($LASTEXITCODE -ge 8) { throw "更新便携版失败，robocopy 退出码 $LASTEXITCODE。" }
    foreach ($file in Get-ChildItem -LiteralPath $release -File -Recurse) {
        $destination = Join-Path $portable ([IO.Path]::GetRelativePath($release, $file.FullName))
        if ((Get-FileHash -LiteralPath $file.FullName).Hash -ne (Get-FileHash -LiteralPath $destination).Hash) {
            throw "便携版校验失败：$destination"
        }
    }
    Write-Output "Windows 便携版已更新：$appExe"
    if (!$SkipFfmpeg -and [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'X64') {
        $ffmpegDir = & (Join-Path $PSScriptRoot 'prepare-ffmpeg.ps1') `
            -BuildDir (Join-Path $compileRoot 'ffmpeg-bundle')
        foreach ($bin in 'ffmpeg.exe', 'ffprobe.exe') {
            Copy-Item -LiteralPath (Join-Path $ffmpegDir $bin) -Destination (Join-Path $portable $bin) -Force
        }
        Write-Output "随包 FFmpeg 已更新：$(Join-Path $portable 'ffmpeg.exe')"
    }
    if (!$SkipWeb) {
        # 只往里加、不删旧的（和上面一样用 /E）：网页产物换成新版之后，多出来的
        # 旧文件没人引用，占一点地方而已。
        $webSource = Join-Path $compileRoot 'web'
        if (!(Test-Path -LiteralPath (Join-Path $webSource 'index.html') -PathType Leaf)) {
            throw "网页端产物里没有 index.html：$webSource"
        }
        $webTarget = Join-Path $portable 'web'
        robocopy $webSource $webTarget /E /XJ /R:0 /W:0 /NFL /NDL /NJH /NJS /NP
        if ($LASTEXITCODE -ge 8) { throw "更新网页端文件失败，robocopy 退出码 $LASTEXITCODE。" }
        Write-Output "网页端文件已更新：$webTarget"
    }
    $global:LASTEXITCODE = 0
} finally {
    try {
        if ($redirectedBuild) {
            $link = Get-Item -LiteralPath $projectBuild -Force
            if ($link.LinkType -ne 'Junction' -or $link.Target -ine $compileRoot) {
                throw "构建链接指向发生变化，原目录保留在：$previousBuild"
            }
            [IO.Directory]::Delete($projectBuild)
        }
        if ($savedBuild) { [IO.Directory]::Move($previousBuild, $projectBuild) }
    } finally {
        foreach ($name in $envNames) {
            [Environment]::SetEnvironmentVariable($name, $previousEnv[$name], 'Process')
        }
        Pop-Location
    }
}
