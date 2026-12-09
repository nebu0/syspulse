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
        Repository      = 'nebu0/syspulse'
        SampleMs        = 500
        BarWidth        = 16
        DefaultInterval = 2
        DefaultTop      = 5
        DefaultSort     = 'cpu'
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
    }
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

function Get-ManifestVersion {
    # Read as text: Import-PowerShellDataFile may not load when PSModulePath comes from another PowerShell.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Path)
    $match = [regex]::Match([IO.File]::ReadAllText($Path), "ModuleVersion\s*=\s*'(\d+\.\d+\.\d+)'")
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
    [math]::Round([math]::Min(100, [math]::Max(0, $Value)), 1)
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

function ConvertTo-Pulse {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable] $First,
        [Parameter(Mandatory)][hashtable] $Second,
        [string] $Computer = $env:COMPUTERNAME,
        [datetime] $Time = (Get-Date)
    )
    [pscustomobject]@{
        PSTypeName    = 'Syspulse.Pulse'
        SchemaVersion = 1
        Computer      = $Computer
        Time          = $Time.ToString('o')
        Cpu           = Get-CpuMeasure $First['Cpu'] $Second['Cpu']
    }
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
    $symbols = @{ Dot = [string] [char] 0x00B7; Full = [string] [char] 0x2588; Empty = [string] [char] 0x2591 }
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
    $codes = @{
        Black = 30; DarkRed = 31; DarkGreen = 32; DarkYellow = 33; DarkBlue = 34; DarkMagenta = 35; DarkCyan = 36; Gray = 37
        DarkGray = 90; Red = 91; Green = 92; Yellow = 93; Blue = 94; Magenta = 95; Cyan = 96; White = 97
    }
    [string] $codes[$Color]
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
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)
    Write-Host $Text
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

function Format-Bar {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)][double] $Percent, [Parameter(Mandatory)][int] $Width, [string] $Color = '')
    $filled = [int] [math]::Round($Percent * $Width / 100)
    (New-Segment ($Script:Ui.Symbol.Full * $filled) $Color), (New-Segment ($Script:Ui.Symbol.Empty * ($Width - $filled)) 'DarkGray')
}

function Format-MeterLine {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)][string] $Label, [Parameter(Mandatory)][double] $Percent, [AllowEmptyCollection()][object[]] $Detail = @())
    $color = Get-IntensityColor $Percent
    $line = @(New-Segment ('  ' + $Label.PadRight(9)) 'DarkGray')
    $line += Format-Bar -Percent $Percent -Width $Script:Config.BarWidth -Color $color
    $line += New-Segment (' {0,3} %' -f [math]::Round($Percent)) $color
    if ($Detail.Count) { $line += New-Segment '   '; $line += $Detail }
    , $line
}

function Format-CpuDetail {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)] $Cpu)
    if (-not $Cpu.FrequencyMHz) { return }
    New-Segment ('{0} GHz' -f (Format-Number ($Cpu.FrequencyMHz / 1000) '0.00'))
    if ($Cpu.BaseMHz) { New-Segment ('  (base {0})' -f (Format-Number ($Cpu.BaseMHz / 1000) '0.00')) 'DarkGray' }
}

function Format-Header {
    [CmdletBinding()]
    [OutputType([Array])]
    param([AllowEmptyCollection()][string[]] $Subtitle = @())
    $line = @((New-Segment 'syspulse' 'Cyan'), (New-Segment " $($Script:Config.Version)" 'DarkGray'))
    foreach ($part in $Subtitle) { $line += New-Segment "  $($Script:Ui.Symbol.Dot)  $part" 'DarkGray' }
    , $line
}

function Format-PulseView {
    [CmdletBinding()]
    [OutputType([Array])]
    param([Parameter(Mandatory)] $Pulse, [Parameter(Mandatory)][timespan] $Elapsed)
    Format-Header $Pulse.Computer
    , @()
    if ($Pulse.Cpu) { Format-MeterLine 'CPU' $Pulse.Cpu.Percent -Detail @(Format-CpuDetail $Pulse.Cpu) }
    , @()
    , @(New-Segment "Sampled in $(Format-Duration $Elapsed)." 'DarkGray')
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
        Command = ''; Arguments = @(); Interval = ''; Top = ''; Sort = ''
        Help = $false; Version = $false; Watch = $false; Json = $false; NoColor = $false; Purge = $false; Quiet = $false
        Error = ''
    }
}

