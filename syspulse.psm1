#Requires -Version 5.1
Set-StrictMode -Version 3.0

#region Configuration

function Get-SyspulseConfig {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [string] $AppDir  = (Join-Path $env:LOCALAPPDATA 'syspulse'),
        [string] $Version = '0.0.0'
    )
    @{
        Version         = $Version
        AppDir          = $AppDir
        BinDir          = Join-Path $AppDir 'bin'
        SettingsFile    = Join-Path $AppDir 'settings.json'
        StateFile       = Join-Path $AppDir 'state.json'
        LogFile         = Join-Path $AppDir 'update.log'
        MutexName       = 'Local\syspulse-update'
        StateMutexName  = 'Local\syspulse-state'
        UpdateDays      = 7
        Repository      = 'nebu0/syspulse'
        SampleMs        = 500
        BarWidth        = 16
        AssetName       = 'syspulse.zip'
        # '.example.com' allows any subdomain; 'example.com' that host only.
        UpdateHosts     = @('api.github.com', 'github.com', '.githubusercontent.com')
        MaxApiBytes     = 1MB
        MaxPackageBytes = 2MB
        MaxExpandBytes  = 8MB
        MaxRedirects    = 5
        TimeoutSec      = 20
    }
}

function Get-RawClass {
    # Counters read twice: the measures are deltas between the two reads.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        Cpu = @{
            Class    = 'Win32_PerfRawData_Counters_ProcessorInformation'
            Property = 'Name', 'PercentProcessorTime', 'PercentProcessorUtility', 'PercentProcessorUtility_Base', 'PercentProcessorPerformance',
                       'PercentProcessorPerformance_Base', 'ActualFrequency', 'ActualFrequency_Base', 'PercentPerformanceLimit', 'ProcessorFrequency', 'Timestamp_Sys100NS'
            Filter   = "Name='_Total'"
        }
        # Hundreds of engines, most never used since boot: those cannot add any load, so they are not transferred.
        GpuEngine = @{ Class = 'Win32_PerfRawData_GPUPerformanceCounters_GPUEngine'; Property = 'Name', 'RunningTime', 'Timestamp_Sys100NS'; Filter = 'RunningTime > 0' }
        Process   = @{ Class = 'Win32_PerfRawData_PerfProc_Process'; Property = 'Name', 'IDProcess', 'PercentProcessorTime', 'WorkingSetPrivate', 'Timestamp_Sys100NS' }
        Disk      = @{ Class = 'Win32_PerfRawData_PerfDisk_PhysicalDisk'; Property = 'Name', 'PercentIdleTime', 'Timestamp_Sys100NS' }
        Network   = @{ Class = 'Win32_PerfRawData_Tcpip_NetworkInterface'; Property = 'Name', 'BytesReceivedPersec', 'BytesSentPersec', 'Timestamp_Sys100NS' }
        Energy    = @{ Class = 'Win32_PerfRawData_PowerMeterCounter_EnergyMeter'; Property = 'Name', 'Energy', 'Timestamp_Sys100NS' }
    }
}

function Get-InstantClass {
    # Values read once, while waiting between the two reads of the counters.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        GpuMemory     = @{ Class = 'Win32_PerfRawData_GPUPerformanceCounters_GPUAdapterMemory'; Property = 'Name', 'SharedUsage', 'DedicatedUsage' }
        Thermal       = @{ Class = 'Win32_PerfRawData_Counters_ThermalZoneInformation'; Property = 'Name', 'HighPrecisionTemperature', 'Temperature', 'PercentPassiveLimit', 'ThrottleReasons' }
        System        = @{ Class = 'Win32_OperatingSystem'; Property = 'TotalVisibleMemorySize', 'FreePhysicalMemory', 'LastBootUpTime' }
        Battery       = @{ Namespace = 'root/wmi'; Class = 'BatteryStatus'; Property = 'PowerOnline', 'Charging', 'RemainingCapacity' }
        BatteryFull   = @{ Namespace = 'root/wmi'; Class = 'BatteryFullChargedCapacity'; Property = 'FullChargedCapacity' }
        BatteryCycles = @{ Namespace = 'root/wmi'; Class = 'BatteryCycleCount'; Property = 'CycleCount' }
        BatteryId     = @{ Class = 'Win32_Battery'; Property = 'DeviceID' }
    }
}

#endregion
#region Settings

function Get-SettingSpec {
    # Default and allowed values of each setting. The command-line options share them.
    [CmdletBinding()]
    [OutputType([Collections.Specialized.OrderedDictionary])]
    param()
    $spec = [ordered]@{
        DefaultView = @{ Default = 'snapshot'; Allowed = @('snapshot', 'watch'); Noun = 'view'; Range = 'snapshot or watch'; Help = "What 'syspulse' shows: snapshot or watch" }
        Interval    = @{ Default = 2.0; Minimum = 0.5; Maximum = 3600; Noun = 'interval'; Range = 'seconds between 0.5 and 3600'; Help = 'Seconds between refreshes (0.5 to 3600)' }
        Top         = @{ Default = 5; Minimum = 0; Maximum = 100; Integer = $true; Noun = 'process count'; Range = '0 to 100'; Help = 'Processes to list (0 to 100, 0 hides them)' }
        Sort        = @{ Default = 'cpu'; Allowed = @('cpu', 'memory', 'gpu'); Noun = 'sort column'; Range = 'cpu, memory or gpu'; Help = 'Sort processes by cpu, memory or gpu' }
        AutoUpdate  = @{ Default = 'auto'; Allowed = @('auto', 'notify', 'off'); Noun = 'update mode'; Range = 'auto, notify or off'; Help = 'auto, notify or off (notify only reports new versions)' }
    }
    $spec
}

function ConvertTo-SettingValue {
    # The typed value, or $null when the setting does not allow it.
    [CmdletBinding()]
    [OutputType([string], [int], [double])]
    param([Parameter(Mandatory)][hashtable] $Spec, [AllowNull()] $Value)
    if ($Spec.ContainsKey('Allowed')) {
        $text = ([string] $Value).ToLowerInvariant()
        if ($Spec.Allowed -contains $text) { return $text }
        return $null
    }
    if ($Value -is [bool] -or $null -eq $Value) { return $null }
    $text = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $Value)
    if (-not (Test-CliNumber $text -Minimum $Spec.Minimum -Maximum $Spec.Maximum -Integer:($Spec.ContainsKey('Integer')))) { return $null }
    $number = [double]::Parse($text, [Globalization.CultureInfo]::InvariantCulture)
    if ($Spec.ContainsKey('Integer')) { return [int] $number }
    $number
}

function Get-SettingError {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable] $Spec, [AllowEmptyString()][string] $Text)
    "invalid $($Spec.Noun) '$Text' (use $($Spec.Range))"
}

function Format-SettingValue {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Value)
    if ($Value -is [string]) { return $Value }
    Format-Number $Value '0.##'
}

function ConvertFrom-SettingJson {
    # Saved lists the settings the user chose. A missing or invalid value falls back to its default.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyString()][string] $Json)
    $saved = $null
    if ($Json) { try { $saved = $Json | ConvertFrom-Json } catch { $saved = $null } }
    $spec = Get-SettingSpec
    $setting = @{ Saved = @() }
    foreach ($name in $spec.Keys) {
        $value = ConvertTo-SettingValue $spec[$name] (Get-PropertyValue $saved $name)
        if ($null -eq $value) { $setting[$name] = $spec[$name].Default; continue }
        $setting[$name] = $value
        $setting.Saved += $name
    }
    $setting
}

function Read-SyspulseSetting {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    # Without a settings file, the defaults are taken as they are: nothing to check, and no JSON parser
    # to load before the measures.
    $file = $Script:Config.SettingsFile
    if (-not (Test-Path -LiteralPath $file)) {
        $spec = Get-SettingSpec
        $setting = @{ Saved = @() }
        foreach ($name in $spec.Keys) { $setting[$name] = $spec[$name].Default }
        return $setting
    }
    $json = try { [IO.File]::ReadAllText($file) } catch { '' }
    ConvertFrom-SettingJson $json
}

function Save-SyspulseSetting {
    # Only the settings the user chose are written, so a later version can change the other defaults.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable] $Setting)
    $file = $Script:Config.SettingsFile
    if (-not $PSCmdlet.ShouldProcess($file, 'Save settings')) { return }
    $values = [ordered]@{}
    foreach ($name in (Get-SettingSpec).Keys) { if (@($Setting.Saved) -contains $name) { $values[$name] = $Setting[$name] } }
    $null = New-Item -ItemType Directory -Path (Split-Path $file) -Force
    [IO.File]::WriteAllText($file, ($values | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
}

#endregion
#region Utilities

function Get-PropertyValue {
    # PSObject.Properties[] stays safe under strict mode, on CIM instances and JSON objects alike.
    [CmdletBinding()]
    param([Parameter(Position = 0)][AllowNull()] $InputObject, [Parameter(Mandatory, Position = 1)][string] $Name)
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if (-not $property) { return $null }
    $property.Value
}

function Measure-PropertyValue {
    # $null when no instance has the property.
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @(),
        [Parameter(Mandatory, Position = 1)][string] $Name,
        [ValidateSet('Sum', 'Maximum')][string] $Statistic = 'Sum'
    )
    $values = @(foreach ($item in $InputObject) { $value = Get-PropertyValue $item $Name; if ($null -ne $value) { [double] $value } })
    if (-not $values.Count) { return $null }
    if ($Statistic -eq 'Maximum') { return ($values | Measure-Object -Maximum).Maximum }
    ($values | Measure-Object -Sum).Sum
}

function Test-AnyProperty {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @(), [Parameter(Mandatory, Position = 1)][string] $Name)
    foreach ($item in $InputObject) { if (Get-PropertyValue $item $Name) { return $true } }
    $false
}

function Test-Instance {
    # Fixtures and CIM reads may hold $null where a class has no instance.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @())
    foreach ($item in $InputObject) { if ($null -ne $item) { return $true } }
    $false
}

function ConvertTo-InstanceMap {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @())
    $map = @{}
    foreach ($item in $InputObject) { if ($null -ne $item) { $map[[string] (Get-PropertyValue $item 'Name')] = $item } }
    $map
}

function ConvertTo-Rounded {
    [CmdletBinding()]
    param([Parameter(Position = 0)][AllowNull()] $Value, [int] $Digits = 1)
    if ($null -eq $Value) { return $null }
    [math]::Round([double] $Value, $Digits)
}

function Get-ManifestVersion {
    # Read as text: Import-PowerShellDataFile may not load when PSModulePath comes from another PowerShell.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Path)
    $match = [regex]::Match([IO.File]::ReadAllText($Path), "(?m)^[\s@{]*ModuleVersion\s*=\s*'(\d+\.\d+\.\d+)'")
    if (-not $match.Success) { throw "No module version in $Path." }
    $match.Groups[1].Value
}

function Get-OsVersion {
    $cv = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    '10.0.{0}.{1}' -f $cv.GetValue('CurrentBuild'), $cv.GetValue('UBR')
}

#endregion
#region Collection

function New-PulseSession {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Opens a local, read-only session.')]
    [CmdletBinding()]
    param()
    New-CimSession
}

function Read-CimClass {
    # A class missing on this PC yields no instance, never an error. A query naming a counter this
    # Windows build lacks fails as a whole, so it is retried with every property.
    [CmdletBinding()]
    [OutputType([object[]], [Array])]
    param([AllowNull()] $Session, [Parameter(Mandatory)][hashtable] $Spec)
    $options = @{ ClassName = $Spec.Class; ErrorAction = 'Stop' }
    if ($Session) { $options.CimSession = $Session }
    if ($Spec.ContainsKey('Namespace')) { $options.Namespace = $Spec.Namespace }
    if ($Spec.ContainsKey('Filter')) { $options.Filter = $Spec.Filter }
    try { return , @(Get-CimInstance @options -Property $Spec.Property) } catch { Write-Verbose "$($Spec.Class): $($_.Exception.Message)" }
    try { , @(Get-CimInstance @options) } catch { , @() }
}

function Read-PulseSample {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()] $Session, [Parameter(Mandatory)][hashtable] $Classes)
    $sample = @{}
    foreach ($name in $Classes.Keys) { $sample[$name] = Read-CimClass -Session $Session -Spec $Classes[$name] }
    $sample
}

function Get-SystemDrive {
    # SystemDirectory covers a parent process that cleared SystemDrive.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($env:SystemDrive) { return $env:SystemDrive.TrimEnd('\') }
    [IO.Path]::GetPathRoot([Environment]::SystemDirectory).TrimEnd('\')
}

function Read-DriveSpace {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string] $Name)
    try {
        $drive = New-Object IO.DriveInfo $Name
        [pscustomobject]@{ Name = $Name; TotalBytes = [double] $drive.TotalSize; FreeBytes = [double] $drive.AvailableFreeSpace }
    } catch {
        Write-Verbose "${Name}: $($_.Exception.Message)"
        $null
    }
}

function Read-PulseState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    try { [IO.File]::ReadAllText($Path) | ConvertFrom-Json } catch { $null }
}

function Save-PulseState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Value', Justification = 'Used in the locked block.')]
    [CmdletBinding()]
    # The snapshot and the background update both write this file: one at a time, and through a
    # temporary file, so that a reader never sees half of it.
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Name, [AllowNull()] $Value)
    $key = $Name
    try {
        $null = Invoke-WithMutex -Name $Script:Config.StateMutexName -TimeoutMs 2000 -ScriptBlock {
            $state = Read-PulseState $Path
            if (-not $state) { $state = [pscustomobject]@{} }
            $state | Add-Member -NotePropertyName $key -NotePropertyValue $Value -Force
            $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
            $temporary = "$Path.tmp"
            [IO.File]::WriteAllText($temporary, ($state | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
            if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) } else { [IO.File]::Move($temporary, $Path) }
        }
    } catch { Write-Verbose "${Path}: $($_.Exception.Message)" }
}

function Invoke-PowerCfg {
    # Native stderr turns into a terminating error under ErrorActionPreference Stop on Windows PowerShell 5.1.
    [CmdletBinding()]
    [OutputType([object[]], [Array])]
    param([Parameter(Mandatory)][string[]] $ArgumentList)
    $ErrorActionPreference = 'Continue'
    $output = & (Join-Path $env:SystemRoot 'System32\powercfg.exe') @ArgumentList 2>$null
    if ($LASTEXITCODE) { return , @() }
    , @($output)
}

function Read-BatteryReport {
    # Without administrator rights, the design capacity is only in the powercfg battery report.
    [CmdletBinding()]
    [OutputType([xml])]
    param()
    $path = Join-Path ([IO.Path]::GetTempPath()) "syspulse-$PID-battery.xml"
    try {
        $null = Invoke-PowerCfg '/batteryreport', '/xml', '/output', $path
        [xml] [IO.File]::ReadAllText($path)
    } catch {
        Write-Verbose "battery report: $($_.Exception.Message)"
        $null
    } finally { Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue }
}

