#Requires -Version 5.1
<#
  DiskPart Studio - dark neon GUI for DiskPart partitioning and cleaning.
  Copyright (C) 2026 DiskPart Studio contributors.
  Free software under the GNU General Public License v3 or later: you may use, change and share it,
  but anything you distribute that is based on it must stay open source under the same license.
  It comes with NO WARRANTY. See the LICENSE file.
  Launch with Start-DiskPartStudio.vbs (asks for Administrator, no console window).
  Red buttons are destructive: you must type a confirmation. The only disk that is
  locked is the one Windows is currently running from (the disk holding C:).
  Jobs run in the background, several at once on different disks.
#>

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
    exit
}

try {

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
Add-Type -Name Win -Namespace Native -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
[DllImport("shell32.dll")] public static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string id);
'@
[void][Native.Win]::ShowWindow([Native.Win]::GetConsoleWindow(), 0)
[void][Native.Win]::SetCurrentProcessExplicitAppUserModelID('DiskPartStudio.App')

$script:diskRows  = @{}
$script:diskInfo  = @{}
$script:diskParts = @{}
$script:vols      = @{}
$script:cards     = @()
$script:selDisk   = $null
$script:selPart   = $null
$script:sysDisk   = $null
$script:sysLetter = $env:SystemDrive.Substring(0,1)
$script:jobs      = New-Object System.Collections.ArrayList
$script:jobSeq    = 0
$script:sysKnown  = $false
$script:logLen    = 0
$script:bgTasks = New-Object System.Collections.ArrayList
$script:refreshAgain = $false
$script:refreshQuiet = $false
$script:letterUsed = @()
$script:diskHealth = @{}
try { $script:oemEnc = [Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) } catch { $script:oemEnc = [Text.Encoding]::Default }

# ======================= language (follows the Windows display language) =======================
# languages.txt sits next to this script. A file named lang.txt (containing a code such as es)
# forces a language. Anything missing falls back to English.
$script:L = @{}
$script:LangCode = 'en'
function Load-Language {
    $code = ''
    try {
        $ovr = Join-Path $PSScriptRoot 'lang.txt'
        if (Test-Path $ovr) { $code = ([IO.File]::ReadAllText($ovr)).Trim() }
    } catch { }
    if (-not $code) { $code = [System.Globalization.CultureInfo]::CurrentUICulture.Name }
    $file = Join-Path $PSScriptRoot 'languages.txt'
    if (-not (Test-Path $file)) { return }
    $lines = [IO.File]::ReadAllLines($file, [Text.Encoding]::UTF8)
    $cols = $null
    foreach ($ln in $lines) { if ($ln.StartsWith('@lang|')) { $cols = $ln.Split('|'); break } }
    if ($null -eq $cols) { return }
    $idx = -1
    for ($i = 1; $i -lt $cols.Count; $i++) { if ($cols[$i].Trim() -ieq $code) { $idx = $i } }
    if ($idx -lt 1) {
        $short = $code.Split('-')[0]
        for ($i = 1; $i -lt $cols.Count; $i++) { if ($cols[$i].Trim() -ieq $short) { $idx = $i } }
    }
    if ($idx -lt 1) { return }
    $script:LangCode = $cols[$idx].Trim()
    foreach ($ln in $lines) {
        if (-not $ln -or $ln.StartsWith('#') -or $ln.StartsWith('@lang|')) { continue }
        $p = $ln.Split('|')
        if ($p.Count -gt $idx -and $p[$idx].Trim()) { $script:L[$p[0]] = $p[$idx].Trim() }
    }
}
function T([string]$s) {
    if ($script:L.ContainsKey($s)) { return [string]$script:L[$s] }
    return $s
}
function TF([string]$s, [object[]]$a) { return [string]::Format((T $s), $a) }
function Localize-Xaml([string]$x) {
    if ($script:L.Count -eq 0) { return $x }
    $ev = [System.Text.RegularExpressions.MatchEvaluator]{
        param($m)
        $key = [System.Net.WebUtility]::HtmlDecode($m.Groups[2].Value)
        if ($script:L.ContainsKey($key)) {
            return $m.Groups[1].Value + '="' + [System.Security.SecurityElement]::Escape($script:L[$key]) + '"'
        }
        return $m.Value
    }
    return [regex]::Replace($x, '\b(Text|Content)="([^"]*)"', $ev)
}
try { Load-Language } catch { }

# ======================= settings (window memory, removable-only mode) =======================
$script:dataDir = Join-Path $env:LOCALAPPDATA 'DiskPartStudio'
$script:settingsFile = Join-Path $script:dataDir 'settings.json'
$script:cfg = @{ RemovableOnly = $false; AskedInstall = $false; Win = $null }
$script:startMax = $false
function Load-Settings {
    try {
        if (Test-Path -LiteralPath $script:settingsFile) {
            $o = Get-Content -LiteralPath $script:settingsFile -Raw | ConvertFrom-Json
            if ($null -ne $o.RemovableOnly) { $script:cfg.RemovableOnly = [bool]$o.RemovableOnly }
            if ($null -ne $o.AskedInstall) { $script:cfg.AskedInstall = [bool]$o.AskedInstall }
            if ($o.Win) { $script:cfg.Win = @{ L = [double]$o.Win.L; T = [double]$o.Win.T; W = [double]$o.Win.W; H = [double]$o.Win.H; Max = [bool]$o.Win.Max } }
        }
    } catch { }
}
function Save-Settings {
    try {
        if (-not (Test-Path -LiteralPath $script:dataDir)) { [void](New-Item -ItemType Directory -Path $script:dataDir -Force) }
        $o = [pscustomobject]@{ RemovableOnly = $script:cfg.RemovableOnly; AskedInstall = $script:cfg.AskedInstall; Win = $script:cfg.Win }
        ConvertTo-Json -InputObject $o -Depth 4 | Set-Content -LiteralPath $script:settingsFile -Encoding UTF8
    } catch { }
}
Load-Settings

function Restore-Window {
    $b = $script:cfg.Win
    if ($null -eq $b) { return }
    $vl = [System.Windows.SystemParameters]::VirtualScreenLeft
    $vt = [System.Windows.SystemParameters]::VirtualScreenTop
    $vw = [System.Windows.SystemParameters]::VirtualScreenWidth
    $vh = [System.Windows.SystemParameters]::VirtualScreenHeight
    $nw = [Math]::Min([Math]::Max(760, $b.W), $vw)
    $nh = [Math]::Min([Math]::Max(520, $b.H), $vh)
    $nl = $b.L; $nt = $b.T
    if ($nl -lt ($vl - 50) -or $nl -gt ($vl + $vw - 120)) { $nl = $vl + 40 }
    if ($nt -lt ($vt - 10) -or $nt -gt ($vt + $vh - 120)) { $nt = $vt + 40 }
    $script:win.WindowStartupLocation = 'Manual'
    $script:win.Left = $nl; $script:win.Top = $nt; $script:win.Width = $nw; $script:win.Height = $nh
    $script:startMax = [bool]$b.Max
}

function Capture-Window {
    try {
        if ($script:isMax -and $script:restoreBounds) {
            $r = $script:restoreBounds
            $script:cfg.Win = @{ L = $r.L; T = $r.T; W = $r.W; H = $r.H; Max = $true }
        } elseif ($script:win.WindowState -eq 'Minimized') {
            $r = $script:win.RestoreBounds
            $script:cfg.Win = @{ L = $r.Left; T = $r.Top; W = $r.Width; H = $r.Height; Max = $false }
        } else {
            $script:cfg.Win = @{ L = $script:win.Left; T = $script:win.Top; W = $script:win.Width; H = $script:win.Height; Max = $false }
        }
        Save-Settings
    } catch { }
}

# ======================= XAML =======================
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DiskPart Studio" Width="1100" Height="780" WindowStartupLocation="CenterScreen"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="CanMinimize" FontFamily="Segoe UI">
  <Window.Resources>
    <Style x:Key="ThumbEdge" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border CornerRadius="5" Margin="1" Opacity="0.85">
              <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                  <GradientStop Color="#00E5FF" Offset="0"/>
                  <GradientStop Color="#8B5CF6" Offset="1"/>
                </LinearGradientBrush>
              </Border.Background>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ScrollPage" TargetType="RepeatButton">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Border Background="#0E0E20" CornerRadius="6" Margin="0,2,2,2">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton>
                  <RepeatButton Command="ScrollBar.PageUpCommand" Style="{StaticResource ScrollPage}"/>
                </Track.DecreaseRepeatButton>
                <Track.Thumb>
                  <Thumb Style="{StaticResource ScrollThumb}"/>
                </Track.Thumb>
                <Track.IncreaseRepeatButton>
                  <RepeatButton Command="ScrollBar.PageDownCommand" Style="{StaticResource ScrollPage}"/>
                </Track.IncreaseRepeatButton>
              </Track>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Hdr" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#A78BFA"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="4,20,0,6"/>
    </Style>
    <Style x:Key="Box" TargetType="TextBox">
      <Setter Property="Foreground" Value="#E8E8FF"/>
      <Setter Property="CaretBrush" Value="#00E5FF"/>
      <Setter Property="Background" Value="#0E0E20"/>
      <Setter Property="BorderBrush" Value="#2A2A4A"/>
      <Setter Property="Padding" Value="10,7"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="10" Padding="{TemplateBinding Padding}">
              <ScrollViewer x:Name="PART_ContentHost"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#00E5FF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#E8E8FF"/>
      <Setter Property="Background" Value="#1C1C3A"/>
      <Setter Property="BorderBrush" Value="#33335C"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="Margin" Value="4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="12" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#00E5FF"/>
                <Setter TargetName="bd" Property="Effect">
                  <Setter.Value><DropShadowEffect Color="#00E5FF" BlurRadius="16" ShadowDepth="0" Opacity="0.75"/></Setter.Value>
                </Setter>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#2A2A5A"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="BtnDanger" TargetType="Button">
      <Setter Property="Foreground" Value="#FF7AB2"/>
      <Setter Property="Background" Value="#261026"/>
      <Setter Property="BorderBrush" Value="#5C1F44"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="Margin" Value="4"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="12" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#FF2E93"/>
                <Setter TargetName="bd" Property="Effect">
                  <Setter.Value><DropShadowEffect Color="#FF2E93" BlurRadius="16" ShadowDepth="0" Opacity="0.8"/></Setter.Value>
                </Setter>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#3A1534"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Pill" TargetType="ToggleButton">
      <Setter Property="Margin" Value="3"/>
      <Setter Property="Padding" Value="14,6"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="bd" Background="#1C1C3A" BorderBrush="#33335C" BorderThickness="1"
                    CornerRadius="16" Padding="{TemplateBinding Padding}" TextElement.Foreground="#C8C8E8">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#00E5FF"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="bd" Property="Background">
                  <Setter.Value>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                      <GradientStop Color="#00E5FF" Offset="0"/>
                      <GradientStop Color="#8B5CF6" Offset="1"/>
                    </LinearGradientBrush>
                  </Setter.Value>
                </Setter>
                <Setter TargetName="bd" Property="TextElement.Foreground" Value="#0A0A14"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#00E5FF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid x:Name="RootGrid" Margin="14">
    <Border x:Name="GlowBorder" CornerRadius="22" Background="#0A0A14">
      <Border.Effect><DropShadowEffect Color="#8B5CF6" BlurRadius="28" ShadowDepth="0" Opacity="0.55"/></Border.Effect>
    </Border>
    <Border x:Name="MainBorder" CornerRadius="22" Background="#0A0A14" BorderBrush="#2A2A4A" BorderThickness="1">
      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <Border x:Name="TitleBar" Grid.Row="0" Background="Transparent" Padding="24,14,16,10" CornerRadius="22,22,0,0">
          <Grid>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Image x:Name="AppIcon" Width="30" Height="30" Margin="0,0,10,0" VerticalAlignment="Center"/>
              <TextBlock Text="DISKPART STUDIO" FontSize="20" FontWeight="Bold">
                <TextBlock.Foreground>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                    <GradientStop Color="#00E5FF" Offset="0"/>
                    <GradientStop Color="#FF2E93" Offset="1"/>
                  </LinearGradientBrush>
                </TextBlock.Foreground>
              </TextBlock>
              <TextBlock Text="Drag to move, double-click or F11 to maximize" Foreground="#6B6B90" FontSize="12" VerticalAlignment="Bottom" Margin="10,0,0,2"/>
            </StackPanel>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
              <Button x:Name="BtnMenu" Content="..." Style="{StaticResource Btn}" Padding="12,4"/>
              <Popup x:Name="MenuPopup" PlacementTarget="{Binding ElementName=BtnMenu}" Placement="Bottom" HorizontalOffset="-290" StaysOpen="False" AllowsTransparency="True" PopupAnimation="Fade">
                <Border Margin="10" Padding="8" CornerRadius="14" Background="#14142B" BorderBrush="#33335C" BorderThickness="1">
                  <Border.Effect><DropShadowEffect Color="#8B5CF6" BlurRadius="18" ShadowDepth="0" Opacity="0.5"/></Border.Effect>
                  <StackPanel x:Name="MenuPanel"/>
                </Border>
              </Popup>
              <Button x:Name="BtnMin" Content="&#x2014;" Style="{StaticResource Btn}" Padding="12,4"/>
              <Button x:Name="BtnMax" Content="&#x25A1;" Style="{StaticResource Btn}" Padding="12,4"/>
              <Button x:Name="BtnClose" Content="&#x2715;" Style="{StaticResource BtnDanger}" Padding="12,4"/>
            </StackPanel>
          </Grid>
        </Border>

        <WrapPanel x:Name="JobsPanel" Grid.Row="1" Margin="24,0,24,0" Visibility="Collapsed"/>

        <ScrollViewer x:Name="MainScroll" Grid.Row="2" VerticalScrollBarVisibility="Hidden" Margin="0,0,0,14">
          <StackPanel Margin="24,0,24,10">
            <DockPanel LastChildFill="False">
              <Button x:Name="BtnRefresh" DockPanel.Dock="Right" Content="Refresh disks" Style="{StaticResource Btn}"/>
              <TextBlock x:Name="SelLabel" DockPanel.Dock="Right" Foreground="#00E5FF" FontSize="13" VerticalAlignment="Center" Margin="0,0,12,0" Text="No disk selected"/>
              <TextBlock Text="1. PICK A DISK" Style="{StaticResource Hdr}" DockPanel.Dock="Left"/>
            </DockPanel>
            <WrapPanel x:Name="DiskPanel"/>

            <TextBlock Text="2. PICK A PARTITION (needed for step 7)" Style="{StaticResource Hdr}"/>
            <WrapPanel x:Name="PartChips"/>

            <TextBlock Text="3. OPTIONS" Style="{StaticResource Hdr}"/>
            <Border Background="#11112A" BorderBrush="#24244A" BorderThickness="1" CornerRadius="16" Padding="12,10,12,0">
              <StackPanel x:Name="ParamPanel"/>
            </Border>

            <TextBlock Text="4. INFORMATION" Style="{StaticResource Hdr}"/>
            <StackPanel x:Name="InfoPanel"/>
            <TextBlock Text="5. DISK (pick a type, then press the button)" Style="{StaticResource Hdr}"/>
            <StackPanel x:Name="DiskActPanel"/>
            <TextBlock Text="6. CREATE PARTITION" Style="{StaticResource Hdr}"/>
            <StackPanel x:Name="CreatePanel"/>
            <TextBlock Text="7. SELECTED PARTITION (uses the partition from step 2)" Style="{StaticResource Hdr}"/>
            <StackPanel x:Name="PartActPanel"/>

            <TextBlock Text="OUTPUT LOG" Style="{StaticResource Hdr}"/>
            <TextBox x:Name="Log" Style="{StaticResource Box}" Height="240" IsReadOnly="True" FontFamily="Consolas"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" TextWrapping="Wrap"/>

            <TextBlock Text="CUSTOM DISKPART SCRIPT (one command per line)" Style="{StaticResource Hdr}"/>
            <TextBox x:Name="Custom" Style="{StaticResource Box}" Height="90" AcceptsReturn="True" FontFamily="Consolas"
                     VerticalScrollBarVisibility="Auto" TextWrapping="Wrap"/>
            <WrapPanel Margin="0,6,0,0">
              <Button x:Name="BtnRun" Content="Run custom script" Style="{StaticResource BtnDanger}"/>
              <Button x:Name="BtnCopyLog" Content="Copy log" Style="{StaticResource Btn}"/>
              <Button x:Name="BtnClearLog" Content="Clear log" Style="{StaticResource Btn}"/>
              <Button x:Name="BtnSaveLog" Content="Save log" Style="{StaticResource Btn}"/>
            </WrapPanel>
          </StackPanel>
        </ScrollViewer>
      </Grid>
    </Border>
    <Thumb x:Name="ThR" Style="{StaticResource ThumbEdge}" HorizontalAlignment="Right" Width="8" Cursor="SizeWE" Margin="0,50,0,24"/>
    <Thumb x:Name="ThB" Style="{StaticResource ThumbEdge}" VerticalAlignment="Bottom" Height="8" Cursor="SizeNS" Margin="24,0,24,0"/>
    <Polygon IsHitTestVisible="False" Points="0,14 14,14 14,0" Fill="#3A3A66" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,6,6"/>
    <Thumb x:Name="ThC" Style="{StaticResource ThumbEdge}" HorizontalAlignment="Right" VerticalAlignment="Bottom" Width="22" Height="22" Cursor="SizeNWSE"/>
  </Grid>
