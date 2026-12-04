# WinNotifyMirror.ps1
# Replica al movil (via bot de Telegram) cualquier notificacion que aparezca
# en el Centro de notificaciones de Windows.
#
# Uso normal:  wscript Start-Hidden.vbs   (o la tarea programada)
# Depuracion:  powershell -File WinNotifyMirror.ps1 -Console -DryRun

[CmdletBinding()]
param(
    [switch]$Console,   # escribe en consola en vez de mostrar icono de bandeja
    [switch]$DryRun     # no envia a Telegram, solo registra lo que haria
)

$ErrorActionPreference = 'Stop'
$script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $script:Root 'Common.ps1')

$script:ConsoleOutput = [bool]$Console
$script:Listener      = $null
$script:Token         = ''
$script:Config        = $null
$script:Paused        = $false
$script:SentCount     = 0
$script:Seen          = @{}
$script:Pending       = New-Object System.Collections.Queue
$script:Retry         = New-Object System.Collections.Stack
$script:LastSend      = [DateTime]::MinValue
$script:NextRetryAt   = [DateTime]::MinValue
$script:SentGuard     = New-Object System.Collections.ArrayList
$script:IgnoreRules   = @()
$script:IgnoreStamp   = [DateTime]::MinValue
$script:LastIgnoreCheck = [DateTime]::MinValue
$script:StopRequested = $false

# --------------------------------------------------------------------------
# Instancia unica
# --------------------------------------------------------------------------
try {
    $script:Mutex = New-Object System.Threading.Mutex($false, 'Local\WinNotifyMirror')
    if (-not $script:Mutex.WaitOne(0)) {
        Write-MirrorLog 'WARN' 'Ya hay otra instancia de WinNotifyMirror en ejecucion.'
        exit 0
    }
} catch [System.Threading.AbandonedMutexException] {
    # La instancia anterior murio sin liberar el mutex; seguimos.
}

# --------------------------------------------------------------------------
# WinRT: listener de notificaciones
# --------------------------------------------------------------------------
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$script:AsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
        $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    })[0]

function Await {
    param($Operation, [Type]$ResultType)
    $task = $script:AsTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    [void]$task.Wait(15000)
    if ($task.IsFaulted) { throw $task.Exception.GetBaseException() }
    return $task.Result
}

function Initialize-Watcher {
    [void][Windows.UI.Notifications.Management.UserNotificationListener, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.UI.Notifications.NotificationKinds, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.UI.Notifications.KnownNotificationBindings, Windows.UI.Notifications, ContentType = WindowsRuntime]

    $script:Listener = [Windows.UI.Notifications.Management.UserNotificationListener]::Current
    if ($null -eq $script:Listener) {
        Write-MirrorLog 'ERROR' 'No se pudo obtener UserNotificationListener.'
        return $false
    }

    $status = Await $script:Listener.RequestAccessAsync() ([Windows.UI.Notifications.Management.UserNotificationListenerAccessStatus])
    if ([string]$status -ne 'Allowed') {
        Write-MirrorLog 'ERROR' "Permiso de notificaciones denegado: $status"
        return $false
    }
    Write-MirrorLog 'INFO' 'Permiso de notificaciones: Allowed'
    return $true
}

