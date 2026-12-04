# Common.ps1 - utilidades compartidas por WinNotifyMirror
# Se hace "dot-source" desde los demas scripts.

$script:AppDir     = Join-Path $env:APPDATA 'WinNotifyMirror'
$script:ConfigPath = Join-Path $script:AppDir 'config.json'
$script:LogPath    = Join-Path $script:AppDir 'mirror.log'
$script:IgnorePath = Join-Path $script:AppDir 'ignore.txt'
$script:LogMaxBytes = 2MB

$script:Defaults = [ordered]@{
    chatId            = ''
    tokenProtected    = ''
    pollMs            = 500
    minSendSpacingMs  = 1100
    loopGuardSeconds  = 180
    maxMessageChars   = 3800
    # Vacia a proposito: no se filtra nada por peticion del usuario.
    # Se deja el campo para poder excluir apps en el futuro sin tocar codigo.
    excludeApps       = @()
    paused            = $false
}

function Initialize-MirrorDir {
    if (-not (Test-Path -LiteralPath $script:AppDir)) {
        New-Item -ItemType Directory -Force -Path $script:AppDir | Out-Null
    }
}

function Write-MirrorLog {
    param(
        [ValidateSet('INFO', 'SEND', 'SKIP', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO',
        [string]$Message = ''
    )
    $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:ConsoleOutput) { Write-Host $line }
    try {
        Initialize-MirrorDir
        if ((Test-Path -LiteralPath $script:LogPath) -and
            ((Get-Item -LiteralPath $script:LogPath).Length -gt $script:LogMaxBytes)) {
            Move-Item -LiteralPath $script:LogPath -Destination "$script:LogPath.1" -Force
        }
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch {
        # El log nunca debe tumbar el watcher.
    }
}

function Read-MirrorConfig {
    Initialize-MirrorDir
    $cfg = [ordered]@{}
    foreach ($k in $script:Defaults.Keys) { $cfg[$k] = $script:Defaults[$k] }
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $raw = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) {
                $cfg[$p.Name] = $p.Value
            }
        } catch {
            Write-MirrorLog 'ERROR' "config.json ilegible: $($_.Exception.Message)"
        }
    }
    return $cfg
}

function Save-MirrorConfig {
    param($Config)
    Initialize-MirrorDir
    $Config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
}

function ConvertTo-ProtectedToken {
    param([string]$Token)
    Add-Type -AssemblyName System.Security
    $bytes = [Text.Encoding]::UTF8.GetBytes($Token)
    $enc = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Convert]::ToBase64String($enc)
}

function ConvertFrom-ProtectedToken {
    param([string]$Protected)
    Add-Type -AssemblyName System.Security
    $bytes = [Convert]::FromBase64String($Protected)
    $dec = [System.Security.Cryptography.ProtectedData]::Unprotect(
        $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($dec)
}

function ConvertTo-HtmlEscaped {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;')
}

function ConvertTo-NormalizedText {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    return (($Text -replace '\s+', ' ').Trim().ToLowerInvariant())
}

# --------------------------------------------------------------------------
# ignore.txt: reglas para descartar notificaciones
# --------------------------------------------------------------------------
$script:IgnoreTemplate = @'
# WinNotifyMirror - reglas para ignorar notificaciones
#
# Una regla por linea:  campo:patron
# Campos: app (o apps), title, body, any
#   app   -> nombre de la aplicacion o su identificador (AUMID)
#   title -> titulo de la notificacion
#   body  -> texto/cuerpo de la notificacion
#   any   -> aplicacion, titulo y cuerpo a la vez
#
# - Sin comodines se busca como subcadena (sin distinguir mayusculas).
# - Con * y ? se usa coincidencia por comodines.
# - Las lineas que empiezan por # son comentarios.
#
# Ejemplos:
# apps:Microsoft Store
# apps:*Update*
# title:Actualizacion disponible
# body:*codigo de verificacion*
# any:*newsletter*
'@

function Initialize-IgnoreFile {
    Initialize-MirrorDir
    if (Test-Path -LiteralPath $script:IgnorePath) { return }
    try {
        Set-Content -LiteralPath $script:IgnorePath -Value $script:IgnoreTemplate -Encoding UTF8
    } catch {
        Write-MirrorLog 'WARN' "No se pudo crear ignore.txt: $($_.Exception.Message)"
    }
}

function Get-IgnoreFieldName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    switch ($Name.ToLowerInvariant()) {
        'app'        { return 'app' }
        'apps'       { return 'app' }
        'title'      { return 'title' }
        'titulo'     { return 'title' }
        'body'       { return 'body' }
        'contenido'  { return 'body' }
        'texto'      { return 'body' }
        'any'        { return 'any' }
        'cualquiera' { return 'any' }
        default      { return '' }
    }
}

function Read-IgnoreRules {
    $rules = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $script:IgnorePath)) { return ,$rules }

    $lines = Get-Content -LiteralPath $script:IgnorePath -Encoding UTF8 -ErrorAction Stop

    $lineNo = 0
    $bad = 0
    foreach ($raw in $lines) {
        $lineNo++
        $line = $raw.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }

        $idx = $line.IndexOf(':')
        if ($idx -lt 1) {
            $bad++
            Write-MirrorLog 'WARN' ("ignore.txt:{0}: falta 'campo:' ({1})" -f $lineNo, $line)
            continue
        }

        $field = Get-IgnoreFieldName ($line.Substring(0, $idx).Trim())
        $pattern = $line.Substring($idx + 1).Trim()

        if ([string]::IsNullOrEmpty($field)) {
            $bad++
            Write-MirrorLog 'WARN' ("ignore.txt:{0}: campo desconocido ({1})" -f $lineNo, $line)
            continue
        }
        if ($pattern.Length -eq 0) {
            $bad++
            Write-MirrorLog 'WARN' ("ignore.txt:{0}: patron vacio" -f $lineNo)
            continue
        }

        $rules.Add([pscustomobject]@{
                Field   = $field
                Pattern = $pattern
                Line    = $lineNo
            })
    }

    Write-MirrorLog 'INFO' ("ignore.txt: {0} regla(s) cargada(s), {1} linea(s) invalida(s)." -f $rules.Count, $bad)
    return ,$rules
}

function Test-PatternMatch {
    param([string]$Value, [string]$Pattern)
    if ([string]::IsNullOrEmpty($Value) -or [string]::IsNullOrEmpty($Pattern)) { return $false }
    if ($Pattern.IndexOfAny([char[]]'*?') -ge 0) {
        return ($Value -like $Pattern)
    }
    return ($Value.IndexOf($Pattern, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Test-IgnoreMatch {
    param($Data, $Rules)
    if ($null -eq $Data -or $null -eq $Rules -or $Rules.Count -eq 0) { return $null }

    foreach ($rule in $Rules) {
        switch ($rule.Field) {
            'app' {
                if ((Test-PatternMatch ([string]$Data.App) $rule.Pattern) -or
                    (Test-PatternMatch ([string]$Data.AppId) $rule.Pattern)) {
                    return $rule
                }
            }
            'title' {
                if (Test-PatternMatch ([string]$Data.Title) $rule.Pattern) { return $rule }
            }
            'body' {
                if (Test-PatternMatch ([string]$Data.Body) $rule.Pattern) { return $rule }
            }
            'any' {
                $combined = '{0} {1} {2}' -f ([string]$Data.App), ([string]$Data.Title), ([string]$Data.Body)
                if (Test-PatternMatch $combined $rule.Pattern) { return $rule }
            }
        }
    }
    return $null
}