</Window>
'@

$script:win = [Windows.Markup.XamlReader]::Parse((Localize-Xaml $xaml))
foreach ($n in 'RootGrid','GlowBorder','MainBorder','BtnMax','BtnMenu','MenuPopup','MenuPanel','BtnCopyLog','ThR','ThB','ThC','TitleBar','AppIcon','JobsPanel','MainScroll','BtnMin','BtnClose','BtnRefresh','SelLabel','DiskPanel','PartChips','ParamPanel','InfoPanel','DiskActPanel','CreatePanel','PartActPanel','Log','Custom','BtnRun','BtnClearLog','BtnSaveLog') {
    Set-Variable -Name $n -Value ($script:win.FindName($n)) -Scope Script
}
$script:win.Height = [Math]::Min(780, [System.Windows.SystemParameters]::WorkArea.Height)
$script:win.MinWidth = 760; $script:win.MinHeight = 520
Restore-Window

# ======================= helpers =======================
function Brush([string]$hex) { (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }
function Thick([double]$a, [double]$b = -1, [double]$c = -1, [double]$d = -1) {
    if ($b -lt 0) { return (New-Object System.Windows.Thickness($a)) }
    return (New-Object System.Windows.Thickness($a, $b, $c, $d))
}
function New-Glow([string]$hex) {
    $g = New-Object System.Windows.Media.Effects.DropShadowEffect
    $g.Color = [System.Windows.Media.ColorConverter]::ConvertFromString($hex)
    $g.BlurRadius = 18; $g.ShadowDepth = 0; $g.Opacity = 0.8
    return $g
}
function New-Tb([string]$t, [double]$sz, [string]$col, [bool]$bold = $false) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $t; $tb.FontSize = $sz; $tb.Foreground = (Brush $col)
    $tb.TextTrimming = 'CharacterEllipsis'
    if ($bold) { $tb.FontWeight = [System.Windows.FontWeights]::Bold }
    return $tb
}
function Fmt-Size([double]$b) {
    if ($b -ge 1TB) { return ('{0:N1} TB' -f ($b / 1TB)) }
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    return ('{0:N0} MB' -f ($b / 1MB))
}
function Fmt-Elapsed([TimeSpan]$el) {
    return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($el.TotalHours), $el.Minutes, $el.Seconds)
}

function New-AppIcon {
    $dv = New-Object System.Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $c1 = [System.Windows.Media.Color]::FromRgb(0, 229, 255)
    $c2 = [System.Windows.Media.Color]::FromRgb(255, 46, 147)
    $grad = New-Object System.Windows.Media.LinearGradientBrush($c1, $c2, 45.0)
    $dc.DrawRoundedRectangle($grad, $null, (New-Object System.Windows.Rect(0, 0, 256, 256)), 60, 60)
    $dark = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromRgb(10, 10, 20))
    $ctr = New-Object System.Windows.Point(128, 128)
    $dc.DrawEllipse($dark, $null, $ctr, 86, 86)
    $pen = New-Object System.Windows.Media.Pen((New-Object System.Windows.Media.SolidColorBrush($c1)), 14)
    $dc.DrawEllipse($null, $pen, $ctr, 58, 58)
    $dc.DrawEllipse($grad, $null, $ctr, 22, 22)
    $dc.Close()
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap(256, 256, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($dv)
    return [System.Windows.Media.Imaging.BitmapFrame]::Create($rtb)
}
$icon = New-AppIcon
$script:win.Icon = $icon
$script:AppIcon.Source = $icon

function Write-Log([string]$m) { Append-Log ($m + "`r`n") }
function Append-Log([string]$m) {
    $script:Log.AppendText($m)
    $script:logLen += $m.Length
    if ($script:logLen -gt 250000) {
        $t = $script:Log.Text
        $script:Log.Text = $t.Substring($t.Length - 120000)
        $script:logLen = 120000
    }
    $script:Log.ScrollToEnd()
}
function Safe([scriptblock]$sb) {
    try { & $sb } catch { Write-Log ('Error: ' + $_.Exception.Message) }
}
# dark pop-up used for every message and question (replaces the plain white Windows boxes)
function Show-Dark([string]$title, [string]$msg, [bool]$yesNo = $false, [bool]$dangerYes = $true) {
    $dx = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="480" SizeToContent="Height" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI">
  <Border Margin="12" CornerRadius="18" Background="#14142B" BorderBrush="#F59E0B" BorderThickness="1.5" Padding="22">
    <StackPanel>
      <TextBlock x:Name="T" Foreground="#F5C26B" FontSize="17" FontWeight="Bold" TextWrapping="Wrap"/>
      <TextBlock x:Name="M" Foreground="#E8E8FF" FontSize="13" Margin="0,12,0,0" TextWrapping="Wrap"/>
      <StackPanel x:Name="B" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $dlg = [Windows.Markup.XamlReader]::Parse($dx)
    try { $dlg.Owner = $script:win } catch { }
    $dlg.FindName('T').Text = $title
    $dlg.FindName('M').Text = $msg
    $panel = $dlg.FindName('B')
    $yes = New-Object System.Windows.Controls.Button
    if ($yesNo) {
        $no = New-Object System.Windows.Controls.Button
        $no.Content = (T 'No'); $no.Style = $script:win.FindResource('Btn')
        $no.Add_Click({ $dlg.DialogResult = $false }.GetNewClosure())
        [void]$panel.Children.Add($no)
        $yes.Content = (T 'Yes')
        if ($dangerYes) { $yes.Style = $script:win.FindResource('BtnDanger') } else { $yes.Style = $script:win.FindResource('Btn') }
    } else {
        $yes.Content = (T 'OK'); $yes.Style = $script:win.FindResource('Btn')
    }
    $yes.Add_Click({ $dlg.DialogResult = $true }.GetNewClosure())
    [void]$panel.Children.Add($yes)
    $dlg.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $dlg.DialogResult = $false } }.GetNewClosure())
    $r = $dlg.ShowDialog()
    return ($r -eq $true)
}
function Show-Msg([string]$m) { [void](Show-Dark 'DiskPart Studio' (T $m)) }

function Confirm-Danger([string]$title, [string]$token, [string]$detail) {
    $dx = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="480" SizeToContent="Height" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI">
  <Border Margin="12" CornerRadius="18" Background="#14142B" BorderBrush="#FF2E93" BorderThickness="1.5" Padding="22">
    <StackPanel>
      <TextBlock x:Name="T" Foreground="#FF7AB2" FontSize="17" FontWeight="Bold" TextWrapping="Wrap"/>
      <TextBlock x:Name="D" Foreground="#E8E8FF" FontSize="13" Margin="0,12,0,0" TextWrapping="Wrap"/>
      <TextBlock x:Name="W" Foreground="#8888AA" FontSize="12" Margin="0,12,0,0" TextWrapping="Wrap"/>
      <TextBlock x:Name="P" Foreground="#C8C8E8" FontSize="13" Margin="0,14,0,6"/>
      <TextBox x:Name="In"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
        <Button x:Name="Cn" Content="Cancel"/>
        <Button x:Name="Ok" Content="Proceed" IsEnabled="False"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@
    $dlg = [Windows.Markup.XamlReader]::Parse((Localize-Xaml $dx))
    $dlg.Owner = $script:win
    $dlg.FindName('T').Text = $title
    $dlg.FindName('D').Text = $detail
    $dlg.FindName('W').Text = (T 'This can permanently destroy data and cannot be undone.')
    $dlg.FindName('P').Text = (TF 'Type {0} to confirm:' $token)
    $tb = $dlg.FindName('In'); $tb.Style = $script:win.FindResource('Box')
    $ok = $dlg.FindName('Ok'); $ok.Style = $script:win.FindResource('BtnDanger')
    $cn = $dlg.FindName('Cn'); $cn.Style = $script:win.FindResource('Btn')
    $tb.Add_TextChanged({ $ok.IsEnabled = ($tb.Text.Trim() -eq $token) }.GetNewClosure())
    $ok.Add_Click({ $dlg.DialogResult = $true }.GetNewClosure())
    $cn.Add_Click({ $dlg.DialogResult = $false }.GetNewClosure())
    $r = $dlg.ShowDialog()
    return ($r -eq $true)
}

# ======================= background job engine (many jobs at once) =======================
$script:timer = New-Object System.Windows.Threading.DispatcherTimer
$script:timer.Interval = [TimeSpan]::FromMilliseconds(400)

function Test-LockBusy([string]$key) {
    foreach ($j in $script:jobs) {
        if ($j.Lock -eq '*' -or $key -eq '*' -or $j.Lock -eq $key) { return $true }
    }
    return $false
}

function Update-JobsUI {
    if ($script:jobs.Count -gt 0) { $script:JobsPanel.Visibility = 'Visible' } else { $script:JobsPanel.Visibility = 'Collapsed' }
}

