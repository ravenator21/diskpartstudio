# Contributing

Thanks for helping! This project is licensed under the GPL-3.0-or-later, so anything you contribute is shared under the same license.

## Report a bug
Open an issue and fill in the template. The most useful things are your Windows version, the **version number shown in the window title**, and the text from the **Output Log** (use the *Copy log* button).

## Add or fix a translation
1. Open `languages.txt` in Notepad (save it as **UTF-8**).
2. The first real line starts with `@lang|`. Add your two-letter code at the end of it, for example `|ja`.
3. Add a translation at the end of **every** row, after a `|`. Keep placeholders like `{0}` exactly as they are. An empty cell falls back to English.
4. Open a pull request, or paste the file into an issue.

## Code changes
The whole app is one PowerShell script, `DiskPartStudio.ps1`. Keep it plain ASCII (use `[char]0xE712`-style escapes for symbols) so Windows PowerShell 5.1 reads it correctly. Test on a spare USB drive, never on a disk you care about.