function ConvertFrom-BatteryReport {
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowNull()] $Report)
    if (-not $Report) { return $null }
    $nodes = $Report.SelectNodes("//*[local-name()='Battery']/*[local-name()='DesignCapacity']")
    $capacity = 0.0
    foreach ($node in $nodes) { $capacity += [double] $node.InnerText }
    if ($capacity -le 0) { return $null }
    $capacity
}

function Get-BatteryId {
    # Win32_Battery DeviceID joins serial number, maker and model: a new battery gets a new ID.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @())
    (@(foreach ($item in $InputObject) { Get-PropertyValue $item 'DeviceID' }) | Where-Object { $_ } | Sort-Object) -join ','
}

function Get-BatteryDesign {
    # The battery report takes about half a second, so its result is kept per battery.
    [CmdletBinding()]
    param([AllowEmptyString()][string] $Id, [Parameter(Mandatory)][string] $StateFile)
    if (-not $Id) { return $null }
    # A report without the capacity is tried again the next day.
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $cached = Get-PropertyValue (Read-PulseState $StateFile) 'BatteryDesign'
    $known = $null -ne (Get-PropertyValue $cached 'Capacity') -or (Get-PropertyValue $cached 'Date') -eq $today
    if ($cached -and (Get-PropertyValue $cached 'Id') -eq $Id -and $known) { return Get-PropertyValue $cached 'Capacity' }
    $capacity = ConvertFrom-BatteryReport (Read-BatteryReport)
    Save-PulseState $StateFile -Name 'BatteryDesign' -Value ([pscustomobject]@{ Id = $Id; Capacity = $capacity; Date = $today })
    $capacity
}

function ConvertFrom-PowerSetting {
    # powercfg labels are translated, so settings are found by GUID. The last index of a setting is its DC (on battery) value.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][string[]] $Line = @())
    $values = @{}
    $current = ''
    foreach ($text in $Line) {
        if ($text -match '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})') { $current = $Matches[1].ToLowerInvariant() }
        elseif ($current -and $text -match '0x([0-9a-f]+)\s*$') { $values[$current] = [Convert]::ToInt32($Matches[1], 16) }
    }
    $values
}

function Read-BatteryLevel {
    # Windows constants: BATLEVELLOW and BATLEVELCRIT in the battery subgroup.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $values = ConvertFrom-PowerSetting (Invoke-PowerCfg '/q', 'SCHEME_CURRENT', 'SUB_BATTERY')
    $low = $values['8183ba9a-e910-48da-8769-14ae6dc1170a']
    if ($null -eq $low) { return $null }
    [pscustomobject]@{ Low = $low; Critical = $values['9a66d8d7-4ff7-4ef9-b5a2-5a326ca2a469'] }
}

function Add-PulseContext {
    # What CIM does not give: space on the system drive, battery design capacity, and the battery
    # levels set in Windows, read only when the battery is about to need them.
    # The watch loop passes the same cache to every frame, so the battery values are read once.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Instant, [Parameter(Mandatory)][string] $StateFile, [hashtable] $Cache = @{})
    $Instant.Drive = Read-DriveSpace (Get-SystemDrive)
    if (-not $Cache.ContainsKey('BatteryDesign')) { $Cache.BatteryDesign = Get-BatteryDesign -Id (Get-BatteryId $Instant['BatteryId']) -StateFile $StateFile }
    $Instant.BatteryDesign = $Cache.BatteryDesign
    $Instant.BatteryLevel = $null
    $battery = Get-BatteryMeasure -Status $Instant['Battery'] -Full $Instant['BatteryFull']
    if (-not $battery -or $battery.PowerOnline -or $null -eq $battery.Percent -or $battery.Percent -gt 20) { return }
    if (-not $Cache.ContainsKey('BatteryLevel')) { $Cache.BatteryLevel = Read-BatteryLevel }
    $Instant.BatteryLevel = $Cache.BatteryLevel
}

#endregion
#region Measures

function Select-Instance {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]] $InputObject = @(), [Parameter(Mandatory)][string] $Name)
    @($InputObject | Where-Object { (Get-PropertyValue $_ 'Name') -eq $Name }) | Select-Object -First 1
}

function Get-CounterDelta {
    # $null when the counter is missing from either read.
    [CmdletBinding()]
    param([AllowNull()] $First, [AllowNull()] $Second, [Parameter(Mandatory)][string] $Name)
    $a = Get-PropertyValue $First -Name $Name
    $b = Get-PropertyValue $Second -Name $Name
    if ($null -eq $a -or $null -eq $b) { return $null }
    [double] $b - [double] $a
}

function Get-AverageBulk {
    # PERF_AVERAGE_BULK counters: delta of the value over delta of its _Base counter.
    [CmdletBinding()]
    param([AllowNull()] $First, [AllowNull()] $Second, [Parameter(Mandatory)][string] $Name)
    $value = Get-CounterDelta $First $Second -Name $Name
    $base  = Get-CounterDelta $First $Second -Name "${Name}_Base"
    if ($null -eq $value -or -not $base) { return $null }
    $value / $base
}

function Limit-Percent {
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][double] $Value)
    # Double literals: with an integer first argument, PowerShell picks the Int32 overloads.
    [math]::Round([math]::Min([double] 100, [math]::Max([double] 0, $Value)), 1)
}

function Get-CpuFrequency {
    # Actual Frequency when this Windows build has it, otherwise base frequency x % Processor Performance.
    [CmdletBinding()]
    param([AllowNull()] $First, [AllowNull()] $Second, [double] $BaseMHz)
    $actual = Get-AverageBulk $First $Second -Name 'ActualFrequency'
    if ($actual) { return [math]::Round($actual) }
    $performance = Get-AverageBulk $First $Second -Name 'PercentProcessorPerformance'
    if ($performance -and $BaseMHz) { return [math]::Round($BaseMHz * $performance / 100) }
    $null
}

function Get-CpuMeasure {
    # % Processor Time (100NS_TIMER_INV), the value Task Manager shows since August 2025.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]] $First = @(), [AllowNull()][AllowEmptyCollection()][object[]] $Second = @())
    $a = Select-Instance $First '_Total'
    $b = Select-Instance $Second '_Total'
    $elapsed = Get-CounterDelta $a $b -Name 'Timestamp_Sys100NS'
    $idle    = Get-CounterDelta $a $b -Name 'PercentProcessorTime'
    if (-not ($elapsed -gt 0) -or $null -eq $idle) { return $null }
    $base    = [double] (Get-PropertyValue $b 'ProcessorFrequency')
    $utility = Get-AverageBulk $a $b -Name 'PercentProcessorUtility'
    $limit   = Get-PropertyValue $b 'PercentPerformanceLimit'
    [pscustomobject]@{
        Percent          = Limit-Percent (100 * (1 - $idle / $elapsed))
        Utility          = if ($null -ne $utility) { [math]::Round($utility, 1) } else { $null }
        FrequencyMHz     = Get-CpuFrequency $a $b -BaseMHz $base
        BaseMHz          = if ($base) { $base } else { $null }
        PerformanceLimit = if ($null -ne $limit) { [int] $limit } else { $null }
    }
}

function Get-ElapsedSecond {
    [CmdletBinding()]
    param([AllowNull()] $First, [AllowNull()] $Second)
    $delta = Get-CounterDelta $First $Second -Name 'Timestamp_Sys100NS'
    if (-not ($delta -gt 0)) { return $null }
    $delta / 1e7
}

function Get-SoftwareAdapter {
    # Software renderers hold almost no memory. LUIDs change from one PC, and one boot, to the next.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $Memory = @())
    foreach ($adapter in $Memory) {
        $used = [double] (Get-PropertyValue $adapter 'SharedUsage') + [double] (Get-PropertyValue $adapter 'DedicatedUsage')
        if ($used -lt 1MB -and [string] (Get-PropertyValue $adapter 'Name') -match 'luid_(0x[0-9a-f]+_0x[0-9a-f]+)') { $Matches[1] }
    }
}

function Get-GpuEngineLoad {
    # One entry per process and engine: the share of the interval the engine worked for that process.
    [CmdletBinding()]
    [OutputType([Collections.Generic.List[object]], [Array])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]] $First = @(),
        [AllowNull()][AllowEmptyCollection()][object[]] $Second = @(),
        [AllowEmptyCollection()][string[]] $Exclude = @()
    )
    # Hundreds of instances, most of them idle: no function call per instance, and idle engines are dropped.
    $before = @{}
    foreach ($item in $First) { if ($null -ne $item) { $before[$item.Name] = $item } }
    $load = New-Object Collections.Generic.List[object]
    foreach ($item in $Second) {
        if ($null -eq $item) { continue }
        $old = $before[$item.Name]
        if (-not $old -or $item.RunningTime -le $old.RunningTime -or $item.Timestamp_Sys100NS -le $old.Timestamp_Sys100NS) { continue }
        if ($item.Name -notmatch '^pid_(\d+)_luid_(0x[0-9a-f]+_0x[0-9a-f]+)_phys_(\d+)_eng_(\d+)' -or $Exclude -contains $Matches[2]) { continue }
        $entry = [pscustomobject]@{
            Pid     = [int] $Matches[1]
            Engine  = "$($Matches[2])_$($Matches[3])_$($Matches[4])"
            Percent = 100 * ([double] $item.RunningTime - [double] $old.RunningTime) / ([double] $item.Timestamp_Sys100NS - [double] $old.Timestamp_Sys100NS)
        }
        $load.Add($entry)
    }
    , $load
}

function Get-BusiestEngine {
    # Like Task Manager: each engine adds up its processes, and the busiest engine gives the load.
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][object[]] $Load = @())
    $engines = @{}
    foreach ($entry in $Load) { $engines[$entry.Engine] = [double] $engines[$entry.Engine] + $entry.Percent }
    $busiest = 0.0
    foreach ($value in $engines.Values) { if ($value -gt $busiest) { $busiest = $value } }
    Limit-Percent $busiest
}

function Get-GpuMeasure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyCollection()][object[]] $Load = @(),
        [AllowNull()][AllowEmptyCollection()][object[]] $Memory = @(),
        [AllowEmptyCollection()][string[]] $Software = @()
    )
    $adapters = @(foreach ($adapter in $Memory) {
        if ($null -ne $adapter -and [string] (Get-PropertyValue $adapter 'Name') -match 'luid_(0x[0-9a-f]+_0x[0-9a-f]+)' -and $Software -notcontains $Matches[1]) { $adapter }
    })
    [pscustomobject]@{
        Percent        = Get-BusiestEngine $Load
        DedicatedBytes = Measure-PropertyValue $adapters 'DedicatedUsage'
        SharedBytes    = Measure-PropertyValue $adapters 'SharedUsage'
    }
}

function Get-ProcessMeasure {
    # Grouped by name like the Task Manager apps (instances are named chrome, chrome#1...).
    # Memory is the private working set, the Memory column of Task Manager. The measuring process is named syspulse, or left out.
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]] $First = @(),
        [AllowNull()][AllowEmptyCollection()][object[]] $Second = @(),
        [Parameter(Mandatory)][int] $ProcessorCount,
        [AllowNull()] $GpuLoad,
        [int] $SelfId = -1,
        [switch] $HideSelf
    )
    $skip = @{ '_Total' = $true; 'Idle' = $true }
    $before = @{}
    # By PID: an instance name shifts when a process of the same name exits (chrome#1 becomes chrome).
    foreach ($item in $First) { if ($null -ne $item) { $before[[string] $item.IDProcess] = $item } }
    $apps = @{}
    $owner = @{}
    foreach ($item in $Second) {
        if ($null -eq $item -or $skip.ContainsKey([string] $item.Name)) { continue }
        $name = $item.Name -replace '#\d+$'
        if ($item.IDProcess -eq $SelfId) { if ($HideSelf) { continue }; $name = 'syspulse' }
        if (-not $apps.ContainsKey($name)) { $apps[$name] = @{ Name = $name; Cpu = 0.0; Memory = 0.0; Engines = @{} } }
        $app = $apps[$name]
        $owner[[int] $item.IDProcess] = $app
        $app.Memory += [double] $item.WorkingSetPrivate
        $old = $before[[string] $item.IDProcess]
        if ($old -and $item.Timestamp_Sys100NS -gt $old.Timestamp_Sys100NS) {
            $app.Cpu += 100 * ([double] $item.PercentProcessorTime - [double] $old.PercentProcessorTime) / ([double] $item.Timestamp_Sys100NS - [double] $old.Timestamp_Sys100NS) / $ProcessorCount
        }
    }
    Add-ProcessGpu -Owner $owner -GpuLoad $GpuLoad
    ConvertTo-ProcessRow @($apps.Values) -HasGpu ($null -ne $GpuLoad)
}

function Add-ProcessGpu {
    # Engine loads summed over the processes of each app, like the GPU total.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Owner, [AllowNull()] $GpuLoad)
    foreach ($entry in $GpuLoad) {
        if ($null -eq $entry -or -not $Owner.ContainsKey($entry.Pid)) { continue }
        $engines = $Owner[$entry.Pid].Engines
        $engines[$entry.Engine] = [double] $engines[$entry.Engine] + $entry.Percent
    }
}

function ConvertTo-ProcessRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    # One call for every app, with Limit-Percent inlined: this runs for each of the ~100 apps.
    param([Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][hashtable[]] $App, [bool] $HasGpu)
    foreach ($item in $App) {
        $gpu = $null
        if ($HasGpu) {
            $gpu = 0.0
            foreach ($value in $item.Engines.Values) { if ($value -gt $gpu) { $gpu = $value } }
            $gpu = [math]::Round([math]::Min([double] 100, $gpu), 1)
        }
        $cpu = [math]::Round([math]::Min([double] 100, [math]::Max([double] 0, $item.Cpu)), 1)
        [pscustomobject]@{ Name = $item.Name; Cpu = $cpu; MemoryBytes = $item.Memory; Gpu = $gpu }
    }
}

function Select-TopProcess {
    [CmdletBinding()]
    [OutputType([Array])]
    param([AllowNull()][AllowEmptyCollection()][object[]] $Process = @(), [int] $Top = 5, [ValidateSet('cpu', 'memory', 'gpu')][string] $Sort = 'cpu')
    $property = @{ cpu = 'Cpu'; memory = 'MemoryBytes'; gpu = 'Gpu' }[$Sort]
    @($Process | Where-Object { $null -ne $_ } | Sort-Object -Property @{ Expression = $property; Descending = $true }, Name | Select-Object -First $Top)
}

function Get-ZoneTemperature {
    # HighPrecisionTemperature is in tenths of a kelvin; builds without it have Temperature, in kelvin. 0 means no reading.
    [CmdletBinding()]
    param([AllowNull()] $Zone)
    $tenths = [double] (Get-PropertyValue $Zone 'HighPrecisionTemperature')
    if ($tenths -gt 0) { return [math]::Round($tenths / 10 - 273.15, 1) }
    $kelvin = [double] (Get-PropertyValue $Zone 'Temperature')
    if ($kelvin -gt 0) { return [math]::Round($kelvin - 273.15, 1) }
    $null
}

