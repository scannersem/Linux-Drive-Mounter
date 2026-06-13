<#
.SYNOPSIS
    Linux Drive Mounter - scan attached drives, detect Linux filesystems
    (ext2/3/4, xfs, btrfs) plus Windows ones, and mount/unmount them with
    full read/write access.

.DESCRIPTION
    Windows has no native ext/xfs/btrfs driver, so read/write mounting of
    Linux filesystems is delegated to WSL2 ("wsl --mount"). Windows-native
    filesystems (NTFS/FAT/exFAT/ReFS) are mounted by assigning a drive letter.

    Requires Administrator rights (auto-elevates) and, for Linux filesystems,
    WSL2 with a distro installed ("wsl --install").
#>

# --- Force WSL to emit UTF-8 so we can parse its output reliably -------------
$env:WSL_UTF8 = '1'

# --- Self-elevate to Administrator ------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA',
            '-File', "`"$PSCommandPath`"")
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            'Administrator rights are required to mount drives.', 'Linux Drive Mounter')
    }
    exit
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

#############################################################################
# Core helpers
#############################################################################

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -le 0) { return '' }
    $u = 'B', 'KB', 'MB', 'GB', 'TB', 'PB'; $i = 0
    while ($Bytes -ge 1024 -and $i -lt $u.Count - 1) { $Bytes /= 1024; $i++ }
    '{0:N1} {1}' -f $Bytes, $u[$i]
}

# Read $Count bytes from a physical drive starting at byte $Position.
# Handles sector alignment required for raw device reads.
function Read-DiskBytes {
    param([int]$DiskNumber, [long]$Position, [int]$Count)
    $path = "\\.\PHYSICALDRIVE$DiskNumber"
    $sector = 512
    $alignedStart = [long]([math]::Floor($Position / $sector) * $sector)
    $delta = [int]($Position - $alignedStart)
    $readLen = [int]([math]::Ceiling(($delta + $Count) / $sector) * $sector)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($path,
            [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite)
        $buf = New-Object byte[] $readLen
        $null = $fs.Seek($alignedStart, [System.IO.SeekOrigin]::Begin)
        $read = $fs.Read($buf, 0, $readLen)
        if ($read -lt ($delta + $Count)) { return $null }
        return $buf[$delta..($delta + $Count - 1)]
    } catch {
        return $null   # device busy (e.g. already wsl-mounted) or no access
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Get-UInt32LE {
    param([byte[]]$Bytes, [int]$Offset)
    [BitConverter]::ToUInt32($Bytes, $Offset)
}

# Identify a Linux filesystem by reading its superblock magic.
# $Offset is the partition's byte offset on the disk.
function Get-LinuxFsType {
    param([int]$DiskNumber, [long]$Offset)

    # ext2/3/4: magic 0xEF53 at superblock offset 0x38 (abs 1024 + 56 = 1080)
    $sb = Read-DiskBytes -DiskNumber $DiskNumber -Position ($Offset + 1024) -Count 256
    if ($sb -and $sb.Length -ge 98 -and $sb[56] -eq 0x53 -and $sb[57] -eq 0xEF) {
        $featCompat   = Get-UInt32LE $sb 0x5C   # has_journal = 0x4
        $featIncompat = Get-UInt32LE $sb 0x60   # extents=0x40, 64bit=0x80, flex_bg=0x200
        if ($featIncompat -band 0x2C0) { return 'ext4' }
        elseif ($featCompat -band 0x4) { return 'ext3' }
        else { return 'ext2' }
    }

    # xfs: "XFSB" at offset 0
    $b = Read-DiskBytes -DiskNumber $DiskNumber -Position $Offset -Count 4
    if ($b -and ([System.Text.Encoding]::ASCII.GetString($b)) -eq 'XFSB') { return 'xfs' }

    # btrfs: "_BHRfS_M" at offset 0x10040
    $b = Read-DiskBytes -DiskNumber $DiskNumber -Position ($Offset + 0x10040) -Count 8
    if ($b -and ([System.Text.Encoding]::ASCII.GetString($b)) -eq '_BHRfS_M') { return 'btrfs' }

    # Linux swap: "SWAPSPACE2"/"SWAP-SPACE" at offset 0xFF6 (page-1 - 10)
    $b = Read-DiskBytes -DiskNumber $DiskNumber -Position ($Offset + 0xFF6) -Count 10
    if ($b) {
        $s = [System.Text.Encoding]::ASCII.GetString($b)
        if ($s -eq 'SWAPSPACE2' -or $s -eq 'SWAP-SPACE') { return 'swap' }
    }

    return $null
}

function Get-DefaultDistro {
    try {
        $raw = & wsl.exe -l -q 2>$null
        return ($raw | Where-Object { $_ -and $_.Trim() } |
            Select-Object -First 1).Trim()
    } catch { return $null }
}

function Test-WslReady {
    # Returns: 'ok', 'no-wsl', or 'no-distro'
    $out = & wsl.exe --status 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $out -match 'not installed|is not recognized') {
        return 'no-wsl'
    }
    if (-not (Get-DefaultDistro)) { return 'no-distro' }
    return 'ok'
}

function Get-WslMountPath {
    param([int]$DiskNumber, [int]$PartitionNumber)
    $distro = Get-DefaultDistro
    if (-not $distro) { return $null }
    "\\wsl$\$distro\mnt\wsl\PHYSICALDRIVE${DiskNumber}p${PartitionNumber}"
}

#############################################################################
# Inventory
#############################################################################

function Get-DriveInventory {
    $items = New-Object System.Collections.ArrayList
    $disks = Get-Disk | Sort-Object Number
    foreach ($disk in $disks) {
        $diskLabel = "$($disk.Number): $($disk.FriendlyName)"
        $parts = $null
        try { $parts = Get-Partition -DiskNumber $disk.Number -ErrorAction Stop } catch {}
        if (-not $parts) { continue }
        foreach ($p in ($parts | Sort-Object PartitionNumber)) {
            if ($p.Size -le 0) { continue }
            $vol = $null
            try { $vol = Get-Volume -Partition $p -ErrorAction Stop } catch {}

            $fs = $null; $kind = 'other'; $label = ''; $status = 'Not mounted'; $mountPoint = ''

            if ($vol -and $vol.FileSystemType -and
                $vol.FileSystemType -ne 'Unknown' -and $vol.FileSystem -ne 'RAW') {
                # Windows-native filesystem
                $fs = $vol.FileSystemType
                $kind = 'windows'
                $label = $vol.FileSystemLabel
                if ($p.DriveLetter) {
                    $status = 'Mounted'
                    $mountPoint = "$($p.DriveLetter):\"
                }
            } else {
                # Not recognised by Windows -> probe for a Linux filesystem
                $fs = Get-LinuxFsType -DiskNumber $disk.Number -Offset $p.Offset
                if ($fs) {
                    if ($fs -eq 'swap') {
                        $kind = 'other'
                    } else {
                        $kind = 'linux'
                        $mp = Get-WslMountPath -DiskNumber $disk.Number -PartitionNumber $p.PartitionNumber
                        if ($mp -and (Test-Path -LiteralPath $mp -ErrorAction SilentlyContinue)) {
                            $status = 'Mounted'
                            $mountPoint = $mp
                        }
                    }
                } else {
                    # could not read (busy) -> may be a wsl-mounted linux disk
                    $mp = Get-WslMountPath -DiskNumber $disk.Number -PartitionNumber $p.PartitionNumber
                    if ($mp -and (Test-Path -LiteralPath $mp -ErrorAction SilentlyContinue)) {
                        $fs = 'linux'; $kind = 'linux'; $status = 'Mounted'; $mountPoint = $mp
                    } else {
                        $fs = if ($p.Type) { $p.Type } else { 'Unknown' }
                    }
                }
            }

            $null = $items.Add([PSCustomObject]@{
                Disk            = $diskLabel
                Part            = $p.PartitionNumber
                Label           = $label
                Filesystem      = $fs
                Size            = Format-Size $p.Size
                Status          = $status
                MountPoint      = $mountPoint
                # hidden fields used by actions
                DiskNumber      = $disk.Number
                PartitionNumber = $p.PartitionNumber
                Kind            = $kind
            })
        }
    }
    return $items
}

#############################################################################
# Mount / Unmount actions
#############################################################################

function Get-FreeDriveLetter {
    $used = (Get-Volume | Where-Object DriveLetter).DriveLetter
    foreach ($c in [char[]](90..68)) {   # Z down to D
        if ($used -notcontains $c) { return $c }
    }
    return $null
}

# Returns a result object: @{ Ok = $bool; Message = '...'; Open = '<path or null>' }
function Invoke-MountItem {
    param($Item)
    if (-not $Item) { return @{ Ok = $false; Message = 'No partition selected.' } }

    if ($Item.Kind -eq 'windows') {
        $letter = Get-FreeDriveLetter
        if (-not $letter) { return @{ Ok = $false; Message = 'No free drive letter available.' } }
        try {
            Get-Partition -DiskNumber $Item.DiskNumber -PartitionNumber $Item.PartitionNumber |
                Set-Partition -NewDriveLetter $letter -ErrorAction Stop
            return @{ Ok = $true; Message = "Mounted at ${letter}:\"; Open = "${letter}:\" }
        } catch {
            return @{ Ok = $false; Message = "Mount failed: $($_.Exception.Message)" }
        }
    }
    elseif ($Item.Kind -eq 'linux') {
        $ready = Test-WslReady
        if ($ready -eq 'no-wsl') {
            return @{ Ok = $false; Message = 'WSL2 is not installed. Run "wsl --install" (then reboot) to mount Linux filesystems.' }
        }
        if ($ready -eq 'no-distro') {
            return @{ Ok = $false; Message = 'WSL2 has no Linux distro installed. Install one (e.g. "wsl --install -d Ubuntu") to browse mounted files.' }
        }
        $dev = "\\.\PHYSICALDRIVE$($Item.DiskNumber)"
        $out = & wsl.exe --mount $dev --partition $Item.PartitionNumber 2>&1 | Out-String
        # retry with explicit type if auto-detect failed and we know the fs
        if ($LASTEXITCODE -ne 0 -and $Item.Filesystem -match '^(ext\d|xfs|btrfs)$') {
            $type = if ($Item.Filesystem -match '^ext') { 'ext4' } else { $Item.Filesystem }
            $out2 = & wsl.exe --mount $dev --partition $Item.PartitionNumber --type $type 2>&1 | Out-String
            $out = "$out`n$out2"
        }
        Start-Sleep -Milliseconds 800
        $mp = Get-WslMountPath -DiskNumber $Item.DiskNumber -PartitionNumber $Item.PartitionNumber
        if ($mp -and (Test-Path -LiteralPath $mp -ErrorAction SilentlyContinue)) {
            return @{ Ok = $true; Message = "Mounted (read/write) at $mp"; Open = $mp }
        }
        return @{ Ok = $false; Message = "wsl --mount failed:`n$($out.Trim())" }
    }
    else {
        return @{ Ok = $false; Message = "Filesystem '$($Item.Filesystem)' cannot be mounted (swap/unknown)." }
    }
}

