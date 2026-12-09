# escape=`
# 合并自 amitie10g 的三个仓库（https://github.com/amitie10g），按上游顺序在同一阶段内依次执行：
#   chocolatey-docker               -> 步骤 1：chocolatey
#   visualstudio-build-tools-docker -> 步骤 2：buildtools
#   visualstudio-workload-docker    -> 步骤 3：workload
#
# 产物：amitie10g/windows-base-image:ltsc2025

ARG WIN_VER=ltsc2025

# 用 windows/server（完整 API 集）而非 servercore：UE5 需要 Media Foundation /
# DirectX 媒体运行库（mfplat、dsound、xaudio2_9、xinput1_4 等），Server Core 不含。
FROM mcr.microsoft.com/windows/server:${WIN_VER}

ARG VS_VER=2022
ARG WORKLOAD=vctools
SHELL ["powershell", "-Command"]

# ---------------------------------------------------------------
# 步骤 1：chocolatey（对应 amitie10g/chocolatey-docker）
# 安装 Chocolatey 与 choco-cleaner
# ---------------------------------------------------------------
RUN [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; `
    iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1')); `
    Import-Module $env:ChocolateyInstall\helpers\chocolateyProfile.psm1

RUN choco install -y choco-cleaner

# ---------------------------------------------------------------
# 步骤 1.5：Edge WebView2（规避 microsoft/Windows-Containers#665）
# VS 安装器自带的 WebView2 131 会触发 Edge 更新器在后台升级；若升级下载进行中该 RUN 结束，
# 保存该层会失败：hcsshim::ImportLayer failed in Win32: The system cannot find the path specified. (0x3)
# 先装好当前版 WebView2，VS 安装器检测到已存在更新版本便不再安装自带的旧版本，后台升级也不会发生。
# 安装器会把本体装进 Program Files (x86)，同时在 TEMP 与 EdgeUpdate 目录留下安装包缓存。
# 实测该层 2.85GB 中只有 1.73GB 能对上：运行时 1.15GB + EdgeUpdate 0.56GB + TEMP 0.02GB；
# 因此补测 Edge/EdgeCore 是否被顺带安装，并在同一 RUN 内删除 EdgeUpdate 缓存验证层是否随之变小。
# 注意：powershell SHELL 下 RUN 里的双引号会在拼命令行时被吞掉（写成 \" 或用单引号才安全）。
# ---------------------------------------------------------------
RUN $ErrorActionPreference = 'Stop'; `
    $ProgressPreference = 'SilentlyContinue'; `
    $watch = @('C:\Windows\Installer', 'C:\ProgramData\Microsoft\EdgeUpdate', 'C:\Program Files (x86)\Microsoft\EdgeUpdate', 'C:\Program Files (x86)\Microsoft\Edge', 'C:\Program Files (x86)\Microsoft\EdgeCore'); `
    $before = @{}; `
    foreach ($dir in $watch) { `
        if (Test-Path $dir) { `
            $before[$dir] = (Get-ChildItem $dir -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum `
        } `
    }; `
    $installer = Join-Path $env:TEMP 'MicrosoftEdgeWebview2Setup.exe'; `
    Invoke-WebRequest 'https://go.microsoft.com/fwlink/p/?LinkId=2124703' -OutFile $installer -UseBasicParsing; `
    $p = Start-Process -FilePath $installer -ArgumentList '/silent', '/install' -Wait -PassThru; `
    if ($p.ExitCode -ne 0) { throw ('WebView2 installer exited with ' + $p.ExitCode) }; `
    foreach ($dir in $watch) { `
        if (Test-Path $dir) { `
            $after = (Get-ChildItem $dir -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum; `
            Write-Host ('SIZE delta: {0} = {1:N1} MB' -f $dir, (($after - $before[$dir]) / 1MB)) `
        } `
    }; `
    $dirs = @($env:TEMP, 'C:\Windows\Temp', 'C:\Program Files (x86)\Microsoft\EdgeWebView'); `
    foreach ($dir in $dirs) { `
        if (Test-Path $dir) { `
            $sum = (Get-ChildItem $dir -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum; `
            Write-Host ('SIZE before cleanup: {0} = {1:N1} MB' -f $dir, ($sum / 1MB)) `
        } `
    }; `
    $appRoot = 'C:\Program Files (x86)\Microsoft\EdgeWebView\Application'; `
    if (Test-Path $appRoot) { `
        Get-ChildItem $appRoot -Force -ErrorAction SilentlyContinue | ForEach-Object { `
            $sum = (Get-ChildItem $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum; `
            Write-Host ('SIZE runtime: {0} = {1:N1} MB' -f $_.Name, ($sum / 1MB)) `
        } `
    }; `
    $edgeUpdateDownload = Join-Path $env:ProgramData 'Microsoft\EdgeUpdate\Download'; `
    foreach ($svc in @('edgeupdate', 'edgeupdatem')) { `
        try { Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue } catch { } `
    }; `
    $cleanup = @($env:TEMP, 'C:\Windows\Temp', $edgeUpdateDownload, 'C:\Program Files (x86)\Microsoft\EdgeUpdate', 'C:\ProgramData\Microsoft\EdgeUpdate'); `
    foreach ($dir in $cleanup) { `
        if (Test-Path $dir) { `
            try { `
                Get-ChildItem $dir -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue `
            } catch { `
                Write-Host ('cleanup skipped: {0}' -f $dir) `
            } `
        } `
    }; `
    Write-Host 'WebView2 cleanup done'

# ---------------------------------------------------------------
# 步骤 2：buildtools（对应 amitie10g/visualstudio-build-tools-docker）
# 安装 VS Build Tools，并生成开发者命令行入口脚本
# ---------------------------------------------------------------
RUN choco install -y --execution-timeout=20000 visualstudio${env:VS_VER}buildtools; choco-cleaner

WORKDIR C:\Users\ContainerUser
# 生成 dev_prompt.bat：先调用 VsDevCmd.bat 初始化编译环境，再启动 PowerShell
RUN Set-Content -Path dev_prompt.bat -value "\"@call \"\"C:\Program Files (x86)\Microsoft Visual Studio\${env:VS_VER}\BuildTools\Common7\Tools\VsDevCmd.bat\"\" && powershell.exe -NoLogo -ExecutionPolicy Bypass\""

ENTRYPOINT ["cmd.exe", "/c", "C:\\Users\\ContainerUser\\dev_prompt.bat"]

# ---------------------------------------------------------------
# 步骤 3：workload（对应 amitie10g/visualstudio-workload-docker）
# 在 Build Tools 之上安装指定 workload
# ---------------------------------------------------------------
RUN choco install --execution-timeout=20000 -y visualstudio${env:VS_VER}-workload-${env:WORKLOAD}; choco-cleaner
