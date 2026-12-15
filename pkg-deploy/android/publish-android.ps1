<#
.SYNOPSIS
    发布 ThinkBuddy Android 安装包到静态更新目录（Windows 入口）。
.DESCRIPTION
    只是 publish-android.sh 的一层壳：找到 Git for Windows 的 bash、把 Windows
    路径转成 /d/... 形式，再把参数以环境变量传进去。真正的逻辑都在 .sh 里。
    本地依赖只有 Git for Windows 自带的 bash / ssh / scp / sha256sum；
    release.json 在 ctl1 上用 jq 生成，本机不需要装 jq。
.EXAMPLE
    # BUILD 不用传：.sh 会从 APK 里读 versionCode（1.0.0+1 读出来是 2001）
    .\publish-android.ps1 -Version 1.4.0 `
        -Apk D:\download\android-release\thinkbuddy.apk `
        -NotesFile D:\download\android-release\notes.json `
        -Server 10.8.65.1 -SshUser ht
.EXAMPLE
    # 只做上线自检，不上传。不带 -Version 时只验固定别名和 release.json
    .\publish-android.ps1 -Check -Server 10.8.65.1 -SshUser ht
#>
[CmdletBinding()]
param(
    [string]$Apk = 'build\app\outputs\flutter-apk\app-arm64-v8a-release.apk',
    [Parameter(Mandatory = $false)]
    [string]$Version = $env:APP_VERSION,
    [string]$Build = $env:APP_BUILD,
    [string]$BaseUrl = $(if ($env:BASE_URL) { $env:BASE_URL } else { 'https://thinkbuddy.hanyoai.com/update' }),
    [string]$NotesFile = $env:NOTES_FILE,
    [string]$Server = $env:DEPLOY_HOST,
    [string]$SshUser = $env:DEPLOY_USER,
    [ValidateRange(1, 65535)]
    [int]$Port = $(if ($env:DEPLOY_PORT) { [int]$env:DEPLOY_PORT } else { 22 }),
    [string]$IdentityFile = $env:DEPLOY_SSH_KEY,
    [string]$KnownHostsFile = $env:DEPLOY_KNOWN_HOSTS,
    [string]$Namespace = $(if ($env:K8S_NAMESPACE) { $env:K8S_NAMESPACE } else { 'thinkbuddy' }),
    [string]$Selector = $(if ($env:K8S_SELECTOR) { $env:K8S_SELECTOR } else { 'app=geekai' }),
    [string]$Container = $(if ($env:K8S_CONTAINER) { $env:K8S_CONTAINER } else { 'geekai-api' }),
    [string]$Pod = $env:K8S_POD,
    [string]$TargetDir = $(if ($env:POD_UPDATE_DIR) { $env:POD_UPDATE_DIR } else { '/var/www/app/static/update' }),
    [switch]$Check,
    [switch]$SkipVerify
)

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'publish-android.sh'
if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
    throw "找不到同目录下的 publish-android.sh: $scriptPath"
}

# ---------------------------- 找 Git bash ----------------------------
# Windows 自带的 bash.exe 可能会拉起 WSL，这里必须用 Git for Windows 的。
$gitCommand = Get-Command git.exe -ErrorAction SilentlyContinue
$bashCandidates = @(
    "${env:ProgramFiles}/Git/bin/bash.exe",
    "${env:LOCALAPPDATA}/Programs/Git/bin/bash.exe"
)
if ($gitCommand) {
    $gitRoot = Split-Path (Split-Path $gitCommand.Source -Parent) -Parent
    $bashCandidates = @((Join-Path $gitRoot 'bin/bash.exe')) + $bashCandidates
}
$bashExe = $bashCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if (-not $bashExe) {
    throw '需要 Git for Windows 提供 Bash、SSH、SCP 和 sha256sum。'
}

$gitUsrBin = Join-Path (Split-Path (Split-Path $bashExe -Parent) -Parent) 'usr/bin'
$cygpathExe = Join-Path $gitUsrBin 'cygpath.exe'

function ConvertTo-BashPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $resolved = (Resolve-Path -LiteralPath $Path).ProviderPath
    $converted = & $cygpathExe -u -- $resolved
    if ($LASTEXITCODE -ne 0) { throw "路径转换失败: $resolved" }
    return $converted
}

# ---------------------------- 校验必填项 ----------------------------
if (-not $Check) {
    if (-not $Version) { throw '缺少 -Version（如 1.4.0），或设置 APP_VERSION。' }
    # -Build 不再必填：.sh 会从 APK 里读真实 versionCode（Flutter 把它算成 2000+N，
    # 按 pubspec 手填必然对不上）。只有本机找不到 aapt2 时才需要显式传。
    if (-not $Server -or -not $SshUser) {
        throw '缺少 -Server / -SshUser，或设置 DEPLOY_HOST / DEPLOY_USER。'
    }
    if (-not (Test-Path -LiteralPath $Apk -PathType Leaf)) {
        throw "APK 不存在: $Apk（先跑 flutter build apk --release --split-per-abi）"
    }
}
if (-not (Get-Command $bashExe -ErrorAction SilentlyContinue)) { throw "bash 不可执行: $bashExe" }
# jq 只在 ctl1 上用，本地不需要（Git for Windows 默认不装 jq）。

# ---------------------------- 转路径 ----------------------------
$bashScript = ConvertTo-BashPath $scriptPath
$bashApk = ''
$bashNotes = ''
$bashKey = ''
$bashKnownHosts = ''
if (-not $Check) {
    $bashApk = ConvertTo-BashPath $Apk
    if ($NotesFile) { $bashNotes = ConvertTo-BashPath $NotesFile }
}
if ($IdentityFile) { $bashKey = ConvertTo-BashPath $IdentityFile }
if ($KnownHostsFile) { $bashKnownHosts = ConvertTo-BashPath $KnownHostsFile }

# ---------------------------- 传参执行 ----------------------------
$passEnv = [ordered]@{
    VERSION          = $Version
    BUILD            = $Build
    BASE_URL         = $BaseUrl
    DEPLOY_HOST      = $Server
    DEPLOY_USER      = $SshUser
    DEPLOY_PORT      = [string]$Port
    DEPLOY_SSH_KEY   = $bashKey
    DEPLOY_KNOWN_HOSTS = $bashKnownHosts
    K8S_NAMESPACE    = $Namespace
    K8S_SELECTOR     = $Selector
    K8S_CONTAINER    = $Container
    K8S_POD          = $Pod
    POD_UPDATE_DIR   = $TargetDir
    NOTES_FILE       = $bashNotes
    SKIP_VERIFY      = $(if ($SkipVerify) { '1' } else { '' })
}
$savedEnv = @{}
try {
    foreach ($name in $passEnv.Keys) {
        $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, [string]$passEnv[$name], 'Process')
    }

    if ($Check) {
        & $bashExe $bashScript --check
    }
    else {
        & $bashExe $bashScript $bashApk
    }
    if ($LASTEXITCODE -ne 0) {
        # 3 = 发布已完成、只是公网自检没过。别报成"发布失败"，那会让人以为
        # 还得重传 108MB —— 实际只需要修 nginx/代理后跑 --check。
        if ($LASTEXITCODE -eq 3) {
            Write-Warning '文件已发布到 Pod，只有公网自检没通过。修好后只跑自检即可（不用重新上传）：'
            Write-Host "  .\publish-android.ps1 -Check -Version $Version -Server $Server -SshUser $SshUser"
            exit 3
        }
        throw "发布失败，退出码 $LASTEXITCODE。"
    }
}
finally {
    foreach ($name in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process')
    }
}