function Add-JobOutput($j, [string]$text, [bool]$flush = $false) {
    $t = $j.Rem + (($text -replace "`r`n", "`n") -replace "`r", "`n")
    $parts = $t -split "`n"
    $lines = @()
    if ($parts.Count -gt 1) { $lines = @($parts[0..($parts.Count - 2)]) }
    $rem = $parts[$parts.Count - 1]
    if ($flush -and $rem) { $lines += $rem; $rem = '' }
    $j.Rem = $rem
    if ($script:jobs.Count -gt 1) { $prefix = "[#$($j.Id)] " } else { $prefix = '' }
    $sb = New-Object System.Text.StringBuilder
    foreach ($ln in $lines) {
        $pm = [regex]::Match($ln, '^\s*(\d{1,3})\s+[^\d\r\n]+$')
        if ($pm.Success -and $ln.Length -lt 48 -and $ln -notmatch '[.:]' -and [int]$pm.Groups[1].Value -le 100) { $j.Pct = [int]$pm.Groups[1].Value; continue }
        [void]$sb.Append($prefix + $ln + "`r`n")
    }
    if ($sb.Length -gt 0) { Append-Log $sb.ToString() }
}

function Start-DPJob([string]$title, [string[]]$cmds, [bool]$refresh, [string]$lock, [string]$psCode = '') {
    $script:jobSeq++
    $j = @{ Id = $script:jobSeq; Title = $title; Lock = $lock; Refresh = $refresh; Rem = ''; Eof = $false; Start = (Get-Date) }
    $j.Short = ($title -split '[:\uFF1A]')[0]
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $j.Tmp = ''
    if ($psCode) {
        $pre = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; `$ProgressPreference = 'SilentlyContinue'; "
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pre + $psCode))
        $psi.FileName = $env:SystemRoot + '\System32\WindowsPowerShell\v1.0\powershell.exe'
        $psi.Arguments = '-NoProfile -NonInteractive -InputFormat None -ExecutionPolicy Bypass -EncodedCommand ' + $enc
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    } else {
        $j.Tmp = Join-Path $env:TEMP ("dp_" + [guid]::NewGuid().ToString('N') + ".txt")
        [IO.File]::WriteAllLines($j.Tmp, $cmds, [Text.Encoding]::ASCII)
        $psi.FileName = $env:SystemRoot + '\System32\diskpart.exe'
        $psi.Arguments = '/s "' + $j.Tmp + '"'
        $psi.StandardOutputEncoding = $script:oemEnc
    }
    $j.Proc = [System.Diagnostics.Process]::Start($psi)
    $j.Buf = New-Object 'char[]' 4096
    $j.Task = $j.Proc.StandardOutput.ReadAsync($j.Buf, 0, $j.Buf.Length)

    # job chip with its own Stop button
    $chip = New-Object System.Windows.Controls.Border
    $chip.CornerRadius = New-Object System.Windows.CornerRadius(16)
    $chip.Background = Brush '#1C1430'; $chip.BorderBrush = Brush '#F59E0B'
    $chip.BorderThickness = Thick 1; $chip.Padding = Thick 14 3 4 3; $chip.Margin = Thick 0 0 8 6
    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'
    $lbl = New-Tb '' 12 '#F5C26B' $true
    $lbl.VerticalAlignment = 'Center'; $lbl.Margin = Thick 0 0 8 0
    $btn = New-Object System.Windows.Controls.Button
    $btn.Content = (T 'Stop'); $btn.Style = $script:win.FindResource('BtnDanger')
    $btn.Padding = Thick 10 2 10 2; $btn.Margin = Thick 0
    $btn.Tag = [int]$j.Id
    $btn.Add_Click({
        param($s, $e)
        try { Stop-DPJob ([int]$s.Tag) } catch { Write-Log ('Error: ' + $_.Exception.Message) }
    })
    [void]$row.Children.Add($lbl); [void]$row.Children.Add($btn)
    $chip.Child = $row
    [void]$script:JobsPanel.Children.Add($chip)
    $j.Chip = $chip; $j.Label = $lbl

    [void]$script:jobs.Add($j)
    Update-JobsUI
    if ($lock -match '^\d+$') { Render-Cards }
    $script:timer.Start()
}

function Stop-DPJob([int]$id) {
    $j = $null
    foreach ($x in $script:jobs) { if ($x.Id -eq $id) { $j = $x } }
    if ($null -eq $j) { return }
    $msg = (TF 'Stop job #{0} ({1})?' @($id, $j.Short)) + "`r`n`r`n" + (T 'Stopping in the middle of Clean All or a format leaves the disk partly written. You can run a Quick clean afterwards to reset it.')
    if (Show-Dark (T 'Stop job') $msg $true) {
        try { if (-not $j.Proc.HasExited) { & ($env:SystemRoot + '\System32\taskkill.exe') /PID $j.Proc.Id /T /F | Out-Null } } catch { }
        Write-Log "*** Job #$id stopped. ***"
    }
}

function Finish-DPJob($j) {
    Add-JobOutput $j '' $true
    $el = (Get-Date) - $j.Start
    $code = $j.Proc.ExitCode
    try { $j.Proc.Dispose() } catch { }
    if ($j.Tmp) { Remove-Item $j.Tmp -Force -ErrorAction SilentlyContinue }
    [void]$script:JobsPanel.Children.Remove($j.Chip)
    $script:jobs.Remove($j)
    Write-Log ("[#$($j.Id)] finished: $($j.Short) in " + (Fmt-Elapsed $el) + " (exit code $code)")
    Update-JobsUI
    if ($j.Refresh) { Refresh-All $true } else { Render-Cards }
}

function Poll-Jobs {
    foreach ($j in @($script:jobs)) {
        try {
            while ($null -ne $j.Task -and $j.Task.IsCompleted) {
                $n = $j.Task.Result
                if ($n -le 0) { $j.Task = $null; $j.Eof = $true; break }
                Add-JobOutput $j ([string]::new($j.Buf, 0, $n))
                $j.Task = $j.Proc.StandardOutput.ReadAsync($j.Buf, 0, $j.Buf.Length)
            }
        } catch {
            $j.Task = $null; $j.Eof = $true
            Write-Log ('Error reading output of job #' + $j.Id + ': ' + $_.Exception.Message)
        }
        if ($j.Lock -match '^\d+$') { $where = (T 'Disk') + " $($j.Lock)" } elseif ($j.Lock -eq '*') { $where = (T 'All disks') } else { $where = '' }
        $pct = ''
        if ($null -ne $j.Pct) { $pct = "  $($j.Pct)%" }
        $j.Label.Text = "#$($j.Id)  $where  $($j.Short)$pct  " + (Fmt-Elapsed ((Get-Date) - $j.Start))
        if ($j.Eof -and $j.Proc.HasExited) { Finish-DPJob $j }
    }
}
$script:timer.Add_Tick({ Safe { Poll-Jobs }; Safe { Poll-BG } })

function Run-DP([string]$title, [string[]]$cmds, [bool]$danger = $false, [string]$token = '', [string]$detail = '', [string]$lock = '*', [string]$psCode = '') {
    if (Test-LockBusy $lock) {
        Show-Msg 'A job is already working on that disk (or on everything). Wait for it to finish, or press Stop on its chip at the top. Different disks can run at the same time.'
        return
    }
    $title = T $title
    $joined = $cmds -join ' '
    $slow = (($joined -match 'clean all') -or (($joined -match 'format fs=') -and ($joined -notmatch 'quick')))
    if ($danger) {
        $d2 = $detail
        if ($slow) { $d2 += "`r`n`r`n" + (T 'SLOW: this writes to every sector and can take many minutes to hours on a big disk. It runs in the background and you can press Stop on its chip.') }
        if (-not (Confirm-Danger $title $token $d2)) { Write-Log "Cancelled: $title"; return }
    }
    Write-Log ('=== ' + $title + '  (job #' + ($script:jobSeq + 1) + ') ===')
    Write-Log ('> ' + ($cmds -join "`r`n> "))
    if ($slow) { Write-Log '(Slow operation. It keeps running in the background; use its Stop chip to cancel.)' }
    $refresh = [bool](($joined -match '\b(clean|convert|create|delete|format|assign|remove|extend|shrink|active|inactive|online|offline|rescan)\b') -or $psCode)
    Start-DPJob $title $cmds $refresh $lock $psCode
}

# ----- option readers (all pill based) -----
function Get-Pill($list) {
    foreach ($r in $list) { if ($r.IsChecked) { return [string]$r.Tag } }
}
function Get-SizeMB {
    $v = Get-Pill $script:sizePills
    if ($v -match '^(\d+)\s*GB$') { return ([int]$matches[1]) * 1024 }
    if ($v -match '^(\d+)\s*TB$') { return ([int]$matches[1]) * 1048576 }
    return $null
}
function Size-Arg([string]$kw = 'size') {
    $mb = Get-SizeMB
    if ($mb) { return " $kw=$mb" }
    return ''
}
function Get-AssignCmd {
    $l = Get-Pill $script:letterPills
    if ($l -and $l -ne 'Auto') { return "assign letter=$l" }
    return 'assign'
}
function Get-FormatCmd {
    $s = 'format fs=' + (Get-Pill $script:fsPills)
    $lab = Get-Pill $script:labelPills
    if ($lab -and $lab -ne 'No label') { $s += ' label="' + $lab + '"' }
    if ((Get-Pill $script:modePills) -eq 'Quick format') { $s += ' quick' }
    return $s
}

# ----- target resolution -----
# Only the disk that holds the running Windows (C:) is locked. Any other disk, including
# one with an old Windows install or BitLocker on it, can be cleaned.
function Test-Blocked($d, [bool]$danger) {
    if (-not $danger) { return $false }
    if (-not $script:sysKnown) {
        Show-Msg 'Still working out which disk Windows runs from. Wait a moment, press Refresh disks, then try again.'
        return $true
    }
    if ($null -ne $d -and $d -eq $script:sysDisk) {
        Show-Msg (TF 'Disk {0} is the disk Windows is running from. Destructive actions on it are blocked.' $d)
        return $true
    }
    if ($script:cfg.RemovableOnly -and $null -ne $d -and -not (Test-Removable ([int]$d))) {
        Show-Msg 'Removable-only mode is on, so this disk is locked. Turn it off in the menu (three dots) to change it.'
        return $true
    }
    return $false
}
function Get-SelDisk {
    if ($null -eq $script:selDisk) { Show-Msg 'Click a disk card first.'; return $null }
    $d = [int]$script:selDisk
    if (-not $script:diskRows.ContainsKey($d)) { Show-Msg (TF 'Disk {0} was not found. Press Refresh disks.' $d); return $null }
    return $d
}
function Get-SelPartObj {
    $d = Get-SelDisk; if ($null -eq $d) { return $null }
    if ($null -eq $script:selPart) { Show-Msg 'Click a partition first (step 2).'; return $null }
    $p = $script:diskParts[$d] | Where-Object { $_.Num -eq $script:selPart }
    if (-not $p) { Show-Msg 'That partition no longer exists. Pick another one.'; return $null }
    return $p
}
function Describe-Part($p) {
    $s = (T 'PARTITION') + " $($p.Num)"
    if ($p.Letter) { $s += " ($($p.Letter):)" }
    $s += ' ' + (Fmt-Size $p.Size)
    if ($p.Fs) { $s += " $($p.Fs)" }
    if ($p.Label) { $s += " '$($p.Label)'" }
    return $s
}

function Do-Disk([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $d = Get-SelDisk; if ($null -eq $d) { return }
    if (Test-Blocked $d $danger) { return }
    Run-DP $title (@("select disk $d") + $cmds) $danger "$d" ((T 'Target:') + ' ' + $script:diskRows[$d]) "$d"
}
function Do-Part([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $p = Get-SelPartObj; if ($null -eq $p) { return }
    $d = [int]$script:selDisk
    if (Test-Blocked $d $danger) { return }
    Run-DP $title (@("select disk $d", "select partition $($p.Num)") + $cmds) $danger "$d" ((T 'Target:') + ' ' + (Describe-Part $p) + ' - ' + $script:diskRows[$d]) "$d"
}
function Do-Vol([string]$title, [string[]]$cmds, [bool]$danger = $false) {
    $p = Get-SelPartObj; if ($null -eq $p) { return }
    $d = [int]$script:selDisk
    if (Test-Blocked $d $danger) { return }
    if ($danger -and $p.Letter -eq $script:sysLetter) { Show-Msg (TF '{0}: is the Windows system drive. Destructive actions on it are blocked.' $p.Letter); return }
    if ($p.Letter) { $focus = @("select volume $($p.Letter)") } else { $focus = @("select disk $d", "select partition $($p.Num)") }
    Run-DP $title ($focus + $cmds) $danger "$d" ((T 'Target:') + ' ' + (Describe-Part $p) + ' - ' + $script:diskRows[$d]) "$d"
}

# ======================= disk cards =======================
function Update-SelLabel {
    if ($null -eq $script:selDisk) { $script:SelLabel.Text = (T 'No disk selected'); return }
    $t = (T 'Disk') + " $($script:selDisk)"
    if ($null -ne $script:selPart) { $t += '  >  ' + (T 'Partition') + " $($script:selPart)" }
    if ($script:selDisk -eq $script:sysDisk) { $t += '  ' + (T '(Windows disk, destructive actions locked)') }
    $script:SelLabel.Text = (T 'Selected:') + ' ' + $t
}

function Build-PartChips($n) {
    $script:PartChips.Children.Clear()
    if ($null -eq $n) {
        [void]$script:PartChips.Children.Add((New-Tb (T 'Select a disk to see its partitions.') 12 '#6B6B90'))
        return
    }
    $parts = $script:diskParts[[int]$n]
    if (-not $parts) {
        [void]$script:PartChips.Children.Add((New-Tb (T 'No partitions found on this disk (blank, unallocated, or unreadable).') 12 '#6B6B90'))
        return
    }
    foreach ($p in ($parts | Sort-Object Num)) {
        $r = New-Object System.Windows.Controls.RadioButton
        $r.GroupName = 'parts'; $r.Style = $script:win.FindResource('Pill')
        $r.Padding = Thick 14 7 14 7
        $r.Tag = [int]$p.Num
        $sp = New-Object System.Windows.Controls.StackPanel
        $t1 = New-Object System.Windows.Controls.TextBlock
        $head = "#$($p.Num)  "
        if ($p.Letter) { $head += "$($p.Letter):" } else { $head += $p.Type }
        $t1.Text = $head; $t1.FontWeight = [System.Windows.FontWeights]::Bold; $t1.FontSize = 13
        $t2 = New-Object System.Windows.Controls.TextBlock
        $t2.Text = ((Fmt-Size $p.Size) + '  ' + $p.Fs + '  ' + $p.Label).Trim(); $t2.FontSize = 11; $t2.Opacity = 0.8
        [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
        $r.Content = $sp
        $r.Add_Checked({ param($s, $e) $script:selPart = [int]$s.Tag; Update-SelLabel })
        if ($null -ne $script:selPart -and $script:selPart -eq $p.Num) { $r.IsChecked = $true }
        [void]$script:PartChips.Children.Add($r)
    }
}

function Select-Disk([int]$n) {
    if ($script:selDisk -ne $n) { $script:selPart = $null }
    $script:selDisk = $n
    foreach ($c in $script:cards) {
        if ($c.Tag -eq $n) { $c.BorderBrush = (Brush '#00E5FF'); $c.Effect = (New-Glow '#00E5FF') }
        else { $c.BorderBrush = (Brush '#2A2A4A'); $c.Effect = $null }
    }
    Build-PartChips $n
    Update-SelLabel
}

function New-PartBar([int]$n) {
    $info = $script:diskInfo[$n]; $parts = $script:diskParts[$n]
    if (-not $info -or $info.Size -le 0) { return $null }
    $segs = @()
    $used = 0.0
    if ($parts) {
        foreach ($p in ($parts | Sort-Object Num)) {
            $col = '#8B8BFF'
            if ($p.Letter) { $col = '#00E5FF' }
            elseif ($p.Type -eq 'System') { $col = '#A78BFA' }
            elseif ($p.Type -eq 'Reserved') { $col = '#6B6B90' }
            elseif ($p.Type -eq 'Recovery') { $col = '#F59E0B' }
            $segs += @{ W = [double]$p.Size; Color = $col; Tip = (Describe-Part $p) }
            $used += [double]$p.Size
        }
    }
    if (($info.Size - $used) -gt ($info.Size * 0.02)) { $segs += @{ W = ($info.Size - $used); Color = '#2A2A4A'; Tip = (T 'Unallocated space') } }
    if ($segs.Count -eq 0) { return $null }
    $bar = New-Object System.Windows.Controls.Grid
    $bar.Height = 10; $bar.Margin = Thick 0 10 0 4
    $i = 0
    foreach ($s in $segs) {
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $frac = [Math]::Max($s.W / $info.Size, 0.07)
        $cd.Width = New-Object System.Windows.GridLength($frac, [System.Windows.GridUnitType]::Star)
        [void]$bar.ColumnDefinitions.Add($cd)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = New-Object System.Windows.CornerRadius(4)
        $b.Margin = Thick 1 0 1 0
        $b.Background = Brush $s.Color
        $b.ToolTip = $s.Tip
        [System.Windows.Controls.Grid]::SetColumn($b, $i)
        [void]$bar.Children.Add($b)
        $i++
    }
    return $bar
}

function New-DiskCard([int]$n) {
    $row = $script:diskRows[$n]
    $gi = $script:diskInfo[$n]
    $status = ''
    if ($gi -and $gi.Size -gt 0) { $size = Fmt-Size $gi.Size }
    else {
        $m1 = [regex]::Match($row, '\d+\s*[KMGT]?B')
        if ($m1.Success) { $size = $m1.Value } else { $size = $row }
    }
    if ($gi) { if ($gi.Offline) { $status = 'Offline' } elseif ($gi.ReadOnly) { $status = 'Read-only' } }
    $parts = $script:diskParts[$n]
    $cnt = 0; if ($parts) { $cnt = @($parts).Count }
    $working = (@($script:jobs | Where-Object { $_.Lock -eq "$n" }).Count -gt 0)
    $card = New-Object System.Windows.Controls.Border
    $card.Width = 240; $card.MinHeight = 140
    $card.CornerRadius = New-Object System.Windows.CornerRadius(18)
    $card.Padding = Thick 14; $card.Margin = Thick 6
    $card.BorderThickness = Thick 1.5
    $card.Background = Brush '#14142B'; $card.BorderBrush = Brush '#2A2A4A'
    $card.Cursor = [System.Windows.Input.Cursors]::Hand
    $card.Tag = $n
    $sp = New-Object System.Windows.Controls.StackPanel
    [void]$sp.Children.Add((New-Tb ((T 'DISK') + " $n") 12 '#00E5FF' $true))
    [void]$sp.Children.Add((New-Tb $size 26 '#FFFFFF' $true))
    if ($gi) {
        [void]$sp.Children.Add((New-Tb ($gi.Bus + ' | ' + $gi.Style) 12 '#A78BFA'))
        [void]$sp.Children.Add((New-Tb $gi.Name 11 '#8888AA'))
    }
    $hl = Get-HealthFor $n
    if ($hl) {
        $hc = '#8888AA'
        if ($hl.Health -eq 'Healthy') { $hc = '#34D399' } elseif ($hl.Health -eq 'Warning') { $hc = '#F59E0B' } elseif ($hl.Health -eq 'Unhealthy') { $hc = '#FF2E93' }
        $ht = (T 'Health') + ': ' + (T $hl.Health)
        if ($hl.Media -and $hl.Media -ne 'Unspecified') { $ht += ' | ' + $hl.Media }
        if ($null -ne $hl.Temp) { $ht += ' | ' + $hl.Temp + ' C' }
        [void]$sp.Children.Add((New-Tb $ht 11 $hc))
    }
    $bar = New-PartBar $n
    if ($bar) { [void]$sp.Children.Add($bar) }
    $letters = ''
    if ($parts) { $letters = (($parts | Where-Object { $_.Letter } | Sort-Object Num | ForEach-Object { "$($_.Letter):" }) -join ' ') }
    if ($cnt -eq 0) { $summary = (T 'No partitions') }
    elseif ($cnt -eq 1) { $summary = (T '1 partition') + "  $letters" }
    else { $summary = (TF '{0} partitions' $cnt) + "  $letters" }
    [void]$sp.Children.Add((New-Tb $summary.Trim() 12 '#C8C8E8'))
    if ($status -and $status -ne 'Online') { [void]$sp.Children.Add((New-Tb (T $status) 11 '#F59E0B')) }
    if ($working) { [void]$sp.Children.Add((New-Tb (T 'WORKING... (see its chip above)') 11 '#F59E0B' $true)); $card.Opacity = 0.8 }
    if ($n -eq $script:sysDisk) { [void]$sp.Children.Add((New-Tb (T 'WINDOWS DISK - LOCKED') 11 '#FF2E93' $true)) }
    if ($script:cfg.RemovableOnly -and -not (Test-Removable $n)) { [void]$sp.Children.Add((New-Tb (T 'LOCKED - removable-only mode') 11 '#F59E0B' $true)); $card.Opacity = 0.7 }
    $card.Child = $sp
    $card.Add_MouseLeftButtonUp({ param($s, $e) Select-Disk ([int]$s.Tag) })
    return $card
}

function Get-GroupKey([int]$n) {
    $gi = $script:diskInfo[$n]
    if ($gi -and $gi.Bus -eq 'USB' -and $gi.Path -match '(?i)#([^#]+?)&\d+#\{') { return 'usb:' + $matches[1] }
    return "disk$n"
}

function Build-Letters {
    $used = @($script:letterUsed)
    $items = @('Auto')
    foreach ($c in 68..90) { $ch = [string][char]$c; if ($used -notcontains $ch) { $items += $ch } }
    $keep = Get-Pill $script:letterPills
    $script:letterPills = Fill-Pills $script:letterPillsWrap $items 'letter' $keep 10
}

# draws the cards from cached data (no external calls)
function Render-Cards {
    # if DiskPart's list is missing (storage busy), build rows from Get-Disk info so the cards still show
    foreach ($k in @($script:diskInfo.Keys)) {
        if (-not $script:diskRows.ContainsKey([int]$k)) {
            $sz = [double]$script:diskInfo[$k].Size
            if ($sz -ge 1GB) { $txt = ('{0} GB' -f [int][Math]::Round($sz / 1GB)) } else { $txt = ('{0} MB' -f [int][Math]::Round($sz / 1MB)) }
            $script:diskRows[[int]$k] = "Disk $k  Online  $txt"
        }
    }
    $nums = @($script:diskRows.Keys | Sort-Object)
    $groups = [ordered]@{}
    foreach ($n in $nums) {
        $k = Get-GroupKey $n
        if (-not $groups.Contains($k)) { $groups[$k] = @() }
        $groups[$k] += $n
    }
    $script:cards = @()
    $script:DiskPanel.Children.Clear()
    foreach ($k in $groups.Keys) {
        $members = @($groups[$k])
        if ($members.Count -gt 1) {
            $box = New-Object System.Windows.Controls.Border
            $box.CornerRadius = New-Object System.Windows.CornerRadius(20)
            $box.BorderBrush = Brush '#6D4AD8'; $box.BorderThickness = Thick 1.5
            $box.Background = Brush '#10102A'; $box.Padding = Thick 8; $box.Margin = Thick 6
            $st = New-Object System.Windows.Controls.StackPanel
            $hd = New-Tb (TF 'ONE DRIVE - {0} DISKS (same USB hardware)' $members.Count) 11 '#A78BFA' $true
            $hd.Margin = Thick 8 2 0 2
            [void]$st.Children.Add($hd)
            $wp = New-Object System.Windows.Controls.WrapPanel
            foreach ($n in $members) {
                $c = New-DiskCard $n; $script:cards += $c; [void]$wp.Children.Add($c)
            }
            [void]$st.Children.Add($wp)
            $box.Child = $st
            [void]$script:DiskPanel.Children.Add($box)
        } else {
            $c = New-DiskCard $members[0]; $script:cards += $c
            [void]$script:DiskPanel.Children.Add($c)
        }
    }
    if ($script:cards.Count -eq 0) {
        if ($script:bgTasks.Count -gt 0) { $msg = (T 'Loading disks...') }
        else { $msg = (T 'No disks loaded yet. Press Refresh disks. If it stays empty, Windows storage may be busy (check Task Manager for diskpart.exe).') }
        $ph = New-Tb $msg 12 '#6B6B90'
        $ph.TextWrapping = 'Wrap'; $ph.Margin = Thick 6
        [void]$script:DiskPanel.Children.Add($ph)
    }
    if ($null -ne $script:selDisk -and $script:diskRows.ContainsKey([int]$script:selDisk)) {
        Select-Disk ([int]$script:selDisk)
    } else {
        $script:selDisk = $null; $script:selPart = $null
        Build-PartChips $null; Update-SelLabel
    }
}

# ======================= background loading (never blocks the window) =======================
# Every query runs in its own child process (DiskPart, or a short PowerShell) and is read
# asynchronously - the same method the jobs use. A slow Windows storage call can never
# freeze the window or stop the disk cards from appearing.
$script:qInfo = @'
$d = @(Get-Disk -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ Number = [int]$_.Number; Name = "$($_.FriendlyName)"; Bus = "$($_.BusType)"; Style = "$($_.PartitionStyle)"; Size = [double]$_.Size; Path = "$($_.Path)"; IsOffline = [bool]$_.IsOffline; IsReadOnly = [bool]$_.IsReadOnly; HealthStatus = "$($_.HealthStatus)"; OperationalStatus = "$($_.OperationalStatus)" } })
ConvertTo-Json -InputObject $d -Compress
'@
$script:qVols = @'
$d = @(Get-Volume -ErrorAction Stop | Where-Object { "$($_.DriveLetter)" -match '^[A-Za-z]$' } | ForEach-Object { [pscustomobject]@{ Letter = "$($_.DriveLetter)"; Fs = "$($_.FileSystem)"; Label = "$($_.FileSystemLabel)" } })
ConvertTo-Json -InputObject $d -Compress
'@
$script:qParts = @'
$d = @(Get-Partition -DiskNumber __N__ -ErrorAction SilentlyContinue | ForEach-Object { $l = ''; if ("$($_.DriveLetter)" -match '^[A-Za-z]$') { $l = "$($_.DriveLetter)" }; [pscustomobject]@{ Num = [int]$_.PartitionNumber; Letter = $l; Size = [double]$_.Size; Type = "$($_.Type)" } })
ConvertTo-Json -InputObject $d -Compress
'@
$script:qSys2 = @'
[int](Get-Partition -DriveLetter '__L__' -ErrorAction Stop).DiskNumber
'@

function Test-QueryRunning([string]$name, [string]$key) {
    foreach ($x in $script:bgTasks) { if ($x.Name -eq $name -and $x.Key -eq $key) { return $true } }
    return $false
}

function Start-Query([string]$name, [string]$exe, [string]$arguments, [int]$timeout, [string]$key, [string]$tmp, $encoding) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = $encoding
    $t = @{ Name = $name; Key = $key; Tmp = $tmp; Start = (Get-Date); Timeout = $timeout; Eof = $false }
    $t.Sb = New-Object System.Text.StringBuilder
    try {
        $t.Proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        Write-Log ('(' + $name + ' could not start: ' + $_.Exception.Message + ')')
        if ($tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        return
    }
    $t.Buf = New-Object 'char[]' 4096
    $t.Task = $t.Proc.StandardOutput.ReadAsync($t.Buf, 0, $t.Buf.Length)
    [void]$script:bgTasks.Add($t)
}

function Start-DPQuery([string]$name, [string[]]$cmds, [int]$timeout, [string]$key) {
    if (Test-QueryRunning $name $key) { $script:refreshAgain = $true; return }
    $tmp = Join-Path $env:TEMP ('dpq_' + [guid]::NewGuid().ToString('N') + '.txt')
    [IO.File]::WriteAllLines($tmp, $cmds, [Text.Encoding]::ASCII)
    Start-Query $name "$env:SystemRoot\System32\diskpart.exe" ('/s "' + $tmp + '"') $timeout $key $tmp $script:oemEnc
}

function Start-PSQuery([string]$name, [string]$code, [int]$timeout, [string]$key) {
    if (Test-QueryRunning $name $key) { $script:refreshAgain = $true; return }
    $pre = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; `$ProgressPreference = 'SilentlyContinue'; try { "
    $post = " } catch { Write-Output ('ERROR: ' + `$_.Exception.Message) }"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pre + $code + $post))
    $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    Start-Query $name $exe ("-NoProfile -NonInteractive -InputFormat None -ExecutionPolicy Bypass -EncodedCommand " + $enc) $timeout $key '' ([Text.Encoding]::UTF8)
}

