@{
    RootModule           = 'syspulse.psm1'
    ModuleVersion        = '1.0.1'
    GUID                 = '3e8b51c4-7d2a-4f19-9a6e-0c5d8f2b7e14'
    Author               = 'Maxime Biedrzycki'
    Copyright            = '(c) 2026 Maxime Biedrzycki'
    Description          = 'CPU, GPU, memory, heat and the busiest processes at a glance, from the command line.'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport    = @('Invoke-SyspulseCli', 'Get-SystemPulse')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags       = @('Windows', 'Monitor', 'CPU', 'GPU', 'Temperature', 'Throttling')
            ProjectUri = 'https://github.com/nebu0/syspulse'
            LicenseUri = 'https://github.com/nebu0/syspulse/blob/main/LICENSE'
        }
    }
}
