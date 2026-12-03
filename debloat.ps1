#requires -Version 5.1
# Full debloat for Windows Server 2025 (GitHub Actions RDP runner).
# Must run in Windows PowerShell 5.1 because the Appx module is not PS7-compatible.

$ErrorActionPreference = "Continue"
$reportDir = "C:\debloat"
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

$report = New-Object System.Collections.Generic.List[string]
$failures = New-Object System.Collections.Generic.List[string]
$protectedTasks = New-Object System.Collections.Generic.List[string]
$protectedAppx = New-Object System.Collections.Generic.List[string]
$nonRemovableAppx = New-Object System.Collections.Generic.List[string]
$protectedServices = New-Object System.Collections.Generic.List[string]
$partialServices = New-Object System.Collections.Generic.List[string]

# GitHub-hosted runner infrastructure. Do not disable or stop this task.
$keepTasks = @(
    '\HostedComputeAgent'
)

function Write-Report {
    param([string]$Message)
    Write-Host $Message
    $report.Add($Message)
}

function Add-Failure {
    param([string]$Message)
    Write-Host "FAIL: $Message" -ForegroundColor Red
    $report.Add("FAIL: $Message")
    $failures.Add($Message)
}

function Set-RegValue {
    param(
        [string]$Path,
        [string]$Name,
        $Value,
        [string]$Type = "DWord"
    )
    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}

function Get-Snapshot {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $vol = Get-Volume -DriveLetter C -ErrorAction SilentlyContinue
    $appx = 0
    try {
        $appx = @(Get-AppxPackage -AllUsers -ErrorAction Stop).Count
    }
    catch {
        # Appx module may be unavailable; the Appx section reports that failure.
    }
    $runningServices = @(Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq "Running" }).Count
    $enabledTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.State -ne "Disabled" }).Count
    $processes = @(Get-Process -ErrorAction SilentlyContinue).Count
    $startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue).Count
    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue

    [pscustomobject]@{
        Time            = (Get-Date).ToString("s")
        AppxPackages    = $appx
        RunningServices = $runningServices
        EnabledTasks    = $enabledTasks
        Processes       = $processes
        StartupItems    = $startup
        RamUsedGB       = $(if ($os) { [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2) } else { $null })
        RamFreeGB       = $(if ($os) { [math]::Round($os.FreePhysicalMemory / 1MB, 2) } else { $null })
        DiskFreeGB      = $(if ($vol) { [math]::Round($vol.SizeRemaining / 1GB, 2) } else { $null })
        DefenderRtp     = $(if ($mp) { $mp.RealTimeProtectionEnabled } else { $null })
    }
}

# Packages that must survive: shell, security UI, frameworks, winget, terminal,
# calculator, notepad, paint, photo viewer, store, and language packs.
$script:KeepAppx = @(
    '^Microsoft\.DesktopAppInstaller$'
    '^Microsoft\.WindowsTerminal$'
    '^Microsoft\.WindowsCalculator$'
    '^Microsoft\.WindowsNotepad$'
    '^Microsoft\.Windows\.Notepad$'
    '^Microsoft\.Paint$'
    '^Microsoft\.MSPaint$'
    '^Microsoft\.ScreenSketch$'
    '^Microsoft\.Windows\.Photos$'
    '^Microsoft\.WindowsStore$'
    '^Microsoft\.StorePurchaseApp$'
    '^Microsoft\.LanguageExperiencePack'
    '^Microsoft\.Windows\.LanguagePack'
    '^Microsoft\.VCLibs'
    '^Microsoft\.UI\.Xaml'
    '^Microsoft\.NET\.Native'
    '^Microsoft\.WindowsAppRuntime'
    '^Microsoft\.WinAppRuntime'
    '^MicrosoftCorporationII\.WinAppRuntime'
    '^Microsoft\.Winget\.Source$'
    '^Microsoft\.WindowsPackageManager'
    '^Microsoft\.Services\.Store\.Engagement'
    '^Microsoft\.Advertising\.Xaml'
    '^Microsoft\.AAD\.BrokerPlugin$'
    '^Microsoft\.AccountsControl$'
    '^Microsoft\.AsyncTextService$'
    '^Microsoft\.BioEnrollment$'
    '^Microsoft\.CredDialogHost$'
    '^Microsoft\.LockApp$'
    '^Microsoft\.Win32WebViewHost$'
    '^Microsoft\.Windows\.Apprep\.ChxApp$'
    '^Microsoft\.Windows\.CapturePicker$'
    '^Microsoft\.Windows\.CloudExperienceHost$'
    '^Microsoft\.Windows\.ContentDeliveryManager$'
    '^Microsoft\.Windows\.OOBENetworkCaptivePortal$'
    '^Microsoft\.Windows\.OOBENetworkConnectionFlow$'
    '^Microsoft\.Windows\.PinningConfirmationDialog$'
    '^Microsoft\.Windows\.Search$'
    '^Microsoft\.(Windows\.)?SecHealthUI$'
    '^Microsoft\.Windows\.SecureAssessmentBrowser$'
    '^Microsoft\.Windows\.ShellExperienceHost$'
    '^Microsoft\.Windows\.StartMenuExperienceHost$'
    '^Microsoft\.Windows\.XGpuEjectDialog$'
    '^MicrosoftWindows\.Client\.CBS$'
    '^MicrosoftWindows\.UndockedDevKit$'
    '^NcsiUwpApp$'
    '^Windows\.CBSPreview$'
    '^Windows\.PrintDialog$'
    '^InputApp$'
    '^windows\.immersivecontrolpanel$'
)

