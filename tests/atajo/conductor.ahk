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
; pidCorrida (de correr-pruebas.ps1: si ese proceso termina, el conductor también), esperaMs y, para la acción
; "ocupado", atajo2. Acciones:
;   atajo    dispara y espera a que el texto cambie (y 800 ms más) o a que pasen esperaMs.
;   esc      dispara, espera el envío y pulsa Esc.
;   ocupado  dispara, espera el envío, dispara atajo2 y cuenta los envíos nuevos; después pulsa Esc.
;   plazo    dispara y espera esperaMs sin hacer nada más.
; Las acciones que siguen usan "demora" del transporte de prueba: actúan cuando la respuesta ya está lista y todavía no
; llegó a transforms (el evento "respuesta" del log), y después esperan esperaMs.
;   seleccion          cambia la selección del Edit a plan["seleccion"] ([inicio, fin], en caracteres).
;   portapapelesTomado toma el portapapeles durante tomadoMs, como otra aplicación que lo tiene abierto.
;   consolaEnSegundaCopia  toma el portapapeles, a los activarMs activa la consola de título plan["tituloConsola"]
;                      (consolaActiva, 1 si llegó a estar activa) y 150 ms después suelta el portapapeles.
; Las demás:
;   escEnSegundaCopia  dispara y, cuando al Edit le llega el segundo Ctrl+C de transforms (la segunda copia de la
;                      selección, después de que llegó la respuesta), pulsa Esc y recién después hace la copia: deja en
;                      el portapapeles el texto seleccionado, o plan["copiaDistinta"] si el plan lo trae. Después espera
;                      esperaMs.
;   ventanaEnSegundaCopia  como escEnSegundaCopia, pero en lugar de pulsar Esc activa otra ventana del conductor, con
;                      su propio Edit, y después hace la copia. Con plan["escAntes"] pulsa Esc antes de activar la otra
;                      ventana; con plan["sinCopia"] no deja nada en el portapapeles, como una selección vacía. El
;                      resultado trae textoOtra (el texto de ese Edit al final) y otraActiva (1 si llegó a estar
;                      activa).
;   segundoAlPegar     dispara, espera a que el texto cambie y dispara atajo2 enseguida; después espera esperaMs.
;   consola            en lugar del Edit usa la consola de título plan["tituloConsola"], que abre y cierra
;                      correr-pruebas.ps1: selecciona todo con Ctrl+A, dispara y espera esperaMs. textoFinal queda
;                      vacío.
; Opciones del plan:
;   portapapelesEsperado  el resultado dice si el portapapeles terminó con ese texto (portapapelesEsperado, 1 o 0),
;                         también sin su contenido; en la consola, sin los blancos de los bordes.
;   copiaLentaMs          el Edit no copia con Ctrl+C: deja el texto seleccionado en el portapapeles esos ms después,
;                         como una aplicación lenta.
;   archivoCopiado        el Edit no copia con Ctrl+C: deja en el portapapeles una lista de archivos (CF_HDROP) con
;                         ese archivo, como el Explorador con un archivo seleccionado; con conTexto, también el texto
;                         seleccionado (CF_UNICODETEXT) al lado.
;   archivoEnSegunda      como archivoCopiado, pero solo en el segundo Ctrl+C (la segunda copia de transforms, antes
;                         de pegar): el primero copia el texto del Edit como siempre.
;   escPropio             al final pulsa Esc y el resultado dice si llegó a la ventana del conductor (escRecibido, 1 o
;                         0): no llega si transforms sigue atendiendo Esc.

portapapelesInicial := ClipboardAll()
OnExit((*) => (A_Clipboard := portapapelesInicial, 0))
OnError((e, *) => (FileAppend("Error en el conductor: " e.Message " (línea " e.Line ")`n", "**", "UTF-8-RAW"), ExitApp(9), 1))

plan := Json.Load(FileRead(A_Args[1], "UTF-8"))
; Si la corrida se corta (se cierra su consola), el conductor no sigue mandando teclas.
SetTimer(() => ProcessExist(plan["pidCorrida"]) || ExitApp(8), 500)
resultado := Map("avisos", [])
avisos := Map()

