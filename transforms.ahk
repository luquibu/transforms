#Requires AutoHotkey v2.0
#SingleInstance Force
#Include %A_LineFile%\..\lib\json.ahk
#Include %A_LineFile%\..\lib\configuracion.ahk
#Include %A_LineFile%\..\lib\pedido.ahk
#Include %A_LineFile%\..\lib\proveedores.ahk

; Transforms: seleccioná texto, apretá el atajo de un transform y la respuesta del modelo reemplaza la selección.
; Atajos, modelo y prompts salen de config.ini, config.local.ini y prompts\. La carga de la configuración y el pedido
; están en lib\, que también usa la entrada sin red de tests\.

; Tiempo que se espera antes de restaurar el portapapeles: algunas apps (Teams) leen el pegado con demora.
ESPERA_PEGADO_MS := 400
; Tiempo que se espera cada copia de la selección: la primera y la segunda, antes de pegar. Las dos esperan lo mismo:
; una aplicación que pasa la primera también pasa la segunda. Medido el 2026-11-24: la copia llegó al portapapeles en
; 32 ms o menos en un Edit y en un RichEdit, con 30 caracteres y con un millón seleccionados. Sin selección no llega
; nada, y este segundo es la demora del aviso.
ESPERA_COPIA_MS := 1000
; Clases de las ventanas de consola, medidas el 2026-11-24: la consola de Windows (conhost), Windows Terminal y mintty
; (la de Git Bash). Ahí la segunda copia sería un Ctrl+C sin selección, que corta lo que corre.
CLASES_CONSOLA := ["ConsoleWindowClass", "CASCADIA_HOSTING_WINDOW_CLASS", "mintty"]

SplitPath(A_LineFile, , &Raiz)
; Desde que un atajo toma el portapapeles hasta que lo devuelve: otro atajo en ese tiempo guardaría como portapapeles de
; la persona lo que este dejó en él.
Ocupado := false
; Esc cancela el pedido en curso: está activo desde el envío hasta que se decide pegar.
EscActivo := false

A_IconTip := "Transforms"
A_TrayMenu.Delete()
A_TrayMenu.Add("Recargar", (*) => Reload())
A_TrayMenu.Add("Abrir carpeta de prompts", (*) => Run(Raiz "\prompts"))
A_TrayMenu.Add()
A_TrayMenu.Add("Salir", (*) => ExitApp())

CargarTransforms()

; Registra un atajo por cada transform de la configuración (cada sección distinta de [general]).
CargarTransforms() {
    for nombre, cfg in LeerTransforms(Raiz) {
        try {
            if cfg is Error
                throw cfg
            Hotkey(cfg["hotkey"], Transformar.Bind(cfg))
        } catch as e
            MsgBox("No se pudo cargar el transform [" nombre "]: " e.Message, "Transforms", "Icon!")
    }
}

; Copia la selección, la manda al modelo y pega el resultado. Ante cualquier falla, también un error que no se
; previó, devuelve el portapapeles, apaga Esc, quita el aviso de espera y avisa; el texto queda como estaba.
Transformar(cfg, *) {
    global Ocupado, EscActivo
    if Ocupado {
        Avisar(EscActivo ? "Ya hay un pedido en curso; Esc lo cancela." : "Ya hay un pedido en curso.")
        return
    }
    ; La clave se lee en cada pedido y primero del registro: el entorno del proceso es el del arranque (también después
    ; de Recargar) y no ve una clave guardada más tarde.
    clave := RegRead("HKCU\Environment", "TRANSFORMS_API_KEY", "")
    if clave = ""
        clave := EnvGet("TRANSFORMS_API_KEY")
    if clave = "" {
        Avisar("Falta la variable de entorno TRANSFORMS_API_KEY.")
        return
    }

    Ocupado := true
    aviso := ""
    try {
        guardado := ClipboardAll()
        quedaResultado := false
        try
            aviso := CopiarYPegar(cfg, clave, &quedaResultado)
        catch as e
            aviso := FallaDelAtajo(e)
        try Hotkey("Esc", "Off")
        EscActivo := false
        ToolTip()
        if !quedaResultado
            A_Clipboard := guardado
    } catch as e
        aviso := FallaDelAtajo(e)
    finally
        Ocupado := false
    if aviso != ""
        Avisar(aviso)
}