# --------------------------------------------------------------------------
# Lectura de notificaciones
# --------------------------------------------------------------------------
function ConvertTo-NotificationData {
    param($Notification)

    $appId = ''
    try { $appId = [string]$Notification.AppInfo.AppUserModelId } catch { }

    $app = ''
    try { $app = [string]$Notification.AppInfo.DisplayInfo.DisplayName } catch { }
    if ([string]::IsNullOrWhiteSpace($app)) { $app = $appId }
    if ([string]::IsNullOrWhiteSpace($app)) { $app = 'Windows' }

    $texts = @()
    try {
        $binding = $Notification.Notification.Visual.GetBinding([Windows.UI.Notifications.KnownNotificationBindings]::ToastGeneric)
        if ($binding) {
            foreach ($el in $binding.GetTextElements()) {
                if ($null -ne $el.Text) { $texts += [string]$el.Text }
            }
        }
    } catch { }

    $title = ''
    $body = ''
    if ($texts.Count -gt 0) { $title = $texts[0] }
    if ($texts.Count -gt 1) {
        $bodyParts = @()
        for ($i = 1; $i -lt $texts.Count; $i++) { $bodyParts += $texts[$i] }
        $body = ($bodyParts -join "`n")
    }
    if ([string]::IsNullOrWhiteSpace($title) -and [string]::IsNullOrWhiteSpace($body)) {
        $title = '(notificacion sin texto)'
    }

    $created = Get-Date
    try { $created = $Notification.CreationTime.LocalDateTime } catch { }

    return [pscustomobject]@{
        Id      = $Notification.Id
        App     = $app
        AppId   = $appId
        Title   = $title
        Body    = $body
        Created = $created
        Key     = '{0}|{1}|{2}|{3}' -f $Notification.Id, $app, $title, $body
    }
}

function Get-CurrentNotifications {
    if ($null -eq $script:Listener) { return $null }
    try {
        $op = $script:Listener.GetNotificationsAsync([Windows.UI.Notifications.NotificationKinds]::Toast)
        $list = Await $op ([System.Collections.Generic.IReadOnlyList[Windows.UI.Notifications.UserNotification]])
        return @($list)
    } catch {
        Write-MirrorLog 'ERROR' "GetNotificationsAsync: $($_.Exception.Message)"
        return $null
    }
}

function Initialize-Snapshot {
    $notes = Get-CurrentNotifications
    if ($null -eq $notes) { return }
    foreach ($n in $notes) {
        $d = ConvertTo-NotificationData $n
        $script:Seen[$d.Key] = (Get-Date)
    }
    Write-MirrorLog 'INFO' ("Snapshot inicial: {0} notificacion(es) ya presentes, no se reenvian." -f $notes.Count)
}

# --------------------------------------------------------------------------
# Guarda anti-bucle
# --------------------------------------------------------------------------
function Add-SentGuard {
    param([string]$Plain)
    $t = ConvertTo-NormalizedText $Plain
    if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
    [void]$script:SentGuard.Add([pscustomobject]@{ Text = $t; At = (Get-Date) })
}

function Test-LoopGuard {
    param($Data)
    if ($script:SentGuard.Count -eq 0) { return $false }

    $now = Get-Date
    $alive = New-Object System.Collections.ArrayList
    foreach ($g in $script:SentGuard) {
        if (($now - $g.At).TotalSeconds -le [int]$script:Config.loopGuardSeconds) {
            [void]$alive.Add($g)
        }
    }
    $script:SentGuard = $alive
    if ($script:SentGuard.Count -eq 0) { return $false }

    $combined = ConvertTo-NormalizedText (($Data.Title, $Data.Body) -join ' ')
    if ($combined.Length -lt 10) { return $false }

    foreach ($g in $script:SentGuard) {
        $needle = $g.Text
        if ($needle.Length -gt 40) { $needle = $needle.Substring(0, 40) }
        if ($needle.Length -ge 8 -and $combined.Contains($needle)) { return $true }
    }
    return $false
}

function Test-Excluded {
    param($Data)
    if (-not $script:Config.excludeApps) { return $false }
    foreach ($pattern in $script:Config.excludeApps) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }
        if ($Data.App -like $pattern) { return $true }
    }
    return $false
}

# --------------------------------------------------------------------------
# ignore.txt: carga y recarga de reglas
# --------------------------------------------------------------------------
function Update-IgnoreRules {
    param([switch]$Force)

    if (-not $Force) {
        $now = Get-Date
        if (($now - $script:LastIgnoreCheck).TotalSeconds -lt 5) { return }
        $script:LastIgnoreCheck = $now
    }

    $stamp = [DateTime]::MinValue
    try {
        if (Test-Path -LiteralPath $script:IgnorePath) {
            $stamp = (Get-Item -LiteralPath $script:IgnorePath).LastWriteTimeUtc
        }
    } catch {
        # Archivo bloqueado un instante (por ejemplo, al guardar): reintentar luego.
        return
    }

    if (-not $Force -and $stamp -eq $script:IgnoreStamp) { return }

    try {
        $newRules = Read-IgnoreRules
    } catch {
        Write-MirrorLog 'WARN' "No se pudieron recargar las reglas: $($_.Exception.Message)"
        return
    }

    $script:IgnoreRules = $newRules
    $script:IgnoreStamp = $stamp
    if ($Force) { Write-MirrorLog 'INFO' 'ignore.txt recargado.' }
}

