#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon

; Guarda en memoria el portapapeles al arrancar y lo devuelve cuando aparece el archivo <señal> o cuando termina el
; proceso <pid> (la corrida de tests\correr-pruebas.ps1); después termina. El contenido no se escribe en ningún archivo.
; Escribe <listo> cuando ya lo guardó. Sale 0 si lo devolvió.
;
; Uso: AutoHotkey64.exe guardar-portapapeles.ahk <pid> <señal> <listo>

guardado := ClipboardAll()
FileAppend("listo", A_Args[3], "UTF-8-RAW")
while !FileExist(A_Args[2]) && ProcessExist(A_Args[1])
    Sleep(100)
A_Clipboard := guardado
ExitApp(0)
