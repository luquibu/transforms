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

SplitPath(A_LineFile, , &Raiz)
Ocupado := false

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

; Copia la selección, la manda al modelo y pega el resultado. Ante cualquier falla deja el texto y el portapapeles como estaban.
Transformar(cfg, *) {
    global Ocupado, Cancelado
    if Ocupado {
        Avisar("Ya hay un pedido en curso; Esc lo cancela.")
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

    guardado := ClipboardAll()
    A_Clipboard := ""
    Send("^c")
    if !ClipWait(1) || Trim(A_Clipboard, " `t`r`n") = "" {
        A_Clipboard := guardado
        Avisar("No hay texto seleccionado.")
        return
    }
    texto := StrReplace(A_Clipboard, "`r`n", "`n")
    ventana := WinExist("A")

    Ocupado := true
    Cancelado := false
    SetTimer(OcultarAviso, 0)
    ToolTip(cfg["label"] "… (Esc cancela)")
    Hotkey("Esc", Cancelar, "On")
    try
        resultado := Pedir(cfg, clave, texto)
    catch as e
        falla := e.Message
    Hotkey("Esc", "Off")
    ToolTip()
    Ocupado := false

    if IsSet(falla) {
        A_Clipboard := guardado
        Avisar(falla)
        return
    }

    ; El modelo no conserva los espacios y saltos de línea de los bordes; se reponen los de la selección.
    RegExMatch(texto, "^\s*", &inicio)
    RegExMatch(texto, "\s*$", &fin)
    resultado := inicio[0] Trim(StrReplace(resultado, "`r`n", "`n"), " `t`n") fin[0]
    resultado := StrReplace(resultado, "`n", "`r`n")

    if !WinActive(ventana) {
        try {
            WinActivate(ventana)
            activa := WinWaitActive(ventana, , 1)
        } catch
            activa := false
        if !activa {
            A_Clipboard := resultado
            Avisar("Cambiaste de ventana: el resultado quedó en el portapapeles.")
            return
        }
    }
    A_Clipboard := resultado
    Send("^v")
    Sleep(ESPERA_PEGADO_MS)
    A_Clipboard := guardado
}

Cancelar(*) {
    global Cancelado
    Cancelado := true
}

Avisar(mensaje) {
    ToolTip(mensaje)
    SetTimer(OcultarAviso, -4000)
}

OcultarAviso() => ToolTip()
