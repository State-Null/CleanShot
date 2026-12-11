Option Explicit
Dim fso, sh, scriptDir, compiler, args, i
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
compiler = scriptDir & "\compile_timelapse.py"
args = ""
For i = 0 To WScript.Arguments.Count - 1
    args = args & " """ & WScript.Arguments(i) & """"
Next
sh.Run "python """ & compiler & """" & args, 0, False
