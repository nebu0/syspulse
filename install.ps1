# Installs the latest syspulse release for the current user:
#   irm https://github.com/nebu0/syspulse/releases/latest/download/install.ps1 | iex
# ASCII only and no BOM: irm decodes this file as plain text. All the code sits in one block,
# so a truncated download does not parse and nothing runs.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $repository = 'nebu0/syspulse'
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('syspulse-' + [guid]::NewGuid().ToString('N'))
    $protocol = [Net.ServicePointManager]::SecurityProtocol
    # Settings of the calling session that would skip the certificate check are not used here.
    $PSDefaultParameterValues = @{}
    $callback = [Net.ServicePointManager]::ServerCertificateValidationCallback
    try {
        [Net.ServicePointManager]::ServerCertificateValidationCallback = $null
        # Windows PowerShell may default to TLS 1.0, which GitHub refuses: TLS 1.2 is added, nothing removed.
        # SystemDefault (0, the PowerShell 7 default) lets Windows choose and is left alone.
        $tls12 = [Net.SecurityProtocolType]::Tls12
        if ([int] $protocol -and ($protocol -band $tls12) -ne $tls12) {
            [Net.ServicePointManager]::SecurityProtocol = $protocol -bor $tls12
        }
        'Checking the latest release...'
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repository/releases/latest" -Headers @{ Accept = 'application/vnd.github+json' } -UseBasicParsing
        $asset = @($release.assets | Where-Object { $_.name -eq 'syspulse.zip' }) | Select-Object -First 1
        if ([string] ($asset | Select-Object -ExpandProperty digest -ErrorAction SilentlyContinue) -notmatch '^sha256:([0-9a-f]{64})$') { throw 'the release gives no SHA-256 digest for syspulse.zip' }
        $expected = $Matches[1]
        if ([long] $asset.size -gt 2MB) { throw 'syspulse.zip is larger than expected' }

        "Downloading syspulse $($release.tag_name)..."
        $null = New-Item -ItemType Directory -Path $temp
        $zip = Join-Path $temp 'syspulse.zip'
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing
        $sha = [Security.Cryptography.SHA256]::Create()
        $stream = [IO.File]::OpenRead($zip)
        try { $actual = -join ($sha.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) } finally { $stream.Dispose(); $sha.Dispose() }
        if ($actual -ne $expected) { throw 'the download does not match its SHA-256 digest' }

        # Every entry is checked before anything is written. Its full path must stay inside the folder
        # (Microsoft Learn, ZipArchiveEntry), and a ':' would name a drive or an NTFS stream.
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $root = [IO.Path]::GetFullPath((Join-Path $temp 'package')) + '\'
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $files = @(foreach ($entry in $archive.Entries) {
                $name = $entry.FullName
                $target = if ($name.Contains(':')) { '' } else { [IO.Path]::GetFullPath([IO.Path]::Combine($root, $name.Replace('/', '\'))) }
                if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw "unsafe path in the package: $name" }
                if (-not $name.EndsWith('/')) { , @($entry, $target) }
            })
            foreach ($file in $files) {
                $null = New-Item -ItemType Directory -Path (Split-Path $file[1]) -Force
                [IO.Compression.ZipFileExtensions]::ExtractToFile($file[0], $file[1], $false)
            }
        } finally { $archive.Dispose() }

        $entry = Join-Path $root 'syspulse\syspulse.ps1'
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $process = Start-Process -FilePath $powershell -ArgumentList "-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$entry`" install" -Wait -NoNewWindow -PassThru
        if ($process.ExitCode -ne 0) { throw "the installer stopped with exit code $($process.ExitCode)" }
    } catch {
        [Console]::Error.WriteLine("error: syspulse could not be installed: $($_.Exception.Message)")
        [Console]::Error.WriteLine("hint: Download syspulse.zip from https://github.com/$repository/releases/latest, extract it and run syspulse\bin\syspulse.cmd install.")
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $protocol
        [Net.ServicePointManager]::ServerCertificateValidationCallback = $callback
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
