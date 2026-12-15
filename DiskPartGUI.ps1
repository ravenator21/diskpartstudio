#Requires -Version 5.1
<#
  DiskPart GUI - buttons for DiskPart partitioning and cleaning commands.
  Run:  right-click > Run with PowerShell   (or use Start-DiskPartGUI.bat)
  It asks for Administrator rights automatically.
  Red buttons are destructive: you must type a confirmation, and actions on the
  disk/volume Windows is running from are blocked.
#>

# ---------- self-elevate ----------
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:diskRows  = @{}
$script:volRows   = @{}
$script:lastCtl   = $null
$script:sysDisk   = $null
$script:sysLetter = $env:SystemDrive.Substring(0,1)
try { $script:sysDisk = (Get-Partition -DriveLetter $script:sysLetter -ErrorAction Stop).DiskNumber } catch { }

# ---------- helpers ----------
function Write-Log([string]$m) { $script:txtLog.AppendText($m + "`r`n") }

function Show-Msg([string]$m, [string]$icon = 'Warning') {
    [void][System.Windows.Forms.MessageBox]::Show($m, 'DiskPart GUI', 'OK', $icon)
}

function Invoke-DP([string[]]$Cmds) {
    $tmp = Join-Path $env:TEMP ("dp_" + [guid]::NewGuid().ToString('N') + ".txt")
    try {
        [IO.File]::WriteAllLines($tmp, $Cmds, [Text.Encoding]::ASCII)
        (& "$env:SystemRoot\System32\diskpart.exe" /s $tmp 2>&1 | Out-String)
    }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

function Confirm-Danger([string]$title, [string]$token, [string]$detail) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'Confirm destructive action'
    $f.ClientSize = New-Object System.Drawing.Size(460, 230)
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.ShowInTaskbar = $false
    $l = New-Object System.Windows.Forms.Label
    $l.Text = "$title`r`n`r`n$detail`r`n`r`nThis can permanently destroy data and cannot be undone.`r`nType  $token  to confirm:"
    $l.SetBounds(14, 12, 432, 140)
    $t = New-Object System.Windows.Forms.TextBox
    $t.SetBounds(14, 160, 120, 24)
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Proceed'; $ok.DialogResult = 'OK'; $ok.SetBounds(270, 185, 85, 28); $ok.Enabled = $false
    $cn = New-Object System.Windows.Forms.Button
    $cn.Text = 'Cancel'; $cn.DialogResult = 'Cancel'; $cn.SetBounds(361, 185, 85, 28)
    $f.AcceptButton = $ok; $f.CancelButton = $cn
    $f.Controls.AddRange(@($l, $t, $ok, $cn))
    $t.Add_TextChanged({ $ok.Enabled = ($t.Text.Trim() -eq $token) }.GetNewClosure())
    $res = $f.ShowDialog($script:form)
    $f.Dispose()
    return ($res -eq [System.Windows.Forms.DialogResult]::OK)
}

function Run-DP([string]$title, [string[]]$cmds, [bool]$danger = $false, [string]$token = '', [string]$detail = '') {
    if ($danger) {
        if (-not (Confirm-Danger $title $token $detail)) { Write-Log "Cancelled: $title"; return }
    }
    Write-Log "=== $title ==="
    Write-Log ('> ' + ($cmds -join "`r`n> "))
    $script:form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $script:form.Update()
    try { $out = Invoke-DP $cmds }
    finally { $script:form.Cursor = [System.Windows.Forms.Cursors]::Default }
    Write-Log $out
}

function Get-Num($ctl, [string]$what) {
    $t = $ctl.Text.Trim()
    if ($t -notmatch '^\d+$') { Show-Msg "Enter a valid $what number."; return $null }
    return [int]$t
}