function Test-ZoneThrottled {
    # A passive limit below 100% means the firmware slows the CPU down to cool it.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()] $Zone)
    $passive = Get-PropertyValue $Zone 'PercentPassiveLimit'
    $reasons = Get-PropertyValue $Zone 'ThrottleReasons'
    ($null -ne $passive -and $passive -lt 100) -or ($null -ne $reasons -and $reasons -ne 0)
}

function Get-ThermalMeasure {
    # Every zone counts, whatever the firmware names it: the hottest one is shown, any one can throttle.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $Zone = @())
    $hottest = $null
    $celsius = $null
    $throttled = $false
    foreach ($item in $Zone) {
        if (Test-ZoneThrottled $item) { $throttled = $true }
        $value = Get-ZoneTemperature $item
        if ($null -ne $value -and ($null -eq $celsius -or $value -gt $celsius)) { $celsius = $value; $hottest = $item }
    }
    if ($null -eq $celsius) { return $null }
    [pscustomobject]@{ Celsius = $celsius; Zone = Get-PropertyValue $hottest 'Name'; Throttled = $throttled }
}

function Get-PowerMeasure {
    # RAPL energy in picowatt-hours, per package and domain. _Total adds up every other instance.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]] $First = @(), [AllowNull()][AllowEmptyCollection()][object[]] $Second = @())
    $before = ConvertTo-InstanceMap $First
    $watts = @{}
    foreach ($meter in $Second) {
        $name = [string] (Get-PropertyValue $meter 'Name')
        if ($name -notmatch '_(PKG|PP0|PP1|DRAM)$') { continue }
        $domain = $Matches[1].ToUpperInvariant()
        $seconds = Get-ElapsedSecond $before[$name] $meter
        $energy = Get-CounterDelta $before[$name] $meter -Name 'Energy'
        if ($seconds -and $null -ne $energy) { $watts[$domain] = [double] $watts[$domain] + $energy * 3600 / 1e12 / $seconds }
    }
    if (-not $watts.ContainsKey('PKG')) { return $null }
    [pscustomobject]@{
        Watts = ConvertTo-Rounded $watts['PKG']
        Cores = ConvertTo-Rounded $watts['PP0']
        Gpu   = ConvertTo-Rounded $watts['PP1']
        Dram  = ConvertTo-Rounded $watts['DRAM']
    }
}

function Get-MemoryMeasure {
    # Free physical memory includes the standby list, so used memory matches Task Manager "In use".
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $System = @())
    $os = if ($System) { $System[0] } else { $null }
    $total = [double] (Get-PropertyValue $os 'TotalVisibleMemorySize')
    if (-not $total) { return $null }
    $used = $total - [double] (Get-PropertyValue $os 'FreePhysicalMemory')
    [pscustomobject]@{ Percent = Limit-Percent (100 * $used / $total); UsedBytes = $used * 1KB; TotalBytes = $total * 1KB }
}

function Get-UptimeSecond {
    [CmdletBinding()]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]] $System = @(), [Parameter(Mandatory)][datetime] $Time)
    $os = if ($System) { $System[0] } else { $null }
    $boot = Get-PropertyValue $os 'LastBootUpTime'
    if (-not $boot) { return $null }
    $seconds = [math]::Floor(($Time - [datetime] $boot).TotalSeconds)
    if ($seconds -lt 0) { return $null }
    $seconds
}

function Get-DiskActivity {
    # The busiest physical disk. _Total adds the idle time of every disk, so it can exceed 100%.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]] $First = @(), [AllowNull()][AllowEmptyCollection()][object[]] $Second = @())
    $before = ConvertTo-InstanceMap $First
    $busiest = $null
    foreach ($disk in $Second) {
        $name = [string] (Get-PropertyValue $disk 'Name')
        if ($name -eq '_Total') { continue }
        $elapsed = Get-CounterDelta $before[$name] $disk -Name 'Timestamp_Sys100NS'
        $idle = Get-CounterDelta $before[$name] $disk -Name 'PercentIdleTime'
        if (-not ($elapsed -gt 0) -or $null -eq $idle) { continue }
        $active = Limit-Percent (100 - 100 * $idle / $elapsed)
        if ($null -eq $busiest -or $active -gt $busiest) { $busiest = $active }
    }
    $busiest
}

function Get-DiskMeasure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]] $First = @(), [AllowNull()][AllowEmptyCollection()][object[]] $Second = @(), [AllowNull()] $Drive)
    $activity = Get-DiskActivity $First $Second
    if ($null -eq $activity -and -not $Drive) { return $null }
    $total = [double] (Get-PropertyValue $Drive 'TotalBytes')
    $free = Get-PropertyValue $Drive 'FreeBytes'
    [pscustomobject]@{
        Percent     = $activity
        Drive       = Get-PropertyValue $Drive 'Name'
        FreeBytes   = $free
        TotalBytes  = if ($total) { $total } else { $null }
        FreePercent = if ($total -and $null -ne $free) { ConvertTo-Rounded (100 * $free / $total) } else { $null }
    }
}

function Get-NetworkMeasure {
    # Every interface added up. A counter reset (adapter reconnected) counts as no traffic.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]] $First = @(), [AllowNull()][AllowEmptyCollection()][object[]] $Second = @())
    $before = ConvertTo-InstanceMap $First
    $rate = @{ Received = 0.0; Sent = 0.0 }
    $found = $false
    foreach ($nic in $Second) {
        $old = $before[[string] (Get-PropertyValue $nic 'Name')]
        $seconds = Get-ElapsedSecond $old $nic
        if (-not $seconds) { continue }
        $found = $true
        $rate.Received += [math]::Max(0, [double] (Get-CounterDelta $old $nic -Name 'BytesReceivedPersec')) / $seconds
        $rate.Sent += [math]::Max(0, [double] (Get-CounterDelta $old $nic -Name 'BytesSentPersec')) / $seconds
    }
    if (-not $found) { return $null }
    [pscustomobject]@{ ReceivedBytesPerSecond = [math]::Round($rate.Received); SentBytesPerSecond = [math]::Round($rate.Sent) }
}

function Get-BatteryMeasure {
    # Capacities add up, so a PC with two batteries shows their combined charge.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]] $Status = @(),
        [AllowNull()][AllowEmptyCollection()][object[]] $Full = @(),
        [AllowNull()][AllowEmptyCollection()][object[]] $Cycles = @(),
        [AllowNull()] $DesignCapacity,
        [AllowNull()] $Level
    )
    if (-not (Test-Instance $Status)) { return $null }
    $remaining = Measure-PropertyValue $Status 'RemainingCapacity'
    $capacity = Measure-PropertyValue $Full 'FullChargedCapacity'
    [pscustomobject]@{
        Percent       = if ($capacity -and $null -ne $remaining) { [math]::Round((Limit-Percent (100 * $remaining / $capacity))) } else { $null }
        PowerOnline   = Test-AnyProperty $Status 'PowerOnline'
        Charging      = Test-AnyProperty $Status 'Charging'
        Cycles        = Measure-PropertyValue $Cycles 'CycleCount' -Statistic Maximum
        Health        = if ($capacity -and $DesignCapacity) { [math]::Round(100 * $capacity / $DesignCapacity) } else { $null }
        LowLevel      = Get-PropertyValue $Level 'Low'
        CriticalLevel = Get-PropertyValue $Level 'Critical'
    }
}

#endregion
#region Verdict

function New-Verdict {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string] $Rule,
        [Parameter(Mandatory, Position = 1)][ValidateSet('none', 'warning', 'critical')][string] $Severity,
        [Parameter(Mandatory, Position = 2)][string] $Message,
        [Parameter(Position = 3)][string] $Detail = ''
    )
    [pscustomobject]@{ Rule = $Rule; Severity = $Severity; Message = $Message; Detail = $Detail }
}

function Get-ThermalVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse)
    if ($Pulse.Thermal -and $Pulse.Thermal.Throttled) { New-Verdict -Rule 'thermal' -Severity 'critical' -Message 'Thermal throttling' }
}

function Get-LimitCause {
    # Windows documents no reason for a performance limit. Running on battery is the one cause known for sure.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Pulse)
    $battery = Get-PropertyValue $Pulse 'Battery'
    if ($battery -and -not $battery.PowerOnline) { return 'on battery' }
    ''
}

function Get-LimitVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse)
    $limit = Get-PropertyValue $Pulse.Cpu 'PerformanceLimit'
    if ($null -ne $limit -and $limit -lt 100) { New-Verdict -Rule 'limit' -Severity 'warning' -Message 'CPU performance limited' -Detail (Get-LimitCause $Pulse) }
}

function Get-CpuVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse, [AllowNull()][AllowEmptyCollection()][object[]] $Process = @())
    $percent = Get-PropertyValue $Pulse.Cpu 'Percent'
    if (-not ($percent -ge 70)) { return }
    $top = @(Select-TopProcess $Process -Top 1 -Sort cpu)
    $detail = if ($top.Count) { 'top: {0} {1}%' -f $top[0].Name, [math]::Round($top[0].Cpu) } else { '' }
    $severity = if ($percent -ge 90) { 'critical' } else { 'warning' }
    New-Verdict -Rule 'cpu' -Severity $severity -Message 'High CPU usage' -Detail $detail
}

function Get-MemoryVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse)
    if ((Get-PropertyValue $Pulse.Memory 'Percent') -ge 90) { New-Verdict -Rule 'memory' -Severity 'critical' -Message 'Low memory' }
}

function Get-DiskVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse)
    $free = Get-PropertyValue $Pulse.Disk 'FreePercent'
    if ($null -ne $free -and $free -lt 10) { New-Verdict -Rule 'disk' -Severity 'critical' -Message "Low disk space on $($Pulse.Disk.Drive)" }
}

function Get-BatteryVerdict {
    # Battery saver starts at 20%; red follows the low battery level set in Windows, when it could be read.
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pulse)
    $battery = $Pulse.Battery
    if (-not $battery -or $battery.PowerOnline -or $null -eq $battery.Percent -or $battery.Percent -gt 20) { return }
    $severity = if ($null -ne $battery.LowLevel -and $battery.Percent -le $battery.LowLevel) { 'critical' } else { 'warning' }
    New-Verdict -Rule 'battery' -Severity $severity -Message 'Low battery'
}

function Get-PulseVerdict {
    # The first rule that fires, in order of priority.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)] $Pulse, [AllowNull()][AllowEmptyCollection()][object[]] $Process = @())
    $verdict = @(
        Get-ThermalVerdict $Pulse
        Get-LimitVerdict $Pulse
        Get-CpuVerdict $Pulse -Process $Process
        Get-MemoryVerdict $Pulse
        Get-DiskVerdict $Pulse
        Get-BatteryVerdict $Pulse
    )
    if ($verdict.Count) { return $verdict[0] }
    New-Verdict -Rule 'none' -Severity 'none' -Message 'Nothing unusual'
}

#endregion
#region Pulse

function ConvertTo-Pulse {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable] $First,
        [Parameter(Mandatory)][hashtable] $Second,
        [hashtable] $Instant = @{},
        [int] $ProcessorCount = [Environment]::ProcessorCount,
        [int] $Top = 5,
        [ValidateSet('cpu', 'memory', 'gpu')][string] $Sort = 'cpu',
        [string] $Computer = $env:COMPUTERNAME,
        [datetime] $Time = (Get-Date),
        [int] $SelfProcess = -1,
        [switch] $HideSelf
    )
    $software = @(Get-SoftwareAdapter $Instant['GpuMemory'])
    $adapters = @(foreach ($adapter in $Instant['GpuMemory']) { if ($null -ne $adapter) { $adapter } })
    $hasGpu = (Test-Instance $Second['GpuEngine']) -or $adapters.Count -gt $software.Count
    $gpuLoad = if ($hasGpu) { Get-GpuEngineLoad $First['GpuEngine'] $Second['GpuEngine'] -Exclude $software } else { $null }
    $processes = @(Get-ProcessMeasure $First['Process'] $Second['Process'] -ProcessorCount $ProcessorCount -GpuLoad $gpuLoad -SelfId $SelfProcess -HideSelf:$HideSelf)
    $pulse = [pscustomobject]@{
        PSTypeName    = 'Syspulse.Pulse'
        SchemaVersion = 1
        Computer      = $Computer
        Time          = $Time.ToString('o')
        UptimeSeconds = Get-UptimeSecond $Instant['System'] -Time $Time
        Verdict       = $null
        Cpu           = Get-CpuMeasure $First['Cpu'] $Second['Cpu']
        Power         = Get-PowerMeasure $First['Energy'] $Second['Energy']
        Gpu           = if ($hasGpu) { Get-GpuMeasure -Load $gpuLoad -Memory $Instant['GpuMemory'] -Software $software } else { $null }
        Memory        = Get-MemoryMeasure $Instant['System']
        Disk          = Get-DiskMeasure $First['Disk'] $Second['Disk'] -Drive $Instant['Drive']
        Network       = Get-NetworkMeasure $First['Network'] $Second['Network']
        Thermal       = Get-ThermalMeasure $Instant['Thermal']
        Battery       = Get-BatteryMeasure -Status $Instant['Battery'] -Full $Instant['BatteryFull'] -Cycles $Instant['BatteryCycles'] -DesignCapacity $Instant['BatteryDesign'] -Level $Instant['BatteryLevel']
        Processes     = @(Select-TopProcess $processes -Top $Top -Sort $Sort)
    }
    $pulse.Verdict = Get-PulseVerdict $pulse -Process $processes
    $pulse
}

#endregion
#region Terminal output

function Get-UiTheme {
    # Colors follow no-color.org. Block, shade and arrow glyphs exist in every console font; check marks
    # only in terminals known to render them (U+2714 and U+2716 fall back to a two-cell color emoji).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [switch] $NoColor,
        [switch] $Quiet,
        [hashtable] $Environment = @{},
        [bool] $Redirected = $false
    )
    $symbols = @{
        Dot = [string] [char] 0x00B7; Full = [string] [char] 0x2588; Empty = [string] [char] 0x2591
        Ellipsis = [string] [char] 0x2026
    }
    if ($Environment['WT_SESSION'] -or $Environment['TERM_PROGRAM'] -or $Environment['ConEmuANSI'] -eq 'ON') {
        $symbols += @{ Applied = [string] [char] 0x2713; Skipped = [string] [char] 0x2022; Failed = [string] [char] 0x2717 }
    } else {
        $symbols += @{ Applied = '+'; Skipped = '-'; Failed = 'x' }
    }
    @{
        Color       = -not ($NoColor -or $Redirected -or $Environment['NO_COLOR'] -or $Environment['TERM'] -eq 'dumb')
        Quiet       = [bool] $Quiet
        Interactive = -not ($Quiet -or $Redirected)
        Started     = $false
        Progress    = 0
        Symbol      = $symbols
    }
}

