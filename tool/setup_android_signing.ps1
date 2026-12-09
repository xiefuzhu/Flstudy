<#
.SYNOPSIS
  生成稳定的 Flstudy Android Release 签名密钥库，并输出 GitHub Actions Secrets 配置说明。
.DESCRIPTION
  密钥库保存在 android/upload-keystore.jks，配置文件保存在 android/key.properties
  （两者均已被 android/.gitignore 忽略，绝不会提交到 Git 仓库）。
  请务必将生成的 upload-keystore.jks 与密码安全备份到离线介质或密码管理器：
  只有始终使用同一份密钥签名，后续新版本 APK 才能直接覆盖安装。
#>
param(
  [string]$Alias = 'flstudy',
  [int]$ValidityDays = 10000
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$androidDir = Join-Path $repoRoot 'android'
$keystorePath = Join-Path $androidDir 'upload-keystore.jks'
$propsPath = Join-Path $androidDir 'key.properties'

if (Test-Path $keystorePath) {
  Write-Warning "检测到已存在的密钥库：$keystorePath"
  Write-Host '为避免覆盖已有签名导致旧版 App 无法覆盖安装，脚本已中止。如需查看其 Base64，请直接运行：'
  Write-Host "  [Convert]::ToBase64String([IO.File]::ReadAllBytes('$keystorePath'))"
  exit 1
}

$keytool = Get-Command keytool -ErrorAction SilentlyContinue
if (-not $keytool) {
  throw '未找到 keytool，请先安装 JDK 17+ 并确保 keytool 在 PATH 中。'
}

function New-RandomPassword([int]$Length = 28) {
  # 仅使用字母、数字与 _-，避免在 bash / PowerShell / .properties 中触发特殊字符转义
  $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789_-'
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = New-Object byte[] $Length
  $rng.GetBytes($bytes)
  $sb = New-Object System.Text.StringBuilder
  foreach ($b in $bytes) { [void]$sb.Append($chars[$b % $chars.Length]) }
  return $sb.ToString()
}

$storePassword = New-RandomPassword 28
$keyPassword = $storePassword

& $keytool.Source -genkeypair `
  -v `
  -keystore $keystorePath `
  -storetype PKCS12 `
  -keyalg RSA `
  -keysize 2048 `
  -validity $ValidityDays `
  -alias $Alias `
  -storepass $storePassword `
  -keypass $keyPassword `
  -dname 'CN=Flstudy, OU=App, O=Flstudy, L=Shanghai, ST=Shanghai, C=CN'

if ($LASTEXITCODE -ne 0) {
  throw "keytool 生成密钥库失败（退出码 $LASTEXITCODE）。"
}

$propsContent = @"
storeFile=upload-keystore.jks
storePassword=$storePassword
keyAlias=$Alias
keyPassword=$keyPassword
"@
[IO.File]::WriteAllText($propsPath, $propsContent, (New-Object System.Text.UTF8Encoding($false)))

$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($keystorePath))

Write-Host ''
Write-Host '=== Android 稳定签名密钥已生成 ===' -ForegroundColor Green
Write-Host "密钥文件：$keystorePath（已加入 .gitignore，请自行离线备份）"
Write-Host "本地配置：$propsPath（本地 flutter build apk --release 将自动使用）"
Write-Host ''
Write-Host '=== 证书指纹（后续每次覆盖安装必须保持此 SHA-256 一致）===' -ForegroundColor Cyan
& $keytool.Source -list -v -keystore $keystorePath -storepass $storePassword -alias $Alias |
  Select-String -Pattern 'SHA256:|Valid from:'

Write-Host ''
Write-Host '=== 请在 GitHub 仓库 Settings -> Secrets and variables -> Actions 中新增以下 4 项 Secrets ===' -ForegroundColor Yellow
Write-Host "1. ANDROID_KEY_ALIAS        = $Alias"
Write-Host "2. ANDROID_KEYSTORE_PASSWORD = $storePassword"
Write-Host "3. ANDROID_KEY_PASSWORD      = $keyPassword"
Write-Host '4. ANDROID_KEYSTORE_BASE64   = （如下整行字符串，勿带换行）'
Write-Host $b64
