<#
.SYNOPSIS
Corre todas las pruebas del repositorio sin red y sin pedidos a ningún proveedor. Sale 0 si pasan todas y 1 si alguna falla
o si al terminar no pudo quitar algo de lo que creó.

.DESCRIPTION
Grupos: la entrada sin red (tests\pedido-sin-red.ahk) sobre configuraciones de prueba; la lectura de respuestas con el
transporte sustituido (tests\respuestas.ahk); el pedido de tests\probar.ps1 con Enviar-Http sustituido; el
recorrido del atajo con transforms.ahk entero (tests\atajo\envoltorio.ahk), comparado con el commit 11646f1; y la
entrada sin red con una instancia de transforms.ahk corriendo.

Requisitos: AutoHotkey v2 instalado; la sesión de escritorio de la cuenta, porque las pruebas del atajo crean una
ventana, le dan el foco, usan el portapapeles y mandan teclas; ninguna instancia de transforms corriendo; ningún
config.local.ini propio en este checkout (las pruebas escriben uno y lo borran); TRANSFORMS_API_KEY sin guardar en
HKCU\Environment; el commit 11646f1 en la historia de git. Corre una sola corrida a la vez en la cuenta, también entre
sesiones de Windows distintas.

Las claves son centinelas que se generan en cada corrida y nunca se imprimen ni se guardan en archivos: se comparan por
SHA256. Las pruebas escriben centinelas en TRANSFORMS_API_KEY de HKCU\Environment y nunca reemplazan ni borran un
valor que no escribió la corrida: si al empezar la variable existe, no corren. Mientras corren no hay que usar el
teclado ni el mouse. Al terminar la corrida, también si una prueba falla, el portapapeles vuelve a tener lo que tenía al
empezar: tests\guardar-portapapeles.ahk lo guarda en memoria y lo devuelve después de parar transforms. Si no lo puede
devolver, porque otro programa lo tiene tomado, la corrida lo dice y sale 1.

Cada corrida anota lo que crea en un registro propio, un JSON en %LOCALAPPDATA%\transforms-correr-pruebas: su carpeta
temporal, cada proceso que arranca con su PID y su momento de inicio, el SHA256 de cada centinela que escribe, la
subclave de HKCU\Software que crea (una nueva en cada corrida), el SHA256 de cada config.local.ini que escribe y el
traslado de tests\salidas a tests\salidas.guardadas-por-pruebas. Al terminar quita todo eso y borra el registro. Si una
corrida se corta (por ejemplo, al cerrar la consola), la siguiente quita al empezar solo lo que nombra un registro y
sigue siendo lo que el registro dice, repone tests\salidas y lo informa. Lo que solo se parece a un resto de una corrida
(una carpeta transforms-pruebas-* en %TEMP%, una subclave transforms-correr-pruebas*, un proceso de AutoHotkey con el
argumento de las pruebas) queda como está y se informa.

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

# $forma es anthropic, openai, uno de los comienzos que nombran el tipo de clave (sk-ant-, sk-proj-, sk-svcacct-,
# sk-admin-, sk-or-) o cualquier otra cosa para un valor sin forma de clave. Con -ConSk el cuerpo lleva un sk- suelto,
# como el que aparece por azar en una clave real.
function Nuevo-Centinela([string]$forma, [switch]$ConSk) {
    $resto = $(if ($ConSk) { 'agm-sk-sentinel-' } else { 'agm-sentinel-' }) + (Aleatorio)
    switch -CaseSensitive -Regex ($forma) {
        '^anthropic$' { 'sk-ant-' + $resto }
        '^openai$' { 'sk-' + $resto }
        '^sk-(?:ant|proj|svcacct|admin|or)-$' { $forma + $resto }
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

# --- Centinelas -----------------------------------------------------------------------------------------------------

# Forma de los valores de TRANSFORMS_API_KEY que escriben las pruebas: uno o más centinelas de Nuevo-Centinela, pegados
# o separados por espacios y saltos de línea. Poner-Clave solo escribe valores con esta forma; la forma no alcanza para
# reemplazar ni borrar un valor: para eso su SHA256 tiene que estar en el registro de la corrida.
$formaCentinelas = '^(?:(?:sk-(?:ant-|proj-|svcacct-|admin-|or-)?agm-(?:sk-)?sentinel-|agm-sentinel-clave-)[0-9a-f]{32}\s*)+\z'
function Es-Centinela([string]$valor) { $valor -cmatch $formaCentinelas }

# Primera línea del config.local.ini que escriben las pruebas, para quien lo abra. No sirve para reconocerlo: eso lo hace
# el SHA256 anotado en el registro de la corrida.
$marcaLocal = '; config.local.ini de tests\correr-pruebas.ps1: se borra al terminar la corrida o al empezar la siguiente.'
# Archivo con el id de la corrida dentro de su carpeta temporal y de la tests\salidas de prueba: la carpeta sigue siendo
# la que nombra el registro si el archivo tiene ese id.
$marcaCorrida = '.corrida-de-correr-pruebas'
# Argumento que llevan los procesos de AutoHotkey residentes. No lo usa el script: solo deja ver que un proceso que
# ningún registro nombra se parece a uno de una corrida.
$marcaProceso = 'transforms-correr-pruebas'
$prefijoTemporal = 'transforms-pruebas-'
$prefijoSubclave = 'Software\transforms-correr-pruebas-'

function Sha256-Archivo([string]$ruta) {
    $h = [Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($ruta))
    -join ($h | ForEach-Object { $_.ToString('X2') })
}

# --- TRANSFORMS_API_KEY en el registro de Windows ----------------------------------------------------------------
# Se escribe con la API del registro y no con SetEnvironmentVariable, que avisa a Explorer: los programas que se abran
# mientras corren las pruebas no heredan el centinela. $subclaveEntorno solo cambia en la prueba de estas funciones.

$script:subclaveEntorno = 'Environment'
function Abrir-Entorno([bool]$escribir, [string]$sub = $script:subclaveEntorno) { [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub, $escribir) }

function Leer-EstadoClave([string]$sub = $script:subclaveEntorno) {
    $k = Abrir-Entorno $false $sub
    if (-not $k) { return @{ Existe = $false } }
    try {
        if ($k.GetValueNames() -contains 'TRANSFORMS_API_KEY') {
            @{ Existe = $true; Valor = $k.GetValue('TRANSFORMS_API_KEY', $null, 'DoNotExpandEnvironmentNames'); Tipo = $k.GetValueKind('TRANSFORMS_API_KEY') }
        } else { @{ Existe = $false } }
    } finally { $k.Close() }
}

function Borrar-Clave([string]$sub) {
    $k = Abrir-Entorno $true $sub
    try { $k.DeleteValue('TRANSFORMS_API_KEY', $false) } finally { $k.Close() }
}

$noReemplaza = 'TRANSFORMS_API_KEY existe en HKCU\Environment con un valor que no escribió esta corrida de las pruebas, que no reemplazan ni borran un valor que no escribieron.'

# Escribe un centinela y anota su SHA256 antes de escribirlo; lanza sin escribir si la variable tiene un valor que no
# escribió esta corrida.
function Poner-Clave([string]$valor) {
    Afirmar (Es-Centinela $valor) 'Poner-Clave recibió un valor que no es un centinela.'
    $k = Abrir-Entorno $true
    try {
        if ($k.GetValueNames() -contains 'TRANSFORMS_API_KEY' -and $script:registro.claves -cnotcontains (Sha256 ([string]$k.GetValue('TRANSFORMS_API_KEY', $null, 'DoNotExpandEnvironmentNames')))) { throw $noReemplaza }
        $hash = Sha256 $valor
        if ($script:registro.claves -cnotcontains $hash) { $script:registro.claves.Add($hash); Guardar-Registro }
        $k.SetValue('TRANSFORMS_API_KEY', $valor, [Microsoft.Win32.RegistryValueKind]::String)
    } finally { $k.Close() }
}

# Borra TRANSFORMS_API_KEY si la escribió esta corrida y devuelve qué quitó. Lanza sin tocar nada si tiene otro valor.
function Quitar-Clave() {
    $estado = Leer-EstadoClave
    if (-not $estado.Existe) { return }
    if ($script:registro.claves -cnotcontains (Sha256 ([string]$estado.Valor))) { throw $noReemplaza }
    Borrar-Clave $script:subclaveEntorno
    "el centinela de TRANSFORMS_API_KEY en HKCU\$script:subclaveEntorno"
}

# --- Registro de la corrida --------------------------------------------------------------------------------------
# Lo que la corrida crea se anota antes de crearlo; un proceso, apenas arranca. El registro se reescribe entero en cada
# cambio (primero en un .tmp que después lo reemplaza), así que nunca queda a medio escribir.

$script:dirRegistros = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'transforms-correr-pruebas'
$script:procesos = New-Object System.Collections.Generic.List[object]
$script:inicios = @{}
$script:rutas = @{}

function Nuevo-Registro([string]$id) {
    [ordered]@{ id = $id; entorno = 'Environment'; temporales = (New-Object Collections.Generic.List[string]); procesos = @()
        claves = (New-Object Collections.Generic.List[string]); subclaves = (New-Object Collections.Generic.List[string])
        local = $null; localHashes = (New-Object Collections.Generic.List[string]); salidas = $null; guardadas = $null }
}

# Momento de inicio de un proceso como texto, para compararlo con el anotado; $null si ya no se puede leer.
function Inicio-DeProceso($p) { try { [string]$p.StartTime.ToFileTimeUtc() } catch { $null } }

function Guardar-Registro() {
    $r = $script:registro
    $r.procesos = @(foreach ($p in $script:procesos) {
            if (-not $p.HasExited -and $script:inicios.ContainsKey($p.Id)) { [ordered]@{ id = $p.Id; inicio = $script:inicios[$p.Id]; ruta = $script:rutas[$p.Id] } }
        })
    $tmp = "$($script:rutaRegistro).tmp"
    # Flush($true) lleva el .tmp al disco antes de que reemplace al registro: sin eso, un corte de luz puede dejar un
    # registro vacío o en ceros.
    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes(($r | ConvertTo-Json -Depth 5))
    $fs = New-Object IO.FileStream($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    # Move-Item -Force de Windows PowerShell borra el destino antes de mover: cortada entre los dos pasos, la corrida
    # quedaría solo con el .tmp. Replace aparta el registro anterior antes de poner el .tmp en su lugar, así que en todo
    # momento queda el .json o el .tmp completo (ver Limpiar-Registros). [NullString]::Value, porque $null llega a un
    # parámetro string como texto vacío.
    if (Test-Path -LiteralPath $script:rutaRegistro) { [IO.File]::Replace($tmp, $script:rutaRegistro, [NullString]::Value) }
    else { [IO.File]::Move($tmp, $script:rutaRegistro) }
}

function Anotar-Proceso([Diagnostics.Process]$p) {
    $script:procesos.Add($p)
    $inicio = Inicio-DeProceso $p
    if ($inicio) { $script:inicios[$p.Id] = $inicio }
    # El ejecutable de cada proceso: AutoHotkey, o la consola (conhost y powershell) de la prueba de la consola.
    $script:rutas[$p.Id] = $(try { $p.Path } catch { $null })
    if (-not $script:rutas[$p.Id]) { $script:rutas[$p.Id] = $ahk }
    Guardar-Registro
}

function Escribir-LocalDelCheckout([string]$contenido) {
    $todo = "$marcaLocal`r`n$contenido"
    $hash = Sha256 $todo
    if ($script:registro.local -ne $rutaLocal -or $script:registro.localHashes -cnotcontains $hash) {
        $script:registro.local = $rutaLocal; $script:registro.localHashes.Add($hash); Guardar-Registro
    }
    [IO.File]::WriteAllText($rutaLocal, $todo, (New-Object Text.UTF8Encoding $false))
}

function Es-DeCorrida([string]$carpeta, [string]$id) {
    $m = Join-Path $carpeta $marcaCorrida
    (Test-Path -LiteralPath $m -PathType Leaf) -and [IO.File]::ReadAllText($m) -ceq $id
}

# Deja en $salidas lo que había antes de la corrida $id: borra la carpeta de prueba (la que tiene la marca con ese id) y
# devuelve a su lugar la carpeta movida a $guardadas. Devuelve qué hizo; lanza sin tocar nada si $salidas no es la de
# prueba y $guardadas existe.
function Reponer-Salidas([string]$salidas, [string]$guardadas, [string]$id) {
    $dePrueba = Es-DeCorrida $salidas $id
    $hay = Test-Path -LiteralPath $salidas
    if (Test-Path -LiteralPath $guardadas) {
        if ($hay -and -not $dePrueba) { throw "Están $salidas y $guardadas, que una corrida de las pruebas movió, y la primera no es la que creó esa corrida. Revisalas y dejá una sola como $salidas." }
        if ($dePrueba) { Remove-Item -LiteralPath $salidas -Recurse -Force }
        Move-Item -LiteralPath $guardadas $salidas
        "$salidas, repuesta desde $guardadas"
    } elseif ($dePrueba) {
        Remove-Item -LiteralPath $salidas -Recurse -Force
        "la carpeta de prueba $salidas"
    }
}

# Quita lo que nombra el registro $reg y sigue siendo lo que el registro dice. Devuelve Quitado y Dejado (lo que el
# registro nombra pero ya no es lo que dice, que queda como está). Un error al quitar algo se lanza.
function Limpiar-Registro($reg) {
    $quitado = New-Object Collections.Generic.List[string]
    $dejado = New-Object Collections.Generic.List[string]
    $claves = @($reg.claves)
    foreach ($p in @($reg.procesos)) {
        $proc = Get-Process -Id $p.id -ErrorAction SilentlyContinue
        # Un PID con otro inicio u otro ejecutable es otro proceso, que reusó el número.
        if ($proc -and (Inicio-DeProceso $proc) -ceq [string]$p.inicio -and $proc.Path -and $proc.Path -eq $p.ruta) {
            Stop-Process -Id $p.id -Force
            $proc.WaitForExit(5000) | Out-Null
            $quitado.Add("el proceso $($p.id) ($([IO.Path]::GetFileName([string]$p.ruta)))")
        }
    }
    if ($reg.entorno) {
        $estado = Leer-EstadoClave $reg.entorno
        if ($estado.Existe) {
            if ($claves -ccontains (Sha256 ([string]$estado.Valor))) {
                Borrar-Clave $reg.entorno
                $quitado.Add("el centinela de TRANSFORMS_API_KEY en HKCU\$($reg.entorno)")
            } else { $dejado.Add("TRANSFORMS_API_KEY en HKCU\$($reg.entorno), con un valor que la corrida no escribió") }
        }
    }
    # Una subclave es la de la corrida si no tiene subclaves ni otro valor que TRANSFORMS_API_KEY.
    foreach ($sub in @($reg.subclaves)) {
        $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub, $true)
        if (-not $k) { continue }
        try {
            $propia = $k.SubKeyCount -eq 0 -and @($k.GetValueNames() | Where-Object { $_ -cne 'TRANSFORMS_API_KEY' }).Count -eq 0
            if ($propia) { $k.DeleteValue('TRANSFORMS_API_KEY', $false) }
        } finally { $k.Close() }
        if ($propia) {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($sub, $false)
            $quitado.Add("la subclave HKCU\$sub")
        } else { $dejado.Add("la subclave HKCU\$sub, que tiene algo que la corrida no puso") }
    }
    if ($reg.local -and (Test-Path -LiteralPath $reg.local)) {
        if (@($reg.localHashes) -ccontains (Sha256-Archivo $reg.local)) {
            Remove-Item -LiteralPath $reg.local
            $quitado.Add("el config.local.ini de prueba ($($reg.local))")
        } else { $dejado.Add("$($reg.local), cuyo contenido no es ninguno de los que escribió la corrida") }
    }
    if ($reg.salidas) {
        try { $r = Reponer-Salidas $reg.salidas $reg.guardadas $reg.id; if ($r) { $quitado.Add($r) } } catch { $dejado.Add($_.Exception.Message) }
    }
    foreach ($t in @($reg.temporales)) {
        if (-not (Test-Path -LiteralPath $t)) { continue }
        if (Es-DeCorrida $t $reg.id) {
            Remove-Item -LiteralPath $t -Recurse -Force
            $quitado.Add("la carpeta temporal $t")
        } else { $dejado.Add("la carpeta $t, que no tiene la marca de la corrida") }
    }
    [pscustomobject]@{ Quitado = $quitado; Dejado = $dejado }
}

# Limpia lo que nombra cada registro de $script:dirRegistros, que son de corridas cortadas, y borra cada registro
# procesado. Si al quitar algo hay un error, el registro queda para la corrida siguiente y el error se lanza.
# Devuelve Quitado, Dejado y Nombrados (las rutas y subclaves que nombran los registros).
function Limpiar-Registros() {
    $res = [pscustomobject]@{ Quitado = (New-Object Collections.Generic.List[string]); Dejado = (New-Object Collections.Generic.List[string])
        Nombrados = (New-Object Collections.Generic.List[string]) }
    if (-not (Test-Path -LiteralPath $script:dirRegistros)) { return $res }
    # Un .tmp con su .json al lado es una escritura que no llegó a reemplazarlo. Sin el .json, el .tmp es el registro:
    # la corrida se cortó dentro de Replace, después de apartar el .json. Uno que no se puede leer, vacío o sin id es la
    # primera escritura cortada, que va antes de que la corrida cree nada.
    foreach ($t in @(Get-ChildItem -LiteralPath $script:dirRegistros -Filter '*.json.tmp' -File)) {
        $json = $t.FullName.Substring(0, $t.FullName.Length - 4)
        $leido = $null
        if (-not (Test-Path -LiteralPath $json)) { try { $leido = [IO.File]::ReadAllText($t.FullName) | ConvertFrom-Json } catch { } }
        if ($leido -and $leido.id) { [IO.File]::Move($t.FullName, $json) } else { Remove-Item -LiteralPath $t.FullName }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $script:dirRegistros -Filter '*.json' -File)) {
        # Un archivo vacío se lee como $null sin error: un registro sin id tampoco se puede usar.
        try {
            $reg = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json
            if (-not $reg -or -not $reg.id) { throw 'no es un registro de corrida (está vacío o le falta el id)' }
        } catch { throw "No se puede leer el registro de corrida $($f.FullName): $($_.Exception.Message)" }
        foreach ($n in @($reg.temporales) + @($reg.subclaves) + @($reg.entorno, $reg.salidas, $reg.guardadas, $reg.local)) { if ($n) { $res.Nombrados.Add($n) } }
        $r = Limpiar-Registro $reg
        foreach ($x in $r.Quitado) { $res.Quitado.Add($x) }
        foreach ($x in $r.Dejado) { $res.Dejado.Add($x) }
        Remove-Item -LiteralPath $f.FullName
    }
    $res
}

# Lo que se parece a un resto de una corrida y no está en $nombrados (rutas y subclaves) ni en $pidsPropios. Solo se
# informa.
function Buscar-Parecidos([string[]]$nombrados, [int[]]$pidsPropios) {
    foreach ($d in @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter "$prefijoTemporal*")) {
        if ($nombrados -notcontains $d.FullName) { "la carpeta $($d.FullName)" }
    }
    $software = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software')
    try {
        foreach ($n in @($software.GetSubKeyNames() | Where-Object { $_ -like 'transforms-correr-pruebas*' })) {
            if ($nombrados -notcontains "Software\$n") { "la subclave HKCU\Software\$n" }
        }
    } finally { $software.Close() }
    foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name like 'AutoHotkey%'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($marcaProceso) })) {
        if ($pidsPropios -notcontains $p.ProcessId) { "el proceso de AutoHotkey $($p.ProcessId)" }
    }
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
    Anotar-Proceso $p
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