function Get-TerminalEnvironment {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $snapshot = @{}
    foreach ($name in 'NO_COLOR', 'TERM', 'WT_SESSION', 'TERM_PROGRAM', 'ConEmuANSI') {
        $snapshot[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $snapshot
}

function New-Segment {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string] $Text, [Parameter(Position = 1)][string] $Color = '')
    @{ Text = $Text; Color = $Color }
}

function Get-AnsiCode {
    # Same palette as Write-Host -ForegroundColor.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Color)
    [string] $Script:AnsiCode[$Color]
}

function ConvertTo-TerminalText {
    # One string per frame, so it is written in a single call.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][object[]] $Line = @(), [bool] $Color)
    $escape = [string] [char] 27
    $builder = New-Object Text.StringBuilder
    foreach ($segments in $Line) {
        foreach ($segment in @($segments)) {
            if ($Color -and $segment.Color) { [void] $builder.Append("$escape[$(Get-AnsiCode $segment.Color)m$($segment.Text)$escape[0m") }
            else { [void] $builder.Append($segment.Text) }
        }
        [void] $builder.Append([Environment]::NewLine)
    }
    $builder.ToString()
}

function Write-UiFrame {
    # Write-Host reaches the console through WriteConsoleW: Unicode even where the console code page is OEM.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Unicode console output on Windows PowerShell 5.1.')]
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]] $Line = @())
    if ($Script:Ui.Quiet) { return }
    Write-Host (ConvertTo-TerminalText -Line $Line -Color $Script:Ui.Color) -NoNewline
    $Script:Ui.Started = $true
}

function Write-UiLine {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]] $Text = @(), [AllowEmptyCollection()][string[]] $Color = @())
    $segments = for ($i = 0; $i -lt $Text.Count; $i++) {
        $tint = if ($i -lt $Color.Count) { $Color[$i] } else { '' }
        New-Segment $Text[$i] $tint
    }
    Write-UiFrame -Line @(, @($segments))
}

function Write-UiRaw {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The pipeline carries the exit code.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text, [switch] $NoNewline)
    Write-Host $Text -NoNewline:$NoNewline
}

function Write-UiError {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message, [string] $Hint = '')
    $previous = [Console]::ForegroundColor
    if ($Script:Ui.Color) { [Console]::ForegroundColor = 'Red' }
    try { [Console]::Error.WriteLine("error: $Message") } finally { [Console]::ForegroundColor = $previous }
    if ($Hint) { [Console]::Error.WriteLine("hint: $Hint") }
}

function Show-UiProgress {
    # On stderr and only when a person watches the terminal; Hide-UiProgress erases it in place.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message)
    if (-not $Script:Ui.Interactive -or (Test-ErrorRedirected)) { return }
    [Console]::Error.Write($Message)
    $Script:Ui.Progress = $Message.Length
}

function Test-ErrorRedirected { [Console]::IsErrorRedirected }

function Hide-UiProgress {
    [CmdletBinding()]
    param()
    if (-not $Script:Ui.Progress) { return }
    [Console]::Error.Write("`r" + (' ' * $Script:Ui.Progress) + "`r")
    $Script:Ui.Progress = 0
}

function Format-Duration {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][timespan] $Elapsed)
    $Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + ' s'
}

function Format-Number {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][double] $Value, [string] $Format = '0')
    $Value.ToString($Format, [Globalization.CultureInfo]::InvariantCulture)
}

function Format-Byte {
    # Binary units with the names Windows shows; three significant digits at most.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][double] $Bytes, [Parameter(Position = 1)][string] $Suffix = '')
    $unit = Get-ByteUnit $Bytes
    $value = $Bytes / $unit.Divisor
    $format = if ($unit.Name -eq 'B' -or $value -ge 99.95) { '0' } else { '0.0' }
    '{0} {1}{2}' -f (Format-Number $value $format), $unit.Name, $Suffix
}

function Get-ByteUnit {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory, Position = 0)][double] $Bytes)
    $index = 0
    while ($Bytes -ge 1023.5 -and $index -lt 4) { $Bytes /= 1024; $index++ }
    @{ Divisor = [math]::Pow(1024, $index); Name = @('B', 'KB', 'MB', 'GB', 'TB')[$index] }
}

function Format-BitRate {
    # Network speed in bits per second, decimal units, as Task Manager shows it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][double] $BytesPerSecond)
    $bits = $BytesPerSecond * 8
    $index = 0
    while ($bits -ge 999.5 -and $index -lt 3) { $bits /= 1000; $index++ }
    $format = if ($index -eq 0 -or $bits -ge 99.95) { '0' } else { '0.0' }
    '{0} {1}' -f (Format-Number $bits $format), @('bps', 'Kbps', 'Mbps', 'Gbps')[$index]
}

function Format-Percent {
    # One decimal below 10, where it still tells something.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][double] $Value)
    $format = if ($Value -gt 0 -and $Value -lt 9.95) { '0.0' } else { '0' }
    (Format-Number $Value $format) + '%'
}

function Format-Uptime {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][double] $Seconds)
    $span = [timespan]::FromSeconds($Seconds)
    if ($span.TotalDays -ge 1) { return '{0} d {1} h' -f [math]::Floor($span.TotalDays), $span.Hours }
    if ($span.TotalHours -ge 1) { return '{0} h {1} min' -f $span.Hours, $span.Minutes }
    '{0} min' -f $span.Minutes
}

function Limit-Text {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyString()][string] $Text, [Parameter(Mandatory, Position = 1)][int] $Width)
    if ($Text.Length -le $Width) { return $Text }
    $Text.Substring(0, $Width - 1) + $Script:Ui.Symbol.Ellipsis
}

function Limit-LineWidth {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyCollection()][object[]] $Line = @(), [Parameter(Mandatory)][int] $Width)
    $left = $Width
    foreach ($segment in $Line) {
        if ($left -le 0) { return }
        if ($segment.Text.Length -le $left) { $segment; $left -= $segment.Text.Length; continue }
        New-Segment $segment.Text.Substring(0, $left) $segment.Color
        $left = 0
    }
}

function ConvertTo-ScreenText {
    # A whole frame drawn over the previous one: each line clears its end, the screen is cleared below the last.
    # Synchronized output (mode 2026) lets the terminal show the frame at once; terminals without it ignore the mode.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][object[]] $Line = @(), [Parameter(Mandatory)][int] $Width, [Parameter(Mandatory)][int] $Height, [bool] $Color)
    $escape = [string] [char] 27
    $rows = New-Object Collections.Generic.List[object]
    # A window too short for the frame keeps its last line, which says how to quit.
    if ($Line.Count -gt $Height -and $Height -gt 1) { $Line = @($Line[0..($Height - 2)]) + , $Line[-1] }
    foreach ($item in $Line) {
        if ($rows.Count -ge $Height) { break }
        # One column spare: a character in the last column makes some terminals wrap early.
        $rows.Add(@(Limit-LineWidth $item -Width ($Width - 1)))
    }
    $text = (ConvertTo-TerminalText -Line $rows.ToArray() -Color $Color).Replace([Environment]::NewLine, "$escape[K" + [Environment]::NewLine)
    # No line break after the last row, so that a full screen does not scroll.
    $text = $text.Substring(0, [math]::Max(0, $text.Length - [Environment]::NewLine.Length))
    "$escape[?2026h$escape[H$text$escape[J$escape[?2026l"
}

function Get-UiWindowSize {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    try { @{ Width = [math]::Max(20, [Console]::WindowWidth); Height = [math]::Max(5, [Console]::WindowHeight) } }
    catch { @{ Width = 80; Height = 24 } }
}

function Enter-UiScreen {
    # Alternate screen with the cursor hidden, like less or htop: the shell history is left untouched.
    [CmdletBinding()]
    param()
    $escape = [string] [char] 27
    Write-UiRaw "$escape[?1049h$escape[?25l" -NoNewline
}

function Exit-UiScreen {
    [CmdletBinding()]
    param()
    $escape = [string] [char] 27
    Write-UiRaw "$escape[?25h$escape[?1049l" -NoNewline
}

function Set-UiControlC {
    # Ctrl+C read as a key ends the watch loop normally, so the terminal is always restored.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Console mode of this process only.')]
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][bool] $AsInput)
    $previous = [Console]::TreatControlCAsInput
    [Console]::TreatControlCAsInput = $AsInput
    $previous
}

function Read-UiKey {
    [CmdletBinding()]
    [OutputType([ConsoleKeyInfo])]
    param()
    while ([Console]::KeyAvailable) { [Console]::ReadKey($true) }
}

function Test-UiQuitKey {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][object[]] $Key = @())
    foreach ($item in $Key) {
        if ($item.Key -eq 'Q' -or $item.Key -eq 'Escape') { return $true }
        if ($item.Key -eq 'C' -and ($item.Modifiers -band [ConsoleModifiers]::Control)) { return $true }
    }
    $false
}

function Test-UiWatchable {
    # The watch loop reads keys, so it needs a console on both sides.
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    $Script:Ui.Interactive -and -not [Console]::IsInputRedirected
}

#endregion
#region Views

function Get-IntensityColor {
    # Task Manager heat map in 16 colors, at the Glances 50/70/90 steps.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] $Percent)
    if ($null -eq $Percent -or $Percent -lt 50) { return '' }
    if ($Percent -lt 70) { return 'Yellow' }
    if ($Percent -lt 90) { return 'DarkYellow' }
    'Red'
}

function Get-LevelColor {
    # Health scale: Yellow from the warning level, Red from the critical level. -Below where a low value is bad.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Position = 0)][AllowNull()] $Value, [Parameter(Mandatory)][double] $Warning, [Parameter(Mandatory)][double] $Critical, [switch] $Below)
    if ($null -eq $Value) { return '' }
    if ($Below) { $level = @(($Value -lt $Critical), ($Value -lt $Warning)) }
    else { $level = @(($Value -ge $Critical), ($Value -ge $Warning)) }
    if ($level[0]) { return 'Red' }
    if ($level[1]) { return 'Yellow' }
    ''
}

function Get-SeverityColor {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Position = 0)][AllowNull()][AllowEmptyString()][string] $Severity)
    @{ critical = 'Red'; warning = 'Yellow' }[$Severity] + ''
}

function Get-ChargeColor {
    # Same rule as the battery verdict.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)] $Battery)
    Get-SeverityColor (Get-PropertyValue (Get-BatteryVerdict ([pscustomobject]@{ Battery = $Battery })) 'Severity')
}

function Get-VerdictColor {
    # The color of the measure behind the verdict.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Pulse)
    $verdict = $Pulse.Verdict
    if ($verdict.Rule -eq 'none') { return 'DarkGray' }
    if ($verdict.Rule -eq 'cpu') { return Get-IntensityColor $Pulse.Cpu.Percent }
    Get-SeverityColor $verdict.Severity
}

function Format-Bar {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)][double] $Percent, [Parameter(Mandatory)][int] $Width, [string] $Color = '')
    $filled = [int] [math]::Round($Percent * $Width / 100)
    (New-Segment ($Script:Ui.Symbol.Full * $filled) $Color), (New-Segment ($Script:Ui.Symbol.Empty * ($Width - $filled)) 'DarkGray')
}

function Join-Detail {
    # The parts of a detail, middle dot between them. Missing parts are $null.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][object[]] $Part = @())
    $first = $true
    foreach ($segment in $Part) {
        if ($null -eq $segment) { continue }
        if (-not $first) { New-Segment " $($Script:Ui.Symbol.Dot) " 'DarkGray' }
        $segment
        $first = $false
    }
}

function Format-TextLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param(
        [Parameter(Mandatory, Position = 0)][string] $Label,
        [AllowEmptyCollection()][object[]] $Value = @(),
        [AllowEmptyCollection()][object[]] $Detail = @()
    )
    $line = @(New-Segment ('  ' + $Label.PadRight(9)) 'DarkGray') + $Value
    if ($Value.Count -and $Detail.Count) { $line += New-Segment '   ' }
    , ($line + $Detail)
}

function Format-MeterLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param(
        [Parameter(Mandatory, Position = 0)][string] $Label,
        [Parameter(Mandatory, Position = 1)][double] $Percent,
        [string] $Color = '',
        [string] $Suffix = '',
        [AllowEmptyCollection()][object[]] $Detail = @()
    )
    $value = @(Format-Bar -Percent $Percent -Width $Script:Config.BarWidth -Color $Color) + @(New-Segment (' {0,3}%' -f (Format-Number $Percent)) $Color)
    if ($Suffix) { $value += New-Segment $Suffix }
    Format-TextLine $Label -Value $value -Detail $Detail
}

function Format-CpuDetail {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)] $Cpu)
    # Any speed above the base speed is boost (Intel Turbo Boost, AMD Precision Boost).
    if (-not $Cpu.FrequencyMHz) { return }
    $boost = if ($Cpu.BaseMHz -and $Cpu.FrequencyMHz -gt $Cpu.BaseMHz) { ' boost' } else { '' }
    New-Segment ('{0} GHz{1}' -f (Format-Number ($Cpu.FrequencyMHz / 1000) '0.00'), $boost)
    if ($Cpu.BaseMHz) { New-Segment (' (base speed {0} GHz)' -f (Format-Number ($Cpu.BaseMHz / 1000) '0.00')) 'DarkGray' }
}

function Format-CpuLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Cpu)
    if (-not $Cpu) { return }
    Format-MeterLine 'CPU' $Cpu.Percent -Color (Get-IntensityColor $Cpu.Percent) -Detail @(Format-CpuDetail $Cpu)
}

function Format-PowerLine {
    # RAPL domains: the package is the whole processor, PP0 its cores and PP1 its built-in graphics.
    # DRAM is the memory, outside the package.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Power)
    if (-not $Power) { return }
    $domains = [ordered]@{ Cores = 'cores'; Gpu = 'built-in graphics' }
    $parts = @(foreach ($name in $domains.Keys) { if ($null -ne $Power.$name) { '{0} {1} W' -f $domains[$name], (Format-Number $Power.$name '0.0') } })
    $value = @(New-Segment ('CPU {0} W' -f (Format-Number $Power.Watts '0.0')))
    if ($parts.Count) { $value += New-Segment (' ({0})' -f ($parts -join ', ')) 'DarkGray' }
    $memory = @(if ($null -ne $Power.Dram) { New-Segment ('RAM {0} W' -f (Format-Number $Power.Dram '0.0')) })
    Format-TextLine 'Power' -Value $value -Detail $memory
}

function Format-GpuLine {
    # Dedicated memory on a discrete GPU, shared memory on an integrated one.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Gpu)
    if (-not $Gpu) { return }
    $memory = @(
        if ($Gpu.DedicatedBytes -gt 0) { New-Segment ((Format-Byte $Gpu.DedicatedBytes) + ' dedicated GPU memory') }
        elseif ($null -ne $Gpu.SharedBytes) { New-Segment ((Format-Byte $Gpu.SharedBytes) + ' shared GPU memory') }
    )
    Format-MeterLine 'GPU' $Gpu.Percent -Color (Get-IntensityColor $Gpu.Percent) -Detail $memory
}

