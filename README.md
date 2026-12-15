# diskpartstudio
a vibe coded app that uses diskpart and makes it an app alowing you two for examle clean two disk at ounce 

DISKPART STUDIO v7
==================

HOW TO RUN
1. Right-click the downloaded .zip > Properties > tick "Unblock" > OK.
2. Extract the WHOLE folder somewhere new (not on top of an old copy).
3. Double-click  Start-DiskPartStudio.vbs  and click Yes on the Windows admin prompt.

CHECK YOU HAVE THE RIGHT VERSION
The first line of the Output Log must say "DiskPart Studio v7". The window title says v7 too.
If it does not, you are running an old copy. A browser may have saved the new script as
"DiskPartStudio (1).ps1", which the launcher ignores. Delete old copies and extract this zip fresh.

NOTES
- Needs Windows 10 or 11 (built-in PowerShell 5.1 and DiskPart). Nothing to install.
- Only the disk holding the running Windows (C:) is locked. Every other disk can be cleaned.
- Maximize: the square button in the top bar, double-click the top bar, or press F11.
- Several jobs can run at once on different disks. Each job has a Stop chip at the top.
- If it does not open, look for  %TEMP%\DiskPartStudio-error.txt
- SmartScreen/antivirus may warn because the script is unsigned and asks for admin rights.
- To remove it: delete the folder.
