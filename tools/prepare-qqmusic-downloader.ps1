# §6.5：准备 Windows x64 下载器及私有运行库。只返回可打包目录的绝对路径。
param([Parameter(Mandatory)][string]$BuildDir)

$ErrorActionPreference = 'Stop'
$assets = Join-Path (Split-Path -Parent $PSScriptRoot) 'app/windows/qqmusic_downloader'
$requirements = Join-Path $assets 'requirements.txt'
$entry = Join-Path $assets 'run_downloader.py'
$root = [IO.Path]::GetFullPath($BuildDir)
$null = New-Item -ItemType Directory -Path $root -Force
$revision = (Get-FileHash -LiteralPath @($PSCommandPath, $requirements, $entry)).Hash -join ''
$key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
    [Text.Encoding]::UTF8.GetBytes($revision))).Substring(0, 16)
$ready = Join-Path $root "bundle-$key.ready"
if (Test-Path -LiteralPath $ready -PathType Leaf) {
    $stageName = (Get-Content -LiteralPath $ready -Raw).Trim()
    if ($stageName -match '^stage-[0-9a-f]{32}$') {
        $cached = Join-Path $root "$stageName/payload"
        if (Test-Path -LiteralPath (Join-Path $cached 'run_downloader.py') -PathType Leaf) {
            return $cached
        }
    }
}

function Get-Archive([string]$Name, [string]$Url, [string]$Sha256) {
    $target = Join-Path $root $Name
    if ((Test-Path -LiteralPath $target -PathType Leaf) -and
        (Get-FileHash -LiteralPath $target).Hash -eq $Sha256) {
        return $target
    }
    $pending = Join-Path $root ([Guid]::NewGuid().ToString('N') + '.zip')
    try {
        Invoke-WebRequest -Uri $Url -OutFile $pending -TimeoutSec 90
        if ((Get-FileHash -LiteralPath $pending).Hash -ne $Sha256) {
            throw "下载器依赖校验失败：$Name"
        }
        [IO.File]::Move($pending, $target, $true)
    } finally {
        [IO.File]::Delete($pending)
    }
    return $target
}

# Upstream 2cfd582 needs two fixes before it works on Chinese Windows (design.md 6.5).
# Each anchor must match exactly once: a new upstream revision that moves this code fails
# the build here instead of shipping the old behaviour unnoticed.
function Set-SourcePatch([string]$Path, [string]$Anchor, [string]$Replacement) {
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    # Keep whichever line ending the file already uses.
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $Anchor = $Anchor.Replace("`n", $newline)
    $Replacement = $Replacement.Replace("`n", $newline)
    $count = ([regex]::Matches($text, [regex]::Escape($Anchor))).Count
    if ($count -ne 1) { throw "Source patch anchor matched $count times in $Path (expected 1)." }
    [IO.File]::WriteAllText($Path, $text.Replace($Anchor, $Replacement), (New-Object Text.UTF8Encoding($false)))
}

$python = Get-Archive 'python-3.13.17-embed-amd64.zip' `
    'https://www.python.org/ftp/python/3.13.17/python-3.13.17-embed-amd64.zip' `
    '9e35319bffedab8b36ad44d8f377cb4f1733bcec257a0b6d04d94f01486ddb38'
$node = Get-Archive 'node-v24.12.0-win-x64.zip' `
    'https://nodejs.org/dist/v24.12.0/node-v24.12.0-win-x64.zip' `
    '9c125f61ae947b52e779095830f9cac267846a043ef7192183c84016aaad2812'
$source = Get-Archive 'qqmusicdownloader-2cfd582.zip' `
    'https://codeload.github.com/yuqie6/qqmusicdownloader/zip/2cfd582fd19271f6bd89f690bad1d482aca6148e' `
    '2eae337d02c336c62b1845e8134520c8569cc406c16e0878063caa0126b60b83'