function Get-CliSuggestion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Word, [Parameter(Mandatory)][string[]] $Candidate)
    if ($Word.Length -lt 2) { return '' }
    $match = @($Candidate | Where-Object { $_.StartsWith($Word.Substring(0, 2), [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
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
    if (-not $spec) { $Request.Error = "unknown option '$Token'" + (Get-CliSuggestion -Word $name -Candidate @($table.Keys | Where-Object { $_.Length -gt 1 })); return }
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
    if ($Request.Interval -and -not (Test-CliNumber $Request.Interval -Minimum 0.5 -Maximum 3600)) { return "invalid interval '$($Request.Interval)' (use seconds between 0.5 and 3600)" }
    if ($Request.Top -and -not (Test-CliNumber $Request.Top -Minimum 0 -Maximum 100 -Integer)) { return "invalid process count '$($Request.Top)' (use 0 to 100)" }
    if ($Request.Sort -and @('cpu', 'memory', 'gpu') -notcontains $Request.Sort) { return "invalid sort column '$($Request.Sort)' (use cpu, memory or gpu)" }
    if ($Request.Watch -and $Request.Json) { return '--watch and --json cannot be used together' }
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
  -w, --watch               Refresh until you press q or Ctrl+C
  -i, --interval <s>        Seconds between refreshes (default: 2)
  -n, --top <n>             Number of processes to list (default: 5, 0 hides them)
  -s, --sort <column>       Sort processes by cpu (default), memory or gpu
      --json                Machine-readable output
      --no-color            Disable colors (NO_COLOR is honored too)
      --purge               With uninstall: also delete settings and state
  -q, --quiet               Print errors only
  -h, --help                Show this help

Examples
  syspulse --watch
  syspulse -s memory -n 10
  syspulse --json | ConvertFrom-Json
  syspulse config Interval 1

Exit codes
  0 success, 1 failure, 2 usage error
'@ -split "`r?`n"
}

#endregion
#region Command handlers

function Invoke-CliShow {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    if (-not $Request.Json) { Show-UiProgress 'Sampling...' }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try { $pulse = Get-SystemPulse } finally { Hide-UiProgress }
    if ($Request.Json) { Write-UiRaw ($pulse | ConvertTo-Json -Depth 6); return 0 }
    Write-UiFrame -Line @(Format-PulseView -Pulse $pulse -Elapsed $watch.Elapsed)
    0
}

function Get-VersionInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    [pscustomobject]@{
        name       = 'syspulse'
        version    = $Script:Config.Version
        windows    = Get-OsVersion
        powershell = $PSVersionTable.PSVersion.ToString()
    }
}

function Invoke-CliVersion {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $info = Get-VersionInfo
    if ($Request.Json) { Write-UiRaw ($info | ConvertTo-Json); return 0 }
    Write-UiLine -Text "syspulse $($info.version)", " (Windows $($info.windows), PowerShell $($info.powershell))" -Color 'Cyan', 'DarkGray'
    0
}

function Invoke-CliHelp {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Request', Justification = 'Common handler signature.')]
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    $lines = foreach ($line in Get-CliHelpText) {
        if ($line -cmatch '^[A-Z][a-z ]*$') { , @(New-Segment $line 'Yellow') }
        elseif ($line -match '^(  \S.*?\s{2,})(\S.*)$') { , @((New-Segment $Matches[1] 'Green'), (New-Segment $Matches[2])) }
        else { , @(New-Segment $line) }
    }
    Write-UiFrame -Line @(@(Format-Header) + $lines)
    0
}

function Invoke-CliPending {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)] $Request)
    Write-UiError "'$($Request.Command)' is not available yet."
    1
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
    param([ValidateRange(100, 5000)][int] $SampleMilliseconds = $Script:Config.SampleMs)
    $classes = Get-RawClass
    $session = New-PulseSession
    try {
        $first = Read-PulseSample -Session $session -Classes $classes
        Start-Sleep -Milliseconds $SampleMilliseconds
        $second = Read-PulseSample -Session $session -Classes $classes
    } finally { if ($session) { Remove-CimSession -CimSession $session -ErrorAction SilentlyContinue } }
    ConvertTo-Pulse -First $first -Second $second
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
        config = 'Invoke-CliPending'; update = 'Invoke-CliPending'; install = 'Invoke-CliPending'; uninstall = 'Invoke-CliPending'
    }[$request.Command]
    try { [int] (& $handler -Request $request) }
    catch {
        Hide-UiProgress
        # Like the footer of a finished command, an error after output sits below a blank line.
        if ($Script:Ui.Started) { Write-UiLine }
        Write-UiError $_.Exception.Message
        1
    }
}

#endregion

# The module object reports version 0.0 while loading, so read it from the manifest.
$Script:ModuleRoot = $PSScriptRoot
$Script:Config = Get-SyspulseConfig -Version (Get-ManifestVersion (Join-Path $PSScriptRoot 'syspulse.psd1'))
$Script:Ui     = Get-UiTheme -NoColor

Export-ModuleMember -Function 'Invoke-SyspulseCli', 'Get-SystemPulse'
