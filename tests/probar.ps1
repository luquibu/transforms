<#
.SYNOPSIS
Corre los casos de tests\casos contra la API del proveedor configurado (Anthropic u OpenAI) con la misma configuración que transforms.ahk
(config.ini fusionado con config.local.ini) y guarda cada salida en tests\salidas\<prompt>\ para revisarla.

.PARAMETER Solo
Nombre del prompt (por ejemplo pulir-espanol) para correr solo sus casos.

.PARAMETER SegundaPasada
Vuelve a aplicar el prompt sobre su propia salida (<caso>.2.txt) para ver si cambia poco o nada.

.PARAMETER ArchivoClave
Archivo con la clave de API. Sin este parámetro se usa TRANSFORMS_API_KEY como en transforms.ahk: primero el valor
guardado en el registro (HKCU\Environment) y, si no hay, el del entorno de esta consola.

.PARAMETER Casos
Carpeta con una subcarpeta de casos por prompt, con la misma forma que tests\casos, que es la que se usa por defecto.
#>
param(
    [string]$Solo,
    [switch]$SegundaPasada,
    [string]$ArchivoClave,
    [string]$Casos
)

$ErrorActionPreference = 'Stop'
$raiz = Split-Path $PSScriptRoot -Parent
if (-not $Casos) { $Casos = Join-Path $PSScriptRoot 'casos' }

$clave = if ($ArchivoClave) { (Get-Content $ArchivoClave -Raw).Trim() } else {
    $guardada = (Get-ItemProperty HKCU:\Environment -Name TRANSFORMS_API_KEY -ErrorAction SilentlyContinue).TRANSFORMS_API_KEY
    if ($guardada) { $guardada } else { $env:TRANSFORMS_API_KEY }
}
if (-not $clave) { throw 'Falta la clave: guardá TRANSFORMS_API_KEY o pasá -ArchivoClave.' }

# Tablas con comparación ordinal, como los Map de LeerIni (lib\configuracion.ahk): Model= o [General] no son model ni
# [general]. Un @{} ignoraría mayúsculas y fusionaría distinto que transforms.
function Nueva-Tabla() { New-Object Collections.Hashtable ([StringComparer]::Ordinal) }

function Leer-Ini([string]$ruta) {
    $ini = Nueva-Tabla; $seccion = $null
    foreach ($linea in Get-Content $ruta -Encoding utf8) {
        $l = $linea.Trim()
        if (-not $l -or $l.StartsWith(';')) { continue }
        if ($l -match '^\[(.+)\]$') { $seccion = $Matches[1]; $ini[$seccion] = Nueva-Tabla; continue }
        if ($seccion -and $l -match '^([^=]+)=(.*)$') { $ini[$seccion][$Matches[1].Trim()] = $Matches[2].Trim() }
    }
    $ini
}

# La misma fusión que LeerTransforms (lib\configuracion.ahk): config.local.ini pisa clave por clave y agrega secciones.
$ini = Leer-Ini (Join-Path $raiz 'config.ini')
$rutaLocal = Join-Path $raiz 'config.local.ini'
if (Test-Path $rutaLocal) {
    $local = Leer-Ini $rutaLocal
    foreach ($s in $local.Keys) {
        if (-not $ini.ContainsKey($s)) { $ini[$s] = Nueva-Tabla }
        foreach ($k in $local[$s].Keys) { $ini[$s][$k] = $local[$s][$k] }
    }
}
$comun = Get-Content (Join-Path $raiz 'prompts\_comun.md') -Raw -Encoding utf8

function Valor-De([hashtable]$cfg, [string]$nombre, [string[]]$admitidos) {
    if (-not $cfg.ContainsKey($nombre)) { throw "Falta $nombre en la configuración." }
    if ($admitidos -cnotcontains $cfg[$nombre]) { throw "Valor no válido en la configuración: $nombre=$($cfg[$nombre]) (se admite $($admitidos -join ', '))." }
    $cfg[$nombre]
}

# Las mismas reglas que NoVacio y EnteroPositivo de lib\pedido.ahk.
function No-Vacio([hashtable]$cfg, [string]$nombre) {
    if (-not $cfg.ContainsKey($nombre)) { throw "Falta $nombre en la configuración." }
    if ($cfg[$nombre] -eq '') { throw "Valor no válido en la configuración: $nombre= (se admite un valor no vacío)." }
    $cfg[$nombre]
}

function Entero-Positivo([hashtable]$cfg, [string]$nombre, [long]$maximo = 2147483647) {
    if (-not $cfg.ContainsKey($nombre)) { throw "Falta $nombre en la configuración." }
    $v = $cfg[$nombre]
    if ($v -cnotmatch '^[0-9]{1,10}\z' -or [long]$v -lt 1 -or [long]$v -gt $maximo) {
        throw "Valor no válido en la configuración: $nombre=$v (se admite un número entero entre 1 y $maximo)."
    }
    [int]$v
}