function Get-Snip([string]$text) {
    $s = $text.Trim()
    if (-not $s) { return '<nothing>' }
    if ($s.Length -gt 300) { $s = $s.Substring(0, 300) }
    return $s
}

function ConvertFrom-JsonSafe([string]$text) {
    $m = [regex]::Match($text, '(?s)\[.*\]')
    if (-not $m.Success) { return @() }
    try { return @($m.Value | ConvertFrom-Json) } catch { return @() }
}

function Merge-Vols {
    foreach ($k in @($script:diskParts.Keys)) {
        foreach ($p in @($script:diskParts[$k])) {
            if ($null -eq $p) { continue }
            if ($p.Letter -and $script:vols.ContainsKey($p.Letter)) {
                $p.Fs = $script:vols[$p.Letter].Fs
                $p.Label = $script:vols[$p.Letter].Label
            }
        }
    }
}

function Set-SysDisk([int]$n) {
    $script:sysDisk = $n
    $script:sysKnown = $true
    Write-Log "Note: Windows is running from Disk $n. Destructive actions on it are blocked."
}

function Apply-BG($t, [string]$text) {
    switch ($t.Name) {
        'disk list' {
            $rows = @{}
            foreach ($m in [regex]::Matches($text, '(?m)^\s*\*?\s*\S+\s+(\d+)\s{2,}\S[^\r\n]*')) { $rows[[int]$m.Groups[1].Value] = $m.Value.Trim() }
            if ($rows.Count -eq 0) {
                Write-Log ('(Could not read the disk list from DiskPart. It said: ' + (Get-Snip $text) + ')')
                return $false
            }
            if (-not $script:refreshQuiet) { Write-Log '=== List disks ==='; Write-Log $text }
            $script:diskRows = $rows
            foreach ($k in @($script:diskParts.Keys)) { if (-not $rows.ContainsKey($k)) { $script:diskParts.Remove($k) } }
            $busyKeys = @($script:jobs | ForEach-Object { $_.Lock })
            foreach ($n in @($rows.Keys)) {
                if ($busyKeys -contains "$n") { continue }
                Start-PSQuery 'partitions' ($script:qParts.Replace('__N__', "$n")) 30 "$n"
            }
            return $true
        }
        'disk details' {
            $h = @{}
            foreach ($o in @(ConvertFrom-JsonSafe $text)) {
                $h[[int]$o.Number] = @{ Name = [string]$o.Name; Bus = [string]$o.Bus; Style = [string]$o.Style; Size = [double]$o.Size; Path = [string]$o.Path; Offline = [bool]$o.IsOffline; ReadOnly = [bool]$o.IsReadOnly; Health = [string]$o.HealthStatus; Op = [string]$o.OperationalStatus }
            }
            if ($h.Count -eq 0) { Write-Log ('(Disk details came back empty. Windows said: ' + (Get-Snip $text) + ')'); return $false }
            $script:diskInfo = $h
            return $true
        }
        'volumes' {
            $h = @{}
            foreach ($o in @(ConvertFrom-JsonSafe $text)) { $h[[string]$o.Letter] = @{ Fs = [string]$o.Fs; Label = [string]$o.Label } }
            $script:vols = $h
            Merge-Vols
            return $true
        }
        'partitions' {
            $list = @()
            foreach ($o in @(ConvertFrom-JsonSafe $text)) {
                $list += [pscustomobject]@{ Num = [int]$o.Num; Letter = [string]$o.Letter; Size = [double]$o.Size; Type = [string]$o.Type; Fs = ''; Label = '' }
            }
            $script:diskParts[[int]$t.Key] = $list
            Merge-Vols
            return $true
        }
        'disk health' {
            $h = @{}
            foreach ($o in @(ConvertFrom-JsonSafe $text)) {
                $h[[int]$o.Number] = @{ Health = [string]$o.Health; Op = [string]$o.Op; Media = [string]$o.Media; Temp = $o.Temp; Wear = $o.Wear; Hours = $o.Hours; ReadErr = $o.ReadErr; WriteErr = $o.WriteErr }
            }
            if ($h.Count -eq 0) { Write-Log ('(The detailed health query came back empty. Windows said: ' + (Get-Snip $text) + ')') }
            $script:diskHealth = $h
            return $true
        }
        'cleanup sizes' {
            $h = @{}
            foreach ($o in @(ConvertFrom-JsonSafe $text)) { $h[[string]$o.id] = [double]$o.size }
            $script:cleanSizes = $h
            Update-CleanUi
            return $false
        }
        'Windows disk check' {
            $m = [regex]::Match($text, '(?m)^\s*\*?\s*\S+\s+(\d+)\s{2,}\S')
            if ($m.Success) { Set-SysDisk ([int]$m.Groups[1].Value); return $true }
            Start-PSQuery 'Windows disk check (backup)' ($script:qSys2.Replace('__L__', $script:sysLetter)) 40 ''
            return $false
        }
        'Windows disk check (backup)' {
            $tx = $text.Trim()
            if ($tx -match '^\d+$') { Set-SysDisk ([int]$tx); return $true }
            Write-Log ('(Could not tell which disk Windows runs from, so destructive actions stay locked. Windows said: ' + (Get-Snip $text) + '. Press Refresh disks to retry.)')
            return $false
        }
    }
    return $false
}