; Copia la selección, la manda y pega el resultado si la selección sigue siendo el texto que se mandó. Devuelve el aviso
; que hay que mostrar, o "" si pegó (después de ESPERA_PEGADO_MS). quedaResultado queda en true si el resultado quedó en
; el portapapeles en lugar de pegarse. Un Esc antes de pegar cancela, aunque la respuesta ya haya llegado.
CopiarYPegar(cfg, clave, &quedaResultado) {
    global Cancelado, EscActivo
    A_Clipboard := ""
    Send("^c")
    ; Con archivos seleccionados, como en el Explorador, la copia deja una lista de archivos: no hay texto seleccionado,
    ; aunque haya texto al lado. Se mira antes de leer el portapapeles como texto.
    if !ClipWait(ESPERA_COPIA_MS / 1000) || HayArchivos() || Trim(A_Clipboard, " `t`r`n") = ""
        return "No hay texto seleccionado."
    texto := NormalizarSeleccion(A_Clipboard)
    ventana := WinExist("A")

    Cancelado := false
    SetTimer(OcultarAviso, 0)
    ; label es opcional: sin label el aviso muestra el nombre de la sección.
    ToolTip(cfg.Get("label", cfg["transform"]) "… (Esc cancela)")
    Hotkey("Esc", Cancelar, "On")
    EscActivo := true
    ; Un Esc que ya se atendió gana también si Pedir terminó con otra falla: Pedir sale del ciclo en cuanto la respuesta
    ; está lista, sin volver a mirar Cancelado, y esa respuesta puede ser un error del proveedor.
    try
        resultado := Pedir(cfg, clave, texto)
    catch as e
        return Cancelado ? "Cancelado; el texto quedó como estaba." : e.Message
    ToolTip()

    ; El modelo no conserva los espacios y saltos de línea de los bordes; se reponen los de la selección.
    RegExMatch(texto, "^\s*", &inicio)
    RegExMatch(texto, "\s*$", &fin)
    resultado := inicio[0] Trim(StrReplace(resultado, "`r`n", "`n"), " `t`n") fin[0]
    resultado := StrReplace(resultado, "`n", "`r`n")

    motivo := ""
    if !WinActive(ventana) {
        try {
            WinActivate(ventana)
            activa := WinWaitActive(ventana, , 1)
        } catch
            activa := false
        if !activa
            motivo := "Cambiaste de ventana: el resultado quedó en el portapapeles."
    }
    if motivo = "" && EsConsola(ventana)
        motivo := "No se pega en una consola: el resultado quedó en el portapapeles."
    if motivo = "" {
        switch SegundaCopia(texto, ventana) {
            case "ventana": motivo := "Cambiaste de ventana: el resultado quedó en el portapapeles."
            case "distinta": motivo := "Cambiaste la selección: el resultado quedó en el portapapeles."
        }
    }

    ; Un Esc atendido hasta acá cancela; desde acá ya no se atiende, y nada interrumpe el pegado.
    Critical("On")
    try {
        if Cancelado
            return "Cancelado; el texto quedó como estaba."
        try Hotkey("Esc", "Off")
        EscActivo := false
        A_Clipboard := resultado
        ; La segunda copia puede tardar hasta ESPERA_COPIA_MS, y escribir el portapapeles hasta un segundo si otro
        ; programa lo tiene tomado: si mientras tanto cambiaste de ventana, Ctrl+V iría a la otra. La ventana se mira
        ; justo antes de pegar y, si cambió, ese es el aviso aunque hubiera otro motivo. No se la vuelve a traer.
        if !WinActive(ventana)
            motivo := "Cambiaste de ventana: el resultado quedó en el portapapeles."
        if motivo != "" {
            quedaResultado := true
            return motivo
        }
        Send("^v")
    } finally
        Critical("Off")
    Sleep(ESPERA_PEGADO_MS)
    return ""
}

; Vuelve a copiar la selección. Devuelve "igual" si sigue siendo el texto que se mandó y "distinta" si no (sin
; selección no llega nada al portapapeles en ESPERA_COPIA_MS, y una selección que pasó a ser de archivos deja una lista
; de archivos). Devuelve "ventana", sin mandar Ctrl+C, si después de vaciar el portapapeles la ventana de la selección
; ya no es la activa: vaciarlo puede esperar hasta un segundo si otro programa lo tiene tomado, y el Ctrl+C iría a la
; otra ventana, que puede ser una consola.
SegundaCopia(texto, ventana) {
    A_Clipboard := ""
    if !WinActive(ventana)
        return "ventana"
    Send("^c")
    if !ClipWait(ESPERA_COPIA_MS / 1000) || HayArchivos()
        return "distinta"
    return NormalizarSeleccion(A_Clipboard) == texto ? "igual" : "distinta"
}

; Dice si el portapapeles tiene una lista de archivos (CF_HDROP), tenga o no texto al lado. ClipWait la acepta como si
; fuera texto, y A_Clipboard la lee como las rutas de los archivos.
HayArchivos() => DllCall("IsClipboardFormatAvailable", "UInt", 15)

EsConsola(ventana) {
    try clase := WinGetClass(ventana)
    catch
        return false
    for c in CLASES_CONSOLA
        if clase == c
            return true
    return false
}

FallaDelAtajo(e) => "El atajo falló: " PrimeraLinea(e.Message) "; el texto quedó como estaba."

Cancelar(*) {
    global Cancelado
    Cancelado := true
}

Avisar(mensaje) {
    ToolTip(mensaje)
    SetTimer(OcultarAviso, -4000)
}

OcultarAviso() => ToolTip()