function Test-SizeOk {
    $t = $script:txtSize.Text.Trim()
    if ($t -eq '' -or $t -match '^\d+$') { return $true }
    Show-Msg 'Size must be a whole number of MB.'
    return $false
}
function Size-Arg([string]$kw = 'size') {
    $t = $script:txtSize.Text.Trim()
    if ($t -match '^\d+$') { return " $kw=$t" }
    return ''
}
function Test-LetterOk {
    $t = $script:txtLetter.Text.Trim()
    if ($t -eq '' -or $t -match '^[A-Za-z]$') { return $true }
    Show-Msg 'Drive letter must be a single letter A-Z.'
    return $false
}
function Get-FormatCmd {
    $lab = $script:txtLabel.Text.Trim()
    if ($lab -notmatch '^[\x20-\x7E]*$' -or $lab.Contains('"')) { Show-Msg 'Label must be plain ASCII without quotes.'; return $null }
    $s = 'format fs=' + $script:cboFs.Text
    if ($lab) { $s += ' label="' + $lab + '"' }
    if ($script:chkQuick.Checked) { $s += ' quick' }
    return $s
}

function Test-Blocked($d, [bool]$danger) {
    if ($danger -and $null -ne $d -and $d -eq $script:sysDisk) {
        Show-Msg "Disk $d is the disk Windows is running from. Destructive actions on it are blocked."
        return $true
    }
    return $false
}

function Do-Disk([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $d = Get-Num $script:cboDisk 'disk'
    if ($null -eq $d) { return }
    if (-not $script:diskRows.ContainsKey($d)) { Show-Msg "Disk $d was not found. Click 'List disks' first."; return }
    if (Test-Blocked $d $danger) { return }
    Run-DP $title (@("select disk $d") + $cmds) $danger "$d" ("Target: " + $script:diskRows[$d])
}

function Do-Part([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $d = Get-Num $script:cboDisk 'disk'
    if ($null -eq $d) { return }
    $p = Get-Num $script:txtPart 'partition'
    if ($null -eq $p) { return }
    if (-not $script:diskRows.ContainsKey($d)) { Show-Msg "Disk $d was not found. Click 'List disks' first."; return }
    if (Test-Blocked $d $danger) { return }
    Run-DP $title (@("select disk $d", "select partition $p") + $cmds) $danger "$d" ("Target: PARTITION $p on " + $script:diskRows[$d])
}

function Do-Vol([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $v = Get-Num $script:txtVol 'volume'
    if ($null -eq $v) { return }
    if (-not $script:volRows.ContainsKey($v)) { Show-Msg "Volume $v was not found. Click 'List volumes' first."; return }
    $row = $script:volRows[$v]
    if ($danger -and $row -match ("^Volume\s+\d+\s+" + [regex]::Escape($script:sysLetter) + "\s")) {
        Show-Msg "Volume $v is the Windows system drive ($($script:sysLetter):). Destructive actions on it are blocked."
        return
    }
    Run-DP $title (@("select volume $v") + $cmds) $danger "$v" ("Target: " + $row)
}

function Refresh-Disks {
    $o = Invoke-DP @('list disk')
    Write-Log '=== List disks ==='; Write-Log $o
    $script:diskRows = @{}
    $script:cboDisk.Items.Clear()
    foreach ($m in [regex]::Matches($o, '(?m)^\s*Disk (\d+)[^\r\n]*')) {
        $n = [int]$m.Groups[1].Value
        $script:diskRows[$n] = $m.Value.Trim()
        [void]$script:cboDisk.Items.Add("$n")
    }
    if ($null -ne $script:sysDisk) { Write-Log "Note: Windows is running from Disk $($script:sysDisk). Destructive actions on it are blocked." }
}

function Refresh-Volumes {
    $o = Invoke-DP @('list volume')
    Write-Log '=== List volumes ==='; Write-Log $o
    $script:volRows = @{}
    foreach ($m in [regex]::Matches($o, '(?m)^\s*Volume (\d+)[^\r\n]*')) {
        $script:volRows[[int]$m.Groups[1].Value] = $m.Value.Trim()
    }
}

# ---------- UI building ----------
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)

$script:form = New-Object System.Windows.Forms.Form
$script:form.Text = 'DiskPart GUI (Administrator)'
$script:form.ClientSize = New-Object System.Drawing.Size(1120, 820)
$script:form.MinimumSize = New-Object System.Drawing.Size(900, 600)
$script:form.StartPosition = 'CenterScreen'

$script:txtLog = New-Object System.Windows.Forms.TextBox
$script:txtLog.Multiline = $true; $script:txtLog.ReadOnly = $true; $script:txtLog.ScrollBars = 'Vertical'
$script:txtLog.Dock = 'Fill'; $script:txtLog.BackColor = [System.Drawing.Color]::White
$script:txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)

$top = New-Object System.Windows.Forms.FlowLayoutPanel
$top.Dock = 'Top'; $top.AutoSize = $true; $top.AutoSizeMode = 'GrowAndShrink'
$top.FlowDirection = 'LeftToRight'; $top.WrapContents = $true
$top.Padding = New-Object System.Windows.Forms.Padding(6)

function Add-Ctl($c) { $top.Controls.Add($c); $script:lastCtl = $c }

function Add-Header([string]$t) {
    if ($null -ne $script:lastCtl) { $top.SetFlowBreak($script:lastCtl, $true) }
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $t; $l.AutoSize = $true
    $l.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $l.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 2)
    Add-Ctl $l
    $top.SetFlowBreak($l, $true)
}
function Add-Label([string]$t) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $t; $l.AutoSize = $true
    $l.Margin = New-Object System.Windows.Forms.Padding(8, 7, 0, 0)
    Add-Ctl $l
}
function Add-Text([string]$name, [int]$w) {
    $t = New-Object System.Windows.Forms.TextBox
    $t.Width = $w
    Set-Variable -Name $name -Value $t -Scope Script
    Add-Ctl $t
}
function Add-Buttons($defs) {
    foreach ($def in $defs) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $def[0]; $b.AutoSize = $true
        $b.MinimumSize = New-Object System.Drawing.Size(0, 28)
        if ($def.Count -gt 2 -and $def[2]) {
            $b.UseVisualStyleBackColor = $false
            $b.BackColor = [System.Drawing.Color]::MistyRose
            $b.ForeColor = [System.Drawing.Color]::DarkRed
        }
        $b.Add_Click($def[1])
        Add-Ctl $b
    }
}