function Test-KeepAppx {
    param([string]$Name)
    foreach ($pattern in $script:KeepAppx) {
        if ($Name -match $pattern) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------------
# 1. APPX: remove every removable non-system package that is not in the keep list.
# ---------------------------------------------------------------------------
try {
    Import-Module Appx -ErrorAction Stop
    $appxAvailable = $true
}
catch {
    $appxAvailable = $false
    Add-Failure "Appx module unavailable: $($_.Exception.Message)"
}

$beforeSnapshot = Get-Snapshot
Write-Report ("SNAPSHOT before: appx={0} services={1} tasks={2} processes={3} startup={4} ram_used={5}GB disk_free={6}GB" -f `
    $beforeSnapshot.AppxPackages, $beforeSnapshot.RunningServices, $beforeSnapshot.EnabledTasks, `
    $beforeSnapshot.Processes, $beforeSnapshot.StartupItems, $beforeSnapshot.RamUsedGB, $beforeSnapshot.DiskFreeGB)

if ($appxAvailable) {
    $before = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
        Sort-Object PackageFullName -Unique)
    Write-Report ("APPX before: {0} packages" -f $before.Count)

    $removed = 0
    foreach ($package in $before) {
        if ($package.IsFramework) { continue }
        if (Test-KeepAppx $package.Name) { continue }
        if ($package.NonRemovable) {
            $nonRemovableAppx.Add($package.Name)
            continue
        }

        try {
            Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
            $removed++
            Write-Report ("  [removed] {0}" -f $package.Name)
        }
        catch {
            try {
                Remove-AppxPackage -Package $package.PackageFullName -ErrorAction Stop
                $removed++
                Write-Report ("  [removed-current-user] {0}" -f $package.Name)
            }
            catch {
                $message = $_.Exception.Message
                if ($message -match 'cannot be uninstalled|part of Windows|non-removable|0x80073CFA|0x80073CF9|0x80070005|Access is denied') {
                    $protectedAppx.Add($package.Name)
                    Write-Report "  [protected-appx] $($package.Name) - $message"
                }
                else {
                    Add-Failure ("appx remove {0}: {1}" -f $package.Name, $message)
                }
            }
        }
    }

    $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
    foreach ($package in $provisioned) {
        if ((Test-KeepAppx $package.DisplayName) -or (Test-KeepAppx $package.PackageName)) { continue }

        try {
            Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null
            Write-Report ("  [deprovisioned] {0}" -f $package.DisplayName)
        }
        catch {
            $message = $_.Exception.Message
            # Edge is a system component and its provisioned package cannot be
            # deprovisioned on Windows Server; treat it as protected, not a failure.
            $isEdge = $package.PackageName -match '^Microsoft\.MicrosoftEdge' -or $package.DisplayName -match 'Microsoft Edge'
            if ($isEdge -or $message -match 'cannot be uninstalled|part of Windows|non-removable|0x80073CFA|0x80073CF9|0x80070005|Access is denied') {
                $protectedAppx.Add($package.DisplayName)
                Write-Report "  [protected-appx] $($package.DisplayName) - $message"
            }
            else {
                Add-Failure ("appx deprovision {0}: {1}" -f $package.DisplayName, $message)
            }
        }
    }

    $after = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
        Sort-Object PackageFullName -Unique)
    $remaining = @($after | Where-Object {
        -not $_.IsFramework -and -not $_.NonRemovable -and
        -not (Test-KeepAppx $_.Name) -and ($protectedAppx -notcontains $_.Name)
    })

    Write-Report ("APPX after: {0} packages, removed {1}, remaining non-keep {2}" -f $after.Count, $removed, $remaining.Count)
    foreach ($package in $remaining) {
        Add-Failure ("appx remains: {0}" -f $package.Name)
    }

    $provisionedAfter = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
        Where-Object {
            -not (Test-KeepAppx $_.DisplayName) -and -not (Test-KeepAppx $_.PackageName) -and
            ($protectedAppx -notcontains $_.DisplayName)
        })
    foreach ($package in $provisionedAfter) {
        Add-Failure ("provisioned remains: {0}" -f $package.DisplayName)
    }
}

