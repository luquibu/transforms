#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include %A_LineFile%\..\..\..\lib\json.ahk

; Conductor de las pruebas del atajo. Corre en un proceso distinto del de transforms: crea su ventana con un Edit,
; selecciona el texto, le da el foco, deja un valor de control en el portapapeles, espera a que transforms no muestre
; ningún aviso (sinAvisoPrevio, 1 o 0) y dispara el atajo con entrada de teclado sintética. Después junta lo que quedó:
; el texto del Edit, si el portapapeles conserva el valor de control (portapapelesIgual, 1 o 0; el contenido del
; portapapeles no va al resultado) y los avisos que transforms mostró después de pulsar el atajo. Al salir,
; también por un error, devuelve al portapapeles lo que tenía cuando arrancó.
;
; Uso: AutoHotkey64.exe conductor.ahk <plan.json> <resultado.json>
; El plan trae: atajo, texto, portapapeles, accion, log (envios.log del transporte de prueba), pid (de transforms),
; esperaMs y, para la acción "ocupado", atajo2. Acciones:
;   atajo    dispara y espera a que el texto cambie (y 800 ms más) o a que pasen esperaMs.
;   esc      dispara, espera el envío y pulsa Esc.
;   ocupado  dispara, espera el envío, dispara atajo2 y cuenta los envíos nuevos; después pulsa Esc.
;   plazo    dispara y espera esperaMs sin hacer nada más.
; Las acciones que siguen usan "demora" del transporte de prueba: actúan cuando la respuesta ya está lista y todavía no
; llegó a transforms (el evento "respuesta" del log), y después esperan esperaMs.
;   seleccion          cambia la selección del Edit a plan["seleccion"] ([inicio, fin], en caracteres).
;   escAlResponder     pulsa Esc.
;   portapapelesTomado toma el portapapeles durante tomadoMs, como otra aplicación que lo tiene abierto.
;   segundoAlPegar     dispara, espera a que el texto cambie y dispara atajo2 enseguida; después espera esperaMs.
;   consola            en lugar del Edit usa una consola (conhost con cmd) que muestra el texto, selecciona todo con
;                      Ctrl+A y dispara; espera esperaMs y cierra la consola. textoFinal queda vacío.
; Si el plan trae portapapelesEsperado, el resultado dice si el portapapeles terminó con ese texto
; (portapapelesEsperado, 1 o 0), también sin su contenido.

portapapelesInicial := ClipboardAll()
OnExit((*) => (A_Clipboard := portapapelesInicial, 0))
OnError((e, *) => (FileAppend("Error en el conductor: " e.Message " (línea " e.Line ")`n", "**", "UTF-8-RAW"), ExitApp(9), 1))

plan := Json.Load(FileRead(A_Args[1], "UTF-8"))
resultado := Map("avisos", [])
avisos := Map()

if plan["accion"] = "consola"
    Consola()
else
    Ventana()
resultado["portapapelesIgual"] := A_Clipboard == plan["portapapeles"] ? 1 : 0
if plan.Has("portapapelesEsperado")
    resultado["portapapelesEsperado"] := A_Clipboard == plan["portapapelesEsperado"] ? 1 : 0
for aviso in avisos
    resultado["avisos"].Push(aviso)
FileAppend(Json.Dump(resultado), A_Args[2], "UTF-8-RAW")
ExitApp(0)

Ventana() {
    g := Gui("+AlwaysOnTop", "Prueba de transforms")
    campo := g.AddEdit("w500", plan["texto"])
    g.Show()
    WinActivate("ahk_id " g.Hwnd)
    resultado["activa"] := WinWaitActive("ahk_id " g.Hwnd, , 3) ? 1 : 0
    campo.Focus()
    SendMessage(0xB1, 0, -1, campo)  ; EM_SETSEL: todo el texto
    A_Clipboard := plan["portapapeles"]
    ClipWait(2)
    ; El servicio del portapapeles de Windows lo abre después de cada cambio: se le da tiempo antes de disparar.
    Sleep(600)
    resultado["foco"] := (WinActive("ahk_id " g.Hwnd) && ControlGetFocus("ahk_id " g.Hwnd) = campo.Hwnd) ? 1 : 0
    resultado["seleccion"] := EditGetSelectedText(campo) == plan["texto"] ? 1 : 0
    if resultado["activa"] && resultado["foco"] && resultado["seleccion"] {
        antes := Pulsar(plan["atajo"])
        respuestasAntes := Respuestas()
        switch plan["accion"] {
            case "atajo":
                fin := A_TickCount + plan["esperaMs"]
                cambio := false
                while A_TickCount < fin {
                    Observar()
                    if !cambio && campo.Value != plan["texto"] {
                        cambio := true
                        fin := A_TickCount + 800
                    }
                }
            case "esc":
                Esperar(() => Envios() > antes, 3000)
                Sleep(200)
                SendInput("{Esc}")
                Esperar(() => Abortos() > 0, 3000)
                Esperar(() => false, 600)
            case "ocupado":
                Esperar(() => Envios() > antes, 3000)
                Sleep(200)
                SendInput(plan["atajo2"])
                Esperar(() => false, 800)
                resultado["enviosDurante"] := Envios() - antes
                SendInput("{Esc}")
                Esperar(() => Abortos() > 0, 3000)
                Esperar(() => false, 600)
            case "plazo":
                Esperar(() => false, plan["esperaMs"])
            case "seleccion":
                Esperar(() => Respuestas() > respuestasAntes, 3000)
                SendMessage(0xB1, plan["seleccion"][1], plan["seleccion"][2], campo)
                Esperar(() => false, plan["esperaMs"])
            case "escAlResponder":
                Esperar(() => Respuestas() > respuestasAntes, 3000)
                SendInput("{Esc}")
                Esperar(() => false, plan["esperaMs"])
            case "portapapelesTomado":
                Esperar(() => Respuestas() > respuestasAntes, 3000)
                DllCall("OpenClipboard", "Ptr", g.Hwnd)
                Esperar(() => false, plan["tomadoMs"])
                DllCall("CloseClipboard")
                Esperar(() => false, plan["esperaMs"])
            case "segundoAlPegar":
                Esperar(() => campo.Value != plan["texto"], 5000)
                SendInput(plan["atajo2"])
                Esperar(() => false, plan["esperaMs"])
        }
    }
    resultado["textoFinal"] := campo.Value
}