function Poll-BG {
    $dirty = $false
    foreach ($t in @($script:bgTasks)) {
        try {
            while ($null -ne $t.Task -and $t.Task.IsCompleted) {
                $n = $t.Task.Result
                if ($n -le 0) { $t.Task = $null; $t.Eof = $true; break }
                [void]$t.Sb.Append($t.Buf, 0, $n)
                $t.Task = $t.Proc.StandardOutput.ReadAsync($t.Buf, 0, $t.Buf.Length)
            }
        } catch { $t.Task = $null; $t.Eof = $true }
        if ($t.Eof -and $t.Proc.HasExited) {
            $text = $t.Sb.ToString()
            try { $t.Proc.Dispose() } catch { }
            if ($t.Tmp) { Remove-Item $t.Tmp -Force -ErrorAction SilentlyContinue }
            [void]$script:bgTasks.Remove($t)
            if (Apply-BG $t $text) { $dirty = $true }
        }
        elseif (((Get-Date) - $t.Start).TotalSeconds -gt $t.Timeout) {
            try { if (-not $t.Proc.HasExited) { $t.Proc.Kill() } } catch { }
            if ($t.Tmp) { Remove-Item $t.Tmp -Force -ErrorAction SilentlyContinue }
            [void]$script:bgTasks.Remove($t)
            Write-Log ('(' + $t.Name + ' timed out because Windows storage is busy. Showing the last known info.)')
            $dirty = $true
        }
    }
    if ($dirty) { Render-Cards; Build-Letters }
    if ($script:bgTasks.Count -eq 0 -and $script:refreshAgain) { $script:refreshAgain = $false; Refresh-All $true }
    if ($script:bgTasks.Count -gt 0) { $script:BtnRefresh.Content = (T 'Refreshing...') } else { $script:BtnRefresh.Content = (T 'Refresh disks') }
}

function Refresh-All([bool]$quiet = $false) {
    $busy = @($script:jobs | ForEach-Object { $_.Lock })
    if ($busy -contains '*') {
        if (-not $quiet) { Show-Msg 'Refresh is available once the running whole-system job (custom script or rescan) finishes.' }
        return
    }
    $script:refreshQuiet = $quiet
    try { $script:letterUsed = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpper() }) } catch { }
    Start-DPQuery 'disk list' @('list disk') 40 ''
    Start-PSQuery 'disk details' $script:qInfo 45 ''
    Start-PSQuery 'volumes' $script:qVols 45 ''
    Start-PSQuery 'disk health' $script:qHealth 60 ''
    if (-not $script:sysKnown) { Start-DPQuery 'Windows disk check' @("select volume $($script:sysLetter)", 'detail volume') 40 '' }
    $script:BtnRefresh.Content = (T 'Refreshing...')
}

# ======================= options + action rows =======================
function Fill-Pills($wp, [string[]]$items, [string]$group, [string]$keep, [double]$padX = 14) {
    $wp.Children.Clear()
    $list = @(); $sel = $false
    foreach ($i in $items) {
        $r = New-Object System.Windows.Controls.RadioButton
        $r.Content = (T $i); $r.Tag = $i; $r.GroupName = $group
        $r.Style = $script:win.FindResource('Pill')
        $r.Padding = Thick $padX 6 $padX 6
        if ($i -eq $keep) { $r.IsChecked = $true; $sel = $true }
        [void]$wp.Children.Add($r)
        $list += $r
    }
    if (-not $sel -and $list.Count -gt 0) { $list[0].IsChecked = $true }
    return ,$list
}
function Add-PillGroup([string]$label, [string[]]$items, [string]$group, [string]$name, [double]$padX = 14) {
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = Thick 4 2 4 10
    [void]$sp.Children.Add((New-Tb (T $label) 11 '#8888AA'))
    $wp = New-Object System.Windows.Controls.WrapPanel
    [void]$sp.Children.Add($wp)
    [void]$script:ParamPanel.Children.Add($sp)
    Set-Variable -Name ($name + 'Wrap') -Value $wp -Scope Script
    Set-Variable -Name $name -Value (Fill-Pills $wp $items $group '' $padX) -Scope Script
}

# One card per task: label, optional type pills on the left, one action button on the right.
function Add-ActionRow($panel, [string]$label, [string[]]$items, [string]$group, [string]$name, [string]$btnText, [bool]$danger, [scriptblock]$action) {
    $card = New-Object System.Windows.Controls.Border
    $card.Background = Brush '#11112A'; $card.BorderBrush = Brush '#24244A'
    $card.BorderThickness = Thick 1
    $card.CornerRadius = New-Object System.Windows.CornerRadius(14)
    $card.Padding = Thick 12 8 10 8; $card.Margin = Thick 0 0 0 8
    $dock = New-Object System.Windows.Controls.DockPanel
    $b = New-Object System.Windows.Controls.Button
    $b.Content = (T $btnText); $b.MinWidth = 140; $b.VerticalAlignment = 'Center'
    $b.Style = $script:win.FindResource($(if ($danger) { 'BtnDanger' } else { 'Btn' }))
    $b.Tag = $action
    $b.Add_Click({ param($s, $e) Safe $s.Tag })
    [System.Windows.Controls.DockPanel]::SetDock($b, [System.Windows.Controls.Dock]::Right)
    [void]$dock.Children.Add($b)
    $left = New-Object System.Windows.Controls.StackPanel
    $left.VerticalAlignment = 'Center'
    [void]$left.Children.Add((New-Tb (T $label) 11 '#8888AA'))
    if ($items.Count -gt 0) {
        $wp = New-Object System.Windows.Controls.WrapPanel
        [void]$left.Children.Add($wp)
        Set-Variable -Name $name -Value (Fill-Pills $wp $items $group '') -Scope Script
    }
    [void]$dock.Children.Add($left)
    $card.Child = $dock
    [void]$panel.Children.Add($card)
}

