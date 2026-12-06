# Windows 版 Go 核心自检：验证 iOS 补丁没有破坏其它目标平台。
# 用法： powershell -ExecutionPolicy Bypass -File scripts\go-check.ps1 [-GoRoot <path>]
param(
    [string]$GoRoot = ""
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location (Join-Path $root "gosrc")

try {
    if ($GoRoot) {
        $env:GOROOT = $GoRoot
        $env:PATH = "$GoRoot\bin;$env:PATH"
    }
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw "go not found in PATH. Pass -GoRoot <path to go distribution>."
    }

    if (-not $env:GOPROXY) { $env:GOPROXY = "https://goproxy.cn,direct" }
    if (-not $env:GOFLAGS) { $env:GOFLAGS = "-mod=mod" }
    # Keep the module cache stable between runs.
    if (-not $env:GOPATH) { $env:GOPATH = Join-Path $root ".tools\gopath" }

    $targets = @(
        @{ os = "windows"; arch = "amd64"; label = "windows" },
        @{ os = "darwin";  arch = "arm64"; label = "macos"   },
        @{ os = "ios";     arch = "arm64"; label = "ios"     }
    )

    foreach ($t in $targets) {
        Write-Host "==> $($t.label) ($($t.os)/$($t.arch), cgo=0)"
        $env:GOOS = $t.os
        $env:GOARCH = $t.arch
        $env:CGO_ENABLED = "0"
        & go build ./...
        if ($LASTEXITCODE -ne 0) { throw "build failed for $($t.label)" }
    }

    Write-Host "==> vet (ios tags)"
    $env:GOOS = "ios"; $env:GOARCH = "arm64"; $env:CGO_ENABLED = "0"
    & go vet ./core ./iosapi
    if ($LASTEXITCODE -ne 0) { throw "go vet failed" }

    Write-Host "==> gofmt"
    $unformatted = & gofmt -l core\ios_support.go core\optun_ios.go iosapi
    if ($unformatted) {
        Write-Error "unformatted files:`n$unformatted"
        exit 1
    }

    Write-Host ""
    Write-Host "all Go checks passed"
}
finally {
    Pop-Location
}