# ---------------------------------------------------------------------------
# 2. OneDrive + Teams leftovers.
# ---------------------------------------------------------------------------
$oneDriveSetup = @(
    "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"
    "$env:SystemRoot\System32\OneDriveSetup.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if ($oneDriveSetup) {
    Start-Process -FilePath $oneDriveSetup -ArgumentList "/uninstall" -Wait -NoNewWindow -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    Write-Report "  [uninstalled] OneDrive"
}

Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

$oneDrivePaths = @(
    "$env:ProgramFiles\Microsoft OneDrive"
    "${env:ProgramFiles(x86)}\Microsoft OneDrive"
    "$env:ProgramData\Microsoft OneDrive"
    "$env:LOCALAPPDATA\Microsoft\OneDrive"
)
foreach ($path in $oneDrivePaths) {
    if (Test-Path $path) {
        Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue
        Write-Report "  [removed] $path"
    }
}

Get-Process | Where-Object { $_.Name -match '^(Teams|ms-teams)$' } |
    Stop-Process -Force -ErrorAction SilentlyContinue

$teamsPaths = @(
    "$env:ProgramFiles\Microsoft Teams"
    "${env:ProgramFiles(x86)}\Microsoft Teams"
    "$env:ProgramData\Microsoft\Teams"
    "$env:LOCALAPPDATA\Microsoft\Teams"
    "$env:APPDATA\Microsoft\Teams"
)
foreach ($path in $teamsPaths) {
    if (Test-Path $path) {
        Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue
        Write-Report "  [removed] $path"
    }
}

# Edge browser profile data. WebView2 data lives elsewhere and is preserved.
$edgeDataPaths = @(
    "$env:ProgramData\Microsoft\Edge"
    "$env:LOCALAPPDATA\Microsoft\Edge"
)
foreach ($path in $edgeDataPaths) {
    if (Test-Path $path) {
        Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue
        Write-Report "  [removed] $path"
    }
}

# Remove leftover OneDrive/Teams registry keys. Edge/WebView2 keys are left alone.
$leftoverKeys = @(
    "HKCU:\Software\Microsoft\OneDrive"
    "HKLM:\SOFTWARE\Microsoft\OneDrive"
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\OneDrive"
    "HKCU:\Software\Microsoft\Teams"
    "HKLM:\SOFTWARE\Microsoft\Teams"
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Teams"
)
foreach ($key in $leftoverKeys) {
    if (Test-Path $key) {
        Remove-Item $key -Recurse -Force -ErrorAction SilentlyContinue
        Write-Report "  [registry removed] $key"
    }
}

# Remove OneDrive/Teams/Edge/Cortana/Google Update startup entries.
$runKeys = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"
    "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
)
foreach ($key in $runKeys) {
    if (-not (Test-Path $key)) { continue }
    $properties = (Get-ItemProperty $key -ErrorAction SilentlyContinue).PSObject.Properties
    foreach ($property in $properties) {
        if ($property.Name -match '^(OneDrive|Teams|Cortana|MicrosoftEdgeAutoLaunch|MicrosoftEdgeUpdate|GoogleUpdate)') {
            Remove-ItemProperty -Path $key -Name $property.Name -ErrorAction SilentlyContinue
            Write-Report "  [startup removed] $key\$($property.Name)"
        }
    }
}

$startupDirs = @(
    "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp"
    "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup"
)
foreach ($dir in $startupDirs) {
    Get-ChildItem $dir -Filter *.lnk -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'OneDrive|Teams|Cortana|Edge|GoogleUpdate' } |
        ForEach-Object {
            Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
            Write-Report "  [startup removed] $($_.FullName)"
        }
}