function Format-MemoryLine {
    # Below 10% available memory, Windows starts to page heavily.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Memory)
    if (-not $Memory) { return }
    $unit = Get-ByteUnit $Memory.TotalBytes
    $text = '{0}/{1} {2}' -f (Format-Number ($Memory.UsedBytes / $unit.Divisor) '0.0'), (Format-Number ($Memory.TotalBytes / $unit.Divisor) '0.0'), $unit.Name
    Format-MeterLine 'Memory' $Memory.Percent -Color (Get-LevelColor $Memory.Percent -Warning 75 -Critical 90) -Detail @(New-Segment $text)
}

function Format-DiskLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Disk)
    if (-not $Disk) { return }
    $space = @(
        if ($null -ne $Disk.FreeBytes) {
            $total = if ($Disk.TotalBytes) { ' of ' + (Format-Byte $Disk.TotalBytes) } else { '' }
            New-Segment ('{0} {1} free{2}' -f $Disk.Drive, (Format-Byte $Disk.FreeBytes), $total) (Get-LevelColor $Disk.FreePercent -Warning 30 -Critical 10 -Below)
        }
    )
    if ($null -eq $Disk.Percent) { return Format-TextLine 'Disk' -Value $space }
    Format-MeterLine 'Disk' $Disk.Percent -Suffix ' active time' -Color (Get-IntensityColor $Disk.Percent) -Detail $space
}

function Format-NetworkLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Network)
    if (-not $Network) { return }
    $text = 'send {0} {1} receive {2}' -f (Format-BitRate $Network.SentBytesPerSecond), $Script:Ui.Symbol.Dot, (Format-BitRate $Network.ReceivedBytesPerSecond)
    Format-TextLine 'Network' -Value @(New-Segment $text)
}

function Format-ThermalLine {
    # Colored by what the firmware does about the heat, not by a temperature threshold.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Thermal, [AllowNull()] $Cpu, [string] $Cause = '')
    if (-not $Thermal) { return }
    $limit = Get-PropertyValue $Cpu 'PerformanceLimit'
    $because = if ($Cause) { " ($Cause)" } else { '' }
    $state, $color = if ($Thermal.Throttled) { 'thermal throttling', 'Red' }
    elseif ($null -ne $limit -and $limit -lt 100) { "performance limited to $limit%$because", 'Yellow' }
    else { 'no throttling', '' }
    Format-TextLine 'Thermal' -Value @(New-Segment ('{0} {1}C' -f (Format-Number $Thermal.Celsius), [char] 0x00B0) $color) -Detail @(New-Segment $state $color)
}

function Format-BatteryLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowNull()] $Battery)
    if (-not $Battery) { return }
    $charge = @(if ($null -ne $Battery.Percent) { New-Segment "$($Battery.Percent)%" (Get-ChargeColor $Battery) })
    $state = if ($Battery.Charging) { New-Segment 'charging' 'Green' } elseif ($Battery.PowerOnline) { New-Segment 'plugged in' } else { New-Segment 'on battery' }
    $cycles = if ($null -ne $Battery.Cycles) { New-Segment ('{0} cycle{1}' -f $Battery.Cycles, ('s', '')[[int] ($Battery.Cycles -eq 1)]) } else { $null }
    $health = if ($null -ne $Battery.Health) { New-Segment "health $($Battery.Health)%" (Get-LevelColor $Battery.Health -Warning 80 -Critical 50 -Below) } else { $null }
    $detail = @(Join-Detail @($state, $cycles, $health))
    if (-not $charge.Count) { return Format-TextLine 'Battery' -Value $detail }
    Format-TextLine 'Battery' -Value $charge -Detail $detail
}

function Format-VerdictLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory, Position = 0)] $Pulse)
    $verdict = $Pulse.Verdict
    $text = if ($verdict.Detail) { "$($verdict.Message) ($($verdict.Detail))" } else { $verdict.Message }
    , @(New-Segment "  $text" (Get-VerdictColor $Pulse))
}

function Format-ProcessTable {
    # Columns end at fixed positions; the GPU column only where Windows has GPU counters.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][object[]] $Process = @(), [bool] $HasGpu)
    if (-not $Process.Count) { return }
    $header = '  Top processes'.PadRight(20) + 'CPU'.PadLeft(6) + 'Memory'.PadLeft(10)
    if ($HasGpu) { $header += 'GPU'.PadLeft(8) }
    , @(New-Segment $header 'DarkGray')
    foreach ($item in $Process) {
        $line = @(
            New-Segment ('    ' + (Limit-Text $item.Name 16).PadRight(16))
            New-Segment (Format-Percent $item.Cpu).PadLeft(6) (Get-IntensityColor $item.Cpu)
            New-Segment (Format-Byte $item.MemoryBytes).PadLeft(10)
        )
        if ($HasGpu) { $line += New-Segment (Format-Percent $item.Gpu).PadLeft(8) (Get-IntensityColor $item.Gpu) }
        , $line
    }
}

function Format-Header {
    [CmdletBinding()]
    [OutputType([Array])]
    param([AllowEmptyCollection()][string[]] $Subtitle = @())
    $line = @((New-Segment 'syspulse' 'Cyan'), (New-Segment " $($Script:Config.Version)" 'DarkGray'))
    foreach ($part in $Subtitle) { $line += New-Segment " $($Script:Ui.Symbol.Dot) $part" 'DarkGray' }
    , $line
}

function Format-PulseView {
    # Each measure this PC does not provide leaves its line out.
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)] $Pulse, [Parameter(Mandatory)][string] $Footer, [hashtable] $Notice = $null)
    $subtitle = @($Pulse.Computer)
    if ($null -ne $Pulse.UptimeSeconds) { $subtitle += 'up ' + (Format-Uptime $Pulse.UptimeSeconds) }
    Format-Header $subtitle
    , @()
    Format-VerdictLine $Pulse
    , @()
    # Load first, in the order of Task Manager, then energy and heat.
    Format-CpuLine $Pulse.Cpu
    Format-MemoryLine $Pulse.Memory
    Format-DiskLine $Pulse.Disk
    Format-NetworkLine $Pulse.Network
    Format-GpuLine $Pulse.Gpu
    $load = Test-Instance @($Pulse.Cpu, $Pulse.Memory, $Pulse.Disk, $Pulse.Network, $Pulse.Gpu)
    $energy = Test-Instance @($Pulse.Power, $Pulse.Thermal, $Pulse.Battery)
    if ($load -and $energy) { , @() }
    Format-PowerLine $Pulse.Power
    Format-ThermalLine $Pulse.Thermal -Cpu $Pulse.Cpu -Cause (Get-LimitCause $Pulse)
    Format-BatteryLine $Pulse.Battery
    if ($Pulse.Processes.Count) {
        , @()
        Format-ProcessTable $Pulse.Processes -HasGpu ($null -ne $Pulse.Gpu)
    }
    , @()
    if ($Notice) { , @($Notice) }
    , @(New-Segment $Footer 'DarkGray')
}

#endregion
#region Command-line parsing

function Get-CliCommand {
    # Number of arguments each command accepts.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{ show = 0; config = 2; update = 0; install = 0; uninstall = 0; version = 0; help = 1 }
}

function Get-CliFlagTable {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        'help' = 'Switch:Help'; 'h' = 'Switch:Help'; '?' = 'Switch:Help'; 'version' = 'Switch:Version'
        'watch' = 'Switch:Watch'; 'w' = 'Switch:Watch'; 'json' = 'Switch:Json'; 'no-color' = 'Switch:NoColor'
        'purge' = 'Switch:Purge'; 'quiet' = 'Switch:Quiet'; 'q' = 'Switch:Quiet'
        'interval' = 'Value:Interval'; 'i' = 'Value:Interval'; 'top' = 'Value:Top'; 'n' = 'Value:Top'; 'sort' = 'Value:Sort'; 's' = 'Value:Sort'
    }
}

function New-CliRequest {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    [pscustomobject]@{
        Command = ''; Arguments = @(); Interval = $null; Top = $null; Sort = $null
        Help = $false; Version = $false; Watch = $false; Json = $false; NoColor = $false; Purge = $false; Quiet = $false
        Error = ''
    }
}

function Get-CliSuggestion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Word, [Parameter(Mandatory)][string[]] $Candidate)
    if ($Word.Length -lt 2) { return '' }
    $match = @($Candidate | Where-Object { $_.TrimStart('-').StartsWith($Word.Substring(0, 2), [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
    if ($match.Count -eq 0) { return '' }
    " (did you mean '$($match[0])'?)"
}

function Read-CliWord {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)][AllowEmptyString()][string] $Word)
    if ($Request.Command) { $Request.Arguments += $Word; return }
    $commands = @((Get-CliCommand).Keys | Where-Object { $_ -ne 'show' })
    $name = $Word.ToLowerInvariant()
    if ($commands -contains $name) { $Request.Command = $name; return }
    $Request.Error = "unknown command '$Word'" + (Get-CliSuggestion -Word $Word -Candidate $commands)
}

function Read-CliFlag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Request,
        [Parameter(Mandatory)][string] $Token,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.Queue[string]] $Queue
    )
    $name, $value = ($Token -replace '^(--?|/)', '').ToLowerInvariant() -split '=', 2
    $table = Get-CliFlagTable
    $spec = $table[$name]
    if (-not $spec) { $Request.Error = "unknown option '$Token'" + (Get-CliSuggestion -Word $name -Candidate @($table.Keys | Where-Object { $_.Length -gt 1 } | ForEach-Object { "--$_" })); return }
    $kind, $target = $spec -split ':', 2
    if ($kind -eq 'Switch') { $Request.$target = $true; return }
    if ($null -eq $value) {
        if ($Queue.Count -eq 0) { $Request.Error = "option '$Token' needs a value"; return }
        $value = $Queue.Dequeue()
    }
    $Request.$target = $value
}

function Test-CliNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $Text, [double] $Minimum, [double] $Maximum, [switch] $Integer)
    $number = 0.0
    $style = if ($Integer) { [Globalization.NumberStyles]::Integer } else { [Globalization.NumberStyles]::Float }
    if (-not [double]::TryParse($Text, $style, [Globalization.CultureInfo]::InvariantCulture, [ref] $number)) { return $false }
    $number -ge $Minimum -and $number -le $Maximum
}

function Test-CliRequest {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Request)
    $spec = Get-SettingSpec
    foreach ($name in 'Interval', 'Top', 'Sort') {
        $text = $Request.$name
        if ($null -ne $text -and $null -eq (ConvertTo-SettingValue $spec[$name] $text)) { return Get-SettingError $spec[$name] $text }
    }
    if ($Request.Watch -and $Request.Json) { return '--watch and --json cannot be used together' }
    if ($Request.Watch -and $Request.Quiet) { return '--watch and --quiet cannot be used together' }
    if ($Request.Purge -and $Request.Command -ne 'uninstall') { return '--purge can only be used with uninstall' }
    $accepted = (Get-CliCommand)[$Request.Command]
    if ($Request.Arguments.Count -gt $accepted) { return "unexpected argument '$($Request.Arguments[$accepted])'" }
    ''
}

function ConvertFrom-CliArgument {
    # Parsing continues after the first error so that --help anywhere still wins.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Position = 0)][AllowEmptyCollection()][string[]] $Arguments = @())
    $request = New-CliRequest
    $queue = New-Object 'Collections.Generic.Queue[string]'
    foreach ($argument in $Arguments) { $queue.Enqueue($argument) }
    $firstError = ''
    while ($queue.Count -gt 0) {
        $token = $queue.Dequeue()
        if ($token -match '^(--?|/)[^-/]') { Read-CliFlag -Request $request -Token $token -Queue $queue } else { Read-CliWord -Request $request -Word $token }
        if ($request.Error -and -not $firstError) { $firstError = $request.Error }
    }
    $request.Error = $firstError
    if (-not $request.Command) { $request.Command = 'show' }
    if ($request.Help -or $request.Version) {
        $request.Command = if ($request.Help) { 'help' } else { 'version' }
        $request.Arguments = @()
        $request.Error = ''
    }
    if (-not $request.Error) { $request.Error = Test-CliRequest $request }
    $request
}

function Get-CliHelpText {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    @'
CPU, GPU, memory, heat and the busiest processes at a glance.

Usage
  syspulse [command] [options]

Commands
  (none)                    Show a snapshot
  config [name] [value]     Show the settings, or change one
  update                    Install the latest release now
  install                   Install for the current user
  uninstall                 Remove the command (settings are kept)
  version                   Show version information
  help                      Show this help

Options
  -w, --watch               Refresh until you press q, Esc or Ctrl+C
  -i, --interval <s>        Seconds between refreshes (default: 2)
  -n, --top <n>             Processes to list (default: 5, 0 hides them)
  -s, --sort <column>       Sort processes by cpu (default), memory or gpu
      --json                Machine-readable output
      --no-color            Disable colors (NO_COLOR is honored too)
      --purge               With uninstall: also delete settings and state
  -q, --quiet               Show only errors and requested data
  -h, --help                Show this help

Examples
  syspulse --watch
  syspulse -s memory -n 10
  syspulse --json | ConvertFrom-Json
  syspulse config Top 10

Reading the output
  CPU                       Utilization and current speed. A speed above the
                            base speed means that the CPU is boosting.
  Memory                    Memory in use, as in Task Manager.
  Disk                      Active time of the busiest disk, and free space
                            on the system drive.
  Network                   Data sent and received per second, all network
                            adapters together.
  GPU                       Utilization of the busiest GPU engine, and the
                            GPU memory in use.
  Power                     Power drawn by the processor, which all ends up
                            as heat. Cores and built-in graphics are part of
                            it; memory (RAM) is measured separately.
  Thermal                   Hottest temperature sensor, and whether the CPU
                            is slowed down to cool it.
  Battery                   Charge, charge cycles, and health: full charge
                            capacity compared with when new.

Exit codes
  0 success, 1 failure, 2 usage error
'@ -split "`r?`n"
}

#endregion
#region Installation

function Get-PackageItem {
    # Runtime files only: tests and build scripts stay in the repository.
    [CmdletBinding()]
    [OutputType([string], [Array])]
    param()
    'syspulse.psd1', 'syspulse.psm1', 'syspulse.ps1', 'bin', 'guide.html', 'README.md', 'CHANGELOG.md', 'LICENSE'
}

function New-InstallStep {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory, Position = 0)][string] $Message, [ValidateSet('Applied', 'Skipped')][string] $Outcome = 'Applied')
    [pscustomobject]@{ Outcome = $Outcome; Message = $Message }
}

function Test-SamePath {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $Path, [AllowEmptyString()][string] $Other)
    $Path.TrimEnd('\') -eq $Other.TrimEnd('\')
}