# --- Parameters ---
Add-Header 'Parameters   (red buttons are destructive and ask you to type a confirmation)'
Add-Label 'Disk #'
$script:cboDisk = New-Object System.Windows.Forms.ComboBox
$script:cboDisk.Width = 55; $script:cboDisk.DropDownStyle = 'DropDown'
Add-Ctl $script:cboDisk
Add-Label 'Partition #';  Add-Text 'txtPart' 45
Add-Label 'Volume #';     Add-Text 'txtVol' 45
Add-Label 'Letter';       Add-Text 'txtLetter' 30
Add-Label 'Size (MB)';    Add-Text 'txtSize' 80
Add-Label 'File system'
$script:cboFs = New-Object System.Windows.Forms.ComboBox
$script:cboFs.Width = 70; $script:cboFs.DropDownStyle = 'DropDownList'
[void]$script:cboFs.Items.AddRange(@('NTFS', 'FAT32', 'exFAT', 'ReFS')); $script:cboFs.SelectedIndex = 0
Add-Ctl $script:cboFs
Add-Label 'Label';        Add-Text 'txtLabel' 110
$script:chkQuick = New-Object System.Windows.Forms.CheckBox
$script:chkQuick.Text = 'Quick format'; $script:chkQuick.Checked = $true; $script:chkQuick.AutoSize = $true
$script:chkQuick.Margin = New-Object System.Windows.Forms.Padding(8, 5, 0, 0)
Add-Ctl $script:chkQuick
Add-Label 'Style (wipe)'
$script:cboStyle = New-Object System.Windows.Forms.ComboBox
$script:cboStyle.Width = 60; $script:cboStyle.DropDownStyle = 'DropDownList'
[void]$script:cboStyle.Items.AddRange(@('GPT', 'MBR')); $script:cboStyle.SelectedIndex = 0
Add-Ctl $script:cboStyle

# --- Information ---
Add-Header 'Information'
Add-Buttons @(
    @('List disks',        { Refresh-Disks }),
    @('List volumes',      { Refresh-Volumes }),
    @('List partitions',   { Do-Disk 'List partitions' @('list partition') }),
    @('Detail disk',       { Do-Disk 'Detail disk' @('detail disk') }),
    @('Detail partition',  { Do-Part 'Detail partition' @('detail partition') }),
    @('Detail volume',     { Do-Vol 'Detail volume' @('detail volume') }),
    @('Disk attributes',   { Do-Disk 'Disk attributes' @('attributes disk') }),
    @('Volume attributes', { Do-Vol 'Volume attributes' @('attributes volume') }),
    @('Rescan',            { Run-DP 'Rescan' @('rescan') })
)