# ---------------------------------------------------------------------------
# 3. Services. Do not touch RDP, networking, audio, Defender, firewall, WMI,
#    event log, task scheduler, crypto, installer, or core RPC services.
# ---------------------------------------------------------------------------
$services = @(
    @{ Name = "wuauserv";          Why = "Windows Update" }
    @{ Name = "UsoSvc";            Why = "Update Orchestrator" }
    @{ Name = "DoSvc";             Why = "Delivery Optimization" }
    @{ Name = "DiagTrack";         Why = "Telemetry" }
    @{ Name = "dmwappushservice";  Why = "Telemetry WAP push" }
    @{ Name = "InventorySvc";      Why = "Inventory telemetry" }
    @{ Name = "PcaSvc";            Why = "Program Compatibility Assistant" }
    @{ Name = "SysMain";           Why = "Superfetch" }
    @{ Name = "StorSvc";           Why = "Storage Service" }
    @{ Name = "WSearch";           Why = "Windows Search indexing" }
    @{ Name = "WerSvc";            Why = "Windows Error Reporting" }
    @{ Name = "DPS";               Why = "Diagnostic Policy Service" }
    @{ Name = "WdiServiceHost";    Why = "Diagnostic Service Host" }
    @{ Name = "WdiSystemHost";     Why = "Diagnostic System Host" }
    @{ Name = "DsmSvc";            Why = "Device Setup Manager" }
    @{ Name = "Spooler";           Why = "Print Spooler" }
    @{ Name = "Fax";               Why = "Fax" }
    @{ Name = "MapsBroker";        Why = "Downloaded Maps Manager" }
    @{ Name = "RetailDemo";        Why = "Retail demo" }
    @{ Name = "PhoneSvc";          Why = "Phone service" }
    @{ Name = "TabletInputService"; Why = "Touch keyboard/pen" }
    @{ Name = "lfsvc";             Why = "Geolocation" }
    @{ Name = "WMPNetworkSvc";     Why = "Media Player network sharing" }
    @{ Name = "wisvc";             Why = "Windows Insider" }
    @{ Name = "icssvc";            Why = "Mobile hotspot" }
    @{ Name = "WbioSrvc";          Why = "Biometric" }
    @{ Name = "SCardSvr";          Why = "Smart Card" }
    @{ Name = "ScDeviceEnum";      Why = "Smart Card enumeration" }
    @{ Name = "SCPolicySvc";       Why = "Smart Card policy" }
    @{ Name = "WiaRpc";            Why = "Windows Image Acquisition" }
    @{ Name = "stisvc";            Why = "Still Image Service" }
    @{ Name = "bthserv";           Why = "Bluetooth" }
    @{ Name = "BTAGService";       Why = "Bluetooth audio" }
    @{ Name = "BthAvctpSvc";       Why = "Bluetooth AVCTP" }
    @{ Name = "BluetoothUserService"; Why = "Bluetooth user service" }
    @{ Name = "SSDPSRV";           Why = "SSDP discovery" }
    @{ Name = "upnphost";          Why = "UPnP device host" }
    @{ Name = "fdPHost";           Why = "Function Discovery Provider Host" }
    @{ Name = "FDResPub";          Why = "Function Discovery Resource Publication" }
    @{ Name = "TrkWks";            Why = "Distributed Link Tracking" }
    @{ Name = "NetTcpPortSharing"; Why = "WCF port sharing" }
    @{ Name = "RemoteAccess";      Why = "Routing and Remote Access" }
    @{ Name = "SharedAccess";      Why = "Internet Connection Sharing" }
    @{ Name = "WwanSvc";           Why = "Mobile broadband" }
    @{ Name = "seclogon";          Why = "Secondary Logon" }
    @{ Name = "RemoteRegistry";    Why = "Remote Registry" }
    @{ Name = "XblAuthManager";    Why = "Xbox auth" }
    @{ Name = "XblGameSave";       Why = "Xbox game save" }
    @{ Name = "XboxNetApiSvc";     Why = "Xbox networking" }
    @{ Name = "XboxGipSvc";        Why = "Xbox accessory" }
    @{ Name = "docker";            Why = "Docker engine" }
    @{ Name = "com.docker.service"; Why = "Docker Desktop" }
    @{ Name = "edgeupdate";        Why = "Edge updater" }
    @{ Name = "edgeupdatem";       Why = "Edge updater" }
    @{ Name = "MicrosoftEdgeUpdateService"; Why = "Edge updater" }
    @{ Name = "gupdate";           Why = "Google Update" }
    @{ Name = "gupdatem";          Why = "Google Update" }
)

$disabledServices = New-Object System.Collections.Generic.List[string]
foreach ($entry in $services) {
    $service = Get-Service -Name $entry.Name -ErrorAction SilentlyContinue
    if (-not $service) {
        Write-Report "  [not installed] $($entry.Name)"
        continue
    }

    # Stop may fail for per-user services (e.g. TabletInputService); disabling
    # the startup type is still enough, so record it and carry on.
    $stopError = $null
    if ($service.Status -ne "Stopped") {
        try {
            Stop-Service -Name $entry.Name -Force -ErrorAction Stop
        }
        catch {
            $stopError = $_.Exception.Message
        }
    }

    try {
        Set-Service -Name $entry.Name -StartupType Disabled -ErrorAction Stop
        $disabledServices.Add($entry.Name)
        if ($stopError) {
            $partialServices.Add($entry.Name)
            Write-Report "  [disabled] $($entry.Name) - $($entry.Why) (stop deferred: $stopError)"
        }
        else {
            Write-Report "  [disabled] $($entry.Name) - $($entry.Why)"
        }
        continue
    }
    catch {
        $setError = $_.Exception.Message
    }

    # Some services (e.g. Delivery Optimization) reject Set-Service even when
    # running as admin. Fall back to the service registry Start value (4 = Disabled).
    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$($entry.Name)"
    if (Test-Path $serviceKey) {
        try {
            Set-ItemProperty -Path $serviceKey -Name Start -Value 4 -Force -ErrorAction Stop
            $protectedServices.Add($entry.Name)
            Write-Report "  [registry-disabled] $($entry.Name) - $($entry.Why) (Start=4; Set-Service: $setError)"
            continue
        }
        catch {
            Add-Failure ("service {0}: {1}" -f $entry.Name, $_.Exception.Message)
            continue
        }
    }
    Add-Failure ("service {0}: {1}" -f $entry.Name, $setError)
}