Add-PillGroup 'FILE SYSTEM'   @('NTFS', 'FAT32', 'exFAT', 'ReFS') 'fs' 'fsPills'
Add-PillGroup 'FORMAT MODE' @('Quick format', 'Full format') 'mode' 'modePills'
Add-PillGroup 'PARTITION STYLE (used by Wipe + setup)' @('GPT', 'MBR') 'style' 'stylePills'
Add-PillGroup 'SIZE (used by create, extend, shrink)' @('All free space', '1 GB', '4 GB', '8 GB', '16 GB', '32 GB', '64 GB', '128 GB', '256 GB', '512 GB', '1 TB') 'size' 'sizePills'
Add-PillGroup 'LABEL'         @('No label', 'Data', 'Backup', 'USB', 'Media', 'Games', 'Storage', 'Work') 'label' 'labelPills'
Add-PillGroup 'DRIVE LETTER' @('Auto') 'letter' 'letterPills' 10
Add-PillGroup 'AFTER CREATING A PARTITION' @('Just create it', 'Also format + assign letter') 'after' 'afterPills'

# --- 4 Information ---
Add-ActionRow $InfoPanel 'SHOW' @('Volumes', 'Partitions', 'Disk detail', 'Disk health', 'Partition detail', 'Volume detail', 'Disk attributes', 'Volume attributes', 'Rescan') 'info' 'infoPills' 'Show' $false {
    switch (Get-Pill $script:infoPills) {
        'Volumes'           { Run-DP 'List volumes' @('list volume') $false '' '' ('ro' + ($script:jobSeq + 1)) }
        'Partitions'        { Do-Disk 'List partitions' @('list partition') }
        'Disk detail'       { Do-Disk 'Detail disk' @('detail disk') }
        'Disk health'       { Show-Health }
        'Partition detail'  { Do-Part 'Detail partition' @('detail partition') }
        'Volume detail'     { Do-Vol 'Detail volume' @('detail volume') }
        'Disk attributes'   { Do-Disk 'Disk attributes' @('attributes disk') }
        'Volume attributes' { Do-Vol 'Volume attributes' @('attributes volume') }
        'Rescan'            { Run-DP 'Rescan' @('rescan') }
    }
}

# --- 5 Disk ---
# Clean ignores BitLocker and old Windows installs: it wipes the partition table itself.
Add-ActionRow $DiskActPanel 'CLEAN (works on BitLocker and old Windows disks)' @('Quick clean', 'Force clean', 'Full clean (zero-fill, very slow)') 'clean' 'cleanPills' 'Clean disk' $true {
    $m = Get-Pill $script:cleanPills
    if ($m -like 'Full*') { Do-Disk 'CLEAN ALL: zero-fills every sector of the disk' @('online disk noerr', 'attributes disk clear readonly noerr', 'clean all') $true }
    elseif ($m -like 'Force*') { Do-Disk 'FORCE CLEAN: bring online, clear read-only, then clean' @('online disk noerr', 'attributes disk clear readonly noerr', 'clean') $true }
    else { Do-Disk 'CLEAN: removes all partitions and volumes' @('clean') $true }
}
Add-ActionRow $DiskActPanel 'CONVERT (disk must be empty)' @('GPT', 'MBR', 'Basic', 'Dynamic') 'conv' 'convPills' 'Convert disk' $true {
    $t = (Get-Pill $script:convPills).ToLower()
    Do-Disk (TF 'Convert disk to {0}' $t) @("convert $t") $true
}
Add-ActionRow $DiskActPanel 'DISK STATE' @('Online', 'Offline', 'Read-only', 'Writable') 'state' 'statePills' 'Apply' $false {
    switch (Get-Pill $script:statePills) {
        'Online'    { Do-Disk 'Online disk' @('online disk') }
        'Offline'   { Do-Disk 'Offline disk' @('offline disk') }
        'Read-only' { Do-Disk 'Set disk read-only' @('attributes disk set readonly') }
        'Writable'  { Do-Disk 'Clear disk read-only' @('attributes disk clear readonly') }
    }
}
Add-ActionRow $DiskActPanel 'WIPE + SETUP (force clean, convert, one partition, format, letter)' @() '' '' 'Wipe + setup' $true {
    $style = (Get-Pill $script:stylePills).ToLower()
    Do-Disk 'WIPE disk: clean, convert, create 1 partition, format' @('online disk noerr', 'attributes disk clear readonly noerr', 'clean', "convert $style", 'create partition primary', (Get-FormatCmd), (Get-AssignCmd)) $true
}

# --- 6 Create partition ---
Add-ActionRow $CreatePanel 'TYPE (size comes from Options)' @('Primary', 'Extended', 'Logical', 'EFI', 'MSR') 'ctype' 'createPills' 'Create' $false {
    $t = (Get-Pill $script:createPills).ToLower()
    $cmds = @("create partition $t$(Size-Arg)")
    if ((Get-Pill $script:afterPills) -like 'Also*') {
        if ($t -ne 'primary' -and $t -ne 'logical') { Show-Msg 'Format + letter only applies to Primary or Logical partitions.'; return }
        $cmds += (Get-FormatCmd)
        $cmds += (Get-AssignCmd)
    }
    Do-Disk "Create $t partition" $cmds
}

# --- 7 Selected partition ---
Add-ActionRow $PartActPanel 'FORMAT (file system, mode and label come from Options)' @() '' '' 'Format' $true {
    Do-Vol 'FORMAT partition (erases data)' @((Get-FormatCmd)) $true
}
Add-ActionRow $PartActPanel 'DRIVE LETTER' @('Assign', 'Remove') 'letterAct' 'letterActPills' 'Apply' $false {
    if ((Get-Pill $script:letterActPills) -eq 'Assign') { Do-Vol 'Assign drive letter' @((Get-AssignCmd)) }
    else {
        $p = Get-SelPartObj; if ($null -eq $p) { return }
        if (-not $p.Letter) { Show-Msg 'This partition has no drive letter.'; return }
        Do-Vol 'Remove drive letter' @("remove letter=$($p.Letter)")
    }
}
Add-ActionRow $PartActPanel 'RESIZE (amount comes from the Size option)' @('Extend', 'Shrink') 'resize' 'resizePills' 'Resize' $false {
    if ((Get-Pill $script:resizePills) -eq 'Extend') { Do-Vol 'Extend volume' @("extend$(Size-Arg 'size')") }
    else {
        if (-not (Size-Arg 'desired')) { Show-Msg 'Pick an amount to shrink by in the SIZE options (not All free space).'; return }
        Do-Vol 'Shrink volume' @("shrink$(Size-Arg 'desired')")
    }
}
Add-ActionRow $PartActPanel 'FLAGS' @('Read-only on', 'Read-only off', 'Hidden on', 'Hidden off', 'Active (MBR)', 'Inactive (MBR)') 'flags' 'flagPills' 'Apply' $false {
    switch (Get-Pill $script:flagPills) {
        'Read-only on'   { Do-Vol 'Set volume read-only' @('attributes volume set readonly') }
        'Read-only off'  { Do-Vol 'Clear volume read-only' @('attributes volume clear readonly') }
        'Hidden on'      { Do-Vol 'Hide volume' @('attributes volume set hidden') }
        'Hidden off'     { Do-Vol 'Unhide volume' @('attributes volume clear hidden') }
        'Active (MBR)'   { Do-Part 'Mark partition active' @('active') }
        'Inactive (MBR)' { Do-Part 'Mark partition inactive' @('inactive') }
    }
}
Add-ActionRow $PartActPanel 'DELETE' @('Volume', 'Partition', 'Partition (override)') 'del' 'delPills' 'Delete' $true {
    switch (Get-Pill $script:delPills) {
        'Volume'               { Do-Vol 'DELETE volume' @('delete volume') $true }
        'Partition'            { Do-Part 'DELETE partition' @('delete partition') $true }
        'Partition (override)' { Do-Part 'DELETE protected partition (override)' @('delete partition override') $true }
    }
}

# ======================= Start menu entry (no installer: a per-user shortcut) =======================
$script:lnkPath = Join-Path ([Environment]::GetFolderPath('Programs')) 'DiskPart Studio.lnk'
$script:instDir = Join-Path $script:dataDir 'App'
function Test-Installed { return (Test-Path -LiteralPath $script:lnkPath) }
function Test-RunningInstalled { return ([string]$PSScriptRoot -ieq $script:instDir) }
function Install-App {
    if (-not (Test-Path -LiteralPath $script:instDir)) { [void](New-Item -ItemType Directory -Path $script:instDir -Force) }
    if (-not (Test-RunningInstalled)) {
        foreach ($f in 'DiskPartStudio.ps1', 'Start-DiskPartStudio.vbs', 'languages.txt', 'DiskPartStudio.ico') {
            $src = Join-Path $PSScriptRoot $f
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $script:instDir $f) -Force }
        }
    }
    $vbs = Join-Path $script:instDir 'Start-DiskPartStudio.vbs'
    $ico = Join-Path $script:instDir 'DiskPartStudio.ico'
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($script:lnkPath)
    $lnk.TargetPath = $env:SystemRoot + '\System32\wscript.exe'
    $lnk.Arguments = '"' + $vbs + '"'
    $lnk.WorkingDirectory = $script:instDir
    if (Test-Path -LiteralPath $ico) { $lnk.IconLocation = $ico }
    $lnk.Description = 'DiskPart Studio - partition and clean disks'
    $lnk.Save()
}
function Uninstall-App {
    Remove-Item -LiteralPath $script:lnkPath -Force -ErrorAction SilentlyContinue
    if (-not (Test-RunningInstalled)) { Remove-Item -LiteralPath $script:instDir -Recurse -Force -ErrorAction SilentlyContinue }
}
function Do-InstallApp { Install-App; Show-Msg 'Added. Search for DiskPart Studio in the Start menu. Right-click it there to pin it to the taskbar.' }
function Do-RemoveApp { Uninstall-App; Show-Msg 'Removed from the Start menu.' }

# taskbar identity: lets "Pin to taskbar" on the running window relaunch this app with its icon
$script:appIdCs = @'
using System;
using System.Runtime.InteropServices;
public static class AppId {
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    public struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr p; }
    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    public interface IPropertyStore {
        [PreserveSig] int GetCount(out uint c);
        [PreserveSig] int GetAt(uint i, out PROPERTYKEY k);
        [PreserveSig] int GetValue(ref PROPERTYKEY k, out PROPVARIANT v);
        [PreserveSig] int SetValue(ref PROPERTYKEY k, ref PROPVARIANT v);
        [PreserveSig] int Commit();
    }
    [DllImport("shell32.dll")]
    static extern int SHGetPropertyStoreForWindow(IntPtr hwnd, ref Guid riid, out IPropertyStore ppv);
    static readonly Guid FMT = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
    static void SetStr(IPropertyStore ps, uint pid, string val) {
        PROPERTYKEY k = new PROPERTYKEY(); k.fmtid = FMT; k.pid = pid;
        PROPVARIANT v = new PROPVARIANT(); v.vt = 31; v.p = Marshal.StringToCoTaskMemUni(val);
        ps.SetValue(ref k, ref v);
        Marshal.FreeCoTaskMem(v.p);
    }
    public static void Set(IntPtr hwnd, string id, string cmd, string name, string icon) {
        Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
        IPropertyStore ps;
        if (SHGetPropertyStoreForWindow(hwnd, ref iid, out ps) != 0 || ps == null) return;
        SetStr(ps, 5, id);
        SetStr(ps, 2, cmd);
        SetStr(ps, 4, name);
        if (!string.IsNullOrEmpty(icon)) SetStr(ps, 3, icon);
        ps.Commit();
    }
}
'@
function Set-WindowAppId {
    try {
        Add-Type -TypeDefinition $script:appIdCs -ErrorAction Stop
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($script:win)).Handle
        $vbs = Join-Path $PSScriptRoot 'Start-DiskPartStudio.vbs'
        $ico = Join-Path $PSScriptRoot 'DiskPartStudio.ico'
        if (-not (Test-Path -LiteralPath $ico)) { $ico = '' }
        [AppId]::Set($hwnd, 'DiskPartStudio.App', ('"' + $env:SystemRoot + '\System32\wscript.exe" "' + $vbs + '"'), 'DiskPart Studio', $ico)
    } catch { }
}

# ======================= removable-only mode =======================
function Test-Removable([int]$d) {
    $gi = $script:diskInfo[$d]
    if (-not $gi) { return $false }
    return (@('USB', 'SD', 'MMC', '1394') -contains [string]$gi.Bus)
}
function Toggle-RemovableOnly {
    $script:cfg.RemovableOnly = (-not $script:cfg.RemovableOnly)
    Save-Settings
    Render-Cards
    if ($script:cfg.RemovableOnly) { Write-Log 'Removable-only mode: ON (internal disks are locked)' } else { Write-Log 'Removable-only mode: OFF' }
}

