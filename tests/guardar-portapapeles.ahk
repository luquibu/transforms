#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon

; Guarda en memoria el portapapeles al arrancar y lo devuelve cuando aparece el archivo <señal> o cuando termina el
; proceso <pid> (la corrida de tests\correr-pruebas.ps1); después termina. El contenido no se escribe en ningún archivo.
; Escribe <listo> cuando ya lo guardó. Sale 0 si lo devolvió y 3 si otro programa tuvo el portapapeles tomado durante
; los dos intentos (unos dos segundos). Nunca muestra el cuadro de error de AutoHotkey: correr-pruebas.ps1 lo esperaría
; sin que nadie lo cierre.
;
; Uso: AutoHotkey64.exe guardar-portapapeles.ahk <pid> <señal> <listo>

OnError((*) => (ExitApp(3), 1))
guardado := ClipboardAll()
FileAppend("listo", A_Args[3], "UTF-8-RAW")
while !FileExist(A_Args[2]) && ProcessExist(A_Args[1])
    Sleep(100)
; Cada intento espera el portapapeles un segundo antes de fallar; A_ClipboardTimeout no acorta esa espera (medido el
; 2026-11-24: con 200, seis intentos tardaron 7 s).
loop 2 {
    try {
        A_Clipboard := guardado
        ExitApp(0)
    } catch
        Sleep(150)
}
ExitApp(3)