# WaaSMedicSvc is protected; set registry Start=4 and do not hard-fail if it stays running.
if (Get-Service -Name WaaSMedicSvc -ErrorAction SilentlyContinue) {
    Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\WaaSMedicSvc" -Name Start -Value 4 -Force -ErrorAction SilentlyContinue
    Write-Report "  [registry] WaaSMedicSvc Start=4"
}

# Defender real-time is disabled by the image baseline; enforce it and verify later.
try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    if ($mp.RealTimeProtectionEnabled) {
        Set-MpPreference -DisableRealtimeMonitoring $true -ErrorAction Stop
        Write-Report "  [defender] real-time protection disabled"
    }
    else {
        Write-Report "  [defender] real-time protection already disabled"
    }
}
catch {
    Write-Report "  [defender] unable to change: $($_.Exception.Message)"
}

# ---------------------------------------------------------------------------
# 4. Scheduled tasks: disable every task under telemetry/update/consumer paths.
# ---------------------------------------------------------------------------
$taskPaths = @(
    '\'
    '\Microsoft\Windows\Application Experience\'
    '\Microsoft\Windows\ApplicationData\'
    '\Microsoft\Windows\Autochk\'
    '\Microsoft\Windows\Chkdsk\'
    '\Microsoft\Windows\Customer Experience Improvement Program\'
    '\Microsoft\Windows\Data Integrity Scan\'
    '\Microsoft\Windows\Defrag\'
    '\Microsoft\Windows\Diagnosis\'
    '\Microsoft\Windows\DiskCleanup\'
    '\Microsoft\Windows\DiskDiagnostic\'
    '\Microsoft\Windows\DiskFootprint\'
    '\Microsoft\Windows\Feedback\'
    '\Microsoft\Windows\InstallService\'
    '\Microsoft\Windows\Maintenance\'
    '\Microsoft\Windows\Maps\'
    '\Microsoft\Windows\PI\'
    '\Microsoft\Windows\Power Efficiency Diagnostics\'
    '\Microsoft\Windows\Speech\'
    '\Microsoft\Windows\UpdateOrchestrator\'
    '\Microsoft\Windows\WaaSMedic\'
    '\Microsoft\Windows\Windows Error Reporting\'
    '\Microsoft\Windows\WindowsUpdate\'
    '\Microsoft\Windows\Windows Defender\'
    '\Microsoft\Windows\CloudExperienceHost\'
    '\Microsoft\Windows\Flighting\OneSettings\'
    '\Microsoft\Windows\Work Folders\'
    '\Microsoft\Windows\WwanSvc\'
    '\Microsoft\Windows\WCM\'
    '\Microsoft\Windows\WlanSvc\'
    '\Microsoft\Windows\Printing\'
    '\Microsoft\Windows\BrokerInfrastructure\'
    '\Microsoft\Windows\capabilityaccessmanager\'
    '\Microsoft\Windows\AccountHealth\'
    '\Microsoft\Windows\MemoryDiagnostic\'
    '\Microsoft\Windows\WindowsAI\'
    '\Microsoft\Azure\Security\'
    '\Microsoft\VisualStudio\Updates\'
    '\Microsoft\XblGameSave\'
    '\Microsoft\Windows\Location\'
    '\Microsoft\Windows\Media Center\'
    '\Microsoft\Windows\Windows Media Sharing\'
    '\Microsoft\Windows\Sysmain\'
    '\Microsoft\Windows\Server Manager\'
)

foreach ($path in $taskPaths) {
    $tasks = @(Get-ScheduledTask -TaskPath $path -ErrorAction SilentlyContinue)
    foreach ($task in $tasks) {
        $taskId = "$($task.TaskPath)$($task.TaskName)"
        if ($keepTasks -contains $taskId) {
            Write-Report "  [kept] $taskId - runner infrastructure"
            continue
        }
        if ($task.State -eq "Disabled") { continue }
        try {
            Disable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop | Out-Null
            Write-Report "  [task disabled] $taskId"
        }
        catch {
            $message = $_.Exception.Message

            if ($message -match 'currently running|0x80041326') {
                Stop-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction SilentlyContinue
                try {
                    Disable-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction Stop | Out-Null
                    Write-Report "  [task disabled] $taskId (after stop)"
                    continue
                }
                catch {
                    $message = $_.Exception.Message
                }
            }

            if ($message -match 'Access is denied|0x80070005|denied') {
                & schtasks.exe /Change /TN "$taskId" /DISABLE 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Report "  [task disabled] $taskId (via schtasks)"
                }
                else {
                    $protectedTasks.Add($taskId)
                    Write-Report "  [protected] $taskId - left enabled; its update/telemetry service is disabled"
                }
            }
            else {
                Add-Failure ("task {0}: {1}" -f $taskId, $message)
            }
        }
    }
}

