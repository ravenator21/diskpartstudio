# DiskPart Studio

A dark, point-and-click app for partitioning, cleaning and formatting disks on Windows. It runs the built-in DiskPart tool for you, so there is nothing to install and no commands to type.

> **Warning:** this app erases disks. Double-check the disk you pick. It asks you to type the disk number before anything destructive runs, and it will not touch the disk Windows is running from. Use it at your own risk and see the [License](#license) (no warranty).

## Download and run

1. Go to **[Releases](../../releases)** and download `DiskPartStudio-v9.1.zip`.
2. Right-click the zip, choose **Properties**, tick **Unblock**, and click **OK**.
3. Right-click the zip, choose **Extract All**, then open the folder and double-click **`Start-DiskPartStudio.vbs`**. Click **Yes** on the Windows prompt.

That's it. Needs Windows 10 or 11. Older builds are also in Releases, but the latest is the one to use. The first time, it offers to add itself to the Start menu so you can search for it (or use the three-dot menu later).

## What it does

- Pick a disk from cards that show its size, type, partitions and health.
- Quick, force and full clean. Convert GPT/MBR. Create, format, resize, delete and hide partitions. Assign drive letters.
- Runs jobs in the background, several at once on different disks, each with its own Stop button.
- Works on BitLocker and old Windows disks that Disk Management refuses to clear.
- **Three-dot menu:** removable-only mode, make a bootable USB from a Windows ISO, clean up your C: drive, add to the Start menu.
- Follows your Windows language (English, Spanish, French, German, Portuguese, Russian, Chinese). Remembers its window size and position.

## Antivirus and SmartScreen

Some antivirus programs and Windows SmartScreen may warn about this app. That is a false alarm, and here is why it happens:

- The script is **not code-signed** (certificates cost money), so Windows shows "unknown publisher".
- It asks for **administrator rights** and starts PowerShell hidden. That is how it controls disks, but scanners often treat the same pattern as suspicious.

What you can do:

- **Read the code.** It is plain text. Open `DiskPartStudio.ps1` in Notepad.
- **Verify your download** with the checksum below.
- If the `.vbs` launcher is blocked, right-click `DiskPartStudio.ps1` and choose **Run with PowerShell** instead.
- If Defender quarantines a file, open **Windows Security > Virus & threat protection > Protection history** and choose **Allow on device**.

Only download it from this page.

## Verify your download

The SHA-256 checksum of `DiskPartStudio-v9.1.zip` is:

```
150002d57def02ca35eaa7de9d86dc108a698004b0226514a464e87742b85c42
```

Check yours in PowerShell (run it in the folder with the zip):

```powershell
Get-FileHash .\DiskPartStudio-v9.1.zip -Algorithm SHA256
```

or in Command Prompt:

```
certutil -hashfile DiskPartStudio-v9.1.zip SHA256
```

If the numbers match, the file is exactly the one published here.

## Languages

The app uses your Windows display language automatically. To force one, create a file called `lang.txt` next to the script containing `es`, `fr`, `de`, `pt`, `ru`, `zh` or `en`. To add a language, edit `languages.txt` (save as UTF-8) and add a column. Translations are first drafts, so corrections are welcome.

## Contributing

Bug reports, translations and ideas are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). Release history is in [CHANGELOG.md](CHANGELOG.md).

## Notes

- The Custom Script box is unrestricted by design (you still type `RUN` to confirm). Windows will not let you delete the drive it is running from; do that from the Windows installer's command prompt (Shift+F10).
- The bootable USB maker handles Windows installer ISOs. It formats the USB as FAT32 and uses at most the first 30 GB of a larger stick.
- Settings are stored in `%LOCALAPPDATA%\DiskPartStudio`. Delete that folder to reset everything.

## License

GNU General Public License, version 3 or (at your option) any later version (GPL-3.0-or-later). You can use, study, change and share this program, but anything you distribute that is based on it must also stay open source under the same license. See the [LICENSE](LICENSE) file. There is no warranty.
