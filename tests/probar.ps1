<#
.SYNOPSIS
Corre los casos de tests\casos contra la API del proveedor configurado (Anthropic u OpenAI) con la misma configuración que transforms.ahk
(config.ini fusionado con config.local.ini) y guarda cada salida en tests\salidas\<prompt>\ para revisarla. Como el atajo,
solo acepta una respuesta que el atajo pegaría: de las otras (cortada, rechazada, incompleta, sin texto o mal formada) no
guarda nada, no hace la segunda pasada y escribe debajo de la tabla el aviso del atajo. No sigue redirecciones, y un error
HTTP o una redirección cortan la corrida con el aviso del atajo, sin el mensaje del proveedor con 401 y 403.

.PARAMETER Solo
Nombre del prompt (por ejemplo pulir-espanol) para correr solo sus casos.

.PARAMETER SegundaPasada
Vuelve a aplicar el prompt sobre su propia salida (<caso>.2.txt) para ver si cambia poco o nada, si la primera respuesta
se aceptó.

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

# Lee como LeerIni (lib\configuracion.ahk): parte el archivo en los saltos de línea, quita los retornos de carro de los
# extremos de cada línea y recorta solo espacios y tabulaciones, como Trim de AutoHotkey. String.Trim() sin argumentos
# quitaría también otros blancos de Unicode, como el espacio duro, y aceptaría un valor que transforms rechaza.
$blancosIni = [char[]]" `t"
function Leer-Ini([string]$ruta) {
    $ini = Nueva-Tabla; $seccion = $null
    foreach ($linea in [IO.File]::ReadAllText($ruta, (New-Object Text.UTF8Encoding $false)).Split("`n")) {
        $l = $linea.Trim("`r").Trim($blancosIni)
        if (-not $l -or $l.StartsWith(';')) { continue }
        # Las expresiones de LeerIni, donde . no toma un retorno de carro y $ también va antes de uno que termina la
        # línea: con uno suelto en el medio la línea no cuenta, y uno al final no pasa al valor.
        if ($l -match '^\[([^\r]+)\]\r?\z') { $seccion = $Matches[1]; $ini[$seccion] = Nueva-Tabla; continue }
        if ($seccion -and $l -match '^([^=]+)=([^\r]*)\r?\z') { $ini[$seccion][$Matches[1].Trim($blancosIni)] = $Matches[2].Trim($blancosIni) }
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

# Reglas de aceptación del atajo (Anthropic.Texto y OpenAI.Texto de lib\proveedores.ahk, con MotivoHttp,
# DetalleDelProveedor y PrimeraLinea): solo se guarda, y solo pasa a la segunda pasada, el texto de una respuesta que el
# atajo pegaría. Si no, Texto queda en $null y Motivo es el aviso del atajo.
# Json.Load de AutoHotkey lee null como "": Campo devuelve "" para un null y para un campo que falta, como Map.Get.
function Es-Objeto($v) { $v -is [Management.Automation.PSCustomObject] }
function Tiene($o, [string]$n) { (Es-Objeto $o) -and $null -ne $o.PSObject.Properties[$n] }
function Campo($o, [string]$n) {
    if (-not (Tiene $o $n) -or $null -eq $o.$n) { return '' }
    , $o.$n
}

function Primera-Linea([string]$s) {
    $t = $s.Trim([char[]]" `t`r`n")
    $i = $t.IndexOfAny([char[]]"`r`n")
    if ($i -ge 0) { $t = $t.Substring(0, $i) }
    $t.Trim([char[]]" `t")
}

function Detalle-DelProveedor($mensaje) {
    if (-not ($mensaje -is [string]) -or $mensaje.Trim([char[]]" `t`r`n") -eq '') { return '' }
    $linea = Primera-Linea $mensaje
    if ($linea.Length -gt 160) { $linea = $linea.Substring(0, 159).TrimEnd([char[]]" `t") + [char]0x2026 }
    $linea
}

function Motivo-Http([int]$estado) {
    if ($estado -eq 400) { return 'La API rechazó el pedido (400)' }
    if ($estado -eq 401) { return 'Clave de API inválida (401)' }
    if ($estado -eq 403) { return 'La clave no tiene permiso (403)' }
    if ($estado -ge 300 -and $estado -lt 400) { return "La API respondió con una redirección ($estado), que no se sigue" }
    if ($estado -eq 429) { return 'Límite de uso alcanzado (429); probá en un rato' }
    if ($estado -eq 529) { return 'La API está sobrecargada (529); probá en un rato' }
    if ($estado -ge 500) { return "Error de la API ($estado)" }
    "Error HTTP $estado"
}

function Mal-Formada([string]$proveedor, [string]$motivo) { "La respuesta de $proveedor llegó mal formada ($motivo); el texto quedó como estaba." }

# El aviso de una respuesta que no es 200, como el del atajo: con 401 y 403 no lleva el mensaje del proveedor, que puede
# citar parte de la clave. $cuerpo es el texto de la respuesta, si llegó.
function Motivo-DeEstado([hashtable]$cfg, [int]$estado, [string]$cuerpo) {
    $respuesta = $null
    if ($cuerpo) { try { $respuesta = $cuerpo | ConvertFrom-Json } catch { } }
    $fallaApi = Campo $respuesta 'error'
    $rechazada = $estado -eq 401 -or $estado -eq 403
    if ($cfg.provider -eq 'openai') {
        if ($estado -eq 429) {
            $codigos = 'credit_balance_exhausted', 'project_spend_limit_exceeded', 'organization_spend_limit_exceeded', 'organization_usage_limit_exceeded'
            if ((Campo $fallaApi 'type') -ceq 'insufficient_quota' -or $codigos -ccontains (Campo $fallaApi 'code')) {
                return 'OpenAI: la clave no tiene crédito o llegó a su límite de gasto (429). Cargalo o subí el límite en platform.openai.com.'
            }
            return 'OpenAI pide esperar un momento: límite de pedidos por minuto (429); probá en un rato.'
        }
        $detalle = if ($rechazada) { '' } else { Detalle-DelProveedor (Campo $fallaApi 'message') }
        return "OpenAI: $(Motivo-Http $estado)$(if ($detalle) { ": $detalle" })"
    }
    $detalle = if ((Es-Objeto $fallaApi) -and -not $rechazada) { Detalle-DelProveedor (Campo $fallaApi 'message') } else { '' }
    "$(Motivo-Http $estado)$(if ($detalle) { ": $detalle" })"
}

# Devuelve el texto que el atajo pegaría y '', o $null y el motivo.
function Aceptar-Anthropic($r) {
    switch -CaseSensitive (Campo $r 'stop_reason') {
        'refusal' { return $null, 'Claude no procesó el texto (refusal); quedó como estaba.' }
        'max_tokens' { return $null, 'La respuesta quedó cortada por max_tokens; el texto quedó como estaba.' }
        'model_context_window_exceeded' { return $null, 'La respuesta quedó cortada por la ventana de contexto del modelo (model_context_window_exceeded); el texto quedó como estaba.' }
    }
    $contenido = Campo $r 'content'
    if (-not ($contenido -is [array])) { return $null, (Mal-Formada 'Anthropic' 'content no es una lista') }
    $texto = ''
    foreach ($bloque in $contenido) {
        if ((Es-Objeto $bloque) -and "$(Campo $bloque 'type')" -eq 'text') {
            if (-not (Tiene $bloque 'text') -or -not ((Campo $bloque 'text') -is [string])) { return $null, (Mal-Formada 'Anthropic' 'un bloque text sin texto') }
            $texto += Campo $bloque 'text'
        }
    }
    if ($texto.Trim([char[]]" `t`r`n") -eq '') { return $null, 'La respuesta llegó vacía; el texto quedó como estaba.' }
    $texto, ''
}

# Solo una respuesta con status completed. El texto son las partes output_text de los mensajes de la respuesta final
# (phase final_answer o sin phase).
function Aceptar-OpenAI($r) {
    $status = "$(Campo $r 'status')"
    if ($status -eq 'incomplete') {
        $motivo = "$(Campo (Campo $r 'incomplete_details') 'reason')"
        return $null, "La respuesta quedó incompleta$(if ($motivo) { " ($motivo)" }); el texto quedó como estaba."
    }
    if ($status -ne 'completed') {
        $detalle = Detalle-DelProveedor (Campo (Campo $r 'error') 'message')
        return $null, "OpenAI no completó la respuesta (status $status$(if ($detalle) { ": $detalle" })); el texto quedó como estaba."
    }
    $salida = Campo $r 'output'
    if (-not ($salida -is [array])) { return $null, (Mal-Formada 'OpenAI' 'output no es una lista') }
    $texto = ''; $rechazo = $false; $malFormada = ''
    foreach ($item in $salida) {
        $fase = Campo $item 'phase'
        if (-not ((Es-Objeto $item) -and "$(Campo $item 'type')" -eq 'message' -and $fase -is [string] -and ($fase -ceq '' -or $fase -ceq 'final_answer'))) { continue }
        $contenido = Campo $item 'content'
        if (-not ($contenido -is [array])) { $malFormada = 'un mensaje cuyo content no es una lista'; continue }
        foreach ($parte in $contenido) {
            if (-not (Es-Objeto $parte)) { continue }
            $tipo = Campo $parte 'type'
            if ($tipo -ceq 'output_text') {
                $t = Campo $parte 'text'
                if ($t -is [string] -and $t -ne '') { $texto += $t } else { $malFormada = 'una parte output_text sin texto' }
            } elseif ($tipo -ceq 'refusal') { $rechazo = $true }
        }
    }
    if ($rechazo) { return $null, 'OpenAI no procesó el texto (refusal); quedó como estaba.' }
    if ($malFormada) { return $null, (Mal-Formada 'OpenAI' $malFormada) }
    if ($texto.Trim([char[]]" `t`r`n") -eq '') { return $null, 'La respuesta llegó vacía; el texto quedó como estaba.' }
    $texto, ''
}

function Leer-Respuesta([hashtable]$cfg, $r) {
    # Una respuesta que no es un objeto JSON se lee como uno vacío, como en Pedir.
    if (-not (Es-Objeto $r)) { $r = [pscustomobject]@{} }
    switch ($cfg.provider) {
        'anthropic' {
            $texto, $motivo = Aceptar-Anthropic $r
            [pscustomobject]@{
                Texto     = $texto
                Motivo    = $motivo
                Stop      = $r.stop_reason
                CacheLee  = $r.usage.cache_read_input_tokens
                CacheGrab = $r.usage.cache_creation_input_tokens
                Entrada   = $r.usage.input_tokens
                Salida    = $r.usage.output_tokens
            }
        }
        'openai' {
            $texto, $motivo = Aceptar-OpenAI $r
            $stop = $r.status
            if ($r.status -eq 'incomplete') { $stop = "incomplete ($($r.incomplete_details.reason))" }
            [pscustomobject]@{
                Texto     = $texto
                Motivo    = $motivo
                Stop      = $stop
                CacheLee  = $r.usage.input_tokens_details.cached_tokens
                CacheGrab = $null
                Entrada   = $r.usage.input_tokens
                Salida    = $r.usage.output_tokens
            }
        }
    }
}

# El motivo de un envío que no trajo una respuesta 2xx. Invoke-RestMethod no sigue redirecciones (-MaximumRedirection
# 0): Windows PowerShell reenviaría x-api-key al host que nombra la redirección. Windows PowerShell avisa la redirección
# con el error MaximumRedirectExceeded, sin el estado; PowerShell 7, con un error que trae la respuesta 3xx. Un error
# HTTP trae el cuerpo del proveedor en ErrorDetails: el motivo es el del atajo.
function Motivo-DeFalla([hashtable]$cfg, $falla) {
    if ($falla.FullyQualifiedErrorId -like 'MaximumRedirectExceeded,*') { return 'La API respondió con una redirección, que no se sigue.' }
    $estado = 0
    $respuestaHttp = $falla.Exception.Response
    if ($null -ne $respuestaHttp -and $null -ne $respuestaHttp.StatusCode) { $estado = [int]$respuestaHttp.StatusCode }
    if ($estado -eq 0) { return "No se pudo conectar con la API: $(Primera-Linea $falla.Exception.Message)" }
    $cuerpo = if ($falla.ErrorDetails) { $falla.ErrorDetails.Message } else { '' }
    Motivo-DeEstado $cfg $estado $cuerpo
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
    $falla = $null
    try {
        $r = Invoke-RestMethod -Method Post -Uri $pedido.Uri -Headers $pedido.Encabezados -MaximumRedirection 0 -ErrorAction Stop `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($cuerpo)) -TimeoutSec $pedido.TimeoutSec
    } catch { $falla = $_ }
    # Se lanza fuera del catch y solo con el motivo: el error de Invoke-RestMethod, que imprimiría el cuerpo del
    # proveedor, no llega a la consola.
    if ($falla) { throw (Motivo-DeFalla $cfg $falla) }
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
        # Lo que guardó una corrida anterior para este caso se borra antes: si la respuesta no se acepta, no queda un
        # archivo que parezca suyo.
        $archivo = Join-Path $salidas $caso.Name
        $archivo2 = Join-Path $salidas ($caso.BaseName + '.2.txt')
        Remove-Item -LiteralPath $archivo, $archivo2 -ErrorAction SilentlyContinue
        $r = Invocar $cfg $sistema (Get-Content $caso.FullName -Raw -Encoding utf8)
        if ($null -ne $r.Texto) { Set-Content $archivo $r.Texto -Encoding utf8 -NoNewline }
        $fila = [ordered]@{ Prompt = $prompt; Caso = $caso.BaseName; Modelo = $cfg.model; Effort = $cfg.effort; Thinking = $cfg.thinking
            Stop = $r.Stop; Ms = $r.Ms; CacheLee = $r.CacheLee; CacheGrab = $r.CacheGrab; Entrada = $r.Entrada; Salida = $r.Salida }
        if ($SegundaPasada) { $fila.IgualEn2da = $null; $fila.Motivo2 = '' }
        $fila.Motivo = $r.Motivo
        # La segunda pasada solo sale con un texto que el atajo habría pegado.
        if ($SegundaPasada -and $null -ne $r.Texto) {
            $r2 = Invocar $cfg $sistema $r.Texto
            if ($null -ne $r2.Texto) {
                Set-Content $archivo2 $r2.Texto -Encoding utf8 -NoNewline
                $fila.IgualEn2da = ($r2.Texto.Trim() -ceq $r.Texto.Trim())
            }
            $fila.Motivo2 = $r2.Motivo
        }
        [pscustomobject]$fila
    }
}
# Format-Table descarta las columnas que no entran en el ancho de la consola: el motivo de cada fila sin guardar va
# debajo de la tabla, en una línea propia.
$resumen | Select-Object -Property * -ExcludeProperty Motivo, Motivo2 | Format-Table -AutoSize | Out-String -Width 250
foreach ($fila in $resumen) {
    if ($fila.Motivo) { "No se guardó $($fila.Prompt)\$($fila.Caso): $($fila.Motivo)" }
    if ($SegundaPasada -and $fila.Motivo2) { "No se guardó la segunda pasada de $($fila.Prompt)\$($fila.Caso): $($fila.Motivo2)" }
}
