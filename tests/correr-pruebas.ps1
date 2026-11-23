<#
.SYNOPSIS
Corre todas las pruebas del repositorio sin red y sin pedidos a ningún proveedor. Sale 0 si pasan todas y 1 si alguna falla.

.DESCRIPTION
Grupos: la entrada sin red (tests\pedido-sin-red.ahk) sobre configuraciones de prueba; la lectura de respuestas con el
transporte sustituido (tests\respuestas.ahk); el pedido de tests\probar.ps1 con Invoke-RestMethod sustituido; el
recorrido del atajo con transforms.ahk entero (tests\atajo\envoltorio.ahk), comparado con el commit 11646f1; y la
entrada sin red con una instancia de transforms.ahk corriendo.

Requisitos: AutoHotkey v2 instalado; la sesión de escritorio de la cuenta, porque las pruebas del atajo crean una
ventana, le dan el foco, usan el portapapeles y mandan teclas; ninguna instancia de transforms corriendo; ningún
config.local.ini en este checkout (las pruebas escriben uno y lo borran); el commit 11646f1 en la historia de git.

Las claves son centinelas que se generan en cada corrida y nunca se imprimen ni se guardan en archivos: se comparan por
SHA256. Las pruebas escriben un centinela en TRANSFORMS_API_KEY de HKCU\Environment y al terminar, también si una
falla, dejan ese valor como estaba (o lo borran si no existía). Mientras corren no hay que usar el teclado ni el mouse.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File tests\correr-pruebas.ps1
#>
$ErrorActionPreference = 'Stop'
$raiz = Split-Path $PSScriptRoot -Parent
$commitBase = '11646f1'

# --- Utilidades --------------------------------------------------------------------------------------------------

$script:resultados = New-Object System.Collections.Generic.List[object]

function Prueba([string]$nombre, [scriptblock]$cuerpo) {
    $script:ultimoAtajo = $null
    try {
        & $cuerpo
        $script:resultados.Add([pscustomobject]@{ Nombre = $nombre; Paso = $true; Detalle = '' })
        Write-Host "ok    $nombre"
    } catch {
        $script:resultados.Add([pscustomobject]@{ Nombre = $nombre; Paso = $false; Detalle = $_.Exception.Message })
        Write-Host "FALLA $nombre" -ForegroundColor Red
        Write-Host "      $($_.Exception.Message)" -ForegroundColor Red
        if ($script:ultimoAtajo) { Write-Host "      último atajo: texto [$($script:ultimoAtajo.textoFinal)], avisos [$($script:ultimoAtajo.avisos -join ' / ')]" -ForegroundColor Red }
    }
}

function Afirmar($condicion, [string]$mensaje) { if (-not $condicion) { throw $mensaje } }

function Igual($esperado, $obtenido, [string]$que) {
    if ("$esperado" -cne "$obtenido") { throw "$que`: se esperaba [$esperado] y llegó [$obtenido]" }
}

function Aleatorio() {
    $b = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    -join ($b | ForEach-Object { $_.ToString('x2') })
}

function Nuevo-Centinela([string]$forma) {
    switch ($forma) {
        'anthropic' { 'sk-ant-agm-sentinel-' + (Aleatorio) }
        'openai' { 'sk-agm-sentinel-' + (Aleatorio) }
        default { 'agm-sentinel-clave-' + (Aleatorio) }
    }
}

function Sha256([string]$s) {
    $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($s))
    -join ($h | ForEach-Object { $_.ToString('X2') })
}

# JSON con las claves ordenadas, para comparar objetos de ConvertFrom-Json y hashtables sin depender del orden.
function Canonico($v) {
    if ($null -eq $v) { return 'null' }
    if ($v -is [string]) { return (ConvertTo-Json $v -Compress) }
    if ($v -is [bool]) { if ($v) { return 'true' } else { return 'false' } }
    if ($v -is [System.Collections.IDictionary]) {
        $pares = foreach ($k in ($v.Keys | Sort-Object)) { (ConvertTo-Json ([string]$k) -Compress) + ':' + (Canonico $v[$k]) }
        return '{' + ($pares -join ',') + '}'
    }
    if ($v -is [System.Management.Automation.PSCustomObject]) {
        $pares = foreach ($p in ($v.PSObject.Properties | Sort-Object Name)) { (ConvertTo-Json $p.Name -Compress) + ':' + (Canonico $p.Value) }
        return '{' + ($pares -join ',') + '}'
    }
    if ($v -is [System.Collections.IEnumerable]) { return '[' + ((@($v) | ForEach-Object { Canonico $_ }) -join ',') + ']' }
    return [string]$v
}

function Sin-Claves($objeto, [string[]]$quitar) {
    $copia = [ordered]@{}
    foreach ($p in $objeto.PSObject.Properties) { if ($quitar -notcontains $p.Name) { $copia[$p.Name] = $p.Value } }
    $copia
}

# --- TRANSFORMS_API_KEY en el registro ---------------------------------------------------------------------------
# Se escribe con la API del registro y no con SetEnvironmentVariable, que avisa a Explorer: los programas que se abran
# mientras corren las pruebas no heredan el centinela.

function Abrir-Entorno([bool]$escribir) { [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $escribir) }

function Leer-EstadoClave() {
    $k = Abrir-Entorno $false
    try {
        if ($k.GetValueNames() -contains 'TRANSFORMS_API_KEY') {
            @{ Existe = $true; Valor = $k.GetValue('TRANSFORMS_API_KEY', $null, 'DoNotExpandEnvironmentNames'); Tipo = $k.GetValueKind('TRANSFORMS_API_KEY') }
        } else { @{ Existe = $false } }
    } finally { $k.Close() }
}