function Invoke-UnmountItem {
    param($Item)
    if (-not $Item) { return @{ Ok = $false; Message = 'No partition selected.' } }

    if ($Item.Kind -eq 'windows') {
        try {
            $p = Get-Partition -DiskNumber $Item.DiskNumber -PartitionNumber $Item.PartitionNumber
            if ($p.DriveLetter) {
                Remove-PartitionAccessPath -DiskNumber $Item.DiskNumber `
                    -PartitionNumber $Item.PartitionNumber `
                    -AccessPath "$($p.DriveLetter):\" -ErrorAction Stop
                return @{ Ok = $true; Message = "Unmounted $($p.DriveLetter):\" }
            }
            return @{ Ok = $false; Message = 'Partition has no drive letter.' }
        } catch {
            return @{ Ok = $false; Message = "Unmount failed: $($_.Exception.Message)" }
        }
    }
    elseif ($Item.Kind -eq 'linux') {
        $dev = "\\.\PHYSICALDRIVE$($Item.DiskNumber)"
        $out = & wsl.exe --unmount $dev 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) {
            return @{ Ok = $true; Message = "Unmounted $dev" }
        }
        return @{ Ok = $false; Message = "wsl --unmount failed:`n$($out.Trim())" }
    }
    else {
        return @{ Ok = $false; Message = 'Nothing to unmount for this entry.' }
    }
}