# --- Atajo -----------------------------------------------------------------------------------------------------

function Arrancar-Transforms([string]$script, [hashtable]$entorno) {
    Remove-Item (Join-Path $prueba 'listo') -ErrorAction SilentlyContinue
    # El error que registró una instancia anterior ya hizo fallar su prueba (Cerrar-Transforms).
    Remove-Item (Join-Path $prueba 'errores.log') -ErrorAction SilentlyContinue
    # Con TRANSFORMS_PRUEBA_PID el envoltorio termina solo si esta corrida termina (se cierra su consola).
    $e = @{ TRANSFORMS_PRUEBA_DIR = $prueba; TRANSFORMS_PRUEBA_PID = [string]$PID }
    if ($entorno) { foreach ($n in $entorno.Keys) { $e[$n] = $entorno[$n] } }
    $p = [Diagnostics.Process]::Start((Info-Proceso @($script, $marcaProceso) $e $false))
    Anotar-Proceso $p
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

# Para la instancia de transforms de una prueba del atajo y hace fallar la prueba si registró un error en errores.log,
# también uno posterior al último disparo.
function Cerrar-Transforms([Diagnostics.Process]$p) {
    $errores = Join-Path $prueba 'errores.log'
    $texto = if (Test-Path $errores) { [IO.File]::ReadAllText($errores) }
    Parar $p
    if ($null -ne $texto) { throw "transforms registró un error: $texto" }
}

function Poner-Respuesta([int]$estado, $cuerpo, [int]$pendiente = 0, [int]$demora = 0, [int]$hastaCancelar = 0) {
    $control = @{ estado = $estado; cuerpo = ($cuerpo | ConvertTo-Json -Depth 20 -Compress); pendiente = $pendiente; demora = $demora
        hastaCancelar = $hastaCancelar } | ConvertTo-Json -Compress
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
# Un valor inventado con forma de clave de OpenAI, para las pruebas del enmascarado: no es una clave de nadie.
$claveInventada = 'sk-proj-ValorInventadoParaLaPrueba0123'
# Valores inventados con la forma completa de una clave de cada proveedor (más de 40 caracteres, con dígitos y
# mayúsculas), para una clave pegada sin separación detrás de otro valor: no son claves de nadie.
$claveLargaO = 'sk-proj-InventadaParaLaPrueba0123456789AbCdEfGhIjKl'
$claveLargaA = 'sk-ant-api03-InventadaParaLaPrueba0123456789AbCdEf'
$script:control = 'valor de control del portapapeles'
$script:reintentos = 0

# Dispara un atajo desde el conductor (otro proceso) y devuelve lo que este observó. Afirma foco y selección.
# Si transforms avisa que no hay texto seleccionado, su Ctrl+C no llegó a copiar porque otro proceso (el servicio del
# portapapeles de Windows) tenía el portapapeles abierto; en ese camino no envía nada ni toca el texto, así que se
# repite el disparo hasta dos veces. Cada repetición se cuenta en el resumen.
# $extra agrega campos al plan del conductor (seleccion, tomadoMs, portapapelesEsperado).
function Disparar([Diagnostics.Process]$transforms, [string]$atajo, [string]$accion = 'atajo', [int]$esperaMs = 4000, [string]$atajo2 = '', [hashtable]$extra = @{}) {
    for ($intento = 1; ; $intento++) {
        $script:control = 'control-' + (Aleatorio)
        $datos = @{ atajo = $atajo; atajo2 = $atajo2; texto = $textoAtajo; portapapeles = $control; accion = $accion
            log = (Join-Path $prueba 'envios.log'); pid = $transforms.Id; pidCorrida = $PID; esperaMs = $esperaMs }
        foreach ($n in $extra.Keys) { $datos[$n] = $extra[$n] }
        $plan = $datos | ConvertTo-Json
        $rutaPlan = Join-Path $prueba 'plan.json'
        $rutaResultado = Join-Path $prueba 'resultado.json'
        Remove-Item $rutaResultado -ErrorAction SilentlyContinue
        [IO.File]::WriteAllText($rutaPlan, $plan, (New-Object Text.UTF8Encoding $false))
        $r = Correr-Ahk @((Join-Path $PSScriptRoot 'atajo\conductor.ahk'), $rutaPlan, $rutaResultado) 30000
        Afirmar ($r.Codigo -eq 0) "el conductor falló: $($r.Errores)"
        $res = Get-Content $rutaResultado -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:ultimoAtajo = $res
        Afirmar ($res.activa -eq 1 -and $res.foco -eq 1 -and $res.seleccion -eq 1) "la ventana de prueba no tuvo foco o selección (activa=$($res.activa) foco=$($res.foco) selección=$($res.seleccion)): hace falta la sesión de escritorio sin otra ventana que robe el foco"
        Igual 1 $res.sinAvisoPrevio 'transforms siguió mostrando un aviso 6 s antes de pulsar el atajo; sinAvisoPrevio'
        $errores = Join-Path $prueba 'errores.log'
        if (Test-Path $errores) { throw "transforms registro un error: $(Get-Content $errores -Raw)" }
        # Con archivoCopiado ese aviso es lo que la prueba espera: no se repite.
        $sinCopia = @($res.avisos | Where-Object { $_ -like 'No hay texto seleccionado*' }).Count -and $res.textoFinal -ceq $textoAtajo -and -not $extra.ContainsKey('archivoCopiado')
        if (-not $sinCopia -or $intento -ge 3) { return $res }
        $script:reintentos++
        Start-Sleep -Milliseconds 500
    }
}

function Afirmar-SinCambios($res, [string]$que) {
    Igual $textoAtajo $res.textoFinal "$que, texto de la ventana"
    Igual 1 $res.portapapelesIgual "$que, portapapeles con el valor de control"
}

# El texto intacto solo no prueba que el atajo corrió: tiene que haber aparecido el aviso, que contiene $parte. El
# conductor solo junta los avisos que aparecen después de pulsar el atajo.
function Afirmar-Aviso($res, [string]$parte, [string]$que) {
    Afirmar (@($res.avisos | Where-Object { $_.Contains($parte) }).Count) "no apareció el aviso con '$parte' ($que; avisos: $($res.avisos -join ' / '))"
}

function Afirmar-Pegado($res, [string]$esperado, [string]$que) {
    Igual $esperado $res.textoFinal "$que, texto de la ventana"
    Igual 1 $res.portapapelesIgual "$que, portapapeles restaurado al valor de control"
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
$salidas = Join-Path $PSScriptRoot 'salidas'
$salidasGuardadas = Join-Path $PSScriptRoot 'salidas.guardadas-por-pruebas'

# Una corrida a la vez en la cuenta: la limpieza de abajo quitaría lo que está usando otra. El candado está en el
# espacio Global\ con el SID en el nombre, porque TRANSFORMS_API_KEY y los registros de corrida son de la cuenta y no de
# la sesión de Windows. Si la consola de una corrida se cerró, el mutex queda abandonado y se toma igual.
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$mutex = New-Object Threading.Mutex($false, "Global\transforms-correr-pruebas-$sid")
try { $tengoMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $tengoMutex = $true }
if (-not $tengoMutex) { throw 'Hay otra corrida de tests\correr-pruebas.ps1 en curso en esta cuenta, en esta sesión de Windows o en otra; esperá a que termine.' }

try {
    # Lo que dejó una corrida cortada: solo lo que nombra su registro y sigue siendo lo que dice.
    $limpieza = Limpiar-Registros
    if ($limpieza.Quitado.Count) {
        Write-Host 'Una corrida anterior se cortó; se quitó lo que dejó:'
        foreach ($r in $limpieza.Quitado) { Write-Host "  - $r" }
    }
    $parecidos = @($limpieza.Dejado) + @(Buscar-Parecidos @($limpieza.Nombrados) @())
    if ($parecidos.Count) {
        Write-Host 'Esto parece de una corrida de las pruebas, pero ningún registro de corrida lo nombra tal como está; no se tocó:'
        foreach ($r in $parecidos) { Write-Host "  - $r" }
    }

    # Antes de tocar nada: lo que no es de esta corrida no se toca y la corrida no empieza.
    if ((Leer-EstadoClave).Existe) {
        throw 'TRANSFORMS_API_KEY existe en HKCU\Environment y ningún registro de corrida lo nombra; las pruebas no reemplazan ni borran un valor que no escribieron. Para correrlas, guardá ese valor en otro lado, borrá la variable y volvé a guardarlo al terminar.'
    }
    if (Test-Path -LiteralPath $rutaLocal) { throw "Este checkout tiene config.local.ini; las pruebas escriben uno propio. Movelo antes de correrlas: $rutaLocal" }
    if (Test-Path -LiteralPath $salidasGuardadas) { throw "Existe $salidasGuardadas, donde las pruebas guardan tests\salidas mientras corren. Revisala y dejá una sola carpeta como $salidas." }
    $otras = @(Get-CimInstance Win32_Process -Filter "Name like 'AutoHotkey%'" | Where-Object { $_.CommandLine -match 'transforms\.ahk|envoltorio\.ahk' })
    if ($otras.Count) { throw "Hay una instancia de transforms corriendo (PID $($otras.ProcessId -join ', ')); cerrala antes de correr las pruebas." }

    $idCorrida = Aleatorio
    $script:registro = Nuevo-Registro $idCorrida
    $script:rutaRegistro = Join-Path $script:dirRegistros "$idCorrida.json"
    New-Item -ItemType Directory $script:dirRegistros -Force | Out-Null
    $temporal = Join-Path ([IO.Path]::GetTempPath()) ($prefijoTemporal + $idCorrida)
    $script:registro.temporales.Add($temporal)
    Guardar-Registro
    New-Item -ItemType Directory $temporal | Out-Null
    [IO.File]::WriteAllText((Join-Path $temporal $marcaCorrida), $idCorrida)
} catch { $mutex.ReleaseMutex(); throw }
$prueba = Join-Path $temporal 'atajo'
New-Item -ItemType Directory $prueba -Force | Out-Null
$envOriginal = $env:TRANSFORMS_API_KEY
$script:guardian = $null
$senalPortapapeles = Join-Path $temporal 'devolver-portapapeles'

try {
    # El portapapeles de la persona se guarda una vez y vuelve al final de la corrida (ver el finally de abajo).
    $listoPortapapeles = Join-Path $temporal 'portapapeles-guardado'
    $script:guardian = [Diagnostics.Process]::Start((Info-Proceso @((Join-Path $PSScriptRoot 'guardar-portapapeles.ahk'), $PID, $senalPortapapeles, $listoPortapapeles, $marcaProceso) $null $false))
    Anotar-Proceso $script:guardian
    $limite = (Get-Date).AddSeconds(10)
    while (-not (Test-Path $listoPortapapeles)) {
        if ($script:guardian.HasExited -or (Get-Date) -gt $limite) { throw 'tests\guardar-portapapeles.ahk no guardó el portapapeles.' }
        Start-Sleep -Milliseconds 100
    }
    # tests\salidas se reemplaza por una carpeta marcada con el id de la corrida: probar.ps1 escribe ahí durante las
    # pruebas.
    $script:registro.salidas = $salidas; $script:registro.guardadas = $salidasGuardadas
    Guardar-Registro
    if (Test-Path $salidas) { Move-Item -LiteralPath $salidas $salidasGuardadas }
    New-Item -ItemType Directory $salidas | Out-Null
    [IO.File]::WriteAllText((Join-Path $salidas $marcaCorrida), $idCorrida)
    $claveA = Nuevo-Centinela 'anthropic'
    Poner-Clave $claveA

    # --- La corrida ----------------------------------------------------------------------------------------------

    # Las funciones del registro trabajan sobre una subclave propia de esta corrida en lugar de Environment: la prueba no
    # toca TRANSFORMS_API_KEY. Un centinela que esta corrida no escribió tiene la forma, pero no está en su registro.
    Prueba 'corrida: no reemplaza ni borra un valor que no escribió, aunque tenga la forma de un centinela' {
        $sub = $prefijoSubclave + (Aleatorio)
        $script:registro.subclaves.Add($sub); Guardar-Registro
        [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($sub).Close()
        $script:subclaveEntorno = $sub
        try {
            foreach ($ajeno in ('valor-ajeno-' + (Aleatorio)), (Nuevo-Centinela 'anthropic')) {
                $k = Abrir-Entorno $true
                try { $k.SetValue('TRANSFORMS_API_KEY', $ajeno, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
                foreach ($paso in @(@('Poner-Clave', { Poner-Clave (Nuevo-Centinela 'anthropic') }), @('Quitar-Clave', { Quitar-Clave }))) {
                    $fallo = $null
                    try { & $paso[1] | Out-Null } catch { $fallo = $_.Exception.Message }
                    Afirmar ($fallo -and $fallo.Contains('no escribió')) "$($paso[0]) no se negó ante un valor que la corrida no escribió: $fallo"
                    Igual $ajeno (Leer-EstadoClave).Valor "valor ajeno después de $($paso[0])"
                }
            }
            Borrar-Clave $sub
            $propia = Nuevo-Centinela 'anthropic'
            Poner-Clave $propia
            Igual $propia (Leer-EstadoClave).Valor 'centinela escrito por la corrida'
            Afirmar (Quitar-Clave) 'Quitar-Clave no dijo qué quitó'
            Afirmar (-not (Leer-EstadoClave).Existe) 'Quitar-Clave no borró el centinela que escribió la corrida'
        } finally {
            $script:subclaveEntorno = 'Environment'
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($sub, $false)
        }
    }

    # Dos registros falsos de corridas cortadas: lo que nombra el primero sigue siendo lo que dice; lo que nombra el
    # segundo cambió (otro inicio del proceso, otro valor, otro contenido, sin la marca). Además hay una carpeta en
    # %TEMP%, una subclave y un proceso que solo se parecen a los de una corrida. Todo lo que crea la prueba está en el
    # registro de esta corrida o en su carpeta temporal.
    Prueba 'corrida: al empezar quita solo lo que nombra el registro de una corrida cortada y sigue siendo lo que dice' {
        $base = Join-Path $temporal ('restos-' + (Aleatorio))
        $dirReg = Join-Path $base 'registros'
        New-Item -ItemType Directory $dirReg | Out-Null
        $dormir = Join-Path $base 'dormir.ahk'
        [IO.File]::WriteAllText($dormir, "#NoTrayIcon`r`nSleep(60000)`r`nExitApp()`r`n", (New-Object Text.UTF8Encoding $false))
        $procesosPrueba = foreach ($i in 1, 2) {
            $p = [Diagnostics.Process]::Start((Info-Proceso @($dormir, $marcaProceso) $null $false))
            Anotar-Proceso $p
            $p
        }
        $subs = @(1..4 | ForEach-Object { $prefijoSubclave + (Aleatorio) })
        $parecida = Join-Path ([IO.Path]::GetTempPath()) ($prefijoTemporal + 'parecida-' + (Aleatorio))
        foreach ($s in $subs) { $script:registro.subclaves.Add($s) }
        $script:registro.temporales.Add($parecida)
        Guardar-Registro
        try {
            foreach ($s in $subs) { [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($s).Close() }
            New-Item -ItemType Directory $parecida | Out-Null
            [IO.File]::WriteAllText((Join-Path $parecida $marcaCorrida), $idCorrida)
            $c1 = Nuevo-Centinela 'anthropic'; $c2 = Nuevo-Centinela 'anthropic'
            foreach ($v in @(@($subs[0], 'TRANSFORMS_API_KEY', $c1), @($subs[1], 'TRANSFORMS_API_KEY', $c2), @($subs[2], 'TRANSFORMS_API_KEY', (Nuevo-Centinela 'openai')), @($subs[2], 'otro', 'x'))) {
                $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($v[0], $true)
                try { $k.SetValue($v[1], $v[2], [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
            }
            $ids = @(('r1-' + (Aleatorio)), ('r2-' + (Aleatorio)))
            $dirs = @{}
            foreach ($n in 't1', 't2', 'l1', 'l2', 's1', 's2', 's1\salidas.guardadas-por-pruebas', 's2\salidas.guardadas-por-pruebas', 's2\salidas') {
                $dirs[$n] = Join-Path $base $n
                New-Item -ItemType Directory $dirs[$n] -Force | Out-Null
            }
            [IO.File]::WriteAllText((Join-Path $dirs['t1'] $marcaCorrida), $ids[0])
            [IO.File]::WriteAllText((Join-Path $dirs['t2'] $marcaCorrida), 'otra-corrida')
            $local1 = Join-Path $dirs['l1'] 'config.local.ini'; $local2 = Join-Path $dirs['l2'] 'config.local.ini'
            [IO.File]::WriteAllText($local1, "$marcaLocal`r`n[general]`r`nmodel=de-prueba`r`n", (New-Object Text.UTF8Encoding $false))
            [IO.File]::WriteAllText($local2, "$marcaLocal`r`n[general]`r`nmodel=editado-a-mano`r`n", (New-Object Text.UTF8Encoding $false))
            $sal1 = Join-Path $dirs['s1'] 'salidas'; $sal2 = Join-Path $dirs['s2'] 'salidas'
            $guard1 = $dirs['s1\salidas.guardadas-por-pruebas']; $guard2 = $dirs['s2\salidas.guardadas-por-pruebas']
            New-Item -ItemType Directory $sal1 | Out-Null
            [IO.File]::WriteAllText((Join-Path $sal1 $marcaCorrida), $ids[0])
            [IO.File]::WriteAllText((Join-Path $guard1 'propia.txt'), 'salida propia')
            [IO.File]::WriteAllText((Join-Path $sal2 'nueva.txt'), 'escrita después del corte')
            [IO.File]::WriteAllText((Join-Path $guard2 'propia.txt'), 'salida propia')
            $registros = @(
                [ordered]@{ id = $ids[0]; entorno = $subs[0]; temporales = @($dirs['t1'])
                    procesos = @([ordered]@{ id = $procesosPrueba[0].Id; inicio = (Inicio-DeProceso $procesosPrueba[0]); ruta = $ahk })
                    claves = @(Sha256 $c1); subclaves = @($subs[0]); local = $local1; localHashes = @(Sha256-Archivo $local1); salidas = $sal1; guardadas = $guard1 },
                [ordered]@{ id = $ids[1]; entorno = $subs[1]; temporales = @($dirs['t2'])
                    procesos = @([ordered]@{ id = $procesosPrueba[1].Id; inicio = '1'; ruta = $ahk })
                    claves = @(Sha256 (Nuevo-Centinela 'anthropic')); subclaves = @($subs[2]); local = $local2; localHashes = @(Sha256 "$marcaLocal`r`n[general]`r`nmodel=de-prueba`r`n")
                    salidas = $sal2; guardadas = $guard2 })
            foreach ($r in $registros) { [IO.File]::WriteAllText((Join-Path $dirReg "$($r.id).json"), ($r | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding $false)) }

            $propio = $script:dirRegistros
            $script:dirRegistros = $dirReg
            try {
                $res = Limpiar-Registros
                $parecidos = @(Buscar-Parecidos (@($res.Nombrados) + $temporal) @())
            } finally { $script:dirRegistros = $propio }

            Igual 0 @(Get-ChildItem $dirReg -Filter '*.json').Count 'registros que quedaron'
            Afirmar ($procesosPrueba[0].WaitForExit(5000)) 'no se paró el proceso que nombra el registro'
            Afirmar (-not $procesosPrueba[1].HasExited) 'se paró un proceso con el PID del registro pero otro inicio'
            Afirmar ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subs[0])) 'no se quitó la subclave que nombra el registro'
            Igual $c2 (Leer-EstadoClave $subs[1]).Valor 'centinela que el registro no nombra'
            $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subs[2])
            try { Afirmar ($k -and $k.GetValue('otro') -ceq 'x') 'se tocó una subclave con un valor que la corrida no puso' } finally { if ($k) { $k.Close() } }
            Afirmar (-not (Test-Path $dirs['t1']) -and (Test-Path $dirs['t2'])) 'carpetas temporales: se esperaba quitar solo la que tiene la marca de su corrida'
            Afirmar (-not (Test-Path $local1) -and (Test-Path $local2)) 'config.local.ini: se esperaba quitar solo el que tiene un contenido anotado'
            Igual 'salida propia' ([IO.File]::ReadAllText((Join-Path $sal1 'propia.txt'))) 'salida repuesta'
            Afirmar (-not (Test-Path $guard1) -and -not (Test-Path (Join-Path $sal1 $marcaCorrida))) 'quedó la carpeta movida o la marca'
            Afirmar ((Test-Path (Join-Path $sal2 'nueva.txt')) -and (Test-Path $guard2)) 'Reponer-Salidas tocó una carpeta sin la marca de su corrida'
            foreach ($q in $subs[0], $dirs['t1'], $local1, $sal1, "el proceso $($procesosPrueba[0].Id) ($([IO.Path]::GetFileName($ahk)))") {
                Afirmar (@($res.Quitado | Where-Object { $_.Contains($q) }).Count) "no se informó que se quitó $q (quitado: $($res.Quitado -join ' / '))"
            }
            foreach ($d in $subs[1], $subs[2], $dirs['t2'], $local2, $sal2) {
                Afirmar (@($res.Dejado | Where-Object { $_.Contains($d) }).Count) "no se informó que quedó $d (dejado: $($res.Dejado -join ' / '))"
            }
            foreach ($d in $parecida, $subs[3], "AutoHotkey $($procesosPrueba[1].Id)") {
                Afirmar (@($parecidos | Where-Object { $_.Contains($d) }).Count) "no se informó lo parecido $d (parecidos: $($parecidos -join ' / '))"
            }
            Afirmar ((Test-Path $parecida) -and [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subs[3])) 'se tocó algo que solo se parece a un resto de una corrida'
        } finally {
            foreach ($p in $procesosPrueba) { Parar $p }
            foreach ($s in $subs) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($s, $false) }
            Remove-Item -LiteralPath $parecida -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Un registro que solo quedó como .tmp (la corrida se cortó dentro del reemplazo) nombra lo que la corrida dejó; un
    # .tmp con su .json al lado es una escritura que no llegó a reemplazarlo, y uno que no se puede leer, la primera
    # escritura cortada.
    Prueba 'corrida: al empezar toma como registro un .json.tmp que no tiene su .json al lado' {
        $base = Join-Path $temporal ('tmp-' + (Aleatorio))
        $dirReg = Join-Path $base 'registros'
        New-Item -ItemType Directory $dirReg | Out-Null
        $ids = @(('r1-' + (Aleatorio)), ('r2-' + (Aleatorio)))
        $temps = @((Join-Path $base 't1'), (Join-Path $base 't2'))
        foreach ($i in 0, 1) {
            New-Item -ItemType Directory $temps[$i] | Out-Null
            [IO.File]::WriteAllText((Join-Path $temps[$i] $marcaCorrida), $ids[$i])
        }
        $sub = $prefijoSubclave + (Aleatorio)
        $script:registro.subclaves.Add($sub); Guardar-Registro
        try {
            $c = Nuevo-Centinela 'anthropic'
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($sub)
            try { $k.SetValue('TRANSFORMS_API_KEY', $c, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
            $soloTmp = [ordered]@{ id = $ids[0]; entorno = $sub; temporales = @($temps[0]); procesos = @(); claves = @(Sha256 $c); subclaves = @($sub)
                local = $null; localHashes = @(); salidas = $null; guardadas = $null }
            $conJson = [ordered]@{ id = $ids[1]; entorno = $null; temporales = @($temps[1]); procesos = @(); claves = @(); subclaves = @()
                local = $null; localHashes = @(); salidas = $null; guardadas = $null }
            $tmpDeJson = [ordered]@{ id = $ids[1]; entorno = $null; temporales = @(); procesos = @(); claves = @(); subclaves = @()
                local = $null; localHashes = @(); salidas = $null; guardadas = $null }
            $utf8 = New-Object Text.UTF8Encoding $false
            [IO.File]::WriteAllText((Join-Path $dirReg "$($ids[0]).json.tmp"), ($soloTmp | ConvertTo-Json -Depth 5), $utf8)
            [IO.File]::WriteAllText((Join-Path $dirReg "$($ids[1]).json"), ($conJson | ConvertTo-Json -Depth 5), $utf8)
            [IO.File]::WriteAllText((Join-Path $dirReg "$($ids[1]).json.tmp"), ($tmpDeJson | ConvertTo-Json -Depth 5), $utf8)
            [IO.File]::WriteAllText((Join-Path $dirReg 'cortado.json.tmp'), '{ "id": "cort', $utf8)

            $propio = $script:dirRegistros
            $script:dirRegistros = $dirReg
            try { $res = Limpiar-Registros } finally { $script:dirRegistros = $propio }

            Igual 0 @(Get-ChildItem $dirReg -File).Count 'archivos que quedaron en la carpeta de registros'
            Afirmar ($null -eq [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($sub)) 'no se quitó la subclave que nombra el .tmp sin .json'
            Afirmar (-not (Test-Path $temps[0])) 'no se quitó la carpeta que nombra el .tmp sin .json'
            Afirmar (-not (Test-Path $temps[1])) 'no se quitó la carpeta que nombra el .json que tenía un .tmp al lado'
            foreach ($q in $sub, $temps[0], $temps[1]) {
                Afirmar (@($res.Quitado | Where-Object { $_.Contains($q) }).Count) "no se informó que se quitó $q (quitado: $($res.Quitado -join ' / '))"
            }
        } finally { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($sub, $false) }
    }

    # Un corte de luz puede dejar un registro vacío: se lee como $null sin error. Ese y uno sin id no se pueden usar, y
    # el error nombra el archivo para que se lo pueda revisar.
    Prueba 'corrida: al empezar, un registro vacío o sin id se informa con la ruta del archivo' {
        foreach ($c in @(@('vacío', ''), @('sin id', '{ "temporales": [], "subclaves": [] }'))) {
            $dirReg = Join-Path $temporal ('registros-' + (Aleatorio))
            New-Item -ItemType Directory $dirReg | Out-Null
            $archivo = Join-Path $dirReg 'r.json'
            [IO.File]::WriteAllText($archivo, $c[1], (New-Object Text.UTF8Encoding $false))
            $propio = $script:dirRegistros
            $script:dirRegistros = $dirReg
            $fallo = $null
            try { Limpiar-Registros | Out-Null } catch { $fallo = $_.Exception.Message } finally { $script:dirRegistros = $propio }
            Afirmar ($fallo -and $fallo.Contains("No se puede leer el registro de corrida $archivo")) "registro $($c[0]): el error no nombra el archivo: $fallo"
        }
    }

    # TRANSFORMS_API_KEY y los registros de corrida son de la cuenta: el candado tiene que verse desde cualquier sesión
    # de Windows de la cuenta, y eso solo pasa con un mutex en el espacio Global\.
    Prueba 'corrida: el candado de la corrida vale para la cuenta en todas las sesiones de Windows' {
        $nombre = "Global\transforms-correr-pruebas-$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)"
        $m = $null
        $abierto = [Threading.Mutex]::TryOpenExisting($nombre, [ref]$m)
        if ($m) { $m.Dispose() }
        Afirmar $abierto "no existe el mutex $nombre mientras corre la corrida"
        $otra = & powershell -NoProfile -NonInteractive -Command "`$m = New-Object Threading.Mutex(`$false, '$nombre'); try { `$m.WaitOne(0) } catch [Threading.AbandonedMutexException] { 'abandonado' }"
        Igual 'False' "$otra".Trim() 'otro proceso tomó el candado de la corrida'
    }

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

    # config.ini del checkout sin la línea de una clave de [general].
    function Config-Sin([string]$clave) {
        ((Get-Content (Join-Path $raiz 'config.ini') -Encoding UTF8) | Where-Object { $_ -notmatch "^$clave=" }) -join "`r`n"
    }

    Prueba 'sin red: un model, effort, max_tokens o timeout_s que falta o no vale no produce pedido y nombra la clave' {
        $invalidos = @(@('anthropic', 'timeout_s', '0'), @('anthropic', 'timeout_s', '-5'), @('anthropic', 'timeout_s', 'abc'), @('anthropic', 'timeout_s', '1.5'),
            @('anthropic', 'timeout_s', '2147484'), @('anthropic', 'max_tokens', '0'), @('anthropic', 'max_tokens', '-1'), @('anthropic', 'max_tokens', 'mil'),
            @('anthropic', 'model', ''), @('openai', 'max_tokens', '0'), @('openai', 'timeout_s', '0'), @('openai', 'effort', ''))
        foreach ($c in $invalidos) {
            $que = "$($c[1])=$($c[2]) con provider=$($c[0])"
            $p = Pedido-SinRed 'pulir' 'Texto de prueba.' (Nueva-Raiz "[general]`r`nprovider=$($c[0])`r`n$($c[1])=$($c[2])`r`n")
            Igual 3 $p.Codigo "código con $que"
            Igual '' $p.Salida "salida con $que"
            Afirmar ($p.Errores -match "Valor no válido en la configuración: $([regex]::Escape("$($c[1])=$($c[2])")) ") "el mensaje no nombra $($c[1])=$($c[2]): $($p.Errores)"
        }
        foreach ($k in 'model', 'effort', 'max_tokens', 'timeout_s') {
            foreach ($proveedor in 'anthropic', 'openai') {
                $p = Pedido-SinRed 'pulir' 'Texto de prueba.' (Nueva-Raiz "[general]`r`nprovider=$proveedor`r`n" -configIni (Config-Sin $k))
                Igual 3 $p.Codigo "código sin $k con provider=$proveedor"
                Igual '' $p.Salida "salida sin $k con provider=$proveedor"
                Afirmar ($p.Errores -match "Falta $k en la configuración") "el mensaje no nombra $k que falta: $($p.Errores)"
            }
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

    # Una sección repetida en el mismo archivo es una sola: config.ini con un segundo [general] al final conserva las
    # claves del primero y toma el valor repetido del segundo.
    Prueba 'sin red: una sección repetida en config.ini junta sus claves' {
        $base = [IO.File]::ReadAllText((Join-Path $raiz 'config.ini'))
        $dir = Nueva-Raiz '' -configIni ($base + "`r`n[general]`r`neffort=high`r`n")
        $p = Pedido-SinRed 'pulir' 'Texto de prueba.' $dir
        Igual 0 $p.Codigo "código con [general] repetida ($($p.Errores))"
        $c = $p.Cuerpo | ConvertFrom-Json
        Igual 'claude-sonnet-5-5' $c.model 'model de la primera aparición'
        Igual 'high' $c.output_config.effort 'effort de la segunda aparición'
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
    $cfgOpenAI = @{ provider = 'openai'; model = 'gpt-prueba'; effort = 'low'; thinking = 'auto'; fallbacks = 'off'; max_tokens = '8000'; timeout_s = '60' }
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
            @{ nombre = 'vacía'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = @(@{ type = 'thinking'; thinking = 'solo pienso'; signature = 'x' }) } },
            @{ nombre = 'contexto'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'model_context_window_exceeded'; content = @(@{ type = 'text'; text = 'cortado por el contexto' }) } }
        )
        $r = Correr-Respuestas $casos
        Igual 'Hola mundo' $r['texto'].texto 'texto con bloques de razonamiento y de texto'
        foreach ($n in 'max_tokens', 'refusal', 'vacía', 'contexto') {
            Afirmar ($null -eq $r[$n].texto) "la respuesta $n produjo texto para pegar"
            Afirmar ($r[$n].error) "la respuesta $n no dio un motivo"
        }
        Afirmar ($r['max_tokens'].error -match 'max_tokens') "motivo de max_tokens: $($r['max_tokens'].error)"
        Afirmar ($r['refusal'].error -match 'refusal') "motivo de refusal: $($r['refusal'].error)"
        Afirmar ($r['contexto'].error -match 'model_context_window_exceeded') "motivo de model_context_window_exceeded: $($r['contexto'].error)"
    }

    Prueba 'respuestas: un content o un output que no es una lista y un bloque text sin texto dejan la respuesta mal formada' {
        $casos = @(
            @{ nombre = 'OpenAI content string'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(@{ type = 'message'; role = 'assistant'; content = 'Hola' }) } },
            @{ nombre = 'OpenAI content null'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(@{ type = 'message'; role = 'assistant'; content = $null }) } },
            @{ nombre = 'OpenAI output string'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = 'Hola' } },
            @{ nombre = 'Anthropic content string'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = 'Hola' } },
            @{ nombre = 'Anthropic text sin texto'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = @(@{ type = 'text' }) } }
        )
        $r = Correr-Respuestas $casos
        foreach ($n in $r.Keys) {
            Afirmar ($null -eq $r[$n].texto) "la respuesta '$n' produjo texto para pegar"
            $proveedor = ($n -split ' ')[0]
            Afirmar ($r[$n].error -like "La respuesta de $proveedor llegó mal formada (*); el texto quedó como estaba.") "aviso de '$n': $($r[$n].error)"
        }
    }

    # El aviso es un tooltip: del mensaje del proveedor entra la primera línea, cortada. Una línea termina también en un
    # retorno de carro suelto.
    Prueba 'respuestas: el mensaje del proveedor entra en el aviso con su primera línea y cortado' {
        $largo = 'Mensaje largo ' + ('x' * 500)
        $multi = "Primera línea del error.`nSegunda línea con detalles.`nTercera."
        $conRetorno = "Primera línea del error.`rSegunda línea con detalles."
        $casos = @(
            @{ nombre = 'Anthropic 400 retorno de carro'; cfg = $cfgAnthropic; estado = 400; cuerpo = @{ type = 'error'; error = @{ type = 'invalid_request_error'; message = $conRetorno } } },
            @{ nombre = 'OpenAI 400 retorno de carro'; cfg = $cfgOpenAI; estado = 400; cuerpo = @{ error = @{ type = 'invalid_request_error'; message = $conRetorno } } },
            @{ nombre = 'OpenAI failed retorno de carro'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'failed'; error = @{ code = 'server_error'; message = $conRetorno }; output = @() } },
            @{ nombre = 'Anthropic 400 varias líneas'; cfg = $cfgAnthropic; estado = 400; cuerpo = @{ type = 'error'; error = @{ type = 'invalid_request_error'; message = $multi } } },
            @{ nombre = 'Anthropic 400 largo'; cfg = $cfgAnthropic; estado = 400; cuerpo = @{ type = 'error'; error = @{ type = 'invalid_request_error'; message = $largo } } },
            @{ nombre = 'OpenAI 400 varias líneas'; cfg = $cfgOpenAI; estado = 400; cuerpo = @{ error = @{ type = 'invalid_request_error'; message = $multi } } },
            @{ nombre = 'OpenAI 400 largo'; cfg = $cfgOpenAI; estado = 400; cuerpo = @{ error = @{ type = 'invalid_request_error'; message = $largo } } },
            @{ nombre = 'OpenAI failed varias líneas'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'failed'; error = @{ code = 'server_error'; message = $multi }; output = @() } }
        )
        $r = Correr-Respuestas $casos
        foreach ($n in $r.Keys) {
            $aviso = $r[$n].error
            Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar"
            Afirmar ($aviso -and -not $aviso.Contains("`n") -and -not $aviso.Contains("`r")) "el aviso de $n tiene más de una línea: $aviso"
            if ($n -like '*largo') {
                Afirmar ($aviso.Contains('Mensaje largo xxx') -and $aviso.Contains('…') -and $aviso.Length -le 220) "el aviso de $n no está cortado ($($aviso.Length) caracteres)"
            } else {
                Afirmar ($aviso.Contains('Primera línea del error.') -and -not $aviso.Contains('Segunda')) "el aviso de $n no es la primera línea: $aviso"
            }
        }
    }

    function Mensaje([string[]]$textos, [string]$fase) {
        $m = @{ type = 'message'; role = 'assistant'; content = @($textos | ForEach-Object { @{ type = 'output_text'; text = $_ } }) }
        if ($fase) { $m.phase = $fase }
        $m
    }

    # Un texto del servidor entra en el aviso con DetalleDelProveedor: una línea, cortada y con cada clave citada
    # enmascarada. Un status o un reason que no es un string no se muestra.
    Prueba 'respuestas: el aviso enmascara una clave citada y lleva status y reason en una línea, sin fallar si no son texto' {
        $casos = @(
            @{ nombre = 'Anthropic 400 con clave'; cfg = $cfgAnthropic; estado = 400; cuerpo = @{ type = 'error'; error = @{ type = 'invalid_request_error'; message = 'Invalid header sk-ant-api03-AbCdEf123456_x, task-update ok, sk-ab' } } },
            @{ nombre = 'OpenAI 400 con clave enmascarada'; cfg = $cfgOpenAI; estado = 400; cuerpo = @{ error = @{ type = 'invalid_request_error'; message = 'Incorrect API key provided: sk-proj-****abcd. Check it.' } } },
            @{ nombre = 'OpenAI failed con clave'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'failed'; error = @{ code = 'server_error'; message = 'Key sk-abc.def*ghi failed' }; output = @() } },
            @{ nombre = 'OpenAI status objeto'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = @{ x = 1 }; output = @() } },
            @{ nombre = 'OpenAI status número'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 5; output = @() } },
            @{ nombre = 'OpenAI status con clave y dos líneas'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = "raro sk-abcdefgh`nsegunda"; output = @() } },
            @{ nombre = 'OpenAI reason lista'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'incomplete'; incomplete_details = @{ reason = @(1, 2) }; output = @() } },
            @{ nombre = 'OpenAI reason con clave y dos líneas'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'incomplete'; incomplete_details = @{ reason = "x sk-ant-abcdef1234`ny" }; output = @() } }
        )
        $r = Correr-Respuestas $casos
        foreach ($n in $r.Keys) { Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar" }
        Igual 'La API rechazó el pedido (400): Invalid header sk-***, task-update ok, sk-ab' $r['Anthropic 400 con clave'].error 'aviso con una clave de Anthropic'
        Igual 'OpenAI: La API rechazó el pedido (400): Incorrect API key provided: sk-*** Check it.' $r['OpenAI 400 con clave enmascarada'].error 'aviso con una clave enmascarada'
        Igual 'OpenAI no completó la respuesta (status failed: Key sk-*** failed); el texto quedó como estaba.' $r['OpenAI failed con clave'].error 'aviso de failed con una clave'
        foreach ($n in 'OpenAI status objeto', 'OpenAI status número') {
            Igual 'OpenAI no completó la respuesta (status ); el texto quedó como estaba.' $r[$n].error "aviso con $n"
        }
        Igual 'OpenAI no completó la respuesta (status raro sk-***); el texto quedó como estaba.' $r['OpenAI status con clave y dos líneas'].error 'aviso de un status con una clave'
        Igual 'La respuesta quedó incompleta; el texto quedó como estaba.' $r['OpenAI reason lista'].error 'aviso con un reason que no es un string'
        Igual 'La respuesta quedó incompleta (x sk-***); el texto quedó como estaba.' $r['OpenAI reason con clave y dos líneas'].error 'aviso de un reason con una clave'
    }

    # 229.md: solo se pega el valor exacto completed. Los valores de la respuesta se comparan distinguiendo mayúsculas;
    # un stop_reason REFUSAL no es refusal, así que su texto se pega.
    Prueba 'respuestas: status, el type de un item, de una parte y de un bloque y stop_reason se comparan exactos' {
        $casos = @(
            @{ nombre = 'COMPLETED'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'COMPLETED'; output = @(Mensaje @('no se pega')) } },
            @{ nombre = 'Incomplete'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'Incomplete'; incomplete_details = @{ reason = 'max_output_tokens' }; output = @(Mensaje @('no se pega')) } },
            @{ nombre = 'item Message'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(@{ type = 'Message'; content = @(@{ type = 'output_text'; text = 'no se pega' }) }) } },
            @{ nombre = 'parte OUTPUT_TEXT'; cfg = $cfgOpenAI; estado = 200; cuerpo = @{ status = 'completed'; output = @(@{ type = 'message'; content = @(@{ type = 'OUTPUT_TEXT'; text = 'no se pega' }) }) } },
            @{ nombre = 'bloque Text'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'end_turn'; content = @(@{ type = 'Text'; text = 'no se pega' }) } },
            @{ nombre = 'stop_reason REFUSAL'; cfg = $cfgAnthropic; estado = 200; cuerpo = @{ stop_reason = 'REFUSAL'; content = @(@{ type = 'text'; text = 'se pega' }) } }
        )
        $r = Correr-Respuestas $casos
        foreach ($n in 'COMPLETED', 'Incomplete', 'item Message', 'parte OUTPUT_TEXT', 'bloque Text') { Afirmar ($null -eq $r[$n].texto) "el caso $n produjo texto para pegar: $($r[$n].texto)" }
        Igual 'OpenAI no completó la respuesta (status COMPLETED); el texto quedó como estaba.' $r['COMPLETED'].error 'aviso con status COMPLETED'
        Igual 'OpenAI no completó la respuesta (status Incomplete); el texto quedó como estaba.' $r['Incomplete'].error 'aviso con status Incomplete'
        foreach ($n in 'item Message', 'parte OUTPUT_TEXT', 'bloque Text') { Igual 'La respuesta llegó vacía; el texto quedó como estaba.' $r[$n].error "aviso con $n" }
        Igual 'se pega' $r['stop_reason REFUSAL'].texto 'texto con stop_reason REFUSAL'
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

    # Sustituto de Enviar-Http de probar.ps1, definido en el ámbito que llama a probar.ps1, que entonces no define el
    # suyo: guarda el pedido (con la clave cambiada por su SHA256) y devuelve el estado y los bytes de una respuesta del
    # proveedor de la URL para que el script termine, o los del JSON de $respuestaDePrueba.Json si una prueba lo puso, o
    # @{ Estado = <n>; Cuerpo = '<json>' } de $respuestaDePrueba.Falla; con Falla @{ SinRespuesta = $true } lanza lo que
    # lanza HttpClient al vencer el plazo (TaskCanceledException) y con @{ SinConexion = '<mensaje>' } un error de
    # conexión con ese mensaje. Los bytes son UTF-8, sin un charset que los
    # nombre, como los de una respuesta application/json. Invoke-RestMethod e Invoke-WebRequest lanzan: probar.ps1 no
    # tiene que llegar a la red por otro camino.
    $capturasDePrueba = New-Object System.Collections.Generic.List[object]
    $respuestaDePrueba = @{ Json = $null; Falla = $null }
    function Invoke-RestMethod { throw 'probar.ps1 llamó a Invoke-RestMethod.' }
    function Invoke-WebRequest { throw 'probar.ps1 llamó a Invoke-WebRequest.' }
    function Enviar-Http([string]$Uri, [hashtable]$Encabezados, [byte[]]$Cuerpo, [int]$TimeoutSec) {
        $vistos = @{}
        foreach ($n in $Encabezados.Keys) {
            $v = $Encabezados[$n]
            if ($n -eq 'x-api-key') { $v = 'sha256:' + (Sha256 $v) }
            elseif ($n -eq 'Authorization') {
                if ($v.StartsWith('Bearer ', [StringComparison]::Ordinal)) { $v = 'Bearer sha256:' + (Sha256 $v.Substring(7)) } else { $v = 'sha256:' + (Sha256 $v) }
            }
            $vistos[$n] = $v
        }
        $capturasDePrueba.Add([pscustomobject]@{ Uri = $Uri; Encabezados = $vistos; Cuerpo = [Text.Encoding]::UTF8.GetString($Cuerpo); TimeoutSec = $TimeoutSec })
        $utf8 = New-Object Text.UTF8Encoding $false
        if ($respuestaDePrueba.Falla) {
            $f = $respuestaDePrueba.Falla
            if ($f.SinRespuesta) { throw (New-Object Threading.Tasks.TaskCanceledException) }
            if ($f.SinConexion) { throw (New-Object Net.WebException $f.SinConexion) }
            return @{ Estado = $f.Estado; Bytes = $utf8.GetBytes([string]$f.Cuerpo) }
        }
        $json = if ($respuestaDePrueba.Json) { $respuestaDePrueba.Json }
        elseif ($Uri -like 'https://api.openai.com/*') {
            '{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"salida de prueba"}]}],"usage":{"input_tokens":10,"output_tokens":5,"input_tokens_details":{"cached_tokens":0}}}'
        } else {
            '{"content":[{"type":"text","text":"salida de prueba"}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}'
        }
        @{ Estado = 200; Bytes = $utf8.GetBytes($json) }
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
                    Escribir-LocalDelCheckout "[general]`r`nthinking=$thinking`r`nfallbacks=$fallbacks`r`n"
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
                Escribir-LocalDelCheckout $local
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
            Escribir-LocalDelCheckout "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`n"
            Poner-Clave $claveO
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos'
            Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('instructions', 'input') @('Authorization', 'Content-Type') $claveO
            Igual $textoCorto (($capturasDePrueba[0].Cuerpo | ConvertFrom-Json).input) 'texto del caso'
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # probar.ps1 aplica las reglas de aceptación del atajo: lo que el atajo no pegaría no se guarda ni vuelve a enviarse
    # en la segunda pasada, y la salida lleva el aviso del atajo.
    $localOpenAIProbar = "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`n"
    Prueba 'probar.ps1: una respuesta que el atajo no pegaría no se guarda ni pasa a la segunda pasada, y la salida dice por qué' {
        $usoA = '"usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}'
        $usoO = '"usage":{"input_tokens":10,"output_tokens":5,"input_tokens_details":{"cached_tokens":0}}'
        $casos = @(
            @{ Que = 'Anthropic cortada por max_tokens'; Provider = 'anthropic'; Motivo = 'cortada por max_tokens'
                Json = '{"stop_reason":"max_tokens","content":[{"type":"text","text":"cortad"}],' + $usoA + '}' },
            @{ Que = 'Anthropic cortada por la ventana de contexto'; Provider = 'anthropic'; Motivo = '(model_context_window_exceeded)'
                Json = '{"stop_reason":"model_context_window_exceeded","content":[{"type":"text","text":"cortad"}],' + $usoA + '}' },
            @{ Que = 'Anthropic con content que no es una lista'; Provider = 'anthropic'; Motivo = 'mal formada (content no es una lista)'
                Json = '{"stop_reason":"end_turn","content":"Hola",' + $usoA + '}' },
            @{ Que = 'Anthropic con refusal'; Provider = 'anthropic'; Motivo = 'no procesó el texto (refusal)'
                Json = '{"stop_reason":"refusal","content":[{"type":"text","text":"no"}],' + $usoA + '}' },
            @{ Que = 'Anthropic completa'; Provider = 'anthropic'; Esperado = 'Texto aceptado'
                Json = '{"stop_reason":"end_turn","content":[{"type":"text","text":"Texto aceptado"}],' + $usoA + '}' },
            @{ Que = 'OpenAI incompleta con texto'; Provider = 'openai'; Motivo = 'incompleta (max_output_tokens)'
                Json = '{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","content":[{"type":"output_text","text":"cortad"}]}],' + $usoO + '}' },
            @{ Que = 'OpenAI con output que no es una lista'; Provider = 'openai'; Motivo = 'mal formada (output no es una lista)'
                Json = '{"status":"completed","output":"Hola",' + $usoO + '}' },
            @{ Que = 'OpenAI con content que no es una lista'; Provider = 'openai'; Motivo = 'mal formada (un mensaje cuyo content no es una lista)'
                Json = '{"status":"completed","output":[{"type":"message","content":"Hola"}],' + $usoO + '}' },
            @{ Que = 'OpenAI con una parte output_text sin texto'; Provider = 'openai'; Motivo = 'mal formada (una parte output_text sin texto)'
                Json = '{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"parcial"},{"type":"output_text"}]}],' + $usoO + '}' },
            @{ Que = 'OpenAI con status failed'; Provider = 'openai'; Motivo = 'no completó la respuesta (status failed: Fallo interno.)'
                Json = '{"status":"failed","error":{"code":"server_error","message":"Fallo interno.\rDetalle"},"output":[],' + $usoO + '}' },
            @{ Que = 'OpenAI con un mensaje de fase desconocida y el final'; Provider = 'openai'; Esperado = 'Texto final'
                Json = '{"status":"completed","output":[{"type":"message","phase":"otra_fase","content":[{"type":"output_text","text":"Borrador. "}]},{"type":"message","phase":"final_answer","content":[{"type":"output_text","text":"Texto final"}]}],' + $usoO + '}' }
        )
        $salida = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.txt'
        $salida2 = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.2.txt'
        try {
            foreach ($c in $casos) {
                if ($c.Provider -eq 'openai') { Escribir-LocalDelCheckout $localOpenAIProbar; Poner-Clave $claveO }
                else { Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Poner-Clave $claveA }
                $respuestaDePrueba.Json = $c.Json
                $capturasDePrueba.Clear()
                Remove-Item $salida, $salida2 -ErrorAction SilentlyContinue
                $tabla = & $probar -Solo pulir-espanol -Casos $casosCorto -SegundaPasada | Out-String
                if ($c.Esperado) {
                    Igual 2 $capturasDePrueba.Count "envíos con $($c.Que) y -SegundaPasada"
                    Igual $c.Esperado ([IO.File]::ReadAllText($salida)) "salida guardada con $($c.Que)"
                    Igual $c.Esperado ([IO.File]::ReadAllText($salida2)) "salida de la segunda pasada con $($c.Que)"
                } else {
                    Igual 1 $capturasDePrueba.Count "envíos con $($c.Que) y -SegundaPasada"
                    Afirmar (-not (Test-Path $salida) -and -not (Test-Path $salida2)) "se guardó la salida de $($c.Que)"
                    Afirmar ($tabla.Contains($c.Motivo)) "la salida no dice '$($c.Motivo)' con $($c.Que): $tabla"
                    Afirmar (-not $tabla.Contains('Detalle')) "la salida de $($c.Que) muestra más que la primera línea del mensaje del proveedor: $tabla"
                }
            }
        } finally { $respuestaDePrueba.Json = $null; Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Enviar-Http devuelve la respuesta de cualquier estado sin seguir redirecciones (lo prueba 'Enviar-Http devuelve
    # los bytes...'); probar.ps1 lee solo un 200. El cuerpo de prueba lleva un texto que no puede aparecer en el motivo
    # de 401 y 403.
    Prueba 'probar.ps1: un 3xx, un 2xx que no es 200 o un error HTTP cortan con el motivo del atajo, sin el mensaje del proveedor con 401 y 403' {
        $citado = 'clave-citada-' + (Aleatorio)
        $casos = @(
            @{ Que = '302'; Provider = 'anthropic'; Falla = @{ Estado = 302 }; Contiene = 'La API respondió con una redirección (302), que no se sigue' },
            @{ Que = '201 con una respuesta completa'; Provider = 'anthropic'; Contiene = 'Error HTTP 201'
                Falla = @{ Estado = 201; Cuerpo = '{"stop_reason":"end_turn","content":[{"type":"text","text":"no se guarda"}]}' } },
            @{ Que = '307 de OpenAI'; Provider = 'openai'; Falla = @{ Estado = 307 }; Contiene = 'OpenAI: La API respondió con una redirección (307), que no se sigue' },
            @{ Que = '400 con dos líneas'; Provider = 'anthropic'; Contiene = 'La API rechazó el pedido (400): Primera línea del error.'; NoContiene = 'Segunda'
                Falla = @{ Estado = 400; Cuerpo = '{"type":"error","error":{"type":"invalid_request_error","message":"Primera línea del error.\rSegunda línea"}}' } }
        )
        foreach ($estado in 401, 403) {
            $casos += @{ Que = "Anthropic $estado"; Provider = 'anthropic'; Contiene = "($estado)"; NoContiene = $citado
                Falla = @{ Estado = $estado; Cuerpo = '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key ' + $citado + '"}}' } }
            $casos += @{ Que = "OpenAI $estado"; Provider = 'openai'; Contiene = "OpenAI: "; NoContiene = $citado
                Falla = @{ Estado = $estado; Cuerpo = '{"error":{"type":"invalid_request_error","code":"invalid_api_key","message":"Incorrect API key provided: ' + $citado + '"}}' } }
        }
        $salida = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.txt'
        try {
            foreach ($c in $casos) {
                if ($c.Provider -eq 'openai') { Escribir-LocalDelCheckout $localOpenAIProbar; Poner-Clave $claveO }
                else { Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Poner-Clave $claveA }
                $respuestaDePrueba.Falla = $c.Falla
                $capturasDePrueba.Clear()
                Remove-Item $salida -ErrorAction SilentlyContinue
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 1 $capturasDePrueba.Count "envíos con $($c.Que)"
                Afirmar ($fallo -and $fallo.Contains($c.Contiene)) "el motivo con $($c.Que) no dice '$($c.Contiene)': $fallo"
                if ($c.NoContiene) { Afirmar (-not $fallo.Contains($c.NoContiene)) "el motivo con $($c.Que) muestra el mensaje del proveedor: $fallo" }
                Afirmar (-not (Test-Path $salida)) "se guardó una salida con $($c.Que)"
            }
        } finally { $respuestaDePrueba.Falla = $null; Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # LeerIni recorta con Trim de AutoHotkey, que solo quita espacios y tabulaciones: un valor seguido de un espacio duro
    # u otro blanco de Unicode lo conserva, y probar.ps1 tiene que leerlo igual.
    Prueba 'probar.ps1: del config.local.ini recorta solo espacios y tabulaciones, como la entrada sin red' {
        $duro = [string][char]0x00A0
        $eme = [string][char]0x2003
        try {
            Escribir-LocalDelCheckout "[general]`r`nmodel=modelo-blanco$duro`r`neffort=high`t `r`n"
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos con un model seguido de un espacio duro'
            $cuerpo = $capturasDePrueba[0].Cuerpo | ConvertFrom-Json
            Igual "modelo-blanco$duro" $cuerpo.model 'model seguido de un espacio duro'
            Igual 'high' $cuerpo.output_config.effort 'effort seguido de una tabulación y un espacio'
            Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('system', 'messages') @('x-api-key', 'content-type') $claveA
            Escribir-LocalDelCheckout "[general]`r`nprovider=anthropic$eme`r`n"
            Igual 3 (Pedido-SinRed 'pulir').Codigo 'código de la entrada sin red con provider seguido de un espacio eme'
            $capturasDePrueba.Clear()
            $fallo = $null
            try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
            Igual 0 $capturasDePrueba.Count 'envíos con provider seguido de un espacio eme'
            Afirmar ($fallo -and $fallo.Contains('Valor no válido en la configuración: provider=')) "el motivo no nombra provider: $fallo"
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # En las expresiones de LeerIni el . no toma un retorno de carro y el $ también va antes de uno que termina la línea:
    # una línea con un retorno de carro suelto en el medio del valor o del nombre de la sección no cuenta, y uno que
    # queda al final después de recortar no pasa al valor.
    Prueba 'probar.ps1: un retorno de carro suelto dentro de una línea del config.local.ini se lee como en la entrada sin red' {
        try {
            Escribir-LocalDelCheckout "[general]`r`nmodel=modelo-a`rb`r`neffort=high`r `r`n[otr`ra]`r`nmax_tokens=4000`r`n"
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos con retornos de carro sueltos en el config.local.ini'
            $cuerpo = $capturasDePrueba[0].Cuerpo | ConvertFrom-Json
            Igual 'claude-sonnet-5-5' $cuerpo.model 'model con un retorno de carro en el medio del valor'
            Igual 'high' $cuerpo.output_config.effort 'effort seguido de un retorno de carro y un espacio'
            Igual 4000 $cuerpo.max_tokens 'max_tokens después de una sección con un retorno de carro en el nombre'
            Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('system', 'messages') @('x-api-key', 'content-type') $claveA
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # El mismo cuerpo en el atajo (respuestas.ahk, con Pedir) y en probar.ps1 da el mismo aviso, o el mismo texto si se
    # pega: claves citadas, status y reason que no son texto y valores del protocolo que solo difieren en mayúsculas.
    Prueba 'probar.ps1: el aviso de cada respuesta es el del atajo, con claves citadas, status y reason que no son texto y valores en otras mayúsculas' {
        $casos = @(
            @{ nombre = 'Anthropic 400 con clave'; Provider = 'anthropic'; Estado = 400; Json = '{"type":"error","error":{"type":"invalid_request_error","message":"Invalid header sk-ant-api03-AbCdEf123456_x, task-update ok, sk-ab"}}' },
            @{ nombre = 'OpenAI 400 con clave enmascarada'; Provider = 'openai'; Estado = 400; Json = '{"error":{"type":"invalid_request_error","message":"Incorrect API key provided: sk-proj-****abcd. Check it."}}' },
            @{ nombre = 'OpenAI failed con clave'; Provider = 'openai'; Estado = 200; Json = '{"status":"failed","error":{"code":"server_error","message":"Key sk-abc.def*ghi failed"},"output":[]}' },
            @{ nombre = 'OpenAI status objeto'; Provider = 'openai'; Estado = 200; Json = '{"status":{"x":1},"output":[]}' },
            @{ nombre = 'OpenAI status número'; Provider = 'openai'; Estado = 200; Json = '{"status":5,"output":[]}' },
            @{ nombre = 'OpenAI status con clave y dos líneas'; Provider = 'openai'; Estado = 200; Json = '{"status":"raro sk-abcdefgh\nsegunda","output":[]}' },
            @{ nombre = 'OpenAI reason lista'; Provider = 'openai'; Estado = 200; Json = '{"status":"incomplete","incomplete_details":{"reason":[1,2]},"output":[]}' },
            @{ nombre = 'OpenAI reason con clave'; Provider = 'openai'; Estado = 200; Json = '{"status":"incomplete","incomplete_details":{"reason":"x sk-ant-abcdef1234\ny"},"output":[]}' },
            @{ nombre = 'OpenAI COMPLETED'; Provider = 'openai'; Estado = 200; Json = '{"status":"COMPLETED","output":[{"type":"message","content":[{"type":"output_text","text":"no se pega"}]}]}' },
            @{ nombre = 'OpenAI Incomplete'; Provider = 'openai'; Estado = 200; Json = '{"status":"Incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}' },
            @{ nombre = 'OpenAI item Message'; Provider = 'openai'; Estado = 200; Json = '{"status":"completed","output":[{"type":"Message","content":[{"type":"output_text","text":"no se pega"}]}]}' },
            @{ nombre = 'Anthropic bloque Text'; Provider = 'anthropic'; Estado = 200; Json = '{"stop_reason":"end_turn","content":[{"type":"Text","text":"no se pega"}]}' },
            @{ nombre = 'Anthropic stop_reason REFUSAL'; Provider = 'anthropic'; Estado = 200; Json = '{"stop_reason":"REFUSAL","content":[{"type":"text","text":"se pega"}]}' }
        )
        $atajo = Correr-Respuestas @($casos | ForEach-Object { @{ nombre = $_.nombre; cfg = $(if ($_.Provider -eq 'openai') { $cfgOpenAI } else { $cfgAnthropic }); estado = $_.Estado; cuerpo = ($_.Json | ConvertFrom-Json) } })
        $salida = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.txt'
        try {
            foreach ($c in $casos) {
                if ($c.Provider -eq 'openai') { Escribir-LocalDelCheckout $localOpenAIProbar; Poner-Clave $claveO }
                else { Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Poner-Clave $claveA }
                if ($c.Estado -eq 200) { $respuestaDePrueba.Json = $c.Json } else { $respuestaDePrueba.Falla = @{ Estado = $c.Estado; Cuerpo = $c.Json } }
                $capturasDePrueba.Clear()
                Remove-Item $salida -ErrorAction SilentlyContinue
                $aviso = $null
                try {
                    $lineas = @(& $probar -Solo pulir-espanol -Casos $casosCorto)
                    $aviso = @($lineas | Where-Object { $_ -is [string] -and $_.StartsWith('No se guardó pulir-espanol\corto: ') } | ForEach-Object { $_.Substring('No se guardó pulir-espanol\corto: '.Length) })[0]
                } catch { $aviso = $_.Exception.Message }
                finally { $respuestaDePrueba.Json = $null; $respuestaDePrueba.Falla = $null }
                Igual 1 $capturasDePrueba.Count "envíos con $($c.nombre)"
                if ($null -ne $atajo[$c.nombre].texto) {
                    Igual $atajo[$c.nombre].texto ([IO.File]::ReadAllText($salida)) "texto guardado con $($c.nombre)"
                } else {
                    Igual $atajo[$c.nombre].error $aviso "aviso de probar.ps1 con $($c.nombre)"
                    Afirmar (-not (Test-Path $salida)) "se guardó la salida de $($c.nombre)"
                }
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Enviar-Http devuelve bytes, sin un charset que los nombre: probar.ps1 los lee como UTF-8, como Utf8Text del atajo.
    # Invoke-RestMethod de Windows PowerShell leía como Latin-1 un application/json sin charset.
    Prueba 'probar.ps1: una respuesta con acentos y sin charset se lee como UTF-8, en la salida, en la segunda pasada y en un error' {
        $acentos = 'canción, ñandú y pingüino'
        $salida = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.txt'
        $salida2 = Join-Path $PSScriptRoot 'salidas\pulir-espanol\corto.2.txt'
        try {
            $respuestaDePrueba.Json = '{"stop_reason":"end_turn","content":[{"type":"text","text":"' + $acentos + '"}]}'
            $capturasDePrueba.Clear()
            Remove-Item $salida, $salida2 -ErrorAction SilentlyContinue
            & $probar -Solo pulir-espanol -Casos $casosCorto -SegundaPasada | Out-Null
            Igual 2 $capturasDePrueba.Count 'envíos con -SegundaPasada'
            Igual $acentos ([IO.File]::ReadAllText($salida)) 'salida guardada'
            Igual $acentos (($capturasDePrueba[1].Cuerpo | ConvertFrom-Json).messages[0].content) 'texto de la segunda pasada'
            $respuestaDePrueba.Json = $null
            $respuestaDePrueba.Falla = @{ Estado = 400; Cuerpo = '{"type":"error","error":{"type":"invalid_request_error","message":"' + $acentos + '"}}' }
            $fallo = $null
            try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
            Igual "La API rechazó el pedido (400): $acentos" $fallo 'aviso de un error con acentos'
        } finally { $respuestaDePrueba.Json = $null; $respuestaDePrueba.Falla = $null }
    }

    # El Enviar-Http real de probar.ps1 contra un servidor de este equipo (localhost), sin pedidos a un proveedor: manda
    # los encabezados y el cuerpo, devuelve el estado y los bytes tal como llegan, también con un error y con un 2xx que
    # no es 200, y no sigue una redirección.
    Prueba 'probar.ps1: Enviar-Http devuelve el estado y los bytes de la respuesta, no sigue redirecciones y lanza TaskCanceledException al vencer el plazo' {
        $ast = [Management.Automation.Language.Parser]::ParseFile($probar, [ref]$null, [ref]$null)
        $def = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Enviar-Http' }, $true)
        Afirmar $def 'probar.ps1 no define Enviar-Http'
        . ([scriptblock]::Create(($def.Extent.Text -replace '^function Enviar-Http', 'function Enviar-HttpReal')))
        $puerto = Get-Random -Minimum 20000 -Maximum 40000
        $base = "http://localhost:$puerto/"
        $listo = Join-Path $temporal ('servidor-' + (Aleatorio))
        $servidor = Start-Job -ArgumentList $base, $listo -ScriptBlock {
            param($base, $listo)
            $l = New-Object Net.HttpListener; $l.Prefixes.Add($base); $l.Start()
            [IO.File]::WriteAllText($listo, 'listo')
            $vistos = New-Object Collections.Generic.List[string]
            try {
                while ($true) {
                    $c = $l.GetContext()
                    $ruta = $c.Request.Url.AbsolutePath
                    $leido = (New-Object IO.StreamReader($c.Request.InputStream, [Text.Encoding]::UTF8)).ReadToEnd()
                    $vistos.Add("$ruta|$($c.Request.Headers['x-prueba'])|$leido")
                    $estado = 200; $cuerpo = '{"t":"canción"}'
                    if ($ruta -eq '/lento') { Start-Sleep 3 }
                    switch ($ruta) {
                        '/creado' { $estado = 201 }
                        '/error' { $estado = 400; $cuerpo = '{"error":{"message":"canción inválida"}}' }
                        '/redir' { $estado = 302; $cuerpo = ''; $c.Response.RedirectLocation = $base + 'destino' }
                    }
                    $b = [Text.Encoding]::UTF8.GetBytes($cuerpo)
                    $c.Response.StatusCode = $estado
                    if ($cuerpo) { $c.Response.ContentType = 'application/json' }
                    $c.Response.ContentLength64 = $b.Length
                    try { $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close() } catch { }
                    if ($ruta -eq '/fin') { break }
                }
            } finally { $l.Stop() }
            $vistos
        }
        try {
            $limite = (Get-Date).AddSeconds(30)
            while (-not (Test-Path $listo)) {
                Afirmar ($servidor.State -eq 'Running' -or $servidor.State -eq 'NotStarted') "el servidor de prueba no arrancó: $($servidor.ChildJobs[0].JobStateInfo.Reason)"
                Afirmar ((Get-Date) -lt $limite) 'el servidor de prueba no arrancó en 30 s'
                Start-Sleep -Milliseconds 100
            }
            $utf8 = New-Object Text.UTF8Encoding $false
            $r = @{}
            foreach ($ruta in 'utf8', 'creado', 'error', 'redir') {
                $r[$ruta] = Enviar-HttpReal ($base + $ruta) @{ 'x-prueba' = 'encabezado' } $utf8.GetBytes('{"pedido":"ñ"}') 10
            }
            $plazo = $null
            try { Enviar-HttpReal ($base + 'lento') @{ 'x-prueba' = 'encabezado' } $utf8.GetBytes('{"pedido":"ñ"}') 1 | Out-Null } catch { $plazo = $_.Exception }
            $cadena = @(); for ($e = $plazo; $e; $e = $e.InnerException) { $cadena += $e.GetType().Name }
            Afirmar ($cadena -contains 'TaskCanceledException') "un plazo vencido no lanzó TaskCanceledException (lanzó: $($cadena -join ' > '))"
            $r['fin'] = Enviar-HttpReal ($base + 'fin') @{ 'x-prueba' = 'encabezado' } $utf8.GetBytes('{"pedido":"ñ"}') 10
            $vistos = @(Receive-Job $servidor -Wait)
            Igual 200 $r['utf8'].Estado 'estado de un 200'
            Igual '{"t":"canción"}' ($utf8.GetString($r['utf8'].Bytes)) 'bytes de un application/json sin charset'
            Igual 201 $r['creado'].Estado 'estado de un 201'
            Igual 400 $r['error'].Estado 'estado de un 400'
            Igual '{"error":{"message":"canción inválida"}}' ($utf8.GetString($r['error'].Bytes)) 'bytes de un 400'
            Igual 302 $r['redir'].Estado 'estado de una redirección'
            Igual '/utf8|encabezado|{"pedido":"ñ"} /creado|encabezado|{"pedido":"ñ"} /error|encabezado|{"pedido":"ñ"} /redir|encabezado|{"pedido":"ñ"} /lento|encabezado|{"pedido":"ñ"} /fin|encabezado|{"pedido":"ñ"}' ($vistos -join ' ') 'pedidos que recibió el servidor (una redirección seguida pediría /destino)'
        } finally { Stop-Job $servidor -ErrorAction SilentlyContinue; Remove-Job $servidor -Force -ErrorAction SilentlyContinue }
    }

    # Un -Solo mal escrito o una carpeta -Casos sin la subcarpeta del prompt no corren nada: probar.ps1 lo dice, nombra
    # la carpeta y sale con error. La corrida en otro proceso no tiene el sustituto, pero no llega a enviar nada.
    Prueba 'probar.ps1: sin ningún caso que coincida lo dice, nombra la carpeta y sale con error' {
        $vacia = Join-Path $temporal ('casos-vacia-' + (Aleatorio))
        New-Item -ItemType Directory $vacia | Out-Null
        foreach ($c in @(@('-Solo mal escrito', @{ Solo = 'pulir-espanl'; Casos = $casosCorto }, $casosCorto), @('-Casos sin subcarpeta', @{ Casos = $vacia }, $vacia))) {
            $argumentos = $c[1]
            $capturasDePrueba.Clear()
            $fallo = $null
            try { & $probar @argumentos | Out-Null } catch { $fallo = $_.Exception.Message }
            Igual 0 $capturasDePrueba.Count "envíos con $($c[0])"
            Afirmar ($fallo -and $fallo.Contains('Ningún caso coincide') -and $fallo.Contains($c[2])) "con $($c[0]) el motivo no dice que ningún caso coincide en $($c[2]): $fallo"
        }
        $archivoClave = Join-Path $vacia 'clave.txt'
        [IO.File]::WriteAllText($archivoClave, 'sk-ant-x')
        $hijo = Start-Process powershell -ArgumentList (Argumentos @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $probar, '-Solo', 'pulir-espanl', '-Casos', $vacia, '-ArchivoClave', $archivoClave)) `
            -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $vacia 'salida.txt') -RedirectStandardError (Join-Path $vacia 'errores.txt')
        Afirmar ($hijo.ExitCode -ne 0) "probar.ps1 salió $($hijo.ExitCode) sin ningún caso que coincida"
    }

    # El atajo manda la selección con los CRLF cambiados por LF y recorta los prompts solo con " `t`r`n"; String.Trim()
    # quitaría también el espacio duro y el salto de página. El prompt de prueba está en la carpeta temporal y
    # config.local.ini lo nombra con una ruta relativa a prompts\.
    Prueba 'probar.ps1: el texto del caso va con LF y el prompt se recorta como en el atajo' {
        $dirPrompt = Join-Path $temporal ('prompt-' + (Aleatorio))
        New-Item -ItemType Directory $dirPrompt | Out-Null
        $rutaPrompt = Join-Path $dirPrompt 'blancos.md'
        $duro = [string][char]0x00A0; $pagina = [string][char]0x000C
        [IO.File]::WriteAllText($rutaPrompt, "$duro Instrucciones de prueba.$pagina$duro`r`n", (New-Object Text.UTF8Encoding $false))
        $dirPrompts = Join-Path $raiz 'prompts'
        Igual ([IO.Path]::GetPathRoot($dirPrompts)) ([IO.Path]::GetPathRoot($rutaPrompt)) 'unidad de la carpeta temporal y del checkout'
        $subir = '..\' * @($dirPrompts.Substring([IO.Path]::GetPathRoot($dirPrompts).Length).Split('\') | Where-Object { $_ }).Count
        $relativa = $subir + $rutaPrompt.Substring([IO.Path]::GetPathRoot($rutaPrompt).Length)
        $casos = Join-Path $temporal ('casos-crlf-' + (Aleatorio))
        New-Item -ItemType Directory (Join-Path $casos 'blancos') | Out-Null
        [IO.File]::WriteAllText((Join-Path $casos 'blancos\crlf.txt'), "línea uno`r`nlínea dos`r`n", (New-Object Text.UTF8Encoding $false))
        try {
            Escribir-LocalDelCheckout "[blancos]`r`nhotkey=^+!F2`r`nprompt=$relativa`r`nlabel=Probando`r`n"
            $capturasDePrueba.Clear()
            & $probar -Solo blancos -Casos $casos | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos'
            $cuerpo = $capturasDePrueba[0].Cuerpo | ConvertFrom-Json
            Igual "línea uno`nlínea dos`n" $cuerpo.messages[0].content 'texto del caso con CRLF'
            Afirmar ($cuerpo.system[0].text.EndsWith("Instrucciones de prueba.$pagina$duro")) 'el prompt perdió el espacio duro o el salto de página del final'
            $sinRed = Pedido-SinRed 'blancos' "línea uno`nlínea dos`n"
            Igual 0 $sinRed.Codigo "entrada sin red ($($sinRed.Errores))"
            Igual (Canonico ($sinRed.Cuerpo | ConvertFrom-Json)) (Canonico $cuerpo) 'cuerpo de probar.ps1 y de la entrada sin red'
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Como el atajo, sin respuesta dentro de timeout_s el motivo es "Sin respuesta en <timeout_s> s"; las otras fallas
    # de conexión siguen diciendo "No se pudo conectar con la API" con su mensaje.
    Prueba 'probar.ps1: sin respuesta en el plazo avisa como el atajo y una falla de conexión dice su motivo' {
        try {
            Escribir-LocalDelCheckout "[general]`r`ntimeout_s=7`r`n"
            foreach ($c in @(@(@{ SinRespuesta = $true }, 'Sin respuesta en 7 s; el texto quedó como estaba.'),
                    @(@{ SinConexion = 'No se puede resolver el nombre del host.' }, 'No se pudo conectar con la API: No se puede resolver el nombre del host.'))) {
                $respuestaDePrueba.Falla = $c[0]
                $capturasDePrueba.Clear()
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 1 $capturasDePrueba.Count "envíos con $($c[1])"
                Igual $c[1] $fallo 'motivo'
            }
        } finally { $respuestaDePrueba.Falla = $null; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Una sección que aparece dos veces en el mismo ini es una sola, como en Agentic Manager: quedan las claves de la
    # primera aparición y una clave repetida toma el valor de la última. probar.ps1 y la entrada sin red leen igual.
    Prueba 'probar.ps1: una sección repetida en el config.local.ini junta sus claves como en la entrada sin red' {
        try {
            Escribir-LocalDelCheckout "[general]`r`nmodel=modelo-repetido`r`neffort=low`r`n[pulir]`r`nmax_tokens=4000`r`n[general]`r`neffort=high`r`n[pulir]`r`ntimeout_s=30`r`n"
            $capturasDePrueba.Clear()
            & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null
            Igual 1 $capturasDePrueba.Count 'envíos'
            $cuerpo = $capturasDePrueba[0].Cuerpo | ConvertFrom-Json
            Igual 'modelo-repetido' $cuerpo.model 'model de la primera aparición de [general]'
            Igual 'high' $cuerpo.output_config.effort 'effort repetido: el de la última aparición'
            Igual 4000 $cuerpo.max_tokens 'max_tokens de la primera aparición de [pulir]'
            Igual 30 $capturasDePrueba[0].TimeoutSec 'timeout_s de la segunda aparición de [pulir]'
            Comparar-ConSinRed $capturasDePrueba[0] $textoCorto @('system', 'messages') @('x-api-key', 'content-type') $claveA
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Una clave pegada por error como valor de una opción no se muestra: la entrada sin red y probar.ps1 la enmascaran
    # como sk-***, igual que el aviso del atajo.
    Prueba 'sin red y probar.ps1: un valor de la configuración con forma de clave entra enmascarado en el motivo' {
        try {
            foreach ($opcion in 'provider', 'max_tokens') {
                Escribir-LocalDelCheckout "[general]`r`n$opcion=$claveInventada`r`n"
                $sinRed = Pedido-SinRed 'pulir'
                Igual 3 $sinRed.Codigo "código de la entrada sin red con $opcion"
                Afirmar ($sinRed.Errores.Contains("Valor no válido en la configuración: $opcion=sk-*** (se admite ")) "la entrada sin red no enmascara $($opcion): $($sinRed.Errores)"
                Afirmar (-not ($sinRed.Salida + $sinRed.Errores).Contains('Inventad')) "la entrada sin red muestra la clave de $opcion"
                $capturasDePrueba.Clear()
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 0 $capturasDePrueba.Count "envíos de probar.ps1 con $opcion"
                Afirmar ($fallo -and $fallo.Contains("$opcion=sk-***") -and -not $fallo.Contains('Inventad')) "probar.ps1 no enmascara $($opcion): $fallo"
            }
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # La entrada sin red da a la selección simulada lo mismo que el atajo a la suya: los CRLF pasan a LF.
    Prueba 'sin red: un texto con CRLF va en el pedido con LF, como lo manda el atajo' {
        $p = Pedido-SinRed 'pulir' "línea uno`r`nlínea dos"
        Igual 0 $p.Codigo "código ($($p.Errores))"
        Igual "línea uno`nlínea dos" (($p.Cuerpo | ConvertFrom-Json).messages[0].content) 'texto del pedido'
        # Solo CRLF pasa a LF: un retorno de carro suelto queda, como en el atajo.
        $p = Pedido-SinRed 'pulir' "uno`rdos`r`ntres"
        Igual 0 $p.Codigo "código con un retorno de carro suelto ($($p.Errores))"
        Igual "uno`rdos`ntres" (($p.Cuerpo | ConvertFrom-Json).messages[0].content) 'texto del pedido con un retorno de carro suelto'
    }

    # Dos claves pegadas sin separación: cada comienzo que nombra el tipo de clave va como segunda clave y, cuando la
    # primera sería entonces de un proveedor, también en el orden inverso. Provider es el de la primera clave.
    $clavesPegadas = @(@{ Que = 'clave de OpenAI seguida sin separación de una de Anthropic'; Provider = 'openai'; Registro = $claveO + $claveA; Archivo = 'sk-xsk-ant-x' })
    foreach ($comienzo in 'sk-proj-', 'sk-svcacct-', 'sk-admin-') {
        $otra = Nuevo-Centinela $comienzo
        $clavesPegadas += @{ Que = "clave de Anthropic seguida sin separación de una $comienzo"; Provider = 'anthropic'; Registro = $claveA + $otra; Archivo = "sk-ant-x${comienzo}x" }
        $clavesPegadas += @{ Que = "clave $comienzo seguida sin separación de una de Anthropic"; Provider = 'openai'; Registro = $otra + $claveA; Archivo = "${comienzo}xsk-ant-x" }
    }
    $otra = Nuevo-Centinela 'sk-or-'
    $clavesPegadas += @{ Que = 'clave de Anthropic seguida sin separación de una sk-or-'; Provider = 'anthropic'; Registro = $claveA + $otra; Archivo = 'sk-ant-xsk-or-x' }
    $clavesPegadas += @{ Que = 'clave de OpenAI seguida sin separación de una sk-or-'; Provider = 'openai'; Registro = $claveO + $otra; Archivo = 'sk-xsk-or-x' }

    # Con -ArchivoClave el archivo lleva solo los comienzos que definen a cada proveedor (sk-ant-, sk-) o a una segunda
    # clave, o un texto sin forma de clave: alcanza para la regla y no se guarda en disco nada parecido a una clave.
    Prueba 'probar.ps1: guarda de proveedor, sin envíos con la clave del registro ni con -ArchivoClave' {
        $archivo = Join-Path $temporal 'clave.txt'
        $casosGuarda = @(
            @{ Que = 'clave de Anthropic con provider=openai'; Provider = 'openai'; Registro = $claveA; Archivo = 'sk-ant-' },
            @{ Que = 'clave de OpenAI con provider=anthropic'; Provider = 'anthropic'; Registro = $claveO; Archivo = 'sk-' },
            @{ Que = 'clave de forma desconocida'; Provider = 'anthropic'; Registro = (Nuevo-Centinela 'desconocida'); Archivo = 'sin-forma-de-clave' },
            @{ Que = 'clave de Anthropic, un espacio y una de OpenAI'; Provider = 'anthropic'; Registro = "$claveA $claveO"; Archivo = 'sk-ant-x sk-x' },
            @{ Que = 'clave de OpenAI, un salto de línea y una de Anthropic'; Provider = 'openai'; Registro = "$claveO`n$claveA"; Archivo = "sk-x`nsk-ant-x" }
        ) + $clavesPegadas
        try {
            foreach ($c in $casosGuarda) {
                Escribir-LocalDelCheckout "[general]`r`nprovider=$($c.Provider)`r`nmodel=modelo-prueba`r`n"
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

    # Un sk- suelto en el cuerpo de una clave aparece por azar: no es una segunda clave.
    Prueba 'probar.ps1: una clave con sk- en el cuerpo es de su proveedor y se envía, del registro y con -ArchivoClave' {
        $archivo = Join-Path $temporal 'clave.txt'
        $casosSk = @(
            @{ Provider = 'openai'; Local = "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=low`r`n"; Archivo = 'sk-abcsk-def' },
            @{ Provider = 'anthropic'; Local = $null; Archivo = 'sk-ant-api03-absk-cd_sk-' })
        try {
            foreach ($c in $casosSk) {
                if ($c.Local) { Escribir-LocalDelCheckout $c.Local } else { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
                $registro = Nuevo-Centinela $c.Provider -ConSk
                Poner-Clave $registro
                [IO.File]::WriteAllText($archivo, $c.Archivo, (New-Object Text.UTF8Encoding $false))
                foreach ($origen in @(@('del registro', $registro, @{}), @('de -ArchivoClave', $c.Archivo, @{ ArchivoClave = $archivo }))) {
                    $extra = $origen[2]
                    $capturasDePrueba.Clear()
                    & $probar -Solo pulir-espanol -Casos $casosCorto @extra | Out-Null
                    Igual 1 $capturasDePrueba.Count "envíos con la clave de $($c.Provider) $($origen[0])"
                    $hash = Sha256 $origen[1]
                    if ($c.Provider -eq 'openai') { Igual "Bearer sha256:$hash" $capturasDePrueba[0].Encabezados['Authorization'] "Authorization con la clave $($origen[0])" }
                    else { Igual "sha256:$hash" $capturasDePrueba[0].Encabezados['x-api-key'] "x-api-key con la clave $($origen[0])" }
                }
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal, $archivo -ErrorAction SilentlyContinue }
    }

    # Lo que falta solo se puede probar sin la clave en config.ini: probar.ps1 corre copiado en una carpeta con la forma
    # de un checkout, con un config.ini sin esa clave.
    Prueba 'probar.ps1: un model, max_tokens o timeout_s que falta o no vale no envía nada y nombra la clave' {
        $casosValor = @(@{ Que = 'timeout_s=0'; Local = "[general]`r`ntimeout_s=0`r`n" }, @{ Que = 'timeout_s=-5'; Local = "[general]`r`ntimeout_s=-5`r`n" },
            @{ Que = 'max_tokens=0'; Local = "[general]`r`nmax_tokens=0`r`n" }, @{ Que = 'max_tokens=mil'; Local = "[general]`r`nmax_tokens=mil`r`n" },
            @{ Que = 'max_tokens=0'; Local = "[general]`r`nprovider=openai`r`nmax_tokens=0`r`n"; Clave = $claveO })
        try {
            foreach ($c in $casosValor) {
                Escribir-LocalDelCheckout $c.Local
                Poner-Clave $(if ($c.Clave) { $c.Clave } else { $claveA })
                $capturasDePrueba.Clear()
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Igual 0 $capturasDePrueba.Count "envíos con $($c.Que)"
                Afirmar ($fallo -and $fallo.Contains("Valor no válido en la configuración: $($c.Que) ")) "el motivo no nombra $($c.Que): $fallo"
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
        foreach ($k in 'model', 'max_tokens', 'timeout_s') {
            $dir = Nueva-Raiz '' -configIni (Config-Sin $k)
            New-Item -ItemType Directory (Join-Path $dir 'tests') | Out-Null
            Copy-Item $probar (Join-Path $dir 'tests\probar.ps1')
            $capturasDePrueba.Clear()
            $fallo = $null
            try { & (Join-Path $dir 'tests\probar.ps1') -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
            Igual 0 $capturasDePrueba.Count "envíos sin $k"
            Afirmar ($fallo -and $fallo.Contains("Falta $k en la configuración")) "el motivo no nombra $k que falta: $fallo"
        }
    }

    # --- Recorrido del atajo -------------------------------------------------------------------------------------

    # El conductor corre dentro de un script que pone un valor propio en el portapapeles antes y lo lee después; ese
    # script devuelve al salir lo que el portapapeles tenía, para no dejar valores de prueba.
    Prueba 'atajo: el conductor no escribe el portapapeles en su resultado y al salir lo deja como estaba' {
        $envoltura = Join-Path $temporal 'portapapeles-conductor.ahk'
        $fuente = @(
            '#Requires AutoHotkey v2.0', '#NoTrayIcon',
            'guardado := ClipboardAll()', 'OnExit((*) => (A_Clipboard := guardado, 0))',
            'A_Clipboard := A_Args[4]', 'ClipWait(2)',
            'codigo := RunWait(''"'' A_AhkPath ''" /ErrorStdOut "'' A_Args[1] ''" "'' A_Args[2] ''" "'' A_Args[3] ''"'')',
            'FileAppend(codigo " " (A_Clipboard == A_Args[4] ? "igual" : "distinto"), "*", "UTF-8-RAW")', 'ExitApp(0)') -join "`r`n"
        [IO.File]::WriteAllText($envoltura, $fuente, (New-Object Text.UTF8Encoding $false))
        $antes = 'antes-' + (Aleatorio)
        $control = 'control-' + (Aleatorio)
        $rutaPlan = Join-Path $temporal 'plan-portapapeles.json'
        $rutaResultado = Join-Path $temporal 'resultado-portapapeles.json'
        $plan = @{ atajo = '{Shift}'; atajo2 = ''; texto = $textoAtajo; portapapeles = $control; accion = 'plazo'
            log = (Join-Path $temporal 'sin-envios.log'); pid = $PID; pidCorrida = $PID; esperaMs = 200 } | ConvertTo-Json
        [IO.File]::WriteAllText($rutaPlan, $plan, (New-Object Text.UTF8Encoding $false))
        $r = Correr-Ahk @($envoltura, (Join-Path $PSScriptRoot 'atajo\conductor.ahk'), $rutaPlan, $rutaResultado, $antes)
        Igual 0 $r.Codigo "código de la envoltura ($($r.Errores))"
        Igual '0 igual' $r.Salida.Trim() 'código del conductor y portapapeles después del conductor'
        $texto = [IO.File]::ReadAllText($rutaResultado)
        Afirmar (-not $texto.Contains($control) -and -not $texto.Contains($antes)) "el resultado del conductor tiene el contenido del portapapeles: $texto"
        Igual 1 ($texto | ConvertFrom-Json).portapapelesIgual 'portapapelesIgual'
    }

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
        # Como el envoltorio, la copia termina sola si esta corrida termina.
        $fuente += "`r`n#Include $(Join-Path $PSScriptRoot 'atajo\transporte-prueba.ahk')`r`nSetTimer(() => ProcessExist(EnvGet(`"TRANSFORMS_PRUEBA_PID`")) || ExitApp(8), 500)`r`nFileAppend(`"listo`", EnvGet(`"TRANSFORMS_PRUEBA_DIR`") `"\listo`", `"UTF-8-RAW`")`r`n"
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
        } finally { Cerrar-Transforms $p }
    }

    Prueba 'atajo: max_tokens, refusal y sin texto avisan y dejan el texto y el portapapeles; la clave se relee del registro' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            foreach ($caso in @(@('max_tokens', (Respuesta-Anthropic 'cortado' 'max_tokens'), 'cortada por max_tokens'), @('refusal', (Respuesta-Anthropic 'no' 'refusal'), '(refusal)'),
                    @('sin texto', @{ stop_reason = 'end_turn'; content = @(@{ type = 'thinking'; thinking = 'x'; signature = 'x' }) }, 'llegó vacía'))) {
                Poner-Respuesta 200 $caso[1]
                $antes = @(Envios).Count
                # Con max_tokens el conductor pulsa Esc al final: tiene que llegarle a él, no a transforms.
                $extra = if ($caso[0] -eq 'max_tokens') { @{ escPropio = 1 } } else { @{} }
                $res = Disparar $p '^!e' 'atajo' 1500 '' $extra
                Igual 1 (@(Envios).Count - $antes) "envíos con $($caso[0])"
                Afirmar-SinCambios $res $caso[0]
                Afirmar-Aviso $res $caso[2] $caso[0]
                if ($caso[0] -eq 'max_tokens') { Igual 1 $res.escRecibido 'Esc en la ventana del conductor después de max_tokens (transforms sigue atendiendo Esc)' }
            }
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $claveNueva = Nuevo-Centinela 'anthropic'
            Poner-Clave $claveNueva
            $res = Disparar $p '^!e'
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'con la clave nueva'
            Igual ('sha256:' + (Sha256 $claveNueva)) (Encabezado (@(Envios)[-1]) 'x-api-key') 'SHA256 de x-api-key después de cambiar el registro'
        } finally { Poner-Clave $claveA; Cerrar-Transforms $p }
    }

    Prueba 'atajo: Esc cancela, un pedido pendiente no admite otro y después se puede volver a pegar' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 1
            $res = Disparar $p '^!e' 'esc' 4000 '' @{ escPropio = 1 }
            Igual 1 $res.escRecibido 'segundo Esc en la ventana del conductor después de cancelar (transforms sigue atendiendo Esc)'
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
        } finally { Cerrar-Transforms $p }
    }

    # Las dos copias de la selección esperan lo mismo: una aplicación que tarda 700 ms en dejar la copia en el
    # portapapeles pasa la primera y también la segunda, y transforms pega.
    Prueba 'atajo: con una copia que tarda 700 ms pega igual' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'atajo' 5000 '' @{ copiaLentaMs = 700 }
            Igual 1 (@(Envios).Count) "envíos (avisos: $($res.avisos -join ' / '))"
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'copia lenta'
        } finally { Cerrar-Transforms $p }
    }

    # Antes de pegar, transforms vuelve a copiar la selección: si ya no es el texto que mandó (otra parte del texto o
    # ninguna), no pega y deja el resultado en el portapapeles. La selección cambia mientras llega la respuesta.
    Prueba 'atajo: si la selección cambió mientras esperaba no pega y deja el resultado en el portapapeles' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            foreach ($c in @(@('otra parte del texto', @(6, 15)), @('sin selección', @(25, 25)))) {
                Poner-Respuesta 200 (Respuesta-Anthropic) 0 1200
                $res = Disparar $p '^!e' 'seleccion' 2500 '' @{ seleccion = $c[1]; portapapelesEsperado = 'RESULTADO DE PRUEBA' }
                Igual $textoAtajo $res.textoFinal "$($c[0]), texto de la ventana"
                Igual 1 $res.portapapelesEsperado "$($c[0]), portapapeles con el resultado"
                Afirmar-Aviso $res 'Cambiaste la selección: el resultado quedó en el portapapeles.' $c[0]
            }
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!e') 'RESULTADO DE PRUEBA' 'con la selección sin cambios'
        } finally { Cerrar-Transforms $p }
    }

    # La consola de las pruebas: conhost con un PowerShell que escribe el archivo Marca si recibe Ctrl+C sin selección
    # (medido el 2026-11-24: con la selección, Ctrl+C copia y no lo corta) y que termina solo, sin escribirlo, si
    # termina esta corrida. Los dos procesos quedan en el registro de la corrida. Devuelve Titulo, Marca y Procesos
    # (primero conhost, después su PowerShell).
    function Abrir-Consola() {
        $dir = Join-Path $temporal ('consola-' + (Aleatorio))
        New-Item -ItemType Directory $dir | Out-Null
        $guion = Join-Path $dir 'consola.ps1'
        $c = [pscustomobject]@{ Titulo = 'consola de prueba de transforms ' + (Aleatorio); Marca = (Join-Path $dir 'recibio-ctrl-c')
            Procesos = (New-Object Collections.Generic.List[object]) }
        [IO.File]::WriteAllText($guion, ("param([string]`$Titulo, [string]`$Marca, [string]`$Texto, [int]`$Corrida)`r`n" +
            "`$Host.UI.RawUI.WindowTitle = `$Titulo`r`nWrite-Host `$Texto`r`n`$sinCorrida = `$false`r`n" +
            "try { while (`$true) { if (-not (Get-Process -Id `$Corrida -ErrorAction SilentlyContinue)) { `$sinCorrida = `$true; break }; Start-Sleep -Milliseconds 200 } }`r`n" +
            "finally { if (-not `$sinCorrida) { [IO.File]::WriteAllText(`$Marca, 'Ctrl+C') } }`r`n"), (New-Object Text.UTF8Encoding $true))
        $conhost = Start-Process conhost.exe -ArgumentList (Argumentos @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guion, '-Titulo', $c.Titulo, '-Marca', $c.Marca, '-Texto', $textoAtajo, '-Corrida', [string]$PID)) -PassThru
        $c.Procesos.Add($conhost); Anotar-Proceso $conhost
        $limite = (Get-Date).AddSeconds(10)
        do {
            Start-Sleep -Milliseconds 200
            $hijo = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($conhost.Id) AND Name='powershell.exe'" | Select-Object -First 1
        } while (-not $hijo -and (Get-Date) -lt $limite)
        Afirmar $hijo 'la consola de prueba no arrancó su PowerShell'
        $ps = Get-Process -Id $hijo.ProcessId
        $c.Procesos.Add($ps); Anotar-Proceso $ps
        $c
    }

    # Primero el PowerShell y después su conhost.
    function Cerrar-Consola($c) { if ($c) { for ($i = $c.Procesos.Count - 1; $i -ge 0; $i--) { Parar $c.Procesos[$i] } } }

    # En una consola la segunda copia sería un Ctrl+C con la selección ya copiada, que corta lo que corre: transforms
    # no la manda, no pega y deja el resultado en el portapapeles.
    Prueba 'atajo: en una consola no vuelve a copiar ni pega y deja el resultado en el portapapeles' {
        $consola = $null
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            $consola = Abrir-Consola
            $marcaCtrlC = $consola.Marca
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'consola' 3000 '' @{ portapapelesEsperado = 'RESULTADO DE PRUEBA'; tituloConsola = $consola.Titulo }
            Igual 1 (@(Envios).Count) "envíos desde la consola (avisos: $($res.avisos -join ' / '))"
            Igual 1 $res.portapapelesEsperado 'portapapeles con el resultado, sin los blancos de los bordes de la selección'
            Afirmar-Aviso $res 'No se pega en una consola: el resultado quedó en el portapapeles.' 'consola'
            Start-Sleep -Milliseconds 500
            Afirmar (-not (Test-Path $marcaCtrlC)) 'la consola recibió un Ctrl+C sin selección: transforms volvió a copiar en ella'
        } finally {
            Cerrar-Consola $consola
            Cerrar-Transforms $p
        }
    }

    # Vaciar el portapapeles para la segunda copia puede esperar hasta un segundo si otro programa lo tiene tomado: si
    # en ese tiempo la persona va a una consola, el Ctrl+C de la segunda copia no puede ir ahí. El conductor toma el
    # portapapeles cuando la respuesta está lista (demora de 800 ms), activa la consola 1000 ms después, cuando
    # transforms ya está esperando para vaciarlo, y lo suelta 150 ms más tarde, antes del segundo de espera.
    Prueba 'atajo: si vas a una consola mientras transforms espera el portapapeles para la segunda copia, no le manda Ctrl+C' {
        $consola = $null
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            $consola = Abrir-Consola
            Poner-Respuesta 200 (Respuesta-Anthropic) 0 800
            $res = Disparar $p '^!e' 'consolaEnSegundaCopia' 2500 '' @{ portapapelesEsperado = 'RESULTADO DE PRUEBA'; tituloConsola = $consola.Titulo; activarMs = 1000 }
            Igual 1 $res.consolaActiva 'la consola llegó a estar activa'
            Start-Sleep -Milliseconds 500
            Afirmar (-not (Test-Path $consola.Marca)) 'la consola recibió el Ctrl+C de la segunda copia'
            Igual $textoAtajo $res.textoFinal 'texto de la ventana de la selección'
            Igual 1 $res.portapapelesEsperado 'portapapeles con el resultado'
            Afirmar-Aviso $res 'Cambiaste de ventana: el resultado quedó en el portapapeles.' 'consola durante la segunda copia'
        } finally {
            Cerrar-Consola $consola
            Cerrar-Transforms $p
        }
    }

    # Un Esc pulsado después de que llegó la respuesta, mientras transforms vuelve a copiar la selección antes de pegar,
    # también cancela: el conductor lo pulsa cuando al Edit le llega el segundo Ctrl+C de transforms. Después deja en el
    # portapapeles otro texto, como si la selección hubiera cambiado: Esc va primero, así que el aviso es el de cancelar
    # y el portapapeles vuelve a tener el valor de control, no el resultado.
    Prueba 'atajo: Esc pulsado durante la segunda copia, con la respuesta ya llegada, cancela sin pegar' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'escEnSegundaCopia' 2000 '' @{ copiaDistinta = 'otro texto seleccionado' }
            Igual 1 $res.escEnviado 'Esc pulsado en la segunda copia'
            Igual 1 (@(Envios).Count) 'envíos'
            Afirmar-SinCambios $res 'Esc en la segunda copia'
            Afirmar-Aviso $res 'Cancelado; el texto quedó como estaba.' 'Esc en la segunda copia'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!e') 'RESULTADO DE PRUEBA' 'después de Esc en la segunda copia'
        } finally { Cerrar-Transforms $p }
    }

    # La segunda copia puede tardar hasta ESPERA_COPIA_MS: si mientras tanto la persona activa otra ventana, Ctrl+V iría
    # a esa. Cuando al Edit le llega el segundo Ctrl+C, el conductor activa otra ventana suya y después deja la copia:
    # transforms no pega en ninguna de las dos y deja el resultado en el portapapeles.
    Prueba 'atajo: si cambiás de ventana durante la segunda copia no pega y deja el resultado en el portapapeles' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'ventanaEnSegundaCopia' 2000 '' @{ portapapelesEsperado = 'RESULTADO DE PRUEBA' }
            Igual 1 $res.otraActiva 'la otra ventana llegó a estar activa'
            Igual 1 (@(Envios).Count) 'envíos'
            Igual $textoAtajo $res.textoFinal 'texto de la ventana de la selección'
            Igual 'texto de la otra ventana' $res.textoOtra 'texto de la otra ventana'
            Igual 1 $res.portapapelesEsperado 'portapapeles con el resultado'
            Afirmar-Aviso $res 'Cambiaste de ventana: el resultado quedó en el portapapeles.' 'cambio de ventana en la segunda copia'
        } finally { Cerrar-Transforms $p }
    }

    # Si además de cambiar de ventana la segunda copia no trajo texto, el aviso es el de la ventana: es lo que la
    # persona tiene que saber para no buscar el texto pegado en la otra.
    Prueba 'atajo: si la segunda copia no trae texto y cambiás de ventana, avisa el cambio de ventana' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'ventanaEnSegundaCopia' 2500 '' @{ sinCopia = 1; portapapelesEsperado = 'RESULTADO DE PRUEBA' }
            Igual 1 $res.otraActiva 'la otra ventana llegó a estar activa'
            Igual $textoAtajo $res.textoFinal 'texto de la ventana de la selección'
            Igual 'texto de la otra ventana' $res.textoOtra 'texto de la otra ventana'
            Igual 1 $res.portapapelesEsperado 'portapapeles con el resultado'
            Afirmar-Aviso $res 'Cambiaste de ventana: el resultado quedó en el portapapeles.' 'segunda copia sin texto y cambio de ventana'
        } finally { Cerrar-Transforms $p }
    }

    # Esc va antes que todo: con Esc y después un cambio de ventana durante la segunda copia, el aviso es el de cancelar
    # y el portapapeles vuelve al valor de control.
    Prueba 'atajo: Esc y un cambio de ventana durante la segunda copia cancelan sin pegar' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'ventanaEnSegundaCopia' 2000 '' @{ escAntes = 1 }
            Igual 1 $res.otraActiva 'la otra ventana llegó a estar activa'
            Igual 'texto de la otra ventana' $res.textoOtra 'texto de la otra ventana'
            Afirmar-SinCambios $res 'Esc y cambio de ventana'
            Afirmar-Aviso $res 'Cancelado; el texto quedó como estaba.' 'Esc y cambio de ventana'
        } finally { Cerrar-Transforms $p }
    }

    # Esc que transforms atiende entre dos consultas de Pedir cancela, aunque en la consulta siguiente llegue una
    # respuesta que es un error del proveedor (cortada por max_tokens). El transporte deja la respuesta lista recién
    # cuando Cancelado está en true.
    Prueba 'atajo: Esc antes de una respuesta que es un error del proveedor avisa que se canceló' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            $errores = @(@('max_tokens', 200, (Respuesta-Anthropic 'cortado' 'max_tokens'), 'max_tokens'),
                @('529', 529, @{ type = 'error'; error = @{ type = 'overloaded_error'; message = 'Overloaded' } }, '(529)'))
            foreach ($c in $errores) {
                Limpiar-Log
                Poner-Respuesta $c[1] $c[2] 0 0 1
                $res = Disparar $p '^!e' 'esc' 4000 '' @{ escPropio = 1 }
                Igual 1 (@(Envios).Count) "envíos con $($c[0])"
                Afirmar-SinCambios $res "Esc antes de $($c[0])"
                Afirmar-Aviso $res 'Cancelado; el texto quedó como estaba.' "Esc antes de $($c[0])"
                Afirmar (-not @($res.avisos | Where-Object { $_.Contains($c[3]) }).Count) "apareció el aviso de $($c[0]) después de Esc (avisos: $($res.avisos -join ' / '))"
                Igual 1 $res.escRecibido "Esc en la ventana del conductor después de cancelar con $($c[0])"
            }
        } finally { Cerrar-Transforms $p }
    }

    # Una clave pegada por error como valor de model o de effort viajaría en el cuerpo del pedido, al proveedor
    # configurado: no se envía nada, ni desde el atajo ni desde probar.ps1, y el aviso la nombra enmascarada. La entrada
    # sin red escribe el mismo motivo y ningún pedido.
    # La clave puede ser todo el valor, ir después de un espacio o estar pegada sin separación al valor que había
    # (claude-sonnet-5-5 o medium seguidos de la clave). Un nombre de modelo afinado, con letras, dígitos y mayúsculas,
    # no es una clave y se manda.
    Prueba 'atajo, sin red y probar.ps1: una clave como valor de model o effort no se envía y se avisa enmascarada' {
        $casos = @(
            @('model', $claveInventada, 'sk-***'), @('effort', $claveInventada, 'sk-***'),
            @('model', "claude-x $claveInventada", 'claude-x sk-***'),
            @('model', "claude-sonnet-5-5$claveLargaO", 'claude-sonnet-5-5sk-***'), @('effort', "medium$claveLargaO", 'mediumsk-***'),
            @('model', "claude-sonnet-5-5$claveLargaA", 'claude-sonnet-5-5sk-***'), @('effort', "medium$claveLargaA", 'mediumsk-***'))
        try {
            $afinado = 'ft:gpt-6-luna:team:helpdesk-triage-classifier-v2:AbCd1234'
            Escribir-LocalDelCheckout "[general]`r`nprovider=openai`r`nmodel=$afinado`r`n"
            $sinRed = Pedido-SinRed 'pulir'
            Igual 0 $sinRed.Codigo "código de la entrada sin red con un modelo afinado ($($sinRed.Errores))"
            Igual $afinado (($sinRed.Cuerpo | ConvertFrom-Json).model) 'modelo afinado en el pedido'
            foreach ($provider in 'anthropic', 'openai') {
                foreach ($caso in $casos) {
                    $opcion = $caso[0]
                    $que = "$opcion=$($caso[2]) con provider=$provider"
                    $esperado = "Valor no válido en la configuración: $opcion=$($caso[2]) (parece una clave de API, que no se manda); no se envió nada."
                    Escribir-LocalDelCheckout "[general]`r`nprovider=$provider`r`n$opcion=$($caso[1])`r`n"
                    $sinRed = Pedido-SinRed 'pulir'
                    Igual 3 $sinRed.Codigo "código de la entrada sin red con $que"
                    Igual $esperado $sinRed.Errores.Trim() "motivo de la entrada sin red con $que"
                    Igual '' $sinRed.Salida "salida de la entrada sin red con $que"
                    Afirmar (-not ($sinRed.Salida + $sinRed.Errores).Contains('Inventad')) "la entrada sin red muestra la clave con $que"
                    $capturasDePrueba.Clear()
                    $fallo = $null
                    try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                    Igual 0 $capturasDePrueba.Count "envíos de probar.ps1 con $que"
                    Afirmar ($fallo -and $fallo.Contains("$opcion=$($caso[2]) (parece una clave de API") -and -not $fallo.Contains('Inventad')) "motivo de probar.ps1 con $($que): $fallo"
                    Limpiar-Log
                    $p = Arrancar-Transforms $envoltorio
                    try {
                        Poner-Respuesta 200 (Respuesta-Anthropic)
                        $res = Disparar $p '^!e' 'atajo' 1500
                        Igual 0 (@(Envios).Count) "envíos del atajo con $que"
                        Afirmar-SinCambios $res $que
                        Afirmar-Aviso $res $esperado $que
                        Afirmar (-not @($res.avisos | Where-Object { $_.Contains('Inventad') }).Count) "el aviso muestra la clave con $que"
                    } finally { Cerrar-Transforms $p }
                }
            }
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # La segunda regla de EnmascararClaves, sola: cada valor va pegado detrás de claude-x, así que la primera regla no
    # lo ve. Cuenta 37 o más caracteres después de sk- y pide un dígito y una mayúscula entre ellos; lo que no la cumple
    # llega al pedido tal como está, desde la entrada sin red, desde probar.ps1 y desde el atajo.
    Prueba 'atajo, sin red y probar.ps1: la regla de la clave pegada pide 37 caracteres con un dígito y una mayúscula' {
        $casos = @(
            @{ Que = '37 caracteres con dígito y mayúscula'; Valor = 'claude-xsk-A1' + ('b' * 35); Rechazado = $true },
            @{ Que = '36 caracteres con dígito y mayúscula'; Valor = 'claude-xsk-A1' + ('b' * 34); Rechazado = $false },
            @{ Que = '40 caracteres con mayúscula y sin dígito'; Valor = 'claude-xsk-A' + ('b' * 39); Rechazado = $false },
            @{ Que = '40 caracteres con dígito y sin mayúscula'; Valor = 'claude-xsk-1' + ('b' * 39); Rechazado = $false },
            @{ Que = '37 caracteres con dígito y mayúscula seguidos de un espacio y más texto'; Valor = 'claude-xsk-A1' + ('b' * 35) + ' high'
                Rechazado = $true; Enmascarado = 'claude-xsk-*** high' },
            @{ Que = '36 caracteres con dígito y mayúscula cortados por dos puntos'; Valor = 'claude-xsk-A1' + ('b' * 34) + ':x'; Rechazado = $false },
            @{ Que = '22 caracteres cortados por un punto y 20 más con dígito y mayúscula'; Valor = 'claude-xsk-A1' + ('b' * 20) + '.B1' + ('b' * 18)
                Rechazado = $false })
        # Cada caso se prueba entero y las fallas se juntan: una regla equivocada puede romper más de uno.
        $fallas = New-Object Collections.Generic.List[string]
        try {
            foreach ($c in $casos) { try {
                $que = $c.Que
                Escribir-LocalDelCheckout "[general]`r`nprovider=anthropic`r`nmodel=$($c.Valor)`r`n"
                $sinRed = Pedido-SinRed 'pulir'
                $capturasDePrueba.Clear()
                $fallo = $null
                try { & $probar -Solo pulir-espanol -Casos $casosCorto | Out-Null } catch { $fallo = $_.Exception.Message }
                Limpiar-Log
                $p = Arrancar-Transforms $envoltorio
                try {
                    Poner-Respuesta 200 (Respuesta-Anthropic)
                    $res = Disparar $p '^!e' 'atajo' 1500
                    $envios = @(Envios)
                } finally { Cerrar-Transforms $p }
                if ($c.Rechazado) {
                    $enmascarado = if ($c.Enmascarado) { $c.Enmascarado } else { 'claude-xsk-***' }
                    $esperado = "Valor no válido en la configuración: model=$enmascarado (parece una clave de API, que no se manda); no se envió nada."
                    Igual 3 $sinRed.Codigo "código de la entrada sin red con $que"
                    Igual $esperado $sinRed.Errores.Trim() "motivo de la entrada sin red con $que"
                    Igual 0 $capturasDePrueba.Count "envíos de probar.ps1 con $que"
                    Afirmar ($fallo -and $fallo.Contains("model=$enmascarado (parece una clave de API")) "motivo de probar.ps1 con $($que): $fallo"
                    Igual 0 $envios.Count "envíos del atajo con $que"
                    Afirmar-SinCambios $res $que
                    Afirmar-Aviso $res $esperado $que
                } else {
                    Igual 0 $sinRed.Codigo "código de la entrada sin red con $que ($($sinRed.Errores))"
                    Igual $c.Valor (($sinRed.Cuerpo | ConvertFrom-Json).model) "model de la entrada sin red con $que"
                    Afirmar (-not $fallo) "probar.ps1 falló con $($que): $fallo"
                    Igual 1 $capturasDePrueba.Count "envíos de probar.ps1 con $que"
                    Igual $c.Valor (($capturasDePrueba[0].Cuerpo | ConvertFrom-Json).model) "model de probar.ps1 con $que"
                    Igual 1 $envios.Count "envíos del atajo con $que (avisos: $($res.avisos -join ' / '))"
                    Igual $c.Valor (($envios[0].cuerpo | ConvertFrom-Json).model) "model del atajo con $que"
                    Afirmar-Pegado $res 'RESULTADO DE PRUEBA' $que
                }
            } catch { $fallas.Add("$($c.Que): $($_.Exception.Message)") } }
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
        Afirmar ($fallas.Count -eq 0) ($fallas -join ' || ')
    }

    # Una clave pegada por error como valor de una opción no se muestra: el aviso la enmascara como sk-***.
    Prueba 'atajo: un valor de la configuración con forma de clave se avisa enmascarado' {
        Escribir-LocalDelCheckout "[general]`r`nprovider=$claveInventada`r`n"
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            $res = Disparar $p '^!e' 'atajo' 1500
            Igual 0 (@(Envios).Count) 'envíos'
            Afirmar-SinCambios $res 'provider con forma de clave'
            Afirmar-Aviso $res 'Valor no válido en la configuración: provider=sk-*** (se admite anthropic, openai); no se envió nada.' 'provider con forma de clave'
            Afirmar (-not @($res.avisos | Where-Object { $_.Contains('Inventad') }).Count) "el aviso muestra la clave (avisos: $($res.avisos -join ' / '))"
        } finally { Cerrar-Transforms $p; Remove-Item $rutaLocal -ErrorAction SilentlyContinue }
    }

    # Con un archivo seleccionado, como en el Explorador, la copia deja en el portapapeles una lista de archivos
    # (CF_HDROP), sola o con texto al lado: no es una selección de texto. El conductor la deja en lugar de copiar el
    # Edit, con un archivo de la carpeta temporal de la prueba: en los dos primeros casos en todas las copias, así que
    # transforms la rechaza en la primera; en el último solo en la segunda copia, antes de pegar, donde la selección
    # que pasó a ser de archivos es una selección que cambió aunque el texto al lado sea el mismo.
    Prueba 'atajo: una lista de archivos en el portapapeles, sola o con texto, no es una selección de texto' {
        $archivo = Join-Path $temporal ('archivo-copiado-' + (Aleatorio) + '.txt')
        [IO.File]::WriteAllText($archivo, 'contenido de prueba', (New-Object Text.UTF8Encoding $false))
        # Cada caso se prueba entero y las fallas se juntan.
        $fallas = New-Object Collections.Generic.List[string]
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            foreach ($conTexto in 0, 1) {
                $que = if ($conTexto) { 'lista de archivos con texto' } else { 'lista de archivos sola' }
                try {
                    $antes = @(Envios).Count
                    $res = Disparar $p '^!e' 'atajo' 2500 '' @{ archivoCopiado = $archivo; conTexto = $conTexto }
                    $nuevos = @(@(Envios) | Select-Object -Skip $antes)
                    $enviado = @($nuevos | ForEach-Object { ($_.cuerpo | ConvertFrom-Json).messages[0].content }) -join ' / '
                    Igual 0 $nuevos.Count "envíos con $que (texto enviado: $enviado)"
                    Afirmar-SinCambios $res $que
                    Igual 'No hay texto seleccionado.' (@($res.avisos) -join ' / ') "avisos con $que"
                } catch { $fallas.Add($_.Exception.Message) }
            }
            $que = 'lista de archivos con texto en la segunda copia'
            try {
                $antes = @(Envios).Count
                $res = Disparar $p '^!e' 'atajo' 2500 '' @{ archivoEnSegunda = $archivo; conTexto = 1; portapapelesEsperado = 'RESULTADO DE PRUEBA' }
                Igual 1 (@(Envios).Count - $antes) "envíos con $que (avisos: $($res.avisos -join ' / '))"
                Igual $textoAtajo $res.textoFinal "$que, texto de la ventana"
                Igual 1 $res.portapapelesEsperado "$que, portapapeles con el resultado"
                Afirmar-Aviso $res 'Cambiaste la selección: el resultado quedó en el portapapeles.' $que
            } catch { $fallas.Add($_.Exception.Message) }
        } finally { Cerrar-Transforms $p }
        Afirmar ($fallas.Count -eq 0) ($fallas -join ' || ')
    }

    # Después de pegar, transforms espera ESPERA_PEGADO_MS antes de devolver el portapapeles: otro atajo en ese momento
    # guardaría el resultado como portapapeles de la persona. El atajo sigue ocupado hasta devolverlo.
    Prueba 'atajo: otro atajo justo después de pegar encuentra el atajo ocupado' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            $res = Disparar $p '^!e' 'segundoAlPegar' 1500 '^!s'
            Igual 1 (@(Envios).Count) "envíos (avisos: $($res.avisos -join ' / '))"
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'segundo atajo después de pegar'
            Afirmar-Aviso $res 'Ya hay un pedido en curso' 'segundo atajo después de pegar'
        } finally { Cerrar-Transforms $p }
    }

    # label es opcional: sin label el aviso de espera muestra el nombre de la sección.
    Prueba 'atajo: un transform sin label muestra su sección y el atajo queda libre' {
        Escribir-LocalDelCheckout "[sinetiqueta]`r`nhotkey=^+!F2`r`nprompt=pulir-espanol.md`r`n"
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 0 800
            $res = Disparar $p '^+!{F2}'
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'transform sin label'
            Afirmar-Aviso $res 'sinetiqueta… (Esc cancela)' 'transform sin label'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!e') 'RESULTADO DE PRUEBA' 'después del transform sin label'
        } finally { Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Cerrar-Transforms $p }
    }

    # Otra aplicación tiene el portapapeles tomado cuando transforms vuelve a copiar: el error devuelve el portapapeles,
    # apaga Esc, avisa y deja el atajo libre. Con la respuesta 500 ms después de que el conductor toma el portapapeles
    # por 1900 ms, la segunda copia falla al segundo (#ClipboardTimeout) y la devolución del portapapeles lo encuentra
    # libre. Después del aviso el conductor pulsa Esc en su ventana: le llega solo si transforms dejó de atenderlo. Que
    # se quitó el aviso de espera no se ve: Avisar usa el mismo tooltip.
    Prueba 'atajo: un error después de tomar el portapapeles lo devuelve, avisa y deja el atajo libre' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 0 500
            $res = Disparar $p '^!e' 'portapapelesTomado' 2500 '' @{ tomadoMs = 1900; escPropio = 1 }
            Afirmar-SinCambios $res 'portapapeles tomado'
            Afirmar-Aviso $res 'El atajo falló: ' 'portapapeles tomado'
            Igual 1 $res.escRecibido 'Esc en la ventana del conductor después del error (transforms sigue atendiendo Esc)'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^!e') 'RESULTADO DE PRUEBA' 'después del portapapeles tomado'
        } finally { Cerrar-Transforms $p }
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
    $desconocidos = @(@('raro-thinking', '^+!F5', '^+!{F5}', 'thinking', 'raro'), @('raro-fallbacks', '^+!F6', '^+!{F6}', 'fallbacks', 'raro'),
        @('raro-provider', '^+!F7', '^+!{F7}', 'provider', 'raro'), @('cero-timeout', '^+!F10', '^+!{F10}', 'timeout_s', '0'),
        @('negativo-max', '^+!F11', '^+!{F11}', 'max_tokens', '-1'), @('texto-timeout', '^+!F12', '^+!{F12}', 'timeout_s', 'abc'))
    foreach ($d in $desconocidos) { $localAtajo += "[$($d[0])]`r`nhotkey=$($d[1])`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`n$($d[3])=$($d[4])`r`n" }
    $localAtajo += "[plazo]`r`nhotkey=^+!F8`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`ntimeout_s=1`r`n"

    Prueba 'atajo: con config.local.ini cada combinación de thinking y fallbacks envía una vez lo de la entrada sin red' {
        Escribir-LocalDelCheckout $localAtajo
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
        } finally { Cerrar-Transforms $p }
    }

    Prueba 'atajo: un valor desconocido o que no vale no envía, avisa nombrando la clave y deja el texto y el portapapeles' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic)
            foreach ($d in $desconocidos) {
                $que = "$($d[3])=$($d[4])"
                $res = Disparar $p $d[2] 'atajo' 1500
                Igual 0 (@(Envios).Count) "envíos con $que"
                Afirmar-SinCambios $res $que
                Afirmar-Aviso $res "configuración: $que " $que
            }
        } finally { Cerrar-Transforms $p }
    }

    # transforms deja un aviso 4 s en pantalla: un disparo cuenta solo los avisos que aparecen después de su atajo.
    # ^+!{F3} no es un atajo de transforms: el disparo que lo pulsa no puede ver ningún aviso.
    Prueba 'atajo: el aviso del disparo anterior no cuenta para un atajo que no corre' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Clave (Nuevo-Centinela 'desconocida')
            $res = Disparar $p '^!e' 'atajo' 1500
            Afirmar (@($res.avisos | Where-Object { $_ -match 'TRANSFORMS_API_KEY' }).Count) "el primer disparo no dejó su aviso (avisos: $($res.avisos -join ' / '))"
            $res = Disparar $p '^+!{F3}' 'atajo' 1500
            Igual 0 @($res.avisos).Count "avisos de un atajo que no corre (avisos: $($res.avisos -join ' / '))"
            Igual 0 (@(Envios).Count) 'envíos'
            Afirmar-SinCambios $res 'atajo que no corre'
        } finally { Poner-Clave $claveA; Cerrar-Transforms $p }
    }

    Prueba 'atajo: al vencer timeout_s aborta, deja todo como estaba y la invocación siguiente pega' {
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-Anthropic) 1
            $res = Disparar $p '^+!{F8}' 'plazo' 3000 '' @{ escPropio = 1 }
            Igual 1 $res.escRecibido 'Esc en la ventana del conductor después del plazo vencido (transforms sigue atendiendo Esc)'
            Igual 1 (@(Envios).Count) 'envíos'
            Igual 1 (@(Eventos | Where-Object evento -eq 'abort').Count) 'Abort al vencer el plazo'
            Afirmar-SinCambios $res 'plazo vencido'
            Poner-Respuesta 200 (Respuesta-Anthropic)
            Afirmar-Pegado (Disparar $p '^+!{F8}') 'RESULTADO DE PRUEBA' 'después del plazo vencido'
        } finally { Cerrar-Transforms $p }
    }
    Remove-Item $rutaLocal -ErrorAction SilentlyContinue

    $localOpenAI = "[general]`r`nprovider=openai`r`nmodel=gpt-prueba`r`neffort=none`r`n[anthro]`r`nhotkey=^+!F9`r`nprompt=pulir-espanol.md`r`nlabel=Probando`r`nprovider=anthropic`r`nmodel=claude-sonnet-5-5`r`neffort=medium`r`n"
    function Respuesta-OpenAI([string]$status = 'completed', $contenido = @(@{ type = 'output_text'; text = 'RESULTADO DE PRUEBA' })) {
        $r = @{ id = 'resp_prueba'; object = 'response'; status = $status; output = @(@{ type = 'message'; role = 'assistant'; content = @($contenido) }) }
        if ($status -eq 'incomplete') { $r.incomplete_details = @{ reason = 'max_output_tokens' } }
        $r
    }

    Prueba 'atajo: con provider=openai envía una vez lo de la entrada sin red, con Bearer y la clave del registro; incomplete y refusal avisan' {
        Escribir-LocalDelCheckout $localOpenAI
        Poner-Clave $claveO
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio @{ TRANSFORMS_API_KEY = (Nuevo-Centinela 'openai') }
        try {
            Poner-Respuesta 200 (Respuesta-OpenAI)
            $res = Disparar $p '^!e'
            Igual 1 (@(Envios).Count) 'envíos'
            Afirmar-Pegado $res 'RESULTADO DE PRUEBA' 'respuesta completa'
            Afirmar-IgualSinRed (@(Envios)[-1]) 'pulir' $claveO
            $casos = @(@('incomplete', (Respuesta-OpenAI 'incomplete'), 'incompleta (max_output_tokens)'),
                @('refusal', (Respuesta-OpenAI 'completed' @(@{ type = 'refusal'; refusal = 'No.' })), 'OpenAI no procesó el texto (refusal)'))
            foreach ($caso in $casos) {
                Poner-Respuesta 200 $caso[1]
                $antes = @(Envios).Count
                $res = Disparar $p '^!e' 'atajo' 1500
                Igual 1 (@(Envios).Count - $antes) "envíos con $($caso[0])"
                Afirmar-SinCambios $res $caso[0]
                Afirmar-Aviso $res $caso[2] $caso[0]
            }
        } finally { Poner-Clave $claveA; Cerrar-Transforms $p }
    }

    # En $localOpenAI, pulir (^!e) toma provider=openai de [general] y [anthro] (^+!F9) define provider=anthropic. El
    # cuarto elemento dice de dónde sale provider en un cruce: con el de [general], el aviso manda a la guía; con el de
    # la sección, la nombra y no manda a la guía, que solo escribe [general].
    Prueba 'atajo: guarda de proveedor, sin envíos y con el aviso que nombra a los dos y, si provider es del transform, su sección' {
        Escribir-LocalDelCheckout $localOpenAI
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            Poner-Respuesta 200 (Respuesta-OpenAI)
            $casos = @(@('clave de Anthropic con provider=openai de [general]', $claveA, '^!e', 'general'), @('clave de OpenAI con provider=anthropic de [anthro]', $claveO, '^+!{F9}', 'seccion'),
                @('clave de forma desconocida con provider=openai', (Nuevo-Centinela 'desconocida'), '^!e', $false),
                @('clave de forma desconocida con provider=anthropic', (Nuevo-Centinela 'desconocida'), '^+!{F9}', $false),
                @('clave de Anthropic, un espacio y una de OpenAI con provider=anthropic', "$claveA $claveO", '^+!{F9}', $false),
                @('clave de OpenAI, un espacio y una de Anthropic con provider=openai', "$claveO $claveA", '^!e', $false),
                @('clave de Anthropic y un salto de línea al final con provider=anthropic', "$claveA`n", '^+!{F9}', $false))
            foreach ($c in $clavesPegadas) {
                $casos += , @("$($c.Que) con provider=$($c.Provider)", $c.Registro, $(if ($c.Provider -eq 'openai') { '^!e' } else { '^+!{F9}' }), $false)
            }
            foreach ($c in $casos) {
                Poner-Clave $c[1]
                $res = Disparar $p $c[2] 'atajo' 1500
                Igual 0 (@(Envios).Count) "envíos con $($c[0])"
                Afirmar-SinCambios $res $c[0]
                if ($c[3]) {
                    $avisos = @($res.avisos | Where-Object { $_ -match 'Anthropic' -and $_ -match 'OpenAI' -and $_ -match 'provider=' })
                    Afirmar $avisos.Count "no apareció el aviso que nombra a los dos proveedores con $($c[0]) (avisos: $($res.avisos -join ' / '))"
                    # Se busca el aviso de este caso por lo que lo distingue.
                    if ($c[3] -eq 'seccion') {
                        $deSeccion = @($avisos | Where-Object { $_.Contains('[anthro]') })
                        Afirmar ($deSeccion.Count -and -not @($deSeccion | Where-Object { $_.Contains('guía') }).Count) "el aviso no nombra la sección [anthro] o manda a la guía (avisos: $($avisos -join ' / '))"
                    } else {
                        Afirmar (@($avisos | Where-Object { $_.Contains('guía') }).Count -and -not @($avisos | Where-Object { $_.Contains('[pulir]') }).Count) "el aviso no manda a la guía o nombra una sección (avisos: $($avisos -join ' / '))"
                    }
                } else {
                    Afirmar (@($res.avisos | Where-Object { $_ -match 'sk-ant-' -and $_ -match 'TRANSFORMS_API_KEY' }).Count) "no apareció el aviso de clave desconocida con $($c[0]) (avisos: $($res.avisos -join ' / '))"
                }
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Cerrar-Transforms $p }
    }

    # Un sk- suelto en el cuerpo de una clave aparece por azar: no es una segunda clave.
    Prueba 'atajo: una clave con sk- en el cuerpo es de su proveedor y se envía una vez' {
        Escribir-LocalDelCheckout $localOpenAI
        Limpiar-Log
        $p = Arrancar-Transforms $envoltorio
        try {
            foreach ($c in @(@('openai', '^!e', (Respuesta-OpenAI)), @('anthropic', '^+!{F9}', (Respuesta-Anthropic)))) {
                $clave = Nuevo-Centinela $c[0] -ConSk
                Poner-Clave $clave
                Poner-Respuesta 200 $c[2]
                $antes = @(Envios).Count
                $res = Disparar $p $c[1]
                $nuevos = @(Envios)
                Igual 1 ($nuevos.Count - $antes) "envíos con la clave de $($c[0]) (avisos: $($res.avisos -join ' / '))"
                Afirmar-Pegado $res 'RESULTADO DE PRUEBA' "clave de $($c[0])"
                $hash = Sha256 $clave
                $esperado = $(if ($c[0] -eq 'openai') { @('Authorization', "Bearer sha256:$hash") } else { @('x-api-key', "sha256:$hash") })
                $deClave = foreach ($e in $nuevos[-1].encabezados) { if ($e[0] -eq 'x-api-key' -or $e[0] -eq 'Authorization') { "$($e[0]): $($e[1])" } }
                Igual "$($esperado[0]): $($esperado[1])" ($deClave -join ' | ') "encabezado de la clave de $($c[0])"
            }
        } finally { Poner-Clave $claveA; Remove-Item $rutaLocal -ErrorAction SilentlyContinue; Cerrar-Transforms $p }
    }

    # --- Instancia residente -------------------------------------------------------------------------------------

    # transforms.ahk corre con el transporte real: sin clave guardada (ni en su entorno, que Info-Proceso limpia), un
    # atajo pulsado por error mientras tanto solo avisa que falta la clave y no manda nada.
    Prueba 'instancia residente: la entrada sin red no cambia el PID de transforms.ahk' {
        Quitar-Clave | Out-Null
        Afirmar (-not (Leer-EstadoClave).Existe) 'TRANSFORMS_API_KEY sigue guardada antes de arrancar transforms.ahk'
        $p = [Diagnostics.Process]::Start((Info-Proceso @((Join-Path $raiz 'transforms.ahk'), $marcaProceso) $null $false))
        Anotar-Proceso $p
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
        } finally { Parar $p; Poner-Clave $claveA }
    }
} finally {
    $sinQuitar = New-Object Collections.Generic.List[string]
    foreach ($p in $script:procesos) { if ($p -ne $script:guardian) { try { Parar $p } catch { } } }
    # Con transforms ya parado, que puede escribir el portapapeles después de que terminó un conductor: el portapapeles
    # vuelve a tener lo que tenía al empezar la corrida.
    if ($script:guardian) {
        try { [IO.File]::WriteAllText($senalPortapapeles, '') } catch { }
        if (-not $script:guardian.WaitForExit(10000) -or $script:guardian.ExitCode -ne 0) {
            Parar $script:guardian
            $sinQuitar.Add('No se devolvió el portapapeles que había al empezar la corrida.')
        }
    }
    $env:TRANSFORMS_API_KEY = $envOriginal
    # Lo que el registro de la corrida nombra y ya no es lo que dice queda como está y se avisa. Si algo no se pudo
    # quitar, el registro queda para que lo quite la corrida siguiente. En los dos casos la corrida sale 1.
    try {
        $fin = Limpiar-Registro $script:registro
        foreach ($r in $fin.Dejado) { $sinQuitar.Add("No se quitó $($r.TrimEnd('.')).") }
        Remove-Item -LiteralPath $script:rutaRegistro
        if (-not (Get-ChildItem -LiteralPath $script:dirRegistros -Force)) { Remove-Item -LiteralPath $script:dirRegistros }
    } catch { $sinQuitar.Add("$($_.Exception.Message) El registro $($script:rutaRegistro) queda para la corrida siguiente.") }
    $mutex.ReleaseMutex()
}

$fallas = @($script:resultados | Where-Object { -not $_.Paso })
Write-Host ''
Write-Host "$($script:resultados.Count) pruebas, $($script:resultados.Count - $fallas.Count) pasaron, $($fallas.Count) fallaron."
if ($script:reintentos) { Write-Host "Disparos repetidos porque transforms no pudo copiar la selección: $($script:reintentos)." }
foreach ($l in $sinQuitar) { Write-Host "Limpieza: $l" -ForegroundColor Red }
if ($fallas.Count -or $sinQuitar.Count) { exit 1 }
exit 0