function Poner-Clave([string]$valor) {
    $k = Abrir-Entorno $true
    try { $k.SetValue('TRANSFORMS_API_KEY', $valor, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
}

function Reponer-Clave($estado) {
    $k = Abrir-Entorno $true
    try {
        if ($estado.Existe) { $k.SetValue('TRANSFORMS_API_KEY', $estado.Valor, $estado.Tipo) }
        else { $k.DeleteValue('TRANSFORMS_API_KEY', $false) }
    } finally { $k.Close() }
}

# --- AutoHotkey ----------------------------------------------------------------------------------------------------

function Buscar-AutoHotkey() {
    foreach ($clave in 'HKCU:\Software\AutoHotkey', 'HKLM:\Software\AutoHotkey') {
        $dir = (Get-ItemProperty $clave -Name InstallDir -ErrorAction SilentlyContinue).InstallDir
        if ($dir -and (Test-Path (Join-Path $dir 'v2\AutoHotkey64.exe'))) { return (Join-Path $dir 'v2\AutoHotkey64.exe') }
    }
    throw 'No encuentro AutoHotkey v2 (InstallDir en HKCU o HKLM\Software\AutoHotkey).'
}

function Argumentos([string[]]$lista) {
    ($lista | ForEach-Object { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }) -join ' '
}

function Info-Proceso([string[]]$argumentos, [hashtable]$entorno, [bool]$redirigir) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $ahk
    $psi.Arguments = '/ErrorStdOut ' + (Argumentos $argumentos)
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $raiz
    $psi.EnvironmentVariables.Remove('TRANSFORMS_API_KEY')
    $psi.EnvironmentVariables.Remove('TRANSFORMS_PRUEBA_DIR')
    if ($entorno) { foreach ($n in $entorno.Keys) { $psi.EnvironmentVariables[$n] = $entorno[$n] } }
    if ($redirigir) {
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    $psi
}

# Corre un script de AutoHotkey que termina solo y devuelve su código de salida, su salida y sus errores.
function Correr-Ahk([string[]]$argumentos, [int]$plazoMs = 30000) {
    $p = [Diagnostics.Process]::Start((Info-Proceso $argumentos $null $true))
    $script:procesos.Add($p)
    $salida = $p.StandardOutput.ReadToEndAsync()
    $errores = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($plazoMs)) { $p.Kill(); throw "AutoHotkey no terminó en $plazoMs ms: $($argumentos -join ' ')" }
    $p.WaitForExit()
    [pscustomobject]@{ Codigo = $p.ExitCode; Salida = $salida.Result; Errores = $errores.Result }
}

# --- Entrada sin red -----------------------------------------------------------------------------------------------

function Pedido-SinRed([string]$transform, [string]$texto = 'Texto de prueba.', [string]$carpeta = $raiz) {
    $r = Correr-Ahk @((Join-Path $PSScriptRoot 'pedido-sin-red.ahk'), $transform, $texto, $carpeta)
    $pedido = [pscustomobject]@{ Codigo = $r.Codigo; Salida = $r.Salida; Errores = $r.Errores; Url = $null; Encabezados = @(); Cuerpo = $null }
    if ($r.Codigo -eq 0) {
        $lineas = $r.Salida -split "`n"
        Afirmar ($lineas[0] -match '^POST (\S+)$') "la entrada sin red no empieza con POST: $($lineas[0])"
        $pedido.Url = $Matches[1]
        $i = 1
        $encabezados = New-Object System.Collections.Generic.List[object]
        while ($lineas[$i] -ne '') {
            $n, $v = $lineas[$i] -split ': ', 2
            $encabezados.Add(@($n, $v)); $i++
        }
        $pedido.Encabezados = $encabezados.ToArray()
        $pedido.Cuerpo = $lineas[$i + 1]
    }
    $pedido
}

function Encabezado($pedido, [string]$nombre) {
    foreach ($e in $pedido.Encabezados) { if ($e[0] -eq $nombre) { return $e[1] } }
    $null
}

# Carpeta con la forma de un checkout para la entrada sin red: prompts\ de este repositorio y los ini que se pasan.
function Nueva-Raiz([string]$local, [switch]$ConBom, [string]$configIni) {
    $dir = Join-Path $temporal ('raiz-' + (Aleatorio))
    New-Item -ItemType Directory $dir | Out-Null
    Copy-Item (Join-Path $raiz 'prompts') (Join-Path $dir 'prompts') -Recurse
    if ($configIni) { [IO.File]::WriteAllText((Join-Path $dir 'config.ini'), $configIni, (New-Object Text.UTF8Encoding $false)) }
    else { Copy-Item (Join-Path $raiz 'config.ini') $dir }
    if ($local) { [IO.File]::WriteAllText((Join-Path $dir 'config.local.ini'), $local, (New-Object Text.UTF8Encoding $ConBom.IsPresent)) }
    $dir
}

function Escribir-LocalDelCheckout([string]$contenido) {
    [IO.File]::WriteAllText($rutaLocal, $contenido, (New-Object Text.UTF8Encoding $false))
}

# --- Atajo -----------------------------------------------------------------------------------------------------

function Arrancar-Transforms([string]$script, [hashtable]$entorno) {
    Remove-Item (Join-Path $prueba 'listo') -ErrorAction SilentlyContinue
    $e = @{ TRANSFORMS_PRUEBA_DIR = $prueba }
    if ($entorno) { foreach ($n in $entorno.Keys) { $e[$n] = $entorno[$n] } }
    $p = [Diagnostics.Process]::Start((Info-Proceso @($script) $e $false))
    $script:procesos.Add($p)
    $limite = (Get-Date).AddSeconds(15)
    while (-not (Test-Path (Join-Path $prueba 'listo'))) {
        if ($p.HasExited) { throw "El script de transforms terminó al arrancar (código $($p.ExitCode))." }
        if ((Get-Date) -gt $limite) { throw 'El script de transforms no terminó de arrancar en 15 s.' }
        Start-Sleep -Milliseconds 100
    }
    $p
}

function Parar([Diagnostics.Process]$p) {
    if ($p -and -not $p.HasExited) { $p.Kill(); $p.WaitForExit(5000) | Out-Null }
}

function Poner-Respuesta([int]$estado, $cuerpo, [int]$pendiente = 0) {
    $control = @{ estado = $estado; cuerpo = ($cuerpo | ConvertTo-Json -Depth 20 -Compress); pendiente = $pendiente } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $prueba 'control.json'), $control, (New-Object Text.UTF8Encoding $false))
}