function Copy-SyspulsePackage {
    # Copied to .staging first, then moved in place: a failed copy leaves the installed version intact.
    # Items are replaced, not merged, so that files dropped in a newer version do not linger.
    # Unblock-File removes the Mark of the Web from files extracted from a downloaded ZIP.
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string] $Source, [Parameter(Mandatory)][string] $Destination)
    if (Test-SamePath ([IO.Path]::GetFullPath($Source)) ([IO.Path]::GetFullPath($Destination))) { return New-InstallStep "Files already in $Destination" -Outcome Skipped }
    if (-not $PSCmdlet.ShouldProcess($Destination, "Copy syspulse $($Script:Config.Version)")) { return }
    $staging = Join-Path $Destination '.staging'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -Confirm:$false }
    $null = New-Item -ItemType Directory -Path $staging -Force
    $names = @(Get-PackageItem | Where-Object { Test-Path -LiteralPath (Join-Path $Source $_) })
    foreach ($name in $names) { Copy-Item -LiteralPath (Join-Path $Source $name) -Destination (Join-Path $staging $name) -Recurse -Force -Confirm:$false }
    Get-ChildItem -LiteralPath $staging -Recurse -File | Unblock-File -Confirm:$false
    foreach ($name in $names) {
        $target = Join-Path $Destination $name
        if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force -Confirm:$false }
        Move-Item -LiteralPath (Join-Path $staging $name) -Destination $target -Confirm:$false
    }
    Remove-Item -LiteralPath $staging -Recurse -Force -Confirm:$false
    New-InstallStep "Files copied to $Destination"
}

function Get-UserPathValue {
    # Read unexpanded, so that %VARIABLES% survive the write-back.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $key = Get-Item -LiteralPath $Script:EnvironmentKey -ErrorAction SilentlyContinue
    if ($null -eq $key) { return '' }
    [string] $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
}

function Set-UserPathValue {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)
    if (-not $PSCmdlet.ShouldProcess('HKCU\Environment\Path', 'Update the user PATH')) { return }
    if (-not (Test-Path -LiteralPath $Script:EnvironmentKey)) { $null = New-Item -Path $Script:EnvironmentKey -Force }
    $null = New-ItemProperty -LiteralPath $Script:EnvironmentKey -Name 'Path' -Value $Value -PropertyType ExpandString -Force -Confirm:$false
    Send-EnvironmentChange
}

function Send-EnvironmentChange {
    # WM_SETTINGCHANGE "Environment" to HWND_BROADCAST, SMTO_ABORTIFHUNG, 5 s: new terminals see the new PATH.
    [CmdletBinding()]
    param()
    if (-not ('Syspulse.Native' -as [type])) {
        Add-Type -Namespace Syspulse -Name Native -MemberDefinition @"
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
"@
    }
    $result = [UIntPtr]::Zero
    $null = [Syspulse.Native]::SendMessageTimeout([IntPtr] 0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref] $result)
}

function Get-NormalizedPathEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Entry)
    [Environment]::ExpandEnvironmentVariables($Entry.Trim()).TrimEnd('\')
}

function Test-PathEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    $wanted = Get-NormalizedPathEntry $Entry
    @($PathValue -split ';' | Where-Object { (Get-NormalizedPathEntry $_) -eq $wanted }).Count -gt 0
}

function Get-PathWithEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    if (Test-PathEntry $PathValue $Entry) { return $PathValue }
    (@($PathValue -split ';' | Where-Object { $_ }) + $Entry) -join ';'
}

function Get-PathWithoutEntry {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $PathValue, [Parameter(Mandatory)][string] $Entry)
    $wanted = Get-NormalizedPathEntry $Entry
    @($PathValue -split ';' | Where-Object { $_ -and (Get-NormalizedPathEntry $_) -ne $wanted }) -join ';'
}

function Get-BinPathEntry {
    # Saved as %LOCALAPPDATA%\..., so that the entry survives a profile rename.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $BinDir, [AllowEmptyString()][string] $LocalAppData = $env:LOCALAPPDATA)
    $prefix = $LocalAppData.TrimEnd('\') + '\'
    if ($LocalAppData -and $BinDir.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return '%LOCALAPPDATA%\' + $BinDir.Substring($prefix.Length) }
    $BinDir
}

function Add-SyspulseToPath {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $current = Get-UserPathValue
    $updated = Get-PathWithEntry $current (Get-BinPathEntry $Script:Config.BinDir)
    if ($updated -eq $current) { return New-InstallStep "Command 'syspulse' already on your PATH" -Outcome Skipped }
    Set-UserPathValue -Value $updated -Confirm:$false
    New-InstallStep "Command 'syspulse' added to your PATH"
}

function Remove-SyspulseFromPath {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param()
    $current = Get-UserPathValue
    $updated = Get-PathWithoutEntry $current $Script:Config.BinDir
    if ($updated -eq $current) { return New-InstallStep "Command 'syspulse' was not on your PATH" -Outcome Skipped }
    if (-not $PSCmdlet.ShouldProcess('HKCU\Environment\Path', 'Remove syspulse')) { return }
    Set-UserPathValue -Value $updated -Confirm:$false
    New-InstallStep "Command 'syspulse' removed from your PATH"
}

function Get-DeferredRemoval {
    # 'syspulse uninstall' runs from the files it deletes, and cmd.exe still reads bin\syspulse.cmd
    # after PowerShell exits, so the deletion waits a few seconds.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string[]] $Path)
    $commands = foreach ($item in $Path) {
        if (Test-Path -LiteralPath $item -PathType Container) { 'rd /s /q "{0}"' -f $item } else { 'del /f /q "{0}"' -f $item }
    }
    '/d /v:off /c ping -n 4 127.0.0.1 >nul & ' + ($commands -join ' & ')
}

function Start-DeferredRemoval {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string[]] $Path)
    if (-not $PSCmdlet.ShouldProcess(($Path -join ', '), 'Delete once syspulse exits')) { return }
    Start-Process -FilePath $env:ComSpec -ArgumentList (Get-DeferredRemoval $Path) -WindowStyle Hidden
}

function Invoke-WithUpdateLock {
    # Install, uninstall and update take the lock of the background update, so that an update cannot
    # bring back what an uninstall removed, nor mix the files of two versions. The installer that an
    # update starts runs under the lock its parent holds: the parent tells it through the environment.
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock] $ScriptBlock)
    if ($env:SYSPULSE_UPDATE_LOCK -eq '1') { return & $ScriptBlock }
    # Invoke-WithMutex has its own $ScriptBlock: the block below must not use that name.
    $work = $ScriptBlock
    $run = @{ Done = $false }
    $output = Invoke-WithMutex -Name $Script:Config.MutexName -ScriptBlock { $run.Done = $true; & $work }
    if ($run.Done) { return $output }
    throw 'An update is running in the background. Try again in a minute.'
}

function Install-Syspulse {
    # Also the upgrade: the installer of a new version runs 'install' from its extracted files.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    Invoke-WithUpdateLock {
        $null = New-Item -ItemType Directory -Path $Script:Config.AppDir -Force
        Copy-SyspulsePackage -Source $Script:ModuleRoot -Destination $Script:Config.AppDir -Confirm:$false
        Add-SyspulseToPath
    }
}

function Uninstall-Syspulse {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Purge', Justification = 'Used in the locked block.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch] $Purge)
    Invoke-WithUpdateLock { Remove-SyspulseInstall -Purge:$Purge }
}

function Remove-SyspulseInstall {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param([switch] $Purge)
    if (-not $PSCmdlet.ShouldProcess($Script:Config.AppDir, 'Uninstall syspulse')) { return }
    Remove-SyspulseFromPath -Confirm:$false
    $appDir = $Script:Config.AppDir
    if ($Purge) {
        if (-not (Test-Path -LiteralPath $appDir)) { return }
        Start-DeferredRemoval -Path $appDir -Confirm:$false
        return New-InstallStep "Folder $appDir deleted in a few seconds, settings included"
    }
    $files = @(Get-PackageItem | ForEach-Object { Join-Path $appDir $_ } | Where-Object { Test-Path -LiteralPath $_ })
    if ($files.Count) {
        Start-DeferredRemoval -Path $files -Confirm:$false
        New-InstallStep 'Program files deleted in a few seconds'
    }
    if ((Test-Path -LiteralPath $Script:Config.SettingsFile) -or (Test-Path -LiteralPath $Script:Config.StateFile)) {
        New-InstallStep "Settings kept in $appDir" -Outcome Skipped
    }
}

function Format-StepLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)] $Step)
    $color = if ($Step.Outcome -eq 'Applied') { 'Green' } else { 'DarkGray' }
    , @((New-Segment '  '), (New-Segment $Script:Ui.Symbol[$Step.Outcome] $color), (New-Segment " $($Step.Message)"))
}

function Format-StepView {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)][string] $Title, [AllowEmptyCollection()][object[]] $Step = @(), [string] $Footer = '')
    Format-Header $Title
    , @()
    foreach ($item in $Step) { Format-StepLine $item }
    if ($Footer) {
        , @()
        , @(New-Segment $Footer 'Cyan')
    }
}

#endregion
#region Update

function Get-SecureProtocol {
    # Windows PowerShell may still default to TLS 1.0, which GitHub refuses. TLS 1.2 is added to what is set,
    # never in place of it; SystemDefault lets Windows choose. $null: nothing to change.
    [CmdletBinding()]
    [OutputType([Net.SecurityProtocolType])]
    param([Parameter(Mandatory)][Net.SecurityProtocolType] $Current, [Parameter(Mandatory)][int] $Major)
    $tls12 = [Net.SecurityProtocolType]::Tls12
    if ($Major -ge 6 -or [int] $Current -eq 0 -or ($Current -band $tls12) -eq $tls12) { return $null }
    $Current -bor $tls12
}

function Set-SecureTransport {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Process-local setting.')]
    [CmdletBinding()]
    param()
    $protocol = Get-SecureProtocol -Current ([Net.ServicePointManager]::SecurityProtocol) -Major $PSVersionTable.PSVersion.Major
    if ($null -ne $protocol) { [Net.ServicePointManager]::SecurityProtocol = $protocol }
}

function Test-AllowedUri {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string] $Uri, [string[]] $AllowedHost = $Script:Config.UpdateHosts)
    $parsed = $null
    if (-not [uri]::TryCreate($Uri, [UriKind]::Absolute, [ref] $parsed)) { return $false }
    if ($parsed.Scheme -ne 'https') { return $false }
    $name = $parsed.Host
    @($AllowedHost | Where-Object { $name -eq $_ -or ($_.StartsWith('.') -and $name.EndsWith($_, [StringComparison]::OrdinalIgnoreCase)) }).Count -gt 0
}

function Resolve-RedirectTarget {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int] $StatusCode, [AllowEmptyString()][string] $Location, [Parameter(Mandatory)][string] $BaseUri)
    if ($StatusCode -notin 301, 302, 303, 307, 308) { return $null }
    if (-not $Location) { throw "Redirect ($StatusCode) without a Location header." }
    (New-Object Uri ([uri] $BaseUri), $Location).AbsoluteUri
}

function Read-CappedStream {
    # GitHub may not send Content-Length, so the limit applies while reading.
    [CmdletBinding()]
    [OutputType([byte[]], [Array])]
    param([Parameter(Mandatory)][IO.Stream] $Stream, [Parameter(Mandatory)][long] $MaxBytes)
    $buffer = New-Object byte[] 81920
    $memory = New-Object IO.MemoryStream
    try {
        while (($read = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            if ($memory.Length + $read -gt $MaxBytes) { throw "Response larger than $MaxBytes bytes: download stopped." }
            $memory.Write($buffer, 0, $read)
        }
        , $memory.ToArray()
    } finally { $memory.Dispose() }
}

function New-HttpRequest {
    # Certificate validation is left to Windows. GitHub requires a User-Agent.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][int] $TimeoutSec, [string] $Accept = '*/*')
    $request = [Net.HttpWebRequest]::Create($Uri)
    $request.Method            = 'GET'
    $request.AllowAutoRedirect = $false
    $request.UserAgent         = "syspulse/$($Script:Config.Version)"
    $request.Accept            = $Accept
    $request.Timeout           = $TimeoutSec * 1000
    $request.ReadWriteTimeout  = $TimeoutSec * 1000
    $request
}

function Get-HttpResponse {
    # PowerShell wraps .NET errors; the WebException inside carries the HTTP status and a readable message.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][int] $TimeoutSec, [string] $Accept = '*/*')
    try { (New-HttpRequest -Uri $Uri -TimeoutSec $TimeoutSec -Accept $Accept).GetResponse() }
    catch [Management.Automation.MethodInvocationException] { throw $_.Exception.InnerException }
}

function Get-HttpStatusCode {
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()] $Exception)
    $response = Get-PropertyValue $Exception 'Response'
    if ($response) { return [int] $response.StatusCode }
    0
}

function Invoke-HttpGet {
    # Redirects are followed by hand, so that every hop goes through Test-AllowedUri.
    # Returns an object, so that the pipeline does not unroll the bytes.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][long] $MaxBytes, [Parameter(Mandatory)][int] $TimeoutSec, [string] $Accept = '*/*')
    $current = $Uri
    for ($hop = 0; $hop -le $Script:Config.MaxRedirects; $hop++) {
        if (-not (Test-AllowedUri $current)) { throw "Blocked address (HTTPS on GitHub required): $current" }
        $response = Get-HttpResponse -Uri $current -TimeoutSec $TimeoutSec -Accept $Accept
        try {
            $target = Resolve-RedirectTarget -StatusCode ([int] $response.StatusCode) -Location $response.Headers['Location'] -BaseUri $current
            if (-not $target) {
                $stream = $response.GetResponseStream()
                try { return [pscustomobject]@{ Uri = $current; Bytes = (Read-CappedStream -Stream $stream -MaxBytes $MaxBytes) } }
                finally { $stream.Dispose() }
            }
        } finally { $response.Close() }
        $current = $target
    }
    throw "Too many redirects (more than $($Script:Config.MaxRedirects)) for $Uri."
}

function ConvertFrom-ReleaseJson {
    # /releases/latest skips drafts and pre-releases already; they are checked again here.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string] $Json)
    $release = $Json | ConvertFrom-Json
    if ((Get-PropertyValue $release 'draft') -or (Get-PropertyValue $release 'prerelease')) { throw 'The latest release is a draft or a pre-release.' }
    $tag = [string] (Get-PropertyValue $release 'tag_name')
    if ($tag -notmatch '^v?(\d+\.\d+\.\d+)$') { throw "Unexpected release tag '$tag'." }
    $version = [version] $Matches[1]
    $name = $Script:Config.AssetName
    $asset = @(Get-PropertyValue $release 'assets') | Where-Object { (Get-PropertyValue $_ 'name') -eq $name } | Select-Object -First 1
    if (-not $asset) { throw "The release has no $name." }
    if ([long] (Get-PropertyValue $asset 'size') -gt $Script:Config.MaxPackageBytes) { throw "The $name of the release is larger than $($Script:Config.MaxPackageBytes) bytes." }
    if ([string] (Get-PropertyValue $asset 'digest') -notmatch '^sha256:([0-9a-f]{64})$') { throw "The release gives no SHA-256 digest for $name." }
    # PowerShell 7 turns the ISO 8601 text into a DateTime, Windows PowerShell keeps the text.
    $published = Get-PropertyValue $release 'published_at'
    if ($published -is [datetime]) { $published = $published.ToUniversalTime().ToString('yyyy-MM-dd') }
    [pscustomobject]@{
        Version = $version
        Url     = [string] (Get-PropertyValue $asset 'browser_download_url')
        Size    = [long] (Get-PropertyValue $asset 'size')
        Sha256  = $Matches[1]
        Date    = if ([string] $published -match '^(\d{4}-\d{2}-\d{2})') { $Matches[1] } else { '' }
    }
}

