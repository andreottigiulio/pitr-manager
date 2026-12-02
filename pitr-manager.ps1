param(
    [switch]$Report,
    [switch]$CheckUI
)

$ErrorActionPreference = 'Stop'

# Ripristino temporizzato (Point-in-time restore) di Windows 11.
# I valori nel registro sotto ...\Setup\Recovery\PITR non sono documentati:
# sono stati ricavati da PITR.dll e RemoteRemediationCSP.dll e confermati sul campo.
$KeyPath    = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR\Settings'
$SnapPath   = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\Recovery\PITR\Snapshots'
$TaskPath   = '\Microsoft\Windows\Setup\'
$TaskName   = 'PITRTask'
$PitrClsid  = '{093CB270-C282-4C22-B2EA-7D2BF1C30BBF}'
$LevelOrder = @('GPO','CSP','UX')
$FreeWarnBytes   = 20GB
$MinOsVolumeBytes = 200GB

# ------------------------------------------------------------------ helpers --

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Fmt-Minutes([double]$m) {
    if ($m -lt 1) { return ('{0:N0} s' -f ($m * 60)) }
    if ($m -lt 60) { return ('{0:N0} min' -f $m) }
    if ($m -lt 1440) {
        $h = $m / 60
        if ($h -eq 1) { return '1 ora' }
        return ('{0:N1} ore' -f $h)
    }
    $d = $m / 1440
    if ($d -eq 1) { return '1 giorno' }
    return ('{0:N1} giorni' -f $d)
}

function Fmt-Interval([int]$m) {
    if ($m -ge 1440 -and ($m % 1440) -eq 0) {
        $d = $m / 1440
        $dTxt = if ($d -eq 1) { '1 giorno' } else { "$d giorni" }
        return ('{0} min ({1} ore = {2})' -f $m, ($m / 60), $dTxt)
    }
    if ($m -ge 60 -and ($m % 60) -eq 0) { return ('{0} min ({1} ore)' -f $m, ($m / 60)) }
    return ('{0} min' -f $m)
}

function Fmt-Age([TimeSpan]$t) {
    if ($t.TotalMinutes -lt 60) { return ('{0:N0} min' -f $t.TotalMinutes) }
    if ($t.TotalHours -lt 48) { return ('{0:N1} ore' -f $t.TotalHours) }
    return ('{0:N1} giorni' -f $t.TotalDays)
}

function Fmt-Level([string]$l) {
    switch ($l) {
        'GPO'     { return 'criterio di gruppo (GPO)' }
        'CSP'     { return 'MDM/CSP' }
        'UX'      { return 'Impostazioni di Windows' }
        'DEFAULT' { return 'predefinito' }
        default   { return $l }
    }
}

function Fmt-Iso([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return '—' }
    try {
        $ts = [System.Xml.XmlConvert]::ToTimeSpan($s)
        if ($ts.TotalSeconds -eq 0) { return 'nessuno' }
        return (Fmt-Minutes $ts.TotalMinutes)
    } catch { return $s }
}

function Fmt-TaskState([string]$s) {
    switch ($s) {
        'Ready'    { return 'pronta' }
        'Running'  { return 'in esecuzione' }
        'Disabled' { return 'disabilitata' }
        'Queued'   { return 'in attesa' }
        default    { return $s.ToLower() }
    }
}

function Fmt-TaskResult([int]$code) {
    $u = [uint32]([int64]$code -band 0xFFFFFFFF)
    $h = '0x{0:X}' -f $u
    switch ($u) {
        0      { return "$h (successo)" }
        267009 { return "$h (in esecuzione)" }
        267011 { return "$h (mai eseguita)" }
        267014 { return "$h (terminata dall'utente)" }
        default { return "$h (errore)" }
    }
}

function Fmt-Bool($b) { if ($b) { return 'sì' } else { return 'no' } }

function Fmt-RunLevel([string]$s) {
    switch ($s) {
        'Highest' { return 'privilegi elevati' }
        'Limited' { return 'utente normale' }
        default   { return $s }
    }
}

function Fmt-TriggerType([string]$s) {
    switch ($s) {
        'Boot'         { return 'avvio del sistema' }
        'Logon'        { return 'accesso utente' }
        'Time'         { return 'orario pianificato' }
        'Daily'        { return 'giornaliero' }
        'Registration' { return 'registrazione' }
        'Idle'         { return 'inattività' }
        'Event'        { return 'evento' }
        default        { return $s }
    }
}

function Fmt-SvcStatus([string]$s) {
    switch ($s) {
        'Running' { return 'in esecuzione' }
        'Stopped' { return 'fermo' }
        'Paused'  { return 'in pausa' }
        default   { return $s.ToLower() }
    }
}

function Fmt-SvcStart([string]$s) {
    switch ($s) {
        'Automatic'             { return 'automatico' }
        'AutomaticDelayedStart' { return 'automatico ritardato' }
        'Manual'                { return 'manuale' }
        'Disabled'              { return 'DISABILITATO' }
        default                 { return $s }
    }
}

function Get-ToneHex([string]$tone) {
    switch ($tone) {
        'ok'    { return '#2C7A4B' }
        'warn'  { return '#B7791F' }
        'bad'   { return '#B02A2A' }
        'muted' { return '#6B7280' }
        default { return '#1F2328' }
    }
}

# ------------------------------------------------------------- PITR reading --

$script:MdmCache = $null
function Test-Mdm {
    if ($null -ne $script:MdmCache) { return $script:MdmCache }
    # dsregcmd riporta MdmUrl solo se il dispositivo è davvero iscritto a un MDM.
    try {
        $exe = Join-Path $env:SystemRoot 'System32\dsregcmd.exe'
        if (Test-Path -LiteralPath $exe) {
            $out = (& $exe /status 2>&1 | Out-String)
            foreach ($l in ($out -split "`r?`n")) {
                if ($l -match '^\s*MdmUrl\s*:\s*(\S+)') {
                    $script:MdmCache = ($matches[1] -ne 'NO')
                    return $script:MdmCache
                }
            }
        }
    } catch { }
    # Fallback: le voci "authority" con UPN vuoto sono interne di Windows, non MDM.
    $result = $false
    $root = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
    if (Test-Path $root) {
        foreach ($k in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or $p.EnrollmentState -ne 1) { continue }
            $provider = [string]$p.ProviderID
            if ([string]::IsNullOrWhiteSpace($provider)) { continue }
            if ($provider -in @('Deploy Authority','Cloud Authority','Local Authority')) { continue }
            if (-not [string]::IsNullOrWhiteSpace([string]$p.UPN)) { $result = $true; break }
        }
    }
    $script:MdmCache = $result
    return $result
}

function Get-DiskInfo {
    $letter = $env:SystemDrive
    $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$letter'" -ErrorAction SilentlyContinue
    if (-not $d) { return $null }
    return [pscustomobject]@{ Letter = $letter; Size = [int64]$d.Size; Free = [int64]$d.FreeSpace }
}

function Get-DefaultActive {
    $reasons = @()
    $ed = ''
    try { $ed = [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).EditionID } catch { }
    $homePro = $ed -in @('Core','CoreSingleLanguage','CoreCountrySpecific','Professional')
    if (-not $homePro) { $reasons += "edizione $ed (l'attivazione predefinita vale solo su Home e Pro)" }
    $cs = $null
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { }
    if ($cs -and $cs.PartOfDomain) { $reasons += 'PC aggiunto a un dominio' }
    if (Test-Mdm) { $reasons += 'PC gestito tramite MDM' }
    $dsk = Get-DiskInfo
    if ($dsk -and $dsk.Size -lt $MinOsVolumeBytes) {
        $reasons += ('volume di sistema sotto 200 GB (ora {0:N1} GB)' -f ($dsk.Size / 1GB))
    }
    $val = if ($reasons.Count -eq 0) { 1 } else { 0 }
    $why = if ($reasons.Count -eq 0) { 'PC Home/Pro non gestito con volume almeno 200 GB' } else { ($reasons -join '; ') }
    return [pscustomobject]@{ Value = $val; Reason = $why }
}