#############################################################################
# GUI
#############################################################################

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Linux Drive Mounter" Height="560" Width="900"
        WindowStartupLocation="CenterScreen" Background="#FF1E1E1E">
    <Grid Margin="10">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="120"/>
        </Grid.RowDefinitions>

        <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,8">
            <TextBlock Text="Attached drives" Foreground="White" FontSize="16"
                       FontWeight="Bold" VerticalAlignment="Center"/>
            <TextBlock x:Name="WslStatus" Foreground="#FFAAAAAA" Margin="16,0,0,0"
                       VerticalAlignment="Center"/>
        </StackPanel>

        <DataGrid x:Name="Grid" Grid.Row="1" AutoGenerateColumns="False"
                  IsReadOnly="True" SelectionMode="Single"
                  Background="#FF252526" Foreground="White" GridLinesVisibility="Horizontal"
                  RowBackground="#FF2D2D30" AlternatingRowBackground="#FF252526"
                  BorderBrush="#FF3F3F46" HeadersVisibility="Column">
            <DataGrid.Columns>
                <DataGridTextColumn Header="Disk" Binding="{Binding Disk}" Width="2*"/>
                <DataGridTextColumn Header="Part" Binding="{Binding Part}" Width="0.5*"/>
                <DataGridTextColumn Header="Label" Binding="{Binding Label}" Width="1.2*"/>
                <DataGridTextColumn Header="Filesystem" Binding="{Binding Filesystem}" Width="1*"/>
                <DataGridTextColumn Header="Size" Binding="{Binding Size}" Width="1*"/>
                <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="1*"/>
                <DataGridTextColumn Header="Mount point" Binding="{Binding MountPoint}" Width="2.5*"/>
            </DataGrid.Columns>
        </DataGrid>

        <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,8,0,8">
            <Button x:Name="BtnRefresh" Content="Refresh"  Width="100" Height="30" Margin="0,0,8,0"/>
            <Button x:Name="BtnMount"   Content="Mount"    Width="100" Height="30" Margin="0,0,8,0"/>
            <Button x:Name="BtnUnmount" Content="Unmount"  Width="100" Height="30" Margin="0,0,8,0"/>
            <Button x:Name="BtnOpen"    Content="Open in Explorer" Width="140" Height="30" Margin="0,0,8,0"/>
            <CheckBox x:Name="ChkAutoOpen" Content="Open after mount" Foreground="White"
                      VerticalAlignment="Center" IsChecked="True" Margin="8,0,0,0"/>
        </StackPanel>

        <TextBox x:Name="Log" Grid.Row="3" IsReadOnly="True" Background="#FF1B1B1C"
                 Foreground="#FFD4D4D4" FontFamily="Consolas" VerticalScrollBarVisibility="Auto"
                 TextWrapping="Wrap" BorderBrush="#FF3F3F46"/>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$grid       = $window.FindName('Grid')