# ======================= disk health readout =======================
$script:qHealth = @'
$out = @()
foreach ($dk in @(Get-Disk -ErrorAction Stop)) {
    $pd = $null; $rc = $null
    try { $pd = $dk | Get-PhysicalDisk -ErrorAction Stop } catch { }
    if ($pd) { try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch { } }
    $media = ''
    if ($pd) { $media = "$($pd.MediaType)" }
    $out += [pscustomobject]@{
        Number = [int]$dk.Number; Health = "$($dk.HealthStatus)"; Op = "$($dk.OperationalStatus)"; Media = $media
        Temp = $(if ($rc -and $null -ne $rc.Temperature) { [int]$rc.Temperature } else { $null })
        Wear = $(if ($rc -and $null -ne $rc.Wear) { [int]$rc.Wear } else { $null })
        Hours = $(if ($rc -and $null -ne $rc.PowerOnHours) { [int]$rc.PowerOnHours } else { $null })
        ReadErr = $(if ($rc -and $null -ne $rc.ReadErrorsTotal) { [double]$rc.ReadErrorsTotal } else { $null })
        WriteErr = $(if ($rc -and $null -ne $rc.WriteErrorsTotal) { [double]$rc.WriteErrorsTotal } else { $null })
    }
}
ConvertTo-Json -InputObject $out -Compress
'@
# health for a disk: the detailed query if it worked, otherwise Windows' basic per-disk status
function Get-HealthFor([int]$n) {
    $h = $script:diskHealth[$n]
    if ($h) { return $h }
    $gi = $script:diskInfo[$n]
    if ($gi -and $gi.Health) {
        return @{ Health = [string]$gi.Health; Op = [string]$gi.Op; Media = ''; Temp = $null; Wear = $null; Hours = $null; ReadErr = $null; WriteErr = $null }
    }
    return $null
}
function Show-Health {
    $d = Get-SelDisk; if ($null -eq $d) { return }
    $h = Get-HealthFor $d
    Write-Log ('=== ' + (T 'Disk health') + ' - ' + (T 'Disk') + " $d ===")
    if (-not $h) { Write-Log (T 'No health data for this disk yet (USB sticks and card readers often do not report it).'); return }
    $na = 'not reported'
    $temp = $na; if ($null -ne $h.Temp) { $temp = "$($h.Temp) C" }
    $wear = $na; if ($null -ne $h.Wear) { $wear = "$($h.Wear) %" }
    $hrs = $na;  if ($null -ne $h.Hours) { $hrs = "$($h.Hours) h" }
    $re = $na;   if ($null -ne $h.ReadErr) { $re = "$($h.ReadErr)" }
    $we = $na;   if ($null -ne $h.WriteErr) { $we = "$($h.WriteErr)" }
    Write-Log ("Health: $($h.Health)    Status: $($h.Op)    Type: $($h.Media)")
    Write-Log ("Temperature: $temp    Wear: $wear    Power-on time: $hrs")
    Write-Log ("Read errors: $re    Write errors: $we")
}