function Get-Support {
    $dll = ''
    try {
        $key = "HKLM:\SOFTWARE\Classes\CLSID\$PitrClsid\InprocServer32"
        $dll = [string](Get-ItemProperty -LiteralPath $key -ErrorAction Stop).'(default)'
    } catch { }
    $com = -not [string]::IsNullOrWhiteSpace($dll)
    $ver = ''
    $file = ''
    if ($com) {
        $file = [Environment]::ExpandEnvironmentVariables($dll)
        if (Test-Path -LiteralPath $file) {
            try {
                $fv = [string][System.Diagnostics.FileVersionInfo]::GetVersionInfo($file).FileVersion
                $ver = ($fv -split ' ')[0]
            } catch { }
        } else { $com = $false }
    }
    return [pscustomobject]@{ Com = $com; Version = $ver; File = $file }
}

function Get-PitrTask {
    $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $null }
    $info = $null
    try { $info = Get-ScheduledTaskInfo -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop } catch { }
    $acts = @()
    try { $acts = @($t.Actions | ForEach-Object { [string]$_.ClassId } | Where-Object { $_ }) } catch { }
    $trigs = @()
    try {
        $trigs = @($t.Triggers | ForEach-Object {
            $type = [string]$_.CimClass.CimClassName -replace '^MSFT_Task','' -replace 'Trigger$',''
            [pscustomobject]@{ Type = $type; Delay = [string]$_.Delay }
        })
    } catch { }
    return [pscustomobject]@{ Task = $t; Info = $info; Actions = $acts; Triggers = $trigs }
}

function Get-PitrVal([string]$Name) {
    foreach ($lvl in $LevelOrder) {
        $vn = "${Name}_$lvl"
        $p = Get-ItemProperty -Path $KeyPath -Name $vn -ErrorAction SilentlyContinue
        if ($null -ne $p -and $null -ne $p.$vn) {
            return [pscustomobject]@{ Name = $Name; Value = [int]$p.$vn; Level = $lvl }
        }
    }
    return $null
}

function Get-RawValues {
    $out = @()
    if (-not (Test-Path $KeyPath)) { return @() }
    $p = Get-ItemProperty -Path $KeyPath -ErrorAction SilentlyContinue
    if (-not $p) { return @() }
    foreach ($prop in $p.PSObject.Properties) {
        if ($prop.Name -match '^(.+)_(GPO|CSP|UX)$') {
            $out += [pscustomobject]@{ Name = $matches[1]; Level = $matches[2]; Value = $prop.Value }
        }
    }
    return @($out)
}

function Set-PitrVal([string]$Name, [int]$Value) {
    if (-not (Test-Path $KeyPath)) { New-Item -Path $KeyPath -Force | Out-Null }
    New-ItemProperty -Path $KeyPath -Name "${Name}_UX" -Value $Value -PropertyType DWord -Force | Out-Null
}

function Get-Points {
    if (-not (Test-Path $SnapPath)) { return @() }
    $raw = @()
    foreach ($k in @(Get-ChildItem $SnapPath -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        $when = $null
        try {
            $bytes = $p.TimeUTC
            if ($bytes -is [byte[]] -and $bytes.Length -ge 8) {
                $when = [DateTime]::FromFileTimeUtc([BitConverter]::ToInt64($bytes, 0)).ToLocalTime()
            }
        } catch { }
        $raw += [pscustomobject]@{
            When     = $when
            Id       = [string]$p.Id
            Build    = [string]$p.Build
            Revision = [string]$p.Revision
        }
    }
    $vss = @{}
    $vssOk = $false
    if ($raw.Count -gt 0) {
        try {
            foreach ($s in @(Get-CimInstance Win32_ShadowCopy -ErrorAction Stop)) { $vss[$s.ID.ToUpperInvariant()] = $true }
            $vssOk = $true
        } catch { }
    }
    $list = @($raw | Sort-Object @{ Expression = { if ($_.When) { $_.When } else { [datetime]::MinValue } } } -Descending | ForEach-Object {
        $inVss = $null
        if ($vssOk -and $_.Id) { $inVss = $vss.ContainsKey($_.Id.ToUpperInvariant()) }
        $age = $null
        if ($_.When) { $age = (Get-Date) - $_.When }
        [pscustomobject]@{ When = $_.When; Age = $age; Id = $_.Id; Build = $_.Build; Revision = $_.Revision; InVss = $inVss }
    })
    return @($list)
}

function Get-VssServices {
    $out = @()
    foreach ($n in @('swprv','vss')) {
        $s = Get-Service -Name $n -ErrorAction SilentlyContinue
        if ($s) { $out += [pscustomobject]@{ Name = $n; Status = [string]$s.Status; Start = [string]$s.StartType } }
    }
    return @($out)
}

function Get-IdleHealth {
    $res = [pscustomobject]@{ Boot = $null; Uptime = [TimeSpan]::Zero; Total = 0; RanSinceBoot = 0; Blocked = $false }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $res.Boot = $os.LastBootUpTime
        $res.Uptime = (Get-Date) - $os.LastBootUpTime
    } catch { return $res }
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object {
            $_.Settings -and $_.Settings.RunOnlyIfIdle -eq $true -and
            -not ($_.TaskPath -eq $TaskPath -and $_.TaskName -eq $TaskName)
        })
        $res.Total = $tasks.Count
        foreach ($t in $tasks) {
            $ti = Get-ScheduledTaskInfo -TaskPath $t.TaskPath -TaskName $t.TaskName -ErrorAction SilentlyContinue
            if ($ti -and $ti.LastRunTime -and $ti.LastRunTime.Year -gt 2000 -and $ti.LastRunTime -ge $res.Boot) {
                $res.RanSinceBoot++
            }
        }
    } catch { }
    $res.Blocked = ($res.Total -gt 0 -and $res.RanSinceBoot -eq 0 -and $res.Uptime.TotalHours -ge 2)
    return $res
}

function Get-PowerRequests {
    try { $txt = (& powercfg.exe /requests 2>&1 | Out-String).Trim() } catch { $txt = "Non disponibile: $($_.Exception.Message)" }
    if ([string]::IsNullOrWhiteSpace($txt)) { $txt = 'Nessuna richiesta di alimentazione attiva.' }
    return $txt
}

# --------------------------------------------------------------- diagnostics --