# Regla del comienzo de la clave, la misma que ProveedorDeClave de lib\proveedores.ahk: sk-ant- es de Anthropic; si no,
# sk- es de OpenAI, salvo sk-or-, que es de OpenRouter. Devuelve el valor de provider, o $null si no es de ninguno.
# Primero, el valor entero tiene que ser una sola tira de letras ASCII, dígitos, guiones y guiones bajos, en la que no
# aparece después del primer carácter un comienzo que nombra el tipo de clave (sk-ant-, sk-proj-, sk-svcacct-, sk-admin-,
# sk-or-). Un sk- suelto no cuenta: una clave de OpenAI de la forma vieja no se distingue cuando viene segunda.
function Proveedor-DeClave([string]$c) {
    if ($c -cnotmatch '^[A-Za-z0-9_-]+\z' -or $c -cmatch '^.+sk-(?:ant|proj|svcacct|admin|or)-') { return $null }
    if ($c.StartsWith('sk-ant-', [StringComparison]::Ordinal)) { return 'anthropic' }
    if ($c.StartsWith('sk-', [StringComparison]::Ordinal) -and -not $c.StartsWith('sk-or-', [StringComparison]::Ordinal)) { return 'openai' }
    $null
}
$nombresProveedor = @{ anthropic = 'Anthropic'; openai = 'OpenAI' }

# Pedido y lectura de la respuesta de cada proveedor. Son los de lib\proveedores.ahk: un cambio en el cuerpo, en los
# encabezados o en la lectura de la respuesta va en los dos.
# Devuelve @{Uri; Encabezados; Cuerpo; TimeoutSec}, o lanza un error si a la configuración le falta una clave
# obligatoria o tiene un valor que el pedido no admite.
function Armar-Pedido([hashtable]$cfg, [string]$sistema, [string]$texto) {
    $pedido = switch (Valor-De $cfg 'provider' @('anthropic', 'openai')) {
        'anthropic' {
            $thinking = Valor-De $cfg 'thinking' @('auto', 'adaptive', 'between_tools', 'disabled')
            $fallbacks = Valor-De $cfg 'fallbacks' @('default', 'off')
            $cuerpo = @{
                model         = No-Vacio $cfg 'model'
                max_tokens    = Entero-Positivo $cfg 'max_tokens'
                output_config = @{ effort = (No-Vacio $cfg 'effort') }
                system        = @(@{ type = 'text'; text = $sistema; cache_control = @{ type = 'ephemeral' } })
                messages      = @(@{ role = 'user'; content = $texto })
            }
            if ($thinking -ne 'auto') { $cuerpo.thinking = @{ type = $thinking } }
            $encabezados = @{ 'x-api-key' = $clave; 'anthropic-version' = '2026-10-21' }
            if ($fallbacks -eq 'default') {
                $cuerpo.fallbacks = 'default'
                $encabezados['anthropic-beta'] = 'server-side-fallback-2026-07-01'
            }
            @{ Uri = 'https://api.anthropic.com/v1/messages'; Encabezados = $encabezados; Cuerpo = $cuerpo }
        }
        # OpenAI, sin probar con una clave: lo mismo que la clase OpenAI de lib\proveedores.ahk.
        'openai' {
            $cuerpo = @{
                model             = No-Vacio $cfg 'model'
                instructions      = $sistema
                input             = $texto
                reasoning         = @{ effort = (No-Vacio $cfg 'effort') }
                max_output_tokens = Entero-Positivo $cfg 'max_tokens'
                store             = $false
            }
            @{ Uri = 'https://api.openai.com/v1/responses'; Encabezados = @{ Authorization = "Bearer $clave" }; Cuerpo = $cuerpo }
        }
    }
    # Invoke-RestMethod lee -TimeoutSec 0 como sin límite; el máximo es el de transforms (milisegundos en 32 bits).
    $pedido.TimeoutSec = Entero-Positivo $cfg 'timeout_s' 2147483
    $pedido
}