function Eventos() {
    $log = Join-Path $prueba 'envios.log'
    if (-not (Test-Path $log)) { return @() }
    # El transporte de prueba puede estar escribiendo: si el archivo está tomado, se reintenta.
    for ($i = 1; ; $i++) {
        try { $lineas = [IO.File]::ReadAllLines($log, [Text.Encoding]::UTF8); break }
        catch { if ($i -ge 50) { throw }; Start-Sleep -Milliseconds 20 }
    }
    @($lineas | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Envios() { @(Eventos | Where-Object evento -eq 'envio') }

function Limpiar-Log() { Remove-Item (Join-Path $prueba 'envios.log') -ErrorAction SilentlyContinue }

$script:textoAtajo = 'texto de prueba del atajo'
$script:control = 'valor de control del portapapeles'
$script:reintentos = 0

# Dispara un atajo desde el conductor (otro proceso) y devuelve lo que este observó. Afirma foco y selección.
# Si transforms avisa que no hay texto seleccionado, su Ctrl+C no llegó a copiar porque otro proceso (el servicio del
# portapapeles de Windows) tenía el portapapeles abierto; en ese camino no envía nada ni toca el texto, así que se
# repite el disparo hasta dos veces. Cada repetición se cuenta en el resumen.
function Disparar([Diagnostics.Process]$transforms, [string]$atajo, [string]$accion = 'atajo', [int]$esperaMs = 4000, [string]$atajo2 = '') {
    for ($intento = 1; ; $intento++) {
        $script:control = 'control-' + (Aleatorio)
        $plan = @{ atajo = $atajo; atajo2 = $atajo2; texto = $textoAtajo; portapapeles = $control; accion = $accion
            log = (Join-Path $prueba 'envios.log'); pid = $transforms.Id; esperaMs = $esperaMs } | ConvertTo-Json
        $rutaPlan = Join-Path $prueba 'plan.json'
        $rutaResultado = Join-Path $prueba 'resultado.json'
        Remove-Item $rutaResultado -ErrorAction SilentlyContinue
        [IO.File]::WriteAllText($rutaPlan, $plan, (New-Object Text.UTF8Encoding $false))
        $r = Correr-Ahk @((Join-Path $PSScriptRoot 'atajo\conductor.ahk'), $rutaPlan, $rutaResultado) 30000
        Afirmar ($r.Codigo -eq 0) "el conductor falló: $($r.Errores)"
        $res = Get-Content $rutaResultado -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:ultimoAtajo = $res
        Afirmar ($res.activa -eq 1 -and $res.foco -eq 1 -and $res.seleccion -eq 1) "la ventana de prueba no tuvo foco o selección (activa=$($res.activa) foco=$($res.foco) selección=$($res.seleccion)): hace falta la sesión de escritorio sin otra ventana que robe el foco"
        $errores = Join-Path $prueba 'errores.log'
        if (Test-Path $errores) { throw "transforms registro un error: $(Get-Content $errores -Raw)" }
        $sinCopia = @($res.avisos | Where-Object { $_ -like 'No hay texto seleccionado*' }).Count -and $res.textoFinal -ceq $textoAtajo
        if (-not $sinCopia -or $intento -ge 3) { return $res }
        $script:reintentos++
        Start-Sleep -Milliseconds 500
    }
}

function Afirmar-SinCambios($res, [string]$que) {
    Igual $textoAtajo $res.textoFinal "$que, texto de la ventana"
    Igual $control $res.portapapeles "$que, portapapeles"
}

function Afirmar-Pegado($res, [string]$esperado, [string]$que) {
    Igual $esperado $res.textoFinal "$que, texto de la ventana"
    Igual $control $res.portapapeles "$que, portapapeles restaurado"
}

# Compara el envío que recibió el transporte con lo que imprime la entrada sin red para el mismo transform y texto.
# El valor del encabezado de la clave tiene que ser el SHA256 de la clave esperada; se lo cambia por <clave> para comparar.
function Afirmar-IgualSinRed($envio, [string]$transform, [string]$claveEsperada, [string]$carpeta = $raiz) {
    $sinRed = Pedido-SinRed $transform $textoAtajo $carpeta
    Igual 0 $sinRed.Codigo "entrada sin red de [$transform] ($($sinRed.Errores))"
    Igual 'POST' $envio.metodo "método de [$transform]"
    Igual $sinRed.Url $envio.url "URL de [$transform]"
    $hash = Sha256 $claveEsperada
    $normalizados = foreach ($e in $envio.encabezados) {
        $v = $e[1]
        if ($e[0] -eq 'x-api-key') {
            Afirmar ($v -ceq "sha256:$hash") "x-api-key de [$transform] no es la clave esperada"
            $v = '<clave>'
        } elseif ($e[0] -eq 'Authorization') {
            Afirmar ($v -ceq "Bearer sha256:$hash") "Authorization de [$transform] no es 'Bearer ' seguido de la clave esperada"
            $v = 'Bearer <clave>'
        }
        "$($e[0]): $v"
    }
    $esperados = foreach ($e in $sinRed.Encabezados) { "$($e[0]): $($e[1])" }
    Igual ($esperados -join ' | ') ($normalizados -join ' | ') "encabezados de [$transform]"
    Igual $sinRed.Cuerpo $envio.cuerpo "cuerpo de [$transform]"
    Igual 0 $envio.redirecciones "redirecciones activas en el transporte de [$transform]"
}

function Respuesta-Anthropic([string]$texto = 'RESULTADO DE PRUEBA', [string]$stop = 'end_turn') {
    @{ id = 'msg_prueba'; type = 'message'; role = 'assistant'; stop_reason = $stop
        content = @(@{ type = 'text'; text = $texto }); usage = @{ input_tokens = 10; output_tokens = 5 } }
}

# --- Preparación -------------------------------------------------------------------------------------------------

$ahk = Buscar-AutoHotkey
$rutaLocal = Join-Path $raiz 'config.local.ini'
if (Test-Path $rutaLocal) { throw "Este checkout tiene config.local.ini; las pruebas escriben uno propio. Movelo antes de correrlas: $rutaLocal" }
$otras = @(Get-CimInstance Win32_Process -Filter "Name like 'AutoHotkey%'" | Where-Object { $_.CommandLine -match 'transforms\.ahk|envoltorio\.ahk' })
if ($otras.Count) { throw "Hay una instancia de transforms corriendo (PID $($otras.ProcessId -join ', ')); cerrala antes de correr las pruebas." }

$script:procesos = New-Object System.Collections.Generic.List[object]
$temporal = Join-Path ([IO.Path]::GetTempPath()) ('transforms-pruebas-' + (Aleatorio))
$prueba = Join-Path $temporal 'atajo'
New-Item -ItemType Directory $prueba -Force | Out-Null
$estadoClave = Leer-EstadoClave
$salidas = Join-Path $PSScriptRoot 'salidas'
$salidasGuardadas = Join-Path $temporal 'salidas'
$envOriginal = $env:TRANSFORMS_API_KEY
$creoLocal = $false

try {
    if (Test-Path $salidas) { Move-Item $salidas $salidasGuardadas }
    $claveA = Nuevo-Centinela 'anthropic'
    Poner-Clave $claveA

    # --- Entrada sin red ---------------------------------------------------------------------------------------

    Prueba 'sin red: cada valor de thinking y fallbacks da su campo y su encabezado' {
        foreach ($thinking in 'auto', 'adaptive', 'between_tools', 'disabled') {
            foreach ($fallbacks in 'default', 'off') {
                $dir = Nueva-Raiz "[general]`r`nthinking=$thinking`r`nfallbacks=$fallbacks`r`n"
                $p = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
                Igual 0 $p.Codigo "código con thinking=$thinking fallbacks=$fallbacks ($($p.Errores))"
                $c = $p.Cuerpo | ConvertFrom-Json
                if ($thinking -eq 'auto') { Afirmar (-not ($c.PSObject.Properties.Name -contains 'thinking')) 'thinking=auto no debe mandar el campo' }
                else { Igual $thinking $c.thinking.type "thinking.type con thinking=$thinking" }
                if ($fallbacks -eq 'default') {
                    Igual 'default' $c.fallbacks "fallbacks con fallbacks=default"
                    Igual 'server-side-fallback-2026-07-01' (Encabezado $p 'anthropic-beta') 'anthropic-beta con fallbacks=default'
                } else {
                    Afirmar (-not ($c.PSObject.Properties.Name -contains 'fallbacks')) 'fallbacks=off no debe mandar el campo'
                    Afirmar ($null -eq (Encabezado $p 'anthropic-beta')) 'fallbacks=off no debe mandar anthropic-beta'
                }
                Igual 'claude-sonnet-5-5' $c.model 'model'
                Igual 'medium' $c.output_config.effort 'effort'
                Igual 8000 $c.max_tokens 'max_tokens'
                Igual 'https://api.anthropic.com/v1/messages' $p.Url 'URL'
                Igual '<clave>' (Encabezado $p 'x-api-key') 'x-api-key sin la clave'
            }
        }
    }

    Prueba 'sin red: un valor desconocido de thinking, fallbacks o provider no produce pedido y nombra la clave' {
        foreach ($k in 'thinking', 'fallbacks', 'provider') {
            $dir = Nueva-Raiz "[general]`r`n$k=raro`r`n"
            $p = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
            Igual 3 $p.Codigo "código con $k=raro"
            Igual '' $p.Salida "salida con $k=raro"
            Afirmar ($p.Errores -match [regex]::Escape("$k=raro")) "el mensaje no nombra $k=raro: $($p.Errores)"
        }
    }

    Prueba 'sin red: fusión por clave (clave local que pisa, sección local nueva, sección base intacta)' {
        $dir = Nueva-Raiz "[general]`r`nmodel=modelo-local`r`n[pulir]`r`nlabel=Corrigiendo`r`n[nueva]`r`nhotkey=^!F7`r`nprompt=ingles-a-espanol.md`r`nlabel=Nueva`r`n"
        $pulir = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
        Igual 0 $pulir.Codigo "pulir ($($pulir.Errores))"
        $c = $pulir.Cuerpo | ConvertFrom-Json
        Igual 'modelo-local' $c.model 'model de pulir (pisado en [general] local)'
        Igual 'medium' $c.output_config.effort 'effort de pulir (de config.ini)'
        Igual 'between_tools' $c.thinking.type 'thinking de pulir (de config.ini)'
        $promptPulir = (Get-Content (Join-Path $raiz 'prompts\pulir-espanol.md') -Raw -Encoding UTF8).Trim()
        Afirmar ($c.system[0].text.EndsWith($promptPulir)) 'pulir perdió su prompt de config.ini al fusionar [pulir]'
        $nueva = Pedido-SinRed 'nueva' 'Texto de prueba.' $dir
        Igual 0 $nueva.Codigo "sección nueva del local ($($nueva.Errores))"
        $c = $nueva.Cuerpo | ConvertFrom-Json
        $promptEspanol = (Get-Content (Join-Path $raiz 'prompts\ingles-a-espanol.md') -Raw -Encoding UTF8).Trim()
        Afirmar ($c.system[0].text.EndsWith($promptEspanol)) 'la sección nueva no usa su prompt'
        Igual 'modelo-local' $c.model 'model de la sección nueva'
        $espanol = Pedido-SinRed 'espanol' 'Texto de prueba.' $dir
        Igual 0 $espanol.Codigo "sección solo de config.ini ($($espanol.Errores))"
        Igual 'modelo-local' ($espanol.Cuerpo | ConvertFrom-Json).model 'model de espanol'
    }

    Prueba 'sin red: un transform que hereda y otro con valores propios' {
        $dir = Nueva-Raiz "[general]`r`neffort=high`r`nmax_tokens=16000`r`n[agente]`r`neffort=low`r`n"
        $pulir = (Pedido-SinRed 'pulir' 'Texto de prueba.' $dir).Cuerpo | ConvertFrom-Json
        $agente = (Pedido-SinRed 'agente' 'Texto de prueba.' $dir).Cuerpo | ConvertFrom-Json
        Igual 'high' $pulir.output_config.effort 'effort de pulir (hereda)'
        Igual 16000 $pulir.max_tokens 'max_tokens de pulir (hereda)'
        Igual 'low' $agente.output_config.effort 'effort de agente (propio)'
        Igual 16000 $agente.max_tokens 'max_tokens de agente (hereda)'
    }

    Prueba 'sin red: config.local.ini con BOM se lee igual' {
        $dir = Nueva-Raiz "[general]`r`nmodel=modelo-con-bom`r`n" -ConBom
        Igual 'modelo-con-bom' ((Pedido-SinRed 'pulir' 'Texto de prueba.' $dir).Cuerpo | ConvertFrom-Json).model 'model'
    }

    Prueba 'sin red: un transform que no existe sale 2' {
        $p = Pedido-SinRed 'no-existe'
        Igual 2 $p.Codigo 'código'
        Igual '' $p.Salida 'salida'
    }

    Prueba 'sin red: provider=openai da la URL, el cuerpo y los encabezados de Responses para cada effort' {
        foreach ($effort in 'none', 'low', 'medium', 'high') {
            $dir = Nueva-Raiz "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=$effort`r`nmax_tokens=16000`r`n"
            $p = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
            Igual 0 $p.Codigo "código con effort=$effort ($($p.Errores))"
            Igual 'https://api.openai.com/v1/responses' $p.Url 'URL'
            Igual 'Content-Type: application/json | Authorization: Bearer <clave>' (($p.Encabezados | ForEach-Object { $_ -join ': ' }) -join ' | ') 'encabezados'
            $c = $p.Cuerpo | ConvertFrom-Json
            Igual 'input,instructions,max_output_tokens,model,reasoning,store' (($c.PSObject.Properties.Name | Sort-Object) -join ',') 'campos del cuerpo'
            Igual 'gpt-prueba' $c.model 'model'
            Igual $effort $c.reasoning.effort 'reasoning.effort'
            Igual 16000 $c.max_output_tokens 'max_output_tokens'
            Igual 'Texto de prueba.' $c.input 'input'
            $promptPulir = (Get-Content (Join-Path $raiz 'prompts\pulir-espanol.md') -Raw -Encoding UTF8).Trim()
            Afirmar ($c.instructions.EndsWith($promptPulir)) 'instructions no es el prompt del transform'
            Afirmar ($p.Cuerpo.Contains('"store":false')) 'store no va como false de JSON'
        }
    }

    Prueba 'sin red: con provider=openai thinking y fallbacks no cambian el pedido' {
        $base = $null
        foreach ($thinking in 'auto', 'adaptive', 'between_tools', 'disabled') {
            foreach ($fallbacks in 'default', 'off') {
                $dir = Nueva-Raiz "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`nthinking=$thinking`r`nfallbacks=$fallbacks`r`n"
                $p = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
                Igual 0 $p.Codigo "código con thinking=$thinking fallbacks=$fallbacks ($($p.Errores))"
                $todo = $p.Salida
                if ($null -eq $base) { $base = $todo } else { Igual $base $todo "pedido con thinking=$thinking fallbacks=$fallbacks" }
            }
        }
    }

    # --- Respuestas ----------------------------------------------------------------------------------------------

    $cfgAnthropic = @{ provider = 'anthropic'; model = 'modelo-prueba'; effort = 'medium'; thinking = 'adaptive'; fallbacks = 'default'; max_tokens = '8000'; timeout_s = '60' }
    function Correr-Respuestas($casos) {
        $rutaCasos = Join-Path $temporal 'respuestas.json'
        $rutaResultado = Join-Path $temporal 'respuestas-resultado.json'
        $lista = foreach ($c in $casos) { @{ nombre = $c.nombre; cfg = $c.cfg; estado = $c.estado; cuerpo = ($c.cuerpo | ConvertTo-Json -Depth 20 -Compress) } }
        [IO.File]::WriteAllText($rutaCasos, (ConvertTo-Json @($lista) -Depth 20), (New-Object Text.UTF8Encoding $false))
        Remove-Item $rutaResultado -ErrorAction SilentlyContinue
        $r = Correr-Ahk @((Join-Path $PSScriptRoot 'respuestas.ahk'), $rutaCasos, $rutaResultado)
        Afirmar ($r.Codigo -eq 0) "respuestas.ahk falló: $($r.Errores)"
        $porNombre = @{}
        foreach ($x in (Get-Content $rutaResultado -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            Igual 1 $x.envios "envíos del caso $($x.nombre)"
            $porNombre[$x.nombre] = $x
        }
        $porNombre
    }

    Prueba 'respuestas de Anthropic: max_tokens, refusal y sin texto no dan texto; razonamiento y texto dan solo el texto' {
        $casos = @(
            @{ nombre = 'texto'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = @(
                @{ type = 'thinking'; thinking = 'pienso'; signature = 'x' }, @{ type = 'text'; text = 'Hola' }, @{ type = 'text'; text = ' mundo' }) } },
            @{ nombre = 'max_tokens'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'max_tokens'; content = @(@{ type = 'text'; text = 'cortado' }) } },
            @{ nombre = 'refusal'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'refusal'; content = @(@{ type = 'text'; text = 'no' }) } },
            @{ nombre = 'vacía'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = @(@{ type = 'thinking'; thinking = 'solo pienso'; signature = 'x' }) } }
        )
        $r = Correr-Respuestas $casos
        Igual 'Hola mundo' $r['texto'].texto 'texto con bloques de razonamiento y de texto'
        foreach ($n in 'max_tokens', 'refusal', 'vacía') {
            Afirmar ($null -eq $r[$n].texto) "la respuesta $n produjo texto para pegar"
            Afirmar ($r[$n].error) "la respuesta $n no dio un motivo"
        }
        Afirmar ($r['max_tokens'].error -match 'max_tokens') "motivo de max_tokens: $($r['max_tokens'].error)"
        Afirmar ($r['refusal'].error -match 'refusal') "motivo de refusal: $($r['refusal'].error)"
    }

    $cfgOpenAI = @{ provider = 'openai'; model = 'gpt-prueba'; effort = 'low'; thinking = 'auto'; fallbacks = 'off'; max_tokens = '8000'; timeout_s = '60' }
    function Mensaje([string[]]$textos, [string]$fase) {
        $m = @{ type = 'message'; role = 'assistant'; content = @($textos | ForEach-Object { @{ type = 'output_text'; text = $_ } }) }
        if ($fase) { $m.phase = $fase }
        $m
    }

    Prueba 'respuestas de OpenAI: el texto sale solo de los mensajes finales y completos' {
        $casos = @(
            @{ nombre = 'dos partes'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(Mensaje @('Hola', ' mundo')) } },
            @{ nombre = 'razonamiento'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(
                @{ type = 'reasoning'; summary = @(@{ type = 'summary_text'; text = 'pienso' }) }, (Mensaje @('Solo esto'))) } },
            @{ nombre = 'comentario'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(
                (Mensaje @('Voy a corregirlo.') 'commentary'), (Mensaje @('Texto final') 'final_answer')) } },
            @{ nombre = 'sin fase'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(Mensaje @('Sin fase')) } },
            @{ nombre = 'incompleta con texto'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'incomplete'; incomplete_details = @{ reason = 'max_output_tokens' }; output = @(Mensaje @('cortad')) } },
            @{ nombre = 'incompleta sin texto'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'incomplete'; incomplete_details = @{ reason = 'max_output_tokens' }; output = @(
                @{ type = 'reasoning'; summary = @() }) } },
            @{ nombre = 'refusal'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(
                @{ type = 'message'; role = 'assistant'; content = @(@{ type = 'refusal'; refusal = 'No puedo.' }) }) } },
            @{ nombre = 'failed'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'failed'; error = @{ code = 'server_error'; message = 'Fallo interno.' }; output = @() } },
            @{ nombre = 'sin texto'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(@{ type = 'reasoning'; summary = @() }) } }
        )
        $r = Correr-Respuestas $casos
        Igual 'Hola mundo' $r['dos partes'].texto 'dos partes output_text'
        Igual 'Solo esto' $r['razonamiento'].texto 'item de razonamiento antes del mensaje'
        Igual 'Texto final' $r['comentario'].texto 'comentario y respuesta final'
        Igual 'Sin fase' $r['sin fase'].texto 'mensaje sin fase'
        foreach ($n in 'incompleta con texto', 'incompleta sin texto', 'refusal', 'failed', 'sin texto') {
            Afirmar ($null -eq $r[$n].texto) "la respuesta '$n' produjo texto para pegar"
            Afirmar ($r[$n].error) "la respuesta '$n' no dio un motivo"
        }
        Afirmar ($r['incompleta con texto'].error -match 'max_output_tokens') "motivo de incomplete: $($r['incompleta con texto'].error)"
        Afirmar ($r['refusal'].error -match 'refusal') "motivo de refusal: $($r['refusal'].error)"
        Afirmar ($r['failed'].error -match 'failed') "motivo de failed: $($r['failed'].error)"
    }

    Prueba 'respuestas de OpenAI: 401, 429 por falta de crédito y 429 por ritmo tienen cada uno su aviso' {
        $cobro = @(@{ nombre = 'tipo insufficient_quota'; error = @{ type = 'insufficient_quota'; code = 'insufficient_quota'; message = 'x' } })
        foreach ($codigo in 'credit_balance_exhausted', 'project_spend_limit_exceeded', 'organization_spend_limit_exceeded', 'organization_usage_limit_exceeded') {
            $cobro += @{ nombre = "código $codigo"; error = @{ type = 'invalid_request_error'; code = $codigo; message = 'x' } }
        }
        $casos = @(
            @{ nombre = '401'; cfg = $cfgOpenAI; estado = 401; cuerpo = @{ error = @{ type = 'invalid_request_error'; code = 'invalid_api_key'; message = 'Incorrect API key provided.' } } },
            @{ nombre = 'ritmo'; cfg = $cfgOpenAI; estado = 429; cuerpo = @{ error = @{ type = 'requests'; code = 'rate_limit_exceeded'; message = 'Rate limit reached.' } } }
        ) + @($cobro | ForEach-Object { @{ nombre = $_.nombre; cfg = $cfgOpenAI; estado = 429; cuerpo = @{ error = $_.error } } })
        $r = Correr-Respuestas $casos
        $avisoCobro = $r['tipo insufficient_quota'].error
        foreach ($c in $cobro) { Igual $avisoCobro $r[$c.nombre].error "aviso de $($c.nombre)" }
        Afirmar ($r['401'].error -match '401') "aviso de 401: $($r['401'].error)"
        Afirmar ($r['ritmo'].error -match '429') "aviso de 429 por ritmo: $($r['ritmo'].error)"
        Afirmar ($avisoCobro -match '429' -and $avisoCobro -match 'platform\.openai\.com') "aviso de 429 por crédito: $avisoCobro"
        Afirmar ((@($r['401'].error, $r['ritmo'].error, $avisoCobro) | Sort-Object -Unique).Count -eq 3) 'los tres avisos tienen que ser distintos'
        foreach ($n in $r.Keys) { Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar" }
    }

    Prueba 'respuestas de OpenAI: solo final_answer o sin fase es la respuesta final, y una parte output_text sin texto no pega nada' {
        $sinTexto = @{ type = 'message'; role = 'assistant'; content = @(@{ type = 'output_text'; text = 'parcial' }, @{ type = 'output_text' }) }
        $casos = @(
            @{ nombre = 'fase desconocida y final'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(
                (Mensaje @('Borrador. ') 'otra_fase'), (Mensaje @('Texto final') 'final_answer')) } },
            @{ nombre = 'solo fase desconocida'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(Mensaje @('Borrador') 'otra_fase') } },
            @{ nombre = 'parte sin texto'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @($sinTexto) } }
        )
        $r = Correr-Respuestas $casos
        Igual 'Texto final' $r['fase desconocida y final'].texto 'mensaje de fase desconocida antes de la respuesta final'
        foreach ($n in 'solo fase desconocida', 'parte sin texto') {
            Afirmar ($null -eq $r[$n].texto) "la respuesta '$n' produjo texto para pegar: [$($r[$n].texto)]"
            Afirmar ($r[$n].error) "la respuesta '$n' no dio un motivo"
        }
        Afirmar ($r['parte sin texto'].error -match 'output_text') "motivo de la parte sin texto: $($r['parte sin texto'].error)"
    }

    # La respuesta de una clave rechazada puede citar parte de la clave: el aviso de 401 y 403 no muestra el mensaje del
    # proveedor. El mensaje de prueba lleva un texto que no puede aparecer en el aviso.
    Prueba 'respuestas: 401 y 403 avisan su motivo sin el mensaje del proveedor' {
        $citado = 'clave-citada-' + (Aleatorio)
        $casos = foreach ($estado in 401, 403) {
            @{ nombre = "Anthropic $estado"; cfg = $cfgAnthropic; estado = $estado; cuerpo = @{ type = 'error'; error = @{ type = 'authentication_error'; message = "invalid x-api-key $citado" } } }
            @{ nombre = "OpenAI $estado"; cfg = $cfgOpenAI; estado = $estado; cuerpo = @{ error = @{ type = 'invalid_request_error'; code = 'invalid_api_key'; message = "Incorrect API key provided: $citado" } } }
        }
        $r = Correr-Respuestas @($casos)
        foreach ($n in $r.Keys) {
            Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar"
            Afirmar ($r[$n].error -match ($n -split ' ')[1]) "el aviso de $n no nombra el estado: $($r[$n].error)"
            Afirmar (-not $r[$n].error.Contains($citado)) "el aviso de $n muestra el mensaje del proveedor"
        }
    }

    Prueba 'respuestas: el transporte no sigue redirecciones y un 3xx avisa su motivo sin pegar' {
        $casos = foreach ($estado in 301, 302, 307, 308) {
            @{ nombre = "Anthropic $estado"; cfg = $cfgAnthropic; estado = $estado; cuerpo = @{} }
            @{ nombre = "OpenAI $estado"; cfg = $cfgOpenAI; estado = $estado; cuerpo = @{} }
        }
        $r = Correr-Respuestas @($casos)
        foreach ($n in $r.Keys) {
            Igual 0 $r[$n].redirecciones "redirecciones activas en el transporte con $n"
            Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar"
            Afirmar ($r[$n].error -match ($n -split ' ')[1] -and $r[$n].error -match 'redirecci') "aviso de $n`: $($r[$n].error)"
        }
    }

    # --- tests\probar.ps1 ----------------------------------------------------------------------------------------

    # Sustituto de Invoke-RestMethod, definido en el ámbito que llama a probar.ps1: guarda el pedido (con la clave
    # cambiada por su SHA256) y devuelve una respuesta del proveedor de la URL para que el script termine, o el JSON de
    # $respuestaDePrueba.Json si una prueba lo puso.
    $capturasDePrueba = New-Object System.Collections.Generic.List[object]
    $respuestaDePrueba = @{ Json = $null }
    function Invoke-RestMethod {
        param($Method, $Uri, $Headers, $ContentType, $Body, $TimeoutSec)
        $encabezados = @{}
        foreach ($n in $Headers.Keys) {
            $v = $Headers[$n]
            if ($n -eq 'x-api-key') { $v = 'sha256:' + (Sha256 $v) }
            elseif ($n -eq 'Authorization') {
                if ($v.StartsWith('Bearer ', [StringComparison]::Ordinal)) { $v = 'Bearer sha256:' + (Sha256 $v.Substring(7)) } else { $v = 'sha256:' + (Sha256 $v) }
            }
            $encabezados[$n] = $v
        }
        $capturasDePrueba.Add([pscustomobject]@{ Uri = $Uri; Encabezados = $encabezados; ContentType = $ContentType
            Cuerpo = [Text.Encoding]::UTF8.GetString($Body) })
        if ($respuestaDePrueba.Json) {
            $respuestaDePrueba.Json | ConvertFrom-Json
        } elseif ($Uri -like 'https://api.openai.com/*') {
            [pscustomobject]@{ status = 'completed'; output = @([pscustomobject]@{ type = 'message'; content = @([pscustomobject]@{ type = 'output_text'; text = 'salida de prueba' }) })
                usage = [pscustomobject]@{ input_tokens = 10; output_tokens = 5; input_tokens_details = [pscustomobject]@{ cached_tokens = 0 } } }
        } else {
            [pscustomobject]@{ content = @([pscustomobject]@{ type = 'text'; text = 'salida de prueba' }); stop_reason = 'end_turn'
                usage = [pscustomobject]@{ input_tokens = 10; output_tokens = 5; cache_read_input_tokens = 0; cache_creation_input_tokens = 0 } }
        }
    }

    $casosCorto = Join-Path $temporal 'casos-corto'
    New-Item -ItemType Directory (Join-Path $casosCorto 'pulir-espanol') -Force | Out-Null
    $textoCorto = 'eh bueno, este, mandale el informe a juan'
    [IO.File]::WriteAllText((Join-Path $casosCorto 'pulir-espanol\corto.txt'), $textoCorto, (New-Object Text.UTF8Encoding $false))
    $probar = Join-Path $PSScriptRoot 'probar.ps1'

    function Comparar-ConSinRed($captura, [string]$texto, [string[]]$quitarCuerpo, [string[]]$quitarEncabezados, [string]$clave) {
        $sinRed = Pedido-SinRed 'pulir' $texto
        Igual 0 $sinRed.Codigo "entrada sin red ($($sinRed.Errores))"
        Igual $sinRed.Url $captura.Uri 'URL'
        Igual (Canonico (Sin-Claves ($sinRed.Cuerpo | ConvertFrom-Json) $quitarCuerpo)) (Canonico (Sin-Claves ($captura.Cuerpo | ConvertFrom-Json) $quitarCuerpo)) 'cuerpo'
        $esperados = @{}
        foreach ($e in $sinRed.Encabezados) { if ($quitarEncabezados -notcontains $e[0]) { $esperados[$e[0]] = $e[1] } }
        $obtenidos = @{}
        foreach ($n in $captura.Encabezados.Keys) { if ($quitarEncabezados -notcontains $n) { $obtenidos[$n] = $captura.Encabezados[$n] } }
        Igual (Canonico $esperados) (Canonico $obtenidos) 'encabezados'
        if ($captura.Encabezados.ContainsKey('Authorization')) { Igual ('Bearer sha256:' + (Sha256 $clave)) $captura.Encabezados['Authorization'] 'Authorization' }
        else { Igual ('sha256:' + (Sha256 $clave)) $captura.Encabezados['x-api-key'] 'SHA256 de x-api-key' }
    }

    Prueba 'probar.ps1: cada combinación de thinking y fallbacks arma el pedido de la entrada sin red' {
        try {
            foreach ($thinking in 'auto', 'adaptive', 'between_tools', 'disabled') {
                foreach ($fallbacks in 'default', 'off') {
                    Escribir-LocalDelCheckout "[general]`r`nthinking=$thinking`r`nfallbacks=$fallbacks`r`n"; $script:creoLocal = $true
                    $capturasDePrueba.Clear()
                    & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
                    Igual 1 $capturasDePrueba.Count "envíos con thinking=$thinking fallbacks=$fallbacks"
                    Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('system', 'messages') @('x-api-key', 'content-type') $claveA
                    Igual $textoCorto (($capturasDePrueba[0].Cuerpo | ConvertFrom-Json).messages[0].content) 'texto del caso'
                }
            }
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # LeerIni usa Map, que distingue mayúsculas: una sección [General] o una clave Model= del local no pisan [general]
    # ni model. probar.ps1 tiene que fusionar igual.
    Prueba 'probar.ps1: [General] y Model= del config.local.ini se fusionan como en la entrada sin red' {
        try {
            foreach ($local in "[General]`r`nmodel=modelo-seccion`r`n", "[general]`r`nModel=modelo-clave`r`n") {
                $que = ($local -split "`r`n")[0..1] -join ' '
                Escribir-LocalDelCheckout $local; $script:creoLocal = $true
                $capturasDePrueba.Clear()
                & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
                Igual 1 $capturasDePrueba.Count "envíos con $que"
                Igual 'claude-sonnet-5-5' (($capturasDePrueba[0].Cuerpo | ConvertFrom-Json).model) "model de probar.ps1 con $que"
                Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('system', 'messages') @('x-api-key', 'content-type') $claveA
            }
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    Prueba 'probar.ps1: sin -Casos usa tests\casos, con un envío por caso' {
        $capturasDePrueba.Clear()
        & $probar -Solo pulir-espanol | Out-Null
        Igual (@(Get-ChildItem (Join-Path $PSScriptRoot 'casos\pulir-espanol') -Filter *.txt).Count) $capturasDePrueba.Count 'envíos'
    }

    Prueba 'probar.ps1: la clave del registro gana a la del entorno de la consola' {
        $env:TRANSFORMS_API_KEY = Nuevo-Centinela 'anthropic'
        try {
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual ('sha256:' + (Sha256 $claveA)) $capturasDePrueba[0].Encabezados['x-api-key'] 'SHA256 de x-api-key'
        } finally { $env:TRANSFORMS_API_KEY = $envOriginal }
    }

    $claveO = Nuevo-Centinela 'openai'
    Prueba 'probar.ps1: con provider=openai arma el pedido de la entrada sin red' {
        try {
            Escribir-LocalDelCheckout "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`n"; $script:creoLocal = $true
            Poner-Clave $claveO
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos'
            Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('instructions', 'input') @('Authorization', 'Content-Type') $claveO
            Igual $textoCorto (($capturasDePrueba[0].Cuerpo | ConvertFrom-Json).input) 'texto del caso'
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    Prueba 'probar.ps1: con OpenAI guarda solo el texto de la respuesta final y nada si una parte output_text no tiene texto' {
        $uso = '"usage":{"input_tokens":10,"output_tokens":5,"input_tokens_details":{"cached_tokens":0}}'
        $casos = @(
            @{ Que = 'fase desconocida y final'; Esperado = 'Texto final'
                Json = '{"status":"completed","output":[{"type":"message","phase":"otra_fase","content":[{"type":"output_text","text":"Borrador. "}]},{"type":"message","phase":"final_answer","content":[{"type":"output_text","text":"Texto final"}]}],' + $uso + '}' },
            @{ Que = 'parte sin texto'; Esperado = ''
                Json = '{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"parcial"},{"type":"output_text"}]}],' + $uso + '}' }
        )
        $salida = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.txt'
        try {
            Escribir-LocalDelCheckout "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`n"; $script:creoLocal = $true
            Poner-Clave $claveO
            foreach ($c in $casos) {
                $respuestaDePrueba.Json = $c.Json
                $capturasDePrueba.Clear()
                Remove-Item $salida -ErrorAction SilentlyContinue
                & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
                Igual 1 $capturasDePrueba.Count "envíos con $($c.Que)"
                Igual $c.Esperado ([IO.File]::ReadAllText($salida)) "salida guardada con $($c.Que)"
            }
        } finally { $respuestaDePrueba.Json = $null; Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Con -ArchivoClave el archivo lleva solo el comienzo que define a cada proveedor (sk-ant-, sk-) o un texto sin
    # forma de clave: alcanza para la regla y no se guarda en disco nada parecido a una clave.
    Prueba 'probar.ps1: guarda de proveedor, sin envíos con la clave del registro ni con -ArchivoClave' {
        $archivo = Join-Path $temporal 'clave.txt'
        $casosGuarda = @(
            @{ Que = 'clave de Anthropic con provider=openai'; Provider = 'openai'; Registro = $claveA; Archivo = 'sk-ant-' },
            @{ Que = 'clave de OpenAI con provider=anthropic'; Provider = 'anthropic'; Registro = $claveO; Archivo = 'sk-' },
            @{ Que = 'clave de forma desconocida'; Provider = 'anthropic'; Registro = (Nuevo-Centinela 'desconocida'); Archivo = 'sin-forma-de-clave' },
            @{ Que = 'clave de Anthropic, un espacio y una de OpenAI'; Provider = 'anthropic'; Registro = "$claveA $claveO"; Archivo = 'sk-ant-x sk-x' },
            @{ Que = 'clave de OpenAI, un salto de línea y una de Anthropic'; Provider = 'openai'; Registro = "$claveO`n$claveA"; Archivo = "sk-x`nsk-ant-x" }
        )
        try {
            foreach ($c in $casosGuarda) {
                Escribir-LocalDelCheckout "[general]`r`nprovider=$($c.Provider)`r`nmodel=modelo-prueba`r`n"; $script:creoLocal = $true
                Poner-Clave $c.Registro
                $capturasDePrueba.Clear()
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 0 $capturasDePrueba.Count "envíos con $($c.Que) del registro"
                Afirmar $fallo "probar.ps1 no falló con $($c.Que) del registro"
                [IO.File]::WriteAllText($archivo, $c.Archivo, (New-Object Text.UTF8Encoding $false))
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto -ArchivoClave $archivo | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 0 $capturasDePrueba.Count "envíos con $($c.Que) de -ArchivoClave"
                Afirmar $fallo "probar.ps1 no falló con $($c.Que) de -ArchivoClave"
                if ($c.Provider -eq 'openai') { Afirmar ($fallo -match 'Anthropic' -and $fallo -match 'OpenAI') "el motivo no nombra a los dos proveedores: $fallo" }
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal, $archivo -ErrorAction SilentlyContinue }
    }

    # --- Recorrido del atajo -------------------------------------------------------------------------------------

    $referencia = @{}
    Prueba "atajo: referencia de $commitBase, un envío por invocación" {
        $zip = Join-Path $temporal 'base.zip'
        $dirBase = Join-Path $temporal 'base'
        git -C $raiz archive --format=zip -o $zip $commitBase
        Afirmar ($LASTEXITCODE -eq 0) "git archive $commitBase falló"
        Expand-Archive $zip $dirBase
        $ruta = Join-Path $dirBase 'transforms.ahk'
        $fuente = [IO.File]::ReadAllText($ruta)
        $original = 'Http := ComObject("WinHttp.WinHttpRequest.5.1")'
        Afirmar ($fuente.Contains($original)) "transforms.ahk de $commitBase no crea el objeto WinHttp como se esperaba"
        $fuente = $fuente.Replace($original, 'Http := TransportePrueba()')
        $fuente += "`r`n#Include $(Join-Path $PSScriptRoot 'atajo\transporte-prueba.ahk')`r`nFileAppend(`"listo`", EnvGet(`"TRANSFORMS_PRUEBA_DIR`") `"\listo`", `"UTF-8-RAW`")`r`n"
        [IO.File]::WriteAllText($ruta, $fuente, (New-Object Text.UTF8Encoding $false))
        Limpiar-Log
        $p = Arrancar-Transforms $ruta
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            foreach ($t in @(@('pulir', '^!e'), @('ingles', '^!s'), @('espanol', '^!d'), @('agente', '^!a'))) {
                $antes = @(Envios).Count
                $res = Disparar $p $t[1]
                $nuevos = @(Envios)
                Igual 1 ($nuevos.Count - $antes) "envíos de [$($t[0])] en $commitBase (avisos: $($res.avisos -join " / "))"
                Afirmar-Pegado $res 'RESULTADO DE PRUEBA' "[$($t[0])] en $commitBase"
                $referencia[$t[0]] = $nuevos[-1]
            }
        } finally { Parar $p }
    }

    $envoltorio = Join-Path $PSScriptRoot 'atajo\envoltorio.ahk'

    Prueba 'atajo: sin config.local.ini el pedido y el contador son los de 11646f1 y los de la entrada sin red' {
        Afirmar ($referencia.Count -eq 4) "falta la referencia de $commitBase"
        Limpiar-Log
        # La clave del entorno del proceso es otra: tiene que ganar la del registro.
        $p = Arrancar-Transforms $envoltorio @{ TRANSFORMS_API_KEY = (Nuevo-Centinela 'anthropic') }
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            foreach ($t in @(@('pulir', '^!e'), @('ingles', '^!s'), @('espanol', '^!d'), @('agente', '^!a'))) {
                $antes = @(Envios).Count
                $res = Disparar $p $t[1]
                $nuevos = @(Envios)
                Igual 1 ($nuevos.Count - $antes) "envíos de [$($t[0])] (avisos: $($res.avisos -join " / "))"
                Afirmar-Pegado $res 'RESULTADO DE PRUEBA' "[$($t[0])]"
                $envio = $nuevos[-1]
                $ref = $referencia[$t[0]]
                Igual $ref.url $envio.url "URL de [$($t[0])] contra $commitBase"
                Igual (($ref.encabezados | ForEach-Object { $_ -join ': ' }) -join ' | ') (($envio.encabezados | ForEach-Object { $_ -join ': ' }) -join ' | ') "encabezados de [$($t[0])] contra $commitBase"
                Igual $ref.cuerpo $envio.cuerpo "cuerpo de [$($t[0])] contra $commitBase"
                Afirmar-IgualSinRed $envio $t[0] $claveA
            }
        } finally { Parar $p }
    }

    Prueba 'atajo: max_tokens, refusal y sin texto dejan el texto y el portapapeles; la clave se relee del registro' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            foreach ($caso in @(@('max_tokens', (Respuesta-Anthropic 'cortado' 'max_tokens')), @('refusal', (Respuesta-Anthropic 'no' 'refusal')),
                    @('sin texto', @{ stop_reason = 'end_turn'; content = @(@{ type = 'thinking'; thinking = 'x'; signature = 'x' }) }))) {
                Poner-Respuesta 200 $caso[1]
                $antes = @(Envios).Count
                $res = Disparar $p '^!e' 'atajo' 1500
                Igual 1 (@(Envios).Count - $antes) "envíos con $($caso[0])"
                Afirmar-SinCambios $res $caso[0]
            }
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $claveNueva = Nuevo-Centinela 'anthropic'
            Poner-Clave $claveNueva
            $res = Disparar $p '^!e'
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'con la clave nueva'
            Igual ('sha256:' + (Sha256 $claveNueva)) (Encabezado (@(Envios)[-1]) 'x-api-key') 'SHA256 de x-api-key después de cambiar el registro'
        } finally { Poner-Clave $claveA; Parar $p }
    }

    Prueba 'atajo: Esc cancela, un pedido pendiente no admite otro y después se puede volver a pegar' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 1
            $res = Disparar $p '^!e' 'esc'
            Igual 1 (@(Envios).Count) 'envíos antes de Esc'
            Igual 1 (@(Eventos | Where-Object evento -eq 'abort').Count) 'Abort al pulsar Esc'
            Afirmar-SinCambios $res 'Esc'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!e') 'RESULTADO DE PRUEBA' 'después de Esc'

            Limpiar-Log
            Poner-Respuesta 200 (Respuesta-Anthropic) 1
            $res = Disparar $p '^!e' 'ocupado' 4000 '^!s'
            Igual 1 $res.enviosDurante 'envíos con otra invocación durante el pedido pendiente'
            Igual 1 (@(Envios).Count) 'envíos en total'
            Afirmar-SinCambios $res 'pedido pendiente cancelado'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!s') 'RESULTADO DE PRUEBA' 'después del pedido pendiente'
        } finally { Parar $p }
    }

    $combinaciones = New-Object System.Collections.Generic.List[object]
    $tecla = 5
    foreach ($thinking in 'auto', 'adaptive', 'between_tools', 'disabled') {
        foreach ($fallbacks in 'default', 'off') {
            $combinaciones.Add(@{ Nombre = "c-$thinking-$fallbacks"; Atajo = "^!{F$tecla}"; Hotkey = "^!F$tecla"; Thinking = $thinking; Fallbacks = $fallbacks })
            $tecla++
        }
    }
    $localAtajo = "; config.local.ini de las pruebas del atajo`r`n[general]`r`nthinking=adaptive`r`nfallbacks=off`r`n[agente]`r`neffort=low`r`n"
    foreach ($c in $combinaciones) {
        $localAtajo += "[$($c.Nombre)]`r`nhotkey=$($c.Hotkey)`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`nthinking=$($c.Thinking)`r`nfallbacks=$($c.Fallbacks)`r`n"
    }
    $desconocidos = @(@('raro-thinking', '^+!F5', '^+!{F5}', 'thinking'), @('raro-fallbacks', '^+!F6', '^+!{F6}', 'fallbacks'), @('raro-provider', '^+!F7', '^+!{F7}', 'provider'))
    foreach ($d in $desconocidos) { $localAtajo += "[$($d[0])]`r`nhotkey=$($d[1])`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`n$($d[3])=raro`r`n" }
    $localAtajo += "[plazo]`r`nhotkey=^+!F8`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`ntimeout_s=1`r`n"

    Prueba 'atajo: con config.local.ini cada combinación de thinking y fallbacks envía una vez lo de la entrada sin red' {
        Escribir-LocalDelCheckout $localAtajo; $script:creoLocal = $true
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $casos = @($combinaciones | ForEach-Object { , @($_.Nombre, $_.Atajo) }) + @(, @('pulir', '^!e')) + @(, @('agente', '^!a'))
            foreach ($t in $casos) {
                $antes = @(Envios).Count
                $res = Disparar $p $t[1]
                $nuevos = @(Envios)
                Igual 1 ($nuevos.Count - $antes) "envíos de [$($t[0])] (avisos: $($res.avisos -join " / "))"
                Afirmar-Pegado $res 'RESULTADO DE PRUEBA' "[$($t[0])]"
                Afirmar-IgualSinRed $nuevos[-1] $t[0] $claveA
            }
            $pulir = @(Envios)[-2].cuerpo | ConvertFrom-Json
            Igual 'adaptive' $pulir.thinking.type 'pulir hereda thinking de [general] local'
            Afirmar (-not ($pulir.PSObject.Properties.Name -contains 'fallbacks')) 'pulir hereda fallbacks=off de [general] local'
            Igual 'low' (@(Envios)[-1].cuerpo | ConvertFrom-Json).output_config.effort 'effort propio de agente'
        } finally { Parar $p }
    }

    Prueba 'atajo: un valor desconocido no envía, avisa nombrando la clave y deja el texto y el portapapeles' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            foreach ($d in $desconocidos) {
                $res = Disparar $p $d[2] 'atajo' 1500
                Igual 0 (@(Envios).Count) "envíos con $($d[3])=raro"
                Afirmar-SinCambios $res "$($d[3])=raro"
                Afirmar (@($res.avisos | Where-Object { $_ -match [regex]::Escape("$($d[3])=raro") }).Count) "no apareció el aviso que nombra $($d[3])=raro (avisos: $($res.avisos -join ' / '))"
            }
        } finally { Parar $p }
    }

    Prueba 'atajo: al vencer timeout_s aborta, deja todo como estaba y la invocación siguiente pega' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 1
            $res = Disparar $p '^+!{F8}' 'plazo' 3000
            Igual 1 (@(Envios).Count) 'envíos'
            Igual 1 (@(Eventos | Where-Object evento -eq 'abort').Count) 'Abort al vencer el plazo'
            Afirmar-SinCambios $res 'plazo vencido'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^+!{F8}') 'RESULTADO DE PRUEBA' 'después del plazo vencido'
        } finally { Parar $p }
    }
    Remove-Item $rutaLocal -ErrorAction SilentlyContinue

    $localOpenAI = "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=none`r`n[anthro]`r`nhotkey=^+!F9`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`nprovider=anthropic`r`nmodel=claude-sonnet-5-5`r`neffort=medium`r`n"
    function Respuesta-OpenAI([string]$status = 'completed', $contenido = @(@{ type = 'output_text'; text = 'RESULTADO DE PRUEBA' })) {
        $r = @{ id = 'resp_prueba'; object = 'response'; status = $status; output = @(@{ type = 'message'; role = 'assistant'; content = @($contenido) }) }
        if ($status -eq 'incomplete') { $r.incomplete_details = @{ reason = 'max_output_tokens' } }
        $r
    }

    Prueba 'atajo: con provider=openai envía una vez lo de la entrada sin red, con Bearer y la clave del registro' {
        Escribir-LocalDelCheckout $localOpenAI; $script:creoLocal = $true
        Poner-Clave $claveO
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio @{ TRANSFORMS_API_KEY = (Nuevo-Centinela 'openai') }
        try {
            Poner-Respuesta 200 (Respuesta-OpenAI)
            $res = Disparar $p '^!e'
            Igual 1 (@(Envios).Count) 'envíos'
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'respuesta completa'
            Afirmar-IgualSinRed (@(Envios)[-1]) 'pulir' $claveO
            $casos = @(@('incomplete', (Respuesta-OpenAI 'incomplete')), @('refusal', (Respuesta-OpenAI 'completed' @(@{ type = 'refusal'; refusal = 'No.' }))))
            foreach ($caso in $casos) {
                Poner-Respuesta 200 $caso[1]
                $antes = @(Envios).Count
                $res = Disparar $p '^!e' 'atajo' 1500
                Igual 1 (@(Envios).Count - $antes) "envíos con $($caso[0])"
                Afirmar-SinCambios $res $caso[0]
            }
        } finally { Poner-Clave $claveA; Parar $p }
    }

    Prueba 'atajo: guarda de proveedor, sin envíos y con el aviso que nombra a los dos' {
        Escribir-LocalDelCheckout $localOpenAI; $script:creoLocal = $true
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-OpenAI)
            $casos = @(@('clave de Anthropic con provider=openai', $claveA, '^!e', $true), @('clave de OpenAI con provider=anthropic', $claveO, '^+!{F9}', $true),
                @('clave de forma desconocida con provider=openai', (Nuevo-Centinela 'desconocida'), '^!e', $false),
                @('clave de forma desconocida con provider=anthropic', (Nuevo-Centinela 'desconocida'), '^+!{F9}', $false),
                @('clave de Anthropic, un espacio y una de OpenAI con provider=anthropic', "$claveA $claveO", '^+!{F9}', $false),
                @('clave de OpenAI, un espacio y una de Anthropic con provider=openai', "$claveO $claveA", '^!e', $false),
                @('clave de Anthropic y un salto de línea al final con provider=anthropic', "$claveA`n", '^+!{F9}', $false))
            foreach ($c in $casos) {
                Poner-Clave $c[1]
                $res = Disparar $p $c[2] 'atajo' 1500
                Igual 0 (@(Envios).Count) "envíos con $($c[0])"
                Afirmar-SinCambios $res $c[0]
                if ($c[3]) {
                    Afirmar (@($res.avisos | Where-Object { $_ -match 'Anthropic' -and $_ -match 'OpenAI' -and $_ -match 'provider=' }).Count) "no apareció el aviso que nombra a los dos proveedores con $($c[0]) (avisos: $($res.avisos -join ' / '))"
                } else {
                    Afirmar (@($res.avisos | Where-Object { $_ -match 'sk-ant-' -and $_ -match 'TRANSFORMS_API_KEY' }).Count) "no apareció el aviso de clave desconocida con $($c[0]) (avisos: $($res.avisos -join ' / '))"
                }
            }
        } finally { Poner-Clave $claveA; Parar $p; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # --- Instancia residente -------------------------------------------------------------------------------------

    Prueba 'instancia residente: la entrada sin red no cambia el PID de transforms.ahk' {
        $p = [Diagnostics.Process]::Start((Info-Proceso @((Join-Path $raiz 'transforms.ahk')) $null $false))
        $script:procesos.Add($p)
        try {
            Start-Sleep -Milliseconds 1500
            Afirmar (-not $p.HasExited) 'transforms.ahk no quedó corriendo'
            $pidAntes = $p.Id
            $s = Pedido-SinRed 'pulir'
            Igual 0 $s.Codigo "entrada sin red ($($s.Errores))"
            Start-Sleep -Milliseconds 500
            Afirmar (-not $p.HasExited) 'transforms.ahk terminó después de la entrada sin red'
            $vivos = @(Get-CimInstance Win32_Process -Filter "Name like 'AutoHotkey%'" | Where-Object { $_.CommandLine -match [regex]::Escape((Join-Path $raiz 'transforms.ahk')) })
            Igual $pidAntes (($vivos | ForEach-Object ProcessId) -join ',') 'PID de transforms.ahk'
        } finally { Parar $p }
    }
} finally {
    foreach ($p in $script:procesos) { try { Parar $p } catch { } }
    if ($creoLocal -or (Test-Path $rutaLocal)) { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    Reponer-Clave $estadoClave
    $env:TRANSFORMS_API_KEY = $envOriginal
    if (Test-Path $salidas) { Remove-Item $salidas -Recurse -Force }
    if (Test-Path $salidasGuardadas) { Move-Item $salidasGuardadas $salidas }
    Remove-Item $temporal -Recurse -Force -ErrorAction SilentlyContinue
}

$fallas = @($script:resultados | Where-Object { -not $_.Paso })
Write-Host ''
Write-Host "$($script:resultados.Count) pruebas, $($script:resultados.Count - $fallas.Count) pasaron, $($fallas.Count) fallaron."
if ($script:reintentos) { Write-Host "Disparos repetidos porque transforms no pudo copiar la selección: $($script:reintentos)." }
if ($fallas.Count) { exit 1 }
exit 0