$btnRefresh = $window.FindName('BtnRefresh')
$btnMount   = $window.FindName('BtnMount')
$btnUnmount = $window.FindName('BtnUnmount')
$btnOpen    = $window.FindName('BtnOpen')
$chkAuto    = $window.FindName('ChkAutoOpen')
$log        = $window.FindName('Log')
$wslStatus  = $window.FindName('WslStatus')

function Write-Log {
    param([string]$Msg)
    $ts = (Get-Date).ToString('HH:mm:ss')
    $log.AppendText("[$ts] $Msg`r`n")
    $log.ScrollToEnd()
}

function Update-WslBanner {
    switch (Test-WslReady) {
        'ok'        { $wslStatus.Text = 'WSL2: ready'; $wslStatus.Foreground = 'LightGreen' }
        'no-distro' { $wslStatus.Text = 'WSL2: installed, no distro (run: wsl --install -d Ubuntu)'; $wslStatus.Foreground = 'Orange' }
        'no-wsl'    { $wslStatus.Text = 'WSL2: NOT installed - Linux mounting disabled (run: wsl --install)'; $wslStatus.Foreground = 'Orange' }
    }
}

function Refresh-Grid {
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        $grid.ItemsSource = @(Get-DriveInventory)
        Update-WslBanner
        Write-Log "Scan complete - $($grid.Items.Count) partition(s) found."
    } catch {
        Write-Log "Scan error: $($_.Exception.Message)"
    } finally {
        $window.Cursor = [System.Windows.Input.Cursors]::Arrow
    }
}

$btnRefresh.Add_Click({ Refresh-Grid })

$btnMount.Add_Click({
    $item = $grid.SelectedItem
    if (-not $item) { Write-Log 'Select a partition first.'; return }
    Write-Log "Mounting $($item.Disk) partition $($item.Part) ($($item.Filesystem)) ..."
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    $r = Invoke-MountItem -Item $item
    $window.Cursor = [System.Windows.Input.Cursors]::Arrow
    Write-Log $r.Message
    if ($r.Ok) {
        Refresh-Grid
        if ($r.Open -and $chkAuto.IsChecked) { Start-Process explorer.exe $r.Open }
    }
})

$btnUnmount.Add_Click({
    $item = $grid.SelectedItem
    if (-not $item) { Write-Log 'Select a partition first.'; return }
    Write-Log "Unmounting $($item.Disk) partition $($item.Part) ..."
    $window.Cursor = [System.Windows.Input.Cursors]::Wait
    $r = Invoke-UnmountItem -Item $item
    $window.Cursor = [System.Windows.Input.Cursors]::Arrow
    Write-Log $r.Message
    if ($r.Ok) { Refresh-Grid }
})

$btnOpen.Add_Click({
    $item = $grid.SelectedItem
    if (-not $item) { Write-Log 'Select a partition first.'; return }
    if ($item.Status -eq 'Mounted' -and $item.MountPoint) {
        Start-Process explorer.exe $item.MountPoint
    } else {
        Write-Log 'That partition is not mounted.'
    }
})

Write-Log 'Linux Drive Mounter started (Administrator).'
Write-Log 'Linux filesystems (ext/xfs/btrfs) are mounted read/write via WSL2 at \\wsl$\<distro>\mnt\wsl\...'
Refresh-Grid

$null = $window.ShowDialog()