function Leer-Respuesta([hashtable]$cfg, $r) {
    switch ($cfg.provider) {
        'anthropic' {
            [pscustomobject]@{
                Texto     = (($r.content | Where-Object type -eq 'text').text -join '')
                Stop      = $r.stop_reason
                CacheLee  = $r.usage.cache_read_input_tokens
                CacheGrab = $r.usage.cache_creation_input_tokens
                Entrada   = $r.usage.input_tokens
                Salida    = $r.usage.output_tokens
            }
        }
        'openai' {
            # Partes de los items message de la respuesta final: phase final_answer o sin phase (falta, null o vacía).
            # Un mensaje final cuyo content no es una lista (un string, null o falta) o una parte output_text sin texto
            # (falta, null, vacía o no es un string) dejan la respuesta mal formada: no se guarda texto.
            $contenidoMalo = $false
            $partes = @(foreach ($item in @($r.output)) {
                    $fase = $item.phase
                    if ($item.type -eq 'message' -and ($null -eq $fase -or ($fase -is [string] -and ($fase -eq '' -or $fase -ceq 'final_answer')))) {
                        if ($item.content -is [array]) { $item.content } else { $contenidoMalo = $true }
                    }
                })
            $textos = @($partes | Where-Object type -eq 'output_text')
            $textoMalo = @($textos | Where-Object { -not ($_.text -is [string] -and $_.text -ne '') }).Count -gt 0
            $malFormada = $contenidoMalo -or $textoMalo
            $stop = $r.status
            if ($r.status -eq 'incomplete') { $stop = "incomplete ($($r.incomplete_details.reason))" }
            if (@($partes | Where-Object type -eq 'refusal').Count) { $stop = "$stop, refusal" }
            if ($contenidoMalo) { $stop = "$stop, content que no es una lista" }
            if ($textoMalo) { $stop = "$stop, output_text sin texto" }
            [pscustomobject]@{
                Texto     = $(if ($malFormada) { '' } else { $textos.text -join '' })
                Stop      = $stop
                CacheLee  = $r.usage.input_tokens_details.cached_tokens
                CacheGrab = $null
                Entrada   = $r.usage.input_tokens
                Salida    = $r.usage.output_tokens
            }
        }
    }
}

function Invocar([hashtable]$cfg, [string]$sistema, [string]$texto) {
    $pedido = Armar-Pedido $cfg $sistema $texto
    $cuerpo = $pedido.Cuerpo | ConvertTo-Json -Depth 10
    # Inmediatamente antes de enviar: la clave, venga del registro o de -ArchivoClave, tiene que ser del proveedor configurado.
    $deClave = Proveedor-DeClave $clave
    if (-not $deClave) { throw 'La clave no tiene la forma de una de Anthropic (sk-ant-) ni de una de OpenAI (sk-), o el valor tiene más que una clave; no se envió nada.' }
    if ($deClave -ne $cfg.provider) {
        throw "La clave es de $($nombresProveedor[$deClave]) y la configuración dice provider=$($cfg.provider) ($($nombresProveedor[$cfg.provider])); no se envió nada."
    }
    $reloj = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-RestMethod -Method Post -Uri $pedido.Uri -Headers $pedido.Encabezados `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($cuerpo)) -TimeoutSec $pedido.TimeoutSec
    $reloj.Stop()
    $respuesta = Leer-Respuesta $cfg $r
    $respuesta | Add-Member Ms $reloj.ElapsedMilliseconds
    $respuesta
}

$resumen = foreach ($nombre in $ini.Keys | Where-Object { $_ -ne 'general' }) {
    $cfg = $ini.general.Clone(); foreach ($k in $ini[$nombre].Keys) { $cfg[$k] = $ini[$nombre][$k] }
    $prompt = [IO.Path]::GetFileNameWithoutExtension($cfg.prompt)
    if ($Solo -and $prompt -ne $Solo) { continue }
    $carpetaCasos = Join-Path $Casos $prompt
    if (-not (Test-Path $carpetaCasos)) { continue }
    $sistema = $comun.TrimEnd() + "`n`n" + (Get-Content (Join-Path $raiz "prompts\$($cfg.prompt)") -Raw -Encoding utf8).Trim()
    $salidas = Join-Path $PSScriptRoot "salidas\$prompt"
    New-Item -ItemType Directory -Force $salidas | Out-Null
    foreach ($caso in Get-ChildItem $carpetaCasos -Filter *.txt) {
        $r = Invocar $cfg $sistema (Get-Content $caso.FullName -Raw -Encoding utf8)
        Set-Content (Join-Path $salidas $caso.Name) $r.Texto -Encoding utf8 -NoNewline
        $fila = [ordered]@{ Prompt = $prompt; Caso = $caso.BaseName; Modelo = $cfg.model; Effort = $cfg.effort; Thinking = $cfg.thinking
            Stop = $r.Stop; Ms = $r.Ms; CacheLee = $r.CacheLee; CacheGrab = $r.CacheGrab; Entrada = $r.Entrada; Salida = $r.Salida }
        if ($SegundaPasada) {
            $r2 = Invocar $cfg $sistema $r.Texto
            Set-Content (Join-Path $salidas ($caso.BaseName + '.2.txt')) $r2.Texto -Encoding utf8 -NoNewline
            $fila.IgualEn2da = ($r2.Texto.Trim() -ceq $r.Texto.Trim())
        }
        [pscustomobject]$fila
    }
}
$resumen | Format-Table -AutoSize | Out-String -Width 250