# ======================= simple bootable USB from a Windows ISO =======================
$script:qIso = @'
$iso = '__ISO__'
$disk = __DISK__
$letter = '__LETTER__'
$style = '__STYLE__'
function Say([string]$m) { Write-Output $m }
try {
    Say 'Step 1 of 4: preparing the USB drive...'
    $tmp = Join-Path $env:TEMP ('dpiso_' + [guid]::NewGuid().ToString('N') + '.txt')
    $lines = @("select disk $disk", 'attributes disk clear readonly noerr', 'online disk noerr', 'clean', "convert $style", 'create partition primary__SIZEARG__')
    if ($style -eq 'mbr') { $lines += 'active' }
    $lines += 'format fs=fat32 label="WINUSB" quick'
    $lines += "assign letter=$letter"
    [IO.File]::WriteAllLines($tmp, $lines, [Text.Encoding]::ASCII)
    $o = & "$env:SystemRoot\System32\diskpart.exe" /s $tmp 2>&1 | Out-String
    Say $o
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    if (-not (Test-Path ($letter + ':\'))) { throw ('The USB drive did not appear as ' + $letter + ':. See the DiskPart output above.') }
    Say 'Step 2 of 4: opening the ISO...'
    [void](Mount-DiskImage -ImagePath $iso -ErrorAction Stop)
    $src = ''
    for ($i = 0; $i -lt 30 -and -not $src; $i++) {
        $v = Get-DiskImage -ImagePath $iso | Get-Volume
        if ($v -and $v.DriveLetter) { $src = [string]$v.DriveLetter + ':' } else { Start-Sleep -Milliseconds 500 }
    }
    if (-not $src) { throw 'Could not open the ISO file.' }
    Say ('ISO opened as ' + $src)
    Say 'Step 3 of 4: copying files (this can take several minutes)...'
    $wim = $src + '\sources\install.wim'
    $big = $false
    if (Test-Path $wim) { $big = ((Get-Item $wim).Length -gt 4GB) }
    $dst = $letter + ':\'
    $from = $src + '\'
    if ($big) { & robocopy.exe $from $dst /E /XF install.wim /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
    else { & robocopy.exe $from $dst /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null }
    if ($LASTEXITCODE -ge 8) { throw ('Copying failed (robocopy code ' + $LASTEXITCODE + ').') }
    if ($big) {
        Say 'Step 4 of 4: splitting install.wim so it fits on FAT32 (slow)...'
        $swm = $dst + 'sources\install.swm'
        $r = & dism.exe /Split-Image "/ImageFile:$wim" "/SWMFile:$swm" /FileSize:3800 | Out-String
        Say $r
        if ($LASTEXITCODE -ne 0) { throw ('Splitting failed (DISM code ' + $LASTEXITCODE + ').') }
    } else { Say 'Step 4 of 4: nothing to split.' }
    Say 'DONE: the USB drive is ready to boot from.'
} catch { Say ('FAILED: ' + $_.Exception.Message) }
finally { try { [void](Dismount-DiskImage -ImagePath $iso -ErrorAction SilentlyContinue) } catch { } }
'@
function Start-IsoUsb {
    $d = Get-SelDisk; if ($null -eq $d) { return }
    $gi = $script:diskInfo[$d]
    if (-not $gi -or $gi.Bus -ne 'USB') { Show-Msg 'Only USB disks can be used for a bootable drive.'; return }
    if (Test-Blocked $d $true) { return }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = (T 'Choose a Windows ISO file')
    $dlg.Filter = 'ISO (*.iso)|*.iso'
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $iso = $dlg.FileName
    $free = @(68..90 | ForEach-Object { [string][char]$_ } | Where-Object { $script:letterUsed -notcontains $_ })
    if ($free.Count -eq 0) { return }
    $letter = $free[0]
    $style = (Get-Pill $script:stylePills).ToLower()
    $sizeArg = ''
    if ($gi.Size -gt 33GB) { $sizeArg = ' size=30000' }
    $code = $script:qIso.Replace('__ISO__', ($iso -replace "'", "''")).Replace('__DISK__', "$d").Replace('__LETTER__', $letter).Replace('__STYLE__', $style).Replace('__SIZEARG__', $sizeArg)
    $detail = (T 'Target:') + ' ' + $script:diskRows[$d] + "`r`n" + (T 'ISO file:') + ' ' + $iso
    Run-DP 'MAKE BOOTABLE USB: erases the whole disk' @('(PowerShell job)') $true "$d" $detail "$d" $code
}

# ======================= clean up the C: drive =======================
$script:cleanCats = @(
    @('usertemp', 'Your temp files'), @('wintemp', 'Windows temp files'), @('recycle', 'Recycle Bin'),
    @('wu', 'Windows Update download cache'), @('thumbs', 'Thumbnail cache'), @('wer', 'Error reports'),
    @('do', 'Delivery Optimization cache'), @('dism', 'Old update files (DISM, slow)')
)
$script:cleanUi = $null
$script:cleanSizes = $null
$script:qCleanSizes = @'
function Sz([string]$p) {
    try {
        if (Test-Path -LiteralPath $p) {
            $m = Get-ChildItem -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | Measure-Object Length -Sum
            if ($m.Sum) { return [double]$m.Sum }
        }
    } catch { }
    return [double]0
}
$items = @()
$items += [pscustomobject]@{ id = 'free'; size = [double](Get-PSDrive C).Free }
$items += [pscustomobject]@{ id = 'usertemp'; size = (Sz $env:TEMP) }
$items += [pscustomobject]@{ id = 'wintemp'; size = (Sz ($env:SystemRoot + '\Temp')) }
$rb = [double]0
try { $sh = New-Object -ComObject Shell.Application; foreach ($i in $sh.NameSpace(10).Items()) { $rb += [double]$i.Size } } catch { }
$items += [pscustomobject]@{ id = 'recycle'; size = $rb }
$items += [pscustomobject]@{ id = 'wu'; size = (Sz ($env:SystemRoot + '\SoftwareDistribution\Download')) }
$th = [double]0
try { $th = [double](Get-ChildItem ($env:LOCALAPPDATA + '\Microsoft\Windows\Explorer') -Filter 'thumbcache_*.db' -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
$items += [pscustomobject]@{ id = 'thumbs'; size = $th }
$items += [pscustomobject]@{ id = 'wer'; size = ((Sz ($env:ProgramData + '\Microsoft\Windows\WER\ReportQueue')) + (Sz ($env:ProgramData + '\Microsoft\Windows\WER\ReportArchive'))) }
$items += [pscustomobject]@{ id = 'do'; size = (Sz ($env:SystemRoot + '\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache')) }
$items += [pscustomobject]@{ id = 'dism'; size = [double]-1 }
ConvertTo-Json -InputObject $items -Compress
'@
$script:qCleanRun = @'
$ids = '__IDS__'.Split(',')
function Say([string]$m) { Write-Output $m }
function Wipe([string]$path) {
    if (Test-Path -LiteralPath $path) {
        Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^dp[a-z]*_[0-9a-f]{32}\.txt$' } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    }
}
$before = [double](Get-PSDrive C).Free
foreach ($id in $ids) {
    switch ($id) {
        'usertemp' { Say 'Clearing your temp files...'; Wipe $env:TEMP }
        'wintemp'  { Say 'Clearing Windows temp files...'; Wipe ($env:SystemRoot + '\Temp') }
        'recycle'  { Say 'Emptying the Recycle Bin...'; try { Clear-RecycleBin -Force -ErrorAction Stop } catch { Say 'Recycle Bin: nothing to empty.' } }
        'wu'       { Say 'Clearing the Windows Update download cache...'; Stop-Service wuauserv -Force -ErrorAction SilentlyContinue; Stop-Service bits -Force -ErrorAction SilentlyContinue; Wipe ($env:SystemRoot + '\SoftwareDistribution\Download'); Start-Service bits -ErrorAction SilentlyContinue; Start-Service wuauserv -ErrorAction SilentlyContinue }
        'thumbs'   { Say 'Clearing the thumbnail cache...'; Get-ChildItem ($env:LOCALAPPDATA + '\Microsoft\Windows\Explorer') -Filter 'thumbcache_*.db' -Force -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
        'wer'      { Say 'Clearing error reports...'; Wipe ($env:ProgramData + '\Microsoft\Windows\WER\ReportQueue'); Wipe ($env:ProgramData + '\Microsoft\Windows\WER\ReportArchive') }
        'do'       { Say 'Clearing the Delivery Optimization cache...'; Stop-Service DoSvc -Force -ErrorAction SilentlyContinue; Wipe ($env:SystemRoot + '\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'); Start-Service DoSvc -ErrorAction SilentlyContinue }
        'dism'     { Say 'Cleaning old update files with DISM (this can take a long time)...'; $r = & dism.exe /Online /Cleanup-Image /StartComponentCleanup | Out-String; Say $r }
    }
}
$after = [double](Get-PSDrive C).Free
Say ('DONE. Freed about ' + [Math]::Round(($after - $before) / 1MB) + ' MB. Free space on C: ' + [Math]::Round($after / 1GB, 1) + ' GB.')
'@
function Update-CleanUi {
    $u = $script:cleanUi
    if ($null -eq $u -or $null -eq $script:cleanSizes) { return }
    foreach ($k in @($u.Boxes.Keys)) {
        $sz = $script:cleanSizes[$k]
        if ($null -eq $sz) { continue }
        if ($sz -lt 0) { $txt = '' } else { $txt = '  (' + (Fmt-Size $sz) + ')' }
        $u.Boxes[$k].Content = $u.Labels[$k] + $txt
    }
    if ($null -ne $script:cleanSizes['free']) { $u.Free.Text = (T 'Free space on C:') + ' ' + (Fmt-Size $script:cleanSizes['free']) }
}
function Show-Cleanup {
    $dx = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="600" SizeToContent="Height" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI">
  <Border Margin="12" CornerRadius="18" Background="#14142B" BorderBrush="#00E5FF" BorderThickness="1.5" Padding="22">
    <StackPanel>
      <TextBlock x:Name="T" Foreground="#00E5FF" FontSize="17" FontWeight="Bold" TextWrapping="Wrap"/>
      <TextBlock x:Name="F" Foreground="#E8E8FF" FontSize="13" Margin="0,10,0,0"/>
      <WrapPanel x:Name="P" Margin="0,12,0,0"/>
      <TextBlock x:Name="N" Foreground="#8888AA" FontSize="12" Margin="0,12,0,0" TextWrapping="Wrap"/>
      <StackPanel x:Name="B" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
    $dlg = [Windows.Markup.XamlReader]::Parse($dx)
    try { $dlg.Owner = $script:win } catch { }
    $dlg.FindName('T').Text = (T 'Clean up the C: drive')
    $freeTb = $dlg.FindName('F'); $freeTb.Text = (T 'Free space on C:') + ' ...'
    $note = $dlg.FindName('N'); $note.Text = (T 'Only temporary files and caches are removed. Your documents are never touched.')
    $wrap = $dlg.FindName('P'); $panel = $dlg.FindName('B')
    $boxes = @{}; $labels = @{}
    $defaults = @('usertemp', 'wintemp', 'thumbs', 'wer', 'wu')
    $measuring = '  (' + (T 'Measuring...') + ')'
    foreach ($c in $script:cleanCats) {
        $tb = New-Object System.Windows.Controls.Primitives.ToggleButton
        $tb.Style = $script:win.FindResource('Pill')
        $labels[$c[0]] = (T $c[1])
        $tb.Content = $labels[$c[0]] + $measuring
        $tb.IsChecked = ($defaults -contains $c[0])
        [void]$wrap.Children.Add($tb)
        $boxes[$c[0]] = $tb
    }
    $script:cleanUi = @{ Boxes = $boxes; Labels = $labels; Free = $freeTb }
    $close = New-Object System.Windows.Controls.Button
    $close.Content = (T 'Close'); $close.Style = $script:win.FindResource('Btn')
    $go = New-Object System.Windows.Controls.Button
    $go.Content = (T 'Clean selected'); $go.Style = $script:win.FindResource('Btn')
    $pick = (T 'Pick at least one item.')
    $close.Add_Click({ $dlg.DialogResult = $false }.GetNewClosure())
    $go.Add_Click({
        $sel = @()
        foreach ($k in @($boxes.Keys)) { if ($boxes[$k].IsChecked) { $sel += $k } }
        if ($sel.Count -eq 0) { $note.Text = $pick; return }
        $dlg.Tag = ($sel -join ',')
        $dlg.DialogResult = $true
    }.GetNewClosure())
    [void]$panel.Children.Add($close); [void]$panel.Children.Add($go)
    Update-CleanUi
    Start-PSQuery 'cleanup sizes' $script:qCleanSizes 90 ''
    $r = $dlg.ShowDialog()
    $script:cleanUi = $null
    if ($r -eq $true -and $dlg.Tag) {
        $code = $script:qCleanRun.Replace('__IDS__', [string]$dlg.Tag)
        Run-DP 'Clean up drive C' @('(PowerShell job)') $false '' '' 'cleanup' $code
    }
}

# ======================= three-dot menu =======================
function Show-About {
    $txt = "Version: v9.1`r`nLanguage: " + $script:LangCode + "`r`nSettings: " + $script:dataDir
    [void](Show-Dark (T 'About DiskPart Studio') $txt)
}
function Build-Menu {
    $script:MenuPanel.Children.Clear()
    $items = @()
    if ($script:cfg.RemovableOnly) { $mode = (T 'ON') } else { $mode = (T 'OFF') }
    $items += ,@((TF 'Removable-only mode: {0}' $mode), { Toggle-RemovableOnly })
    $items += ,@((T 'Make bootable USB from ISO...'), { Start-IsoUsb })
    $items += ,@((T 'Clean up the C: drive...'), { Show-Cleanup })
    if (Test-Installed) {
        $items += ,@((T 'Update Start menu entry'), { Do-InstallApp })
        $items += ,@((T 'Remove from Start menu'), { Do-RemoveApp })
    } else {
        $items += ,@((T 'Add to Start menu'), { Do-InstallApp })
    }
    $items += ,@((T 'About DiskPart Studio'), { Show-About })
    foreach ($it in $items) {
        $b = New-Object System.Windows.Controls.Button
        $b.Content = $it[0]; $b.Style = $script:win.FindResource('Btn')
        $b.Margin = Thick 2; $b.MinWidth = 300
        $b.Tag = $it[1]
        $b.Add_Click({ param($s, $e) $script:MenuPopup.IsOpen = $false; Safe $s.Tag })
        [void]$script:MenuPanel.Children.Add($b)
    }
}

# ======================= window wiring =======================
# ---- maximize / full screen (fills the work area, taskbar stays visible) ----
foreach ($b in @($BtnMenu, $BtnMin, $BtnMax, $BtnClose)) { $b.FontFamily = New-Object System.Windows.Media.FontFamily('Segoe MDL2 Assets') }
$BtnMin.Content = [string][char]0xE921
$BtnMax.Content = [string][char]0xE922
$BtnClose.Content = [string][char]0xE8BB
$BtnMenu.Content = [string][char]0xE712
$script:isMax = $false
$script:restoreBounds = $null

function Get-WorkAreaDip {
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:win)
    $wa = [System.Windows.Forms.Screen]::FromHandle($helper.Handle).WorkingArea
    $src = [System.Windows.PresentationSource]::FromVisual($script:win)
    $m = $src.CompositionTarget.TransformFromDevice
    $tl = $m.Transform((New-Object System.Windows.Point($wa.Left, $wa.Top)))
    $br = $m.Transform((New-Object System.Windows.Point($wa.Right, $wa.Bottom)))
    return @{ L = $tl.X; T = $tl.Y; W = ($br.X - $tl.X); H = ($br.Y - $tl.Y) }
}

function Toggle-Max {
    if ($script:isMax) {
        $b = $script:restoreBounds
        $script:RootGrid.Margin = Thick 14
        $script:GlowBorder.Visibility = 'Visible'
        $script:MainBorder.CornerRadius = New-Object System.Windows.CornerRadius(22)
        $script:TitleBar.CornerRadius = New-Object System.Windows.CornerRadius(22, 22, 0, 0)
        $script:win.Left = $b.L; $script:win.Top = $b.T; $script:win.Width = $b.W; $script:win.Height = $b.H
        $script:BtnMax.Content = [string][char]0xE922
        $script:isMax = $false
        foreach ($th in @($script:ThR, $script:ThB, $script:ThC)) { $th.Visibility = 'Visible' }
    } else {
        $script:restoreBounds = @{ L = $script:win.Left; T = $script:win.Top; W = $script:win.Width; H = $script:win.Height }
        $a = Get-WorkAreaDip
        $script:RootGrid.Margin = Thick 0
        $script:GlowBorder.Visibility = 'Collapsed'
        $script:MainBorder.CornerRadius = New-Object System.Windows.CornerRadius(0)
        $script:TitleBar.CornerRadius = New-Object System.Windows.CornerRadius(0)
        $script:win.Left = $a.L; $script:win.Top = $a.T; $script:win.Width = $a.W; $script:win.Height = $a.H
        $script:BtnMax.Content = [string][char]0xE923
        $script:isMax = $true
        foreach ($th in @($script:ThR, $script:ThB, $script:ThC)) { $th.Visibility = 'Collapsed' }
    }
}

$TitleBar.Add_MouseLeftButtonDown({
    param($s, $e)
    if ($e.ClickCount -eq 2) { Safe { Toggle-Max }; return }
    if ($e.ButtonState -eq 'Pressed' -and -not $script:isMax) { try { $script:win.DragMove() } catch { } }
})
$BtnMin.Add_Click({ $script:win.WindowState = 'Minimized' })
$BtnMax.Add_Click({ Safe { Toggle-Max } })
$script:win.Add_PreviewKeyDown({
    param($s, $e)
    if ($e.Key -eq 'F11') { Safe { Toggle-Max }; $e.Handled = $true }
})
$BtnClose.Add_Click({ $script:win.Close() })
$BtnRefresh.Add_Click({ Safe { Refresh-All } })
$BtnMenu.Add_Click({ Safe { Build-Menu; $script:MenuPopup.IsOpen = $true } })
$script:copyTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:copyTimer.Interval = [TimeSpan]::FromMilliseconds(1600)
$script:copyTimer.Add_Tick({ $script:copyTimer.Stop(); $script:BtnCopyLog.Content = (T 'Copy log') })
$BtnCopyLog.Add_Click({
    Safe {
        [System.Windows.Clipboard]::SetText($script:Log.Text)
        $script:BtnCopyLog.Content = (T 'Copied!')
        $script:copyTimer.Stop(); $script:copyTimer.Start()
    }
})
$ThR.Add_DragDelta({ param($s, $e) if (-not $script:isMax) { $script:win.Width = [Math]::Max(760, $script:win.Width + $e.HorizontalChange) } })
$ThB.Add_DragDelta({ param($s, $e) if (-not $script:isMax) { $script:win.Height = [Math]::Max(520, $script:win.Height + $e.VerticalChange) } })
$ThC.Add_DragDelta({
    param($s, $e)
    if (-not $script:isMax) {
        $script:win.Width = [Math]::Max(760, $script:win.Width + $e.HorizontalChange)
        $script:win.Height = [Math]::Max(520, $script:win.Height + $e.VerticalChange)
    }
})
$BtnClearLog.Add_Click({ $script:Log.Clear() })
$BtnSaveLog.Add_Click({
    Safe {
        $sfd = New-Object System.Windows.Forms.SaveFileDialog
        $sfd.Filter = 'Text files|*.txt'; $sfd.FileName = 'diskpart-log.txt'
        if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            [IO.File]::WriteAllText($sfd.FileName, $script:Log.Text)
        }
    }
})
$BtnRun.Add_Click({
    Safe {
        $lines = @($script:Custom.Text -split "`r?`n" | Where-Object { $_.Trim() })
        if ($lines.Count -eq 0) { Show-Msg 'Type some DiskPart commands first.'; return }
        Run-DP 'Custom script' $lines $true 'RUN' (T 'Custom DiskPart commands. They may modify or erase disks. This blocks other jobs while it runs.') '*'
    }
})

# mouse wheel scrolls the page (no visible scroll bar); log and script box scroll themselves when they have content
$script:win.Add_PreviewMouseWheel({
    param($s, $e)
    $overLog = ($script:Log.IsMouseOver -and ($script:Log.ExtentHeight -gt $script:Log.ViewportHeight))
    $overCustom = ($script:Custom.IsMouseOver -and ($script:Custom.ExtentHeight -gt $script:Custom.ViewportHeight))
    if (-not ($overLog -or $overCustom)) {
        $script:MainScroll.ScrollToVerticalOffset($script:MainScroll.VerticalOffset - $e.Delta)
        $e.Handled = $true
    }
})

$script:win.Add_Closing({
    param($s, $e)
    if ($script:jobs.Count -gt 0) {
        $msg = (TF 'DiskPart is still working on {0} job(s). If you close now they keep running in the background until they finish.' $script:jobs.Count) + "`r`n`r`n" + (T 'Close anyway?')
        if (-not (Show-Dark 'DiskPart Studio' $msg $true)) { $e.Cancel = $true }
    }
})

Build-PartChips $null
$script:win.Add_Closing({ Capture-Window })
$script:win.Add_Loaded({
    Safe {
        $script:win.Title = 'DiskPart Studio v9.1'
        Write-Log 'DiskPart Studio v9.1 ready (loads disks with child processes). Click a disk card, then a partition, then an action.'
        Write-Log ('Language: ' + $script:LangCode + ' (follows the Windows display language; put a code in lang.txt to override)')
        Write-Log 'Tip: you can run jobs on different disks at the same time. Quick clean + Quick format is enough for most cards.'
        [void]$script:DiskPanel.Children.Add((New-Tb 'Loading disks...' 12 '#6B6B90'))
        $script:timer.Start()
        Refresh-All
        if ($script:startMax) { Toggle-Max }
        Safe { Set-WindowAppId }
        if (-not (Test-Installed) -and -not $script:cfg.AskedInstall -and -not (Test-RunningInstalled)) {
            $script:cfg.AskedInstall = $true
            Save-Settings
            if (Show-Dark (T 'Add to Start menu?') (T 'Add DiskPart Studio to the Start menu so you can find it by searching? This copies the app to your user folder. No admin rights needed.') $true $false) {
                Install-App
                [void](Show-Dark 'DiskPart Studio' (T 'Added. Search for DiskPart Studio in the Start menu. Right-click it there to pin it to the taskbar.'))
            }
        }
    }
})

[void]$script:win.ShowDialog()

}
catch {
    try { Add-Type -AssemblyName PresentationFramework } catch { }
    $msg = "DiskPart Studio hit an error:`r`n`r`n" + $_.Exception.Message + "`r`n`r`n" + $_.ScriptStackTrace
    try { Set-Content -Path (Join-Path $env:TEMP 'DiskPartStudio-error.txt') -Value $msg } catch { }
    [void][System.Windows.MessageBox]::Show($msg, 'DiskPart Studio error')
}