function Get-Diag {
    $nt = $null
    try { $nt = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop } catch { }
    $build = 0
    if ($nt) { [void][int]::TryParse([string]$nt.CurrentBuild, [ref]$build) }
    $name = if ($nt) { [string]$nt.ProductName } else { '' }
    if ($build -ge 22000) { $name = $name -replace '^Windows 10','Windows 11' }
    $os = [pscustomobject]@{
        Name      = $name
        Display   = if ($nt) { [string]$nt.DisplayVersion } else { '' }
        Build     = $build
        UBR       = if ($nt) { [string]$nt.UBR } else { '' }
        EditionID = if ($nt) { [string]$nt.EditionID } else { '' }
        Arch      = $env:PROCESSOR_ARCHITECTURE
    }

    $support = Get-Support
    $task = Get-PitrTask
    $support | Add-Member -NotePropertyName Task -NotePropertyValue ($null -ne $task)
    $level = if ($support.Com -and $support.Task) { 'ok' } elseif ($support.Com -or $support.Task) { 'partial' } else { 'none' }
    $support | Add-Member -NotePropertyName Level -NotePropertyValue $level

    $active = Get-PitrVal 'Active'
    $interval = Get-PitrVal 'SnapshotInterval'
    $retention = Get-PitrVal 'MaxTimespan'
    $maxSize = Get-PitrVal 'MaxGlobalSize'
    $maxCount = Get-PitrVal 'MaxCount'
    $defaultActive = Get-DefaultActive
    $effActive = if ($active) { $active } else { [pscustomobject]@{ Value = $defaultActive.Value; Level = 'DEFAULT' } }

    $disk = Get-DiskInfo
    $cs = $null
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch { }
    $domain = [bool]($cs -and $cs.PartOfDomain)
    $mdm = Test-Mdm
    $winre = Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\Recovery\ReAgent.xml')
    $vss = @(Get-VssServices)
    $vssAdmin = ''
    if (Test-Admin) {
        try { $vssAdmin = (& vssadmin.exe list shadowstorage 2>&1 | Out-String).Trim() } catch { }
    }

    $diag = [pscustomobject]@{
        Os           = $os
        Support      = $support
        Task         = $task
        Settings     = [pscustomobject]@{
            Active    = $active
            Interval  = $interval
            Retention = $retention
            MaxSize   = $maxSize
            MaxCount  = $maxCount
        }
        EffActive    = $effActive
        DefaultActive = $defaultActive
        RawValues    = @(Get-RawValues)
        Disk         = $disk
        Domain       = $domain
        Mdm          = $mdm
        WinRE        = $winre
        Vss          = $vss
        VssAdmin     = $vssAdmin
        Points       = @(Get-Points)
        Idle         = Get-IdleHealth
        Power        = Get-PowerRequests
    }
    $diag | Add-Member -NotePropertyName Verdict -NotePropertyValue (Get-Verdict $diag)
    return $diag
}

function Get-Verdict($d) {
    $issues = New-Object 'System.Collections.Generic.List[object]'
    $intervalMin = if ($d.Settings.Interval) { [int]$d.Settings.Interval.Value } else { 1440 }
    $eff = [int]$d.EffActive.Value

    if ($d.Support.Level -eq 'none') {
        $issues.Add([pscustomobject]@{ Sev = 'bad'; Text = "La funzione non è presente in questo Windows: mancano sia il componente degli snapshot sia l'attività PITRTask. Di solito arriva con gli aggiornamenti cumulativi: controlla Windows Update." })
    } elseif ($d.Support.Level -eq 'partial') {
        $miss = @()
        if (-not $d.Support.Com) { $miss += 'il componente degli snapshot' }
        if (-not $d.Task) { $miss += "l'attività PITRTask" }
        $issues.Add([pscustomobject]@{ Sev = 'bad'; Text = ('Installazione incompleta: manca ' + ($miss -join ' e ') + '. Prova "sfc /scannow" come amministratore oppure reinstalla gli aggiornamenti.') })
    }

    if ($d.Task) {
        if ([string]$d.Task.Task.State -eq 'Disabled') {
            $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = "L'attività PITRTask è disabilitata: Windows non crea punti. Premi Abilita (la riabilita)." })
        }
        $ti = $d.Task.Info
        if ($ti -and $ti.LastRunTime -and $ti.LastRunTime.Year -gt 2000) {
            $u = [uint32]([int64]$ti.LastTaskResult -band 0xFFFFFFFF)
            if ($u -ne 0 -and $u -ne 267009) {
                $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = ("L'ultima esecuzione di PITRTask è terminata con " + (Fmt-TaskResult $ti.LastTaskResult) + '. Controlla Visualizzatore eventi (registro TaskScheduler) e spazio libero.') })
            }
        }
    }

    if ($d.Settings.Active) {
        if ([int]$d.Settings.Active.Value -eq 0) {
            $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = ('Il ripristino temporizzato è SPENTO: Active=0 al livello ' + (Fmt-Level $d.Settings.Active.Level) + '. Premi Abilita.') })
        }
    } elseif ($eff -eq 0) {
        $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = ('Active non è impostato e su questo PC il predefinito di Windows è SPENTO (' + $d.DefaultActive.Reason + '). Premi Abilita per attivarlo comunque.') })
    }

    if ($d.Points.Count -eq 0) {
        if ($eff -eq 1 -and $d.Support.Level -ne 'none') {
            $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = 'La funzione risulta attiva ma non esiste alcun punto di ripristino.' })
        }
    } else {
        $newest = $d.Points[0]
        if ($newest.Age -and $newest.Age.TotalMinutes -gt ($intervalMin + 180)) {
            $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = ('L''ultimo punto ha ' + (Fmt-Age $newest.Age) + ', più dell''intervallo configurato (' + (Fmt-Minutes $intervalMin) + '). Windows crea il punto solo quando il PC è inattivo.') })
        }
        if ($newest.InVss -eq $false) {
            $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = "L'ultimo punto del registro non risulta tra le copie shadow VSS attive: potrebbe essere già stato rimosso." })
        }
    }

    if ($d.Disk -and $d.Disk.Free -le $FreeWarnBytes) {
        $issues.Add([pscustomobject]@{ Sev = 'bad'; Text = ('Spazio libero su ' + $d.Disk.Letter + ' ' + ('{0:N1} GB' -f ($d.Disk.Free / 1GB)) + ' (soglia 20 GB). Sotto questa soglia Windows elimina i punti di ripristino.') })
    }

    if ($eff -eq 1 -and $d.Idle -and $d.Idle.Blocked) {
        $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = 'Nessuna attività legata all''inattività è partita da questo avvio, benché il PC sia acceso da oltre 2 ore: il rilevamento di inattività potrebbe essere bloccato (vedi "Controlla inattività" e powercfg /requests).' })
    }

    if ($d.Support.Level -ne 'none' -and -not $d.WinRE) {
        $issues.Add([pscustomobject]@{ Sev = 'warn'; Text = 'WinRE non risulta presente: i punti non sarebbero ripristinabili. Esegui "reagentc /enable" come amministratore.' })
    }

    foreach ($s in $d.Vss) {
        if ($s.Start -eq 'Disabled') {
            $label = if ($s.Name -eq 'vss') { 'Copia shadow del volume (vss)' } else { 'Copie shadow (swprv)' }
            $issues.Add([pscustomobject]@{ Sev = 'bad'; Text = ("Il servizio $label è disabilitato: gli snapshot non possono essere creati.") })
        }
    }

    $level = 'ok'
    if (@($issues | Where-Object { $_.Sev -eq 'bad' }).Count -gt 0) { $level = 'bad' }
    elseif (@($issues | Where-Object { $_.Sev -eq 'warn' }).Count -gt 0) { $level = 'warn' }

    $sorted = @($issues | Sort-Object @{ Expression = { if ($_.Sev -eq 'bad') { 0 } else { 1 } } })
    $texts = @($sorted | ForEach-Object { $_.Text })
    if ($level -eq 'ok') {
        $detail = 'Funzione presente, attività regolare e ultimo punto recente. Nessun intervento necessario.'
    } else {
        $detail = (@($texts | ForEach-Object { '• ' + $_ }) -join "`n")
    }
    $title = switch ($level) { 'ok' { 'Tutto regolare' } 'warn' { 'Da controllare' } 'bad' { 'Problema rilevato' } default { 'Stato' } }
    return [pscustomobject]@{ Level = $level; Title = $title; Detail = $detail; Issues = $texts }
}

