# syspulse

[![Latest release](https://img.shields.io/github/v/release/nebu0/syspulse)](https://github.com/nebu0/syspulse/releases/latest)
[![License](https://img.shields.io/github/license/nebu0/syspulse)](LICENSE)

PC running hot or slow? `syspulse` shows what is going on in one command: CPU and GPU load,
temperature and throttling, the power drawn by the processor, memory, disk, network, battery,
and the processes behind it.

Windows 10 or 11, with Windows PowerShell 5.1 or PowerShell 7. No administrator rights, no driver.

```text
syspulse 1.0.0 · LAPTOP · up 11 h 1 min

  Nothing unusual

  CPU      ████░░░░░░░░░░░░  27%   3.84 GHz boost (base speed 1.90 GHz)
  Memory   ███████░░░░░░░░░  45%   7.0/15.7 GB
  Disk     ░░░░░░░░░░░░░░░░   2% active time   C: 123 GB free of 237 GB
  Network  send 6.9 Kbps · receive 35.0 Kbps
  GPU      █░░░░░░░░░░░░░░░   4%   436 MB shared GPU memory

  Power    CPU 20.6 W (cores 18.8 W, built-in graphics 0.2 W)   RAM 1.2 W
  Thermal  72 °C   no throttling
  Battery  80%   plugged in · 22 cycles · health 100%

  Top processes        CPU    Memory     GPU
    MsMpEng           2.0%    159 MB      0%
    svchost           1.3%    159 MB      0%
    System            1.3%   12.0 KB      0%
    WmiPrvSE          1.0%   49.0 MB      0%

Sampled in 1.1 s
```

## Install

Open PowerShell and paste:

```powershell
irm https://github.com/nebu0/syspulse/releases/latest/download/install.ps1 | iex
```

Then open a new terminal and type `syspulse`. The command runs [install.ps1](install.ps1), which
downloads `syspulse.zip` from the latest release, checks its SHA-256 and installs it.

<details>
<summary>Install without the command</summary>

Download `syspulse.zip` from [Releases](https://github.com/nebu0/syspulse/releases/latest), extract it,
then run `syspulse\bin\syspulse.cmd install` from a terminal.

</details>

## Usage

| Command | Effect |
|---|---|
| `syspulse` | Snapshot of the PC |
| `syspulse --watch` | Refresh every 2 seconds until you press `q` |
| `syspulse -s memory -n 10` | The 10 processes using the most memory |
| `syspulse --json` | Snapshot as JSON, for scripts |
| `syspulse config` | Settings: default view, refresh interval, processes listed, sort, updates |
| `syspulse update` | Install the latest release now |
| `syspulse help` | All options, and how to read each line |

The [user guide](https://nebu0.github.io/syspulse/guide.html) explains each line, the colors and the settings.

In a PowerShell script, `Import-Module $env:LOCALAPPDATA\syspulse\syspulse.psd1` gives `Get-SystemPulse`,
which returns the same measures as an object.

The first line under the title sums up what stands out: high CPU usage, low memory, low disk space,
low battery, a CPU slowed down by heat or held below its full speed. Colors go from yellow to red
as the load rises.

## What it reads

Windows performance counters through CIM, the same ones Task Manager uses, so CPU, GPU and memory
match what it shows. Power comes from the processor's own energy counters (Intel RAPL), temperature
from the ACPI thermal zones of the PC: the hottest zone is shown, which is not always the CPU core.
A line is left out when the PC does not provide its data.

## What it changes on your PC

- Copies itself to `%LOCALAPPDATA%\syspulse`
- Adds the `syspulse` command to your user `PATH`

Once a week, after a snapshot or `--watch`, it asks github.com for a newer release and installs it in the
background. It skips the check on a metered connection. To be told instead, run
`syspulse config AutoUpdate notify`; to turn it off, `syspulse config AutoUpdate off`.

## Uninstall

To remove the command and its files, keeping your settings:

```powershell
syspulse uninstall
```

To also delete `%LOCALAPPDATA%\syspulse` with the settings:

```powershell
syspulse uninstall --purge
```

## License

[MIT](LICENSE)