# --------------------------------------------------------------------------
# Telegram
# --------------------------------------------------------------------------
function Send-TelegramMessage {
    param($Data)

    $app = $Data.App
    if ([string]::IsNullOrWhiteSpace($app)) { $app = 'Windows' }

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('<b>' + (ConvertTo-HtmlEscaped $app) + '</b>')
    if (-not [string]::IsNullOrWhiteSpace($Data.Title)) {
        $lines.Add((ConvertTo-HtmlEscaped $Data.Title))
    }
    if (-not [string]::IsNullOrWhiteSpace($Data.Body)) {
        $lines.Add((ConvertTo-HtmlEscaped $Data.Body))
    }
    $html = ($lines -join "`n")

    $max = [int]$script:Config.maxMessageChars
    if ($max -lt 200) { $max = 3800 }
    if ($html.Length -gt $max) {
        $html = $html.Substring(0, $max) + '...'
    }

    $plainParts = @($app, $Data.Title, $Data.Body) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $plain = ($plainParts -join "`n")

    $uri = 'https://api.telegram.org/bot{0}/sendMessage' -f $script:Token

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $null = Invoke-RestMethod -Uri $uri -Method Post -TimeoutSec 20 -Body @{
                chat_id                  = $script:Config.chatId
                text                     = $html
                parse_mode               = 'HTML'
                disable_web_page_preview = 'true'
            }
            Add-SentGuard $plain
            Write-MirrorLog 'SEND' ('{0} | {1} | {2}' -f $app, $Data.Title, $Data.Body)
            return $true
        } catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode.value__ } catch { }
            Write-MirrorLog 'WARN' ('envio fallido (status={0}, intento {1}): {2}' -f $status, $attempt, $_.Exception.Message)

            if ($status -eq 429 -and $attempt -lt 2) {
                $retryAfter = 5
                try {
                    $json = $_.ErrorDetails.Message | ConvertFrom-Json
                    if ($json.parameters.retry_after) { $retryAfter = [int]$json.parameters.retry_after }
                } catch { }
                if ($retryAfter -lt 1) { $retryAfter = 1 }
                if ($retryAfter -gt 60) { $retryAfter = 60 }
                Start-Sleep -Seconds $retryAfter
                continue
            }
            if ($attempt -ge 2) { return $false }
        }
    }
    return $false
}

# --------------------------------------------------------------------------
# Ciclo principal
# --------------------------------------------------------------------------
function Update-Notifications {
    $notes = Get-CurrentNotifications
    if ($null -eq $notes) { return }

    $current = @{}
    foreach ($n in $notes) {
        $d = ConvertTo-NotificationData $n
        $current[$d.Key] = $d
    }

    # Olvidar claves que ya no estan en el centro (permite reutilizacion de Id).
    foreach ($k in @($script:Seen.Keys)) {
        if (-not $current.ContainsKey($k)) { $script:Seen.Remove($k) }
    }

    $fresh = @()
    foreach ($k in $current.Keys) {
        if ($script:Seen.ContainsKey($k)) { continue }
        $script:Seen[$k] = (Get-Date)
        $fresh += $current[$k]
    }

    foreach ($d in ($fresh | Sort-Object Created)) {
        if (Test-LoopGuard $d) {
            Write-MirrorLog 'SKIP' ('anti-bucle: {0} | {1}' -f $d.App, $d.Title)
            continue
        }
        if (Test-Excluded $d) {
            Write-MirrorLog 'SKIP' ('excluida por configuracion: {0}' -f $d.App)
            continue
        }
        $ignoreRule = Test-IgnoreMatch $d $script:IgnoreRules
        if ($null -ne $ignoreRule) {
            Write-MirrorLog 'SKIP' ('filtro ignore.txt:{0} ({1}:{2}): {3} | {4}' -f
                $ignoreRule.Line, $ignoreRule.Field, $ignoreRule.Pattern, $d.App, $d.Title)
            continue
        }
        if ($script:Paused) {
            Write-MirrorLog 'SKIP' ('pausado, se descarta: {0} | {1}' -f $d.App, $d.Title)
            continue
        }
        $script:Pending.Enqueue($d)
    }
}