# --- Disk ---
Add-Header 'Disk: clean, convert, online/offline'
Add-Buttons @(
    @('Online disk',         { Do-Disk 'Online disk' @('online disk') }),
    @('Offline disk',        { Do-Disk 'Offline disk' @('offline disk') }),
    @('Set read-only',       { Do-Disk 'Set disk read-only' @('attributes disk set readonly') }),
    @('Clear read-only',     { Do-Disk 'Clear disk read-only' @('attributes disk clear readonly') }),
    @('CLEAN',               { Do-Disk 'CLEAN: removes all partitions and volumes' @('clean') $true }, $true),
    @('CLEAN ALL (zero-fill, slow)', { Do-Disk 'CLEAN ALL: zero-fills the entire disk' @('clean all') $true }, $true),
    @('Convert to GPT',      { Do-Disk 'Convert to GPT (disk must be empty)' @('convert gpt') $true }, $true),
    @('Convert to MBR',      { Do-Disk 'Convert to MBR (disk must be empty)' @('convert mbr') $true }, $true),
    @('Convert to Basic',    { Do-Disk 'Convert to Basic (disk must be empty)' @('convert basic') $true }, $true),
    @('Convert to Dynamic',  { Do-Disk 'Convert to Dynamic' @('convert dynamic') $true }, $true),
    @('WIPE + 1 partition + format', {
        $fmt = Get-FormatCmd; if ($null -eq $fmt) { return }
        if (-not (Test-LetterOk)) { return }
        $l = $script:txtLetter.Text.Trim().ToUpper()
        $assign = if ($l) { "assign letter=$l" } else { 'assign' }
        $style = $script:cboStyle.Text.ToLower()
        Do-Disk 'WIPE disk: clean, convert, create 1 partition, format' @('clean', "convert $style", 'create partition primary', $fmt, $assign) $true
    }, $true)
)

# --- Create partitions ---
Add-Header 'Create partition on the selected disk (blank size = use all free space)'
Add-Buttons @(
    @('Primary',   { if (-not (Test-SizeOk)) { return }; Do-Disk 'Create primary partition'  @("create partition primary$(Size-Arg)") }),
    @('Extended',  { if (-not (Test-SizeOk)) { return }; Do-Disk 'Create extended partition' @("create partition extended$(Size-Arg)") }),
    @('Logical',   { if (-not (Test-SizeOk)) { return }; Do-Disk 'Create logical partition'  @("create partition logical$(Size-Arg)") }),
    @('EFI (GPT)', { if (-not (Test-SizeOk)) { return }; Do-Disk 'Create EFI partition'      @("create partition efi$(Size-Arg)") }),
    @('MSR (GPT)', { if (-not (Test-SizeOk)) { return }; Do-Disk 'Create MSR partition'      @("create partition msr$(Size-Arg)") }),
    @('Primary + format + assign letter', {
        if (-not (Test-SizeOk)) { return }
        if (-not (Test-LetterOk)) { return }
        $fmt = Get-FormatCmd; if ($null -eq $fmt) { return }
        $l = $script:txtLetter.Text.Trim().ToUpper()
        $assign = if ($l) { "assign letter=$l" } else { 'assign' }
        Do-Disk 'Create primary + format + assign' @("create partition primary$(Size-Arg)", $fmt, $assign)
    })
)

# --- Partition ---
Add-Header 'Partition (uses Disk # and Partition #)'
Add-Buttons @(
    @('Set active (MBR)',   { Do-Part 'Mark partition active' @('active') }),
    @('Set inactive (MBR)', { Do-Part 'Mark partition inactive' @('inactive') }),
    @('Format partition',   { $fmt = Get-FormatCmd; if ($null -eq $fmt) { return }; Do-Part 'FORMAT partition (erases data)' @($fmt) $true }, $true),
    @('Delete partition',   { Do-Part 'DELETE partition' @('delete partition') $true }, $true),
    @('Delete partition (override)', { Do-Part 'DELETE protected partition (override)' @('delete partition override') $true }, $true)
)