# ---------------------------------------------------------------------------
# 5. Telemetry / consumer / update policies.
# ---------------------------------------------------------------------------
$policyValues = @(
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableWindowsConsumerFeatures"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableSoftLanding"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableCloudOptimizedContent"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableConsumerAccountStateContent"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"; Name = "EnableActivityFeed"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"; Name = "PublishUserActivities"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System"; Name = "UploadUserActivities"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search"; Name = "AllowCortana"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search"; Name = "DisableWebSearch"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search"; Name = "ConnectedSearchUseWeb"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer"; Name = "DisableSearchBoxSuggestions"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR"; Name = "AllowGameDVR"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching"; Name = "SearchOrderConfig"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy"; Name = "LetAppsRunInBackground"; Value = 2 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection"; Name = "AllowTelemetry"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection"; Name = "AllowDeviceNameInTelemetry"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection"; Name = "DoNotShowFeedbackNotifications"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection"; Name = "AllowTelemetry"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU"; Name = "NoAutoUpdate"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU"; Name = "AUOptions"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"; Name = "DoNotConnectToWindowsUpdateInternetLocations"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"; Name = "DisableWindowsUpdateAccess"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive"; Name = "DisableFileSyncNGSC"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\LocationAndSensors"; Name = "DisableLocation"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\LocationAndSensors"; Name = "DisableSensors"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting"; Name = "Disabled"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting"; Name = "Disabled"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat"; Name = "AITEnable"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat"; Name = "DisableInventory"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppCompat"; Name = "DisableUAR"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization"; Name = "NoLockScreenCamera"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization"; Name = "NoLockScreenSlideshow"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableWindowsSpotlightFeatures"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"; Name = "DisableThirdPartySuggestions"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer"; Name = "NoUseStoreOpenWith"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Feeds"; Name = "EnableFeeds"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Messaging"; Name = "AllowMessageSync"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\HandwritingErrorReports"; Name = "PreventHandwritingErrorReports"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\TabletPC"; Name = "PreventHandwritingErrorReports"; Value = 1 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search"; Name = "AllowSearchToUseLocation"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search"; Name = "EnableDynamicContentInWSB"; Value = 0 }
    @{ Path = "HKLM:\SOFTWARE\Microsoft\PolicyManager\default\ApplicationManagement\AllowGameDVR"; Name = "value"; Value = 0 }
)