function Invoke-SendQueue {
    if ($script:Paused) {
        $script:Pending.Clear()
        return
    }

    if ($script:Pending.Count -eq 0 -and $script:Retry.Count -gt 0 -and (Get-Date) -ge $script:NextRetryAt) {
        while ($script:Retry.Count -gt 0) { $script:Pending.Enqueue($script:Retry.Pop()) }
    }

    while ($script:Pending.Count -gt 0) {
        $elapsed = ((Get-Date) - $script:LastSend).TotalMilliseconds
        if ($elapsed -lt [int]$script:Config.minSendSpacingMs) { return }

        $item = $script:Pending.Dequeue()

        if ($DryRun) {
            Write-MirrorLog 'DEBUG' ('DRYRUN | {0} | {1} | {2}' -f $item.App, $item.Title, $item.Body)
            $guardParts = @($item.App, $item.Title, $item.Body) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            Add-SentGuard ($guardParts -join "`n")
            $script:LastSend = Get-Date
            continue
        }

        $ok = Send-TelegramMessage $item
        $script:LastSend = Get-Date
        if ($ok) {
            $script:SentCount++
        } else {
            if ($script:Retry.Count -lt 50) { [void]$script:Retry.Push($item) }
            $script:NextRetryAt = (Get-Date).AddSeconds(30)
            Write-MirrorLog 'WARN' 'mensaje guardado para reintento en 30 s.'
            return
        }
    }
}

function Invoke-Cycle {
    Update-IgnoreRules
    Update-Notifications
    Invoke-SendQueue
}

# --------------------------------------------------------------------------
# Notificacion de prueba (end-to-end)
# --------------------------------------------------------------------------
function Show-MirrorTestToast {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]

    $n = Get-Random -Minimum 100000 -Maximum 999999
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template=""ToastGeneric""><text>Prueba de WinNotifyMirror</text><text>Notificacion de prueba $n</text></binding></visual></toast>")
    $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
    $aumid = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)
}

# --------------------------------------------------------------------------
# Arranque
# --------------------------------------------------------------------------
if (-not (Initialize-Watcher)) {
    if (-not $Console) {
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show(
            "No se pudo acceder al Centro de notificaciones.`n`nRevisa Configuracion > Privacidad > Notificaciones.",
            'WinNotifyMirror', 'OK', 'Error')
    }
    exit 1
}

$script:Config = Read-MirrorConfig
$script:Paused = [bool]$script:Config.paused

if (-not $DryRun) {
    if ([string]::IsNullOrWhiteSpace($script:Config.tokenProtected) -or
        [string]::IsNullOrWhiteSpace($script:Config.chatId)) {
        Write-MirrorLog 'ERROR' 'Falta configurar el bot. Ejecuta Setup-Telegram.ps1'
        if (-not $Console) {
            Add-Type -AssemblyName System.Windows.Forms
            [void][System.Windows.Forms.MessageBox]::Show(
                "Todavia no hay bot de Telegram configurado.`n`nEjecuta Setup-Telegram.ps1 y vuelve a iniciar.",
                'WinNotifyMirror', 'OK', 'Warning')
        }
        exit 1
    }
    try {
        $script:Token = ConvertFrom-ProtectedToken $script:Config.tokenProtected
    } catch {
        Write-MirrorLog 'ERROR' "No se pudo descifrar el token: $($_.Exception.Message)"
        exit 1
    }
}