Consola() {
    titulo := "consola de prueba de transforms " A_TickCount
    Run('conhost.exe cmd.exe /d /k title ' titulo ' & echo ' plan["texto"], , , &pidConhost)
    try {
        resultado["activa"] := 0
        if WinWait(titulo, , 5) {
            WinActivate(titulo)
            resultado["activa"] := WinWaitActive(titulo, , 3) ? 1 : 0
        }
        A_Clipboard := plan["portapapeles"]
        ClipWait(2)
        Sleep(600)
        Send("^a")
        Sleep(300)
        resultado["foco"] := WinActive(titulo) ? 1 : 0
        resultado["seleccion"] := 1
        if resultado["activa"] && resultado["foco"] {
            Pulsar(plan["atajo"])
            Esperar(() => false, plan["esperaMs"])
        }
    } finally {
        try ProcessClose(WinGetPID(titulo))
        ProcessClose(pidConhost)
    }
    resultado["textoFinal"] := ""
}

; Espera a que transforms no muestre ningún aviso, pulsa el atajo y devuelve los envíos que había antes.
Pulsar(atajo) {
    ; transforms deja un aviso 4 s en pantalla: el de un disparo anterior no puede contar como de este.
    resultado["sinAvisoPrevio"] := Esperar(() => !WinExist("ahk_class tooltips_class32 ahk_pid " plan["pid"]), 6000) ? 1 : 0
    avisos.Clear()
    antes := Envios()
    SendInput(atajo)
    return antes
}

; Espera hasta que condicion() sea verdadera o pasen ms milisegundos, juntando los avisos mientras tanto.
Esperar(condicion, ms) {
    fin := A_TickCount + ms
    while A_TickCount < fin {
        Observar()
        if condicion()
            return true
    }
    return false
}

Observar() {
    global avisos
    for hw in WinGetList("ahk_class tooltips_class32 ahk_pid " plan["pid"]) {
        t := TextoTooltip(hw, plan["pid"])
        if t != ""
            avisos[t] := 1
    }
    Sleep(50)
}

Envios() => ContarEventos('"evento":"envio"')
Abortos() => ContarEventos('"evento":"abort"')
Respuestas() => ContarEventos('"evento":"respuesta"')

ContarEventos(marca) {
    if !FileExist(plan["log"])
        return 0
    ; El transporte de prueba puede estar escribiendo: si el archivo está tomado, se reintenta.
    loop 50 {
        try {
            contenido := FileRead(plan["log"], "UTF-8")
            break
        } catch {
            if A_Index = 50
                return 0
            Sleep(20)
        }
    }
    n := 0
    loop parse contenido, "`n", "`r"
        if InStr(A_LoopField, marca)
            n++
    return n
}

; El texto de un tooltip de otro proceso: TTM_ENUMTOOLSW y TTM_GETTEXTW necesitan la estructura y el búfer en la
; memoria de ese proceso.
TextoTooltip(hw, pid) {
    static TAM_INFO := 72, CARACTERES := 2048
    proc := DllCall("OpenProcess", "UInt", 0x0008 | 0x0010 | 0x0020, "Int", 0, "UInt", pid, "Ptr")
    if !proc
        return ""
    remoto := DllCall("VirtualAllocEx", "Ptr", proc, "Ptr", 0, "UPtr", TAM_INFO + CARACTERES * 2, "UInt", 0x3000, "UInt", 0x04, "Ptr")
    info := Buffer(TAM_INFO, 0)
    NumPut("UInt", TAM_INFO, info, 0)
    DllCall("WriteProcessMemory", "Ptr", proc, "Ptr", remoto, "Ptr", info, "UPtr", TAM_INFO, "Ptr", 0)
    texto := ""
    try {
        if SendMessage(0x43A, 0, remoto, hw, , , , , 500) {  ; TTM_ENUMTOOLSW
            DllCall("ReadProcessMemory", "Ptr", proc, "Ptr", remoto, "Ptr", info, "UPtr", TAM_INFO, "Ptr", 0)
            NumPut("Ptr", remoto + TAM_INFO, info, 48)  ; lpszText
            DllCall("WriteProcessMemory", "Ptr", proc, "Ptr", remoto, "Ptr", info, "UPtr", TAM_INFO, "Ptr", 0)
            SendMessage(0x438, CARACTERES, remoto, hw, , , , , 500)  ; TTM_GETTEXTW
            buf := Buffer(CARACTERES * 2, 0)
            DllCall("ReadProcessMemory", "Ptr", proc, "Ptr", remoto + TAM_INFO, "Ptr", buf, "UPtr", CARACTERES * 2, "Ptr", 0)
            texto := StrGet(buf, "UTF-16")
        }
    }
    DllCall("VirtualFreeEx", "Ptr", proc, "Ptr", remoto, "UPtr", 0, "UInt", 0x8000)
    DllCall("CloseHandle", "Ptr", proc)
    return texto
}