# ------------------------------------------------------------------ text out --

function Get-StateRows($d) {
    $rows = New-Object 'System.Collections.Generic.List[object]'

    $bTxt = [string]$d.Os.Build
    if ($d.Os.UBR) { $bTxt += '.' + $d.Os.UBR }
    $osName = (@($d.Os.Name, $d.Os.Display) | Where-Object { $_ }) -join ' '
    $rows.Add([pscustomobject]@{ Label = 'Windows'; Value = ($osName + ' · build ' + $bTxt + ' · ' + $d.Os.Arch); Tone = '' })

    if ($d.Support.Level -eq 'ok') {
        $supTxt = 'presente — componente ' + $d.Support.Version
        $supTone = 'ok'
    } elseif ($d.Support.Level -eq 'partial') {
        $miss = @()
        if (-not $d.Support.Com) { $miss += 'componente snapshot' }
        if (-not $d.Task) { $miss += 'attività PITRTask' }
        $supTxt = 'installazione incompleta — manca: ' + ($miss -join ', ')
        $supTone = 'bad'
    } else {
        $supTxt = 'NON presente in questo Windows (arriva con gli aggiornamenti cumulativi)'
        $supTone = 'bad'
    }
    $rows.Add([pscustomobject]@{ Label = 'Funzione PITR'; Value = $supTxt; Tone = $supTone })

    if ($d.Settings.Active) {
        $on = [int]$d.Settings.Active.Value -eq 1
        $actTxt = ($(if ($on) { 'ATTIVO' } else { 'SPENTO' })) + ' — ' + (Fmt-Level $d.Settings.Active.Level)
        $actTone = if ($on) { 'ok' } else { 'bad' }
    } else {
        $on = [int]$d.EffActive.Value -eq 1
        $actTxt = 'non impostato — predefinito ' + $(if ($on) { 'ATTIVO' } else { 'SPENTO' }) + ' (' + $d.DefaultActive.Reason + ')'
        $actTone = if ($on) { 'ok' } else { 'warn' }
    }
    $rows.Add([pscustomobject]@{ Label = 'Stato effettivo'; Value = $actTxt; Tone = $actTone })

    if ($d.Settings.Interval) {
        $rows.Add([pscustomobject]@{ Label = 'Intervallo'; Value = ((Fmt-Interval ([int]$d.Settings.Interval.Value)) + ' — ' + (Fmt-Level $d.Settings.Interval.Level)); Tone = '' })
    } else {
        $rows.Add([pscustomobject]@{ Label = 'Intervallo'; Value = '1440 min (24 ore) — predefinito'; Tone = '' })
    }

    if ($d.Settings.Retention) {
        $rows.Add([pscustomobject]@{ Label = 'Conservazione'; Value = ((Fmt-Interval ([int]$d.Settings.Retention.Value)) + ' — ' + (Fmt-Level $d.Settings.Retention.Level)); Tone = '' })
    } else {
        $rows.Add([pscustomobject]@{ Label = 'Conservazione'; Value = '4320 min (72 ore = 3 giorni) — predefinito'; Tone = '' })
    }

    if ($d.Settings.MaxSize) {
        $mb = [int]$d.Settings.MaxSize.Value
        $rows.Add([pscustomobject]@{ Label = 'Spazio massimo'; Value = (('{0:N1} GB ({1} MB) — ' -f ($mb / 1024), $mb) + (Fmt-Level $d.Settings.MaxSize.Level)); Tone = '' })
    } else {
        $maxTxt = 'predefinito: 2% del disco, fra 2 e 50 GB'
        if ($d.Disk) {
            $pct = [math]::Min(50.0, [math]::Max(2.0, 0.02 * ($d.Disk.Size / 1GB)))
            $maxTxt += (' (circa {0:N1} GB su questo disco)' -f $pct)
        }
        $rows.Add([pscustomobject]@{ Label = 'Spazio massimo'; Value = $maxTxt; Tone = '' })
    }

    if ($d.Settings.MaxCount) {
        $rows.Add([pscustomobject]@{ Label = 'Numero massimo'; Value = ([string]$d.Settings.MaxCount.Value + ' — ' + (Fmt-Level $d.Settings.MaxCount.Level)); Tone = '' })
    } else {
        $rows.Add([pscustomobject]@{ Label = 'Numero massimo'; Value = 'non impostato'; Tone = '' })
    }

    if ($d.RawValues.Count -eq 0) {
        $rawTxt = 'nessun valore impostato (tutto ai predefiniti)'
    } else {
        $parts = @()
        foreach ($lv in @('GPO','CSP','UX')) {
            $names = @($d.RawValues | Where-Object { $_.Level -eq $lv } | ForEach-Object { $_.Name } | Sort-Object)
            $parts += ('{0}: {1}' -f $lv, $(if ($names.Count) { $names -join ', ' } else { '—' }))
        }
        $rawTxt = $parts -join '   ·   '
    }
    $rows.Add([pscustomobject]@{ Label = 'Livelli nel registro'; Value = $rawTxt; Tone = '' })

    if ($d.Task) {
        $stateTxt = Fmt-TaskState ([string]$d.Task.Task.State)
        $lastTxt = 'mai eseguita'
        $resTxt = '—'
        if ($d.Task.Info) {
            if ($d.Task.Info.LastRunTime -and $d.Task.Info.LastRunTime.Year -gt 2000) { $lastTxt = $d.Task.Info.LastRunTime.ToString('G') }
            $resTxt = Fmt-TaskResult $d.Task.Info.LastTaskResult
        }
        $taskTone = ''
        if ($d.Task.Task.State -eq 'Disabled') { $taskTone = 'warn' }
        elseif ($d.Task.Info -and $d.Task.Info.LastRunTime -and $d.Task.Info.LastRunTime.Year -gt 2000) {
            $u = [uint32]([int64]$d.Task.Info.LastTaskResult -band 0xFFFFFFFF)
            if ($u -ne 0 -and $u -ne 267009) { $taskTone = 'warn' }
        }
        $rows.Add([pscustomobject]@{ Label = 'Attività PITRTask'; Value = ($stateTxt + ' — ultima: ' + $lastTxt + ' · risultato ' + $resTxt); Tone = $taskTone })
        $nextTxt = 'non pianificata (viene ricalcolata dopo ogni esecuzione)'
        if ($d.Task.Info -and $d.Task.Info.NextRunTime -and $d.Task.Info.NextRunTime.Year -gt 2000) { $nextTxt = $d.Task.Info.NextRunTime.ToString('G') }
        $rows.Add([pscustomobject]@{ Label = 'Prossima esecuzione'; Value = $nextTxt; Tone = '' })
    } else {
        $rows.Add([pscustomobject]@{ Label = 'Attività PITRTask'; Value = 'NON trovata'; Tone = 'bad' })
        $rows.Add([pscustomobject]@{ Label = 'Prossima esecuzione'; Value = '—'; Tone = '' })
    }

    $ptsTone = ''
    $ptsTxt = 'nessuno'
    if ($d.Points.Count -gt 0) {
        $newest = $d.Points[0]
        $ageTxt = if ($newest.Age) { Fmt-Age $newest.Age } else { 'età sconosciuta' }
        $ptsTxt = ([string]$d.Points.Count + ' — il più recente: ' + $ageTxt + ' fa')
        if ($newest.Age -and $newest.Age.TotalMinutes -gt (($(if ($d.Settings.Interval) { [int]$d.Settings.Interval.Value } else { 1440 })) + 180)) { $ptsTone = 'warn' }
    } elseif ([int]$d.EffActive.Value -eq 1) {
        $ptsTone = 'warn'
    }
    $rows.Add([pscustomobject]@{ Label = 'Punti di ripristino'; Value = $ptsTxt; Tone = $ptsTone })

    if ($d.Disk) {
        $freeTone = ''
        $freeTxt = ('{0} {1:N1} GB liberi su {2:N1} GB' -f $d.Disk.Letter, ($d.Disk.Free / 1GB), ($d.Disk.Size / 1GB))
        if ($d.Disk.Free -le $FreeWarnBytes) { $freeTone = 'bad'; $freeTxt += ' — SOTTO LA SOGLIA DI 20 GB' }
        $rows.Add([pscustomobject]@{ Label = 'Spazio libero'; Value = $freeTxt; Tone = $freeTone })
        $volTxt = ('{0:N1} GB' -f ($d.Disk.Size / 1GB))
        if ($d.Disk.Size -lt $MinOsVolumeBytes) { $volTxt += ' — sotto i 200 GB: attivazione predefinita disattivata' }
        else { $volTxt += ' — soglia predefinita di 200 GB rispettata' }
        $rows.Add([pscustomobject]@{ Label = 'Volume di sistema'; Value = $volTxt; Tone = '' })
    }

    $rows.Add([pscustomobject]@{ Label = 'Dominio / MDM'; Value = ('dominio: ' + (Fmt-Bool $d.Domain) + ' · MDM: ' + $(if ($d.Mdm) { 'rilevato' } else { 'non rilevato' })); Tone = '' })

    if ($d.WinRE) {
        $rows.Add([pscustomobject]@{ Label = 'WinRE'; Value = 'presente (il ripristino avviene solo da WinRE)'; Tone = '' })
    } else {
        $rows.Add([pscustomobject]@{ Label = 'WinRE'; Value = 'ASSENTE — i punti non sarebbero ripristinabili'; Tone = 'warn' })
    }

    $svcParts = @()
    $svcTone = ''
    foreach ($s in $d.Vss) {
        $svcParts += ('{0}: {1}, {2}' -f $s.Name, (Fmt-SvcStart $s.Start), (Fmt-SvcStatus $s.Status))
        if ($s.Start -eq 'Disabled') { $svcTone = 'bad' }
    }
    $rows.Add([pscustomobject]@{ Label = 'Servizi VSS'; Value = $(if ($svcParts.Count) { $svcParts -join ' · ' } else { 'non trovati' }); Tone = $svcTone })

    return $rows
}

