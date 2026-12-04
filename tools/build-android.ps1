# 本机 Android Release 构建。按设备架构生成 APK，汇总到 G:\YinXia\Android。
# 用法：pwsh -File tools/build-android.ps1 [-NoPub]
[CmdletBinding()]
param([switch]$NoPub)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$output = 'G:\YinXia\Android'
$apkNames = 'app-arm64-v8a-release.apk', 'app-armeabi-v7a-release.apk', 'app-x86_64-release.apk'
$buildArgs = @('build', 'apk', '--release', '--split-per-abi')
# 构建期密钥（百度网盘 AppKey 等，design.md §19.2 #25）：本机有
# app/dart_defines.local.json（已 gitignore）就带上，没有就不传。
$defines = Join-Path $repo 'app/dart_defines.local.json'
if (Test-Path -LiteralPath $defines) { $buildArgs += "--dart-define-from-file=$defines" }
if ($NoPub) { $buildArgs += '--no-pub' }

Push-Location -LiteralPath (Join-Path $repo 'app')
try {
    & flutter @buildArgs
    if ($LASTEXITCODE -ne 0) { throw 'Android Release 构建失败。' }

    $apks = foreach ($name in $apkNames) {
        Get-Item -LiteralPath "build/app/outputs/flutter-apk/$name"
    }
    [IO.Directory]::CreateDirectory($output) | Out-Null
    foreach ($apk in $apks) {
        Copy-Item -LiteralPath $apk.FullName -Destination (Join-Path $output $apk.Name)
    }
    Write-Output "Android APK 已更新：$output"
} finally {
    Pop-Location
}