if plan["accion"] = "consola"
    Consola()
else
    Ventana()
resultado["portapapelesIgual"] := A_Clipboard == plan["portapapeles"] ? 1 : 0
; En la consola, transforms repone alrededor del resultado los bordes de la selección, que la consola decide (un salto
; de línea al final o no): se compara sin los espacios ni saltos de línea de los bordes.
if plan.Has("portapapelesEsperado")
    resultado["portapapelesEsperado"] := (plan["accion"] = "consola" ? Trim(A_Clipboard, " `t`r`n") : A_Clipboard) == plan["portapapelesEsperado"] ? 1 : 0
for aviso in avisos
    resultado["avisos"].Push(aviso)
FileAppend(Json.Dump(resultado), A_Args[2], "UTF-8-RAW")
ExitApp(0)

Ventana() {
    g := Gui("+AlwaysOnTop", "Prueba de transforms")
    campo := g.AddEdit("w500", plan["texto"])
    estado := {esc: false, copias: 0, escEnviado: false, otraActiva: false, copiasArchivo: 0}
    g.OnEvent("Escape", (*) => estado.esc := true)
    if plan["accion"] = "ventanaEnSegundaCopia" {
        otra := Gui("+AlwaysOnTop", "Otra ventana de la prueba de transforms")
        campoOtra := otra.AddEdit("w500", "texto de la otra ventana")
    }
    if plan.Has("copiaLentaMs")
        OnMessage(0x100, CopiaLenta)  ; WM_KEYDOWN
    if plan.Has("archivoCopiado")
        OnMessage(0x100, CopiaArchivos)  ; WM_KEYDOWN
    if plan.Has("archivoEnSegunda")
        OnMessage(0x100, ArchivosEnSegunda)  ; WM_KEYDOWN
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
        ; Antes de pulsar: con la respuesta inmediata, el evento ya puede estar en el log cuando Pulsar vuelve.
        respuestasAntes := Respuestas()
        if plan["accion"] = "escEnSegundaCopia" || plan["accion"] = "ventanaEnSegundaCopia"
            OnMessage(0x100, SegundaCopia)  ; WM_KEYDOWN
        antes := Pulsar(plan["atajo"])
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
            case "escEnSegundaCopia":
                Esperar(() => estado.escEnviado, 5000)
                resultado["escEnviado"] := estado.escEnviado ? 1 : 0
                Esperar(() => false, plan["esperaMs"])
            case "ventanaEnSegundaCopia":
                Esperar(() => estado.copias >= 2, 5000)
                Esperar(() => false, plan["esperaMs"])
                resultado["otraActiva"] := estado.otraActiva ? 1 : 0
                resultado["textoOtra"] := campoOtra.Value
            case "consolaEnSegundaCopia":
                Esperar(() => Respuestas() > respuestasAntes, 3000)
                DllCall("OpenClipboard", "Ptr", g.Hwnd)
                Esperar(() => false, plan["activarMs"])
                WinActivate(plan["tituloConsola"])
                resultado["consolaActiva"] := WinWaitActive(plan["tituloConsola"], , 1) ? 1 : 0
                Esperar(() => false, 150)
                DllCall("CloseClipboard")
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
        if plan.Get("escPropio", 0) {
            SendInput("{Esc}")
            Esperar(() => estado.esc, 1000)
            resultado["escRecibido"] := estado.esc ? 1 : 0
        }
    }
    resultado["textoFinal"] := campo.Value

    ; Con OnClipboardChange (pulsar Esc al segundo vaciado del portapapeles) una corrida del 2026-11-24 no vio el segundo
    ; vaciado y no pulsó Esc; el Ctrl+C llega siempre al Edit. Esc no se pulsa acá, con el Ctrl de transforms todavía
    ; abajo: el conductor se queda con la tecla, pulsa Esc (o activa la otra ventana) cuando transforms terminó de
    ; mandar Ctrl+C y después deja la copia en el portapapeles, así transforms atiende Esc, o ve la otra ventana activa,
    ; antes de ver la copia.
    SegundaCopia(wParam, lParam, msg, hwnd) {
        if estado.copias >= 2 || hwnd != campo.Hwnd || wParam != 0x43 || DllCall("GetKeyState", "Int", 0x11, "Short") >= 0
            return
        estado.copias += 1
        if estado.copias < 2
            return
        SetTimer(plan["accion"] = "escEnSegundaCopia" ? EscYCopia : VentanaYCopia, -50)
        return 0
    }

    EscYCopia() {
        seleccionado := EditGetSelectedText(campo)
        SendInput("{Esc}")
        estado.escEnviado := true
        Sleep(150)
        A_Clipboard := plan.Get("copiaDistinta", seleccionado)
    }

    VentanaYCopia() {
        seleccionado := EditGetSelectedText(campo)
        if plan.Get("escAntes", 0) {
            SendInput("{Esc}")
            estado.escEnviado := true
            Sleep(150)
        }
        otra.Show()
        WinActivate("ahk_id " otra.Hwnd)
        estado.otraActiva := WinWaitActive("ahk_id " otra.Hwnd, , 2) ? true : false
        campoOtra.Focus()
        Sleep(150)
        if !plan.Get("sinCopia", 0)
            A_Clipboard := seleccionado
    }

    CopiaArchivos(wParam, lParam, msg, hwnd) {
        if hwnd != campo.Hwnd || wParam != 0x43 || DllCall("GetKeyState", "Int", 0x11, "Short") >= 0
            return
        texto := plan.Get("conTexto", 0) ? EditGetSelectedText(campo) : ""
        SetTimer(() => PonerArchivos(g.Hwnd, plan["archivoCopiado"], texto), -50)
        return 0
    }

    ArchivosEnSegunda(wParam, lParam, msg, hwnd) {
        if hwnd != campo.Hwnd || wParam != 0x43 || DllCall("GetKeyState", "Int", 0x11, "Short") >= 0
            return
        estado.copiasArchivo += 1
        if estado.copiasArchivo != 2
            return
        texto := plan.Get("conTexto", 0) ? EditGetSelectedText(campo) : ""
        SetTimer(() => PonerArchivos(g.Hwnd, plan["archivoEnSegunda"], texto), -50)
        return 0
    }

    CopiaLenta(wParam, lParam, msg, hwnd) {
        if hwnd != campo.Hwnd || wParam != 0x43 || DllCall("GetKeyState", "Int", 0x11, "Short") >= 0
            return
        seleccionado := EditGetSelectedText(campo)
        SetTimer(() => A_Clipboard := seleccionado, -plan["copiaLentaMs"])
        return 0
    }
}