function Get-LatestRelease {
    # One call to the GitHub API: version, package address and SHA-256 digest.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    Set-SecureTransport
    $uri = "https://api.github.com/repos/$($Script:Config.Repository)/releases/latest"
    try { $body = Invoke-HttpGet -Uri $uri -MaxBytes $Script:Config.MaxApiBytes -TimeoutSec $Script:Config.TimeoutSec -Accept 'application/vnd.github+json' }
    catch {
        if ((Get-HttpStatusCode $_.Exception) -eq 404) { throw "No release published on github.com/$($Script:Config.Repository) yet." }
        throw
    }
    ConvertFrom-ReleaseJson ([Text.Encoding]::UTF8.GetString($body.Bytes))
}

function Test-NewerRelease {
    # Strictly newer: never back to an older version, never the same one again.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] $Release)
    $Release.Version -gt [version] $Script:Config.Version
}

function Test-PackageHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Sha256)
    # .NET rather than Get-FileHash: a script cmdlet of Windows PowerShell that fails to load when
    # PSModulePath comes from PowerShell 7.
    $stream = [IO.File]::OpenRead($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $actual = -join ($sha.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose(); $stream.Dispose() }
    if ($actual -ne $Sha256) { throw 'The download does not match its SHA-256 digest: nothing was changed.' }
}