function Get-TaskLines($d) {
    $L = @()
    if (-not $d.Task) {
        $L += ($TaskPath + $TaskName + ': attività NON trovata.')
        $L += 'Senza questa attività Windows non crea alcun punto. Serve la riparazione della funzione (sfc /scannow) o un aggiornamento.'
        return $L
    }
    $t = $d.Task.Task
    $info = $d.Task.Info
    $s = $t.Settings
    $author = [string]$t.Author
    $runLevel = '—'
    if ($t.Principal -and $t.Principal.RunLevel) { $runLevel = Fmt-RunLevel ([string]$t.Principal.RunLevel) }
    $L += ('Percorso: ' + $TaskPath + $TaskName)
    $L += ('Stato: ' + (Fmt-TaskState ([string]$t.State)))
    $L += ('Autore: ' + $(if ($author) { $author } else { '—' }) + ' · Esegui come: ' + $runLevel)
    $idle = $s.IdleSettings
    if ($idle) {
        $L += ('Solo se inattivo: ' + (Fmt-Bool $s.RunOnlyIfIdle) + ' · Attesa inattività: ' + (Fmt-Iso ([string]$idle.IdleDuration)) + ' · Timeout attesa: ' + (Fmt-Iso ([string]$idle.WaitTimeout)))
    }
    $L += ('Avvio quando disponibile: ' + (Fmt-Bool $s.StartWhenAvailable) + ' · Non avviare a batteria: ' + (Fmt-Bool $s.DisallowStartIfOnBatteries))
    $L += ('Limite di esecuzione: ' + (Fmt-Iso ([string]$s.ExecutionTimeLimit)) + ' · Istanze multiple: ' + [string]$s.MultipleInstances)
    $trigTxt = @()
    foreach ($tr in $d.Task.Triggers) {
        $n = Fmt-TriggerType $tr.Type
        if ($tr.Delay) { $n += ' (ritardo ' + (Fmt-Iso $tr.Delay) + ')' }
        $trigTxt += $n
    }
    $L += ('Trigger: ' + $(if ($trigTxt.Count) { $trigTxt -join '; ' } else { 'nessuno' }))
    if ($d.Task.Actions.Count) { $L += ('Azione: COM handler ' + ($d.Task.Actions -join ', ')) }
    if ($info) {
        $lastTxt = 'mai eseguita'
        if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $lastTxt = $info.LastRunTime.ToString('G') }
        $L += ('Ultima esecuzione: ' + $lastTxt + ' · risultato: ' + (Fmt-TaskResult $info.LastTaskResult))
        $L += ('Esecuzioni perse: ' + [int]$info.NumberOfMissedRuns)
        $nextTxt = 'non pianificata (viene ricalcolata dopo ogni esecuzione)'
        if ($info.NextRunTime -and $info.NextRunTime.Year -gt 2000) { $nextTxt = $info.NextRunTime.ToString('G') }
        $L += ('Prossima esecuzione: ' + $nextTxt)
    }
    return $L
}

function Get-IdleLines($d) {
    $L = @()
    $i = $d.Idle
    if (-not $i) { return @('Dati di inattività non disponibili.') }
    if ($i.Boot) {
        $L += ('Tempo di attività del PC: {0} h {1} min (avvio: {2})' -f [int]$i.Uptime.TotalHours, $i.Uptime.Minutes, $i.Boot.ToString('G'))
    } else {
        $L += 'Dati di avvio non disponibili.'
    }
    $L += ('Attività pianificate legate all''inattività (esclusa PITR): ' + $i.Total)
    $L += ('Eseguite da questo avvio: ' + $i.RanSinceBoot)
    $L += ''
    if ($i.Blocked) {
        $L += 'POSSIBILE BLOCCO: nessuna attività legata all''inattività è partita da questo avvio,'
        $L += 'sebbene il PC sia acceso da oltre 2 ore. Qualcosa tiene il sistema occupato.'
    } elseif ($i.Total -gt 0) {
        $L += "Valutazione: nessun blocco evidente dell'inattività."
    } else {
        $L += 'Valutazione: nessuna attività di confronto trovata.'
    }
    $L += ''
    $L += "Nota: Windows crea il punto solo con PC acceso e inattivo; non sveglia il PC e non richiede l'alimentazione a rete."
    $L += ''
    $L += 'Richieste di alimentazione attive (powercfg /requests):'
    foreach ($line in ($d.Power -split "`r?`n")) { $L += $line }
    return $L
}