Consola() {
    titulo := plan["tituloConsola"]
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

; Deja en el portapapeles una lista de archivos con ruta (CF_HDROP, un DROPFILES con rutas UTF-16) y, si texto no está
; vacío, ese texto como CF_UNICODETEXT.
PonerArchivos(hwnd, ruta, texto) {
    tam := 20 + (StrLen(ruta) + 2) * 2
    h := DllCall("GlobalAlloc", "UInt", 0x42, "UPtr", tam, "Ptr")  ; GMEM_MOVEABLE | GMEM_ZEROINIT
    p := DllCall("GlobalLock", "Ptr", h, "Ptr")
    NumPut("UInt", 20, p, 0)  ; pFiles: las rutas empiezan después de la estructura
    NumPut("UInt", 1, p, 16)  ; fWide
    StrPut(ruta, p + 20, "UTF-16")
    DllCall("GlobalUnlock", "Ptr", h)
    DllCall("OpenClipboard", "Ptr", hwnd)
    DllCall("EmptyClipboard")
    DllCall("SetClipboardData", "UInt", 15, "Ptr", h)  ; CF_HDROP
    if texto != "" {
        ht := DllCall("GlobalAlloc", "UInt", 0x42, "UPtr", (StrLen(texto) + 1) * 2, "Ptr")
        StrPut(texto, DllCall("GlobalLock", "Ptr", ht, "Ptr"), "UTF-16")
        DllCall("GlobalUnlock", "Ptr", ht)
        DllCall("SetClipboardData", "UInt", 13, "Ptr", ht)  ; CF_UNICODETEXT
    }
    DllCall("CloseClipboard")
}