# --- Volume ---
Add-Header 'Volume (uses Volume #; click "List volumes" first)'
Add-Buttons @(
    @('Assign letter', {
        if (-not (Test-LetterOk)) { return }
        $l = $script:txtLetter.Text.Trim().ToUpper()
        $c = if ($l) { "assign letter=$l" } else { 'assign' }
        Do-Vol 'Assign drive letter' @($c)
    }),
    @('Remove letter', {
        if (-not (Test-LetterOk)) { return }
        $l = $script:txtLetter.Text.Trim().ToUpper()
        if (-not $l) { Show-Msg 'Enter the drive letter to remove.'; return }
        Do-Vol 'Remove drive letter' @("remove letter=$l")
    }),
    @('Extend', { if (-not (Test-SizeOk)) { return }; Do-Vol 'Extend volume' @("extend$(Size-Arg 'size')") }),
    @('Shrink', {
        if (-not (Test-SizeOk)) { return }
        if (-not (Size-Arg 'desired')) { Show-Msg 'Enter the amount to shrink by in "Size (MB)".'; return }
        Do-Vol 'Shrink volume' @("shrink$(Size-Arg 'desired')")
    }),
    @('Set read-only',   { Do-Vol 'Set volume read-only' @('attributes volume set readonly') }),
    @('Clear read-only', { Do-Vol 'Clear volume read-only' @('attributes volume clear readonly') }),
    @('Hide',            { Do-Vol 'Hide volume' @('attributes volume set hidden') }),
    @('Unhide',          { Do-Vol 'Unhide volume' @('attributes volume clear hidden') }),
    @('Format volume',   { $fmt = Get-FormatCmd; if ($null -eq $fmt) { return }; Do-Vol 'FORMAT volume (erases data)' @($fmt) $true }, $true),
    @('Delete volume',   { Do-Vol 'DELETE volume' @('delete volume') $true }, $true)
)

# --- Bottom: custom script ---
$bottom = New-Object System.Windows.Forms.Panel
$bottom.Dock = 'Bottom'; $bottom.Height = 130

$script:txtCustom = New-Object System.Windows.Forms.TextBox
$script:txtCustom.Multiline = $true; $script:txtCustom.ScrollBars = 'Vertical'
$script:txtCustom.Dock = 'Fill'; $script:txtCustom.Font = New-Object System.Drawing.Font('Consolas', 9)

$right = New-Object System.Windows.Forms.Panel
$right.Dock = 'Right'; $right.Width = 160

$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = 'Run custom script'; $btnRun.SetBounds(6, 4, 148, 30)
$btnRun.Add_Click({
    $lines = @($script:txtCustom.Lines | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) { Show-Msg 'Type some DiskPart commands first.'; return }
    Run-DP 'Custom script' $lines $true 'RUN' 'Custom DiskPart commands. They may modify or erase disks.'
})
$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = 'Clear log'; $btnClear.SetBounds(6, 40, 148, 30)
$btnClear.Add_Click({ $script:txtLog.Clear() })
$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = 'Save log...'; $btnSave.SetBounds(6, 76, 148, 30)
$btnSave.Add_Click({
    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    $sfd.Filter = 'Text files|*.txt'; $sfd.FileName = 'diskpart-log.txt'
    if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        [IO.File]::WriteAllText($sfd.FileName, $script:txtLog.Text)
    }
})
$right.Controls.AddRange(@($btnRun, $btnClear, $btnSave))

$lblCustom = New-Object System.Windows.Forms.Label
$lblCustom.Text = 'Custom DiskPart script (one command per line, e.g. select disk 1 / detail disk):'
$lblCustom.Dock = 'Top'; $lblCustom.Height = 20; $lblCustom.Padding = New-Object System.Windows.Forms.Padding(4, 3, 0, 0)

# Fill control first, then edge-docked controls
$bottom.Controls.Add($script:txtCustom)
$bottom.Controls.Add($right)
$bottom.Controls.Add($lblCustom)

$script:form.Controls.Add($script:txtLog)
$script:form.Controls.Add($bottom)
$script:form.Controls.Add($top)

$script:form.Add_Shown({
    Write-Log 'DiskPart GUI ready. Select a disk, double-check it against the disk size, then act.'
    Refresh-Disks
    Refresh-Volumes
})

[void]$script:form.ShowDialog()