function Build-ReportText($d) {
    $L = @()
    $L += 'RIPRISTINO TEMPORIZZATO (PITR) — REPORT'
    $L += ('Data: ' + (Get-Date).ToString('G'))
    $L += ('Computer: ' + $env:COMPUTERNAME)
    $L += ''
    $L += ('VERDETTO: ' + $d.Verdict.Title)
    foreach ($t in $d.Verdict.Issues) { $L += ('  - ' + $t) }
    $L += ''
    $L += 'STATO'
    foreach ($r in @(Get-StateRows $d)) { $L += ('  ' + $r.Label + ': ' + $r.Value) }
    $L += ''
    $L += ('PUNTI DI RIPRISTINO (' + $d.Points.Count + ')')
    if ($d.Points.Count -eq 0) {
        $L += '  nessun punto'
    } else {
        foreach ($p in $d.Points) {
            $when = if ($p.When) { $p.When.ToString('G') } else { 'data sconosciuta' }
            $age = if ($p.Age) { (Fmt-Age $p.Age) + ' fa' } else { 'età sconosciuta' }
            $id = if ($p.Id) { $p.Id } else { '—' }
            $inv = if ($null -eq $p.InVss) { '?' } elseif ($p.InVss) { 'sì' } else { 'no' }
            $L += ('  ' + $when + '  ·  ' + $age + '  ·  ' + $id + '  ·  in VSS: ' + $inv)
        }
    }
    $L += ''
    $L += 'ATTIVITÀ PITRTask'
    foreach ($line in @(Get-TaskLines $d)) { $L += ('  ' + $line) }
    $L += ''
    $L += 'INATTIVITÀ'
    foreach ($line in @(Get-IdleLines $d)) { $L += ('  ' + $line) }
    $L += ''
    $L += 'VSS'
    foreach ($s in $d.Vss) { $L += ('  ' + $s.Name + ': ' + $s.Status + ' / avvio ' + $s.Start) }
    if ($d.VssAdmin) {
        $L += ''
        $L += 'vssadmin list shadowstorage'
        foreach ($line in ($d.VssAdmin -split "`r?`n")) { $L += ('  ' + $line) }
    }
    $L += ''
    $L += 'Nota: i valori sotto ...\Setup\Recovery\PITR non sono documentati (ricavati da PITR.dll).'
    $L += 'Questo strumento non elimina mai punti di ripristino.'
    return ($L -join "`r`n")
}

# ---------------------------------------------------------------------- XAML --

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="pitr-manager — Ripristino temporizzato"
        Width="1040" Height="840" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#F3F4F6"
        FontFamily="Segoe UI" FontSize="13" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Padding" Value="13,6"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="MinWidth" Value="104"/>
      <Setter Property="Background" Value="#FFFFFF"/>
      <Setter Property="BorderBrush" Value="#C9CDD3"/>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="#2C7A4B"/>
      <Setter Property="BorderBrush" Value="#2C7A4B"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Chrome" Background="{TemplateBinding Background}" CornerRadius="3" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Chrome" Property="Background" Value="#35935A"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Chrome" Property="Background" Value="#215C39"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Chrome" Property="Background" Value="#A9C4B4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <DockPanel LastChildFill="True">
    <Border DockPanel.Dock="Top" Background="White" BorderBrush="#DDD" BorderThickness="0,0,0,1" Padding="16,12">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" VerticalAlignment="Center">
          <TextBlock Text="Windows 11 · funzione PITR" FontSize="11" Foreground="#7A7F87" HorizontalAlignment="Right"/>
          <TextBlock x:Name="TxtAdmin" Text="" FontSize="11" Foreground="#2C7A4B" HorizontalAlignment="Right"/>
        </StackPanel>
        <StackPanel>
          <TextBlock Text="Ripristino temporizzato (PITR)" FontSize="20" FontWeight="SemiBold"/>
          <TextBlock Text="pitr-manager · diagnostica e controllo del Point-in-time restore di Windows 11" FontSize="12.5" Foreground="#5A6068" Margin="0,2,0,0"/>
        </StackPanel>
      </DockPanel>
    </Border>
    <Border x:Name="Banner" DockPanel.Dock="Top" Margin="16,12,16,0" Padding="14,10" CornerRadius="4" Background="#6B7280">
      <StackPanel>
        <TextBlock x:Name="TxtVerdict" Text="Lettura in corso…" FontSize="15" FontWeight="SemiBold" Foreground="White"/>
        <TextBlock x:Name="TxtVerdictDetail" Text="" FontSize="12" Foreground="#F3F4F6" TextWrapping="Wrap" Margin="0,3,0,0"/>
      </StackPanel>
    </Border>
    <Border DockPanel.Dock="Bottom" Background="White" BorderBrush="#DDD" BorderThickness="0,1,0,0" Padding="12,8">
      <WrapPanel>
        <Button x:Name="BtnRefresh" Content="Aggiorna" Style="{StaticResource Btn}" ToolTip="Rilegge tutto lo stato dal sistema."/>
        <Button x:Name="BtnEnable" Content="Abilita" Style="{StaticResource Btn}" ToolTip="Scrive Active_UX = 1 e riabilita l'attività se disabilitata."/>
        <Button x:Name="BtnDisable" Content="Disabilita" Style="{StaticResource Btn}" ToolTip="Scrive Active_UX = 0. I punti esistenti non vengono eliminati."/>
        <Button x:Name="BtnNow" Content="Crea punto ORA" Style="{StaticResource Primary}" ToolTip="Esegue PITRTask ignorando l'inattività per una sola esecuzione."/>
        <Button x:Name="BtnStart" Content="Avvia attività" Style="{StaticResource Btn}" ToolTip="Avvia PITRTask così com'è: se il PC non è inattivo resta in attesa."/>
        <Button x:Name="BtnIdle" Content="Controlla inattività" Style="{StaticResource Btn}" ToolTip="Rilegge inattività e richieste di alimentazione."/>
        <Button x:Name="BtnSettings" Content="Apri Impostazioni" Style="{StaticResource Btn}" ToolTip="Apre Impostazioni > Sistema > Ripristino."/>
        <Button x:Name="BtnCopy" Content="Copia report" Style="{StaticResource Btn}" ToolTip="Copia negli appunti il report completo."/>
      </WrapPanel>
    </Border>
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="16,12,16,10">
      <StackPanel>
        <GroupBox Header="Stato" Margin="0,0,0,10" Padding="8" Background="White">
          <Grid x:Name="GridState" Margin="6,4,6,6">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="215"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
          </Grid>
        </GroupBox>
        <GroupBox Header="Punti di ripristino" Margin="0,0,0,10" Padding="8" Background="White">
          <StackPanel>
            <TextBlock x:Name="TxtPointsInfo" TextWrapping="Wrap" Foreground="#5A6068"/>
            <ListView x:Name="LstPoints" Height="178" Margin="0,8,0,0" BorderBrush="#DDD">
              <ListView.View>
                <GridView>
                  <GridViewColumn Header="Data e ora" Width="175" DisplayMemberBinding="{Binding WhenText}"/>
                  <GridViewColumn Header="Età" Width="90" DisplayMemberBinding="{Binding AgeText}"/>
                  <GridViewColumn Header="ID" Width="330" DisplayMemberBinding="{Binding Id}"/>
                  <GridViewColumn Header="Build" Width="140" DisplayMemberBinding="{Binding BuildText}"/>
                  <GridViewColumn Header="In VSS" Width="80" DisplayMemberBinding="{Binding InVssText}"/>
                </GridView>
              </ListView.View>
            </ListView>
          </StackPanel>
        </GroupBox>
        <GroupBox Header="Attività pianificata PITRTask" Margin="0,0,0,10" Padding="8" Background="White">
          <TextBox x:Name="TxtTask" IsReadOnly="True" BorderThickness="0" Background="Transparent"
                   FontFamily="Consolas" FontSize="12" TextWrapping="Wrap" Height="172"
                   VerticalScrollBarVisibility="Auto"/>
        </GroupBox>
        <GroupBox Header="Inattività e risparmio energetico" Margin="0,0,0,10" Padding="8" Background="White">
          <TextBox x:Name="TxtIdle" IsReadOnly="True" BorderThickness="0" Background="Transparent"
                   FontFamily="Consolas" FontSize="12" TextWrapping="Wrap" Height="168"
                   VerticalScrollBarVisibility="Auto"/>
        </GroupBox>
        <GroupBox Header="Registro operazioni" Margin="0,0,0,0" Padding="8" Background="White">
          <TextBox x:Name="TxtLog" IsReadOnly="True" BorderThickness="0" Background="Transparent"
                   FontFamily="Consolas" FontSize="11" Height="96"
                   VerticalScrollBarVisibility="Auto"/>
        </GroupBox>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@