function Get-SafeEntryPath {
    # Microsoft Learn (ZipArchiveEntry): the full path must stay inside the destination folder.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Root, [Parameter(Mandatory)][AllowEmptyString()][string] $Name)
    $unsafe = -not $Name -or $Name.StartsWith('/') -or $Name.StartsWith('\') -or $Name.Contains(':') -or $Name -match '(^|[\\/])\.\.([\\/]|$)'
    $full = if ($unsafe) { '' } else { [IO.Path]::GetFullPath([IO.Path]::Combine($Root, $Name.Replace('/', '\'))) }
    if (-not $full.StartsWith($Root, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe path in the package: $Name" }
    $full
}

function Expand-SafeArchive {
    # Every entry is checked before anything is written.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][string] $Destination, [Parameter(Mandatory)][long] $MaxBytes)
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $root = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $archive = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $total = ($archive.Entries | Measure-Object -Property Length -Sum).Sum
        if ($total -gt $MaxBytes) { throw "The package would be larger than $MaxBytes bytes once extracted." }
        $targets = foreach ($entry in $archive.Entries) { , @($entry, (Get-SafeEntryPath -Root $root -Name $entry.FullName)) }
        $written = @{ Bytes = 0L }
        foreach ($pair in $targets) {
            $entry, $target = $pair
            if ($entry.FullName.EndsWith('/')) { $null = New-Item -ItemType Directory -Path $target -Force; continue }
            $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force
            Copy-ArchiveEntry -Entry $entry -Target $target -Written $written -MaxBytes $MaxBytes
        }
    } finally { $archive.Dispose() }
}

function Copy-ArchiveEntry {
    # .NET Framework does not check that an entry expands to the size the archive declares: count the bytes.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] $Entry, [Parameter(Mandatory)][string] $Target, [Parameter(Mandatory)][hashtable] $Written, [Parameter(Mandatory)][long] $MaxBytes)
    if (-not $PSCmdlet.ShouldProcess($Target, 'Extract')) { return }
    $source = $Entry.Open()
    $file = [IO.File]::Open($Target, [IO.FileMode]::CreateNew)
    try {
        $buffer = New-Object byte[] 81920
        while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $Written.Bytes += $read
            if ($Written.Bytes -gt $MaxBytes) { throw "The package would be larger than $MaxBytes bytes once extracted." }
            $file.Write($buffer, 0, $read)
        }
    } finally { $file.Dispose(); $source.Dispose() }
}

function Save-UpdatePackage {
    # Download, SHA-256, safe extraction and manifest version: the returned folder is safe to install.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Release, [Parameter(Mandatory)][string] $Folder)
    $download = Invoke-HttpGet -Uri $Release.Url -MaxBytes $Script:Config.MaxPackageBytes -TimeoutSec $Script:Config.TimeoutSec
    $zip = Join-Path $Folder $Script:Config.AssetName
    [IO.File]::WriteAllBytes($zip, $download.Bytes)
    Test-PackageHash -Path $zip -Sha256 $Release.Sha256
    $extracted = Join-Path $Folder 'package'
    Expand-SafeArchive -Path $zip -Destination $extracted -MaxBytes $Script:Config.MaxExpandBytes
    $package = Join-Path $extracted 'syspulse'
    $found = Get-ManifestVersion (Join-Path $package 'syspulse.psd1')
    if ([version] $found -ne $Release.Version) { throw "The package is version $found, not $($Release.Version): nothing was changed." }
    $package
}

function Invoke-PackageInstaller {
    # The new version installs itself, so that a release decides how it is installed.
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string] $Entry)
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Entry`" install --quiet"
    $env:SYSPULSE_UPDATE_LOCK = '1'
    try { (Start-Process -FilePath $powershell -ArgumentList $arguments -Wait -NoNewWindow -PassThru).ExitCode }
    finally { Remove-Item -LiteralPath Env:SYSPULSE_UPDATE_LOCK -ErrorAction SilentlyContinue }
}

function Invoke-WithMutex {
    # $OnBusy when another process holds the mutex.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][scriptblock] $ScriptBlock, $OnBusy = $null, [int] $TimeoutMs = 0)
    $mutex = New-Object Threading.Mutex($false, $Name)
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne($TimeoutMs) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { return $OnBusy }
        & $ScriptBlock
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Test-UpdateDue {
    # A date in the future (clock changed) counts as due, otherwise checks could stop for good.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string] $LastCheck, [Parameter(Mandatory)][datetime] $Now)
    $last = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($LastCheck, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref] $last)) { return $true }
    $days = ($Now.Date - $last).TotalDays
    $days -lt 0 -or $days -ge $Script:Config.UpdateDays
}

function Get-NetworkRefusal {
    # Same rules as Windows for background data: no check offline, roaming or on a metered connection.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string] $Connectivity, [AllowNull()] $Cost)
    if ($Connectivity -ne 'InternetAccess') { return 'no Internet access' }
    if ($null -eq $Cost) { return '' }
    if ($Cost.Roaming) { return 'roaming' }
    if ($Cost.OverDataLimit -or [string] $Cost.NetworkCostType -in 'Fixed', 'Variable') { return 'metered connection' }
    if ($Cost.BackgroundDataUsageRestricted) { return 'background data restricted' }
    ''
}

function Read-NetworkState {
    # WinRT, available in Windows PowerShell, which runs the background check. $null when offline.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $information = [Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    $connection = $information::GetInternetConnectionProfile()
    if ($null -eq $connection) { return $null }
    [pscustomobject]@{ Connectivity = [string] $connection.GetNetworkConnectivityLevel(); Cost = $connection.GetConnectionCost() }
}

function Get-NetworkBlockReason {
    # An unreadable network state does not block the check.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    try { $state = Read-NetworkState } catch { return '' }
    if ($null -eq $state) { return 'offline' }
    Get-NetworkRefusal -Connectivity $state.Connectivity -Cost $state.Cost
}
function Write-UpdateLog {
    # The background check has no console: its errors go to this short log.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message)
    try {
        $file = $Script:Config.LogFile
        $lines = @(if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllLines($file) | Select-Object -Last 49 })
        $lines += '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
        $null = New-Item -ItemType Directory -Path (Split-Path $file) -Force
        [IO.File]::WriteAllLines($file, [string[]] $lines, (New-Object Text.UTF8Encoding $false))
    } catch { Write-Verbose $_.Exception.Message }
}

function Invoke-BackgroundUpdate {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Now', Justification = 'Used in the locked block.')]
    # Runs hidden. The check is saved before GitHub is called, so that an unreachable GitHub is tried
    # again a week later, not at every launch. A refused network is tried again the next day.
    [CmdletBinding()]
    param([datetime] $Now = (Get-Date))
    $result = Invoke-WithMutex -Name $Script:Config.MutexName -OnBusy 'busy' -ScriptBlock {
        $mode = (Read-SyspulseSetting).AutoUpdate
        if ($mode -eq 'off') { return }
        if (-not (Test-UpdateDue -LastCheck (Get-PropertyValue (Read-PulseState $Script:Config.StateFile) 'LastCheck') -Now $Now)) { return }
        $checked = if (Get-NetworkBlockReason) { $Now.AddDays(1 - $Script:Config.UpdateDays) } else { $Now }
        Save-PulseState $Script:Config.StateFile -Name 'LastCheck' -Value $checked.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        if ($checked -ne $Now) { return }
        try { Update-InBackground -Mode $mode }
        catch { Write-UpdateLog "Update check failed: $($_.Exception.Message)" }
    }
    if ($result -eq 'busy') { Write-UpdateLog 'Update check skipped: another syspulse update is running.' }
}

function Update-InBackground {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string] $Mode)
    $release = Get-LatestRelease
    if (-not (Test-NewerRelease $release)) { return }
    $notice = [pscustomobject]@{ Kind = 'available'; Version = [string] $release.Version; Date = $release.Date }
    if ($Mode -eq 'notify' -or -not $PSCmdlet.ShouldProcess($Script:Config.AppDir, "Update to $($release.Version)")) {
        Save-PulseState $Script:Config.StateFile -Name 'Notice' -Value $notice
        return
    }
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('syspulse-' + [guid]::NewGuid().ToString('N'))
    try {
        $null = New-Item -ItemType Directory -Path $temp -Force
        $package = Save-UpdatePackage -Release $release -Folder $temp
        # Uninstalled, or updated by hand, during the download: nothing to do.
        $installed = Join-Path $Script:Config.AppDir 'syspulse.psd1'
        if (-not (Test-Path -LiteralPath $installed) -or (Get-ManifestVersion $installed) -ne $Script:Config.Version) { return }
        $code = Invoke-PackageInstaller -Entry (Join-Path $package 'syspulse.ps1')
        if ($code -ne 0) { throw "The installer of version $($release.Version) stopped with exit code $code." }
        $notice.Kind = 'updated'
        Save-PulseState $Script:Config.StateFile -Name 'Notice' -Value $notice
        Write-UpdateLog "Updated to $($release.Version)."
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}

function Start-BackgroundUpdate {
    # A hidden Windows PowerShell that outlives this one. The command is encoded, so that no path needs quoting.
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not $PSCmdlet.ShouldProcess('GitHub', 'Check for updates in the background')) { return }
    $manifest = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $Script:ModuleRoot 'syspulse.psd1'))
    $command = "Import-Module -Name '$manifest'; & (Get-Module syspulse) { Invoke-BackgroundUpdate }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $powershell -ArgumentList "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encoded" -WindowStyle Hidden
}

function Invoke-UpdateCheck {
    # Once a week, after the output. Only the installed copy checks: a copy run from elsewhere
    # (an extracted ZIP, the repository) must not install itself.
    [CmdletBinding()]
    param([datetime] $Now = (Get-Date))
    try {
        if (-not (Test-SamePath ([IO.Path]::GetFullPath($Script:ModuleRoot)) ([IO.Path]::GetFullPath($Script:Config.AppDir)))) { return }
        if ((Read-SyspulseSetting).AutoUpdate -eq 'off') { return }
        if (-not (Test-UpdateDue -LastCheck (Get-PropertyValue (Read-PulseState $Script:Config.StateFile) 'LastCheck') -Now $Now)) { return }
        Start-BackgroundUpdate -Confirm:$false
    } catch { Write-UpdateLog "Background check not started: $($_.Exception.Message)" }
}

function Get-UpdateNotice {
    # Shown once. 'updated' waits for the new version to run; a notice about an older version is dropped.
    # A segment: an update that went well is green, a version still to install is a call to action, in Cyan.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    $notice = Get-PropertyValue (Read-PulseState $Script:Config.StateFile) 'Notice'
    $version = [string] (Get-PropertyValue $notice 'Version') -as [version]
    if (-not $version) { return $null }
    $current = [version] $Script:Config.Version
    $kind = Get-PropertyValue $notice 'Kind'
    if ($kind -eq 'updated' -and $version -gt $current) { return $null }
    Save-PulseState $Script:Config.StateFile -Name 'Notice' -Value $null
    if ($kind -eq 'updated' -and $version -eq $current) { return New-Segment "syspulse was updated to $version. What's new: $(Get-ChangelogUri -Version $version -Date (Get-PropertyValue $notice 'Date'))" 'Green' }
    if ($kind -eq 'available' -and $version -gt $current) { return New-Segment "syspulse $version is available. Run 'syspulse update'." 'Cyan' }
    $null
}

function Get-ChangelogUri {
    # Keep a Changelog headings '## [1.1.0] - 2026-12-20' get the GitHub anchor '#110---2026-12-20'.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Version, [AllowEmptyString()][string] $Date)
    $repository = "https://github.com/$($Script:Config.Repository)"
    if (-not $Date) { return "$repository/releases/tag/v$Version" }
    '{0}/blob/main/CHANGELOG.md#{1}---{2}' -f $repository, ($Version -replace '\.', ''), $Date
}

#endregion
#region Command handlers

function Get-ShowOption {
    # Values from the command line, or the settings. The parser has already checked them.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] $Request)
    $setting = Read-SyspulseSetting
    $spec = Get-SettingSpec
    $option = @{}
    foreach ($name in 'Interval', 'Top', 'Sort') {
        $option[$name] = if ($Request.$name) { ConvertTo-SettingValue $spec[$name] $Request.$name } else { $setting[$name] }
    }
    # Watch as default view gives way to a snapshot where it cannot run: JSON, quiet, or no terminal.
    $option.Watch = $Request.Watch -or ($setting.DefaultView -eq 'watch' -and -not ($Request.Json -or $Request.Quiet) -and (Test-UiWatchable))
    $option
}

function Invoke-CliShow {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $option = Get-ShowOption $Request
    if ($option.Watch) { return Invoke-CliWatch -Request $Request }
    if (-not $Request.Json) { Show-UiProgress 'Sampling...' }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $warmUp = if ($Request.Json) { { param($Pulse) $Pulse | ConvertTo-Json -Depth 6 } }
    else { { param($Pulse) ConvertTo-TerminalText -Line @(Format-PulseView -Pulse $Pulse -Footer 'Sampled') -Color $Script:Ui.Color } }
    try { $pulse = Read-SystemPulse -SampleMilliseconds $Script:Config.SampleMs -Top $option.Top -Sort $option.Sort -WarmUp $warmUp } finally { Hide-UiProgress }
    if (-not $pulse.Cpu) {
        # The processor counters exist on every Windows: without them, the counter registry is damaged.
        Write-UiError 'Windows performance counters are not available' -Hint 'Rebuild them from an administrator prompt: winmgmt /resyncperf'
        return 1
    }
    if ($Request.Json) { Write-UiRaw ($pulse | ConvertTo-Json -Depth 6); return 0 }
    $notice = if ($Script:Ui.Interactive) { Get-UpdateNotice } else { $null }
    Write-UiFrame -Line @(Format-PulseView -Pulse $pulse -Footer "Sampled in $(Format-Duration $watch.Elapsed)" -Notice $notice)
    0
}

function Read-WatchPulse {
    # In the watch loop, the previous frame's read is the first read of the next one.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()] $Session, [Parameter(Mandatory)][hashtable] $Previous, [Parameter(Mandatory)][hashtable] $Option, [Parameter(Mandatory)][hashtable] $Cache)
    $current = Read-PulseSample -Session $Session -Classes (Get-RawClass)
    $classes = Get-InstantClass
    # The battery ID only keys the cached design capacity, which the first frame has read.
    if ($Cache.ContainsKey('BatteryDesign')) { $classes.Remove('BatteryId') }
    $instant = Read-PulseSample -Session $Session -Classes $classes
    Add-PulseContext -Instant $instant -StateFile $Script:Config.StateFile -Cache $Cache
    @{ Sample = $current; Pulse = ConvertTo-Pulse -First $Previous -Second $current -Instant $instant -Top $Option.Top -Sort $Option.Sort -SelfProcess $PID }
}

function Wait-WatchFrame {
    # Draws the frame, then waits for the next one. Redraws at once when the window is resized.
    # Returns $false when the user quits.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][object[]] $Line = @(), [Parameter(Mandatory)][int] $Milliseconds)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $drawn = ''
    while ($true) {
        $size = Get-UiWindowSize
        if ("$($size.Width)x$($size.Height)" -ne $drawn) {
            Write-UiRaw (ConvertTo-ScreenText -Line $Line -Width $size.Width -Height $size.Height -Color $Script:Ui.Color) -NoNewline
            $drawn = "$($size.Width)x$($size.Height)"
        }
        if (Test-UiQuitKey @(Read-UiKey)) { return $false }
        if ($clock.ElapsedMilliseconds -ge $Milliseconds) { return $true }
        Start-Sleep -Milliseconds 100
    }
}

function Invoke-CliWatch {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    if (-not (Test-UiWatchable)) {
        Write-UiError '--watch needs an interactive terminal' -Hint "Run 'syspulse' without --watch to print a single snapshot."
        return 1
    }
    $option = Get-ShowOption $Request
    $footer = 'Every {0} s {1} press q to quit' -f (Format-Number $option.Interval '0.#'), $Script:Ui.Symbol.Dot
    $cache = @{}
    $session = New-PulseSession
    $control = Set-UiControlC $true
    Enter-UiScreen
    try {
        Show-UiProgress 'Sampling...'
        $previous = Read-PulseSample -Session $session -Classes (Get-RawClass)
        Start-Sleep -Milliseconds $Script:Config.SampleMs
        do {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $frame = Read-WatchPulse -Session $session -Previous $previous -Option $option -Cache $cache
            $previous = $frame.Sample
            Hide-UiProgress
            $lines = @(Format-PulseView -Pulse $frame.Pulse -Footer $footer)
        } while (Wait-WatchFrame -Line $lines -Milliseconds ($option.Interval * 1000 - $clock.ElapsedMilliseconds))
    } finally {
        Hide-UiProgress
        Exit-UiScreen
        $null = Set-UiControlC $control
        if ($session) { Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue }
    }
    0
}

function Get-VersionInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    [pscustomobject]@{
        Name       = 'syspulse'
        Version    = $Script:Config.Version
        Windows    = Get-OsVersion
        PowerShell = $PSVersionTable.PSVersion.ToString()
    }
}

function Invoke-CliVersion {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $info = Get-VersionInfo
    if ($Request.Json) { Write-UiRaw ($info | ConvertTo-Json); return 0 }
    Write-UiLine -Text "syspulse $($info.Version)", " (Windows $($info.Windows), PowerShell $($info.PowerShell))" -Color 'Cyan', 'DarkGray'
    0
}

function Invoke-CliHelp {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request', Justification = 'Common handler signature.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    # What you type is in Cyan, as in the other calls to action. Headings and terms stay uncolored.
    $typed = @('Usage', 'Commands', 'Options', 'Examples')
    $section = ''
    $lines = foreach ($line in Get-CliHelpText) {
        if ($line -cmatch '^[A-Z][a-z ]*$') { $section = $line }
        if ($typed -contains $section -and $line -match '^(\s+\S.*?)(\s{2,}\S.*)?$') { , @((New-Segment $Matches[1] 'Cyan'), (New-Segment ([string] $Matches[2]))) }
        else { , @(New-Segment $line) }
    }
    Write-UiFrame -Line @(@(Format-Header) + $lines)
    0
}

function Format-SettingView {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)][hashtable] $Setting)
    $spec = Get-SettingSpec
    Format-Header 'settings'
    , @()
    foreach ($name in $spec.Keys) {
        # Values the user chose stand out from the defaults.
        $color = if (@($Setting.Saved) -contains $name) { 'Cyan' } else { '' }
        , @((New-Segment ('  {0,-14}' -f $name) 'DarkGray'), (New-Segment ('{0,-11}' -f (Format-SettingValue $Setting[$name])) $color), (New-Segment $spec[$name].Help))
    }
    , @()
    , @(New-Segment "Change one with 'syspulse config <name> <value>'." 'DarkGray')
}

function Resolve-SettingName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Name)
    @((Get-SettingSpec).Keys | Where-Object { $_ -eq $Name }) | Select-Object -First 1
}

function Invoke-CliConfig {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $setting = Read-SyspulseSetting
    $spec = Get-SettingSpec
    if ($Request.Arguments.Count -eq 0) {
        if ($Request.Json) {
            $values = [ordered]@{}
            foreach ($key in $spec.Keys) { $values[$key] = $setting[$key] }
            Write-UiRaw ($values | ConvertTo-Json)
        } else { Write-UiFrame -Line @(Format-SettingView $setting) }
        return 0
    }
    $name = Resolve-SettingName $Request.Arguments[0]
    if (-not $name) {
        Write-UiError ("unknown setting '$($Request.Arguments[0])'" + (Get-CliSuggestion -Word $Request.Arguments[0] -Candidate @($spec.Keys))) -Hint "Run 'syspulse config' to list the settings."
        return 2
    }
    if ($Request.Arguments.Count -eq 1) { Write-UiRaw (Format-SettingValue $setting[$name]); return 0 }
    $value = ConvertTo-SettingValue $spec[$name] $Request.Arguments[1]
    if ($null -eq $value) {
        Write-UiError (Get-SettingError $spec[$name] $Request.Arguments[1]) -Hint "Run 'syspulse config' to list the settings."
        return 2
    }
    $setting[$name] = $value
    $setting.Saved = @(@($setting.Saved) + $name | Select-Object -Unique)
    Save-SyspulseSetting -Setting $setting -Confirm:$false
    Write-UiLine -Text "$($Script:Ui.Symbol.Applied) ", "$name set to $(Format-SettingValue $value)" -Color 'Green', ''
    0
}

function Invoke-CliInstall {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request', Justification = 'Common handler signature.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $steps = @(Install-Syspulse)
    Write-UiFrame -Line @(Format-StepView 'install' -Step $steps -Footer "Open a new terminal and type 'syspulse' to get started.")
    0
}

function Invoke-CliUninstall {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $steps = @(Uninstall-Syspulse -Purge:$Request.Purge)
    Write-UiFrame -Line @(Format-StepView 'uninstall' -Step $steps)
    0
}

function Write-UiStepLine {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message, [ValidateSet('Applied', 'Skipped')][string] $Outcome = 'Applied')
    Write-UiFrame -Line @(Format-StepLine (New-InstallStep $Message -Outcome $Outcome))
}

function Invoke-UpdateStep {
    # The waiting message stays until the step ends, then its result line replaces it.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Waiting, [Parameter(Mandatory)][scriptblock] $Action)
    Show-UiProgress $Waiting
    try { & $Action } finally { Hide-UiProgress }
}

function Invoke-CliUpdate {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request', Justification = 'Common handler signature.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    Write-UiFrame -Line @((Format-Header 'update'), @())
    try { Invoke-WithUpdateLock { Update-Syspulse } }
    catch {
        Write-UiLine
        Write-UiError $_.Exception.Message -Hint "Try again later, or download the latest release from https://github.com/$($Script:Config.Repository)/releases/latest."
        1
    }
}

function Update-Syspulse {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param()
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('syspulse-' + [guid]::NewGuid().ToString('N'))
    try {
        $release = Invoke-UpdateStep 'Checking for updates...' { Get-LatestRelease }
        if (-not (Test-NewerRelease $release)) {
            # Finding nothing newer is a successful check.
            Write-UiStepLine "Up to date: $($Script:Config.Version) is the latest release"
            return 0
        }
        Write-UiStepLine "syspulse $($release.Version) is available"
        if (-not $PSCmdlet.ShouldProcess($Script:Config.AppDir, "Update to $($release.Version)")) { return 0 }
        $null = New-Item -ItemType Directory -Path $temp -Force
        $package = Invoke-UpdateStep "Downloading syspulse $($release.Version)..." { Save-UpdatePackage -Release $release -Folder $temp }
        Write-UiStepLine "Downloaded and verified $($Script:Config.AssetName) (SHA-256)"
        $code = Invoke-UpdateStep 'Installing...' { Invoke-PackageInstaller -Entry (Join-Path $package 'syspulse.ps1') }
        if ($code -ne 0) { throw "The installer of version $($release.Version) stopped with exit code $code." }
        Write-UiStepLine "Installed $($release.Version)"
        Write-UiFrame -Line @(@(), @(New-Segment "What's new: $(Get-ChangelogUri -Version $release.Version -Date $release.Date)" 'Cyan'))
        0
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}

#endregion
#region Public commands

function Get-SystemPulse {
    <#
    .SYNOPSIS
        Reads the system twice, half a second apart, and returns the measures syspulse shows.
    .DESCRIPTION
        Every value comes from Windows performance counters through CIM: no administrator rights, no driver.
        A measure this PC does not provide is $null.
    .EXAMPLE
        (Get-SystemPulse).Cpu
    .LINK
        https://github.com/nebu0/syspulse
    #>
    [CmdletBinding()]
    [OutputType('Syspulse.Pulse')]
    param(
        [ValidateRange(100, 5000)][int] $SampleMilliseconds = $Script:Config.SampleMs,
        [ValidateRange(0, 100)][int] $Top = (Get-SettingSpec).Top.Default,
        [ValidateSet('cpu', 'memory', 'gpu')][string] $Sort = (Get-SettingSpec).Sort.Default
    )
    Read-SystemPulse -SampleMilliseconds $SampleMilliseconds -Top $Top -Sort $Sort
}

function Read-SystemPulse {
    # PowerShell compiles code on first use. A dry run during the wait between the two reads, on a pulse
    # made of the first read only, makes the conversion fast, and the work passed as -WarmUp too.
    [CmdletBinding()]
    [OutputType('Syspulse.Pulse')]
    param([int] $SampleMilliseconds, [int] $Top, [string] $Sort, [scriptblock] $WarmUp = {})
    $classes = Get-RawClass
    $session = New-PulseSession
    try {
        $first = Read-PulseSample -Session $session -Classes $classes
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $instant = Read-PulseSample -Session $session -Classes (Get-InstantClass)
        Add-PulseContext -Instant $instant -StateFile $Script:Config.StateFile
        $null = & $WarmUp (ConvertTo-Pulse -First $first -Second $first -Instant $instant)
        $wait = $SampleMilliseconds - [int] $clock.ElapsedMilliseconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
        $second = Read-PulseSample -Session $session -Classes $classes
    } finally { if ($session) { Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue } }
    ConvertTo-Pulse -First $first -Second $second -Instant $instant -Top $Top -Sort $Sort -SelfProcess $PID -HideSelf
}

function Invoke-SyspulseCli {
    <#
    .SYNOPSIS
        Command-line front end behind the 'syspulse' command. Returns the exit code.
    .EXAMPLE
        Invoke-SyspulseCli -Arguments '--json'
    .LINK
        https://github.com/nebu0/syspulse
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowEmptyCollection()][string[]] $Arguments = @())
    $request = ConvertFrom-CliArgument $Arguments
    $Script:Ui = Get-UiTheme -NoColor:$request.NoColor -Quiet:$request.Quiet -Environment (Get-TerminalEnvironment) -Redirected ([Console]::IsOutputRedirected)
    if ($request.Error) {
        Write-UiError $request.Error -Hint "Run 'syspulse help' for usage."
        return 2
    }
    $handler = @{
        show = 'Invoke-CliShow'; version = 'Invoke-CliVersion'; help = 'Invoke-CliHelp'
        config = 'Invoke-CliConfig'; update = 'Invoke-CliUpdate'; install = 'Invoke-CliInstall'; uninstall = 'Invoke-CliUninstall'
    }[$request.Command]
    try { $code = [int] (& $handler -Request $request) }
    catch {
        Hide-UiProgress
        # Like the footer of a finished command, an error after output sits below a blank line.
        if ($Script:Ui.Started) { Write-UiLine }
        Write-UiError $_.Exception.Message
        $code = 1
    }
    if ($request.Command -eq 'show' -and $code -eq 0) { Invoke-UpdateCheck }
    $code
}

#endregion

$Script:ModuleRoot = $PSScriptRoot
$Script:EnvironmentKey = 'HKCU:\Environment'
$Script:AnsiCode   = @{
    Black = 30; DarkRed = 31; DarkGreen = 32; DarkYellow = 33; DarkBlue = 34; DarkMagenta = 35; DarkCyan = 36; Gray = 37
    DarkGray = 90; Red = 91; Green = 92; Yellow = 93; Blue = 94; Magenta = 95; Cyan = 96; White = 97
}
# The module object reports version 0.0 while loading, so read it from the manifest.
$Script:Config = Get-SyspulseConfig -Version (Get-ManifestVersion (Join-Path $PSScriptRoot 'syspulse.psd1'))
$Script:Ui     = Get-UiTheme -NoColor

Export-ModuleMember -Function 'Invoke-SyspulseCli', 'Get-SystemPulse'