foreach ($item in $policyValues) {
    try {
        Set-RegValue $item.Path $item.Name $item.Value
        Write-Report "  [policy] $($item.Path)\$($item.Name)=$($item.Value)"
    }
    catch {
        Add-Failure ("policy {0}\{1}: {2}" -f $item.Path, $item.Name, $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------------
# 6. Optional features that are not needed on an RDP runner.
# ---------------------------------------------------------------------------
$features = @(
    "Internet-Explorer-Optional-amd64"
    "MicrosoftWindowsPowerShellV2"
    "MicrosoftWindowsPowerShellV2Root"
    "WorkFolders-Client"
    "SMB1Protocol"
    "TelnetClient"
    "TFTP-Client"
    "Simple-TCPIP"
    "SNMP"
    "WMISnmpProvider"
    "FaxService"
    "Windows-Server-Migration"
)

foreach ($feature in $features) {
    $state = Get-WindowsOptionalFeature -Online -FeatureName $feature -ErrorAction SilentlyContinue
    if (-not $state) {
        Write-Report "  [feature not present] $feature"
        continue
    }
    if ($state.State -eq "Enabled" -or $state.State -eq "EnablePending") {
        try {
            Disable-WindowsOptionalFeature -Online -FeatureName $feature -NoRestart -ErrorAction Stop | Out-Null
            Write-Report "  [feature disabled] $feature"
        }
        catch {
            Add-Failure ("feature {0}: {1}" -f $feature, $_.Exception.Message)
        }
    }
    else {
        Write-Report "  [feature already off] $feature ($($state.State))"
    }
}

# ---------------------------------------------------------------------------
# 7. Temp/cache cleanup (does not touch user data).
# ---------------------------------------------------------------------------
$tempPaths = @(
    "$env:SystemRoot\Temp"
    "$env:TEMP"
    "$env:ProgramData\Microsoft\Windows\WER"
    "$env:SystemRoot\SoftwareDistribution\Download"
)
foreach ($path in $tempPaths) {
    if (-not (Test-Path $path)) { continue }
    Get-ChildItem $path -Force -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Write-Report "  [cleaned] $path"
}

# ---------------------------------------------------------------------------
# 8. HARD VERIFICATION. Fail the step if any targeted item is still enabled.
# ---------------------------------------------------------------------------
Write-Report "VERIFY services:"
foreach ($name in $disabledServices) {
    $svc = Get-CimInstance Win32_Service -Filter "Name='$name'" -ErrorAction SilentlyContinue
    if (-not $svc) { continue }
    $isPartial = $partialServices -contains $name
    if ($svc.StartMode -ne "Disabled" -or (-not $isPartial -and $svc.State -ne "Stopped")) {
        Add-Failure ("service {0} state={1} start={2}" -f $name, $svc.State, $svc.StartMode)
    }
    elseif ($isPartial) {
        Write-Report "  [partial] $name state=$($svc.State) start=$($svc.StartMode) - stops at next logon/reboot"
    }
}
foreach ($name in $protectedServices) {
    $start = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$name" -Name Start -ErrorAction SilentlyContinue).Start
    if ($start -ne 4) {
        Add-Failure ("service {0} registry Start={1} expected 4" -f $name, $start)
    }
    else {
        Write-Report "  [registry] $name Start=4 - disabled at next boot"
    }
}

Write-Report "VERIFY WaaSMedicSvc:"
$waas = Get-Service -Name WaaSMedicSvc -ErrorAction SilentlyContinue
if ($waas -and $waas.Status -eq "Running") {
    Write-Report "  [protected] WaaSMedicSvc is running; Start=4 is set and update services/policies are disabled"
}
elseif ($waas) {
    Write-Report "  [ok] WaaSMedicSvc status=$($waas.Status)"
}

Write-Report "VERIFY tasks:"
foreach ($path in $taskPaths) {
    $tasks = @(Get-ScheduledTask -TaskPath $path -ErrorAction SilentlyContinue)
    foreach ($task in $tasks) {
        if ($task.State -ne "Disabled") {
            $taskId = "$($task.TaskPath)$($task.TaskName)"
            if ($keepTasks -contains $taskId) {
                Write-Report "  [kept] $taskId state=$($task.State) - runner infrastructure"
                continue
            }
            if ($protectedTasks -contains $taskId) {
                Write-Report "  [protected] $taskId state=$($task.State) - neutralized by disabled service/policy"
            }
            else {
                Add-Failure ("task {0} state={1}" -f $taskId, $task.State)
            }
        }
    }
}

Write-Report "VERIFY features:"
foreach ($feature in $features) {
    $state = Get-WindowsOptionalFeature -Online -FeatureName $feature -ErrorAction SilentlyContinue
    if (-not $state) { continue }
    if ($state.State -eq "Enabled" -or $state.State -eq "EnablePending") {
        Add-Failure ("feature {0} state={1}" -f $feature, $state.State)
    }
}

Write-Report "VERIFY registry:"
foreach ($check in $policyValues) {
    $actual = (Get-ItemProperty -Path $check.Path -Name $check.Name -ErrorAction SilentlyContinue).$($check.Name)
    if ($actual -ne $check.Value) {
        Add-Failure ("registry {0}\{1}={2} expected {3}" -f $check.Path, $check.Name, $actual, $check.Value)
    }
}

Write-Report "VERIFY Defender:"
$mp = $null
for ($i = 0; $i -lt 10; $i++) {
    $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue
    if (-not $mp -or -not $mp.RealTimeProtectionEnabled) { break }
    Start-Sleep -Seconds 2
}
if ($mp -and $mp.RealTimeProtectionEnabled) {
    Add-Failure "Defender real-time protection is still enabled"
}
else {
    Write-Report "  [ok] Defender real-time is disabled"
}

Write-Report "VERIFY processes:"
$badProcesses = @(Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^(OneDrive|Teams|ms-teams|msedge|firefox)$' })
foreach ($process in $badProcesses) {
    Add-Failure ("process remains: {0} pid={1}" -f $process.Name, $process.Id)
}
if ($badProcesses.Count -eq 0) {
    Write-Report "  [ok] no OneDrive/Teams/Edge/Firefox process"
}

Write-Report "VERIFY startup:"
$badStartup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'OneDrive|Teams|Cortana|Edge|GoogleUpdate' })
foreach ($item in $badStartup) {
    Add-Failure ("startup remains: {0} -> {1}" -f $item.Name, $item.Command)
}
if ($badStartup.Count -eq 0) {
    Write-Report "  [ok] no targeted startup entries"
}

Write-Report "VERIFY browser paths:"
$badPaths = @(@(
    "$env:ProgramFiles\Microsoft\Edge\Application"
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application"
    "$env:ProgramFiles\Mozilla Firefox"
    "${env:ProgramFiles(x86)}\Mozilla Firefox"
    "C:\SeleniumWebDrivers\EdgeDriver"
    "C:\SeleniumWebDrivers\GeckoDriver"
) | Where-Object { $_ -and (Test-Path $_) })
foreach ($path in $badPaths) {
    Add-Failure ("path remains: {0}" -f $path)
}
if ($badPaths.Count -eq 0) {
    Write-Report "  [ok] Edge/Firefox paths removed"
}

Write-Report "VERIFY OneDrive/Teams paths:"
$leftoverAppPaths = @(@($oneDrivePaths + $teamsPaths) | Where-Object { Test-Path $_ })
foreach ($path in $leftoverAppPaths) {
    Add-Failure ("path remains: {0}" -f $path)
}
if ($leftoverAppPaths.Count -eq 0) {
    Write-Report "  [ok] OneDrive/Teams paths removed"
}

# ---------------------------------------------------------------------------
# 9. Report.
# ---------------------------------------------------------------------------
$afterSnapshot = Get-Snapshot
Write-Report ("SNAPSHOT after: appx={0} services={1} tasks={2} processes={3} startup={4} ram_used={5}GB disk_free={6}GB" -f `
    $afterSnapshot.AppxPackages, $afterSnapshot.RunningServices, $afterSnapshot.EnabledTasks, `
    $afterSnapshot.Processes, $afterSnapshot.StartupItems, $afterSnapshot.RamUsedGB, $afterSnapshot.DiskFreeGB)

$beforeSnapshot | ConvertTo-Json | Set-Content -Path "$reportDir\before.json" -Encoding UTF8
$afterSnapshot | ConvertTo-Json | Set-Content -Path "$reportDir\after.json" -Encoding UTF8

if ($nonRemovableAppx.Count -gt 0) {
    Write-Report ("Non-removable Appx left installed: {0}" -f ($nonRemovableAppx -join ", "))
}
if ($protectedAppx.Count -gt 0) {
    Write-Report ("Protected Appx left installed: {0}" -f ($protectedAppx -join ", "))
}
if ($protectedTasks.Count -gt 0) {
    Write-Report ("Protected scheduled tasks left enabled: {0}" -f ($protectedTasks -join ", "))
}

if ($failures.Count -eq 0) {
    Write-Report "FULL DEBLOAT COMPLETE."
}

$report | Set-Content -Path "$reportDir\report.txt" -Encoding UTF8

if ($env:GITHUB_STEP_SUMMARY) {
    # Prefer the true pre-debloat baseline captured in step 02. Fall back to
    # the snapshot taken at the start of this script.
    $baseline = $null
    $baselinePath = Join-Path $reportDir "baseline.json"
    if (Test-Path $baselinePath) {
        try {
            $baseline = Get-Content $baselinePath -Raw -ErrorAction Stop | ConvertFrom-Json
        }
        catch {
            $baseline = $null
        }
    }

    function Get-BaselineValue {
        param($Object, [string]$Name, $Fallback)
        if ($Object -and $null -ne $Object.$Name) { return $Object.$Name }
        return $Fallback
    }

    $beforeAppx     = Get-BaselineValue $baseline "AppxPackages" $beforeSnapshot.AppxPackages
    $beforeServices = Get-BaselineValue $baseline "RunningServices" $beforeSnapshot.RunningServices
    $beforeTasks    = Get-BaselineValue $baseline "EnabledTasks" $beforeSnapshot.EnabledTasks
    $beforeProcs    = Get-BaselineValue $baseline "Processes" $beforeSnapshot.Processes
    $beforeStartup  = Get-BaselineValue $baseline "StartupItems" $beforeSnapshot.StartupItems
    $beforeRam      = Get-BaselineValue $baseline "RamUsedGB" $beforeSnapshot.RamUsedGB
    $beforeDisk     = Get-BaselineValue $baseline "DiskFreeGB" $beforeSnapshot.DiskFreeGB
    $beforeRtp      = Get-BaselineValue $baseline "DefenderRtp" $beforeSnapshot.DefenderRtp
    $beforeLabel    = if ($baseline) { "Baseline (step 02)" } else { "Before 06B" }

    $snapshotTable = @(
        ""
        "## Debloat before/after (measured)"
        ""
        "| Metric | $beforeLabel | After full debloat |"
        "|---|---|---|"
        "| Appx packages | $beforeAppx | $($afterSnapshot.AppxPackages) |"
        "| Running services | $beforeServices | $($afterSnapshot.RunningServices) |"
        "| Enabled scheduled tasks | $beforeTasks | $($afterSnapshot.EnabledTasks) |"
        "| Processes | $beforeProcs | $($afterSnapshot.Processes) |"
        "| Startup items | $beforeStartup | $($afterSnapshot.StartupItems) |"
        "| RAM used | $beforeRam GB | $($afterSnapshot.RamUsedGB) GB |"
        "| Disk C: free | $beforeDisk GB | $($afterSnapshot.DiskFreeGB) GB |"
        "| Defender real-time | $beforeRtp | $($afterSnapshot.DefenderRtp) |"
    ) -join "`n"
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $snapshotTable -Encoding utf8

    $summary = @(
        ""
        "## Full debloat report"
        ""
        '```'
        ($report -join "`n")
        '```'
    ) -join "`n"
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8
}

if ($failures.Count -gt 0) {
    throw "Full debloat incomplete: $($failures.Count) failure(s). See C:\debloat\report.txt"
}

# Native commands (e.g. schtasks.exe on protected tasks) can leave a non-zero
# $LASTEXITCODE even when every check passed. Force a clean process exit so the
# CI step reports success instead of "Process completed with exit code 1".
$global:LASTEXITCODE = 0
exit 0
