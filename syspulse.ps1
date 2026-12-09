<#
.SYNOPSIS
    Entry point of the 'syspulse' command. Run 'syspulse help' for usage.
#>
#Requires -Version 5.1
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Threading.Thread]::CurrentThread.CurrentUICulture = 'en-US'

$previousEncoding = [Console]::OutputEncoding
try {
    # Redirected output is UTF-8, whatever the console code page.
    if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false }
    Import-Module (Join-Path $PSScriptRoot 'syspulse.psd1') -Force
    $code = Invoke-SyspulseCli -Arguments $args
} finally {
    if ([Console]::OutputEncoding.CodePage -ne $previousEncoding.CodePage) { [Console]::OutputEncoding = $previousEncoding }
}
exit $code
