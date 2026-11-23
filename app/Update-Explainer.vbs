Dim shell, scriptPath
scriptPath = Replace(WScript.ScriptFullName, WScript.ScriptName, "Update-Explainer.ps1")
Set shell = CreateObject("WScript.Shell")
shell.Run "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & scriptPath & """ -Boot", 0, False