Initialize-IgnoreFile
Update-IgnoreRules -Force
Initialize-Snapshot
Write-MirrorLog 'INFO' ("WinNotifyMirror iniciado (poll={0} ms, dryrun={1})." -f $script:Config.pollMs, [bool]$DryRun)

if ($Console) {
    try {
        while (-not $script:StopRequested) {
            try { Invoke-Cycle } catch { Write-MirrorLog 'ERROR' "ciclo: $($_.Exception.Message)" }
            Start-Sleep -Milliseconds ([int]$script:Config.pollMs)
        }
    } finally {
        Write-MirrorLog 'INFO' 'WinNotifyMirror detenido.'
    }
    exit 0
}

# --------------------------------------------------------------------------
# Bandeja del sistema
# --------------------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = [System.Drawing.SystemIcons]::Information
$notify.Text = 'WinNotifyMirror'
$notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$statusItem = New-Object System.Windows.Forms.ToolStripMenuItem('Activo')
$statusItem.Enabled = $false
[void]$menu.Items.Add($statusItem)
[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$pauseItem = New-Object System.Windows.Forms.ToolStripMenuItem('Pausar')
$pauseItem.Add_Click({
        $script:Paused = -not $script:Paused
        $script:Config.paused = $script:Paused
        Save-MirrorConfig $script:Config
        if ($script:Paused) { $pauseItem.Text = 'Reanudar' } else { $pauseItem.Text = 'Pausar' }
        Write-MirrorLog 'INFO' ("Pausado: {0}" -f $script:Paused)
    })
[void]$menu.Items.Add($pauseItem)

$testItem = New-Object System.Windows.Forms.ToolStripMenuItem('Generar notificacion de prueba')
$testItem.Add_Click({ Show-MirrorTestToast })
[void]$menu.Items.Add($testItem)

$logItem = New-Object System.Windows.Forms.ToolStripMenuItem('Abrir log')
$logItem.Add_Click({
        if (-not (Test-Path -LiteralPath $script:LogPath)) { New-Item -ItemType File -Path $script:LogPath | Out-Null }
        Start-Process notepad.exe $script:LogPath
    })
[void]$menu.Items.Add($logItem)

$ignoreItem = New-Object System.Windows.Forms.ToolStripMenuItem('Abrir ignore.txt')
$ignoreItem.Add_Click({
        Initialize-IgnoreFile
        Start-Process -FilePath notepad.exe -ArgumentList ('"{0}"' -f $script:IgnorePath)
    })
[void]$menu.Items.Add($ignoreItem)

$reloadItem = New-Object System.Windows.Forms.ToolStripMenuItem('Recargar filtros')
$reloadItem.Add_Click({ Update-IgnoreRules -Force })
[void]$menu.Items.Add($reloadItem)

$folderItem = New-Object System.Windows.Forms.ToolStripMenuItem('Abrir carpeta de datos')
$folderItem.Add_Click({ Start-Process explorer.exe $script:AppDir })
[void]$menu.Items.Add($folderItem)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem('Salir')
$exitItem.Add_Click({
        $script:StopRequested = $true
        $notify.Visible = $false
        $notify.Dispose()
        [System.Windows.Forms.Application]::Exit()
    })
[void]$menu.Items.Add($exitItem)

$notify.ContextMenuStrip = $menu
$notify.Add_DoubleClick({ Show-MirrorTestToast })

if ($script:Paused) { $pauseItem.Text = 'Reanudar' }

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [int]$script:Config.pollMs
if ($timer.Interval -lt 200) { $timer.Interval = 500 }
$timer.Add_Tick({
        try {
            Invoke-Cycle
            $label = 'Activo'
            if ($script:Paused) { $label = 'Pausado' }
            $statusItem.Text = ('{0} - {1} enviadas' -f $label, $script:SentCount)
        } catch {
            Write-MirrorLog 'ERROR' "ciclo: $($_.Exception.Message)"
        }
    })
$timer.Start()

Write-MirrorLog 'INFO' 'Interfaz de bandeja iniciada.'
[System.Windows.Forms.Application]::Run()
Write-MirrorLog 'INFO' 'WinNotifyMirror detenido.'