# -------------------------------------------------------------------- report --

if ($Report) {
    try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding -ArgumentList $false } catch { }
    $d = Get-Diag
    Write-Output (Build-ReportText $d)
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

if ($CheckUI) {
    $win = [System.Windows.Markup.XamlReader]::Parse($xaml)
    Write-Output ('XAML OK — ' + $win.Title)
    exit 0
}

if (-not (Test-Admin)) {
    try {
        $exe = Join-Path $PSHOME 'powershell.exe'
        $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden','-File', ('"' + $PSCommandPath + '"'))
        Start-Process -FilePath $exe -Verb RunAs -ArgumentList $argList | Out-Null
        exit 0
    } catch {
        [System.Windows.MessageBox]::Show("Elevazione annullata o non riuscita.`n`nIl programma deve essere eseguito come amministratore per leggere VSS e modificare le impostazioni.", 'Ripristino temporizzato', 'OK', 'Warning') | Out-Null
        exit 1
    }
}

# ----------------------------------------------------------------------- GUI --

try {
    $w = [System.Windows.Markup.XamlReader]::Parse($xaml)

    $ui = @{}
    foreach ($n in @('Banner','TxtVerdict','TxtVerdictDetail','GridState','TxtPointsInfo','LstPoints','TxtTask','TxtIdle','TxtLog','TxtAdmin',
                     'BtnRefresh','BtnEnable','BtnDisable','BtnNow','BtnStart','BtnIdle','BtnSettings','BtnCopy')) {
        $ui[$n] = $w.FindName($n)
    }
    $script:LastDiag = $null
    $script:FirstShown = $false

    function New-Brush([string]$hex) {
        $c = [System.Windows.Media.ColorConverter]::ConvertFromString($hex)
        return [System.Windows.Media.SolidColorBrush]::new($c)
    }

    function Pump {
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
    }

    function Log([string]$msg) {
        $line = '[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $msg
        $ui.TxtLog.AppendText($line + "`r`n")
        $ui.TxtLog.ScrollToEnd()
    }

    function Show-Msg([string]$text, [string]$title, [string]$icon) {
        [System.Windows.MessageBox]::Show($w, $text, $title, 'OK', $icon) | Out-Null
    }

    function Render-State($d) {
        $grid = $ui.GridState
        $grid.RowDefinitions.Clear()
        $grid.Children.Clear()
        $rows = @(Get-StateRows $d)
        $i = 0
        foreach ($row in $rows) {
            $rd = New-Object System.Windows.Controls.RowDefinition
            $rd.Height = [System.Windows.GridLength]::Auto
            $grid.RowDefinitions.Add($rd)
            $lbl = New-Object System.Windows.Controls.TextBlock
            $lbl.Text = $row.Label
            $lbl.Foreground = New-Brush '#5A6068'
            $lbl.FontWeight = [System.Windows.FontWeights]::SemiBold
            $lbl.Margin = [System.Windows.Thickness]::new(0,3,8,3)
            [System.Windows.Controls.Grid]::SetColumn($lbl, 0)
            [System.Windows.Controls.Grid]::SetRow($lbl, $i)
            $val = New-Object System.Windows.Controls.TextBlock
            $val.Text = $row.Value
            $val.TextWrapping = 'Wrap'
            $val.Foreground = New-Brush (Get-ToneHex $row.Tone)
            $val.Margin = [System.Windows.Thickness]::new(0,3,0,3)
            [System.Windows.Controls.Grid]::SetColumn($val, 1)
            [System.Windows.Controls.Grid]::SetRow($val, $i)
            [void]$grid.Children.Add($lbl)
            [void]$grid.Children.Add($val)
            $i++
        }
    }

    function Render-Points($d) {
        $items = @()
        foreach ($p in $d.Points) {
            $whenTxt = if ($p.When) { $p.When.ToString('G') } else { '—' }
            $ageTxt = if ($p.Age) { Fmt-Age $p.Age } else { '—' }
            $bTxt = '—'
            if ($p.Build) { if ($p.Revision) { $bTxt = "$($p.Build).$($p.Revision)" } else { $bTxt = $p.Build } }
            $inV = if ($null -eq $p.InVss) { '?' } elseif ($p.InVss) { 'sì' } else { 'no' }
            $items += [pscustomobject]@{ WhenText = $whenTxt; AgeText = $ageTxt; Id = $p.Id; BuildText = $bTxt; InVssText = $inV }
        }
        $ui.LstPoints.ItemsSource = $items
        if ($d.Points.Count -eq 0) {
            $ui.TxtPointsInfo.Text = "Nessun punto di ripristino presente. Se la funzione è attiva, Windows ne crea uno quando il PC è inattivo (circa 30 minuti dopo l'avvio)."
        } else {
            $newest = $d.Points[0]
            $whenTxt = if ($newest.When) { $newest.When.ToString('G') } else { 'data sconosciuta' }
            $ageTxt = if ($newest.Age) { (Fmt-Age $newest.Age) + ' fa' } else { 'età sconosciuta' }
            $ui.TxtPointsInfo.Text = ('{0} punti, dal più recente al più vecchio. Ultimo: {1} ({2}).' -f $d.Points.Count, $whenTxt, $ageTxt)
        }
    }

    function Render-Verdict($d) {
        $v = $d.Verdict
        $hex = switch ($v.Level) { 'ok' { '#2C7A4B' } 'warn' { '#B7791F' } 'bad' { '#B02A2A' } default { '#6B7280' } }
        $ui.Banner.Background = New-Brush $hex
        $ui.TxtVerdict.Text = $v.Title
        $ui.TxtVerdictDetail.Text = $v.Detail
    }

    function Render-All($d) {
        Render-State $d
        Render-Points $d
        $ui.TxtTask.Text = (@(Get-TaskLines $d) -join "`r`n")
        $ui.TxtIdle.Text = (@(Get-IdleLines $d) -join "`r`n")
        Render-Verdict $d
        $canWrite = $d.Support.Level -ne 'none'
        $ui.BtnEnable.IsEnabled = $canWrite
        $ui.BtnDisable.IsEnabled = $canWrite
        $ui.BtnNow.IsEnabled = ($canWrite -and $null -ne $d.Task)
        $ui.BtnStart.IsEnabled = ($null -ne $d.Task)
    }

    function Update-View {
        $ui.BtnRefresh.IsEnabled = $false
        $w.Cursor = [System.Windows.Input.Cursors]::Wait
        try {
            $d = Get-Diag
            $script:LastDiag = $d
            Render-All $d
        } catch {
            Log ('Errore durante la lettura: ' + $_.Exception.Message)
        } finally {
            $w.Cursor = [System.Windows.Input.Cursors]::Arrow
            $ui.BtnRefresh.IsEnabled = $true
        }
    }

    $ui.TxtAdmin.Text = 'Eseguito come amministratore'

    $ui.BtnRefresh.Add_Click({
        Log 'Aggiornamento dello stato…'
        Update-View
    })

    $ui.BtnEnable.Add_Click({
        try {
            Set-PitrVal 'Active' 1
            $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($t -and $t.State -eq 'Disabled') {
                Enable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName | Out-Null
                Log 'Attività PITRTask riabilitata.'
            }
            Log 'Abilitazione scritta: Active_UX = 1.'
            Update-View
            $eff = Get-PitrVal 'Active'
            if ($eff -and $eff.Level -ne 'UX') {
                Log ('Attenzione: ha effetto il livello ' + $eff.Level + ' (Active=' + $eff.Value + '), non UX.')
                Show-Msg ("Il valore è stato scritto, ma ha effetto il livello {0} (Active={1}): la modifica non avrà effetto finché quel criterio resta attivo." -f $eff.Level, $eff.Value) 'Precedenza di criterio' 'Warning'
            }
        } catch {
            Log ('Errore abilitazione: ' + $_.Exception.Message)
            Show-Msg $_.Exception.Message 'Abilita' 'Error'
        }
    })

    $ui.BtnDisable.Add_Click({
        try {
            Set-PitrVal 'Active' 0
            Log 'Disabilitazione scritta: Active_UX = 0. I punti esistenti non vengono eliminati.'
            Update-View
            $eff = Get-PitrVal 'Active'
            if ($eff -and $eff.Level -ne 'UX' -and $eff.Value -eq 1) {
                Show-Msg ("Il valore è stato scritto, ma ha effetto il livello {0} (Active=1): la funzione resta attiva." -f $eff.Level) 'Precedenza di criterio' 'Warning'
            }
        } catch {
            Log ('Errore disabilitazione: ' + $_.Exception.Message)
            Show-Msg $_.Exception.Message 'Disabilita' 'Error'
        }
    })

    $ui.BtnNow.Add_Click({
        $ui.BtnNow.IsEnabled = $false
        try {
            $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
            if (-not $t) { throw 'Attività PITRTask non trovata.' }
            if ($t.State -eq 'Disabled') { throw "PITRTask è disabilitata: premi prima Abilita." }
            $before = @(Get-Points).Count
            $orig = [bool]$t.Settings.RunOnlyIfIdle
            $start = Get-Date
            $w.Cursor = [System.Windows.Input.Cursors]::Wait
            Log "Creazione del punto: inattività ignorata per una sola esecuzione…"
            try {
                $t.Settings.RunOnlyIfIdle = $false
                Set-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Settings $t.Settings | Out-Null
                Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName
                $deadline = $start.AddSeconds(180)
                do {
                    Start-Sleep -Milliseconds 800
                    Pump
                    $cur = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
                    $state = if ($cur) { [string]$cur.State } else { 'Unknown' }
                } while ($state -eq 'Running' -and (Get-Date) -lt $deadline)
                $deadline2 = (Get-Date).AddSeconds(20)
                while ((@(Get-Points).Count -le $before) -and (Get-Date) -lt $deadline2) {
                    Start-Sleep -Seconds 1
                    Pump
                }
            } finally {
                try {
                    $t2 = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
                    if ($t2) {
                        $t2.Settings.RunOnlyIfIdle = $orig
                        Set-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Settings $t2.Settings | Out-Null
                    }
                } catch {
                    Log ('Impossibile ripristinare RunOnlyIfIdle: ' + $_.Exception.Message)
                }
                $w.Cursor = [System.Windows.Input.Cursors]::Arrow
            }
            $after = @(Get-Points).Count
            $ti = Get-ScheduledTaskInfo -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
            $res = if ($ti) { Fmt-TaskResult $ti.LastTaskResult } else { 'sconosciuto' }
            $dur = [int]((Get-Date) - $start).TotalSeconds
            Log ("Attività terminata in $dur s · risultato $res · punti $before → $after.")
            Update-View
            if ($after -gt $before) {
                Show-Msg ("Nuovo punto creato. Punti totali: $after.") 'Crea punto ORA' 'Information'
            } else {
                Show-Msg ("L'attività è terminata (risultato $res) ma non è comparso un nuovo punto.`n`nControlla le sezioni Punti, Attività e Inattività, e lo spazio libero su disco.") 'Crea punto ORA' 'Warning'
            }
        } catch {
            Log ('Errore creazione punto: ' + $_.Exception.Message)
            Update-View
            Show-Msg $_.Exception.Message 'Crea punto ORA' 'Error'
        }
    })

    $ui.BtnStart.Add_Click({
        try {
            Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName
            Start-Sleep -Seconds 2
            Pump
            $cur = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
            $st = if ($cur) { Fmt-TaskState ([string]$cur.State) } else { 'sconosciuto' }
            Log ("Attività avviata senza modifiche. Stato: $st. Se il PC non è inattivo Windows la terrà in attesa.")
            Show-Msg ("Attività avviata così com'è (stato: $st).`n`nSe Windows non considera il PC inattivo, l'esecuzione resta in attesa: usa 'Crea punto ORA' per forzarla.") 'Avvia attività' 'Information'
        } catch {
            Log ('Errore avvio attività: ' + $_.Exception.Message)
            Show-Msg $_.Exception.Message 'Avvia attività' 'Error'
        }
        Update-View
    })

    $ui.BtnIdle.Add_Click({
        Log 'Controllo inattività e richieste di alimentazione…'
        Update-View
        $d = $script:LastDiag
        if ($d) {
            $i = $d.Idle
            if ($i -and $i.Blocked) {
                Show-Msg ("Possibile blocco dell'inattività: nessuna attività legata all'inattività è partita da questo avvio, benché il PC sia acceso da oltre 2 ore.`n`nApri il report o guarda 'Richieste di alimentazione' nella sezione Inattività.") 'Inattività' 'Warning'
            } else {
                Show-Msg ("Nessun blocco evidente dell'inattività.`n`nAttività legate all'inattività: " + $i.Total + "; eseguite da questo avvio: " + $i.RanSinceBoot + '.') 'Inattività' 'Information'
            }
        }
    })

    $ui.BtnSettings.Add_Click({
        try {
            Start-Process 'ms-settings:recovery' | Out-Null
            Log 'Aperte Impostazioni > Sistema > Ripristino.'
        } catch {
            Log ('Impossibile aprire Impostazioni: ' + $_.Exception.Message)
        }
    })

    $ui.BtnCopy.Add_Click({
        try {
            if (-not $script:LastDiag) { Update-View }
            [System.Windows.Clipboard]::SetText((Build-ReportText $script:LastDiag))
            Log 'Report completo copiato negli appunti.'
            Show-Msg 'Report completo copiato negli appunti.' 'Copia report' 'Information'
        } catch {
            Log ('Copia non riuscita: ' + $_.Exception.Message)
            Show-Msg $_.Exception.Message 'Copia report' 'Error'
        }
    })

    $w.Add_KeyDown({ if ($_.Key -eq 'F5') { Update-View } })
    $w.Add_ContentRendered({
        if (-not $script:FirstShown) {
            $script:FirstShown = $true
            Log 'Programma avviato. Lettura dello stato…'
            Update-View
        }
    })

    [void]$w.ShowDialog()
} catch {
    try {
        [System.Windows.MessageBox]::Show(("Errore di avvio:`n`n" + $_.Exception.Message), 'Ripristino temporizzato', 'OK', 'Error') | Out-Null
    } catch { }
    exit 1
}
