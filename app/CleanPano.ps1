#Requires -Version 5.1
param([switch]$Boot)
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell.exe ("-NoProfile -ExecutionPolicy RemoteSigned -File `"$PSCommandPath`""+$(if ($Boot) { ' -Boot' } else { '' })) -Verb RunAs -WindowStyle Hidden
    exit
}
# Edição Store (MSIX): o pacote traz um AppxManifest.xml ao lado do motor. Nela os dados ficam no AppData do app,
# que o Windows apaga na desinstalação; na edição normal ficam em ProgramData.
$IsStore = Test-Path (Join-Path $PSScriptRoot 'AppxManifest.xml')
$DataDir = $(if ($IsStore) { Join-Path $env:LOCALAPPDATA 'CleanPano\data' } else { Join-Path $env:ProgramData 'CleanPano' })
$LogDir = Join-Path $DataDir 'logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$sync = [hashtable]::Synchronized(@{
    DataDir = $DataDir
    Store   = $IsStore
    Q       = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    Result  = $null
    LogDir  = $LogDir
    LogFile = (Join-Path $LogDir ("log_{0:yyyy-MM-dd}.txt" -f (Get-Date)))
})

$Core = @'
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
function Log($m) { $l = "$(Get-Date -f 'HH:mm:ss')  $m"; $sync.Q.Enqueue($l); Add-Content -Path $sync.LogFile -Value $l -Encoding UTF8 }
# Pasta de download protegida: só Administradores e SYSTEM têm acesso, dono = Administradores, nome aleatório.
# Programas comuns (sem administrador) não conseguem criar, trocar nem plantar arquivos nela.
function New-SafeDir {
    $d = Join-Path $env:ProgramData ('CleanPano\dl-' + [guid]::NewGuid().ToString('N'))
    $sec = New-Object Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-32-544', 'S-1-5-18') {
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    try { $sec.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544')) } catch {}
    [void][IO.Directory]::CreateDirectory($d, $sec)
    $d
}
function Clear-SafeDirs { Get-ChildItem -LiteralPath (Join-Path $env:ProgramData 'CleanPano') -Directory -Filter 'dl-*' -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue } }
# Só aceita download por HTTPS e de domínios esperados
function Test-SafeUrl([string]$u, [string[]]$hosts) {
    try { $x = [uri]$u } catch { return $false }
    if ($x.Scheme -ne 'https') { return $false }
    foreach ($h in $hosts) { if ($x.Host -eq $h -or $x.Host.EndsWith('.' + $h)) { return $true } }
    $false
}
# Assinatura digital válida e do fabricante esperado
function Test-Signed([string]$f, [string]$org) {
    $s = Get-AuthenticodeSignature -LiteralPath $f -ErrorAction SilentlyContinue
    [bool]($s -and $s.Status -eq 'Valid' -and $s.SignerCertificate -and $s.SignerCertificate.Subject -match ('O=' + [regex]::Escape($org)))
}
function Fmt($b) { $b = [double]$b; if ($b -ge 1GB) { '{0:N2} GB' -f ($b / 1GB) } else { '{0:N1} MB' -f ($b / 1MB) } }
function Get-Targets {
    $l = $env:LOCALAPPDATA
    @(
        [pscustomobject]@{ Name = 'Temp do usuário';            Paths = @($env:TEMP); Filter = '*' }
        [pscustomobject]@{ Name = 'Temp do Windows';            Paths = @("$env:windir\Temp"); Filter = '*' }
        [pscustomobject]@{ Name = 'Cache do Windows Update';    Paths = @("$env:windir\SoftwareDistribution\Download"); Filter = '*'; Services = @('wuauserv', 'bits') }
        [pscustomobject]@{ Name = 'Cache de miniaturas';        Paths = @("$l\Microsoft\Windows\Explorer"); Filter = 'thumbcache_*.db' }
        [pscustomobject]@{ Name = 'Relatórios de erro';         Paths = @("$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue", "$l\CrashDumps"); Filter = '*' }
        [pscustomobject]@{ Name = 'Logs do Windows';            Paths = @("$env:windir\Logs"); Filter = '*.log' }
        [pscustomobject]@{ Name = 'Cache do Google Chrome';     Paths = @("$l\Google\Chrome\User Data\*\Cache", "$l\Google\Chrome\User Data\*\Code Cache", "$l\Google\Chrome\User Data\*\GPUCache"); Filter = '*'; Proc = 'chrome' }
        [pscustomobject]@{ Name = 'Cache do Microsoft Edge';    Paths = @("$l\Microsoft\Edge\User Data\*\Cache", "$l\Microsoft\Edge\User Data\*\Code Cache", "$l\Microsoft\Edge\User Data\*\GPUCache"); Filter = '*'; Proc = 'msedge' }
        [pscustomobject]@{ Name = 'Cache do Firefox';           Paths = @("$l\Mozilla\Firefox\Profiles\*\cache2"); Filter = '*'; Proc = 'firefox' }
        [pscustomobject]@{ Name = 'Cache de shaders (DirectX)'; Paths = @("$l\D3DSCache"); Filter = '*' }
    )
}
function Get-BrowserProcs($name) { @(Get-CimInstance Win32_Process -Filter "Name='$name.exe'" | Where-Object { $_.CommandLine -notlike '*CleanPano*' }) }
# Exclusões do usuário (categorias que nunca são limpas). Se o arquivo de configuração existir mas não puder ser lido,
# devolve $null e a limpeza NÃO roda (melhor não limpar do que limpar o que o usuário pediu para proteger).
function Get-Excl {
    $f = Join-Path $sync.DataDir 'settings.json'
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    try { $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop; return @(@($j.excl) | Where-Object { $_ } | ForEach-Object { [string]$_ }) } catch { return $null }
}
function Set-Prog($pct, [string]$stage) { $sync.Prog = @{ pct = [int]$pct; stage = $stage } }
function Invoke-Clean($names, $close) {
    $freed = 0; $skipped = @(); $excluded = @(); $locked = 0
    $ex = Get-Excl
    if ($null -eq $ex) { Log 'Exclusões ilegíveis: limpeza cancelada por segurança'; return @{ freed = 0.0; skipped = @(); excluded = @(); locked = 0; blocked = $true } }
    foreach ($n in @($names | Where-Object { $ex -contains $_ })) { Log "Pulado: $n (excluído por você)"; $excluded += $n }
    $names = @($names | Where-Object { $ex -notcontains $_ })
    foreach ($t in (Get-Targets | Where-Object { $names -contains $_.Name })) {
        if ($t.Proc -and (Get-BrowserProcs $t.Proc).Count) {
            if ($close) { Get-BrowserProcs $t.Proc | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }; Start-Sleep 2 }
            else { Log "Pulado: $($t.Name) (navegador aberto)"; $skipped += $t.Proc; continue }
        }
        foreach ($s in $t.Services) { Stop-Service $s -Force }
        $ok = 0; $bytes = 0
        foreach ($f in (Get-TargetFiles $t)) {
            $len = $f.Length
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $f.FullName)) { $ok++; $bytes += $len } else { $locked++ }
        }
        foreach ($s in $t.Services) { Start-Service $s }
        $freed += $bytes
        Log ("{0,-28} {1,7} arquivos   {2}" -f $t.Name, $ok, (Fmt $bytes))
    }
    if ($names -contains 'Lixeira') {
        $rb = Get-RecycleSize
        Clear-RecycleBin -Force -ErrorAction SilentlyContinue
        $freed += $rb
        Log ("{0,-28} {1,7}            {2}" -f 'Lixeira', '', (Fmt $rb))
    }
    @{ freed = [double]$freed; skipped = $skipped; excluded = $excluded; locked = $locked; blocked = $false }
}
function Get-TargetFiles($t) { foreach ($p in $t.Paths) { Get-ChildItem -Path $p -Recurse -Force -File -Filter $t.Filter -ErrorAction SilentlyContinue } }
function Get-RecycleSize {
    $sum = 0
    foreach ($dr in (Get-PSDrive -PSProvider FileSystem)) { $sum += (Get-ChildItem (Join-Path $dr.Root '$Recycle.Bin') -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum }
    [double]$sum
}
function Run-Exe($exe, [string[]]$argList) {
    & $exe @argList 2>&1 | ForEach-Object {
        $s = (($_ | Out-String) -replace "`0", '').Split("`r") | Where-Object { $_.Trim() } | Select-Object -Last 1
        if ($s -and $s -notmatch '^\s*[-\\|/]\s*$' -and $s -notmatch '[█▒]') { Log $s.Trim() }
    }
}
function Get-HwInventory {
    $items = New-Object System.Collections.ArrayList
    function Add-Hw($cat, $title, $name, $specs, $status = 'ok', $flags = @()) { [void]$items.Add(@{ cat = $cat; title = $title; name = ([string]$name).Trim(); specs = @($specs | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() }); status = $status; flags = @($flags | Where-Object { $_ }) }) }
    # flag = selo de entusiasta: k = chave de tradução na interface (hf_*), s = ok | warn | info, a = valores
    function Flag($k, $s = 'ok', $a = @()) { @{ k = $k; s = $s; a = (@($a | ForEach-Object { $_ } | ForEach-Object { [string]$_ }) -join '|') } }
    function GB($b) { $b = [double]$b; if ($b -ge 1TB) { '{0:N1} TB' -f ($b / 1TB) } elseif ($b -ge 1GB) { '{0:N0} GB' -f ($b / 1GB) } else { '{0:N0} MB' -f ($b / 1MB) } }
    function Dec($a) { if ($a) { -join ($a | Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ }) } }
    Log 'Lendo componentes do computador...'
    try {
        $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
        $cf = @()
        # 1) como está AGORA: mede o clock real (contador de desempenho, independe do idioma do Windows)
        #    a) pico em 1 núcleo  b) média de todos os núcleos com carga total
        function Measure-Clock([int]$threads, [int]$ms) {
            $jobs = @(); for ($j = 0; $j -lt $threads; $j++) { $pj = [powershell]::Create(); [void]$pj.AddScript("`$e=(Get-Date).AddMilliseconds($ms);`$x=0;while((Get-Date) -lt `$e){`$x++}"); $jobs += @{ P = $pj; H = $pj.BeginInvoke() } }
            $pk = 0; $avg = @()
            Start-Sleep -Milliseconds 400
            for ($i = 0; $i -lt [math]::Max(3, [int](($ms - 600) / 300)); $i++) {
                $pi = @(Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -ErrorAction Stop | Where-Object { $_.Name -notmatch '_Total' })
                $fs = @($pi | ForEach-Object { [double]$_.ProcessorFrequency * [double]$_.PercentProcessorPerformance / 100 })
                if ($fs.Count) { $m = ($fs | Measure-Object -Maximum -Average); if ($m.Maximum -gt $pk) { $pk = $m.Maximum }; $avg += $m.Average }
                Start-Sleep -Milliseconds 300
            }
            foreach ($jb in $jobs) { try { [void]$jb.P.EndInvoke($jb.H) } catch {}; $jb.P.Dispose() }
            @{ Peak = $pk; All = $(if ($avg.Count) { ($avg | Measure-Object -Average).Average } else { 0 }) }
        }
        $peak = 0; $allc = 0
        try { $peak = (Measure-Clock 1 2000).Peak } catch {}
        try { $allc = (Measure-Clock ([int]$cpu.NumberOfLogicalProcessors) 2200).All } catch {}
        # 2) como vem de FÁBRICA: clock base (nome / SMBIOS) e boost máximo oficial (tabela dos modelos mais comuns)
        $base = [double]$cpu.MaxClockSpeed
        $nameGHz = $(if ($cpu.Name -match '@\s*([\d.]+)\s*GHz') { [double]$Matches[1] * 1000 } else { 0 })
        $spec = @{}; foreach ($kv in 'i3-8100=3600/3600;i3-8350K=4000/4000;i5-8400=2800/4000;i5-8500=3000/4100;i5-8600=3100/4300;i5-8600K=3600/4300;i7-8700=3200/4600;i7-8700K=3700/4700;i7-8086K=4000/5000;i3-9100=3600/4200;i5-9400=2900/4100;i5-9500=3000/4400;i5-9600K=3700/4600;i7-9700=3000/4700;i7-9700K=3600/4900;i9-9900=3100/5000;i9-9900K=3600/5000;i9-9900KS=4000/5000;i3-10100=3600/4300;i5-10400=2900/4300;i5-10500=3100/4500;i5-10600=3300/4800;i5-10600K=4100/4800;i7-10700=2900/4800;i7-10700K=3800/5100;i9-10850K=3600/5200;i9-10900=2800/5200;i9-10900K=3700/5300;i5-11400=2600/4400;i5-11500=2700/4600;i5-11600K=3900/4900;i7-11700=2500/4900;i7-11700K=3600/5000;i9-11900=2500/5200;i9-11900K=3500/5300;i3-12100=3300/4300;i5-12400=2500/4400;i5-12500=3000/4600;i5-12600=3300/4800;i5-12600K=3700/4900;i7-12700=2100/4900;i7-12700K=3600/5000;i9-12900=2400/5100;i9-12900K=3200/5200;i9-12900KS=3400/5500;i3-13100=3400/4500;i5-13400=2500/4600;i5-13500=2500/4800;i5-13600K=3500/5100;i7-13700=2100/5200;i7-13700K=3400/5400;i9-13900=2000/5600;i9-13900K=3000/5800;i9-13900KS=3200/6000;i3-14100=3500/4700;i5-14400=2500/4700;i5-14500=2600/5000;i5-14600K=3500/5300;i7-14700=2100/5400;i7-14700K=3400/5600;i9-14900=2000/5800;i9-14900K=3200/6000;i9-14900KS=3200/6200;U5-225=3300/4900;U5-245K=4200/5200;U7-265=2400/5300;U7-265K=3900/5500;U9-285=2500/5600;U9-285K=3700/5700;1600=3200/3600;1600X=3600/4000;1700=3000/3700;1700X=3400/3800;1800X=3600/4000;2600=3400/3900;2600X=3600/4200;2700=3200/4100;2700X=3700/4300;2200G=3500/3700;2400G=3600/3900;3100=3600/3900;3300X=3800/4300;3600=3600/4200;3600X=3800/4400;3600XT=3800/4500;3700X=3600/4400;3800X=3900/4500;3800XT=3900/4700;3900X=3800/4600;3900XT=3800/4700;3950X=3500/4700;3200G=3600/4000;3400G=3700/4200;5500=3600/4200;5600=3500/4400;5600X=3700/4600;5600G=3900/4400;5600X3D=3300/4400;5700X=3400/4600;5700G=3800/4600;5700X3D=3000/4100;5800=3400/4600;5800X=3800/4700;5800X3D=3400/4500;5900X=3700/4800;5950X=3400/4900;7600=3800/5100;7600X=4700/5300;7700=3800/5300;7700X=4500/5400;7800X3D=4200/5000;7900=3700/5400;7900X=4700/5600;7900X3D=4400/5600;7950X=4500/5700;7950X3D=4200/5700;8500G=3500/5000;8600G=4300/5000;8700G=4200/5100;9600=3800/5200;9600X=3900/5400;9700X=3800/5500;9800X3D=4700/5200;9900X=4400/5600;9900X3D=4400/5500;9950X=4300/5700;9950X3D=4300/5700'.Split(';')) { $p2 = $kv.Split('='); $bb2 = $p2[1].Split('/'); $spec[$p2[0]] = @([int]$bb2[0], [int]$bb2[1]) }
        $model = $null
        if ($cpu.Name -match '(i[3579])-(\d{4,5})(KS|K|)F?\b') { $model = "$($Matches[1])-$($Matches[2])$($Matches[3])" }
        elseif ($cpu.Name -match 'Ultra (\d) (\d{3})(K?)F?\b') { $model = "U$($Matches[1])-$($Matches[2])$($Matches[3])" }
        elseif ($cpu.Name -match 'Ryzen \d (\d{4}(?:X3D|XT|X|G)?)\b') { $model = $Matches[1] }
        $fabBase = 0; $fab = 0
        if ($model -and $spec.ContainsKey($model)) { $fabBase = $spec[$model][0]; $fab = $spec[$model][1] }
        # com overclock fixo o Windows passa a informar o clock configurado no lugar do base de fábrica
        $baseOC = ($fabBase -gt 0 -and $base -gt $fabBase * 1.03)
        # 3) compara: fábrica x agora
        $g = { param($v) '{0:N2}' -f ($v / 1000) }
        if ($baseOC) { $cf += Flag 'hf_oc' 'warn' @((& $g $fabBase), (& $g $base)) }
        elseif ($nameGHz -gt 0 -and $base -gt $nameGHz * 1.03) { $cf += Flag 'hf_oc' 'warn' @((& $g $nameGHz), (& $g $base)) }
        elseif ($fab -gt 0 -and $peak -gt $fab * 1.025) { $cf += Flag 'hf_oc' 'warn' @((& $g $fab), (& $g $peak)) }
        elseif ($fab -gt 0 -and $allc -gt $fab * 0.985) { $cf += Flag 'hf_oc' 'warn' @((& $g $fab), (& $g $allc)) }
        # overclock fixo (ex.: 5900X travado em 4,65 GHz): de fábrica o 1 núcleo sobe bem mais que todos juntos;
        # com clock fixo, 1 núcleo = todos os núcleos, e todos ficam muito acima do normal de fábrica
        elseif ($fab -gt 0 -and $peak -gt 0 -and $allc -ge $peak * 0.975 -and $allc -ge ($base + 0.6 * ($fab - $base)) -and $model -notmatch 'X3D') { $cf += Flag 'hf_oc_all' 'warn' @((& $g $allc)) }
        elseif ($fab -gt 0) { $cf += Flag 'hf_nooc' 'ok' }
        else { $cf += Flag 'hf_nospec' 'info' }
        if ($fab -gt 0) { $cf += Flag 'hf_spec' 'info' @((& $g $fabBase), (& $g $fab)) }
        # com clock alterado os contadores de frequência do Windows ficam distorcidos: só mostra a medição quando está de fábrica
        if (-not $baseOC) {
            if ($peak -gt $base * 1.02) { $cf += Flag 'hf_boost' 'info' @((& $g $peak)) }
            if ($allc -gt 0) { $cf += Flag 'hf_allc' 'info' @((& $g $allc)) }
        }
        if ($cpu.Name -match 'Ryzen|Threadripper' -or $cpu.Name -match 'i\d-\d{4,5}K|Core.*\d{3,5}K[FS]?\b|Ultra \d+ \d+K') { $cf += Flag 'hf_unl' 'info' }
        if ($null -ne $cpu.VirtualizationFirmwareEnabled) { $cf += $(if ($cpu.VirtualizationFirmwareEnabled) { Flag 'hf_virt' 'ok' } else { Flag 'hf_novirt' 'info' }) }
        elseif ((Get-CimInstance Win32_ComputerSystem).HypervisorPresent) { $cf += Flag 'hf_virt' 'ok' }
        $l2 = $(if ($cpu.L2CacheSize) { "L2 $([math]::Round($cpu.L2CacheSize / 1024, 1)) MB" })
        Add-Hw 'cpu' 'Processador' $cpu.Name @("$($cpu.NumberOfCores) núcleos / $($cpu.NumberOfLogicalProcessors) threads", $(if ($fabBase -gt 0) { 'base {0:N2} GHz' -f ($fabBase / 1000) } else { 'base {0:N2} GHz' -f ($base / 1000) }), $(if ($baseOC) { 'agora {0:N2} GHz' -f ($base / 1000) }), $l2, $(if ($cpu.L3CacheSize) { "L3 $([math]::Round($cpu.L3CacheSize / 1024)) MB" }), $cpu.SocketDesignation, "uso agora $($cpu.LoadPercentage)%") 'ok' $cf
    } catch { Log "Processador: $($_.Exception.Message)" }
    try {
        $vram = @{}
        Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            $q = $p.'HardwareInformation.qwMemorySize'
            if ($p.DriverDesc -and $q) { $vram[$p.DriverDesc] = [double]$q }
        }
        foreach ($g in @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic|Remote|Virtual|Mirror|Parsec|Meta|Indirect' })) {
            $mem = $(if ($vram[$g.Name]) { $vram[$g.Name] } else { [double]$g.AdapterRAM })
            $res = $(if ($g.CurrentHorizontalResolution) { "$($g.CurrentHorizontalResolution)x$($g.CurrentVerticalResolution) @ $($g.CurrentRefreshRate) Hz" })
            $gf = @()
            $hs = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' -Name HwSchMode -ErrorAction SilentlyContinue).HwSchMode
            if ($null -ne $hs) { $gf += $(if ($hs -eq 2) { Flag 'hf_hags' 'ok' } else { Flag 'hf_nohags' 'info' }) }
            if ($g.Name -match 'NVIDIA') {
                try {
                    $smi = @(& nvidia-smi --query-gpu=power.limit,power.default_limit,clocks.applications.graphics,clocks.default_applications.graphics,clocks.max.graphics --format=csv,noheader,nounits 2>$null)[0]
                    if ($smi) {
                        $v = @($smi.Split(',') | ForEach-Object { $n = 0.0; if ([double]::TryParse($_.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { $n } else { 0 } })
                        if ($v[0] -gt 0 -and $v[1] -gt 0) {
                            $pct = [math]::Round(($v[0] / $v[1] - 1) * 100)
                            if ($pct -ge 2) { $gf += Flag 'hf_gpu_pl' 'warn' @($pct) } elseif ($pct -le -2) { $gf += Flag 'hf_gpu_low' 'info' @(-$pct) }
                        }
                        if ($v[2] -gt 0 -and $v[3] -gt 0 -and $v[2] -gt $v[3] + 10) { $gf += Flag 'hf_gpu_oc' 'warn' @([int]$v[3], [int]$v[2]) }
                    }
                } catch {}
            }
            Add-Hw 'gpu' 'Placa de vídeo' $g.Name @($(if ($mem -gt 0) { "$(GB $mem) VRAM" }), $res, "driver $($g.DriverVersion)", $(if ($g.DriverDate) { 'de ' + $g.DriverDate.ToString('dd/MM/yyyy') })) $(if ($g.Status -eq 'OK') { 'ok' } else { 'warn' }) $gf
        }
    } catch { Log "Vídeo: $($_.Exception.Message)" }
    try {
        $mods = @(Get-CimInstance Win32_PhysicalMemory)
        $types = @{ 20 = 'DDR'; 21 = 'DDR2'; 22 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
        $tot = ($mods | Measure-Object Capacity -Sum).Sum
        $tp = $types[[int]$mods[0].SMBIOSMemoryType]
        $spd = ($mods | ForEach-Object { if ($_.ConfiguredClockSpeed) { $_.ConfiguredClockSpeed } else { $_.Speed } } | Measure-Object -Maximum).Maximum
        $slots = (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object MemoryDevices -Sum).Sum
        $pn = ([string]$mods[0].PartNumber).Trim()
        $rf = @()
        # canais: lê a posição de cada pente (ChannelA-DIMM0, DIMM_A1, A1, P0 CHANNEL A...)
        $ch = @{}
        foreach ($m in $mods) {
            $loc = "$($m.DeviceLocator) $($m.BankLabel)"
            $c = $null
            if ($loc -match 'CHANNEL\s*([A-H])\b') { $c = $Matches[1] }
            elseif ($loc -match 'DIMM[_\s-]?([A-H])\d') { $c = $Matches[1] }
            elseif ($loc -match '(?:^|\s|_)([A-H])\d(?:\s|_|$)') { $c = $Matches[1] }
            elseif ($loc -match 'BANK\s*(\d)') { $c = 'B' + $Matches[1] }
            if ($c) { $ch[$c.ToUpper()] = 1 }
        }
        $nch = $ch.Count
        if ($nch -eq 0 -or ($ch.Keys -join '') -match '^(B\d)+$') { $nch = $(if ($mods.Count -ge 4 -and $mods.Count % 4 -eq 0 -and $slots -ge 8) { 4 } elseif ($mods.Count -ge 2) { 2 } else { 1 }) }
        $rf += $(if ($nch -ge 4) { Flag 'hf_quad' 'ok' } elseif ($nch -ge 2) { Flag 'hf_dual' 'ok' } else { Flag 'hf_single' $(if ($slots -ge 2) { 'warn' } else { 'info' }) })
        # XMP / EXPO: compara a velocidade atual com o padrão JEDEC e com a velocidade do kit (no código do pente)
        $cfg = ($mods | ForEach-Object { [int]$_.ConfiguredClockSpeed } | Measure-Object -Maximum).Maximum
        $jedec = @{ 'DDR3' = 1600; 'DDR4' = 3200; 'DDR5' = 6400; 'LPDDR4' = 4266; 'LPDDR5' = 6400 }[$tp]
        $kit = 0; if ($pn -match '(?<!\d)(1[6-9]00|2[0-9]{3}|3[0-9]{3}|4[0-9]{3}|5[0-9]{3}|6[0-9]{3}|7[0-9]{3}|8[0-9]{3})(?!\d)') { $kit = [int]$Matches[1] }
        $rated = ($mods | ForEach-Object { [int]$_.Speed } | Measure-Object -Maximum).Maximum
        if ($cfg -and $tp -notmatch '^LP') {
            if ($kit -gt 0 -and $cfg -gt $kit + 100) { $rf += Flag 'hf_ram_oc' 'warn' @($kit, $cfg) }
            elseif ($kit -gt $cfg + 100) { $rf += Flag 'hf_noxmp' 'warn' @($cfg, $kit) }
            elseif (($jedec -and $cfg -gt $jedec) -or ($rated -and $cfg -gt $rated + 50) -or ($kit -gt 0 -and $cfg -ge $kit - 100 -and $kit -gt $jedec)) { $rf += Flag 'hf_xmp' 'ok' }
        }
        $pns = @($mods | ForEach-Object { ([string]$_.PartNumber).Trim() } | Select-Object -Unique)
        if ($mods.Count -ge 2) { $rf += $(if ($pns.Count -eq 1) { Flag 'hf_match' 'ok' } else { Flag 'hf_mixed' 'warn' }) }
        Add-Hw 'ram' 'Memória RAM' "$(GB $tot) $tp" @($(if ($spd) { "$spd MT/s" }), $(if ($slots) { "$($mods.Count) de $slots slots" } else { "$($mods.Count) pente(s)" }), (($mods | ForEach-Object { GB $_.Capacity }) -join ' + '), ([string]$mods[0].Manufacturer).Trim(), $pn) 'ok' $rf
    } catch { Log "Memória: $($_.Exception.Message)" }
    try {
        $bb = Get-CimInstance Win32_BaseBoard; $bios = Get-CimInstance Win32_BIOS; $cs = Get-CimInstance Win32_ComputerSystem
        $model = $(if ($cs.Model -and $cs.Model -notmatch 'To Be Filled|System Product|Default') { "PC: $($cs.Manufacturer) $($cs.Model)" })
        $bf = @()
        $sb = $null; try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop } catch { if ($_.Exception.Message -match 'not supported|não .* suportad') { $sb = 'legacy' } }
        if ($sb -eq 'legacy') { $bf += Flag 'hf_legacy' 'warn' } else {
            $fw = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name PEFirmwareType -ErrorAction SilentlyContinue).PEFirmwareType
            if ($fw -eq 2 -or $sb -is [bool]) { $bf += Flag 'hf_uefi' 'ok' } elseif ($fw -eq 1) { $bf += Flag 'hf_legacy' 'warn' }
            if ($sb -is [bool]) { $bf += $(if ($sb) { Flag 'hf_sb' 'ok' } else { Flag 'hf_nosb' 'info' }) }
        }
        try {
            $tpm = Get-CimInstance -Namespace root\cimv2\Security\MicrosoftTpm -ClassName Win32_Tpm -ErrorAction Stop | Select-Object -First 1
            if ($tpm) { $tv = ([string]$tpm.SpecVersion).Split(',')[0].Trim(); $bf += Flag 'hf_tpm' $(if ($tpm.IsEnabled_InitialValue -ne $false) { 'ok' } else { 'info' }) @($tv) } else { $bf += Flag 'hf_notpm' 'warn' }
        } catch { $bf += Flag 'hf_notpm' 'warn' }
        Add-Hw 'board' 'Placa-mãe' "$($bb.Manufacturer) $($bb.Product)" @("BIOS $($bios.SMBIOSBIOSVersion)", $(if ($bios.ReleaseDate) { 'de ' + $bios.ReleaseDate.ToString('dd/MM/yyyy') }), $(if ($bb.Version -and $bb.Version -notmatch 'Default|To be|x\.x') { "rev $($bb.Version)" }), $model) 'ok' $bf
    } catch { Log "Placa-mãe: $($_.Exception.Message)" }
    $trim = $null; try { $q = (fsutil behavior query DisableDeleteNotify 2>$null) -join ' '; if ($q -match 'NTFS[^=]*=\s*(\d)') { $trim = ($Matches[1] -eq '0') } } catch {}
    try {
        foreach ($d in @(Get-PhysicalDisk | Sort-Object { [int]$_.DeviceId })) {
            $bus = [string]$d.BusType; $mt = [string]$d.MediaType
            $kind = $(if ($bus -eq 'NVMe') { 'SSD NVMe' } elseif ($mt -eq 'SSD') { "SSD $bus" } elseif ($mt -eq 'HDD') { "HD $bus" } else { "Disco $bus" })
            $rc = $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
            $letters = @(Get-Partition -DiskNumber ([int]$d.DeviceId) -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object { $v = Get-Volume -DriveLetter $_.DriveLetter -ErrorAction SilentlyContinue; "$($_.DriveLetter): $(GB $v.SizeRemaining) livres" })
            $warn = ($d.HealthStatus -ne 'Healthy') -or ($rc.Wear -gt 80) -or ($rc.Temperature -gt 60)
            $df = @(); if ($mt -eq 'SSD' -and $null -ne $trim) { $df += $(if ($trim) { Flag 'hf_trim' 'ok' } else { Flag 'hf_notrim' 'warn' }) }
            Add-Hw 'disk' $kind $d.FriendlyName (@((GB $d.Size)) + $letters + @("saúde: $(if ($d.HealthStatus -eq 'Healthy') { 'boa' } else { $d.HealthStatus })", $(if ($rc.Temperature) { "$($rc.Temperature) °C" }), $(if ($mt -eq 'SSD' -and $null -ne $rc.Wear) { "desgaste $($rc.Wear)%" }))) $(if ($warn) { 'warn' } else { 'ok' }) $df
        }
    } catch { Log "Discos: $($_.Exception.Message)" }
    try {
        foreach ($m in @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction SilentlyContinue)) {
            $n = Dec $m.UserFriendlyName
            Add-Hw 'monitor' 'Monitor' $(if ($n) { $n } else { 'Monitor genérico' }) @((Dec $m.ManufacturerName), $(if ($m.YearOfManufacture) { "fabricado em $($m.YearOfManufacture)" }))
        }
    } catch {}
    try {
        foreach ($n in @(Get-NetAdapter -Physical)) {
            $wifi = ([string]$n.PhysicalMediaType -match '802\.11') -or ($n.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN')
            Add-Hw 'net' $(if ($wifi) { 'Rede Wi-Fi' } else { 'Rede cabeada' }) $n.InterfaceDescription @($(if ($n.Status -eq 'Up') { "conectado · $($n.LinkSpeed)" } else { 'desconectado' }), "driver $($n.DriverVersion)")
        }
    } catch {}
    try {
        $snd = @(Get-CimInstance Win32_SoundDevice | Where-Object { $_.Status -eq 'OK' } | Select-Object -ExpandProperty Name -Unique)
        if ($snd.Count) { Add-Hw 'audio' 'Áudio' $snd[0] @($snd | Select-Object -Skip 1) }
    } catch {}
    Log "$($items.Count) componentes encontrados"
    $r = @{ items = @($items.ToArray()); at = (Get-Date -f 'dd/MM HH:mm'); v = 4 }
        try { ConvertTo-Json -InputObject $r -Depth 12 | Set-Content -Path (Join-Path $sync.DataDir 'hardware.json') -Encoding UTF8 } catch {}
        $r
}
function ToVer($s) { try { [version](([string]$s).Trim()) } catch { $null } }
function New-CatClient { $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8; $wc.Headers.Add('User-Agent', 'CleanPano/1.1 (Windows)'); $wc }
function Get-CatalogRows($q) {
    $html = (New-CatClient).DownloadString('https://www.catalog.update.microsoft.com/Search.aspx?q=' + [uri]::EscapeDataString($q))
    $rows = @()
    foreach ($m in [regex]::Matches($html, '<tr id="([0-9a-fA-F\-]{36})_R\d+".*?</tr>', 'Singleline')) {
        $cells = @([regex]::Matches($m.Value, '<td[^>]*>(.*?)</td>', 'Singleline') | ForEach-Object { [Net.WebUtility]::HtmlDecode((($_.Groups[1].Value -replace '<[^>]+>', ' ') -replace '\s+', ' ').Trim()) })
        if ($cells.Count -ge 6) { $rows += [pscustomobject]@{ Guid = $m.Groups[1].Value; Title = $cells[1]; Products = $cells[2]; Class = $cells[3]; Date = $cells[4]; Version = $cells[5] } }
    }
    $rows
}
function Get-CatalogUrl($guid) {
    $wc = New-CatClient
    $wc.Headers.Add('Content-Type', 'application/x-www-form-urlencoded')
    $body = 'updateIDs=' + [uri]::EscapeDataString('[{"size":0,"languages":"","uidInfo":"' + $guid + '","updateID":"' + $guid + '"}]')
    $r = $wc.UploadString('https://www.catalog.update.microsoft.com/DownloadDialog.aspx', $body)
    $m = [regex]::Matches($r, 'https?://[^''"\s]+\.cab')
    if ($m.Count) { $m[0].Value } else { $null }
}
function Get-HwQueries($ids) {
    $q = New-Object System.Collections.ArrayList
    foreach ($id in $ids) {
        foreach ($rx in '^(PCI\\VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}&SUBSYS_[0-9A-F]{8})', '^(HDAUDIO\\FUNC_[0-9A-F]{2}&VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4}&SUBSYS_[0-9A-F]{8})', '^(USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4})', '^(PCI\\VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4})', '^(HDAUDIO\\FUNC_[0-9A-F]{2}&VEN_[0-9A-F]{4}&DEV_[0-9A-F]{4})', '^(ACPI\\[A-Z0-9_]+)', '^(INTELAUDIO\\[^\\]+)') {
            $m = [regex]::Match([string]$id, $rx, 'IgnoreCase')
            if ($m.Success -and -not $q.Contains($m.Groups[1].Value.ToUpper())) { [void]$q.Add($m.Groups[1].Value.ToUpper()) }
        }
    }
    @($q | Select-Object -First 3)
}
function Invoke-WebDrivers {
    Clear-SafeDirs
    $tmp = New-SafeDir
    $osTag = $(if ([int](Get-CimInstance Win32_OperatingSystem).BuildNumber -ge 22000) { 'Windows 11' } else { 'Windows 10' })
    $drv = @{}
    Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceID } | ForEach-Object { $drv[$_.DeviceID] = $_ }
    $before = @{}; foreach ($k in $drv.Keys) { $before[$k] = [string]$drv[$k].DriverVersion }
    $skipCls = 'Monitor', 'Processor', 'Volume', 'VolumeSnapshot', 'Computer', 'SoftwareDevice', 'SoftwareComponent', 'PrintQueue', 'DiskDrive', 'Keyboard', 'Mouse', 'HIDClass'
    $devs = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -match '^(PCI|USB|HDAUDIO|INTELAUDIO|ACPI)\\' -and $_.Class -notin $skipCls -and
        -not ($_.InstanceId -match '^ACPI\\' -and $_.Status -eq 'OK') -and
        -not ($_.Class -eq 'Display' -and $_.InstanceId -match 'VEN_10DE') -and
        -not ($_.InstanceId -match '^USB\\(ROOT_HUB|VID_[0-9A-F]{4}&PID_[0-9A-F]{4}&MI_)')
    })
    Log "Catálogo Microsoft: verificando $($devs.Count) dispositivos (drivers publicados pelos fabricantes)..."
    $seen = @{}; $plan = @(); $t0 = Get-Date
    foreach ($d in $devs) {
        if (((Get-Date) - $t0).TotalMinutes -gt 15) { Log 'Catálogo: tempo de busca esgotado, seguindo com o que foi encontrado'; break }
        $ids = @((Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction SilentlyContinue).Data)
        if (-not $ids.Count -or $seen.ContainsKey($ids[0])) { continue }
        $seen[$ids[0]] = 1
        $cur = $(if ($drv[$d.InstanceId]) { [string]$drv[$d.InstanceId].DriverVersion } else { '' })
        $rows = @()
        foreach ($q in (Get-HwQueries $ids)) { try { $rows = @(Get-CatalogRows $q) } catch { $rows = @() }; if ($rows.Count) { break } }
        if (-not $rows.Count) { continue }
        $ok = @($rows | Where-Object { $_.Title -notmatch 'ARM64' -and (ToVer $_.Version) })
        $pref = @($ok | Where-Object { $_.Products -match [regex]::Escape($osTag) })
        if (-not $pref.Count) { $pref = @($ok | Where-Object { $_.Products -match 'Windows 1[01]' }) }
        $best = $pref | Sort-Object { ToVer $_.Version } -Descending | Select-Object -First 1
        if (-not $best) { continue }
        if ($cur -and (ToVer $cur) -and ((ToVer $best.Version) -le (ToVer $cur))) { continue }
        $plan += [pscustomobject]@{ Name = $(if ($d.FriendlyName) { $d.FriendlyName } else { $d.InstanceId }); Cur = $cur; New = $best.Version; Guid = $best.Guid; Title = $best.Title }
    }
    Log "Catálogo: $($plan.Count) driver(s) mais novo(s) encontrado(s)"
    $inst = 0
    foreach ($p in $plan) {
        try {
            Log ("  {0}: {1} -> {2}" -f $p.Name, $(if ($p.Cur) { $p.Cur } else { 'sem driver' }), $p.New)
            $url = Get-CatalogUrl $p.Guid
            if (-not $url) { Log '    sem arquivo .cab para baixar, pulado'; continue }
            $url = $url -replace '^http://', 'https://'
            if (-not (Test-SafeUrl $url @('windowsupdate.com', 'microsoft.com'))) { Log '    endereço de download inesperado, pulado'; continue }
            $cab = Join-Path $tmp "$($p.Guid).cab"; $ex = Join-Path $tmp $p.Guid
            (New-CatClient).DownloadFile($url, $cab)
            New-Item -ItemType Directory -Path $ex -Force | Out-Null
            $x = Start-Process -FilePath 'expand.exe' -ArgumentList "-F:* `"$cab`" `"$ex`"" -Wait -PassThru -WindowStyle Hidden
            if (-not (Get-ChildItem $ex -Filter *.inf -Recurse -ErrorAction SilentlyContinue)) { Log '    pacote sem .inf, pulado'; continue }
            $pn = Start-Process -FilePath 'pnputil.exe' -ArgumentList "/add-driver `"$ex\*.inf`" /subdirs /install" -Wait -PassThru -WindowStyle Hidden
            if ($pn.ExitCode -in 0, 3010) { $inst++; Log '    instalado' } else { Log "    não aplicado (código $($pn.ExitCode))" }
        } catch { Log "    erro: $($_.Exception.Message)" }
    }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    $n = 0
    Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceID } | ForEach-Object { if ($before.ContainsKey($_.DeviceID) -and $before[$_.DeviceID] -ne [string]$_.DriverVersion) { $n++ } }
    $n = [math]::Max($n, $inst)
    Log "Drivers da web: $n atualizado(s)"
    @{ updated = $n; found = $plan.Count }
}
function Get-ExeFromCmd($cmd) {
    $c = [Environment]::ExpandEnvironmentVariables([string]$cmd)
    $m = [regex]::Match($c, '^\s*"([^"]+)"'); if ($m.Success) { return $m.Groups[1].Value }
    $m = [regex]::Match($c, '^\s*(.+?\.(exe|cmd|bat|lnk|vbs))', 'IgnoreCase'); if ($m.Success) { return $m.Groups[1].Value }
    ($c -split '\s+')[0]
}
$GameRx = 'Steam|Epic ?Games|EpicGamesLauncher|Battle\.net|Blizzard|EADesktop|\bEA ?app|Origin|Ubisoft|Uplay|UbisoftConnect|GOG ?Galaxy|GalaxyClient|Riot ?Client|RiotClient|Rockstar|Xbox|GamingApp|Overwolf|CurseForge|Playnite|HoYoPlay|miHoYo|Wargaming|Amazon ?Games|itch\.io|Bethesda|Battlestate|Garena|Medal|Discord'
function Test-WinItem($exe, $name, $cmd) {
    if ("$name $cmd" -match 'CleanPano') { return 'cleanpano' }
    if ("$name $cmd" -match $GameRx) { return '' }
    if ($exe -and $exe.StartsWith($env:windir, [StringComparison]::OrdinalIgnoreCase)) { return 'windows' }
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        $sig = Get-AuthenticodeSignature -LiteralPath $exe -ErrorAction SilentlyContinue
        if ($sig -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'O=Microsoft Corporation') { return 'windows' }
    }
    ''
}
function Get-StartupItems {
    $out = New-Object System.Collections.ArrayList
    $sa = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    $runs = @(
        @{ Key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKCU:\$sa\Run" },
        @{ Key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run" },
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run32" },
        @{ Key = 'HKCU:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKCU:\$sa\Run32" }
    )
    $list = @()
    foreach ($r in $runs) {
        $p = Get-ItemProperty -Path $r.Key -ErrorAction SilentlyContinue
        if ($p) { foreach ($n in ($p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' })) { $list += @{ type = 'reg'; appr = $r.Appr; val = $n.Name; cmd = [string]$n.Value; exe = (Get-ExeFromCmd $n.Value) } } }
    }
    $sh = New-Object -ComObject WScript.Shell
    foreach ($f in @(@{ Dir = [Environment]::GetFolderPath('Startup'); Appr = "HKCU:\$sa\StartupFolder" }, @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Appr = "HKLM:\$sa\StartupFolder" })) {
        Get-ChildItem -Path $f.Dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' } | ForEach-Object {
            $tg = $_.FullName; if ($_.Extension -eq '.lnk') { try { $tg = $sh.CreateShortcut($_.FullName).TargetPath } catch {} }
            $list += @{ type = 'folder'; appr = $f.Appr; val = $_.Name; cmd = $tg; exe = $tg }
        }
    }
    foreach ($e in $list) {
        $en = $true
        $b = (Get-ItemProperty -Path $e.appr -Name $e.val -ErrorAction SilentlyContinue).($e.val)
        if ($b -is [byte[]] -and $b.Length -gt 0) { $en = (($b[0] -band 1) -eq 0) }
        $vi = $null; if ($e.exe -and (Test-Path -LiteralPath $e.exe -PathType Leaf)) { $vi = (Get-Item -LiteralPath $e.exe).VersionInfo }
        $nm = $(if ($vi -and $vi.FileDescription) { $vi.FileDescription.Trim() } else { [IO.Path]::GetFileNameWithoutExtension($e.val) })
        [void]$out.Add(@{ id = "$($e.type)|$($e.appr)|$($e.val)"; type = $e.type; appr = $e.appr; val = $e.val; name = $nm; publisher = $(if ($vi) { [string]$vi.CompanyName } else { '' }); enabled = $en; exe = [string]$e.exe; kind = (Test-WinItem $e.exe $e.val $e.cmd) })
    }
    $base = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    Get-ChildItem -Path $base -ErrorAction SilentlyContinue | ForEach-Object {
        $pkg = $_.PSChildName
        Get-ChildItem -Path $_.PSPath -ErrorAction SilentlyContinue | ForEach-Object {
            $st = (Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue).State
            if ($null -ne $st -and $_.PSChildName -ne 'Schemas') {
                $nm = ($pkg -split '_')[0] -replace '^[0-9A-F]+\.', ''
                [void]$out.Add(@{ id = "appx|$($_.PSPath)"; type = 'appx'; appr = $_.PSPath; val = 'State'; name = $nm; publisher = ''; enabled = ($st -in 2, 4); pkg = $pkg; kind = $(if ($pkg -match $GameRx) { '' } elseif ($pkg -match '^(Microsoft|MicrosoftWindows|Windows)\.') { 'windows' } else { '' }) })
            }
        }
    }
    # tarefas agendadas que abrem programas no logon (muitos launchers de jogo usam isso)
    try {
        foreach ($tk in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })) {
            $lg = @($tk.Triggers | Where-Object { $_.CimClass.CimClassName -in 'MSFT_TaskLogonTrigger', 'MSFT_TaskBootTrigger' })
            if (-not $lg.Count) { continue }
            $ac = @($tk.Actions | Where-Object { $_.Execute }) | Select-Object -First 1
            if (-not $ac) { continue }
            $exe = Get-ExeFromCmd ('"' + [Environment]::ExpandEnvironmentVariables($ac.Execute).Trim('"') + '"')
            $all = "$($tk.TaskName) $exe $($ac.Arguments)"
            if ($all -notmatch $GameRx -and $all -match 'updat|telemetry|crash|repair|maintenance') { continue }  # atualizadores ficam
            $vi = $null; if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) { $vi = (Get-Item -LiteralPath $exe).VersionInfo }
            $nm = $(if ($vi -and $vi.FileDescription) { $vi.FileDescription.Trim() } else { $tk.TaskName })
            [void]$out.Add(@{ id = "task|$($tk.TaskPath)|$($tk.TaskName)"; type = 'task'; appr = $tk.TaskPath; val = $tk.TaskName; name = $nm; publisher = $(if ($vi) { [string]$vi.CompanyName } else { '' }); enabled = ($tk.State -ne 'Disabled'); exe = [string]$exe; kind = (Test-WinItem $exe $tk.TaskName $all) })
        }
    } catch {}
    @($out.ToArray())
}
# fecha os programas que vão sair da inicialização (alguns não aceitam ser desativados abertos)
function Stop-StartupProcs($items) {
    $exes = @{}; $dirs = New-Object System.Collections.ArrayList; $pkgs = New-Object System.Collections.ArrayList
    foreach ($it in $items) {
        if ($it.type -eq 'appx') { if ($it.pkg) { [void]$pkgs.Add(('\windowsapps\' + (([string]$it.pkg) -split '_')[0]).ToLower()) }; continue }
        $e = [string]$it.exe
        if (-not $e -or $e.StartsWith($env:windir, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $exes[$e.ToLower()] = $true
        $d = ''; try { $d = ([string](Split-Path $e -Parent)).TrimEnd('\') } catch {}
        # fecha a pasta inteira só quando ela é a pasta do próprio programa
        if ($d -and $d.Split('\').Count -ge 2 -and $d -notmatch '\\(Program Files( \(x86\))?|ProgramData|Windows|AppData|AppData\\(Local|Roaming|LocalLow)|Programs|Users|Users\\[^\\]+|Desktop|Documents|Downloads)$') { [void]$dirs.Add($d.ToLower() + '\') }
    }
    $kill = New-Object System.Collections.ArrayList
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($p.Id -eq $PID) { continue }
        $pp = ''; try { $pp = [string]$p.Path } catch {}
        if (-not $pp -or $pp -match 'CleanPano') { continue }
        $l = $pp.ToLower(); $hit = $exes.ContainsKey($l)
        if (-not $hit) { foreach ($d in $dirs) { if ($l.StartsWith($d)) { $hit = $true; break } } }
        if (-not $hit) { foreach ($k in $pkgs) { if ($l.Contains($k)) { $hit = $true; break } } }
        if ($hit) { [void]$kill.Add($p) }
    }
    if (-not $kill.Count) { return 0 }
    foreach ($p in $kill) { try { if ($p.MainWindowHandle -ne [IntPtr]::Zero) { [void]$p.CloseMainWindow() } } catch {} }
    Start-Sleep -Milliseconds 1500
    $names = @{}
    foreach ($p in $kill) { try { $p.Refresh(); if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }; $names[$p.ProcessName] = $true } catch {} }
    Start-Sleep -Milliseconds 800
    foreach ($n in $names.Keys) { Log "  fechado: $n" }
    $names.Count
}
function Set-StartupItem($it, [bool]$on) {
    if ($it.type -eq 'task') { if ($on) { Enable-ScheduledTask -TaskPath $it.appr -TaskName $it.val -ErrorAction Stop | Out-Null } else { Disable-ScheduledTask -TaskPath $it.appr -TaskName $it.val -ErrorAction Stop | Out-Null }; return }
    if ($it.type -eq 'appx') { Set-ItemProperty -Path $it.appr -Name 'State' -Value $(if ($on) { 2 } else { 1 }) -Type DWord -ErrorAction Stop; return }
    if (-not (Test-Path $it.appr)) { New-Item -Path $it.appr -Force | Out-Null }
    $ft = [BitConverter]::GetBytes([DateTime]::Now.ToFileTime())
    $v = [byte[]]($(if ($on) { 2 } else { 3 }), 0, 0, 0) + $(if ($on) { [byte[]](0, 0, 0, 0, 0, 0, 0, 0) } else { $ft })
    Set-ItemProperty -Path $it.appr -Name $it.val -Value ([byte[]]$v) -Type Binary -ErrorAction Stop
}
# lista "manter": programas que o usuário desmarcou e que o botão nunca desativa.
# Fica no registro (HKLM\SOFTWARE\CleanPano), fora da pasta do app, para valer mesmo depois de desinstalar e instalar de novo.
# Na edição Store fica num arquivo junto dos dados do app (startup-keep.json), removido na desinstalação.
$KeepKey = 'HKLM:\SOFTWARE\CleanPano'
$KeepFile = Join-Path $sync.DataDir 'startup-keep.json'
function Get-StartupKeep {
    if ($sync.Store) { try { return @(Get-Content $KeepFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json | Where-Object { $_ }) } catch { return @() } }
    try { @((Get-ItemProperty -Path $KeepKey -Name StartupKeep -ErrorAction Stop).StartupKeep | Where-Object { $_ }) } catch { @() }
}
function Set-StartupKeep($ids) {
    if ($sync.Store) { $ids = @($ids | Where-Object { $_ } | Select-Object -Unique); ConvertTo-Json -InputObject @([string[]]$ids) | Set-Content -Path $KeepFile -Encoding UTF8; return }
    if (-not (Test-Path $KeepKey)) { New-Item -Path $KeepKey -Force | Out-Null }
    $ids = @($ids | Where-Object { $_ } | Select-Object -Unique)
    if ($ids.Count) { New-ItemProperty -Path $KeepKey -Name StartupKeep -PropertyType MultiString -Value ([string[]]$ids) -Force | Out-Null }
    else { Remove-ItemProperty -Path $KeepKey -Name StartupKeep -ErrorAction SilentlyContinue }
}
function Set-KeepOne([string]$id, [bool]$keep) {
    $k = @(Get-StartupKeep | Where-Object { $_ -ne $id }); if ($keep) { $k += $id }; Set-StartupKeep $k
}
function Get-StartupState {
    $items = Get-StartupItems
    $kp = @(Get-StartupKeep); foreach ($i in $items) { $i.keep = ($kp -contains $i.id) }
    $f = Join-Path $sync.DataDir 'startup-disabled.json'
    $mine = @(); if (Test-Path $f) { try { $mine = @(Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {} }
    @{ items = $items; active = @($items | Where-Object { $_.enabled -and -not $_.kind -and -not $_.keep }).Count; mine = $mine.Count }
}
'@
. ([ScriptBlock]::Create($Core))

$J_Analyze = @'
$res = @{}
foreach ($t in Get-Targets) {
    $f = @(Get-TargetFiles $t)
    $res[$t.Name] = [double](($f | Measure-Object Length -Sum).Sum)
    Log ("{0,-28} {1,7} arquivos   {2}" -f $t.Name, $f.Count, (Fmt $res[$t.Name]))
}
$res['Lixeira'] = Get-RecycleSize
Log ("{0,-28} {1,7}            {2}" -f 'Lixeira', '', (Fmt $res['Lixeira']))
$sync.Result = $res
'@

$J_Clean = @'
$r = Invoke-Clean $Selected $true
Log ("TOTAL LIBERADO: {0}  (arquivos em uso foram ignorados)" -f (Fmt $r.freed))
if ($r.locked -gt 0) { Log "$($r.locked) arquivo(s) em uso ficaram (o total real pode ser um pouco maior)" }
$sync.Result = $r.freed
'@

$J_Dism = @'
Log 'DISM: removendo componentes antigos (pode levar 10-30 min)...'
Run-Exe 'dism.exe' @('/Online', '/Cleanup-Image', '/StartComponentCleanup')
'@

$J_Sfc = @'
Log 'SFC: verificando arquivos do sistema (~15 min)...'
Run-Exe 'sfc.exe' @('/scannow')
'@

$J_Startup = @'
$st = Get-StartupState
Log "$($st.active) programa(s) de terceiros iniciam com o Windows"
$sync.Result = $st
'@
$J_StartupOff = @'
$f = Join-Path $sync.DataDir 'startup-disabled.json'
$mine = New-Object System.Collections.ArrayList
if (Test-Path $f) { try { foreach ($x in @(Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json)) { [void]$mine.Add($x) } } catch {} }
$n = 0
$kp = @(Get-StartupKeep)
$all = @(Get-StartupItems | Where-Object { $_.enabled -and -not $_.kind })
$todo = @($all | Where-Object { $kp -notcontains $_.id })
foreach ($it in @($all | Where-Object { $kp -contains $_.id })) { Log "  mantido (desmarcado pelo usuário): $($it.name)" }
if ($todo.Count) { Log 'Fechando os programas antes de desativar...'; try { [void](Stop-StartupProcs $todo) } catch { Log "  aviso: $($_.Exception.Message)" } }
foreach ($it in $todo) {
    try { Set-StartupItem $it $false; $n++; [void]$mine.Add(@{ id = $it.id; type = $it.type; appr = $it.appr; val = $it.val; name = $it.name }); Log "  desativado: $($it.name)" } catch { Log "  não foi possível desativar $($it.name): $($_.Exception.Message)" }
}
ConvertTo-Json -InputObject @($mine.ToArray()) -Depth 4 | Set-Content -Path $f -Encoding UTF8
Log "$n programa(s) removido(s) da inicialização"
$st = Get-StartupState; $st.changed = $n
$sync.Result = $st
'@
$J_StartupSet = @'
# reativa um programa da lista e marca como "manter" (o botão não desativa mais)
$it = @(Get-StartupItems | Where-Object { $_.id -eq [string]$Id }) | Select-Object -First 1
if ($it) {
    try {
        Set-StartupItem $it $true
        Set-KeepOne $it.id $true
        $f = Join-Path $sync.DataDir 'startup-disabled.json'
        if (Test-Path $f) { try { $rest = @(Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json | Where-Object { $_.id -ne $it.id }); ConvertTo-Json -InputObject @($rest) -Depth 4 | Set-Content -Path $f -Encoding UTF8 } catch {} }
        Log "  reativado e mantido na inicialização: $($it.name)"
    } catch { Log "  não foi possível reativar $($it.name): $($_.Exception.Message)" }
} else { Log '  programa não encontrado na lista de inicialização' }
$sync.Result = Get-StartupState
'@
$J_StartupUndo = @'
$f = Join-Path $sync.DataDir 'startup-disabled.json'
$n = 0
if (Test-Path $f) {
    foreach ($x in @(Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json)) { try { Set-StartupItem $x $true; $n++; Log "  reativado: $($x.name)" } catch {} }
    Remove-Item $f -Force -ErrorAction SilentlyContinue
}
Log "$n programa(s) reativado(s) na inicialização"
$st = Get-StartupState; $st.changed = $n
$sync.Result = $st
'@
$J_Repair = @'
Log 'Reparo do Windows 1/2: verificando a imagem do sistema (DISM RestoreHealth, ~10-20 min)...'
Run-Exe 'dism.exe' @('/Online', '/Cleanup-Image', '/RestoreHealth')
$d = $LASTEXITCODE
Log 'Reparo do Windows 2/2: verificando arquivos do sistema (SFC, ~15 min)...'
$lines = New-Object System.Collections.ArrayList
& sfc.exe /scannow 2>&1 | ForEach-Object { $s = (($_ | Out-String) -replace "`0", '').Split("`r") | Where-Object { $_.Trim() } | Select-Object -Last 1; if ($s -and $s -notmatch '\d+%') { [void]$lines.Add($s.Trim()); Log $s.Trim() } }
$all = ($lines -join ' ')
$res = $(if ($all -match 'did not find any integrity|não encontrou nenhuma viola|no encontró ninguna infracción') { 'ok' } elseif ($all -match 'successfully repaired|reparou-os com êxito|los reparó correctamente') { 'fixed' } elseif ($all -match 'unable to fix|não pôde reparar|no pudo reparar') { 'partial' } else { 'done' })
Log "Reparo do Windows concluído ($res). Reinicie o PC para finalizar."
$sync.Result = @{ result = $res; dism = $d }
'@


$J_TopProc = @'
Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 10 | ForEach-Object {
    Log ("{0,-28} RAM {1,10}   CPU {2,8}s" -f $_.Name, (Fmt $_.WorkingSet64), [math]::Round($_.CPU, 1))
}
'@

$J_Ping = @'
$p = New-Object System.Net.NetworkInformation.Ping
$all = @()
foreach ($h in '1.1.1.1', '8.8.8.8', 'google.com') {
    $t = @(1..4 | ForEach-Object { try { $r = $p.Send($h, 2000); if ($r.Status -eq 'Success') { [int]$r.RoundtripTime } } catch {} })
    if ($t.Count) { $avg = [math]::Round(($t | Measure-Object -Average).Average); $all += $avg; Log ("{0,-12} média {1} ms  ({2}/4 ok)" -f $h, $avg, $t.Count) }
    else { Log "$h sem resposta" }
}
$sync.Result = $(if ($all.Count) { [math]::Round(($all | Measure-Object -Average).Average) } else { $null })
'@

$J_Speed = @'
Log 'Baixando 25 MB de teste (Cloudflare)...'
try {
    $wc = New-Object Net.WebClient
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $d = $wc.DownloadData('https://speed.cloudflare.com/__down?bytes=25000000')
    $sw.Stop()
    $mbps = [math]::Round(($d.Length * 8) / $sw.Elapsed.TotalSeconds / 1e6, 1)
    Log "Download: $mbps Mbps"
    $sync.Result = $mbps
} catch { Log "Falha no teste: $($_.Exception.Message)" }
'@

$J_FlushDns = @'
Clear-DnsClientCache
Run-Exe 'ipconfig.exe' @('/flushdns')
'@

$J_SetDns = @'
$ads = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
if (-not $ads.Count) { Log 'Nenhum adaptador físico ativo'; return }
foreach ($a in $ads) {
    switch ($Mode) {
        'cf'   { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '1.1.1.1', '1.0.0.1'; Log "DNS Cloudflare aplicado em $($a.Name)" }
        'g'    { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '8.8.8.8', '8.8.4.4'; Log "DNS Google aplicado em $($a.Name)" }
        'auto' { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses; Log "DNS automático (provedor) em $($a.Name)" }
    }
}
Clear-DnsClientCache
'@

$J_ResetNet = @'
Run-Exe 'netsh.exe' @('winsock', 'reset')
Run-Exe 'netsh.exe' @('int', 'ip', 'reset')
Clear-DnsClientCache
Log 'Pilha de rede resetada. REINICIE o computador.'
'@

$J_Drivers = @'
$rows = @(Get-CimInstance Win32_PnPSignedDriver | Where-Object DeviceName | Sort-Object DeviceClass, DeviceName | ForEach-Object {
    [pscustomobject]@{ Classe = $_.DeviceClass; Dispositivo = $_.DeviceName; Versao = $_.DriverVersion; Data = $(if ($_.DriverDate) { $_.DriverDate.ToString('yyyy-MM-dd') } else { '' }); Fabricante = $_.Manufacturer }
})
$csv = Join-Path $sync.LogDir ("drivers_{0:yyyy-MM-dd}.csv" -f (Get-Date))
$rows | Export-Csv $csv -NoTypeInformation -Encoding UTF8
Log "$($rows.Count) drivers listados -> $csv"
$sync.Result = $rows
'@

$J_BadDev = @'
$rows = @(Get-PnpDevice -PresentOnly | Where-Object { $_.Status -in 'Error', 'Degraded', 'Unknown' } | ForEach-Object {
    [pscustomobject]@{ Status = [string]$_.Status; Classe = $_.Class; Nome = $_.FriendlyName; Id = $_.InstanceId }
})
if ($rows.Count) { foreach ($r in $rows) { Log "PROBLEMA: $($r.Nome) [$($r.Status)]" } } else { Log 'Nenhum dispositivo com problema' }
$sync.Result = $rows
'@

$J_WUSearch = @'
Log "Buscando atualizações ($Type) no Windows Update..."
try {
    $s = New-Object -ComObject Microsoft.Update.Session
    $r = $s.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='$Type'")
    foreach ($u in $r.Updates) { Log "  - $($u.Title)" }
    Log "$($r.Updates.Count) pendente(s)"
    $sync.Result = [int]$r.Updates.Count
} catch { Log "Erro no Windows Update: $($_.Exception.Message)"; $sync.Result = 0 }
'@

$J_WUInstall = @'
try {
    $s = New-Object -ComObject Microsoft.Update.Session
    $r = $s.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='$Type'")
    $col = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $r.Updates) { if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$col.Add($u) }
    Log "Baixando $($col.Count) atualização(ões)..."
    $dl = $s.CreateUpdateDownloader(); $dl.Updates = $col; [void]$dl.Download()
    Log 'Instalando...'
    $in = $s.CreateUpdateInstaller(); $in.Updates = $col; $res = $in.Install()
    $codes = @{ 2 = 'Sucesso'; 3 = 'Sucesso com erros'; 4 = 'Falhou'; 5 = 'Cancelado' }
    Log ("Resultado: {0}. Reiniciar necessário: {1}" -f $codes[[int]$res.ResultCode], $(if ($res.RebootRequired) { 'SIM' } else { 'não' }))
} catch { Log "Erro: $($_.Exception.Message)" }
'@

$J_Winget = @'
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Log 'winget não encontrado (instale "App Installer" na Microsoft Store)'; return }
if ($All) { Run-Exe 'winget' @('upgrade', '--all', '--silent', '--accept-source-agreements', '--accept-package-agreements') }
else { Run-Exe 'winget' @('upgrade', '--accept-source-agreements') }
'@

$J_Restore = @'
try {
    Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
    Checkpoint-Computer -Description "CleanPano $(Get-Date -f 'yyyy-MM-dd HH:mm')" -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
    Log 'Ponto de restauração criado'
} catch { Log "Não foi possível criar (o Windows permite 1 a cada 24h): $($_.Exception.Message)" }
'@


$J_Optimize = @'
$plan = @()
# navegadores primeiro: no início com o Windows o usuário ainda não abriu o navegador; depois do ponto de restauração já estaria usando
$plan += , @('browsers', 'Cache dos navegadores')
if ($DoRestore) { $plan += , @('restore', 'Ponto de restauração') }
$plan += , @('temp', 'Arquivos temporários')
$plan += , @('logs', 'Logs e relatórios de erro')
$plan += , @('system', 'Caches do Windows e lixeira')
if ($DoNet -ne $false) { $plan += , @('net', 'DNS automático e cache') }
if ($DoGpu -or $DoDrivers) { $plan += , @('hw', 'Reconhecer hardware') }
if ($DoGpu) { $plan += , @('gpu', 'Driver da placa de vídeo') }
if ($DoDrivers) { $plan += , @('drivers', 'Atualizar drivers') }
if ($DoWinget) { $plan += , @('winget', 'Atualizar programas') }
if ($DoDism) { $plan += , @('dism', 'Limpeza profunda do Windows (DISM)') }
$sync.Steps = @($plan | ForEach-Object { [hashtable]::Synchronized(@{ id = $_[0]; name = $_[1]; state = 'wait'; detail = '' }) })
function Step($id, $state, $detail) { foreach ($s in $sync.Steps) { if ($s.id -eq $id) { $s.state = $state; if ($null -ne $detail) { $s.detail = [string]$detail } } } }
$groups = @{
    temp     = @('Temp do usuário', 'Temp do Windows')
    logs     = @('Relatórios de erro', 'Logs do Windows')
    browsers = @('Cache do Google Chrome', 'Cache do Microsoft Edge', 'Cache do Firefox')
    system   = @('Cache do Windows Update', 'Cache de miniaturas', 'Cache de shaders (DirectX)', 'Lixeira')
}
$total = 0; $hwOK = $false; $inv = $null
foreach ($p in $plan) {
    $id = $p[0]
    if ($id -in 'gpu', 'drivers' -and -not $hwOK) { Step $id 'skip' 'hardware não reconhecido'; Log "$($p[1]): pulado (hardware não reconhecido)"; continue }
    Step $id 'run' $null
    Log "-- $($p[1])"
    try {
        if ($id -eq 'hw') {
            $inv = Get-HwInventory
            $n = @($inv.items).Count
            $hwOK = $n -gt 0
            Step $id $(if ($hwOK) { 'ok' } else { 'err' }) $(if ($hwOK) { "$n componentes reconhecidos" } else { 'hardware não reconhecido' })
        }
        elseif ($id -eq 'restore') {
            try {
                Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
                Checkpoint-Computer -Description "CleanPano $(Get-Date -f 'yyyy-MM-dd HH:mm')" -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
                Log 'Ponto de restauração criado'; Step $id 'ok' 'criado agora'
            } catch { Log 'Ponto de restauração: o Windows só permite 1 a cada 24h'; Step $id 'skip' 'já existe um nas últimas 24h' }
        }
        elseif ($groups.ContainsKey($id)) {
            $r = Invoke-Clean $groups[$id] $true
            $total += $r.freed
            if ($r.blocked) { Step $id 'skip' 'exclusões ilegíveis: não limpou por segurança' }
            elseif (@($r.excluded).Count -ge $groups[$id].Count) { Step $id 'skip' 'excluído por você' }
            else {
                $d = Fmt $r.freed
                if ($r.locked -gt 0) { $d += " · $($r.locked) em uso" }
                if (@($r.excluded).Count) { $d += " · excluído: $(@($r.excluded).Count)" }
                if ($r.skipped.Count) { $d += " · pulado: $($r.skipped -join ', ') (aberto)" }
                Step $id 'ok' $d
            }
        }
        elseif ($id -eq 'net') {
            $nd = 0
            foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up')) {
                try { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop; $nd++; Log "DNS automático (provedor) em $($a.Name)" } catch { Log "não foi possível ajustar o DNS de $($a.Name): $($_.Exception.Message)" }
            }
            Clear-DnsClientCache
            Run-Exe 'ipconfig.exe' @('/flushdns')
            Run-Exe 'netsh.exe' @('interface', 'ip', 'delete', 'arpcache')
            Step $id 'ok' $(if ($nd) { 'DNS automático · cache e ARP limpos' } else { 'DNS e ARP limpos' })
        }
        elseif ($id -eq 'dism') {
            $cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
            if ((Test-Path "$cbs\RebootPending") -or (Test-Path "$cbs\PackagesPending")) {
                # com atualização esperando reiniciar o DISM sempre recusa a limpeza; não é erro
                Log 'DISM: o Windows tem atualização esperando reiniciar. A limpeza profunda roda depois que o PC for reiniciado.'
                Step $id 'skip' 'reinicie o PC para liberar'
            } else {
                $before = (New-Object System.IO.DriveInfo 'C').TotalFreeSpace
                Log 'DISM: removendo versões antigas de componentes (pode levar 10-30 min)...'
                $global:LASTEXITCODE = 0
                $dout = New-Object System.Collections.ArrayList
                & dism.exe /Online /Cleanup-Image /StartComponentCleanup 2>&1 | ForEach-Object {
                    $ln = (($_ | Out-String) -replace "`0", '').Split("`r") | Where-Object { $_.Trim() } | Select-Object -Last 1
                    if ($ln -and $ln -notmatch '^\s*[-\\|/]\s*$' -and $ln -notmatch '[█▒]' -and $ln -notmatch '\d+[.,]\d+%') { Log $ln.Trim(); [void]$dout.Add($ln.Trim()) }
                }
                $code = [int64]$LASTEXITCODE
                $hex = '0x{0:X8}' -f ($code -band 4294967295L)
                $all = ($dout -join ' ')
                $gain = [math]::Max(0, (New-Object System.IO.DriveInfo 'C').TotalFreeSpace - $before)
                $total += $gain
                if ($code -in 0, 3010) { Step $id 'ok' $(if ($gain -gt 1MB) { "$(Fmt $gain) liberados" } else { 'nada antigo para remover' }) }
                elseif ($hex -in '0x800F0806', '0x800F082F' -or $all -match '0x800f0806|0x800f082f|pending|pendente|pendiente') {
                    Log "DISM: recusado pelo Windows por atualização pendente ($hex). Reinicie o PC e otimize de novo."
                    Step $id 'skip' 'reinicie o PC para liberar'
                }
                else { Log "DISM terminou com erro $hex"; Step $id 'err' "erro $hex (veja Atividade)" }
            }
        }
        elseif ($id -eq 'gpu') {
            $gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic|Remote|Virtual|Mirror|Parsec|Meta|Indirect' -and $_.PNPDeviceID -match '^PCI' })
            if (-not $gpus.Count) { Step $id 'skip' 'nenhuma placa de vídeo encontrada' }
            else {
                $res = @(); $gerr = $false
                Log "Placas de vídeo: $(($gpus | ForEach-Object { $_.Name }) -join ', ')"
                $col = @()
                if ($UseWU) {
                $s = New-Object -ComObject Microsoft.Update.Session
                $sr = $s.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Driver'")
                $col = New-Object -ComObject Microsoft.Update.UpdateColl
                foreach ($u in $sr.Updates) { if ($u.DriverClass -eq 'Display') { Log "  - $($u.Title)"; if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$col.Add($u) } }
                if ($col.Count) {
                    Log "Instalando $($col.Count) driver(s) de vídeo do Windows Update..."
                    $dl = $s.CreateUpdateDownloader(); $dl.Updates = $col; [void]$dl.Download()
                    $in = $s.CreateUpdateInstaller(); $in.Updates = $col; [void]$in.Install()
                    $res += "$($col.Count) driver(s) de vídeo via Windows Update"
                }
                }
                foreach ($g in @($gpus | Where-Object { $_.Name -match 'NVIDIA' -and $_.Name -match 'GeForce|RTX|GTX' -and $_.Name -notmatch 'Quadro|RTX A\d|Tesla' })) {
                    try {
                        $cur = $null; $dir = $null
                        $p = ([string]$g.DriverVersion).Split('.')
                        if ($p.Count -ge 4) { $dg = $p[2] + $p[3]; $dg = $dg.Substring([math]::Max(0, $dg.Length - 5)); $cur = $dg.Substring(0, 3) + '.' + $dg.Substring(3) }
                        $api = 'https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup&psid=120&pfid=929&osID=57&languageCode=1033&isWHQL=1&dch=1&sort1=0&numberOfResults=1'
                        $di = ((New-Object Net.WebClient).DownloadString($api) | ConvertFrom-Json).IDS[0].downloadInfo
                        $new = [string]$di.Version; $url = [string]$di.DownloadURL
                        if ($cur -and ([version]$new -le [version]$cur)) { Log "NVIDIA: já na versão mais nova ($cur)"; $res += "NVIDIA já na versão mais nova ($cur)"; continue }
                        if (Get-CimInstance Win32_Battery) { $url = $url -replace '-desktop-', '-notebook-' }
                        $url = $url -replace '^http://', 'https://'
                        if (-not (Test-SafeUrl $url @('nvidia.com'))) { throw 'endereço de download inesperado' }
                        Clear-SafeDirs
                        $dir = New-SafeDir
                        $file = Join-Path $dir "nvidia-$new.exe"
                        Log "NVIDIA: baixando driver $new (~800 MB)..."
                        try { Start-BitsTransfer -Source $url -Destination $file -ErrorAction Stop } catch { (New-Object Net.WebClient).DownloadFile($url, $file) }
                        if (-not (Test-Path $file) -or (Get-Item $file).Length -lt 100MB) { throw 'download incompleto do driver' }
                        if (-not (Test-Signed $file 'NVIDIA Corporation')) { Remove-Item -LiteralPath $dir -Recurse -Force; throw 'assinatura digital da NVIDIA inválida, driver não instalado' }
                        $seven = Join-Path $dir '7zr.exe'
                        Log 'NVIDIA: baixando extrator 7-Zip (oficial)...'; (New-Object Net.WebClient).DownloadFile('https://www.7-zip.org/a/7zr.exe', $seven)
                        $ex = Join-Path $dir "nvidia-$new"
                        Remove-Item $ex -Recurse -Force -ErrorAction SilentlyContinue
                        Log 'NVIDIA: extraindo instalador...'
                        $z = Start-Process -FilePath $seven -ArgumentList 'x', "`"$file`"", "-o`"$ex`"", '-y' -Wait -PassThru -WindowStyle Hidden
                        $setup = Join-Path $ex 'setup.exe'
                        if (-not (Test-Path $setup)) { Remove-Item -LiteralPath $dir -Recurse -Force; throw "não foi possível extrair o instalador (7-Zip código $($z.ExitCode))" }
                        if (-not (Test-Signed $setup 'NVIDIA Corporation')) { Remove-Item -LiteralPath $dir -Recurse -Force; throw 'assinatura digital do instalador NVIDIA inválida, não instalado' }
                        Log "NVIDIA: instalando $new (a tela pode piscar)..."
                        $pr = Start-Process -FilePath $setup -ArgumentList '-s', '-noreboot', '-noeula' -PassThru -WindowStyle Hidden
                        if (-not $pr.WaitForExit(1800000)) { try { $pr.Kill() } catch {}; throw 'instalação passou de 30 minutos e foi cancelada' }
                        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
                        Remove-Item 'C:\NVIDIA\DisplayDriver' -Recurse -Force -ErrorAction SilentlyContinue
                        if ($pr.ExitCode -in 0, 1) { Log "NVIDIA: $cur → $new instalado"; $res += "NVIDIA $cur → $new instalado" }
                        else { Log "NVIDIA: falha na instalação (código $($pr.ExitCode))"; $res += "NVIDIA: falha na instalação (código $($pr.ExitCode))"; $gerr = $true }
                    } catch { if ($dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }; Log "NVIDIA: erro - $($_.Exception.Message)"; $res += 'NVIDIA: falhou (veja Atividade)'; $gerr = $true }
                }
                foreach ($g in @($gpus | Where-Object { $_.Name -match 'AMD|Radeon|Intel' })) {
                    $res += "$($g.Name): atualizado na etapa de drivers pela web"
                }
                if (-not $res.Count) { $res += 'concluído' }
                Step $id $(if ($gerr) { 'err' } else { 'ok' }) ($res -join ' · ')
            }
        }
        elseif ($id -eq 'drivers') {
            $txt = @(); $derr = $false
            try {
                $w = Invoke-WebDrivers
                $txt += $(if ($w.updated -gt 0) { "$($w.updated) atualizado(s) pela web" } else { 'todos já atualizados (web)' })
            } catch { Log "Drivers da web: erro - $($_.Exception.Message)"; $txt += 'web: falhou (veja Atividade)'; $derr = $true }
            if ($UseWU) {
                Log 'Procurando drivers no Windows Update (opção ligada)...'
                $s = New-Object -ComObject Microsoft.Update.Session
                $sr = $s.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Driver'")
                if ($sr.Updates.Count) {
                    $col = New-Object -ComObject Microsoft.Update.UpdateColl
                    foreach ($u in $sr.Updates) { Log "  - $($u.Title)"; if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$col.Add($u) }
                    $dl = $s.CreateUpdateDownloader(); $dl.Updates = $col; [void]$dl.Download()
                    $in = $s.CreateUpdateInstaller(); $in.Updates = $col; $r2 = $in.Install()
                    $txt += "$($col.Count) via Windows Update"
                    if ($r2.RebootRequired) { $txt += 'reinicie o PC' }
                }
            }
            Step $id $(if ($derr) { 'err' } else { 'ok' }) ($txt -join ' · ')
        }
        elseif ($id -eq 'winget') {
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Step $id 'skip' 'winget não instalado' }
            else { Run-Exe 'winget' @('upgrade', '--all', '--silent', '--accept-source-agreements', '--accept-package-agreements'); Step $id 'ok' 'concluído' }
        }
    } catch { Log "Erro em $($p[1]): $($_.Exception.Message)"; Step $id 'err' 'falhou (veja Atividade)' }
}
Log ("OTIMIZAÇÃO CONCLUÍDA · {0} liberados" -f (Fmt $total))
$sync.Result = @{ hw = $inv; freed = [double]$total; steps = @($sync.Steps | ForEach-Object { @{ id = $_.id; name = $_.name; state = $_.state; detail = $_.detail } }) }
'@


