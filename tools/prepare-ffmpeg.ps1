# 准备随包 Windows x64 FFmpeg（ffmpeg.exe + ffprobe.exe）。返回包含两个可执行文件的目录路径。
# 用法：pwsh -File tools/prepare-ffmpeg.ps1 -BuildDir <缓存目录>
param([Parameter(Mandatory)][string]$BuildDir)

$ErrorActionPreference = 'Stop'

$version = '9.1'
$archiveName = "ffmpeg-$version-essentials_build.zip"
$url = "https://github.com/GyanD/codexffmpeg/releases/download/$version/$archiveName"
$sha256 = 'B9BBBB3ACECE000CBEEC994F856649354E52C773807841E78908374B24D658FD'

$root = [IO.Path]::GetFullPath($BuildDir)
$null = New-Item -ItemType Directory -Path $root -Force
$payload = Join-Path $root "payload-$version"
$ready = Join-Path $payload '.ready'

if ((Test-Path -LiteralPath $ready -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $payload 'ffmpeg.exe') -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $payload 'ffprobe.exe') -PathType Leaf)) {
    return $payload
}

$zipPath = Join-Path $root $archiveName
$needDownload = $true
if (Test-Path -LiteralPath $zipPath -PathType Leaf) {
    if ((Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash -ieq $sha256) {
        $needDownload = $false
    } else {
        Remove-Item -LiteralPath $zipPath -Force
    }
}

if ($needDownload) {
    $pending = Join-Path $root ([Guid]::NewGuid().ToString('N') + '.zip')
    try {
        Write-Host "正在下载 FFmpeg $version（约 114 MB）..."
        Invoke-WebRequest -Uri $url -OutFile $pending -TimeoutSec 300
        $actual = (Get-FileHash -LiteralPath $pending -Algorithm SHA256).Hash
        if ($actual -ine $sha256) {
            throw "FFmpeg 压缩包 SHA-256 校验失败：期望 $sha256，实际 $actual"
        }
        [IO.File]::Move($pending, $zipPath, $true)
    } finally {
        if (Test-Path -LiteralPath $pending) {
            Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue
        }
    }
}

$stage = Join-Path $root ('stage-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $stage -Force
try {
    & tar -xf $zipPath -C $stage
    if ($LASTEXITCODE -ne 0) {
        Expand-Archive -LiteralPath $zipPath -DestinationPath $stage -Force
    }
    $ffmpeg = Get-ChildItem -LiteralPath $stage -Filter 'ffmpeg.exe' -File -Recurse | Select-Object -First 1
    $ffprobe = Get-ChildItem -LiteralPath $stage -Filter 'ffprobe.exe' -File -Recurse | Select-Object -First 1
    if (-not $ffmpeg -or -not $ffprobe) {
        throw "压缩包中未找到 ffmpeg.exe 或 ffprobe.exe：$zipPath"
    }
    if (Test-Path -LiteralPath $payload) {
        Remove-Item -LiteralPath $payload -Recurse -Force
    }
    $null = New-Item -ItemType Directory -Path $payload -Force
    Copy-Item -LiteralPath $ffmpeg.FullName -Destination (Join-Path $payload 'ffmpeg.exe') -Force
    Copy-Item -LiteralPath $ffprobe.FullName -Destination (Join-Path $payload 'ffprobe.exe') -Force
    Set-Content -LiteralPath $ready -Value $sha256 -Encoding ascii
    return $payload
} finally {
    if (Test-Path -LiteralPath $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