$work = Join-Path $root ('stage-' + [Guid]::NewGuid().ToString('N'))
$payload = Join-Path $work 'payload'
$null = New-Item -ItemType Directory -Path $payload -Force
$completed = $false
try {
    Expand-Archive -LiteralPath $python -DestinationPath $payload
    $packages = Join-Path $payload 'site-packages'
    Set-Content -LiteralPath (Join-Path $payload 'python313._pth') -Encoding ascii `
        -Value 'python313.zip', '.', 'site-packages'
    $pythonExe = Join-Path $payload 'python.exe'
    & uv --no-config --no-python-downloads --cache-dir (Join-Path $root 'uv-cache') `
        pip install --python $pythonExe --target $packages --only-binary ':all:' `
        --no-deps --index-url 'https://pypi.org/simple' -r $requirements | Out-Host
    if ($LASTEXITCODE -ne 0) { throw '无法准备下载器的 Python 运行依赖。' }

    $nodeRoot = 'node-v24.12.0-win-x64'
    & tar.exe -xf $node -C $work "$nodeRoot/node.exe" "$nodeRoot/LICENSE"
    if ($LASTEXITCODE -ne 0) { throw '无法解包 Node.js。' }
    Copy-Item -LiteralPath (Join-Path $work "$nodeRoot/node.exe") -Destination $payload
    Copy-Item -LiteralPath (Join-Path $work "$nodeRoot/LICENSE") `
        -Destination (Join-Path $payload 'Node-LICENSE.txt')
    $sourceRoot = 'qqmusicdownloader-2cfd582fd19271f6bd89f690bad1d482aca6148e'
    # 这里不用 tar.exe：上游仓库里有两个中文名的文件（.claude/plan/ 下的），bsdtar 在
    # en-US 系统（代码页 1252）上转不了这两个名字，报 "Archive entry has empty or
    # unreadable filename" 并返回 1——哪怕只要 src/ 下那一份；zh-CN（936）上碰巧能过，
    # 2026-12-07 CI 第一次跑就红在这。Expand-Archive 走 .NET，不看代码页；包还不到 0.5 MB。
    $sourceDir = Join-Path $work 'source'
    Expand-Archive -LiteralPath $source -DestinationPath $sourceDir
    Copy-Item -LiteralPath (Join-Path $sourceDir "$sourceRoot/src/qqmusicdownloader") `
        -Destination $packages -Recurse
    # Node speaks UTF-8 on its pipes. text=True alone uses the ANSI code page (GBK on a
    # Chinese Windows): Chinese search terms reach Node as mojibake, and every reply that
    # carries decoded Chinese text (cookie check, search results) dies with UnicodeDecodeError.
    $pipeAnchor = "                text=True,`n                cwd=workspace,"
    $pipePatched = "                text=True,`n                encoding=`"utf-8`",`n                cwd=workspace,"
    Set-SourcePatch (Join-Path $packages 'qqmusicdownloader/infrastructure/crypto/bridge.py') `
        $pipeAnchor $pipePatched
    # Quality 2 is labelled "MP3 (320kbps)" but upstream asks for the M500 file, which is 128kbps.
    Set-SourcePatch (Join-Path $packages 'qqmusicdownloader/infrastructure/qq_music_api.py') `
        'filename = f"M500{file_mid}.mp3"' 'filename = f"M800{file_mid}.mp3"'
    Copy-Item -LiteralPath (Join-Path $sourceDir "$sourceRoot/LICENSE") `
        -Destination (Join-Path $payload 'QQMusicDownloader-LICENSE.txt')
    Copy-Item -LiteralPath $entry -Destination $payload

    & $pythonExe -I -B (Join-Path $payload 'run_downloader.py') --self-test | Out-Host
    if ($LASTEXITCODE -ne 0) { throw '随包下载器自检失败。' }
    # Windows 可能仍持有刚运行过的 exe 句柄。发布路径标记，不改名运行库目录。
    $marker = Join-Path $work 'ready'
    Set-Content -LiteralPath $marker -Value (Split-Path -Leaf $work)
    [IO.File]::Move($marker, $ready, $true)
    $completed = $true
} finally {
    if (!$completed) {
        $resolved = (Resolve-Path -LiteralPath $work).Path
        if ($resolved -eq $work -and $resolved.StartsWith(
                $root.TrimEnd('\') + '\stage-', [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
# Every change to the entry script keys a new stage (about 200 MB each). The older stages are not
# used by anything any more: the delivery directory holds its own copy. Remove them and their markers.
$current = Split-Path -Leaf $work
foreach ($markerFile in @(Get-ChildItem -LiteralPath $root -File -Filter 'bundle-*.ready')) {
    $stageName = (Get-Content -LiteralPath $markerFile.FullName -Raw).Trim()
    if ($markerFile.FullName -eq $ready -or $stageName -eq $current -or
        $stageName -notmatch '^stage-[0-9a-f]{32}$') { continue }
    $old = Join-Path $root $stageName
    if (Test-Path -LiteralPath $old -PathType Container) {
        try { Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction Stop }
        catch { Write-Warning "Old downloader stage left in place: $stageName ($($_.Exception.Message))"; continue }
    }
    Remove-Item -LiteralPath $markerFile.FullName -Force
}
# Stages that lost their marker earlier (interrupted cleanup) would never be reused.
foreach ($stale in @(Get-ChildItem -LiteralPath $root -Directory -Filter 'stage-*')) {
    if ($stale.Name -ne $current) {
        try { Remove-Item -LiteralPath $stale.FullName -Recurse -Force -ErrorAction Stop }
        catch { Write-Warning "Old downloader stage left in place: $($stale.Name)" }
    }
}
return $payload