$J_Hardware = @'
$sync.Result = Get-HwInventory
'@


$J_WebDrivers = @'
try { $sync.Result = Invoke-WebDrivers } catch { Log "Drivers da web: erro - $($_.Exception.Message)"; $sync.Result = $null }
'@

$Port = 8765
$UiDir = Join-Path $PSScriptRoot 'ui'
$UiFile = Join-Path $UiDir 'index.html'
$Mime = @{ js = 'text/javascript; charset=utf-8'; woff2 = 'font/woff2'; ico = 'image/x-icon'; png = 'image/png'; svg = 'image/svg+xml'; webp = 'image/webp'; css = 'text/css; charset=utf-8' }
$ErrFile = Join-Path $LogDir 'server_error.txt'
$script:CpuName = ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name).Trim()

# ===== Pendrives: formatar e gravar ISO =====
# Segurança: só discos USB/SD que não sejam o disco do Windows. A tela manda número + UniqueId do pendrive;
# aqui os dois são conferidos de novo antes de apagar qualquer coisa. O caminho do ISO nunca vem da tela:
# é o arquivo escolhido na janela "Abrir" do próprio Windows (guardado no motor).
$UsbCore = @'
function Get-UsbTarget($num, $uid) {
    $d = Get-Disk -Number ([int]$num) -ErrorAction Stop
    if ([string]$d.BusType -notin 'USB', 'SD', 'MMC') { throw 'este disco não é um pendrive/cartão' }
    if ($d.IsBoot -or $d.IsSystem) { throw 'este é o disco do Windows' }
    if (-not $uid -or [string]$d.UniqueId -ne [string]$uid) { throw 'o pendrive mudou; atualize a lista e escolha de novo' }
    $d
}
function Set-Prog($pct, [string]$stage) { $sync.Prog = @{ pct = [int]$pct; stage = $stage } }
function Reset-UsbDisk($d, [string]$style) {
    # diskpart "clean" + "convert": mais confiável que Clear-Disk/Initialize-Disk em pendrives (alguns ficam "já inicializados")
    $n = [int]$d.Number
    $dir = New-SafeDir; $f = Join-Path $dir 'dp.txt'
    Set-Content -LiteralPath $f -Encoding ASCII -Value @("select disk $n", 'attributes disk clear readonly noerr', 'online disk noerr', 'clean', "convert $($style.ToLower())", 'rescan')
    $out = & diskpart.exe /s $f 2>&1 | Out-String
    $code = $LASTEXITCODE
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    Update-HostStorageCache -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
    $d2 = Get-Disk -Number $n -ErrorAction Stop
    if ($code -ne 0 -or [string]$d2.PartitionStyle -ne $style) {
        $msg = (($out -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' '
        throw "não foi possível limpar o pendrive (diskpart $code): $msg"
    }
}
# O serviço "Detecção de Hardware do Shell" é quem abre a janela "Formatar disco" do Windows quando surge uma unidade nova.
# Fica pausado só enquanto o pendrive é preparado e volta no finally (se o app for fechado no meio, volta ao reiniciar o PC).
function Suspend-FormatPrompt { $script:HwWasOn = $false; try { $sv = Get-Service ShellHWDetection -ErrorAction Stop; if ($sv.Status -eq 'Running') { Stop-Service ShellHWDetection -Force -ErrorAction Stop; $script:HwWasOn = $true } } catch {} }
function Resume-FormatPrompt { if ($script:HwWasOn) { Start-Sleep -Seconds 2; Start-Service ShellHWDetection -ErrorAction SilentlyContinue; $script:HwWasOn = $false } }
function Clean-Label([string]$l, [int]$max) { $l = ($l -replace '[^A-Za-z0-9 _-]', '').Trim(); if (-not $l) { $l = 'USB' }; if ($l.Length -gt $max) { $l = $l.Substring(0, $max) }; $l.ToUpper() }
'@

$J_UsbFormat = @'
try {
    Set-Prog 2 'prepare'
    Suspend-FormatPrompt
    $d = Get-UsbTarget $Disk $Uid
    $fs = $(if ($Fs -in 'exFAT', 'NTFS', 'FAT32') { $Fs } else { 'exFAT' })
    if ($fs -eq 'FAT32' -and $d.Size -gt 32GB) { throw 'FAT32 só em pendrives de até 32 GB; use exFAT' }
    Log "Pendrive: formatando $($d.FriendlyName) ($([math]::Round($d.Size / 1GB, 1)) GB) em $fs"
    Reset-UsbDisk $d $(if ($d.Size -gt 2TB) { 'GPT' } else { 'MBR' })
    Set-Prog 40 'format'
    # partição sem letra até estar formatada: com letra o Windows abre a janela "Formatar disco" dele por cima
    $p = New-Partition -DiskNumber $d.Number -UseMaximumSize -ErrorAction Stop
    $lab = Clean-Label $Label $(if ($fs -eq 'NTFS') { 32 } else { 11 })
    $v = Format-Volume -Partition $p -FileSystem $fs -NewFileSystemLabel $lab -Confirm:$false -ErrorAction Stop
    Add-PartitionAccessPath -DiskNumber $d.Number -PartitionNumber $p.PartitionNumber -AssignDriveLetter -ErrorAction SilentlyContinue
    $p = Get-Partition -DiskNumber $d.Number -PartitionNumber $p.PartitionNumber
    Set-Prog 100 'done'
    Log "Pendrive pronto: $($p.DriveLetter): $fs '$lab'"
    $sync.Result = @{ ok = $true; letter = [string]$p.DriveLetter }
} catch { Log "Pendrive: erro: $($_.Exception.Message)"; $sync.Result = @{ ok = $false; error = $_.Exception.Message } }
finally { Resume-FormatPrompt }
'@

$J_UsbIso = @'
$mounted = $null
try {
    Set-Prog 1 'prepare'
    $d = Get-UsbTarget $Disk $Uid
    Suspend-FormatPrompt
    $iso = Get-Item -LiteralPath $Iso -ErrorAction Stop
    if ($iso.Extension -ne '.iso') { throw 'escolha um arquivo .iso' }
    if ($iso.Length -gt $d.Size) { throw "o ISO ($([math]::Round($iso.Length / 1GB, 1)) GB) não cabe no pendrive ($([math]::Round($d.Size / 1GB, 1)) GB)" }
    # o ISO não pode estar dentro do próprio pendrive que vai ser apagado
    $isoDisk = $null; try { $isoDisk = (Get-Partition -DriveLetter $iso.FullName.Substring(0, 1) -ErrorAction Stop).DiskNumber } catch {}
    if ($null -ne $isoDisk -and $isoDisk -eq $d.Number) { throw 'o ISO está dentro deste pendrive; copie o ISO para o PC primeiro' }
    if ($Mode -eq 'wtg' -and $Kind -eq 'windows') {
        # Windows portátil (Windows To Go): o Windows é instalado no pendrive e roda direto dele
        if ($d.Size -lt 28GB) { throw 'o Windows portátil precisa de um pendrive de 32 GB ou mais' }
        Log "Pendrive: instalando o Windows portátil ($($iso.Name), edição $Index) em $($d.FriendlyName). Pode levar de 20 a 90 minutos."
        $mounted = Mount-DiskImage -ImagePath $iso.FullName -PassThru -ErrorAction Stop
        $src = ((Get-Volume -DiskImage $mounted).DriveLetter + ':')
        $img = @("$src\sources\install.wim", "$src\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $img) { throw 'install.wim não encontrado no ISO' }
        Set-Prog 3 'format'
        Reset-UsbDisk $d 'MBR'
        # partição de boot FAT32 (UEFI e BIOS) + partição NTFS com o Windows
        $pS = New-Partition -DiskNumber $d.Number -Size 350MB -IsActive -ErrorAction Stop
        [void](Format-Volume -Partition $pS -FileSystem FAT32 -NewFileSystemLabel 'SYSTEM' -Confirm:$false -ErrorAction Stop)
        $pW = New-Partition -DiskNumber $d.Number -UseMaximumSize -ErrorAction Stop
        [void](Format-Volume -Partition $pW -FileSystem NTFS -NewFileSystemLabel 'WindowsUSB' -Confirm:$false -ErrorAction Stop)
        foreach ($pp in $pS, $pW) { Add-PartitionAccessPath -DiskNumber $d.Number -PartitionNumber $pp.PartitionNumber -AssignDriveLetter -ErrorAction Stop }
        $sL = [string](Get-Partition -DiskNumber $d.Number -PartitionNumber $pS.PartitionNumber).DriveLetter
        $wL = [string](Get-Partition -DiskNumber $d.Number -PartitionNumber $pW.PartitionNumber).DriveLetter
        if (-not $sL.Trim() -or -not $wL.Trim()) { throw 'o Windows não deu letra às partições do pendrive' }
        $W = "$($wL):"
        Set-Prog 5 'apply'
        $dir = New-SafeDir; $lo = Join-Path $dir 'dism.log'
        $dp = Start-Process dism.exe -ArgumentList @('/Apply-Image', "/ImageFile:$img", "/Index:$Index", "/ApplyDir:$W\") -WindowStyle Hidden -PassThru -RedirectStandardOutput $lo
        $null = $dp.Handle
        while (-not $dp.HasExited) {
            Start-Sleep -Seconds 2
            try {
                $fsr = [IO.File]::Open($lo, 'Open', 'Read', 'ReadWrite'); $sr = New-Object IO.StreamReader($fsr); $tx = $sr.ReadToEnd() -replace "`0", ''; $sr.Close()
                $mm = [regex]::Matches($tx, '(\d{1,3}(?:[.,]\d)?)%')
                if ($mm.Count) { $pv = [double]($mm[$mm.Count - 1].Groups[1].Value -replace ',', '.'); Set-Prog (5 + [math]::Min(100, $pv) * 0.85) 'apply' }
            } catch {}
        }
        $dp.WaitForExit()
        if ($dp.ExitCode -ne 0) { throw "falha ao instalar o Windows no pendrive (DISM $($dp.ExitCode))" }
        Set-Prog 91 'config'
        # SAN policy 4: com o Windows rodando do pendrive, os discos internos do PC ficam desligados (protege os dados do PC)
        $xml = Join-Path $dir 'san_policy.xml'
        Set-Content -LiteralPath $xml -Encoding UTF8 -Value @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="offlineServicing">
    <component name="Microsoft-Windows-PartitionManager" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <SanPolicy>4</SanPolicy>
    </component>
  </settings>
</unattend>
"@
        $up = Start-Process dism.exe -ArgumentList @("/Image:$W\", "/Apply-Unattend:$xml") -WindowStyle Hidden -PassThru -Wait
        if ($up.ExitCode -ne 0) { Log "Pendrive: aviso: política de discos não aplicada (DISM $($up.ExitCode))" }
        # marca o sistema como portátil (Windows To Go)
        & reg.exe load 'HKLM\CP_WTG' "$W\Windows\System32\config\SYSTEM" | Out-Null
        if ($LASTEXITCODE -eq 0) {
            & reg.exe add 'HKLM\CP_WTG\ControlSet001\Control' /v PortableOperatingSystem /t REG_DWORD /d 1 /f | Out-Null
            [gc]::Collect(); Start-Sleep -Milliseconds 500
            & reg.exe unload 'HKLM\CP_WTG' | Out-Null
        }
        Set-Prog 95 'boot'
        $bcd = Join-Path $W 'Windows\System32\bcdboot.exe'; if (-not (Test-Path $bcd)) { $bcd = 'bcdboot.exe' }
        $bp = Start-Process $bcd -ArgumentList @("$W\Windows", '/s', "$($sL):", '/f', 'ALL') -WindowStyle Hidden -PassThru -Wait
        if ($bp.ExitCode -ne 0) { throw "falha ao gravar o boot (bcdboot $($bp.ExitCode))" }
        Remove-PartitionAccessPath -DiskNumber $d.Number -PartitionNumber $pS.PartitionNumber -AccessPath "$($sL):\" -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        Set-Prog 100 'done'
        Log "Pendrive pronto: Windows portátil em $W (dê boot pelo pendrive)"
        $sync.Result = @{ ok = $true; letter = $wL }
    }
    elseif ($Kind -eq 'windows') {
        Log "Pendrive: gravando instalador do Windows ($($iso.Name)) em $($d.FriendlyName)"
        $mounted = Mount-DiskImage -ImagePath $iso.FullName -PassThru -ErrorAction Stop
        $src = ((Get-Volume -DiskImage $mounted).DriveLetter + ':')
        $wim = Join-Path $src 'sources\install.wim'; $esd = Join-Path $src 'sources\install.esd'
        if ((Test-Path $esd) -and (Get-Item $esd).Length -gt 4GB - 1) { throw 'install.esd maior que 4 GB: use um ISO oficial baixado do site da Microsoft' }
        $total = (Get-ChildItem -LiteralPath $src -Recurse -File -Force | Measure-Object Length -Sum).Sum
        if ($total -gt $d.Size) { throw 'os arquivos do Windows não cabem neste pendrive' }
        Set-Prog 5 'format'
        Reset-UsbDisk $d 'MBR'
        # FAT32 é o que todo PC com UEFI consegue dar boot; o Windows só formata FAT32 até 32 GB
        $size = [math]::Min([double]$d.Size - 2MB, 32GB - 1MB)
        $p = New-Partition -DiskNumber $d.Number -Size ([uint64]([math]::Floor($size / 1MB) * 1MB)) -IsActive -ErrorAction Stop
        [void](Format-Volume -Partition $p -FileSystem FAT32 -NewFileSystemLabel 'WININSTALL' -Confirm:$false -ErrorAction Stop)
        Add-PartitionAccessPath -DiskNumber $d.Number -PartitionNumber $p.PartitionNumber -AssignDriveLetter -ErrorAction Stop
        $p = Get-Partition -DiskNumber $d.Number -PartitionNumber $p.PartitionNumber
        if (-not $p.DriveLetter) { throw 'o Windows não deu uma letra ao pendrive' }
        $dst = "$($p.DriveLetter):"
        $vol0 = Get-Volume -DriveLetter $p.DriveLetter
        Set-Prog 10 'copy'
        $big = (Test-Path $wim) -and (Get-Item $wim).Length -gt 4GB - 1
        $rargs = @("$src\", "$dst\", '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
        if ($big) { $rargs += @('/XF', 'install.wim') }
        $rp = Start-Process robocopy.exe -ArgumentList $rargs -WindowStyle Hidden -PassThru
        $copyTotal = $(if ($big) { $total - (Get-Item $wim).Length } else { $total })
        while (-not $rp.HasExited) {
            Start-Sleep -Milliseconds 800
            $v = Get-Volume -DriveLetter $p.DriveLetter -ErrorAction SilentlyContinue
            if ($v -and $copyTotal -gt 0) { Set-Prog (10 + [math]::Min(1, ($vol0.SizeRemaining - $v.SizeRemaining) / $copyTotal) * $(if ($big) { 50 } else { 85 })) 'copy' }
        }
        if ($rp.ExitCode -ge 8) { throw "falha ao copiar os arquivos (robocopy $($rp.ExitCode))" }
        if ($big) {
            # arquivo maior que 4 GB não cabe em FAT32: o próprio DISM divide em partes .swm (método oficial da Microsoft)
            Set-Prog 62 'split'
            Log 'Pendrive: dividindo install.wim em partes (FAT32 não aceita arquivo > 4 GB)...'
            $dp = Start-Process dism.exe -ArgumentList @('/Split-Image', "/ImageFile:$wim", "/SWMFile:$dst\sources\install.swm", '/FileSize:3800') -WindowStyle Hidden -PassThru -Wait
            if ($dp.ExitCode -ne 0) { throw "falha ao dividir install.wim (DISM $($dp.ExitCode))" }
        }
        Set-Prog 96 'boot'
        # setor de boot para PCs antigos (BIOS/Legacy); PCs com UEFI dão boot sem isso
        $bs = Join-Path $src 'boot\bootsect.exe'
        if (Test-Path $bs) { $bp = Start-Process $bs -ArgumentList @('/nt60', $dst, '/mbr', '/force') -WindowStyle Hidden -PassThru -Wait; if ($bp.ExitCode -ne 0) { Log 'Pendrive: boot BIOS/Legacy não aplicado (o boot UEFI funciona normalmente)' } }
        Set-Prog 100 'done'
        Log "Pendrive pronto: instalador do Windows em $dst"
        $sync.Result = @{ ok = $true; letter = [string]$p.DriveLetter }
    }
    elseif ($Kind -eq 'hybrid') {
        # ISOs de Linux (híbridos): cópia setor a setor, como o modo DD do Rufus / balenaEtcher
        Log "Pendrive: gravando $($iso.Name) em $($d.FriendlyName) (setor a setor)"
        Set-Prog 2 'format'
        Reset-UsbDisk $d 'MBR'
        if (-not ('CPRawDisk' -as [type])) {
            Add-Type -TypeDefinition @"
using System; using System.IO; using System.Runtime.InteropServices; using Microsoft.Win32.SafeHandles;
public static class CPRawDisk {
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
  public static FileStream Open(int disk) {
    SafeFileHandle h = CreateFile("\\\\.\\PhysicalDrive" + disk, 0xC0000000, 3, IntPtr.Zero, 3, 0x80000000, IntPtr.Zero);
    if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    return new FileStream(h, FileAccess.ReadWrite, 4096);
  }
}
"@
        }
        $out = [CPRawDisk]::Open([int]$d.Number)
        $in = [IO.File]::OpenRead($iso.FullName)
        try {
            # o Windows bloqueia gravação em setores de uma unidade montada; por isso o começo do pendrive
            # (tabela de partições) é gravado por último e o Windows não monta nada no meio da gravação
            function Read-Full($st, [byte[]]$b) { $t = 0; while ($t -lt $b.Length) { $n = $st.Read($b, $t, $b.Length - $t); if ($n -le 0) { break }; $t += $n }; $t }
            function Pad512([byte[]]$b, [int]$n) { if ($n % 512) { $m = 512 - ($n % 512); [Array]::Clear($b, $n, $m); $n += $m }; $n }
            $len = $in.Length; $last = -1
            $head = New-Object byte[] (4MB); $hn = Pad512 $head (Read-Full $in $head); $done = [long]$hn
            $buf = New-Object byte[] (4MB)
            $out.Position = $head.Length
            while (($r = Read-Full $in $buf) -gt 0) {
                $r = Pad512 $buf $r
                $out.Write($buf, 0, $r); $done += $r
                $pc = [int](3 + 94 * [math]::Min(1, $done / $len)); if ($pc -ne $last) { Set-Prog $pc 'write'; $last = $pc }
            }
            $out.Flush()
            $out.Position = 0; $out.Write($head, 0, $hn); $out.Flush()
        } finally { $in.Close(); $out.Close() }
        Set-Disk -Number $d.Number -IsOffline $false -ErrorAction SilentlyContinue
        Update-HostStorageCache -ErrorAction SilentlyContinue
        Set-Prog 100 'done'
        Log 'Pendrive pronto para dar boot.'
        $sync.Result = @{ ok = $true }
    }
    else { throw 'tipo de ISO não suportado' }
} catch {
    Log "Pendrive: erro: $($_.Exception.Message)"
    try { if ($d) { Set-Disk -Number $d.Number -IsOffline $false -ErrorAction SilentlyContinue } } catch {}
    $sync.Result = @{ ok = $false; error = $_.Exception.Message }
} finally {
    if ($mounted) { Dismount-DiskImage -ImagePath $mounted.ImagePath -ErrorAction SilentlyContinue | Out-Null }
    Resume-FormatPrompt
}
'@

function Get-UsbDisks {
    @(Get-Disk | Where-Object { [string]$_.BusType -in 'USB', 'SD', 'MMC' -and -not $_.IsBoot -and -not $_.IsSystem -and $_.Size -gt 0 } | Sort-Object Number | ForEach-Object {
        $dn = $_.Number
        $vols = @(Get-Partition -DiskNumber $dn -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object {
            $v = Get-Volume -DriveLetter $_.DriveLetter -ErrorAction SilentlyContinue
            @{ l = [string]$_.DriveLetter; label = [string]$v.FileSystemLabel; fs = [string]$v.FileSystem; size = [double]$v.Size; free = [double]$v.SizeRemaining }
        })
        @{ n = $dn; uid = [string]$_.UniqueId; name = [string]$_.FriendlyName; size = [double]$_.Size; bus = [string]$_.BusType; vols = $vols }
    })
}
# janela "Abrir" do Windows para escolher o ISO; identifica se é instalador do Windows, ISO híbrido (Linux) ou macOS
function Select-Iso {
    $path = $null
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
        Add-Type -AssemblyName System.Windows.Forms
        $own = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Width = 1; Height = 1; StartPosition = 'CenterScreen'; Opacity = 0 }
        $own.Show(); $own.Activate()
        $dl = New-Object System.Windows.Forms.OpenFileDialog -Property @{ Filter = 'ISO (*.iso)|*.iso'; Multiselect = $false; InitialDirectory = [Environment]::GetFolderPath('UserProfile') + '\Downloads' }
        $r = $dl.ShowDialog($own); $own.Close()
        if ($r -eq 'OK') { $dl.FileName }
    })
    try { $path = @($ps.Invoke())[0] } finally { $ps.Dispose(); $rs.Close() }
    if (-not $path) { return @{ ok = $false } }
    $f = Get-Item -LiteralPath $path
    $kind = 'unknown'; $eds = @()
    # ISO híbrido: tem tabela de partição (assinatura 55 AA) no primeiro setor
    $hyb = $false
    try { $fsr = [IO.File]::OpenRead($f.FullName); $b = New-Object byte[] 512; [void]$fsr.Read($b, 0, 512); $fsr.Close(); $hyb = ($b[510] -eq 0x55 -and $b[511] -eq 0xAA) } catch {}
    $m = $null
    try {
        $m = Mount-DiskImage -ImagePath $f.FullName -PassThru -ErrorAction Stop
        $l = (Get-Volume -DiskImage $m -ErrorAction Stop).DriveLetter
        if ($l) {
            $r = "$($l):\"
            if ((Test-Path "$r\sources\install.wim") -or (Test-Path "$r\sources\install.esd")) {
                $kind = 'windows'
                $img = @("$r\sources\install.wim", "$r\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
                try { $eds = @(Get-WindowsImage -ImagePath $img -ErrorAction Stop | ForEach-Object { @{ i = [int]$_.ImageIndex; n = [string]$_.ImageName } }) } catch { $eds = @() }
            }
            elseif ((Test-Path "$r\System\Library\CoreServices\boot.efi") -or (Get-ChildItem -LiteralPath $r -Filter 'Install macOS*.app' -ErrorAction SilentlyContinue)) { $kind = 'mac' }
        }
    } catch {} finally { if ($m) { Dismount-DiskImage -ImagePath $f.FullName -ErrorAction SilentlyContinue | Out-Null } }
    if ($kind -eq 'unknown' -and $hyb) { $kind = 'hybrid' }
    $script:PickedEds = @($eds | ForEach-Object { $_.i })
    if ($kind -in 'windows', 'hybrid') { $script:PickedIso = $f.FullName; $script:PickedKind = $kind } else { $script:PickedIso = $null; $script:PickedKind = $null }
    Log "ISO escolhido: $($f.Name) ($kind)"
    @{ ok = $true; name = $f.Name; size = [double]$f.Length; kind = $kind; eds = @($eds) }
}


# ===== Ferramentas novas (1.22): simular, projetos de dev, instaladores, analisador de disco, desinstalar com sobras =====
# Regras de segurança (valem para todas):
# - na dúvida se um item é seguro, ele é pulado (nunca apagado)
# - arquivos do usuário vão para a Lixeira; só caches e pastas recriáveis são apagados direto
# - a lista do que pode ser apagado fica no motor; a tela só manda os números dos itens marcados
# - cada item é conferido de novo na hora de apagar (se mudou desde a busca, é pulado)
# - atalhos/junções nunca são seguidos (não apaga nada fora da pasta escolhida)
$ToolsCore = @'
function Use-CpFs {
    if ('CpFs' -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Collections.Generic;
public static class CpFs {
    static bool Link(FileSystemInfo f) { return (f.Attributes & FileAttributes.ReparsePoint) != 0; }
    static readonly bool Long = TestLong();
    static bool TestLong() { try { return new DirectoryInfo(@"\\?\" + Environment.GetFolderPath(Environment.SpecialFolder.Windows)).Exists; } catch { return false; } }
    static string P(string p) { return (Long && !p.StartsWith(@"\\")) ? @"\\?\" + p : p; }
    public static long Size(string path, DateTime deadline, out bool partial, out long files) {
        partial = false; files = 0; long sum = 0;
        var st = new Stack<DirectoryInfo>();
        try { st.Push(new DirectoryInfo(P(path))); } catch { partial = true; return 0; }
        while (st.Count > 0) {
            if (DateTime.UtcNow > deadline) { partial = true; break; }
            var d = st.Pop();
            try {
                foreach (var f in d.EnumerateFileSystemInfos()) {
                    if (Link(f)) continue;
                    var fi = f as FileInfo;
                    if (fi != null) { try { sum += fi.Length; files++; } catch { partial = true; } }
                    else st.Push((DirectoryInfo)f);
                }
            } catch { partial = true; }
        }
        return sum;
    }
    public static long Delete(string path, out long failed) {
        failed = 0; long freed = 0;
        var st = new Stack<KeyValuePair<string, bool>>();
        st.Push(new KeyValuePair<string, bool>(P(path), false));
        while (st.Count > 0) {
            var kv = st.Pop();
            var d = new DirectoryInfo(kv.Key);
            if (kv.Value) { try { d.Attributes = FileAttributes.Directory; d.Delete(false); } catch { failed++; } continue; }
            if (Link(d)) { try { d.Delete(false); } catch { failed++; } continue; }
            st.Push(new KeyValuePair<string, bool>(kv.Key, true));
            FileSystemInfo[] items;
            try { items = d.GetFileSystemInfos(); } catch { failed++; continue; }
            foreach (var f in items) {
                var sub = f as DirectoryInfo;
                if (sub != null) {
                    if (Link(sub)) { try { sub.Delete(false); } catch { failed++; } }
                    else st.Push(new KeyValuePair<string, bool>(sub.FullName, false));
                } else {
                    try { long len = Link(f) ? 0 : ((FileInfo)f).Length; if ((f.Attributes & FileAttributes.ReadOnly) != 0) f.Attributes = FileAttributes.Normal; f.Delete(); freed += len; } catch { failed++; }
                }
            }
        }
        return freed;
    }
    static readonly HashSet<string> Skip = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "Windows", "Program Files", "Program Files (x86)", "ProgramData", "`$Recycle.Bin", "System Volume Information", "AppData", "Recovery", "PerfLogs", "`$WinREAgent", "`$SysReset", ".git", ".hg", ".svn", "Config.Msi" };
    public static List<string> FindArtifacts(string[] roots, string[] names, int maxDepth, DateTime deadline, out bool partial) {
        partial = false;
        var set = new HashSet<string>(names, StringComparer.OrdinalIgnoreCase);
        var r = new List<string>();
        var st = new Stack<KeyValuePair<DirectoryInfo, int>>();
        foreach (var x in roots) { try { var di = new DirectoryInfo(x); if (di.Exists) st.Push(new KeyValuePair<DirectoryInfo, int>(di, 0)); } catch { } }
        while (st.Count > 0) {
            if (DateTime.UtcNow > deadline) { partial = true; break; }
            var kv = st.Pop();
            try {
                foreach (var c in kv.Key.EnumerateDirectories()) {
                    if (Link(c)) continue;
                    if (set.Contains(c.Name)) { r.Add(c.FullName); continue; }
                    if (Skip.Contains(c.Name) || (c.Attributes & FileAttributes.System) != 0) continue;
                    if (kv.Value + 1 < maxDepth) st.Push(new KeyValuePair<DirectoryInfo, int>(c, kv.Value + 1));
                }
            } catch { partial = true; }
        }
        return r;
    }
}
"@
}
function Get-DirSize([string]$p, [DateTime]$dl) {
    $part = $false; $n = [long]0
    $s = [CpFs]::Size($p, $dl, [ref]$part, [ref]$n)
    @{ size = [double]$s; partial = [bool]$part; files = [long]$n }
}
Add-Type -AssemblyName Microsoft.VisualBasic
# manda para a Lixeira (arquivo ou pasta); devolve $true se o item sumiu
function Send-ToBin([string]$p) {
    try {
        if (Test-Path -LiteralPath $p -PathType Container) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($p, 'OnlyErrorDialogs', 'SendToRecycleBin') }
        else { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p, 'OnlyErrorDialogs', 'SendToRecycleBin') }
    } catch { Log "Não foi possível mover para a Lixeira: $p ($($_.Exception.Message))" }
    -not (Test-Path -LiteralPath $p)
}
# Pastas que nunca podem ser apagadas. -Strict (analisador de disco) protege também tudo dentro de Arquivos de Programas,
# ProgramData e AppData; sem -Strict (sobras de programa desinstalado) só as pastas raiz e as do Windows/Microsoft.
function Test-Protected([string]$p, [switch]$Strict) {
    try { $full = [IO.Path]::GetFullPath($p).TrimEnd('\') } catch { return $true }
    if ($full.Length -le 3 -or $full -notmatch '^[A-Za-z]:\\') { return $true }
    $up = $env:USERPROFILE; $la = $env:LOCALAPPDATA; $ra = $env:APPDATA
    $sm = @((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'), (Join-Path $ra 'Microsoft\Windows\Start Menu\Programs'))
    $roots = @($env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData, (Join-Path $env:SystemDrive 'Users'), $up, (Join-Path $up 'AppData'), $la, $ra, (Join-Path $up 'AppData\LocalLow'), (Join-Path $la 'Programs'), (Join-Path $la 'Temp'), $env:PUBLIC,
        [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'), [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic'), [Environment]::GetFolderPath('MyVideos'), (Join-Path $up 'Downloads'), (Join-Path $up 'OneDrive')) + $sm
    foreach ($b in $roots) { if ($b -and $full -ieq $b.TrimEnd('\')) { return $true } }
    $pre = @($env:windir, (Join-Path $env:ProgramData 'Microsoft'), (Join-Path $la 'Microsoft'), (Join-Path $ra 'Microsoft'), (Join-Path $la 'Packages'), (Join-Path $env:ProgramData 'CleanPano'))
    if ($Strict) { $pre += @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData, (Join-Path $up 'AppData')) }
    $inMenu = $false; foreach ($m in $sm) { if ($full.StartsWith($m.TrimEnd('\') + '\', 'OrdinalIgnoreCase')) { $inMenu = $true } }
    foreach ($b in $pre) { if ($b -and $full.StartsWith($b.TrimEnd('\') + '\', 'OrdinalIgnoreCase') -and -not ($inMenu -and -not $Strict)) { return $true } }
    if ($full -match '^[A-Za-z]:\\(\$Recycle\.Bin|System Volume Information|Recovery|Windows|Boot|\$WinREAgent|\$SysReset|Config\.Msi)(\\|$)') { return $true }
    if ($full -match '^[A-Za-z]:\\(pagefile|hiberfil|swapfile)\.sys$|^[A-Za-z]:\\bootmgr$') { return $true }
    if ($full -match '^[A-Za-z]:\\Users\\[^\\]+$') { return $true }
    $false
}
function Norm([string]$s) { (($s -replace '\(.*?\)', ' ') -replace '\s+v?\d+(\.\d+)+.*$', '' -replace '[^A-Za-z0-9]', '').ToLower() }
function Get-Apps {
    $keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall')
    $out = New-Object System.Collections.ArrayList; $seen = @{}
    foreach ($k in $keys) {
        foreach ($s in @(Get-ChildItem -LiteralPath $k -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $s.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or -not $p.DisplayName -or -not $p.UninstallString) { continue }
            if ($p.SystemComponent -eq 1 -or $p.ParentKeyName -or [string]$p.ReleaseType -match 'Update|Hotfix|Security') { continue }
            if ([string]$p.DisplayName -match '^CleanPano\b') { continue }
            $id = "$($p.DisplayName)|$($p.DisplayVersion)"; if ($seen[$id]) { continue }; $seen[$id] = 1
            $dt = ''; if ([string]$p.InstallDate -match '^(\d{4})(\d{2})(\d{2})$') { $dt = "$($Matches[1])-$($Matches[2])-$($Matches[3])" }
            [void]$out.Add([ordered]@{ name = [string]$p.DisplayName; ver = [string]$p.DisplayVersion; pub = [string]$p.Publisher; size = $(if ($p.EstimatedSize) { [double]$p.EstimatedSize * 1KB } else { 0.0 }); date = $dt; loc = ([string]$p.InstallLocation).Trim('" '); key = [string]$s.PSPath; un = [string]$p.UninstallString })
        }
    }
    @($out | Sort-Object { $_.name })
}
'@

$PurgeLib = @'
$Markers = @{
    'node_modules' = @('package.json'); '.next' = @('package.json'); '.nuxt' = @('package.json'); '.turbo' = @('package.json'); '.parcel-cache' = @('package.json'); '.svelte-kit' = @('package.json'); '.angular' = @('package.json'); 'dist' = @('package.json')
    'target' = @('Cargo.toml', 'pom.xml'); 'build' = @('build.gradle', 'build.gradle.kts', 'CMakeLists.txt', 'package.json', 'pubspec.yaml'); '.gradle' = @('build.gradle', 'build.gradle.kts', 'settings.gradle', 'settings.gradle.kts')
    'bin' = @('*.csproj', '*.fsproj', '*.vbproj'); 'obj' = @('*.csproj', '*.fsproj', '*.vbproj'); '.venv' = @('pyvenv.cfg'); 'venv' = @('pyvenv.cfg')
}
# pasta recriável de verdade? confere o arquivo do projeto ao lado (ou, no Python, o pyvenv.cfg dentro)
function Test-Marker([string]$name, [string]$dir) {
    $ms = $Markers[$name.ToLower()]; if (-not $ms) { return $false }
    $where = $(if ($name -in '.venv', 'venv') { $dir } else { Split-Path $dir -Parent })
    foreach ($m in $ms) { if (@(Get-ChildItem -LiteralPath $where -Filter $m -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count) { return $true } }
    $false
}
function Get-Kind([string]$name, [string]$dir) {
    $par = Split-Path $dir -Parent
    switch -Regex ($name) {
        '^(node_modules|\.next|\.nuxt|\.turbo|\.parcel-cache|\.svelte-kit|\.angular|dist)$' { 'Node.js'; break }
        '^target$' { if (Test-Path -LiteralPath (Join-Path $par 'Cargo.toml')) { 'Rust' } else { 'Java' }; break }
        '^(build|\.gradle)$' { if (Test-Path -LiteralPath (Join-Path $par 'package.json')) { 'Node.js' } elseif (Test-Path -LiteralPath (Join-Path $par 'CMakeLists.txt')) { 'C/C++' } elseif (Test-Path -LiteralPath (Join-Path $par 'pubspec.yaml')) { 'Flutter' } else { 'Gradle' }; break }
        '^(bin|obj)$' { '.NET'; break }
        default { 'Python' }
    }
}
function Find-Repo([string]$p) {
    $d = Split-Path $p -Parent
    for ($i = 0; $i -lt 14 -and $d; $i++) { if (Test-Path -LiteralPath (Join-Path $d '.git')) { return $d }; $n = Split-Path $d -Parent; if (-not $n -or $n -eq $d) { break }; $d = $n }
    $null
}
# protegido = dentro tem outro repositório git, ou o próprio git diz que a pasta tem arquivos versionados.
# Sem git instalado: só é aceita se o .gitignore do repositório listar a pasta.
function Get-Guard([string]$dir, [string]$name, $git) {
    if (Test-Path -LiteralPath (Join-Path $dir '.git')) { return 'git_nested' }
    $repo = Find-Repo $dir
    if (-not $repo) { return '' }
    if ($git) {
        $rel = ($dir.Substring($repo.Length).TrimStart('\', '/')) -replace '\\', '/'
        $global:LASTEXITCODE = 0
        $o = @(& $git -c safe.directory=* -C $repo ls-files -- "$rel/" 2>$null)
        if ($LASTEXITCODE -ne 0 -or $o.Count) { return 'git_tracked' }
        return ''
    }
    $pat = '^\s*/?(\*\*/)?' + [regex]::Escape($name) + '/?\s*$'
    $d = Split-Path $dir -Parent
    while ($d -and $d.Length -ge $repo.Length) {
        $gi = Join-Path $d '.gitignore'
        if ((Test-Path -LiteralPath $gi) -and @(Get-Content -LiteralPath $gi -ErrorAction SilentlyContinue | Where-Object { $_ -match $pat }).Count) { return '' }
        $n = Split-Path $d -Parent; if (-not $n -or $n -eq $d) { break }; $d = $n
    }
    'git_unknown'
}
'@

$J_Simulate = @'
# Simulação do "Otimizar agora": mede e descreve cada etapa SEM alterar nada.
$plan = @()
$plan += , @('browsers', 'Cache dos navegadores')
if ($DoRestore) { $plan += , @('restore', 'Ponto de restauração') }
$plan += , @('temp', 'Arquivos temporários')
$plan += , @('logs', 'Logs e relatórios de erro')
$plan += , @('system', 'Caches do Windows e lixeira')
if ($DoNet -ne $false) { $plan += , @('net', 'DNS automático e cache') }
if ($DoGpu -or $DoDrivers) { $plan += , @('hw', 'Reconhecer hardware') }
if ($DoGpu) { $plan += , @('gpu', 'Driver da placa de vídeo') }
if ($DoDrivers) { $plan += , @('drivers', 'Atualizar drivers') }
if ($DoWinget) { $plan += , @('winget', 'Atualizar programas') }
if ($DoDism) { $plan += , @('dism', 'Limpeza profunda do Windows (DISM)') }
$sync.Steps = @($plan | ForEach-Object { [hashtable]::Synchronized(@{ id = $_[0]; name = $_[1]; state = 'wait'; detail = '' }) })
function Step($id, $state, $detail) { foreach ($s in $sync.Steps) { if ($s.id -eq $id) { $s.state = $state; if ($null -ne $detail) { $s.detail = [string]$detail } } } }
$groups = @{
    temp     = @('Temp do usuário', 'Temp do Windows')
    logs     = @('Relatórios de erro', 'Logs do Windows')
    browsers = @('Cache do Google Chrome', 'Cache do Microsoft Edge', 'Cache do Firefox')
    system   = @('Cache do Windows Update', 'Cache de miniaturas', 'Cache de shaders (DirectX)', 'Lixeira')
}
$ex = Get-Excl; $blocked = ($null -eq $ex); if ($blocked) { $ex = @() }
$total = 0.0
Log 'SIMULAÇÃO: nada será alterado'
foreach ($p in $plan) {
    $id = $p[0]
    Step $id 'run' $null
    try {
        if ($groups.ContainsKey($id)) {
            if ($blocked) { Step $id 'sim' 'exclusões ilegíveis: não limpou por segurança'; continue }
            $sum = 0.0; $close = @(); $nex = 0
            foreach ($t in (Get-Targets | Where-Object { $groups[$id] -contains $_.Name })) {
                if ($ex -contains $t.Name) { $nex++; continue }
                $sum += [double](@(Get-TargetFiles $t) | Measure-Object Length -Sum).Sum
                if ($t.Proc -and (Get-BrowserProcs $t.Proc).Count) { $close += $t.Proc }
            }
            if ($groups[$id] -contains 'Lixeira') { if ($ex -contains 'Lixeira') { $nex++ } else { $sum += Get-RecycleSize } }
            $total += $sum
            if ($nex -ge $groups[$id].Count) { Step $id 'sim' 'excluído por você'; continue }
            $d = "~$(Fmt $sum) seriam liberados"
            if ($nex) { $d += " · excluído: $nex" }
            if ($close.Count) { $d += " · vai fechar: $($close -join ', ')" }
            Log "$($p[1]): $d"
            Step $id 'sim' $d
        }
        elseif ($id -eq 'restore') {
            $last = $null
            try { $rp = @(Get-ComputerRestorePoint -ErrorAction Stop | Sort-Object SequenceNumber); if ($rp.Count) { $last = [Management.ManagementDateTimeConverter]::ToDateTime($rp[-1].CreationTime) } } catch {}
            if ($last -and ((Get-Date) - $last).TotalHours -lt 24) { Step $id 'sim' 'pulado: já existe um nas últimas 24h' } else { Step $id 'sim' 'cria um ponto agora' }
        }
        elseif ($id -eq 'net') {
            $dns = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up' | ForEach-Object { (Get-DnsClientServerAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses } | Select-Object -Unique)
            Step $id 'sim' "DNS volta para automático (hoje: $(if ($dns.Count) { $dns -join ', ' } else { '-' }))"
        }
        elseif ($id -eq 'hw') { Step $id 'sim' 'lê o hardware (nada é alterado)' }
        elseif ($id -eq 'gpu') {
            $gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic|Remote|Virtual|Mirror|Parsec|Meta|Indirect' -and $_.PNPDeviceID -match '^PCI' })
            if (-not $gpus.Count) { Step $id 'sim' 'nenhuma placa de vídeo encontrada' }
            else { Step $id 'sim' ("verifica na internet: " + (($gpus | ForEach-Object { "$($_.Name) ($($_.DriverVersion))" }) -join ', ')) }
        }
        elseif ($id -eq 'drivers') { Step $id 'sim' $(if ($UseWU) { 'procura no Catálogo da Microsoft e no Windows Update' } else { 'procura no Catálogo da Microsoft' }) }
        elseif ($id -eq 'winget') {
            if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Step $id 'sim' 'winget não instalado' }
            else {
                $o = @(& winget upgrade --accept-source-agreements 2>$null | ForEach-Object { [string]$_ })
                $i = -1; for ($k = 0; $k -lt $o.Count; $k++) { if ($o[$k] -match '^-{5,}') { $i = $k; break } }
                $n = 0; if ($i -ge 0) { for ($k = $i + 1; $k -lt $o.Count; $k++) { if ($o[$k] -match '^\s*$' -or $o[$k] -match '^\d+ ') { break }; $n++ } }
                Log "winget: $n programa(s) com atualização"
                Step $id 'sim' "$n programa(s) com atualização"
            }
        }
        elseif ($id -eq 'dism') {
            $cbs = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
            if ((Test-Path "$cbs\RebootPending") -or (Test-Path "$cbs\PackagesPending")) { Step $id 'sim' 'reinicie o PC para liberar' }
            else {
                Log 'DISM: analisando componentes antigos (1-3 min)...'
                $o = @(& dism.exe /Online /Cleanup-Image /AnalyzeComponentStore 2>$null | ForEach-Object { [string]$_ })
                $rec = @($o | Where-Object { $_ -match 'Recommend|Recomend' } | Select-Object -First 1)
                $pk = 0; foreach ($l in $o) { if ($l -match '(Reclaimable|Recuper)[^:]*:\s*(\d+)') { $pk = [int]$Matches[2] } }
                if ($rec.Count -and $rec[0] -match ':\s*(Yes|Sim|S[ií])\s*$') { Step $id 'sim' "recomendada: $pk pacote(s) antigo(s)" } else { Step $id 'sim' 'não recomendada agora' }
            }
        }
    } catch { Step $id 'sim' 'não foi possível medir' }
}
Log ("SIMULAÇÃO CONCLUÍDA · ~{0} seriam liberados" -f (Fmt $total))
$sync.Result = @{ total = [double]$total; steps = @($sync.Steps | ForEach-Object { @{ id = $_.id; name = $_.name; state = $_.state; detail = $_.detail } }) }
'@

$J_PurgeScan = @'
Use-CpFs
Set-Prog 3 'scan'
$roots = New-Object System.Collections.ArrayList
[void]$roots.Add($env:USERPROFILE)
foreach ($d in [IO.DriveInfo]::GetDrives()) { try { if ([string]$d.DriveType -eq 'Fixed' -and $d.IsReady -and $d.RootDirectory.FullName -ne ($env:SystemDrive + '\')) { [void]$roots.Add($d.RootDirectory.FullName) } } catch {} }
Log "Procurando pastas recriáveis de projetos em: $($roots -join ', ')"
$part = $false
$names = [string[]]@($Markers.Keys)
$found = @([CpFs]::FindArtifacts([string[]]$roots, $names, 7, [DateTime]::UtcNow.AddSeconds(90), [ref]$part))
$git = $(try { (Get-Command git.exe -ErrorAction Stop).Source } catch { $null })
$items = New-Object System.Collections.ArrayList
$dl = [DateTime]::UtcNow.AddSeconds(150)
$old = (Get-Date).AddDays(-7)
$i = 0
foreach ($dir in $found) {
    $i++; Set-Prog (5 + [int](90 * $i / [math]::Max(1, $found.Count))) 'measure'
    $name = Split-Path $dir -Leaf
    if (-not (Test-Marker $name $dir)) { continue }
    $g = Get-Guard $dir $name $git
    if ($g) { Log "Protegido ($g): $dir"; continue }
    $sz = Get-DirSize $dir $dl
    if ($sz.size -lt 1MB) { continue }
    $par = Split-Path $dir -Parent
    $mt = (Get-Item -LiteralPath $dir -Force).LastWriteTime; $pt = (Get-Item -LiteralPath $par -Force).LastWriteTime
    $recent = ($mt -gt $old -or $pt -gt $old)
    [void]$items.Add([ordered]@{ path = $dir; name = $name; proj = (Split-Path $par -Leaf); dir = $par; kind = (Get-Kind $name $dir); size = $sz.size; partial = $sz.partial; recent = $recent; days = [int]((Get-Date) - $(if ($mt -gt $pt) { $mt } else { $pt })).TotalDays; sel = (-not $recent -and $name -notin 'dist', 'bin') })
}
$sorted = @($items | Sort-Object @{ e = { $_.dir } }, @{ e = { -$_.size } })
Log ("Projetos: {0} pasta(s) recriável(is), {1}" -f $sorted.Count, (Fmt (($sorted | Measure-Object -Property size -Sum).Sum)))
$sync.Result = @{ items = $sorted; partial = $part; git = [bool]$git }
'@

$J_PurgeRun = @'
Use-CpFs
$freed = 0.0; $n = 0; $i = 0
foreach ($it in @($Items)) {
    $i++; Set-Prog ([int](100 * $i / [math]::Max(1, @($Items).Count))) 'delete'
    $p = [string]$it.path
    try {
        $di = Get-Item -LiteralPath $p -Force -ErrorAction Stop
        if (-not $di.PSIsContainer -or ($di.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'mudou desde a busca' }
        if (-not (Test-Marker ([string]$it.name) $p)) { throw 'o projeto mudou desde a busca' }
        $g = Get-Guard $p ([string]$it.name) $(try { (Get-Command git.exe -ErrorAction Stop).Source } catch { $null })
        if ($g) { throw "protegido ($g)" }
        $fail = [long]0
        $b = [CpFs]::Delete($p, [ref]$fail)
        $freed += $b; $n++
        if ($fail -gt 0) { Log "Removido em parte ($fail item(ns) em uso): $p" } else { Log "Removido: $p ($(Fmt $b))" }
    } catch { Log "Pulado: $p ($($_.Exception.Message))" }
}
Log ("TOTAL LIBERADO: {0}" -f (Fmt $freed))
$sync.Result = @{ freed = [double]$freed; n = $n }
'@

$J_InstScan = @'
Set-Prog 5 'scan'
$dl = $null; try { $dl = (New-Object -ComObject Shell.Application).Namespace('shell:Downloads').Self.Path } catch {}
if (-not $dl) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
$spots = @(@($dl, 2), @([Environment]::GetFolderPath('Desktop'), 1), @([Environment]::GetFolderPath('MyDocuments'), 1), @((Join-Path $env:PUBLIC 'Desktop'), 1), @((Join-Path $env:PUBLIC 'Downloads'), 1))
$inst = '^\.(exe|msi|msix|msixbundle|appx|appxbundle)$'; $img = '^\.(iso|img|dmg|pkg)$'; $arc = '^\.(zip|7z|rar)$'
$arcName = '(?i)(setup|install|instala|installer|portable|win(64|32|dows)?[-_ ]?x?(64|86)|x64|x86|amd64|arm64|[-_ ]v?\d+\.\d+)'
$items = New-Object System.Collections.ArrayList; $seen = @{}
foreach ($s in $spots) {
    $root = [string]$s[0]; if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
    foreach ($f in @(Get-ChildItem -LiteralPath $root -File -Recurse -Depth ([int]$s[1] - 1) -Force -ErrorAction SilentlyContinue)) {
        if ($seen[$f.FullName]) { continue }
        if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $x = $f.Extension.ToLower()
        $k = $(if ($x -match $inst) { 'inst' } elseif ($x -match $img) { 'img' } elseif ($x -match $arc -and $f.BaseName -match $arcName) { 'zip' } else { '' })
        if (-not $k -or $f.Length -lt 1MB) { continue }
        $seen[$f.FullName] = 1
        $days = [int]((Get-Date) - $f.LastWriteTime).TotalDays
        [void]$items.Add([ordered]@{ path = $f.FullName; name = $f.Name; where = (Split-Path $f.DirectoryName -Leaf); kind = $k; size = [double]$f.Length; days = $days; stamp = [string]$f.LastWriteTimeUtc.Ticks; sel = ($days -gt 30) })
    }
}
$sorted = @($items | Sort-Object @{ e = { -$_.size } })
Log ("Instaladores: {0} arquivo(s), {1}" -f $sorted.Count, (Fmt (($sorted | Measure-Object -Property size -Sum).Sum)))
$sync.Result = @{ items = $sorted }
'@

$J_InstDel = @'
$freed = 0.0; $n = 0
foreach ($it in @($Items)) {
    $p = [string]$it.path
    $f = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
    if (-not $f -or $f.PSIsContainer -or [double]$f.Length -ne [double]$it.size -or [string]$f.LastWriteTimeUtc.Ticks -ne [string]$it.stamp) { Log "Pulado: $p (mudou desde a busca)"; continue }
    if (Send-ToBin $p) { $freed += [double]$it.size; $n++; Log "Para a Lixeira: $p" }
}
Log ("TOTAL: {0} movido(s) para a Lixeira ({1})" -f $n, (Fmt $freed))
$sync.Result = @{ freed = [double]$freed; n = $n }
'@

$J_DiskScan = @'
Use-CpFs
Set-Prog 2 'scan'
$dl = [DateTime]::UtcNow.AddSeconds(150)
$root = [string]$Target
$out = New-Object System.Collections.ArrayList
$part = $false
$kids = @()
try { $kids = @(([IO.DirectoryInfo]$root).GetFileSystemInfos()) } catch { $part = $true }
$i = 0
foreach ($k in $kids) {
    $i++; Set-Prog (3 + [int](95 * $i / [math]::Max(1, $kids.Count))) 'measure'
    if ($k.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
    if ($k -is [IO.DirectoryInfo]) { $s = Get-DirSize $k.FullName $dl; if ($s.partial) { $part = $true }; [void]$out.Add(@{ n = $k.Name; d = $true; s = $s.size; p = $s.partial; f = $s.files; prot = (Test-Protected $k.FullName -Strict) }) }
    else { [void]$out.Add(@{ n = $k.Name; d = $false; s = [double]$k.Length; p = $false; f = 1; prot = (Test-Protected $k.FullName -Strict) }) }
}
$all = @($out | Sort-Object @{ e = { -$_.s } })
$top = @($all | Select-Object -First 250)
$rest = @($all | Select-Object -Skip 250)
$dr = $null; try { $dr = New-Object IO.DriveInfo ($root.Substring(0, 1)) } catch {}
$sync.Result = @{ path = $root; up = [bool](Split-Path $root -Parent); items = $top; restN = $rest.Count; restS = [double](($rest | Measure-Object -Property s -Sum).Sum); total = [double](($all | Measure-Object -Property s -Sum).Sum); status = $(if ($part) { 'partial' } else { 'complete' }); free = $(if ($dr) { [double]$dr.TotalFreeSpace } else { 0.0 }); size = $(if ($dr) { [double]$dr.TotalSize } else { 0.0 }) }
'@

$J_DiskDel = @'
$freed = 0.0; $n = 0
foreach ($it in @($Items)) {
    $p = [string]$it.path
    if (Test-Protected $p -Strict) { Log "Protegido, não removido: $p"; continue }
    if (-not (Test-Path -LiteralPath $p)) { continue }
    if (Send-ToBin $p) { $freed += [double]$it.size; $n++; Log "Para a Lixeira: $p" }
}
Log ("TOTAL: {0} movido(s) para a Lixeira ({1})" -f $n, (Fmt $freed))
$sync.Result = @{ freed = [double]$freed; n = $n }
'@

$J_Uninstall = @'
Use-CpFs
$name = [string]$App.name
$cmd = ([string]$App.un).Trim()
$exe = $null; $arg = ''
if ($cmd -match '(?i)msiexec(\.exe)?["]?\s.*?(\{[0-9A-F\-]{36}\})') { $exe = 'msiexec.exe'; $arg = "/x $($Matches[2])" }
elseif ($cmd -match '^"([^"]+)"\s*(.*)$') { $exe = $Matches[1]; $arg = $Matches[2] }
elseif ($cmd -match '^(.+?\.exe)\s*(.*)$') { $exe = $Matches[1]; $arg = $Matches[2] }
else { $exe = $cmd }
Set-Prog 10 'uninst'
Log "Abrindo o desinstalador de $name..."
try {
    if ($arg) { $pr = Start-Process -FilePath $exe -ArgumentList $arg -PassThru -ErrorAction Stop } else { $pr = Start-Process -FilePath $exe -PassThru -ErrorAction Stop }
    $pr.WaitForExit()
} catch { Log "Não foi possível abrir o desinstalador: $($_.Exception.Message)"; $sync.Result = @{ ok = $false; name = $name; why = 'open'; items = @() }; return }
# muitos desinstaladores abrem outra janela e fecham a primeira: espera o registro do programa sumir (até 10 min),
# desistindo antes se nenhuma janela de desinstalação continuar aberta
Set-Prog 40 'wait'
$t0 = Get-Date; $idle = 0
while ((Test-Path -LiteralPath $App.key) -and ((Get-Date) - $t0).TotalMinutes -lt 10 -and $idle -lt 20) {
    Start-Sleep -Seconds 2
    $alive = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(un|unins|uninst|uninstall|au_|_iu|setup)' -or ($_.Path -and $_.Path -like "$env:TEMP*") }).Count
    if ($alive) { $idle = 0 } else { $idle += 2 }
}
if (Test-Path -LiteralPath $App.key) { Log "$name continua instalado (desinstalação cancelada ou não terminou)."; $sync.Result = @{ ok = $false; name = $name; why = 'cancel'; items = @() }; return }
Log "$name desinstalado. Procurando sobras..."
Set-Prog 75 'left'
$nm = Norm $name; $pub = Norm ([string]$App.pub)
$others = @(Get-Apps)
$oPubs = @($others | ForEach-Object { Norm $_.pub })
$oLocs = @($others | ForEach-Object { $_.loc } | Where-Object { $_ })
$c = New-Object System.Collections.ArrayList
$dl = [DateTime]::UtcNow.AddSeconds(60)
function Add-Cand([string]$path, [string]$kind, [bool]$sel) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    $path = $path.TrimEnd('\')
    if (Test-Protected $path) { return }
    foreach ($o in $oLocs) { $o = $o.TrimEnd('\'); if ($o -ieq $path -or $o.StartsWith($path + '\', 'OrdinalIgnoreCase') -or $path.StartsWith($o + '\', 'OrdinalIgnoreCase')) { Log "Mantido (usado por outro programa): $path"; return } }
    foreach ($x in $c) { if ($x.path -ieq $path) { return } }
    $isDir = Test-Path -LiteralPath $path -PathType Container
    $s = $(if ($isDir) { (Get-DirSize $path $dl).size } else { [double](Get-Item -LiteralPath $path -Force).Length })
    [void]$c.Add([ordered]@{ path = $path; kind = $kind; size = [double]$s; sel = $sel })
}
if ($App.loc) { Add-Cand ([string]$App.loc) 'loc' $true }
if ($nm.Length -ge 3) {
    foreach ($b in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:APPDATA, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs')) | Select-Object -Unique) {
        foreach ($d in @(Get-ChildItem -LiteralPath $b -Directory -Force -ErrorAction SilentlyContinue)) {
            $n = Norm $d.Name
            if ($n -eq $nm) { Add-Cand $d.FullName 'name' $true }
            elseif ($pub.Length -ge 3 -and $n -eq $pub) {
                foreach ($sd in @(Get-ChildItem -LiteralPath $d.FullName -Directory -Force -ErrorAction SilentlyContinue)) { if ((Norm $sd.Name) -eq $nm) { Add-Cand $sd.FullName 'name' $true } }
                # pasta da empresa: só aparece (desmarcada) se nenhum outro programa instalado for da mesma empresa
                if ($oPubs -notcontains $pub) { Add-Cand $d.FullName 'pub' $false }
            }
        }
    }
    foreach ($sm in @((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'), (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'))) {
        foreach ($e in @(Get-ChildItem -LiteralPath $sm -Force -ErrorAction SilentlyContinue)) { if ((Norm $e.BaseName) -eq $nm -or ($pub.Length -ge 3 -and (Norm $e.BaseName) -eq $pub -and $oPubs -notcontains $pub)) { Add-Cand $e.FullName 'menu' $true } }
    }
}
# atalhos quebrados na Área de Trabalho que apontavam para a pasta do programa
if ($App.loc) {
    $ws = New-Object -ComObject WScript.Shell
    foreach ($dk in @([Environment]::GetFolderPath('Desktop'), (Join-Path $env:PUBLIC 'Desktop'))) {
        foreach ($l in @(Get-ChildItem -LiteralPath $dk -Filter '*.lnk' -Force -ErrorAction SilentlyContinue)) {
            try { $tg = $ws.CreateShortcut($l.FullName).TargetPath; if ($tg -and $tg.StartsWith(([string]$App.loc).TrimEnd('\') + '\', 'OrdinalIgnoreCase') -and -not (Test-Path -LiteralPath $tg)) { Add-Cand $l.FullName 'link' $true } } catch {}
        }
    }
    foreach ($tk in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        foreach ($a in @($tk.Actions)) {
            $e = ([string]$a.Execute).Trim('"')
            if ($e -and $e.StartsWith(([string]$App.loc).TrimEnd('\') + '\', 'OrdinalIgnoreCase') -and -not (Test-Path -LiteralPath $e)) { [void]$c.Add([ordered]@{ path = "$($tk.TaskPath)$($tk.TaskName)"; kind = 'task'; size = 0.0; sel = $true }); break }
        }
    }
}
Log ("Sobras de {0}: {1} item(ns), {2}" -f $name, $c.Count, (Fmt (($c | Measure-Object -Property size -Sum).Sum)))
$sync.Result = @{ ok = $true; name = $name; items = @($c) }
'@

$J_LeftDel = @'
$freed = 0.0; $n = 0
foreach ($it in @($Items)) {
    $p = [string]$it.path
    if ($it.kind -eq 'task') {
        $tn = Split-Path $p -Leaf; $tp = $p.Substring(0, $p.Length - $tn.Length)
        try { Unregister-ScheduledTask -TaskName $tn -TaskPath $tp -Confirm:$false -ErrorAction Stop; $n++; Log "Tarefa agendada removida: $p" } catch { Log "Não foi possível remover a tarefa: $p" }
        continue
    }
    if (Test-Protected $p) { Log "Protegido, não removido: $p"; continue }
    if (-not (Test-Path -LiteralPath $p)) { continue }
    if (Send-ToBin $p) { $freed += [double]$it.size; $n++; Log "Para a Lixeira: $p" }
}
Log ("TOTAL: {0} sobra(s) removida(s) ({1})" -f $n, (Fmt $freed))
$sync.Result = @{ freed = [double]$freed; n = $n }
'@

$J_PurgeScan = $ToolsCore + "`n" + $PurgeLib + "`n" + $J_PurgeScan
$J_PurgeRun = $ToolsCore + "`n" + $PurgeLib + "`n" + $J_PurgeRun
foreach ($v in 'J_InstScan', 'J_InstDel', 'J_DiskScan', 'J_DiskDel', 'J_Uninstall', 'J_LeftDel') { Set-Variable -Name $v -Value ($ToolsCore + "`n" + (Get-Variable -Name $v -ValueOnly)) }
. ([ScriptBlock]::Create($ToolsCore))

# ---- histórico de limpezas (history.json na pasta de dados): total desde a instalação + últimas 400 execuções
$HistFile = Join-Path $DataDir 'history.json'
function Get-Hist {
    if (Test-Path -LiteralPath $HistFile) {
        try { $h = Get-Content -LiteralPath $HistFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop; if ($null -ne $h.total) { return $h } } catch {}
        try { Move-Item -LiteralPath $HistFile -Destination (Join-Path $DataDir 'history.bad.json') -Force } catch {}
    }
    [pscustomobject]@{ total = 0.0; runs = 0; since = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); items = @() }
}
function Add-Hist([string]$k, $freed, $n) {
    try {
        $h = Get-Hist
        $it = [pscustomobject]@{ t = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); k = $k; f = [double]$freed; n = [int]$n }
        $items = @(@(@($h.items) | Where-Object { $_ }) + $it | Select-Object -Last 400)
        $o = [pscustomobject]@{ total = [double]$h.total + [double]$freed; runs = [int]$h.runs + 1; since = $h.since; items = $items }
        ConvertTo-Json -InputObject $o -Depth 4 -Compress | Set-Content -LiteralPath $HistFile -Encoding UTF8
    } catch { Log "Histórico: não foi possível salvar ($($_.Exception.Message))" }
}
# saúde dos discos (SMART pelo Windows) para a nota de saúde; lida no máximo a cada 10 min
$script:DrvAt = $null; $script:Drv = @()
function Get-DriveHealth {
    if ($script:DrvAt -and ((Get-Date) - $script:DrvAt).TotalMinutes -lt 10) { return $script:Drv }
    $script:DrvAt = Get-Date
    $script:Drv = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { [string]$_.BusType -notin 'USB', 'SD', 'MMC', 'File Backed Virtual' } | ForEach-Object {
        $rc = $_ | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        @{ name = [string]$_.FriendlyName; health = [string]$_.HealthStatus; wear = $(if ($null -ne $rc.Wear) { [int]$rc.Wear } else { $null }); temp = $(if ($rc.Temperature) { [int]$rc.Temperature } else { $null }); nvme = ([string]$_.BusType -eq 'NVMe') }
    })
    $script:Drv
}
$script:PurgeRes = $null; $script:InstRes = $null; $script:DiskRes = $null; $script:DiskCache = @{}; $script:Apps = @(); $script:LeftRes = $null

function Save-ToolResult([string]$task, $r) {
    try {
        switch ($task) {
            'optimize' { if ($r) { Add-Hist 'optimize' $r.freed 0 } }
            'clean' { if ([double]$r -gt 0) { Add-Hist 'clean' ([double]$r) 0 } }
            { $_ -in 'purgerun', 'instdel', 'diskdel', 'leftdel' } { if ($r -and $r.n -gt 0) { Add-Hist $task $r.freed $r.n }; $script:DiskCache = @{} }
            'purgescan' { $script:PurgeRes = $r }
            'instscan' { $script:InstRes = $r }
            'diskscan' { if ($r) { $script:DiskRes = $r; $script:DiskCache[[string]$r.path] = @{ t = Get-Date; r = $r } } }
            'uninstall' { $script:LeftRes = $r }
        }
    } catch { Log "Erro ao salvar resultado: $($_.Exception.Message)" }
}
# A tela manda só números de itens; aqui eles viram os itens guardados da última busca (caminhos nunca vêm da tela).
function Pick-Items($res, $ids) { $L = @(if ($res) { @($res.items) }); @(@($ids) | Where-Object { $_ -lt $L.Count } | ForEach-Object { $L[$_] }) }
function Resolve-ToolVars([string]$task, [hashtable]$v) {
    switch ($task) {
        'purgerun' { $v.Items = Pick-Items $script:PurgeRes $v.Ids; if (-not @($v.Items).Count) { return $null } }
        'instdel' { $v.Items = Pick-Items $script:InstRes $v.Ids; if (-not @($v.Items).Count) { return $null } }
        'leftdel' { $v.Items = Pick-Items $script:LeftRes $v.Ids; if (-not @($v.Items).Count) { return $null } }
        'diskdel' {
            if (-not $script:DiskRes) { return $null }
            $base = [string]$script:DiskRes.path
            $v.Items = @(Pick-Items $script:DiskRes $v.Ids | Where-Object { -not $_.prot } | ForEach-Object { @{ path = (Join-Path $base $_.n); size = $_.s } })
            if (-not @($v.Items).Count) { return $null }
        }
        'diskscan' {
            $nav = [string]$v.Nav; $path = $null
            if ($nav -match '^drive:([A-Za-z])$') { $d = $Matches[1].ToUpper() + ':\'; if (Test-Path -LiteralPath $d) { $path = $d } }
            elseif ($nav -match '^child:(\d+)$' -and $script:DiskRes) { $e = @($script:DiskRes.items)[[int]$Matches[1]]; if ($e -and $e.d) { $path = Join-Path ([string]$script:DiskRes.path) $e.n } }
            elseif ($nav -eq 'up' -and $script:DiskRes) { $path = Split-Path ([string]$script:DiskRes.path) -Parent }
            elseif ($nav -eq 'refresh' -and $script:DiskRes) { $path = [string]$script:DiskRes.path; $script:DiskCache.Remove($path) }
            if (-not $path) { return $null }
            $c = $script:DiskCache[$path]
            if ($c -and ((Get-Date) - $c.t).TotalMinutes -lt 10) { $script:DiskRes = $c.r; return @{ Cached = $c.r } }
            return @{ Target = $path }
        }
        'uninstall' { $i = 0; if (-not [int]::TryParse([string]$v.Idx, [ref]$i) -or $i -lt 0 -or $i -ge @($script:Apps).Count) { return $null }; return @{ App = @($script:Apps)[$i] } }
    }
    $v
}

$J_UsbFormat = $UsbCore + "`n" + $J_UsbFormat
$J_UsbIso = $UsbCore + "`n" + $J_UsbIso

$Tasks = @{ analyze = $J_Analyze; clean = $J_Clean; dism = $J_Dism; sfc = $J_Sfc; startup = $J_Startup; startupoff = $J_StartupOff; startupundo = $J_StartupUndo; startupset = $J_StartupSet; repair = $J_Repair; topproc = $J_TopProc; ping = $J_Ping; speed = $J_Speed; flushdns = $J_FlushDns; setdns = $J_SetDns; resetnet = $J_ResetNet; drivers = $J_Drivers; baddev = $J_BadDev; wusearch = $J_WUSearch; wuinstall = $J_WUInstall; winget = $J_Winget; restore = $J_Restore; optimize = $J_Optimize; hardware = $J_Hardware; webdrivers = $J_WebDrivers; usbformat = $J_UsbFormat; usbiso = $J_UsbIso; simulate = $J_Simulate; purgescan = $J_PurgeScan; purgerun = $J_PurgeRun; instscan = $J_InstScan; instdel = $J_InstDel; diskscan = $J_DiskScan; diskdel = $J_DiskDel; uninstall = $J_Uninstall; leftdel = $J_LeftDel }
$Titles = @{ analyze = 'Análise'; clean = 'Limpeza'; dism = 'Limpeza profunda (DISM)'; sfc = 'Verificação SFC'; startup = 'Programas de inicialização'; startupoff = 'Desativando inicialização'; startupset = 'Reativando programa'; startupundo = 'Reativando inicialização'; repair = 'Reparando o Windows'; topproc = 'Top 10 processos'; ping = 'Teste de ping'; speed = 'Teste de velocidade'; flushdns = 'Limpar cache DNS'; setdns = 'Trocar DNS'; resetnet = 'Reset de rede'; drivers = 'Listar drivers'; baddev = 'Dispositivos com problema'; wusearch = 'Buscar no Windows Update'; wuinstall = 'Instalar atualizações'; winget = 'winget'; restore = 'Ponto de restauração'; optimize = 'Otimizando'; hardware = 'Lendo hardware'; webdrivers = 'Drivers pela web'; usbformat = 'Formatar pendrive'; usbiso = 'Gravar ISO no pendrive'; simulate = 'Simulação'; purgescan = 'Procurando projetos'; purgerun = 'Limpando projetos'; instscan = 'Procurando instaladores'; instdel = 'Removendo instaladores'; diskscan = 'Analisando o disco'; diskdel = 'Movendo para a Lixeira'; uninstall = 'Desinstalando programa'; leftdel = 'Removendo sobras' }
$script:Job = $null
$script:Done = New-Object System.Collections.ArrayList
$script:LastSeen = Get-Date
$script:QuitAt = $null

$SetFile = Join-Path $DataDir 'settings.json'
$script:BootMode = $false
function Get-Settings {
    $c = @{ opts = $null; lang = 'pt'; excl = @() }
    if (Test-Path $SetFile) { try { $j = Get-Content $SetFile -Raw -Encoding UTF8 | ConvertFrom-Json; if ($j.opts) { $c.opts = $j.opts }; if ($j.lang) { $c.lang = [string]$j.lang }; if ($j.excl) { $c.excl = @(@($j.excl) | ForEach-Object { [string]$_ }) } } catch {} }
    $c
}
function Save-Settings($c) { ConvertTo-Json -InputObject $c -Depth 5 | Set-Content -Path $SetFile -Encoding UTF8 }
function OptB($o, $n, $d) { if ($o -and $null -ne $o.$n) { [bool]$o.$n } else { $d } }
function Test-Boot { [bool](Get-ScheduledTask -TaskName 'CleanPano' -ErrorAction SilentlyContinue) }
# Edição Store: atalho de execução do pacote e identificador para abrir a janela
$StoreExe = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\CleanPano.exe'
function Get-BootTarget { if ($IsStore) { $StoreExe } else { Join-Path $PSScriptRoot 'CleanPano.exe' } }
function Register-Boot {
    try {
        $me = "$env:USERDOMAIN\$env:USERNAME"
        if ($IsStore) {
            # Edição Store: usa o atalho estável do pacote (não muda entre versões). Se o app for desinstalado o atalho some e a tarefa se apaga sozinha.
            $act = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/c if exist "{0}" ("{0}" /boot) else (schtasks /Delete /TN CleanPano /F)' -f $StoreExe)
        } else {
            $act = New-ScheduledTaskAction -Execute ("`"" + (Join-Path $PSScriptRoot 'CleanPano.exe') + "`"") -Argument '/boot'
        }
        $trg = New-ScheduledTaskTrigger -AtLogOn -User $me
        $trg.Delay = 'PT1M'
        # Edição Store: o atalho do pacote fica numa pasta que o usuário pode alterar, então a tarefa roda SEM privilégio
        # e o próprio CleanPano pede elevação (UAC). Instalador comum: Program Files, só administrador grava -> pode rodar elevada.
        $pri = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel $(if ($IsStore) { 'Limited' } else { 'Highest' })
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 3)
        Register-ScheduledTask -TaskName 'CleanPano' -Description 'CleanPano: otimização automática ao entrar no Windows' -Action $act -Trigger $trg -Principal $pri -Settings $set -Force -ErrorAction Stop | Out-Null
        Log 'Inicialização automática ligada (1 min após entrar no Windows)'
    } catch { Log "Erro ao ligar a inicialização automática: $($_.Exception.Message)" }
}
function Show-Toast($title, $text, $url) {
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $x = New-Object Windows.Data.Xml.Dom.XmlDocument
        $la = $(if ($url) { " activationType='protocol' launch='$([Security.SecurityElement]::Escape($url))'" } else { '' })
        $x.LoadXml("<toast$la><visual><binding template='ToastGeneric'><text>$([Security.SecurityElement]::Escape($title))</text><text>$([Security.SecurityElement]::Escape($text))</text></binding></visual></toast>")
        $app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show([Windows.UI.Notifications.ToastNotification]::new($x))
    } catch {}
}

$script:BootRun = $false
# ---- versão nova no GitHub: o motor consulta (também no modo bandeja, sem janela aberta), no máximo a cada 12 h.
#      Só avisa (notificação do Windows + botão no app); nada é baixado nem instalado sozinho. Edição Store não consulta.
$UpdFile = Join-Path $DataDir 'update.json'
$UpdPage = 'https://github.com/CleanPano/CleanPano/releases/latest'
$script:Latest = ''; $script:UpdTask = $null
function Get-AppVer { try { (Get-Item (Join-Path $PSScriptRoot 'CleanPano.exe') -ErrorAction Stop).VersionInfo.FileVersion } catch { '' } }
function Compare-Ver([string]$a, [string]$b) {
    $x = @($a.TrimStart('v').Split('.') | ForEach-Object { [int]("0$_" -replace '\D', '') }); $y = @($b.TrimStart('v').Split('.') | ForEach-Object { [int]("0$_" -replace '\D', '') })
    for ($i = 0; $i -lt 4; $i++) { $d = $(if ($i -lt $x.Count) { $x[$i] } else { 0 }) - $(if ($i -lt $y.Count) { $y[$i] } else { 0 }); if ($d) { return $d } }
    0
}
function Get-UpdState { try { Get-Content $UpdFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { [pscustomobject]@{ chk = 0; latest = ''; notified = '' } } }
function Save-UpdState($s) { try { $s | ConvertTo-Json -Compress | Set-Content $UpdFile -Encoding UTF8 } catch {} }
function Start-UpdCheck {
    if ($IsStore) { return }
    $s = Get-UpdState
    if ($s.latest -match '^v?\d+(\.\d+){1,3}$') { $script:Latest = [string]$s.latest }
    if (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int64]$s.chk) -lt 43200) { Notify-Upd; return }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8
        $wc.Headers.Add('User-Agent', 'CleanPano-UpdateCheck'); $wc.Headers.Add('Accept', 'application/vnd.github+json')
        $script:UpdTask = $wc.DownloadStringTaskAsync('https://api.github.com/repos/CleanPano/CleanPano/releases/latest')
    } catch { $script:UpdTask = $null }
}
function Finish-UpdCheck {
    if (-not $script:UpdTask -or -not $script:UpdTask.IsCompleted) { return }
    $t = $script:UpdTask; $script:UpdTask = $null
    if ($t.Status -ne 'RanToCompletion') { return }
    try { $tag = [string](($t.Result | ConvertFrom-Json).tag_name) } catch { return }
    if ($tag -notmatch '^v?\d+(\.\d+){1,3}$') { return }
    $s = Get-UpdState
    $script:Latest = $tag
    Save-UpdState ([pscustomobject]@{ chk = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(); latest = $tag; notified = [string]$s.notified })
    Notify-Upd
}
function Notify-Upd {
    $cur = Get-AppVer
    if (-not $script:Latest -or -not $cur -or (Compare-Ver $script:Latest $cur) -le 0) { return }
    $s = Get-UpdState
    if ([string]$s.notified -eq $script:Latest) { return }
    $v = $script:Latest.TrimStart('v'); $L = (Get-Settings).lang
    $msg = @{ pt = @("CleanPano $v disponível", 'Clique aqui para baixar a versão nova no GitHub.'); en = @("CleanPano $v available", 'Click here to download the new version from GitHub.'); es = @("CleanPano $v disponible", 'Haz clic aquí para descargar la nueva versión en GitHub.') }
    $m = $(if ($msg.ContainsKey($L)) { $msg[$L] } else { $msg.en })
    Show-Toast $m[0] $m[1] $UpdPage
    Log "Versão nova disponível: $v (instalada: $cur)"
    $s | Add-Member -NotePropertyName notified -NotePropertyValue $script:Latest -Force
    Save-UpdState $s
}
$script:TrayAttached = $false
$script:LastFreed = ''
$script:LastPoll = $null
function Get-SavedOptVars {
    $o = (Get-Settings).opts
    @{ DoRestore = (OptB $o 'restore' $true); DoGpu = (OptB $o 'gpu' $true); DoDrivers = (OptB $o 'drivers' $true); DoWinget = (OptB $o 'winget' $true); DoDism = (OptB $o 'dism' $true); DoNet = (OptB $o 'net' $true); CloseBrowsers = $true; UseWU = (OptB $o 'usewu' $false) }
}
function Get-Status {
    $st = @(if ($sync.Steps) { $sync.Steps })
    $done = @($st | Where-Object { $_ -and $_.state -in 'ok', 'skip', 'err' }).Count
    $pct = $(if ($st.Count -and $sync.Steps) { [int]($done * 100 / $st.Count) } else { 0 })
    @{
        busy = [bool]$script:Job
        opt = [bool]($script:Job -and $script:Job.Task -eq 'optimize')
        pct = $pct
        lastFreed = $script:LastFreed
        lang = (Get-Settings).lang
        trayWanted = [bool]($script:BootRun -and -not $script:TrayAttached)
        uiAge = $(if ($script:LastPoll) { [int]((Get-Date) - $script:LastPoll).TotalSeconds } else { -1 })
    }
}
function Get-NetDetails {
    $out = New-Object System.Collections.ArrayList
    $cfgs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' })
    $wl = @{}
    try {
        $cur = $null
        foreach ($l in (netsh wlan show interfaces 2>$null)) {
            if ($l -match '^\s*(Name|Nome|Nombre)\s*:\s*(.+)$') { $cur = $Matches[2].Trim(); $wl[$cur] = @{} }
            elseif ($cur -and $l -match '^\s*SSID\s*:\s*(.+)$') { $wl[$cur].ssid = $Matches[1].Trim() }
            elseif ($cur -and $l -match '^\s*(Signal|Sinal|Señal)\s*:\s*(\d+)%') { $wl[$cur].signal = [int]$Matches[2] }
            elseif ($cur -and $l -match '^\s*(Radio type|Tipo de r[aá]dio|Tipo de radio)\s*:\s*(.+)$') { $wl[$cur].radio = $Matches[2].Trim() }
            elseif ($cur -and $l -match '^\s*(Band|Banda)\s*:\s*(.+)$') { $wl[$cur].band = $Matches[2].Trim() }
        }
    } catch {}
    foreach ($c in $cfgs) {
        $a = $c.NetAdapter
        $v4 = @($c.IPv4Address)[0]
        $ipif = Get-NetIPInterface -InterfaceIndex $c.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $v6 = @(Get-NetIPAddress -InterfaceIndex $c.InterfaceIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object { $_.PrefixOrigin -ne 'WellKnown' } | Sort-Object { $_.IPAddress -like 'fe80*' } | Select-Object -ExpandProperty IPAddress)
        $mask = ''
        if ($v4) { $pl = [int]$v4.PrefixLength; $bits = ('1' * $pl).PadRight(32, '0'); $mask = (0..3 | ForEach-Object { [Convert]::ToInt32($bits.Substring($_ * 8, 8), 2) }) -join '.' }
        $isWifi = ($a.PhysicalMediaType -match '802\.11|Wireless') -or ($a.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11')
        $w = $wl[$a.Name]
        [void]$out.Add([ordered]@{
            name    = $a.Name
            desc    = $a.InterfaceDescription
            type    = $(if ($isWifi) { 'wifi' } else { 'eth' })
            link    = [string]$a.LinkSpeed
            mac     = ($a.MacAddress -replace '-', ':')
            ip      = $(if ($v4) { $v4.IPAddress } else { '' })
            prefix  = $(if ($v4) { [int]$v4.PrefixLength } else { 0 })
            mask    = $mask
            gw      = $(if ($c.IPv4DefaultGateway) { @($c.IPv4DefaultGateway)[0].NextHop } else { '' })
            dns     = @($c.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses } | Select-Object -Unique)
            dhcp    = $(if ($ipif) { [string]$ipif.Dhcp -eq 'Enabled' } else { $null })
            ipv6    = $(if ($v6.Count) { $v6[0] } else { '' })
            profile = $(try { [string](Get-NetConnectionProfile -InterfaceIndex $c.InterfaceIndex -ErrorAction Stop).NetworkCategory } catch { '' })
            ssid    = $(if ($w) { $w.ssid } else { '' })
            signal  = $(if ($w) { $w.signal } else { $null })
            radio   = $(if ($w) { $w.radio } else { '' })
            band    = $(if ($w) { $w.band } else { '' })
            primary = [bool]$c.IPv4DefaultGateway
        })
    }
    $pub = ''
    try { $pub = [string](Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 3 -UseBasicParsing) } catch {}
    $sorted = @($out | Sort-Object { -not $_.primary })
    @{ adapters = $sorted; publicIp = $pub.Trim(); host = $env:COMPUTERNAME; at = (Get-Date).ToString('HH:mm') }
}
function Get-Info {
    $d = New-Object System.IO.DriveInfo 'C'
    $os = Get-CimInstance Win32_OperatingSystem
    $o = (powercfg /getactivescheme) -join ' '
    $ads = @(Get-NetAdapter -Physical | Where-Object Status -eq 'Up')
    $dns = @($ads | ForEach-Object { (Get-DnsClientServerAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4).ServerAddresses } | Select-Object -Unique)
    $br = @('chrome', 'msedge', 'firefox' | Where-Object { (Get-BrowserProcs $_).Count -gt 0 })
    [ordered]@{
        disk     = @{ free = [double]$d.TotalFreeSpace; total = [double]$d.TotalSize }
        ram      = @{ used = [double](($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) * 1KB); total = [double]($os.TotalVisibleMemorySize * 1KB) }
        power    = $(if ($o -match '\(([^)]+)\)') { $Matches[1] } else { '-' })
        uptimeH  = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1)
        os       = ($os.Caption -replace 'Microsoft ', '')
        build    = [string]$os.BuildNumber
        arch     = [string]$os.OSArchitecture
        cpu      = $script:CpuName
        pc       = $env:COMPUTERNAME
        dns      = $dns
        adapter  = $(if ($ads.Count) { $ads[0].Name } else { '' })
        link     = $(if ($ads.Count) { [string]$ads[0].LinkSpeed } else { '' })
        browsers = $br
        winget   = [bool](Get-Command winget -ErrorAction SilentlyContinue)
        cats     = @(@((Get-Targets).Name) + 'Lixeira')
        hwKnown  = (Test-Path (Join-Path $DataDir 'hardware.json'))
        version = (Get-AppVer)
        latest   = $script:Latest
        installLang = $(try { ([string](Get-Content (Join-Path $DataDir 'install-lang.txt') -TotalCount 1 -ErrorAction Stop)).Trim() } catch { '' })
        laptop   = [bool](Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
        store    = [bool]$IsStore
        wuState  = $(try { [string](Get-Service wuauserv -ErrorAction Stop).StartType } catch { 'Unknown' })
        excl     = @((Get-Settings).excl)
        drives   = @(Get-DriveHealth)
    }
}

# Segurança: cada tarefa só aceita as variáveis e valores que a própria tela do app envia.
# Qualquer outro nome ou valor é descartado (outros programas do PC não conseguem mexer no motor administrador).
$TaskVars = @{
    optimize   = @{ DoRestore = 'bool'; DoDism = 'bool'; DoDrivers = 'bool'; DoGpu = 'bool'; DoWinget = 'bool'; DoNet = 'bool'; CloseBrowsers = 'bool'; UseWU = 'bool' }
    clean      = @{ Selected = 'names'; CloseBrowsers = 'bool' }
    setdns     = @{ Mode = @('auto', 'cf', 'g') }
    wusearch   = @{ Type = @('Driver', 'Software') }
    wuinstall  = @{ Type = @('Driver', 'Software') }
    winget     = @{ All = 'bool' }
    startupset = @{ Id = 'id' }
    usbformat  = @{ Disk = 'id'; Uid = 'id'; Fs = @('exFAT', 'NTFS', 'FAT32'); Label = 'id' }
    usbiso     = @{ Disk = 'id'; Uid = 'id'; Mode = @('installer', 'wtg'); Index = 'id' }
    simulate   = @{ DoRestore = 'bool'; DoDism = 'bool'; DoDrivers = 'bool'; DoGpu = 'bool'; DoWinget = 'bool'; DoNet = 'bool'; UseWU = 'bool' }
    purgerun   = @{ Ids = 'ints' }
    instdel    = @{ Ids = 'ints' }
    diskdel    = @{ Ids = 'ints' }
    leftdel    = @{ Ids = 'ints' }
    diskscan   = @{ Nav = 'id' }
    uninstall  = @{ Idx = 'id' }
}
function Get-TaskVars([string]$task, $raw) {
    $out = @{}
    if (-not $Tasks.ContainsKey($task)) { return $null }
    $spec = $TaskVars[$task]
    if (-not $raw -or -not $spec) { return $out }
    foreach ($p in $raw.PSObject.Properties) {
        if (-not $spec.ContainsKey($p.Name)) { continue }
        $k = $spec[$p.Name]; $v = $p.Value
        if ($k -is [array]) { if ($k -contains [string]$v) { $out[$p.Name] = [string]$v } }
        elseif ($k -eq 'bool') { $out[$p.Name] = [bool]$v }
        elseif ($k -eq 'id') { $s = [string]$v; if ($s.Length -le 400) { $out[$p.Name] = $s } }
        elseif ($k -eq 'ints') { $out[$p.Name] = @(@($v) | ForEach-Object { $x = 0; if ([int]::TryParse([string]$_, [ref]$x) -and $x -ge 0) { $x } } | Select-Object -Unique -First 5000) }
        elseif ($k -eq 'names') { $out[$p.Name] = @(@($v) | ForEach-Object { [string]$_ } | Where-Object { $_.Length -le 100 } | Select-Object -First 50) }
    }
    $out
}

function Start-Work([string]$task, [hashtable]$vars) {
    if ($script:Job -or -not $Tasks.ContainsKey($task)) { return $false }
    $sync.Result = $null
    $sync.Steps = $null
    $sync.Prog = $null
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    foreach ($k in $vars.Keys) { $rs.SessionStateProxy.SetVariable($k, $vars[$k]) }
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Core + "`n" + $Tasks[$task])
    Log ">> $($Titles[$task])"
    $script:Job = @{ PS = $ps; RS = $rs; H = $ps.BeginInvoke(); Task = $task; Title = $Titles[$task] }
    $true
}

function Check-Work {
    if ($script:Job -and $script:Job.H.IsCompleted) {
        $j = $script:Job
        $script:Job = $null
        try { [void]$j.PS.EndInvoke($j.H) } catch { Log "Erro: $($_.Exception.Message)" }
        $j.PS.Dispose(); $j.RS.Close()
        Log "OK  $($j.Title) concluído"
        [void]$script:Done.Add(@{ task = $j.Task; result = $sync.Result })
        Save-ToolResult $j.Task $sync.Result
        if ($j.Task -eq 'optimize') { $script:LastFreed = Fmt $(if ($sync.Result) { $sync.Result.freed } else { 0 }) }
        if ($script:BootMode -and $j.Task -eq 'optimize' -and -not $script:TrayAttached) {
            $script:BootMode = $false
            $fr = Fmt $(if ($sync.Result) { $sync.Result.freed } else { 0 })
            $L = (Get-Settings).lang
            $msg = @{ pt = @('CleanPano: otimização concluída', "$fr liberados. Abra o CleanPano para ver os detalhes."); en = @('CleanPano: optimization finished', "$fr freed. Open CleanPano to see the details."); es = @('CleanPano: optimización terminada', "$fr liberados. Abre CleanPano para ver los detalles.") }
            $m = $(if ($msg.ContainsKey($L)) { $msg[$L] } else { $msg.en })
            Show-Toast $m[0] $m[1]
        }
    }
}

function Send-Bytes($ctx, [byte[]]$b, [string]$type, [int]$code = 200) {
    $r = $ctx.Response
    $r.StatusCode = $code
    $r.ContentType = $type
    $r.Headers.Add('Cache-Control', 'no-store')
    $r.ContentLength64 = $b.Length
    $r.OutputStream.Write($b, 0, $b.Length)
    $r.OutputStream.Close()
}
function Send-Json($ctx, $o) { Send-Bytes $ctx ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $o -Depth 8 -Compress))) 'application/json; charset=utf-8' }

# ===== Sensores ao vivo (aba Sistema) =====
# Só APIs do próprio Windows e o nvidia-smi que vem com o driver NVIDIA. Nenhum driver de kernel é instalado,
# por isso temperatura do processador, voltagens e RPM das ventoinhas não aparecem.
# A leitura roda em segundo plano (a janela não trava) e para sozinha 10 s depois que a tela deixa de pedir.
$SenLib = @'
$script:SenCache = @{}
function Sen-Cached([string]$k, [int]$sec, [scriptblock]$sb) {
    $c = $script:SenCache[$k]
    if ($c -and ((Get-Date) - $c.t).TotalSeconds -lt $sec) { return $c.v }
    $v = $null; try { $v = & $sb } catch {}
    $script:SenCache[$k] = @{ t = Get-Date; v = $v }; $v
}
function SR([string]$k, $v, [string]$u, $a = @(), [string]$s = '') { $o = @{ k = $k; v = $(if ($null -eq $v) { $null } else { [math]::Round([double]$v, 1) }); u = $u; a = @($a) }; if ($s) { $o.s = $s }; $o }
function Get-Sensors {
    $groups = New-Object System.Collections.ArrayList
    $inv = [Globalization.CultureInfo]::InvariantCulture
    # processador: uso total, clock real (frequência nominal × % de desempenho) e uso de cada thread
    try {
        $cpuName = Sen-Cached 'cpuname' 3600 { ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name).Trim() }
        $pi = @(Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Property Name, PercentProcessorTime, PercentProcessorPerformance, ProcessorFrequency)
        $tot = $pi | Where-Object Name -eq '_Total' | Select-Object -First 1
        $rows = @()
        if ($tot) {
            $rows += SR 'sn_load' $tot.PercentProcessorTime '%'
            if ($tot.ProcessorFrequency -gt 0) { $rows += SR 'sn_clock' ($tot.ProcessorFrequency * $tot.PercentProcessorPerformance / 100) 'MHz' }
        }
        $th = @($pi | Where-Object { $_.Name -match '^\d+,\d+$' } | Sort-Object { [int]($_.Name.Split(',')[0]) }, { [int]($_.Name.Split(',')[1]) })
        $i = 0; foreach ($x in $th) { $i++; $rows += SR 'sn_thread' $x.PercentProcessorTime '%' @($i) }
        if ($rows.Count) { [void]$groups.Add(@{ id = 'cpu'; cat = 'cpu'; name = $cpuName; rows = $rows }) }
    } catch {}
    # memória
    try {
        $os = Get-CimInstance Win32_OperatingSystem -Property TotalVisibleMemorySize, FreePhysicalMemory
        $tk = [double]$os.TotalVisibleMemorySize; $fk = [double]$os.FreePhysicalMemory
        if ($tk -gt 0) { [void]$groups.Add(@{ id = 'ram'; cat = 'ram'; name = ('{0:N1} GB' -f ($tk / 1MB)); rows = @((SR 'sn_load' ((1 - $fk / $tk) * 100) '%'), (SR 'sn_used' (($tk - $fk) / 1MB) 'GB'), (SR 'sn_free' ($fk / 1MB) 'GB')) }) }
    } catch {}
    # placa de vídeo NVIDIA: nvidia-smi (vem junto com o driver)
    $hasNv = $false
    try {
        $smi = Sen-Cached 'smipath' 3600 { $c = Get-Command nvidia-smi -ErrorAction SilentlyContinue; if ($c) { $c.Source } else { $p = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'; if (Test-Path $p) { $p } else { '' } } }
        if ($smi) {
            $out = @(& $smi --query-gpu=name,temperature.gpu,utilization.gpu,clocks.gr,clocks.mem,fan.speed,power.draw,memory.used,memory.total --format=csv,noheader,nounits 2>$null)
            $gi = 0
            foreach ($ln in $out) {
                $c = @($ln.Split(',') | ForEach-Object { $_.Trim() }); if ($c.Count -lt 9) { continue }
                $n = { param($s) $d = 0.0; if ([double]::TryParse($s, [Globalization.NumberStyles]::Float, $inv, [ref]$d)) { $d } else { $null } }
                $t = & $n $c[1]
                $rows = @((SR 'sn_temp' $t '°C' @() $(if ($t -ge 83) { 'warn' } else { '' })), (SR 'sn_load' (& $n $c[2]) '%'), (SR 'sn_core' (& $n $c[3]) 'MHz'), (SR 'sn_mem' (& $n $c[4]) 'MHz'))
                $fan = & $n $c[5]; if ($null -ne $fan) { $rows += SR 'sn_fan' $fan '%' }
                $pw = & $n $c[6]; if ($null -ne $pw) { $rows += SR 'sn_power' $pw 'W' }
                $mu = & $n $c[7]; $mt = & $n $c[8]; if ($null -ne $mu) { $rows += SR 'sn_vram' $mu 'MB' }; if ($mu -and $mt) { $rows += SR 'sn_vramp' ($mu / $mt * 100) '%' }
                [void]$groups.Add(@{ id = "nv$gi"; cat = 'gpu'; name = $c[0]; rows = $rows }); $gi++; $hasNv = $true
            }
        }
    } catch {}
    # outras placas (AMD/Intel): uso 3D e memória dedicada pelos contadores de GPU do Windows
    if (-not $hasNv) {
        try {
            $gname = Sen-Cached 'gpuname' 3600 { @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic|Remote|Virtual|Mirror|Parsec|Meta|Indirect' } | Select-Object -ExpandProperty Name)[0] }
            $eng = @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Filter "Name LIKE '%engtype_3D'" -Property Name, UtilizationPercentage)
            if ($eng.Count -and $gname) {
                $byL = @{}; foreach ($e in $eng) { if ($e.Name -match 'luid_(0x[0-9a-f]+_0x[0-9a-f]+)') { $byL[$Matches[1]] += [double]$e.UtilizationPercentage } }
                $load = [math]::Min(100, (@($byL.Values) | Measure-Object -Maximum).Maximum)
                $rows = @(SR 'sn_load' $load '%')
                $mem = @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUAdapterMemory -Property DedicatedUsage)
                $du = ($mem | Measure-Object DedicatedUsage -Maximum).Maximum; if ($du -gt 0) { $rows += SR 'sn_vram' ($du / 1MB) 'MB' }
                [void]$groups.Add(@{ id = 'gpu0'; cat = 'gpu'; name = $gname; rows = $rows })
            }
        } catch {}
    }
    # discos: temperatura e desgaste (SMART pelo Windows, lido a cada 30 s) + atividade ao vivo
    try {
        $dk = Sen-Cached 'disks' 30 { @(Get-PhysicalDisk | ForEach-Object { $rc = $_ | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue; @{ n = [string]$_.DeviceId; name = $_.FriendlyName; ssd = ([string]$_.MediaType -eq 'SSD'); bus = [string]$_.BusType; t = $rc.Temperature; w = $rc.Wear } }) }
        $pd = @(Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Property Name, PercentDiskTime, DiskReadBytesPersec, DiskWriteBytesPersec)
        foreach ($d in $dk) {
            $rows = @()
            if ($d.t) { $lim = $(if ($d.bus -eq 'NVMe') { 70 } else { 60 }); $rows += SR 'sn_temp' $d.t '°C' @() $(if ($d.t -ge $lim) { 'warn' } else { '' }) }
            $p = $pd | Where-Object { $_.Name -match ('^' + $d.n + '( |$)') } | Select-Object -First 1
            if ($p) { $rows += SR 'sn_act' ([math]::Min(100, [double]$p.PercentDiskTime)) '%'; $rows += SR 'sn_read' ($p.DiskReadBytesPersec / 1MB) 'MB/s'; $rows += SR 'sn_write' ($p.DiskWriteBytesPersec / 1MB) 'MB/s' }
            if ($d.ssd -and $null -ne $d.w) { $rows += SR 'sn_wear' $d.w '%' @() $(if ($d.w -ge 80) { 'warn' } else { '' }) }
            if ($rows.Count) { [void]$groups.Add(@{ id = "disk$($d.n)"; cat = 'disk'; name = $d.name; rows = $rows }) }
        }
    } catch {}
    # rede: download e upload ao vivo da placa mais usada
    try {
        $ni = @(Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -Property Name, BytesReceivedPersec, BytesSentPersec | Where-Object { $_.Name -notmatch 'isatap|Teredo|Loopback|vEthernet|Virtual|Pseudo' } | Sort-Object { [double]$_.BytesReceivedPersec + [double]$_.BytesSentPersec } -Descending)
        if ($ni.Count) { $n0 = $ni[0]; [void]$groups.Add(@{ id = 'net'; cat = 'net'; name = ($n0.Name -replace '\[|\]', ''); rows = @((SR 'sn_down' ($n0.BytesReceivedPersec * 8 / 1MB) 'Mbps'), (SR 'sn_up' ($n0.BytesSentPersec * 8 / 1MB) 'Mbps')) }) }
    } catch {}
    # bateria (notebook): carga, desgaste, ciclos e potência
    try {
        $bs = Sen-Cached 'batstatic' 60 {
            $des = (Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop | Select-Object -First 1).DesignedCapacity
            $full = (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop | Select-Object -First 1).FullChargedCapacity
            $cyc = (Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction SilentlyContinue | Select-Object -First 1).CycleCount
            @{ des = [double]$des; full = [double]$full; cyc = $cyc }
        }
        if ($bs -and $bs.full -gt 0) {
            $st = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop | Select-Object -First 1
            $rows = @(SR 'sn_charge' ([math]::Min(100, $st.RemainingCapacity / $bs.full * 100)) '%')
            if ($bs.des -gt 0) { $w = [math]::Max(0, (1 - $bs.full / $bs.des) * 100); $rows += SR 'sn_wear' $w '%' @() $(if ($w -ge 40) { 'warn' } else { '' }) }
            if ($bs.cyc -gt 0) { $rows += SR 'sn_cycles' $bs.cyc '' }
            $mw = $(if ($st.Charging) { $st.ChargeRate } elseif (-not $st.PowerOnline) { $st.DischargeRate } else { 0 })
            if ($mw -gt 0) { $rows += SR $(if ($st.Charging) { 'sn_chg' } else { 'sn_dis' }) ($mw / 1000) 'W' }
            [void]$groups.Add(@{ id = 'bat'; cat = 'bat'; name = $(if ($st.PowerOnline) { 'AC' } else { 'DC' }); rows = $rows })
        }
    } catch {}
    @{ at = (Get-Date -f 'HH:mm:ss'); groups = @($groups) }
}
while (((Get-Date) - $sync.SenAsked).TotalSeconds -lt 10) { try { $sync.Sen = Get-Sensors } catch {}; Start-Sleep -Milliseconds 1800 }
'@
function Start-Sensors {
    $sync.SenAsked = Get-Date
    if ($script:SenJob -and -not $script:SenJob.H.IsCompleted) { return }
    if ($script:SenJob) { try { [void]$script:SenJob.PS.EndInvoke($script:SenJob.H) } catch {}; $script:SenJob.PS.Dispose(); $script:SenJob.RS.Close() }
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open(); $rs.SessionStateProxy.SetVariable('sync', $sync)
    $ps = [powershell]::Create(); $ps.Runspace = $rs; [void]$ps.AddScript($SenLib)
    $script:SenJob = @{ PS = $ps; RS = $rs; H = $ps.BeginInvoke() }
}

function Handle($ctx) {
    $req = $ctx.Request
    $q = $req.QueryString
    $ap = $req.Url.AbsolutePath
    # Segurança: só a própria janela do CleanPano pode falar com o motor (que roda como administrador).
    # - Host precisa ser 127.0.0.1:porta (bloqueia DNS rebinding)
    # - chamadas /api/ exigem o cabeçalho X-CleanPano (sites não conseguem enviar sem a permissão CORS, que o motor nunca dá)
    # - Origin, se vier, precisa ser a do próprio app
    $okHost = ($req.UserHostName -eq "127.0.0.1:$Port")
    $org = $req.Headers['Origin']
    $okOrigin = (-not $org) -or ($org -eq "http://127.0.0.1:$Port")
    $isApi = $ap.ToLower().StartsWith('/api/')
    if (-not $okHost -or -not $okOrigin -or ($isApi -and $req.Headers['X-CleanPano'] -ne '1') -or $req.HttpMethod -eq 'OPTIONS') {
        try { $ctx.Response.StatusCode = 403; $ctx.Response.Close() } catch {}
        return
    }
    if ($ap -match '^/([A-Za-z0-9_\-]+/)*[A-Za-z0-9_\-.]+\.(js|woff2|ico|png|svg|css|webp)$' -and $ap -notmatch '\.\.') {
        $f = Join-Path $UiDir ($ap.TrimStart('/') -replace '/', '\')
        if (Test-Path -LiteralPath $f -PathType Leaf) { Send-Bytes $ctx ([IO.File]::ReadAllBytes($f)) $Mime[$Matches[2]]; return }
    }
    switch ($req.Url.AbsolutePath.ToLower()) {
        '/' { Send-Bytes $ctx ([IO.File]::ReadAllBytes($UiFile)) 'text/html; charset=utf-8' }
        '/api/ping' { Send-Json $ctx @{ ok = $true } }
        '/api/info' { Send-Json $ctx (Get-Info) }
        '/api/netinfo' { Send-Json $ctx (Get-NetDetails) }
        '/api/usb' { Send-Json $ctx @{ disks = @(Get-UsbDisks) } }
        '/api/history' { $h = Get-Hist; Send-Json $ctx @{ total = [double]$h.total; runs = [int]$h.runs; since = $h.since; items = @(@($h.items) | Where-Object { $_ } | Select-Object -Last 120) } }
        '/api/apps' { $script:Apps = @(Get-Apps); Send-Json $ctx @{ items = @($script:Apps | ForEach-Object { @{ name = $_.name; ver = $_.ver; pub = $_.pub; size = $_.size; date = $_.date } }) } }
        '/api/drives' { Send-Json $ctx @{ items = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and [string]$_.DriveType -in 'Fixed', 'Removable' } | ForEach-Object { @{ l = $_.Name.Substring(0, 1); label = [string]$_.VolumeLabel; size = [double]$_.TotalSize; free = [double]$_.TotalFreeSpace } }) } }
        '/api/pickiso' { Send-Json $ctx (Select-Iso) }
        '/api/sensors' { $script:LastSeen = Get-Date; Start-Sensors; Send-Json $ctx $(if ($sync.Sen) { $sync.Sen } else { @{ at = ''; groups = @() } }) }
        '/api/poll' {
            $script:LastSeen = Get-Date
            $script:LastPoll = Get-Date
            $script:QuitAt = $null
            Check-Work
            $lines = New-Object System.Collections.ArrayList
            $l = $null
            while ($sync.Q.TryDequeue([ref]$l)) { [void]$lines.Add($l) }
            $done = @($script:Done.ToArray())
            $script:Done.Clear()
            Send-Json $ctx @{ busy = [bool]$script:Job; task = $(if ($script:Job) { $script:Job.Title } else { '' }); key = $(if ($script:Job) { $script:Job.Task } else { '' }); lines = @($lines.ToArray()); done = $done; prog = $sync.Prog; steps = $(if ($sync.Steps) { @($sync.Steps | ForEach-Object { @{ id = $_.id; name = $_.name; state = $_.state; detail = $_.detail } }) } else { $null }) }
        }
        '/api/run' {
            $body = (New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
            $vars = Get-TaskVars ([string]$body.task) $body.vars
            # o ISO é sempre o arquivo escolhido na janela do Windows, nunca um caminho mandado pela tela
            if ([string]$body.task -eq 'usbiso' -and $null -ne $vars) { if ($script:PickedIso) { $vars.Iso = $script:PickedIso; $vars.Kind = $script:PickedKind } else { $vars = $null } }
            if ($null -ne $vars -and [string]$body.task -eq 'usbiso' -and $vars.Mode -eq 'wtg') { $ix = 0; if ($script:PickedKind -ne 'windows' -or -not [int]::TryParse([string]$vars.Index, [ref]$ix) -or $ix -notin @($script:PickedEds)) { $vars = $null } else { $vars.Index = $ix } }
            if ($null -ne $vars) { $vars = Resolve-ToolVars ([string]$body.task) $vars }
            if ($vars -is [hashtable] -and $vars.Cached) { [void]$script:Done.Add(@{ task = 'diskscan'; result = $vars.Cached }); Send-Json $ctx @{ ok = $true }; return }
            Send-Json $ctx @{ ok = ($null -ne $vars -and (Start-Work ([string]$body.task) $vars)) }
        }
        '/api/startupkeep' {
            # marcar/desmarcar um programa: desmarcado = mantido (o botão de desativar pula ele)
            $id = [string]$q['id']; $keep = ($q['keep'] -eq '1'); $nm = [string]$q['name']
            $ok = $false
            if ($id) { try { Set-KeepOne $id $keep; $ok = $true; Log $(if ($keep) { "Inicialização: '$nm' desmarcado (será mantido)" } else { "Inicialização: '$nm' marcado (será desativado pelo botão)" }) } catch { Log "Erro ao salvar a escolha de inicialização: $($_.Exception.Message)" } }
            Send-Json $ctx @{ ok = $ok }
        }
        '/api/open' {
            switch ($q['w']) {
                'logs' { Start-Process explorer.exe $LogDir }
                'taskmgr' { Start-Process taskmgr.exe '/7 /startup' }
                'devmgmt' { Start-Process devmgmt.msc }
                'rstrui' { Start-Process rstrui.exe }
            }
            Send-Json $ctx @{ ok = $true }
        }
        '/api/power' {
            if ($q['m'] -eq 'high') { powercfg -setactive SCHEME_MIN; Log 'Plano de energia: Alto desempenho' }
            else { powercfg -setactive SCHEME_BALANCED; Log 'Plano de energia: Equilibrado' }
            Send-Json $ctx @{ ok = $true }
        }
        '/api/status' { $script:LastSeen = Get-Date; $script:QuitAt = $null; Check-Work; Send-Json $ctx (Get-Status) }
        '/api/tray' { $script:TrayAttached = $true; $script:LastSeen = Get-Date; Send-Json $ctx @{ ok = $true } }
        '/api/optimize-saved' { Send-Json $ctx @{ ok = (Start-Work 'optimize' (Get-SavedOptVars)) } }
        '/api/settings' {
            if ($req.HttpMethod -eq 'POST') {
                $b = (New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
                $cfg = Get-Settings
                if ($b.opts) { $cfg.opts = $b.opts }
                if ($b.lang -and ([string]$b.lang) -match '^[a-z]{2}$') { $cfg.lang = [string]$b.lang }
                if ($null -ne $b.excl) {
                    $ok = @(@((Get-Targets).Name) + 'Lixeira')
                    $cfg.excl = @(@($b.excl) | ForEach-Object { [string]$_ } | Where-Object { $ok -contains $_ } | Select-Object -Unique)
                    Log $(if ($cfg.excl.Count) { "Exclusões salvas: $($cfg.excl -join ', ')" } else { 'Exclusões: nenhuma' })
                }
                Save-Settings $cfg
                if ($null -ne $b.autostart) {
                    if ($b.autostart) { Register-Boot }
                    else { Unregister-ScheduledTask -TaskName 'CleanPano' -Confirm:$false -ErrorAction SilentlyContinue; Log 'Inicialização automática desligada' }
                }
            }
            Send-Json $ctx @{ autostart = (Test-Boot); excl = @((Get-Settings).excl) }
        }
        '/api/quit' { $script:QuitAt = (Get-Date).AddSeconds(6); Send-Json $ctx @{ ok = $true } }
        default { Send-Bytes $ctx ([Text.Encoding]::UTF8.GetBytes('not found')) 'text/plain' 404 }
    }
}

$listener = $null
try {
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$Port/")
    $listener.Start()
    Log "CleanPano pronto (porta $Port)"
    Start-UpdCheck
    try { $tk = Get-ScheduledTask -TaskName 'CleanPano' -ErrorAction Stop; if (("$($tk.Actions[0].Execute) $($tk.Actions[0].Arguments)") -notlike "*$(Get-BootTarget)*") { Register-Boot } } catch {}
    if ($Boot) {
        $script:BootMode = $true
        $script:BootRun = $true
        Log 'Iniciado com o Windows: otimização automática (bandeja)'
        [void](Start-Work 'optimize' (Get-SavedOptVars))
        Start-Process explorer.exe "`"$(Get-BootTarget)`""
    }
    $stop = $false
    while (-not $stop) {
        $t = $listener.GetContextAsync()
        while (-not $t.Wait(300)) {
            Check-Work
            Finish-UpdCheck
            $idle = ((Get-Date) - $script:LastSeen).TotalSeconds
            if (-not $script:Job -and (($script:QuitAt -and (Get-Date) -gt $script:QuitAt) -or $idle -gt 120)) { $stop = $true; break }
        }
        if ($stop) { break }
        $ctx = $t.Result
        try { Handle $ctx } catch { try { Send-Json $ctx @{ ok = $false; error = $_.Exception.Message } } catch {} }
    }
} catch {
    "$(Get-Date -f 'yyyy-MM-dd HH:mm:ss')  $($_.Exception.Message)" | Add-Content $ErrFile -Encoding UTF8
} finally {
    if ($listener) { try { $listener.Stop(); $listener.Close() } catch {} }
}
