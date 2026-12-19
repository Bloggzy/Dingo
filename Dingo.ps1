<#
.SYNOPSIS
    Sets up a fresh Windows 11 machine for DFIR work: settings, debloat, and tools.
.DESCRIPTION
    Dingo does three jobs. It changes Windows settings to suit an analyst, such as
    UTC time, ISO dates, shown file extensions and shown hidden files. It removes
    Windows clutter, such as Widgets, Copilot, Bing in Start, OneDrive and the Edge
    promotions. It installs the core tool set and wires it in, with Start menu and
    Desktop shortcuts, file associations, and a PATH entry for the command-line
    tools.

    Every setting is read before it is written, so a card always shows what the
    machine is doing now, not what Dingo hopes. Nothing is applied until it is
    selected, every change is verified afterwards, and all but one are reversible.

    Dingo starts without elevation and stays that way. The window and every
    account setting run as the signed-in user, so HKCU writes land in the profile
    that is on screen. Only the computer-wide parts are handed to a short-lived
    elevated worker, which is given a written plan, runs it, and writes back what
    it did. Tools come from winget, from an author's own GitHub release, or from
    an author's own install script pinned to a revision and a hash.

    The whole program is this one file. It needs nothing but the Windows
    PowerShell 5.1 that Windows 11 already ships.

    Run it with no options to open the window. Every switch below is for the
    command line; the last few are internal and are never typed by hand.
.EXAMPLE
    Start-Dingo.cmd

    Opens the window. This is the usual way to run Dingo.
.EXAMPLE
    Start-Dingo.cmd -WhatIf

    Prints the plan and changes nothing.
.EXAMPLE
    Start-Dingo.cmd -Apply -Include tweaks,tools

    Applies everything: the Windows settings and the tools.
.EXAMPLE
    Start-Dingo.cmd -Apply -Include tools -Exclude tool-eztools

    Installs every tool but one.
.NOTES
    Do not use "Run as administrator". Dingo asks for approval itself, and only
    for the changes that need it. Every run is written to the Logs folder, and
    -RecoveryReport reports any change that started without recording that it
    finished.
.LINK
    https://github.com/Bloggzy/Dingo
#>

# The help above has to be the first thing in the file, and a blank line has to
# follow it. A #requires line placed first makes Get-Help ignore the whole block
# and print only the syntax, and no blank line after it swallows this line.
#requires -version 5.1

# MAP OF THIS FILE
# The parts are in this order. Search for the name after each part to find its
# start. Names are used, not line numbers, because line numbers change on edits.
#
#  1. Parameters, start-up, single instance, the window launcher  param(
#  2. Admin and managed-device checks                             Test-IsAdministrator
#  3. Log, journal, recovery report, result objects               Initialize-Log
#  4. Language, region, date and time choice tables               Get-DateTimeFormatChoices
#  5. Building blocks for one setting (entries, tabs, cards)      New-Entry
#  6. Options file: tools folder, installed-tools mode            Get-JsonField
#  7. Tool catalog: built-in list and Tools.json                  Get-BuiltInToolCatalog
#  8. Winget, downloads, free space, winget repair                Get-WingetPath
#  9. Find installed tools and check versions                     Get-UninstallEntry
# 10. Installers, one per tool kind
#       winget                                                    Install-WingetPackage
#       install script                                            Install-ScriptPackage
#       GitHub release                                            Install-GitHubReleasePackage
#       MEGA download page                                        Install-MegaPagePackage
#       Python venv                                               Install-PythonVenvPackage
# 11. Tool extras: PATH, shims, shortcuts, file associations      Send-EnvironmentChange
# 12. THE TWEAK LIST: every tweak card is defined here            Get-Settings
# 13. Tweak helpers: registry, Terminal, Widgets, folder view,
#     M365 Copilot, services, Defender samples                    Test-SettingHasScope
# 14. Language, region, time, and display-language packs          Get-IsoTimeSetting
# 15. Read and change each setting kind (*KindState, *KindPart)   Get-RegistryKindState
# 16. Apply plan and the elevated admin worker                    New-ApplyPlan
# 17. Command-line help and output                                Write-CliStatus
# 18. Setting kind handlers and preflight checks                  Register-SettingHandler
# 19. MAIN SCRIPT: runs here. Command-line switches               [void](Initialize-DingoToolRoot)
# 20. Self-tests                                                  if ($SelfTest)
# 21. Command-line apply                                          if ($Apply -or
# 22. The window: XAML layout                                     [xml]$xaml
# 23. The window: card, tab and button code                       Set-ToolRootStatus
#
# To add a tool, change part 7. To add a tweak, change part 12. A tweak of a
# new kind also needs parts 15 and 18.

[CmdletBinding(PositionalBinding=$false)]
param(
    [switch]$SelfTest,
    [switch]$StateSelfTest,
    [switch]$UiSelfTest,
    # Renamed from -ApplyPreferred after 0.7.7. The switch is the verb, 'do it',
    # and -Include/-Exclude say what to do it to. The old name still binds so
    # existing scripts and shortcuts keep working.
    [Alias('ApplyPreferred')]
    [switch]$Apply,
    [switch]$WhatIf,
    [switch]$ListSettings,
    [switch]$RecoveryReport,
    [Alias('?','h')]
    [switch]$Help,
    [switch]$Version,
    [string[]]$Include,
    [string[]]$Exclude,
    [ValidateSet('Text','Json')][string]$OutputFormat = 'Text',
    [switch]$NoRestartExplorer,
    [switch]$MachineWorker,
    [switch]$ElevationBroker,
    [switch]$WpfHost,
    [switch]$FinalizeInternationalSettings,
    [string]$FinalizeFormatState,
    [string]$FinalizeLogonSession,
    [string]$PlanPath,
    [string]$ResultPath,
    [string]$WorkerLogPath,
    [string]$ProgressPath,
    [string]$CancelPath,
    [string]$TargetUserSid,
    [string]$ToolRoot,
    # What to do with a tool that is already installed. Empty means the saved
    # option, which is Update unless the Options tab says otherwise.
    [ValidateSet('Update','Keep')][string]$InstalledTools,
    [switch]$UpdateCheck,
    # The window starts the display-language download as soon as the card is
    # selected, in its own elevated process. LanguagePacks is the candidate
    # list, comma separated, best first.
    [switch]$EarlyLanguagePack,
    [string]$LanguagePacks,
    [Parameter(ValueFromRemainingArguments=$true)]
    [object[]]$UnexpectedArguments
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$script:LogFile = $null
# Where the elevated worker publishes what it is doing. Empty everywhere
# else, which makes every progress call below a no-op.
# Named apart from the -ProgressPath parameter on purpose: a script parameter
# lives in the script scope, so reusing the name here would wipe the value the
# elevated worker was started with.
$script:WorkerProgressPath = ''
# Named apart from the -CancelPath parameter for the same reason.
$script:WorkerCancelPath = ''
$script:WorkerStep = $null
$script:RemoveValue = '__REMOVE_VALUE__'
$script:LanguageChangePending = $false
$script:RegionChangedThisRun = $false
$script:InstanceMutex = $null
$script:PendingApply = $null
$script:ApplyInProgress = $false
$script:ApplyStopRequested = $false
$script:ApplyRestartExplorer = $false
$script:SettingHandlers = @{}
$script:DingoVersion = '0.8.23'
$script:DeviceIsManaged = $null
$script:ToolCatalogWarning = ''
$script:ToolCatalogCache = $null
# Where tools that carry no installer of their own are put. Every catalog path
# is written with the token below instead of a literal folder, so one option can
# move them all. Initialize-DingoToolRoot fills the token in.
$script:DefaultToolRoot = 'C:\DFIR\Tools'
$script:ToolRootToken = '%DINGO_TOOL_ROOT%'
$script:ToolRootVariableName = 'DINGO_TOOL_ROOT'
# Named apart from the -ToolRoot parameter on purpose: a script parameter lives
# in the script scope, so reusing the name here would wipe the value an elevated
# step was started with.
$script:ActiveToolRoot = $script:DefaultToolRoot
$script:ToolRootWarning = ''
$script:ToolRootRejected = $false
$script:ToolRootRejectMessage = ''
# Update: a tool that is already installed is updated when a newer version is
# out. Keep: it is left as it is. Initialize-DingoInstalledToolsMode fills it in.
$script:InstalledToolsMode = 'Update'
# What the background version check found, by tool id. Only the window fills it.
$script:ToolUpdateInfo = @{}
$script:ToolUpdateCheck = $null
# The display-pack install the window starts when the language card is
# selected. Only the window fills these.
$script:EarlyPack = $null
$script:EarlyPackDeclined = $false
$script:EarlyPackTried = @{}
# A folder inside the tools folder, so moving the tools folder moves this too.
$script:ShimDirectory = Join-Path $script:DefaultToolRoot 'bin'
# Only files carrying this marker are ever deleted, so a launcher someone wrote
# by hand in the same folder is left alone.
$script:ShimMarker = 'REM Written by Dingo. Safe to delete.'
$script:MachineEnvironmentSubKey = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
# Shortcuts go in the all-users locations, so they appear for every account on
# the VM and the elevated worker can write them in one place.
$script:StartMenuShortcutDirectory = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\DFIR Tools'
$script:DesktopShortcutDirectory = Join-Path $env:PUBLIC 'Desktop'
# Written into the shortcut comment. Only shortcuts carrying this are ever
# deleted, so one placed by hand or by an installer is left alone.
$script:ShortcutMarker = 'Created by Dingo. Safe to delete.'
# The taskbar pin card writes Microsoft's taskbar layout file here, and points
# the Start Layout policy at it. Dingo only ever removes the policy when it
# still points at this file.
$script:TaskbarLayoutPath = Join-Path $env:ProgramData 'Dingo\TaskbarLayout.xml'
$script:TaskbarPolicySubKey = 'SOFTWARE\Policies\Microsoft\Windows\Explorer'
# Dingo registers its own handler names so ownership is never in doubt. Only an
# extension pointing at a name starting with this is ever given back.
$script:AssociationProgIdPrefix = 'Dingo.'
# Whatever an extension pointed at before Dingo changed it is kept here, so
# turning the card off restores the old value rather than guessing.
$script:AssociationBackupSubKey = 'Software\Dingo\FileAssociations'
$automaticArguments = @(Get-Variable -Name args -ValueOnly -ErrorAction SilentlyContinue)
$script:UnexpectedArguments = @(@($UnexpectedArguments) + $automaticArguments | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) })

function Set-DingoConsoleVisible([bool]$Visible) {
    # The GUI has nothing to say to a console, so the launcher's console window
    # is hidden once the window opens, and shown again if anything fails. A
    # hidden console must never be the only place an error message appears.
    try {
        if (-not ('Dingo.NativeConsole' -as [type])) {
            $signature = '[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();' +
                         '[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);'
            Add-Type -Namespace 'Dingo' -Name 'NativeConsole' -MemberDefinition $signature -ErrorAction Stop
        }
        $consoleWindow = [Dingo.NativeConsole]::GetConsoleWindow()
        if ($consoleWindow -eq [IntPtr]::Zero) { return }
        # 0 is SW_HIDE and 5 is SW_SHOW.
        [void][Dingo.NativeConsole]::ShowWindow($consoleWindow, $(if ($Visible) { 5 } else { 0 }))
    } catch {
        # Hiding a window is a convenience. Never let it stop Dingo starting.
    }
}

# Only Start-Dingo.cmd sets this, and only when no arguments were supplied, so a
# command line run keeps its console and its output. Done here, before the slow
# work, so the console is on screen for as short a time as possible.
if ($env:DINGO_HIDE_CONSOLE -eq '1' -and -not $PSBoundParameters.Count -and -not $script:UnexpectedArguments.Count) {
    Set-DingoConsoleVisible $false
}

function Get-PowerShellHostPath {
    $hostPath = (Get-Process -Id $PID -ErrorAction Stop).Path
    if (-not $hostPath -or -not (Test-Path -LiteralPath $hostPath -PathType Leaf)) {
        throw 'Could not locate the current PowerShell executable.'
    }
    return $hostPath
}

function Enter-DingoSingleInstance {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -replace '[^A-Za-z0-9]','_'
    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($true,"Local\Dingo_$sid",[ref]$createdNew)
    $acquired = $createdNew
    if (-not $createdNew) {
        try { $acquired = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
    }
    if (-not $acquired) { $mutex.Dispose(); return $false }
    $script:InstanceMutex = $mutex
    return $true
}

function Exit-DingoSingleInstance {
    if (-not $script:InstanceMutex) { return }
    try { $script:InstanceMutex.ReleaseMutex() } catch {}
    $script:InstanceMutex.Dispose()
    $script:InstanceMutex = $null
}

# Keep the launcher separate from the WPF host so a failed GUI process cannot
# strand the command shell, and hold the per-user mutex for the host's lifetime.
# Avoid persistent user-wide shell workarounds; the host process only owns the UI.
if (-not ($SelfTest -or $StateSelfTest -or $UiSelfTest -or $Apply -or $WhatIf -or $ListSettings -or $RecoveryReport -or $Help -or $Version -or $Include -or $Exclude -or $script:UnexpectedArguments.Count -or $MachineWorker -or $ElevationBroker -or $FinalizeInternationalSettings -or $WpfHost -or $UpdateCheck -or $EarlyLanguagePack)) {
    if (-not (Enter-DingoSingleInstance)) {
        Add-Type -AssemblyName PresentationFramework
        [System.Windows.MessageBox]::Show('Dingo is already running for this Windows account.', 'Dingo is already running', 'OK', 'Information') | Out-Null
        # This leaves with a non-zero code, so the launcher will pause. Put the
        # console back first, or that prompt waits on a window nobody can see.
        Set-DingoConsoleVisible $true
        exit 3
    }
    try {
        $hostArguments = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -WpfHost' -f $PSCommandPath
        # A tools folder asked for on the command line is for this run only, so it
        # is handed to the window rather than saved. The window checks it and says
        # on the Options tab if it cannot be used.
        if ($ToolRoot) { $hostArguments += ' -ToolRoot "{0}"' -f $ToolRoot }
        if ($InstalledTools) { $hostArguments += ' -InstalledTools {0}' -f $InstalledTools }
        $hostProcess = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $hostArguments -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
        # Bring the console back for a failure, so the launcher's pause prompt and
        # any error text are on a window the person can actually see.
        if ($hostProcess.ExitCode -ne 0) { Set-DingoConsoleVisible $true }
        exit $hostProcess.ExitCode
    } catch {
        Set-DingoConsoleVisible $true
        throw
    } finally {
        Exit-DingoSingleInstance
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DesktopUserSid {
    # The desktop belongs to whoever owns File Explorer in this Windows session.
    # Returns $null when that cannot be read, for example with no Explorer.
    try {
        $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
        foreach ($shell in @(Get-CimInstance -ClassName Win32_Process -Filter "Name='explorer.exe' AND SessionId=$sessionId" -ErrorAction Stop)) {
            $owner = Invoke-CimMethod -InputObject $shell -MethodName GetOwnerSid -ErrorAction Stop
            if ($owner.ReturnValue -eq 0 -and $owner.Sid) { return [string]$owner.Sid }
        }
    } catch {}
    return $null
}

function Test-ElevatedAsOtherAccount {
    # An elevated start is only a problem when it runs as a different account
    # from the desktop, such as a separate admin account typed into a UAC
    # prompt. Then HKCU is the wrong account. An admin who is the only account,
    # with UAC off or as the built-in Administrator, is the desktop user, so
    # Dingo can run as normal. When the desktop owner cannot be read, stay safe.
    $desktopSid = Get-DesktopUserSid
    if (-not $desktopSid) { return $true }
    return $desktopSid -ne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Test-DeviceIsManaged {
    # Microsoft Edge refuses a subset of its policies unless Windows is joined to
    # an Active Directory domain, joined to Entra ID, or enrolled in a real MDM
    # service. Edge reports such a policy at edge://policy as "Error, Ignored:
    # This policy is blocked, its value will be ignored." Read the join state
    # from the registry and CIM so no external command runs during a state scan.
    if ($null -ne $script:DeviceIsManaged) { return $script:DeviceIsManaged }
    $managed = $false
    try {
        if ((Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).PartOfDomain) { $managed = $true }
    } catch {
        Write-Log 'WARN' "Could not read the domain join state: $($_.Exception.Message)"
    }
    if (-not $managed) {
        $joinInfo = 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo'
        if ((Test-Path -LiteralPath $joinInfo) -and @(Get-ChildItem -LiteralPath $joinInfo -ErrorAction SilentlyContinue).Count) { $managed = $true }
    }
    if (-not $managed) {
        # Windows ships around thirty placeholder enrollment keys that all report
        # EnrollmentState 1. A real enrollment also carries a discovery URL or an
        # enrolled user principal name, so require one of those.
        foreach ($key in @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue)) {
            $values = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $values) { continue }
            $state = if ($values.PSObject.Properties['EnrollmentState']) { [int]$values.EnrollmentState } else { 0 }
            $url = if ($values.PSObject.Properties['DiscoveryServiceFullURL']) { [string]$values.DiscoveryServiceFullURL } else { '' }
            $upn = if ($values.PSObject.Properties['UPN']) { [string]$values.UPN } else { '' }
            if ($state -eq 1 -and ($url -or $upn)) { $managed = $true; break }
        }
    }
    $script:DeviceIsManaged = $managed
    Write-Log 'DEBUG' "Device management state: $(if ($managed) { 'managed' } else { 'not managed' })."
    return $managed
}

function Clear-DisplayPackCache {
    $script:DisplayPackCache = @{}
}

function Get-CachedDisplayLanguagePackSource([string]$Language) {
    # Asking Windows costs a couple of seconds, and the card asks again every
    # time it redraws. The answer only changes when a pack is installed, so it
    # is cached until the next time settings are read.
    if (-not (Get-Variable -Name DisplayPackCache -Scope Script -ErrorAction SilentlyContinue)) { Clear-DisplayPackCache }
    if (-not $script:DisplayPackCache.ContainsKey($Language)) {
        $script:DisplayPackCache[$Language] = try { Get-DisplayLanguagePackSource $Language } catch { '' }
    }
    return [string]$script:DisplayPackCache[$Language]
}

function Test-SettingNeedsLanguageDownload($Setting) {
    # True when the chosen display language has no pack on this computer, so
    # applying it means a Windows Update download rather than a registry write.
    if ($Setting.Kind -ne 'Language') { return $false }
    $choice = try { Get-LocaleChoice (Get-LanguageChoiceTable) $Setting.DesiredState } catch { $null }
    if (-not $choice) { return $false }
    foreach ($pack in @($choice.Packs)) {
        if (Get-CachedDisplayLanguagePackSource $pack) { return $false }
    }
    return $true
}

function Get-PlannedSettingIds {
    # What this run is going to apply. A caveat about a missing prerequisite is
    # wrong when that prerequisite is in the same run, so the advisory asks here
    # first. A command-line run sets the list from its plan. In the window there
    # is no plan until Apply is pressed, so the ticked cards are the answer.
    # Read with Get-Variable: the test suites load Dingo one function at a time
    # and never run a bare assignment at the top of the file.
    $planned = Get-Variable -Name PlannedSettingIds -Scope Script -ErrorAction SilentlyContinue
    if ($planned -and @($planned.Value).Count) { return @($planned.Value) }
    $all = Get-Variable -Name Settings -Scope Script -ErrorAction SilentlyContinue
    if (-not $all -or -not $all.Value) { return @() }
    return @($all.Value | Where-Object { $_.Selected } | ForEach-Object { [string]$_.Id })
}

function Get-SettingAdvisory($Setting) {
    # A language with no display pack on this computer has to be fetched from
    # Windows Update. That is minutes, not seconds, so say so before the person
    # clicks Apply rather than leaving them watching a clock.
    if (Test-SettingNeedsLanguageDownload $Setting) {
        switch (Get-EarlyPackState $Setting) {
            'Asking' { return "Dingo has asked for administrator approval to start the display pack for $($Setting.DesiredState) now, so Windows can install it while you choose the rest. Accept the Windows prompt. If you refuse, Apply installs it instead." }
            'Running' { return "Windows is installing the display pack for $($Setting.DesiredState) in the background now. Dingo started it when you selected this card. It usually takes about ten minutes. If it has not finished when you click Apply, Dingo waits for it. If you clear this card, Windows still finishes installing the pack, but Dingo does not switch to it." }
        }
        return "This computer has no display pack for $($Setting.DesiredState), so Windows must download one from Windows Update. That one step usually takes about ten minutes, and can hold up the whole run. Dingo waits fifteen minutes at most, stops sooner if nothing is moving, and every other selected change still runs."
    }
    if ($Setting.Id -eq 'windows-update') {
        return 'Dingo checks that the policy values are written. Whether Windows obeys them is not verified. A restart that is already pending, or that someone has scheduled, still happens, and an organisation''s management tools can override these policies. Before a long job, check Settings > Windows Update for a pending restart.'
    }
    # A caveat that Dingo cannot fix by writing the setting. Dingo still applies
    # the value, because it takes effect if the VM is later joined to a domain
    # or enrolled, but the operator is told plainly that it does nothing today.
    if ($Setting.Requirements.ContainsKey('ManagedDevice')) {
        if (-not (Test-DeviceIsManaged)) {
            return 'Edge blocks this policy because this device is not joined to a domain or Entra ID and is not enrolled in Intune. Dingo writes and verifies the value, but Edge ignores it. Set the search engine by hand at edge://settings/searchEngines, or apply this on a managed image.'
        }
    }
    # A tool can install perfectly and still not start, because something it
    # depends on is absent. Say so rather than reporting an unqualified success.
    if ($Setting.Requirements.ContainsKey('RequiredTools')) {
        $missing = New-Object System.Collections.ArrayList
        $planned = @(Get-PlannedSettingIds)
        foreach ($requiredId in @($Setting.Requirements['RequiredTools'])) {
            # Already in this run. Dingo lists a runtime before the tools that
            # need it and applies the plan in that order, so it will be there by
            # the time this one installs. Telling someone to select a card they
            # have already selected reads like they got something wrong.
            if ($planned -contains $requiredId) { continue }
            $required = @(Get-ToolCatalog | Where-Object Id -eq $requiredId)[0]
            if (-not $required) { [void]$missing.Add($requiredId); continue }
            if (-not (Find-InstalledTool $required)) { [void]$missing.Add($required.Name) }
        }
        if ($missing.Count) {
            return "This tool needs $($missing -join ' and '), which is not installed. Select that card as well, or the tool will not start."
        }
    }
    return ''
}

function Initialize-Log {
    $base = Join-Path $PSScriptRoot 'Logs'
    New-Item -ItemType Directory -Path $base -Force | Out-Null
    $script:LogFile = Join-Path $base ("{0}_{1}.log" -f (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss-fff'),$PID)
    Write-Log 'INFO' "Dingo started as $([Security.Principal.WindowsIdentity]::GetCurrent().Name); PowerShell $($PSVersionTable.PSVersion)"
    Remove-StaleWorkerFiles
    Remove-StaleLogFiles
}

function Write-Log([string]$Level, [string]$Message) {
    if (-not $script:LogFile) { return }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}

function Write-OperationJournal($Event, $OperationId, $SettingId, $Scope, $Data) {
    if (-not $script:LogFile) { return }
    # Each process owns its file; worker and GUI never append to the same stream.
    $path = "$($script:LogFile).$PID.journal.jsonl"
    $record = [ordered]@{ SchemaVersion=1; Utc=[DateTime]::UtcNow.ToString('o'); ProcessId=$PID; Event=$Event; OperationId=$OperationId; SettingId=$SettingId; Scope=$Scope; Data=$Data }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes((ConvertTo-Json $record -Depth 16 -Compress) + "`n")
    $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
}

function Get-RecoveryReport([string]$Directory) {
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter '*.journal.jsonl' -File -ErrorAction Stop)) {
        $pending = @{}
        foreach ($line in [IO.File]::ReadLines($file.FullName)) {
            try {
                $record = ConvertFrom-Json $line -ErrorAction Stop
                if ($record.SchemaVersion -ne 1 -or -not $record.OperationId) { throw 'Invalid journal record.' }
                if ($record.Event -eq 'Started') { $pending[$record.OperationId] = $record }
                elseif ($record.Event -eq 'Completed') { $pending.Remove($record.OperationId) }
            } catch {
                [pscustomobject]@{ Journal=$file.FullName; SettingId=''; Scope=''; Status='Unreadable record'; Details='Journal is incomplete or invalid; inspect it manually. No replay was attempted.' }
            }
        }
        foreach ($record in $pending.Values) {
            [pscustomobject]@{ Journal=$file.FullName; SettingId=$record.SettingId; Scope=$record.Scope; Status='Completion unknown'; Details='A scope started without a durable completion record. It may still be running or may have changed the workstation; reread state and inspect installer processes before retrying.' }
        }
    }
}

function Write-Utf8FileAtomically {
    param([string]$Path, [string]$Content, [string]$BackupPath = '')
    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw "Destination folder does not exist: $directory" }
    $temporaryPath = Join-Path $directory (".{0}.{1}.tmp" -f [IO.Path]::GetFileName($fullPath),[Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temporaryPath, $Content, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $temporaryBackup = -not [bool]$BackupPath
            $backup = if ($BackupPath) { [IO.Path]::GetFullPath($BackupPath) } else { "$fullPath.replace-backup-$([Guid]::NewGuid().ToString('N'))" }
            # The window reads the worker's files while the worker rewrites them,
            # and a reader without delete sharing makes Replace fail for a moment.
            # On a VM that one failure ended the whole administrator worker.
            for ($attempt = 1; ; $attempt++) {
                try {
                    [IO.File]::Replace($temporaryPath, $fullPath, $backup, $true)
                    break
                } catch [IO.IOException] {
                    if ($attempt -ge 20) { throw }
                    Start-Sleep -Milliseconds 100
                }
            }
            if ($temporaryBackup) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
        } else {
            [IO.File]::Move($temporaryPath, $fullPath)
        }
    } finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    }
}

function Remove-StaleWorkerFiles([int]$MinimumAgeHours = 24) {
    $temporaryRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
    $cutoff = (Get-Date).AddHours(-$MinimumAgeHours)
    foreach ($file in @(Get-ChildItem -LiteralPath $temporaryRoot -File -ErrorAction SilentlyContinue)) {
        if ($file.LastWriteTime -ge $cutoff -or $file.Name -notmatch '^Dingo-(plan|result)-[0-9a-f]{32}\.json$') { continue }
        if ([IO.Path]::GetFullPath($file.DirectoryName).TrimEnd('\') -ne $temporaryRoot) { continue }
        try {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            Write-Log 'DEBUG' "Removed stale administrator protocol file '$($file.FullName)'."
        } catch {
            Write-Log 'WARN' "Could not remove stale administrator protocol file '$($file.FullName)': $($_.Exception.Message)"
        }
    }
}

function Remove-SupersededFiles {
    param([string]$Directory, [string]$Filter, [int]$Keep)
    # Keep the newest $Keep matching files and delete the rest. Dingo writes a log
    # per run and a Terminal backup per change, so both sets grow without a limit.
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    $candidates = @(Get-ChildItem -LiteralPath $Directory -Filter $Filter -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    if ($candidates.Count -le $Keep) { return }
    foreach ($file in $candidates[$Keep..($candidates.Count - 1)]) {
        try {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            Write-Log 'DEBUG' "Removed superseded file '$($file.FullName)'."
        } catch {
            Write-Log 'WARN' "Could not remove superseded file '$($file.FullName)': $($_.Exception.Message)"
        }
    }
}

function Remove-StaleLogFiles([int]$Keep = 20) {
    if (-not $script:LogFile) { return }
    Remove-SupersededFiles ([IO.Path]::GetDirectoryName($script:LogFile)) '*.log' $Keep
}

function Remove-StaleTerminalBackups([string]$SettingsPath, [int]$Keep = 10) {
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($SettingsPath))
    Remove-SupersededFiles $directory ("{0}.backup-*" -f [IO.Path]::GetFileName($SettingsPath)) $Keep
}

function ConvertFrom-JsonList([string]$Json) {
    $decoded = $Json | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $decoded) { return }
    # Windows PowerShell 5.1 emits a JSON array as one nested Object[]. Sending it
    # through the pipeline deliberately expands it into individual result objects.
    $decoded | ForEach-Object { $_ }
}

function New-StateResult {
    param(
        [ValidateSet('Unknown','Preferred','Alternate','Partial','Unavailable','Error')][string]$Status,
        [string]$DisplayText,
        [string]$Details = ''
    )
    [PSCustomObject]@{
        Status = $Status
        DisplayText = $DisplayText
        Details = $Details
    }
}

function New-StateResultForSetting($Setting, [string]$DisplayText, [string]$Details = '') {
    $status = if ($DisplayText -eq $Setting.PreferredState) {
        'Preferred'
    } elseif ($Setting.CanChoose -and $DisplayText -eq $Setting.AlternateState) {
        'Alternate'
    } elseif ($Setting.CanChoose -and $Setting.StateOptions -contains $DisplayText) {
        # A card that offers a list rather than a pair still reports a state it
        # offers as a real choice, not as a half-finished one.
        'Alternate'
    } else {
        'Partial'
    }
    New-StateResult $status $DisplayText $Details
}

function New-OperationComponent {
    param(
        [string]$Name,
        [ValidateSet('Succeeded','Failed','Skipped')][string]$Outcome,
        [string]$Message = ''
    )
    [PSCustomObject]@{ Name=$Name; Outcome=$Outcome; Message=$Message }
}

function Get-OperationOutcome([array]$Components) {
    $attempted = @($Components | Where-Object Outcome -ne 'Skipped')
    if (-not $attempted) { return 'Skipped' }
    $succeeded = @($attempted | Where-Object Outcome -eq 'Succeeded').Count
    $failed = @($attempted | Where-Object Outcome -eq 'Failed').Count
    $changed = @($Components | Where-Object { $_.PSObject.Properties['ChangeStatus'] -and $_.ChangeStatus -eq 'Changed' }).Count
    if ($failed -and ($succeeded -or $changed)) { return 'PartiallyApplied' }
    if ($failed) { return 'Failed' }
    return 'Succeeded'
}

function New-ApplyResult {
    param(
        [string]$Id,
        [array]$Components,
        [string]$Message = '',
        [bool]$RestartExplorer = $false,
        [bool]$RestartRequired = $false
    )
    $items = @($Components)
    $outcome = Get-OperationOutcome $items
    [PSCustomObject]@{
        Id = $Id
        Outcome = $outcome
        Success = ($outcome -eq 'Succeeded')
        Components = $items
        Message = $Message
        RestartExplorer = $RestartExplorer
        RestartRequired = $RestartRequired
    }
}

# The locale choices the region and language cards offer. The first key of each table is the
# preferred one, so the window, the command line, and the README all agree.
# They are built inside a function, because the test suites load Dingo one
# function at a time and never run a bare assignment at the top of the file.
function Get-DateTimeFormatChoices {
    # The date and time formats offered on the card. Every choice sets the same
    # seven Windows values, so a half-applied mixture can never be reported as
    # one of them. iDate is 0 for month first, 1 for day first, 2 for year
    # first. iTime is 1 for a 24-hour clock. iTLZero keeps the leading zero.
    if (-not (Get-Variable -Name DateTimeFormatChoices -Scope Script -ErrorAction SilentlyContinue)) { $script:DateTimeFormatChoices = [ordered]@{
    'ISO-style / 24-hour (yyyy-MM-dd HH:mm)' = @{ sShortDate='yyyy-MM-dd'; sShortTime='HH:mm'; sTimeFormat='HH:mm:ss'; sDate='-'; iDate='2'; iTime='1'; iTLZero='1' }
    'Day first / 24-hour (dd/MM/yyyy HH:mm)' = @{ sShortDate='dd/MM/yyyy'; sShortTime='HH:mm'; sTimeFormat='HH:mm:ss'; sDate='/'; iDate='1'; iTime='1'; iTLZero='1' }
    'Day first / 12-hour (dd/MM/yyyy h:mm tt)' = @{ sShortDate='dd/MM/yyyy'; sShortTime='h:mm tt'; sTimeFormat='h:mm:ss tt'; sDate='/'; iDate='1'; iTime='0'; iTLZero='0' }
    'Day first, dots / 24-hour (dd.MM.yyyy HH:mm)' = @{ sShortDate='dd.MM.yyyy'; sShortTime='HH:mm'; sTimeFormat='HH:mm:ss'; sDate='.'; iDate='1'; iTime='1'; iTLZero='1' }
    'Month first / 24-hour (MM/dd/yyyy HH:mm)' = @{ sShortDate='MM/dd/yyyy'; sShortTime='HH:mm'; sTimeFormat='HH:mm:ss'; sDate='/'; iDate='0'; iTime='1'; iTLZero='1' }
    'Month first / 12-hour (MM/dd/yyyy h:mm tt)' = @{ sShortDate='MM/dd/yyyy'; sShortTime='h:mm tt'; sTimeFormat='h:mm:ss tt'; sDate='/'; iDate='0'; iTime='0'; iTLZero='0' }
    } }
    return $script:DateTimeFormatChoices
}

function Get-MaxRadioChoices {
    # More choices than this on one card become a drop-down list, because a
    # column of radio buttons that long does not fit the card.
    return 3
}

function Get-LanguageChoiceTable {
    if (-not (Get-Variable -Name LanguageChoices -Scope Script -ErrorAction SilentlyContinue)) { $script:LanguageChoices = [ordered]@{
    # Tag is what Windows is asked for. Packs is the display-language download
    # the tag needs, best first. Windows localises some English variants only
    # through a parent pack. The parent comes first for those: it carries the
    # whole interface, and on a managed VDI image the en-AU request ran past
    # fifteen minutes twice while en-GB finished in under two.
    'Australian English (en-AU)'   = @{ Tag='en-AU'; Packs=@('en-GB','en-AU') }
    'British English (en-GB)'      = @{ Tag='en-GB'; Packs=@('en-GB') }
    'American English (en-US)'     = @{ Tag='en-US'; Packs=@('en-US') }
    'Canadian English (en-CA)'     = @{ Tag='en-CA'; Packs=@('en-CA','en-US','en-GB') }
    'New Zealand English (en-NZ)'  = @{ Tag='en-NZ'; Packs=@('en-GB','en-NZ') }
    'Irish English (en-IE)'        = @{ Tag='en-IE'; Packs=@('en-GB','en-IE') }
    'Indian English (en-IN)'       = @{ Tag='en-IN'; Packs=@('en-GB','en-IN') }
    'South African English (en-ZA)'= @{ Tag='en-ZA'; Packs=@('en-GB','en-ZA') }
    'German (de-DE)'               = @{ Tag='de-DE'; Packs=@('de-DE') }
    'French (fr-FR)'               = @{ Tag='fr-FR'; Packs=@('fr-FR') }
    'Spanish (es-ES)'              = @{ Tag='es-ES'; Packs=@('es-ES') }
    'Italian (it-IT)'              = @{ Tag='it-IT'; Packs=@('it-IT') }
    'Dutch (nl-NL)'                = @{ Tag='nl-NL'; Packs=@('nl-NL') }
    'Japanese (ja-JP)'             = @{ Tag='ja-JP'; Packs=@('ja-JP') }
    } }
    return $script:LanguageChoices
}

function Get-RegionChoiceTable {
    if (-not (Get-Variable -Name RegionChoices -Scope Script -ErrorAction SilentlyContinue)) { $script:RegionChoices = [ordered]@{
    # GeoId is the Windows country number behind Set-WinHomeLocation.
    'Australia (en-AU)'      = @{ Culture='en-AU'; GeoId=12  }
    'United Kingdom (en-GB)' = @{ Culture='en-GB'; GeoId=242 }
    'United States (en-US)'  = @{ Culture='en-US'; GeoId=244 }
    'Canada (en-CA)'         = @{ Culture='en-CA'; GeoId=39  }
    'New Zealand (en-NZ)'    = @{ Culture='en-NZ'; GeoId=183 }
    'Ireland (en-IE)'        = @{ Culture='en-IE'; GeoId=68  }
    'Singapore (en-SG)'      = @{ Culture='en-SG'; GeoId=215 }
    'India (en-IN)'          = @{ Culture='en-IN'; GeoId=113 }
    'South Africa (en-ZA)'   = @{ Culture='en-ZA'; GeoId=209 }
    'Germany (de-DE)'        = @{ Culture='de-DE'; GeoId=94  }
    'France (fr-FR)'         = @{ Culture='fr-FR'; GeoId=84  }
    'Spain (es-ES)'          = @{ Culture='es-ES'; GeoId=217 }
    'Netherlands (nl-NL)'    = @{ Culture='nl-NL'; GeoId=176 }
    'Japan (ja-JP)'          = @{ Culture='ja-JP'; GeoId=122 }
    } }
    return $script:RegionChoices
}

function Get-LocaleChoice([System.Collections.Specialized.OrderedDictionary]$Table, [string]$Label) {
    if (-not $Table.Contains($Label)) { throw "'$Label' is not a choice Dingo offers." }
    return $Table[$Label]
}

function Get-TimeZoneChoices {
    # The real list from this copy of Windows, so a chosen id is always one
    # Set-TimeZone accepts. UTC leads because it is the preferred choice.
    $ids = New-Object System.Collections.ArrayList
    [void]$ids.Add('UTC')
    try {
        foreach ($zone in @(Get-TimeZone -ListAvailable -ErrorAction Stop | Sort-Object Id)) {
            if ($zone.Id -ne 'UTC') { [void]$ids.Add([string]$zone.Id) }
        }
    } catch {
        Write-Log 'WARN' "Could not list the Windows time zones, so only a short built-in list is offered: $($_.Exception.Message)"
        foreach ($id in @('AUS Eastern Standard Time','AUS Central Standard Time','W. Australia Standard Time','Tasmania Standard Time','New Zealand Standard Time','GMT Standard Time','W. Europe Standard Time','Eastern Standard Time','Central Standard Time','Mountain Standard Time','Pacific Standard Time','Singapore Standard Time','India Standard Time','Tokyo Standard Time')) {
            [void]$ids.Add($id)
        }
    }
    return @($ids)
}

function New-Entry {
    param(
        [ValidateSet('User','Machine','ElevatedUser')][string]$Scope,
        [string]$Path,
        [string]$Name,
        $Preferred,
        $Alternate = '__REMOVE_VALUE__',
        [ValidateSet('DWord','QWord','String')][string]$Type = 'DWord',
        [hashtable]$States = $null,
        [array]$AlsoAccept = @()
    )
    # States gives one value per named choice. A card that offers only a pair
    # leaves it empty and keeps using Preferred and Alternate.
    $stateMap = $null
    if ($States) {
        $stateMap = @{}
        foreach ($key in $States.Keys) { $stateMap[[string]$key] = $States[$key] }
    }
    # AlsoAccept lists other values that still read as the alternate choice,
    # such as a switch someone turned on in Settings. Only Alternate is written.
    [PSCustomObject]@{ Scope=$Scope; Path=$Path; Name=$Name; Preferred=$Preferred; Alternate=$Alternate; Type=$Type; States=$stateMap; AlsoAccept=@($AlsoAccept) }
}

# An alternate value that tells Dingo to leave the registry value as it is, and
# to accept whatever it holds. It is for a choice the person made in Windows
# setup, which Dingo has no record of and so cannot put back.
function Get-LeaveValue { '__LEAVE_VALUE__' }

function Test-EntryInState($Entry, [string]$State, $Setting) {
    if (Test-EntryValue $Entry (Get-EntryWantedValue $Entry $State $Setting)) { return $true }
    if ($State -eq $Setting.PreferredState -or -not $Entry.PSObject.Properties['AlsoAccept']) { return $false }
    foreach ($value in @($Entry.AlsoAccept)) {
        if (Test-EntryValue $Entry $value) { return $true }
    }
    return $false
}

function Get-EntryWantedValue($Entry, [string]$DesiredState, $Setting) {
    if ($Entry.States -and $Entry.States.ContainsKey($DesiredState)) { return $Entry.States[$DesiredState] }
    if ($DesiredState -eq $Setting.PreferredState) { return $Entry.Preferred }
    return $Entry.Alternate
}

function Get-SettingSection([string]$TabName) {
    # Dingo does two different jobs. Tweaks change how Windows behaves for an
    # account or the computer. Tools put analyst software on the machine and
    # wire it up. They are grouped apart so neither the GUI buttons nor a bare
    # command line ever sweeps one of them up with the other.
    if ($TabName -in @('Install tools','Tool shortcuts','File associations')) { return 'Tools' }
    return 'Tweaks'
}

# The Tweaks tabs, in the order they are shown. A tweak sits on the tab named by
# its area, and a pill on the card says who it affects.
# Tweaks that people may look for on another tab. Each one leaves a signpost
# there, so nobody decides Dingo lacks a setting it has.
function Get-TweakSignposts {
    @(
        [PSCustomObject]@{ Tab='Taskbar'; Id='resume'; Text='Cross-device Resume is on the Windows features tab, because it turns off the whole Resume feature, not only its taskbar badge.' },
        [PSCustomObject]@{ Tab='Taskbar'; Id='windows-copilot'; Text='The Copilot taskbar button is on the Windows features tab, as part of Windows Copilot and taskbar icon, because that card turns off Copilot itself as well as the button.' }
    )
}

function Get-TweakTabOrder {
    @('Region & language','Windows features','Privacy','Microsoft Edge','Windows Update','Taskbar','File Explorer','Start menu','Windows Terminal')
}

function New-Setting {
    param(
        [string]$Id,
        [string]$Category,
        [string]$Name,
        [string]$Description,
        [string]$PreferredState,
        [AllowNull()][string]$AlternateState,
        [string]$Kind = 'Registry',
        [array]$Entries = @(),
        [bool]$RestartExplorer = $false,
        [bool]$RestartRequired = $false,
        [hashtable]$Requirements = @{},
        [string]$Tab = '',
        [string]$DefaultStateText = '',
        [string[]]$StateChoices = @()
    )
    $options = New-Object System.Collections.ArrayList
    [void]$options.Add($PreferredState)
    if (-not [string]::IsNullOrWhiteSpace($AlternateState)) { [void]$options.Add($AlternateState) }
    # A card can offer a long list instead of a pair. The preferred choice always
    # stays first, so the list order never changes what Dingo recommends.
    foreach ($choice in $StateChoices) {
        if (-not [string]::IsNullOrWhiteSpace($choice) -and $options -notcontains $choice) { [void]$options.Add([string]$choice) }
    }
    if ($Kind -eq 'Package') { [void]$options.Add('Update installed tool') }
    $handler = Get-SettingHandler $Kind
    $scopes = @(& $handler.GetScopes $Entries)
    $requirementCopy = @{}
    if ($PSBoundParameters.ContainsKey('Requirements')) {
        foreach ($key in $Requirements.Keys) { $requirementCopy[$key] = $Requirements[$key] }
    }
    $hasUser = [bool](@($scopes | Where-Object { $_ -in @('User','ElevatedUser') }).Count)
    $hasMachine = $scopes -contains 'Machine'
    $needsElevation = $hasMachine -or [bool](@($Entries | Where-Object Scope -eq 'ElevatedUser').Count)
    $displayScope = if ($hasUser -and $hasMachine) { 'Both' } elseif ($hasMachine) { 'System' } else { 'User' }
    $defaultState = if (-not [string]::IsNullOrWhiteSpace($DefaultStateText)) {
        $DefaultStateText
    } elseif ([string]::IsNullOrWhiteSpace($AlternateState)) {
        'Whatever the Windows image currently uses'
    } else {
        $AlternateState
    }
    # Cards are grouped by the area they change unless they declare their own tab.
    $tabName = if ([string]::IsNullOrWhiteSpace($Tab)) { $Category } else { $Tab }
    $sectionName = Get-SettingSection $tabName
    [PSCustomObject]@{
        Selected=$false; Id=$Id; Category=$Category; Name=$Name; Description=$Description
        PreferredState=$PreferredState; AlternateState=$AlternateState; DesiredState=$PreferredState
        DefaultState=$defaultState; DisplayScope=$displayScope; Tab=$tabName; Section=$sectionName
        StateOptions=$options; CanChoose=($options.Count -gt 1); CurrentState=(New-StateResult 'Unknown' 'Reading...')
        Status='Ready'; Details=''; LastApplyResult=$null; Kind=$Kind; Entries=$Entries; RequiresAdmin=$needsElevation
        RestartExplorer=$RestartExplorer; RestartRequired=$RestartRequired; Requirements=$requirementCopy
        # Set when the person picks a choice on the card. A tool card's default
        # follows the version check, and must never overwrite a hand-made choice.
        ChoiceSetByHand=$false
    }
}

function Get-JsonField($Object, [string]$Name, $Default = $null) {
    # Set-StrictMode 2.0 throws on an absent property, and hand-written catalog
    # entries are allowed to omit optional fields, so read them defensively.
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if (-not $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-DingoConfigPath {
    # Per-user and outside the script folder, so changing an option never needs
    # administrator approval and a copied-in Dingo folder stays untouched.
    Join-Path $env:LOCALAPPDATA 'Dingo\config.json'
}

function Test-PathIsOnLocalDrive([string]$Path) {
    # True only for a full path on a drive letter of this computer, with at least
    # one folder name after the drive. A network path is deliberately excluded.
    $value = [string]$Path
    if ($value.Length -lt 4) { return $false }
    if ($value[0] -notmatch '[A-Za-z]' -or $value[1] -ne ':') { return $false }
    if ($value[2] -ne [IO.Path]::DirectorySeparatorChar -and $value[2] -ne [IO.Path]::AltDirectorySeparatorChar) { return $false }
    return $true
}

function Test-ToolRootIsUsable([string]$Value) {
    # Returns the reason the folder cannot be used, or an empty string when it
    # can. One rule set is used by the option, by the command line, and by the
    # elevated worker, so all three agree.
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'Type a folder path.' }
    $trimmed = ([string]$Value).Trim()
    if ($trimmed.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0) { return 'That path holds a character Windows does not allow in a path.' }
    if ($trimmed -match '[*?%"<>|]') { return 'Use a plain folder path, with no * ? % " < > or | in it.' }
    if (-not (Test-PathIsOnLocalDrive $trimmed)) { return 'Use a full path on a drive of this computer, such as D:\DFIR\Tools. A network path is not supported.' }
    try { $full = ([IO.Path]::GetFullPath($trimmed)).TrimEnd('\') } catch { return 'Windows could not read that as a folder path.' }
    if ($full -match '^[A-Za-z]:$') { return 'Choose a folder on the drive, not the drive itself.' }
    $driveRoot = $full.Substring(0,3)
    if (-not (Test-Path -LiteralPath $driveRoot -PathType Container)) { return "Drive $($full.Substring(0,2)) is not on this computer." }
    # A folder on the computer PATH must not be writable by a standard account,
    # or one account could drop a program there that every other account runs.
    # These trees are either owned by Windows or writable by their owner.
    $forbidden = @(
        [PSCustomObject]@{ Path=$env:SystemRoot; Reason='Windows owns that folder.' },
        [PSCustomObject]@{ Path=${env:ProgramFiles}; Reason='That folder is for programs with their own installer.' },
        [PSCustomObject]@{ Path=${env:ProgramFiles(x86)}; Reason='That folder is for programs with their own installer.' },
        [PSCustomObject]@{ Path=(Join-Path $env:SystemDrive 'Users'); Reason='A folder inside an account profile can be changed by that account, and the launcher folder goes on the computer PATH.' }
    )
    foreach ($entry in $forbidden) {
        if ([string]::IsNullOrWhiteSpace([string]$entry.Path)) { continue }
        $root = ([string]$entry.Path).TrimEnd('\')
        if ($full -ieq $root -or $full.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
            return "Choose a folder outside $root. $($entry.Reason)"
        }
    }
    return ''
}

function Resolve-ToolRootValue([string]$Value) {
    $reason = Test-ToolRootIsUsable $Value
    if ($reason) { throw $reason }
    return ([IO.Path]::GetFullPath(([string]$Value).Trim())).TrimEnd('\')
}

function Set-DingoToolRoot([string]$Value) {
    $resolved = Resolve-ToolRootValue $Value
    $script:ActiveToolRoot = $resolved
    $script:ShimDirectory = Join-Path $resolved 'bin'
    # Every catalog path carries the token, and every place that uses one asks
    # Windows to expand it, so setting the variable in this process is what gives
    # the token a meaning. A child process inherits it.
    [Environment]::SetEnvironmentVariable($script:ToolRootVariableName, $resolved, 'Process')
    return $resolved
}

function Expand-ToolRootPath([string]$Path) {
    # The token is expanded by Windows like any other environment variable, and
    # an unset variable fails in two different ways. Windows PowerShell leaves
    # the token in the string. .NET on PowerShell 7 drops it instead, so
    # '%DINGO_TOOL_ROOT%\EZTools' comes back as '\EZTools', which Windows reads
    # as the root of the current drive. That second one is silent, so the
    # variable is checked before the expansion, not only after it.
    $text = [string]$Path
    $missing = $text -like "*$($script:ToolRootToken)*" -and -not [Environment]::GetEnvironmentVariable($script:ToolRootVariableName)
    if ($missing) { throw "The tools folder is not set, so '$Path' could not be resolved." }
    $expanded = [Environment]::ExpandEnvironmentVariables($text)
    if ($expanded -like "*$($script:ToolRootToken)*") { throw "The tools folder is not set, so '$Path' could not be resolved." }
    return $expanded
}

function Read-DingoToolRootPreference([string]$Path = '') {
    $path = if ($Path) { $Path } else { Get-DingoConfigPath }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try {
        $decoded = Read-JsonFileTolerantly $path
        return ([string](Get-JsonField $decoded 'toolRoot' '')).Trim()
    } catch {
        $script:ToolRootWarning = "Dingo could not read its options file '$path', so the default tools folder is being used. $($_.Exception.Message)"
        return ''
    }
}

function Save-DingoConfigValue([string]$Name, $Value, [string]$Path = '') {
    # The options file holds more than one choice, so saving one keeps the
    # others. A file that cannot be read is replaced rather than blocking the save.
    $path = if ($Path) { $Path } else { Get-DingoConfigPath }
    $directory = [IO.Path]::GetDirectoryName($path)
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop | Out-Null
    }
    $values = [ordered]@{}
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        try {
            $existing = Read-JsonFileTolerantly $path
            if ($existing -is [PSCustomObject]) {
                foreach ($property in $existing.PSObject.Properties) { $values[$property.Name] = $property.Value }
            }
        } catch {
            Write-Log 'WARN' "Could not read the options file $path, so it is written again with only '$Name'. $($_.Exception.Message)"
        }
    }
    $values[$Name] = $Value
    Write-Utf8FileAtomically $path (ConvertTo-Json -InputObject ([PSCustomObject]$values) -Depth 3)
}

function Save-DingoToolRootPreference([string]$Value, [string]$Path = '') {
    $resolved = Resolve-ToolRootValue $Value
    $path = if ($Path) { $Path } else { Get-DingoConfigPath }
    Save-DingoConfigValue 'toolRoot' $resolved $path
    Write-Log 'INFO' "Saved the tools folder '$resolved' to $path."
    return $resolved
}

function Read-DingoInstalledToolsPreference([string]$Path = '') {
    # Update is the default: an analysis VM that is rarely looked after is the
    # reason to run Dingo again, and old tools are what it has.
    $path = if ($Path) { $Path } else { Get-DingoConfigPath }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return 'Update' }
    try { $decoded = Read-JsonFileTolerantly $path } catch { return 'Update' }
    $value = ([string](Get-JsonField $decoded 'installedTools' '')).Trim()
    if ($value -eq 'Keep') { return 'Keep' }
    return 'Update'
}

function Save-DingoInstalledToolsPreference([string]$Value, [string]$Path = '') {
    if ($Value -notin @('Update','Keep')) { throw "'$Value' is not a choice for installed tools. Use Update or Keep." }
    $path = if ($Path) { $Path } else { Get-DingoConfigPath }
    Save-DingoConfigValue 'installedTools' $Value $path
    Write-Log 'INFO' "Saved the installed-tools choice '$Value' to $path."
}

function Initialize-DingoInstalledToolsMode {
    # The command line wins, for one run only. Only the choice a tool card
    # starts on depends on it; the plan carries each card's choice to Apply.
    $script:InstalledToolsMode = if ($InstalledTools) { $InstalledTools } else { Read-DingoInstalledToolsPreference }
    return $script:InstalledToolsMode
}

function Get-InstalledToolsMode {
    # Read with Get-Variable: the test suites load Dingo one function at a time
    # and never run the assignment at the top of the file.
    $mode = Get-Variable -Name InstalledToolsMode -Scope Script -ErrorAction SilentlyContinue
    if ($mode -and $mode.Value -eq 'Keep') { return 'Keep' }
    return 'Update'
}

function Initialize-DingoToolRoot {
    # Order: what an elevated step was told on its command line, then the saved
    # option, then the built-in default. The elevated step is told explicitly
    # because it can run as another account, which has another options file.
    $wanted = if ($ToolRoot) { ([string]$ToolRoot).Trim() } else { Read-DingoToolRootPreference }
    if ($wanted) {
        $reason = Test-ToolRootIsUsable $wanted
        if ($reason) {
            # An elevated step must never quietly install somewhere else than
            # the window asked for, so the flag is checked by that step and the
            # run is refused with this reason.
            $script:ToolRootRejected = $true
            $script:ToolRootRejectMessage = "The tools folder '$wanted' cannot be used. $reason"
            $script:ToolRootWarning = "The tools folder '$wanted' cannot be used, so $($script:DefaultToolRoot) is being used instead. $reason"
            $wanted = ''
        }
    }
    if (-not $wanted) { $wanted = $script:DefaultToolRoot }
    return (Set-DingoToolRoot $wanted)
}

function ConvertTo-ToolDefinition($Raw) {
    $id = [string](Get-JsonField $Raw 'id' '')
    if ($id -notmatch '^tool-[a-z0-9][a-z0-9-]*$') { throw "Tool id '$id' must look like 'tool-example'." }
    $name = [string](Get-JsonField $Raw 'name' '')
    if ([string]::IsNullOrWhiteSpace($name)) { throw "Tool '$id' has no name." }

    $install = Get-JsonField $Raw 'install' $null
    $installKind = [string](Get-JsonField $install 'kind' 'winget')
    if ($installKind -notin @('winget','script','github-release','mega-page','python-venv')) { throw "Tool '$id' uses install kind '$installKind', which this version of Dingo cannot run." }
    $package = [string](Get-JsonField $install 'package' '')
    $url = [string](Get-JsonField $install 'url' '')
    $dest = [string](Get-JsonField $install 'dest' '')
    $repo = [string](Get-JsonField $install 'repo' '')
    $assetPattern = [string](Get-JsonField $install 'assetPattern' '')
    $linkName = [string](Get-JsonField $install 'linkName' '')
    $stripRoot = [bool](Get-JsonField $install 'stripRoot' $false)
    $fileName = [string](Get-JsonField $install 'fileName' '')
    $expectedHash = [string](Get-JsonField $install 'sha256' '')
    if ($expectedHash -and $expectedHash -notmatch '^[0-9a-fA-F]{64}$') { throw "Tool '$id' needs a 64-character SHA256 hash." }
    $python = [string](Get-JsonField $install 'python' '')
    $packages = @(Get-JsonField $install 'packages' @() | ForEach-Object { [string]$_ })
    $installerType = [string](Get-JsonField $install 'installerType' '')
    if ($installKind -eq 'winget') {
        if ([string]::IsNullOrWhiteSpace($package)) { throw "Tool '$id' has no winget package id." }
        # Some packages offer an MSIX and a classic installer under one id, and
        # winget may take the MSIX even when asked for a machine install.
        if ($installerType -and $installerType -notin @('msix','msi','appx','exe','zip','inno','nullsoft','wix','burn','portable')) {
            throw "Tool '$id' has winget installer type '$installerType', which winget does not know."
        }
    } elseif ($installKind -eq 'github-release') {
        # Dingo builds the address itself from the repository name, so a release
        # download can never be pointed at another host by the catalog.
        if ($repo -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,98}/[A-Za-z0-9][A-Za-z0-9._-]{0,98}$') { throw "Tool '$id' needs a GitHub repository written as 'owner/name'." }
        if ([string]::IsNullOrWhiteSpace($assetPattern)) { throw "Tool '$id' needs an assetPattern naming the release file to download." }
        # A pattern may hold * and ?, because a release file carries its version.
        # Anything that could turn it into a path is refused.
        if ($assetPattern -match '[\\/:"<>|]' -or $assetPattern -match '[\x00-\x1f]') { throw "Tool '$id' has an assetPattern that is not a usable file name." }
        if ($assetPattern -notlike '*.zip' -and $assetPattern -notlike '*.gz') { throw "Tool '$id' must name a .zip or .gz release file, because Dingo unpacks nothing else." }
        # A .gz file holds one file and no name Dingo can trust, and the release
        # name carries the version. So the catalog names the program it becomes,
        # which keeps one steady path that each update replaces.
        if ($assetPattern -like '*.gz') {
            if ([string]::IsNullOrWhiteSpace($fileName) -or $fileName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $fileName -match '^\.+$') {
                throw "Tool '$id' downloads a .gz file, so it needs a fileName for the program it unpacks to."
            }
        } elseif ($fileName) { throw "Tool '$id' names a fileName, which only a .gz release file uses." }
        if ([string]::IsNullOrWhiteSpace($dest)) { throw "Tool '$id' needs a dest folder for its release download." }
    } elseif ($installKind -eq 'mega-page') {
        # A vendor who publishes only through MEGA issues a new link for every
        # release, so the catalog names their download page and the product to
        # look for on it. Dingo reads the link from that page each time.
        if ($url -notmatch '^https://[^/\s]+/\S*$') { throw "Tool '$id' needs an https:// url for the page its download link is published on." }
        if ([string]::IsNullOrWhiteSpace($linkName)) { throw "Tool '$id' needs a linkName naming the product to look for on its download page." }
        if ([string]::IsNullOrWhiteSpace($assetPattern)) { throw "Tool '$id' needs an assetPattern, so a page that offers the wrong file is refused." }
        if ($assetPattern -match '[\/:"<>|]' -or $assetPattern -match '[\x00-\x1f]') { throw "Tool '$id' has an assetPattern that is not a usable file name." }
        if ($assetPattern -notlike '*.zip') { throw "Tool '$id' must name a .zip file, because Dingo unpacks nothing else." }
        if ([string]::IsNullOrWhiteSpace($dest)) { throw "Tool '$id' needs a dest folder for its download." }
    } elseif ($installKind -eq 'python-venv') {
        # The venv is built from one named Python, never from whatever 'python'
        # means on the PATH. On a fresh Windows that is the Microsoft Store stub.
        if ($python -notmatch '[\\/]python\.exe$' -or $python -match '[*?]') { throw "Tool '$id' needs the full path of a python.exe to build its venv with." }
        if (-not $packages.Count) { throw "Tool '$id' needs at least one pip package." }
        # pip reads anything that starts with a dash as an option, and an option
        # can point it at another package index. So only a plain package name
        # is taken, with an optional extra and one version condition.
        foreach ($packageName in $packages) {
            if ($packageName -notmatch '^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?(\[[A-Za-z0-9._,-]+\])?((==|>=|<=|~=|!=|<|>)[A-Za-z0-9.*+!_-]+)?$') {
                throw "Tool '$id' names the pip package '$packageName', which is not a plain package name."
            }
        }
        if ([string]::IsNullOrWhiteSpace($dest)) { throw "Tool '$id' needs a dest folder for its venv." }
    } else {
        # A downloaded installer script runs with administrator rights, so refuse
        # anything that is not fetched over TLS from a named host.
        if ($url -notmatch '^https://[^/\s]+/\S+$') { throw "Tool '$id' needs an https:// url for its install script." }
        if ([string]::IsNullOrWhiteSpace($dest)) { throw "Tool '$id' needs a dest folder for its install script." }
    }
    $scope = [string](Get-JsonField $install 'scope' 'machine')
    if ($scope -notin @('machine','user')) { throw "Tool '$id' has scope '$scope'; use 'machine' or 'user'." }
    $defaultTimeout = switch ($installKind) { 'script' { 45 }; 'github-release' { 30 }; 'mega-page' { 30 }; 'python-venv' { 30 }; default { 15 } }
    $timeoutMinutes = [int](Get-JsonField $install 'timeoutMinutes' $defaultTimeout)
    if ($timeoutMinutes -lt 1 -or $timeoutMinutes -gt 240) { throw "Tool '$id' has a timeout of $timeoutMinutes minutes; use 1 to 240." }

    $rules = New-Object System.Collections.ArrayList
    $detectMode = [string](Get-JsonField $Raw 'detectMode' 'any')
    if ($detectMode -notin @('any','all')) { throw "Tool '$id' needs detectMode 'any' or 'all'." }
    foreach ($rawRule in @(Get-JsonField $Raw 'detect' @())) {
        $ruleKind = [string](Get-JsonField $rawRule 'kind' '')
        if ($ruleKind -notin @('uninstall-key','file','command')) { throw "Tool '$id' has an unknown detect rule '$ruleKind'." }
        $requiredField = switch ($ruleKind) { 'uninstall-key' { 'match' }; 'file' { 'path' }; 'command' { 'command' } }
        if ([string]::IsNullOrWhiteSpace([string](Get-JsonField $rawRule $requiredField ''))) {
            throw "Tool '$id' has a $ruleKind rule without '$requiredField'."
        }
        [void]$rules.Add([PSCustomObject]@{
            Kind = $ruleKind
            Match = [string](Get-JsonField $rawRule 'match' '')
            Path = [string](Get-JsonField $rawRule 'path' '')
            Command = [string](Get-JsonField $rawRule 'command' '')
        })
    }
    if (-not $rules.Count) { throw "Tool '$id' has no detect rules, so Dingo could never tell whether it is installed." }

    # A tool may offer command-line programs. Dingo writes one launcher per
    # program into a single folder, so only that folder goes on the PATH.
    $shims = $null
    $rawShims = Get-JsonField $Raw 'shims' $null
    if ($rawShims) {
        $from = [string](Get-JsonField $rawShims 'from' '')
        if ([string]::IsNullOrWhiteSpace($from)) { throw "Tool '$id' has a shims block with no 'from' folder." }
        # A tool whose program carries its version in the file name, such as
        # hayabusa-4.1.0-win-x64.exe, needs one steady launcher name instead.
        $shimName = [string](Get-JsonField $rawShims 'name' '')
        if ($shimName -and $shimName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            throw "Tool '$id' has a shim named '$shimName', which is not a usable file name."
        }
        # A venv holds its own python.exe and pip.exe beside the tool's programs.
        # A launcher for those would hide the real Python, so they can be left out.
        $exclude = @(Get-JsonField $rawShims 'exclude' @() | ForEach-Object { [string]$_ })
        foreach ($excluded in $exclude) {
            if ([string]::IsNullOrWhiteSpace($excluded) -or $excluded -match '[\\/:"<>|]') { throw "Tool '$id' has a shims exclude '$excluded', which is not a usable file name pattern." }
        }
        $shims = [PSCustomObject]@{
            From = $from
            Pattern = [string](Get-JsonField $rawShims 'pattern' '*.exe')
            Recurse = [bool](Get-JsonField $rawShims 'recurse' $true)
            Name = $shimName
            Exclude = $exclude
        }
    }

    # A tool may ask for Start menu and Desktop shortcuts. Some installers make
    # none, so the program is on disk but nobody can find it.
    $shortcuts = New-Object System.Collections.ArrayList
    foreach ($rawShortcut in @(Get-JsonField $Raw 'shortcuts' @())) {
        $shortcutName = [string](Get-JsonField $rawShortcut 'name' '')
        $shortcutTarget = [string](Get-JsonField $rawShortcut 'target' '')
        if ([string]::IsNullOrWhiteSpace($shortcutName)) { throw "Tool '$id' has a shortcut with no name." }
        if ([string]::IsNullOrWhiteSpace($shortcutTarget)) { throw "Tool '$id' has a shortcut '$shortcutName' with no target." }
        # The name becomes a file name, so refuse anything that could escape the folder.
        if ($shortcutName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            throw "Tool '$id' has a shortcut named '$shortcutName', which is not a usable file name."
        }
        [void]$shortcuts.Add([PSCustomObject]@{
            Name = $shortcutName
            Target = $shortcutTarget
            Arguments = [string](Get-JsonField $rawShortcut 'arguments' '')
        })
    }

    # A tool may want to open some file types. Windows only allows this for an
    # extension nothing has claimed yet, which is checked when the card is read.
    $associations = New-Object System.Collections.ArrayList
    foreach ($rawAssociation in @(Get-JsonField $Raw 'associations' @())) {
        $extension = [string](Get-JsonField $rawAssociation 'extension' '')
        $associationTarget = [string](Get-JsonField $rawAssociation 'target' '')
        if ($extension -notmatch '^\.[A-Za-z0-9][A-Za-z0-9_-]{0,15}$') {
            throw "Tool '$id' has a file association for '$extension', which is not a usable extension."
        }
        if ([string]::IsNullOrWhiteSpace($associationTarget)) { throw "Tool '$id' has a file association for '$extension' with no target." }
        [void]$associations.Add([PSCustomObject]@{
            # Every entry carries a scope, because New-Setting reads it to decide
            # whether a card needs administrator approval. File types never do.
            Scope = 'User'
            Extension = $extension.ToLowerInvariant()
            Target = $associationTarget
            Description = [string](Get-JsonField $rawAssociation 'description' "$name file")
        })
    }

    [PSCustomObject]@{
        Id = $id
        Name = $name
        Category = [string](Get-JsonField $Raw 'category' 'Tools')
        Description = [string](Get-JsonField $Raw 'description' "Install $name.")
        InstallKind = $installKind
        Package = $package
        InstallerType = $installerType
        Source = [string](Get-JsonField $install 'source' 'winget')
        Scope = $scope
        Url = $url
        Sha256 = $expectedHash
        Dest = $dest
        Repo = $repo
        AssetPattern = $assetPattern
        LinkName = $linkName
        StripRoot = $stripRoot
        FileName = $fileName
        Python = $python
        Packages = $packages
        Arguments = @(Get-JsonField $install 'arguments' @())
        Shims = $shims
        Shortcuts = @($shortcuts)
        Associations = @($associations)
        Requires = @(Get-JsonField $Raw 'requires' @())
        TimeoutSeconds = ($timeoutMinutes * 60)
        Detect = @($rules)
        DetectMode = $detectMode
    }
}

function Get-BuiltInToolCatalog {
    @(
        [PSCustomObject]@{
            id='tool-7zip'; name='7-Zip'; category='Archives'
            description='Opens and creates zip, 7z, tar, gz, and many other archive formats.'
            install=[PSCustomObject]@{ kind='winget'; package='7zip.7zip'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='7-Zip*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\7-Zip\7zFM.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-notepadplusplus'; name='Notepad++'; category='Text and data'
            description='Text editor for logs, scripts, and configuration files.'
            install=[PSCustomObject]@{ kind='winget'; package='Notepad++.Notepad++'; scope='machine' }
            # .txt and .log are deliberately absent. The Windows Notepad app owns
            # them through a protected user choice that nothing can take.
            associations=@(
                [PSCustomObject]@{ extension='.json'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='JSON file' },
                [PSCustomObject]@{ extension='.md'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='Markdown file' },
                [PSCustomObject]@{ extension='.yml'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='YAML file' },
                [PSCustomObject]@{ extension='.yaml'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='YAML file' },
                [PSCustomObject]@{ extension='.ini'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='Configuration file' },
                [PSCustomObject]@{ extension='.conf'; target='%ProgramFiles%/Notepad++/notepad++.exe'; description='Configuration file' }
            )
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='Notepad++*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\Notepad++\notepad++.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-ripgrep'; name='ripgrep'; category='Text and data'
            description='Fast recursive search across files from the command line. winget adds it to your PATH by itself.'
            install=[PSCustomObject]@{ kind='winget'; package='BurntSushi.ripgrep.MSVC'; scope='user' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='RipGrep*' },
                [PSCustomObject]@{ kind='command'; command='rg.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-librewolf'; name='LibreWolf'; category='Browsers'
            description='Web browser built on Firefox, with telemetry removed and stronger privacy settings by default. Useful as a second browser for research that should stay apart from your main one.'
            install=[PSCustomObject]@{ kind='winget'; package='LibreWolf.LibreWolf'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='LibreWolf*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\LibreWolf\librewolf.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-powershell'; name='PowerShell 7'; category='Scripting'
            description='The current PowerShell, pwsh.exe. It sits beside Windows PowerShell 5.1 and does not replace it. Many newer DFIR scripts need it. The installer adds pwsh to the PATH itself.'
            # The package also offers an MSIX, and winget picks it first. Deployed
            # machine-wide it fails with 0x8A150113, "The current system
            # configuration does not support the installation of this package".
            # The MSI (wix) is the one that installs to Program Files.
            install=[PSCustomObject]@{ kind='winget'; package='Microsoft.PowerShell'; scope='machine'; installerType='wix' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\PowerShell\7\pwsh.exe' }
            )
        },
        [PSCustomObject]@{
            # Listed before the tools that need it, because the elevated worker
            # applies the plan in catalog order. The minor version is fixed on
            # purpose: a venv is tied to the Python folder that built it, and
            # winget puts each minor version in a folder of its own. It is 3.13
            # and not 3.14, because Dissect installs on 3.14 but fails to start:
            # dissect.target 3.25 has path code for Python 3.10 to 3.13 only.
            # Move both cards together, and only once target-query runs.
            id='tool-python'; name='Python 3.13'; category='Scripting'
            description='Python for every account on this computer, in C:\Program Files\Python313. The installer puts python and py on the PATH. Dissect is built on it.'
            install=[PSCustomObject]@{ kind='winget'; package='Python.Python.3.13'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\Python313\python.exe' }
            )
        },
        [PSCustomObject]@{
            # winget installs uv as a portable zip. Machine scope, because the
            # package depends on the Visual C++ runtime, which needs an
            # administrator to install. winget adds the uv command to the PATH.
            id='tool-uv'; name='uv'; category='Scripting'
            description='Fast Python package and project manager from Astral. Replaces pip, pipx, and venv for most work, with the commands uv and uvx. It can download its own Python, so it does not need the Python 3.13 card.'
            install=[PSCustomObject]@{ kind='winget'; package='astral-sh.uv'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='uv' },
                [PSCustomObject]@{ kind='command'; command='uv.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-git'; name='Git'; category='Scripting'
            description='Git for Windows, with Git Bash. Clones and updates tool and rule repositories. The installer adds git to the PATH itself.'
            install=[PSCustomObject]@{ kind='winget'; package='Git.Git'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='Git' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\Git\cmd\git.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-gh'; name='GitHub CLI'; category='Scripting'
            description='The gh command for GitHub: releases, issues, pull requests, and the API from the command line. The installer adds gh to the PATH itself.'
            install=[PSCustomObject]@{ kind='winget'; package='GitHub.cli'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='GitHub CLI' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\GitHub CLI\gh.exe' }
            )
        },
        [PSCustomObject]@{
            # Listed before the tools that need it, because the elevated worker
            # applies the plan in catalog order.
            id='tool-dotnet-desktop-9'; name='.NET 9 Desktop Runtime'; category='Forensics'
            description="For tools built on .NET 9, which a fresh Windows 11 install does not include. Without it they fail to start with 'You must install .NET to run this application'. Eric Zimmerman's tools moved to .NET 10 in October 2026 and no longer need this."
            install=[PSCustomObject]@{ kind='winget'; package='Microsoft.DotNet.DesktopRuntime.9'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='C:/Program Files/dotnet/shared/Microsoft.WindowsDesktop.App/9.*' }
            )
        },
        [PSCustomObject]@{
            # Listed before the tools that need it, because the elevated worker
            # applies the plan in catalog order.
            id='tool-dotnet-desktop-10'; name='.NET 10 Desktop Runtime'; category='Forensics'
            description="Eric Zimmerman's tools and other newer analyst tools are built on .NET 10, which a fresh Windows 11 install does not include. Without this they fail to start with 'You must install .NET to run this application'. This sits beside the .NET 9 runtime; it does not replace it."
            install=[PSCustomObject]@{ kind='winget'; package='Microsoft.DotNet.DesktopRuntime.10'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='C:/Program Files/dotnet/shared/Microsoft.WindowsDesktop.App/10.*' }
            )
        },
        [PSCustomObject]@{
            id='tool-eztools'; name="Eric Zimmerman's tools"; category='Forensics'
            description='The full DFIR tool set, including Timeline Explorer, Registry Explorer, EvtxECmd, and RECmd. Installed with the author''s own Get-ZimmermanTools script. Needs the .NET 10 Desktop Runtime, which is a card of its own on this tab.'
            install=[PSCustomObject]@{
                kind='script'; scope='machine'
                url='https://raw.githubusercontent.com/EricZimmerman/Get-ZimmermanTools/340696dedf42d3fc2e5e35cf315be56189cda67c/Get-ZimmermanTools.ps1'
                sha256='A849688E2EBD49F99A49B1A493D46E3E815F39226BC151FBF1CDBEAF60586F2D'
                dest='%DINGO_TOOL_ROOT%\EZTools'
                arguments=@('-NetVersion','10','-NoUpdate')
                timeoutMinutes=45
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/EZTools/net'; pattern='*.exe'; recurse=$true }
            # Timeline Explorer is the reason most analysts open a csv at all.
            # .dat goes to Registry Explorer: on an analysis VM a .dat file is
            # almost always a registry hive, NTUSER.DAT or UsrClass.dat. Windows
            # leaves .dat unclaimed, so Dingo can take it.
            associations=@(
                [PSCustomObject]@{ extension='.csv'; target='%DINGO_TOOL_ROOT%/EZTools/net/TimelineExplorer/TimelineExplorer.exe'; description='Comma separated values' },
                [PSCustomObject]@{ extension='.tsv'; target='%DINGO_TOOL_ROOT%/EZTools/net/TimelineExplorer/TimelineExplorer.exe'; description='Tab separated values' },
                [PSCustomObject]@{ extension='.dat'; target='%DINGO_TOOL_ROOT%/EZTools/net/RegistryExplorer/RegistryExplorer.exe'; description='Registry hive' }
            )
            # Get-ZimmermanTools makes no shortcuts at all, so the window tools are
            # invisible in the Start menu. A target that is not on disk is skipped.
            shortcuts=@(
                [PSCustomObject]@{ name='Timeline Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/TimelineExplorer/TimelineExplorer.exe' },
                [PSCustomObject]@{ name='Registry Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/RegistryExplorer/RegistryExplorer.exe' },
                [PSCustomObject]@{ name='MFT Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/MFTExplorer/MFTExplorer.exe' },
                [PSCustomObject]@{ name='ShellBags Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/ShellBagsExplorer/ShellBagsExplorer.exe' },
                [PSCustomObject]@{ name='Jump List Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/JumpListExplorer/JumpListExplorer.exe' },
                [PSCustomObject]@{ name='SDB Explorer'; target='%DINGO_TOOL_ROOT%/EZTools/net/SDBExplorer/SDBExplorer.exe' },
                [PSCustomObject]@{ name='EZViewer'; target='%DINGO_TOOL_ROOT%/EZTools/net/EZViewer/EZViewer.exe' }
            )
            requires=@('tool-dotnet-desktop-10')
            # A minimum inventory, not proof that every upstream tool downloaded.
            detectMode='all'
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/EZTools/net/TimelineExplorer/TimelineExplorer.exe' },
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/EZTools/net/RegistryExplorer/RegistryExplorer.exe' },
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/EZTools/net/EvtxECmd/EvtxECmd.exe' },
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/EZTools/net/RECmd/RECmd.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-sqlitebrowser'; name='DB Browser for SQLite'; category='Text and data'
            description='Reads and queries SQLite databases, such as browser and application history.'
            install=[PSCustomObject]@{ kind='winget'; package='DBBrowserForSQLite.DBBrowserForSQLite'; scope='machine' }
            associations=@(
                [PSCustomObject]@{ extension='.db'; target='%ProgramFiles%/DB Browser for SQLite/DB Browser for SQLite.exe'; description='SQLite database' },
                [PSCustomObject]@{ extension='.sqlite'; target='%ProgramFiles%/DB Browser for SQLite/DB Browser for SQLite.exe'; description='SQLite database' },
                [PSCustomObject]@{ extension='.sqlite3'; target='%ProgramFiles%/DB Browser for SQLite/DB Browser for SQLite.exe'; description='SQLite database' }
            )
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='DB Browser for SQLite*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\DB Browser for SQLite\DB Browser for SQLite.exe' }
            )
        },
        [PSCustomObject]@{
            # idrassi's fork, not gurnec's original: the original stopped at
            # 2.4.0 in 2016 and has no SHA-256. The fork also registers a
            # Windows 11 package so the hash entry shows in the new context menu.
            id='tool-hashcheck'; name='HashCheck'; category='Forensics'
            description='Adds a Checksums tab to file Properties, and a menu entry that creates or checks hash files. Supports MD5, SHA-1, SHA-256, SHA-512, and SHA3.'
            install=[PSCustomObject]@{ kind='winget'; package='idrassi.HashCheckShellExtension'; scope='machine' }
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='HashCheck*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\HashCheck\HashCheck.dll' }
            )
        },
        [PSCustomObject]@{
            id='tool-memprocfs'; name='MemProcFS'; category='Memory'
            description='Reads a memory image as a file system you can browse, and runs a forensic analysis over it. Command-line tool. Downloaded from the author''s own GitHub releases and unpacked into the tools folder.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='ufrisk/MemProcFS'
                assetPattern='MemProcFS_files_and_binaries_v*-win_x64-*.zip'
                dest='%DINGO_TOOL_ROOT%\MemProcFS'
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/MemProcFS'; pattern='MemProcFS.exe'; recurse=$false }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/MemProcFS/MemProcFS.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-volatility3'; name='Volatility 3'; category='Memory'
            description='Memory image analysis framework. Dingo takes the standalone Windows programs, so no Python install is needed. Command-line tools vol and volshell.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='volatilityfoundation/volatility3'
                assetPattern='volatility3-win-exes-*.zip'
                dest='%DINGO_TOOL_ROOT%\Volatility3'
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/Volatility3'; pattern='*.exe'; recurse=$false }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/Volatility3/vol.exe' }
            )
        },
        [PSCustomObject]@{
            # The repository is archived and its last build is 2.6 from 2016,
            # so this release never changes. The program reports no version.
            id='tool-volatility2'; name='Volatility 2'; category='Memory'
            description='The older Volatility 2.6, for memory images and plugins that Volatility 3 does not cover. Dingo takes the standalone Windows program, so no Python 2 install is needed. Command-line tool called vol2, so it does not clash with vol from Volatility 3. The project is archived, and 2.6 from 2016 is its last release.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='volatilityfoundation/volatility'
                assetPattern='volatility_*_win64_standalone.zip'
                dest='%DINGO_TOOL_ROOT%\Volatility2'
                # The archive wraps the program in a folder that carries the
                # version. Taking it off keeps one steady path.
                stripRoot=$true
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/Volatility2'; pattern='volatility_*_win64_standalone.exe'; recurse=$false; name='vol2' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/Volatility2/volatility_*_win64_standalone.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-hayabusa'; name='Hayabusa'; category='Event logs'
            description='Scans Windows event logs with Sigma rules and writes a timeline. Command-line tool. The program file carries its version, so Dingo makes one launcher called hayabusa that points at the newest copy.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='Yamato-Security/hayabusa'
                assetPattern='hayabusa-*-win-x64.zip'
                dest='%DINGO_TOOL_ROOT%\Hayabusa'
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/Hayabusa'; pattern='hayabusa-*-win-x64.exe'; recurse=$false; name='hayabusa' }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/Hayabusa/hayabusa-*-win-x64.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-velociraptor'; name='Velociraptor'; category='Forensics'
            description='Collects and hunts for forensic evidence with VQL queries, and reads collections taken on other computers. Command-line tool; velociraptor gui starts a local server that you use in the browser. The program asks for administrator rights, so start it from an administrator terminal. Velocidex publish the Windows program compressed as a .gz file, so Dingo unpacks it to velociraptor.exe in the tools folder.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='Velocidex/velociraptor'
                # Not the -legacy build for old Windows, and not the MSI, which
                # installs Velociraptor as a client service.
                assetPattern='velociraptor-v*-windows-amd64.exe.gz'
                fileName='velociraptor.exe'
                dest='%DINGO_TOOL_ROOT%\Velociraptor'
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/Velociraptor'; pattern='velociraptor.exe'; recurse=$false }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/Velociraptor/velociraptor.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-duckdb'; name='DuckDB'; category='Text and data'
            description='Runs SQL over csv, json, and parquet files straight from disk, with no database to load first. Command-line tool.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='duckdb/duckdb'
                # v2.0 renamed duckdb_cli-... to duckdb-cli-...; ? takes either.
                assetPattern='duckdb?cli-windows-amd64.zip'
                dest='%DINGO_TOOL_ROOT%\DuckDB'
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/DuckDB'; pattern='duckdb.exe'; recurse=$false }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/DuckDB/duckdb.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-arsenalimagemounter'; name='Arsenal Image Mounter'; category='Disk images'
            description='Mounts a forensic disk image as a real disk in Windows, so ordinary tools can read it. Window tool, with a command-line tool called aim_cli as well. Arsenal Recon publish it only through their own download page, so Dingo reads the current link from that page. The file carries a checksum inside its own link, and Dingo checks it before unpacking. Use of the tool is governed by the licence in its folder. Needs the .NET 10 Desktop Runtime.'
            install=[PSCustomObject]@{
                kind='mega-page'; scope='machine'
                url='https://arsenalrecon.com/downloads'
                linkName='Arsenal Image Mounter'
                assetPattern='Arsenal-Image-Mounter-v*.zip'
                dest='%DINGO_TOOL_ROOT%\ArsenalImageMounter'
                # The archive wraps everything in a folder that carries the
                # version. Taking it off keeps one steady path, so the shortcut
                # and the launcher still work after an update.
                stripRoot=$true
                timeoutMinutes=45
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/ArsenalImageMounter'; pattern='aim_cli.exe'; recurse=$false }
            shortcuts=@(
                [PSCustomObject]@{ name='Arsenal Image Mounter'; target='%DINGO_TOOL_ROOT%/ArsenalImageMounter/ArsenalImageMounter.exe' }
            )
            requires=@('tool-dotnet-desktop-10')
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/ArsenalImageMounter/ArsenalImageMounter.exe' }
            )
        },
        [PSCustomObject]@{
            # Listed after the .NET 10 card, because the elevated worker applies
            # the plan in catalog order. From 1.42.0 it needs a .NET 10 runtime.
            # Its installer can add one, but that copy is not kept up to date.
            id='tool-azurestorageexplorer'; name='Azure Storage Explorer'; category='Cloud'
            description='Browses and downloads Azure blob containers, file shares, queues, and tables, for example storage named in a cloud case. Window tool from Microsoft. Needs the .NET 10 Desktop Runtime, which is a card of its own on this tab.'
            install=[PSCustomObject]@{ kind='winget'; package='Microsoft.Azure.StorageExplorer'; scope='machine' }
            requires=@('tool-dotnet-desktop-10')
            detect=@(
                [PSCustomObject]@{ kind='uninstall-key'; match='Microsoft Azure Storage Explorer*' },
                [PSCustomObject]@{ kind='file'; path='%ProgramFiles%\Microsoft Azure Storage Explorer\StorageExplorer.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-azcopy'; name='AzCopy'; category='Cloud'
            description='Copies files to and from Azure blob and file storage from the command line, for example to collect a storage container into a case folder. The command-line companion to Azure Storage Explorer. Downloaded from Microsoft''s own GitHub releases and unpacked into the tools folder.'
            install=[PSCustomObject]@{
                kind='github-release'; scope='machine'
                repo='Azure/azure-storage-azcopy'
                assetPattern='azcopy_windows_amd64_*.zip'
                dest='%DINGO_TOOL_ROOT%\AzCopy'
                # The archive wraps azcopy.exe in a folder that carries the
                # version. Taking it off keeps one steady path, so an update
                # replaces the program rather than adding a second copy.
                stripRoot=$true
            }
            shims=[PSCustomObject]@{ from='%DINGO_TOOL_ROOT%/AzCopy'; pattern='azcopy.exe'; recurse=$false }
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/AzCopy/azcopy.exe' }
            )
        },
        [PSCustomObject]@{
            id='tool-dissect'; name='Dissect'; category='Forensics'
            description='Fox-IT''s framework that reads disk images, VM disks, and live file systems as one target. Command-line tools such as target-query, target-shell, target-fs, and rdump. Installed with pip into a venv of its own in the tools folder. Needs Python 3.13, which is a card of its own on this tab.'
            install=[PSCustomObject]@{
                kind='python-venv'; scope='machine'
                python='%ProgramFiles%\Python313\python.exe'
                packages=@('dissect')
                dest='%DINGO_TOOL_ROOT%\Dissect'
            }
            # The venv's own Python, pip, and IPython sit in the same folder.
            # A launcher for them would hide the real Python on the PATH.
            shims=[PSCustomObject]@{
                from='%DINGO_TOOL_ROOT%/Dissect/Scripts'; pattern='*.exe'; recurse=$false
                exclude=@('python*.exe','pip*.exe','ipython*.exe','pygmentize.exe')
            }
            requires=@('tool-python')
            detect=@(
                [PSCustomObject]@{ kind='file'; path='%DINGO_TOOL_ROOT%/Dissect/Scripts/target-query.exe' }
            )
        }
    )
}

function Get-ToolCatalogPath { Join-Path $PSScriptRoot 'Tools.json' }

function Get-ToolCatalog {
    if ($null -ne $script:ToolCatalogCache) { return $script:ToolCatalogCache }
    $problems = New-Object System.Collections.ArrayList
    $map = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($raw in (Get-BuiltInToolCatalog)) {
        $tool = ConvertTo-ToolDefinition $raw
        $map[$tool.Id] = $tool
    }
    # Tools.json is optional. It adds tools by new id and replaces built-in ones
    # by matching id, so the catalog can grow without editing this script.
    $overridePath = Get-ToolCatalogPath
    if (Test-Path -LiteralPath $overridePath -PathType Leaf) {
        try {
            $decoded = Read-JsonFileTolerantly $overridePath
            $entries = @(Get-JsonField $decoded 'tools' $decoded)
            foreach ($raw in $entries) {
                try {
                    $tool = ConvertTo-ToolDefinition $raw
                    $map[$tool.Id] = $tool
                    Write-Log 'INFO' "Tools.json supplied tool '$($tool.Id)'."
                } catch {
                    [void]$problems.Add($_.Exception.Message)
                }
            }
        } catch {
            [void]$problems.Add("Tools.json could not be read: $($_.Exception.Message)")
        }
    }
    foreach ($problem in $problems) { Write-Log 'WARN' "Tool catalog: $problem" }
    $script:ToolCatalogWarning = if ($problems.Count) { "Dingo ignored part of Tools.json. $($problems -join ' ')" } else { '' }
    $script:ToolCatalogCache = @($map.Values)
    return $script:ToolCatalogCache
}

function Get-WingetPath {
    $command = Get-Command 'winget.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    # The winget alias lives in each account's own WindowsApps folder, and only
    # for an account App Installer is registered to. When the administrator
    # worker runs as a different account, as it does on many managed VDI
    # images, that account has no alias, and Windows refuses to start the
    # packaged winget.exe for it with "Access is denied". Registering the
    # package the computer already holds gives this account its own alias.
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if ((Test-IsAdministrator) -and -not (Get-RunScopedFlag 'WingetRegisterAttempted')) {
        Set-RunScopedFlag 'WingetRegisterAttempted' $true
        try {
            Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop
            Write-Log 'INFO' "Registered App Installer for $env:USERNAME, so this account has its own winget."
        } catch {
            Write-Log 'WARN' "Could not register App Installer for $env:USERNAME : $($_.Exception.Message)"
        }
    }
    if (Test-Path -LiteralPath $alias) { return $alias }
    # Last resort: the installed package itself. Windows starts it only for an
    # account the package is registered to, and a launch that is refused
    # sends Dingo to its winget repair.
    $pattern = Join-Path ${env:ProgramFiles} 'WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe'
    $candidate = @(Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
    if ($candidate.Count) { return $candidate[0].FullName }
    return ''
}

function Get-MinimumWingetVersion {
    # Microsoft changed the layout of the pre-indexed package source. A client
    # older than this cannot read the source the server now publishes, so every
    # install fails with 0x8a15000f, "Data required by the source is missing".
    # The message names the source, so the real fault -- a stale client -- is
    # easy to miss. Repairing the client is the only cure.
    return [version]'1.6.0'
}

function Get-WingetVersion([string]$WingetPath = '') {
    $winget = if ($WingetPath) { $WingetPath } else { Get-WingetPath }
    if (-not $winget) { return $null }
    try { $run = Invoke-ChildProcess $winget @('--version') 30 'The winget version check' }
    catch {
        # A winget that Windows will not start is not a winget with an odd
        # version string. It can install nothing, so it must go to the repair.
        if ($_.Exception.Message -match 'Access is denied') { Set-RunScopedFlag 'WingetLaunchDenied' $true }
        Write-Log 'WARN' "Could not read the winget version: $($_.Exception.Message)"
        return $null
    }
    if ($run.ExitCode -ne 0) {
        Write-Log 'WARN' "winget --version exited with code $($run.ExitCode). $(Get-OutputTail $run.Output)"
        return $null
    }
    # The output reads "v1.11.400", and a preview build adds a suffix.
    $match = [regex]::Match([string]$run.Output, 'v?(\d+)\.(\d+)(?:\.(\d+))?')
    if (-not $match.Success) {
        Write-Log 'WARN' "winget reported a version Dingo could not read: $(Get-OutputTail $run.Output)"
        return $null
    }
    $build = if ($match.Groups[3].Success) { [int]$match.Groups[3].Value } else { 0 }
    return New-Object Version ([int]$match.Groups[1].Value), ([int]$match.Groups[2].Value), $build
}

function Test-WingetVersionSupported([string]$WingetPath = '') {
    # A version Dingo cannot read counts as supported. A changed version string
    # must never stop an install that would otherwise have worked.
    Set-RunScopedFlag 'WingetLaunchDenied' $false
    $version = Get-WingetVersion $WingetPath
    $minimum = Get-MinimumWingetVersion
    $denied = Get-RunScopedFlag 'WingetLaunchDenied'
    [PSCustomObject]@{ Supported = (-not $denied -and (-not $version -or $version -ge $minimum)); Version = $version; Minimum = $minimum; Denied = $denied }
}

function Test-EndpointReachable([string]$Url, [int]$TimeoutSeconds = 20) {
    Initialize-DingoWebSession
    try {
        Invoke-WebRequest -Uri $Url -UseBasicParsing -Method Head -TimeoutSec $TimeoutSeconds -ErrorAction Stop | Out-Null
        return $true
    } catch {
        # A server that answers at all has been reached, even when it answers
        # with an error status or refuses HEAD. Only a transport failure means
        # this computer cannot get there, and that is what is worth reporting.
        $response = $null
        try { $response = $_.Exception.Response } catch { $response = $null }
        if ($response) { return $true }
        Write-Log 'WARN' "$Url could not be reached: $($_.Exception.Message)"
        return $false
    }
}

function Get-WebErrorStatus($ErrorRecord) {
    # The status number of a failed web call, or 0 when the call never reached
    # a server at all. Reading it must never raise a second fault.
    try {
        $response = $ErrorRecord.Exception.Response
        if (-not $response) { return 0 }
        return [int]$response.StatusCode
    } catch { return 0 }
}

function Get-DownloadFailureAdvice([string]$Url, $ErrorRecord) {
    # A raw .NET message such as "The remote name could not be resolved" names
    # neither the cause nor the cure. Turn the common network faults into the
    # sentence that says what to do next. An empty answer means Dingo has
    # nothing to add, and the original message is used on its own.
    switch (Get-WebErrorStatus $ErrorRecord) {
        407 { return 'The network proxy asked for a sign-in that Dingo cannot give. Ask whoever runs the proxy to allow this address, then try again.' }
        429 { return 'The server has been asked too many times and refused this one. Wait a while, then try again.' }
    }
    if (-not (Test-EndpointReachable $Url)) {
        return "This computer cannot reach $Url. Check the network, the proxy, and any firewall rule, then try again."
    }
    return ''
}

function New-DownloadFailure([string]$What, [string]$Url, $ErrorRecord) {
    $advice = Get-DownloadFailureAdvice $Url $ErrorRecord
    $detail = $ErrorRecord.Exception.Message
    if ($advice) { return "$What could not be downloaded from $Url. $advice The server said: $detail" }
    return "$What could not be downloaded from $Url. $detail"
}

function Initialize-DingoWebSession {
    # Two settings every download in this session needs. Windows PowerShell 5.1
    # can still offer an older protocol than the server will accept. And a
    # company proxy that asks who you are gets no answer unless the credentials
    # of the signed-in account are offered, which shows up as a 407 refusal.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try {
        $proxy = [Net.WebRequest]::DefaultWebProxy
        if ($proxy -and -not $proxy.Credentials) {
            $proxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials
        }
    } catch { Write-Log 'WARN' "The proxy credentials could not be set: $($_.Exception.Message)" }
}

function Test-TransientWebFault($ErrorRecord) {
    # Worth trying again: the call never reached a server at all, or the server
    # said it is busy or broken just now. A refusal that will read the same in
    # ten seconds -- not found, forbidden, or a rate limit counted by the hour
    # -- is never retried, because repeating it only wastes the person's time.
    $status = Get-WebErrorStatus $ErrorRecord
    return ($status -eq 0 -or $status -eq 408 -or ($status -ge 500 -and $status -le 599))
}

function Invoke-WithDownloadRetry([scriptblock]$Download, [string]$What, [int]$Attempts = 3) {
    # One dropped packet used to fail a whole install. The wait grows between
    # tries so a server that is briefly busy is given room to recover.
    for ($attempt = 1; $true; $attempt++) {
        try { return (& $Download) }
        catch {
            if ($attempt -ge $Attempts -or -not (Test-TransientWebFault $_)) { throw }
            $wait = 2 * $attempt
            Write-Log 'WARN' "$What failed on try $attempt of $Attempts : $($_.Exception.Message) Waiting $wait seconds, then trying again."
            Start-Sleep -Seconds $wait
        }
    }
}

function Format-ByteSize([int64]$Bytes) {
    if ($Bytes -lt 0) { return 'an unknown amount' }
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function Get-FreeSpaceBytes([string]$Path) {
    # -1 means the drive could not be asked, which must never block an install.
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))
        if (-not $root) { return [int64](-1) }
        $drive = New-Object IO.DriveInfo $root
        if (-not $drive.IsReady) { return [int64](-1) }
        return [int64]$drive.AvailableFreeSpace
    } catch { return [int64](-1) }
}

function Assert-EnoughFreeSpace([string]$Path, [int64]$RequiredBytes, [string]$What) {
    # A download or an unpack that runs the disk dry leaves a half-written tool
    # and an error about a file handle. Ask the drive while there is still room
    # to say something the reader can act on.
    $free = Get-FreeSpaceBytes $Path
    if ($free -lt 0) { Write-Log 'WARN' "The free space on the drive holding $Path could not be read, so the size was not checked."; return }
    if ($free -ge $RequiredBytes) { return }
    throw "$What needs about $(Format-ByteSize $RequiredBytes) on the drive holding $Path, and only $(Format-ByteSize $free) is free. Make room, then try again."
}

function Test-FileIsLocked([string]$Path) {
    # A tool that is open right now cannot be replaced. Windows reports that as
    # a plain access refusal part-way through, so it is asked about first.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
        $stream.Dispose()
        return $false
    } catch { return $true }
}

function Get-WingetRepairEndpoints {
    # Repair-WinGetPackageManager downloads App Installer itself, so that
    # address is always needed. The gallery is needed only when this computer
    # does not already carry a module new enough to hold the command.
    $endpoints = New-Object Collections.Specialized.OrderedDictionary
    $endpoints.Add('the App Installer download', 'https://aka.ms/getwinget')
    $installed = @(Get-Module -ListAvailable -Name Microsoft.WinGet.Client | Sort-Object Version -Descending)
    if (-not $installed.Count -or $installed[0].Version -lt [version]'1.8.0') {
        $endpoints.Add('the PowerShell Gallery', 'https://www.powershellgallery.com/api/v2/')
    }
    return $endpoints
}

function Repair-WingetClient([int]$TimeoutSeconds = 900) {
    # Microsoft ships a module whose only job is to put a working winget on the
    # machine, dependencies and all. It runs in its own Windows PowerShell so a
    # stuck download cannot hang Dingo, and so the module never has to be
    # loaded into this session.
    if (-not (Test-IsAdministrator)) { throw 'Repairing winget needs administrator rights.' }
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $powershell)) { throw "Windows PowerShell was not found at $powershell." }
    # A repair on a computer with no route out stalls on a download and then
    # fails with a timeout, which reads like a broken repair. Ask the network
    # the question first, so the answer names the network instead.
    $endpoints = Get-WingetRepairEndpoints
    $unreachable = New-Object Collections.ArrayList
    foreach ($name in @($endpoints.Keys)) {
        if (-not (Test-EndpointReachable $endpoints[$name])) { [void]$unreachable.Add("$name ($($endpoints[$name]))") }
    }
    if ($unreachable.Count) {
        throw "This computer cannot reach $($unreachable -join ' or '), so winget cannot be repaired here. Check the network, the proxy, and any firewall rule, then try again."
    }
    # Repair-WinGetPackageManager arrived in module version 1.8, so the module
    # being present is not enough. A computer carrying an older copy has to be
    # brought up to that version before the command exists at all.
    $repairScript = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
# This runs in its own PowerShell, so it needs the proxy answer of its own.
try {
    $proxy = [Net.WebRequest]::DefaultWebProxy
    if ($proxy -and -not $proxy.Credentials) { $proxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials }
} catch { }
$minimum = [version]'1.8.0'
$module = Get-Module -ListAvailable -Name Microsoft.WinGet.Client |
    Sort-Object Version -Descending | Select-Object -First 1
if (-not $module -or $module.Version -lt $minimum) {
    Get-PackageProvider -Name NuGet -ForceBootstrap | Out-Null
    Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -MinimumVersion $minimum -Scope AllUsers -Force -AllowClobber
}
Import-Module Microsoft.WinGet.Client -MinimumVersion $minimum
if (-not (Get-Command Repair-WinGetPackageManager -ErrorAction SilentlyContinue)) {
    throw "The Microsoft.WinGet.Client module on this computer has no Repair-WinGetPackageManager command. Install App Installer by hand from https://aka.ms/getwinget."
}
Repair-WinGetPackageManager -AllUsers -Latest
'@
    $arguments = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-Command',$repairScript)
    Write-Log 'INFO' 'Repairing winget with Repair-WinGetPackageManager.'
    $run = Invoke-ChildProcess $powershell $arguments $TimeoutSeconds 'The winget repair'
    Write-Log 'DEBUG' "winget repair exit code $($run.ExitCode). $(Get-OutputTail $run.Output)"
    if ($run.ExitCode -ne 0) { throw "The repair command failed with code $($run.ExitCode). $(Get-OutputTail $run.Output)" }
}

function Get-RunScopedFlag([string]$Name) {
    [bool](Get-Variable -Name $Name -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
}

function Set-RunScopedFlag([string]$Name, [bool]$Value) {
    Set-Variable -Name $Name -Scope Script -Value $Value
}

function Complete-WingetRepair([string]$Action) {
    # The tail both repair paths share. Repair-WinGetPackageManager leaves the
    # client in a new package folder, so it has to be found again, and the
    # client it left has to be able to read the package source.
    $repaired = Get-WingetPath
    if (-not $repaired) { throw "The winget $Action reported success, but winget is still not on this computer. Install App Installer from https://aka.ms/getwinget, then try again." }
    $after = Test-WingetVersionSupported $repaired
    if ($after.Denied) {
        throw "The winget $Action finished, but Windows still will not start winget for $env:USERNAME. Sign in once as $env:USERNAME so Windows sets up App Installer for that account, then try again."
    }
    if (-not $after.Supported) {
        throw "The winget $Action finished, but winget still reports version $($after.Version), below $($after.Minimum). Install the latest App Installer from https://aka.ms/getwinget, then try again."
    }
    Write-Log 'INFO' "The winget $Action finished and winget now reports version $($after.Version)."
    Set-RunScopedFlag 'WingetVersionVerified' $true
    return $repaired
}

function Resolve-UsableWinget([string]$WingetPath) {
    # Returns a winget that can read the package source, installing or repairing
    # the client once per run when it is absent or too old. Checking costs one
    # fast process call, and only until the first pass, because only a repair
    # can change the answer.
    if (-not $WingetPath) {
        # Windows Server, an LTSC build, and some locked-down images carry no
        # App Installer at all. Repair-WinGetPackageManager puts one down, so
        # the same command that mends an old client also supplies a missing one.
        Write-Log 'WARN' 'winget is not on this computer.'
        if (Get-RunScopedFlag 'WingetRepairAttempted') {
            throw 'winget is not on this computer, and the repair earlier in this run did not supply it. Install App Installer from https://aka.ms/getwinget, then try again.'
        }
        Set-RunScopedFlag 'WingetRepairAttempted' $true
        if (-not (Test-IsAdministrator)) {
            throw 'winget is not on this computer. Run Dingo as an administrator so it can install winget, or install App Installer from https://aka.ms/getwinget yourself.'
        }
        Repair-WingetClient
        return (Complete-WingetRepair 'install')
    }
    if (Get-RunScopedFlag 'WingetVersionVerified') { return $WingetPath }
    $check = Test-WingetVersionSupported $WingetPath
    if ($check.Supported) {
        if ($check.Version) { Write-Log 'INFO' "winget reports version $($check.Version)." }
        Set-RunScopedFlag 'WingetVersionVerified' $true
        return $WingetPath
    }
    if ($check.Denied) {
        Write-Log 'WARN' "Windows would not start winget for $env:USERNAME (Access is denied), so Dingo repairs it for every account."
        if (Get-RunScopedFlag 'WingetRepairAttempted') {
            throw "Windows will not start winget for $env:USERNAME, and the repair earlier in this run did not fix it. Sign in once as $env:USERNAME so Windows sets up App Installer for that account, or install App Installer from https://aka.ms/getwinget, then try again."
        }
        Set-RunScopedFlag 'WingetRepairAttempted' $true
        if (-not (Test-IsAdministrator)) {
            throw "Windows will not start winget for $env:USERNAME. Run Dingo as an administrator so it can repair winget, or install App Installer from https://aka.ms/getwinget yourself."
        }
        Repair-WingetClient
        return (Complete-WingetRepair 'repair')
    }
    Write-Log 'WARN' "winget $($check.Version) is older than $($check.Minimum), so it cannot read the current package source."
    if (Get-RunScopedFlag 'WingetRepairAttempted') {
        throw "winget $($check.Version) is too old to install anything, and the repair earlier in this run did not fix it. Install the latest App Installer from https://aka.ms/getwinget, then try again."
    }
    Set-RunScopedFlag 'WingetRepairAttempted' $true
    if (-not (Test-IsAdministrator)) {
        throw "winget $($check.Version) is too old to install anything. Run Dingo as an administrator so it can repair winget, or install the latest App Installer from https://aka.ms/getwinget yourself."
    }
    Repair-WingetClient
    return (Complete-WingetRepair 'repair')
}

function Get-UninstallEntry([string]$Match) {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction Stop)) {
            $values = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
            $displayName = [string](Get-JsonField $values 'DisplayName' '')
            if ($displayName -and $displayName -like $Match) {
                return [PSCustomObject]@{
                    Name = $displayName
                    Version = [string](Get-JsonField $values 'DisplayVersion' '')
                    Location = [string](Get-JsonField $values 'InstallLocation' '')
                }
            }
        }
    }
    return $null
}

function Get-DisplayVersion([string]$Version) {
    # A .NET build stamps its git commit onto the product version, so Timeline
    # Explorer reports 2026.5.0+74bece05a5... Everything after the plus is build
    # metadata and means nothing to the person reading the card.
    if ([string]::IsNullOrWhiteSpace($Version)) { return '' }
    $trimmed = $Version.Trim()
    $plus = $trimmed.IndexOf('+')
    if ($plus -gt 0) { $trimmed = $trimmed.Substring(0, $plus) }
    return $trimmed
}

function Find-ToolDetectionRule($rule) {
        if ($rule.Kind -eq 'uninstall-key') {
            $entry = Get-UninstallEntry $rule.Match
            if ($entry) { return [PSCustomObject]@{ Version=(Get-DisplayVersion $entry.Version); Evidence="Windows lists it as '$($entry.Name)'." } }
        } elseif ($rule.Kind -eq 'file') {
            $path = Expand-ToolRootPath $rule.Path
            if ($path.Contains('*') -or $path.Contains('?')) {
                # A wildcard lets a rule match a versioned folder, such as the
                # .NET runtime, whose exact patch number is not known in advance.
                $matches = @(try { Get-Item -Path $path -ErrorAction Stop | Sort-Object Name -Descending }
                    catch [System.Management.Automation.ItemNotFoundException] { })
                if ($matches.Count) {
                    $item = $matches[0]
                    $version = if ($item.PSIsContainer) { $item.Name } else {
                        try { Get-DisplayVersion ([string]$item.VersionInfo.ProductVersion) } catch { '' }
                    }
                    return [PSCustomObject]@{ Version=$version; Evidence="Found $($item.FullName)." }
                }
            } elseif (Test-Path -LiteralPath $path -PathType Leaf) {
                $version = ''
                try { $version = Get-DisplayVersion ([string](Get-Item -LiteralPath $path -ErrorAction Stop).VersionInfo.ProductVersion) } catch { $version = '' }
                return [PSCustomObject]@{ Version=$version; Evidence="Found $path." }
            }
        } elseif ($rule.Kind -eq 'command') {
            $command = Get-Command $rule.Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($command) { return [PSCustomObject]@{ Version=''; Evidence="Found $($command.Source) on the PATH." } }
        }
    return $null
}

function Get-RestartInstruction([string[]]$SettingNames, [string]$ThenDo = 'Then click Read settings again.') {
    # The last sentence differs by where it is read. A window has a button to
    # press; a command line has a command to run again.
    $names = @($SettingNames | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
    if ($names.Count -eq 1) {
        return "$($names[0]) needs you to sign out and back in, or restart Windows, before it can finish applying. $ThenDo"
    }
    if ($names.Count -gt 1) {
        return "These settings need you to sign out and back in, or restart Windows, before they can finish applying: $($names -join ', '). $ThenDo"
    }
    "Sign out and back in, or restart Windows, to finish applying the selected settings. $ThenDo"
}

function Show-RestartNotice([string]$Message) {
    # The sentence at the foot of the window is easy to miss, and a setting
    # that is not finished looks finished. So the same words are also put in
    # front of the person as a box they must dismiss. There is no window
    # during a test run, and no box is shown then.
    if (-not (Get-Variable -Name DingoWindow -Scope Script -ErrorAction SilentlyContinue)) { return $false }
    if (-not $script:DingoWindow) { return $false }
    try {
        [void][Windows.MessageBox]::Show($script:DingoWindow, $Message, 'Sign out to finish applying', 'OK', 'Exclamation')
        return $true
    } catch {
        Write-Log 'WARN' "Could not show the restart notice: $($_.Exception.Message)"
        return $false
    }
}

function Set-SummaryEmphasis($Control, [bool]$Strong) {
    # Plain grey for ordinary results, and the warning colour when something
    # is still waiting on the person.
    if (-not $Control -or -not $Control.PSObject.Properties['Foreground']) { return }
    $Control.Foreground = if ($Strong) { '#8A2B21' } else { '#334E68' }
    $Control.FontWeight = if ($Strong) { 'Bold' } else { 'Normal' }
}

function Get-ToolDetection($Tool) {
    $matched = New-Object Collections.ArrayList
    $missing = New-Object Collections.ArrayList
    $mode = [string](Get-JsonField $Tool 'DetectMode' 'any')
    foreach ($rule in @($Tool.Detect)) {
        $found = Find-ToolDetectionRule $rule
        if ($found) { [void]$matched.Add($found); if ($mode -eq 'any') { break } }
        else {
            $label = switch ($rule.Kind) { 'file' { $rule.Path }; 'command' { $rule.Command }; default { $rule.Match } }
            [void]$missing.Add([string]$label)
        }
    }
    $complete = if ($mode -eq 'all') { $matched.Count -gt 0 -and $missing.Count -eq 0 } else { $matched.Count -gt 0 }
    [PSCustomObject]@{
        Complete=$complete; MatchedCount=$matched.Count; RequiredCount=@($Tool.Detect).Count; Mode=$mode
        Version=$(if ($matched.Count) { $matched[0].Version } else { '' })
        Evidence=(@($matched | ForEach-Object { $_.Evidence }) -join ' '); Missing=@($missing)
    }
}

function Find-InstalledTool($Tool) {
    $detection = Get-ToolDetection $Tool
    if ($detection.Complete) { return $detection }
    return $null
}

function ConvertFrom-WingetListOutput([string]$Output, [string]$PackageId, [string]$Source = 'winget') {
    # winget has no machine-readable list, so its table is read by the package
    # id, which never holds a space. After the id come the installed version and,
    # when there is one, the newer version. A list filtered by --source leaves
    # the Source column out; an unfiltered one ends each row with it, so a last
    # word that names the source is dropped. A version winget cannot pin down is
    # shown as '< 1.2' or '> 1.2', so a lone < or > joins the next word.
    # The spinner redraws with a bare carriage return, so both line ends split.
    # One id can hold more than one row, such as the x64 and x86 .NET runtimes.
    $rows = New-Object Collections.ArrayList
    foreach ($line in @(([string]$Output) -split '[\r\n]+')) {
        $words = @($line.Trim() -split '\s+' | Where-Object { $_ })
        $index = -1
        for ($i = 0; $i -lt $words.Count; $i++) { if ($words[$i] -ieq $PackageId) { $index = $i; break } }
        if ($index -lt 0) { continue }
        $rest = New-Object Collections.ArrayList
        for ($i = $index + 1; $i -lt $words.Count; $i++) {
            if ($words[$i] -in @('<','>') -and $i + 1 -lt $words.Count) { [void]$rest.Add("$($words[$i]) $($words[$i + 1])"); $i++ }
            else { [void]$rest.Add($words[$i]) }
        }
        if ($rest.Count -gt 1 -and $Source -and [string]$rest[$rest.Count - 1] -ieq $Source) { $rest.RemoveAt($rest.Count - 1) }
        if (-not $rest.Count) { continue }
        $available = if ($rest.Count -ge 2) { [string]$rest[1] } else { '' }
        [void]$rows.Add([PSCustomObject]@{ Installed=[string]$rest[0]; Available=$available })
    }
    if (-not $rows.Count) { return $null }
    $newer = @($rows | Where-Object { $_.Available }) | Select-Object -First 1
    if ($newer) { return $newer }
    return $rows[0]
}

function Compare-ToolVersion([string]$Left, [string]$Right) {
    # -1, 0 or 1 when both read as dotted numbers, such as v2.26.0 or 3.13.368.
    # $null when either one does not, so the caller falls back to 'different'.
    $parse = {
        param($text)
        $clean = ([string]$text).Trim() -replace '^[vV]', ''
        if ($clean -notmatch '^\d+(\.\d+){0,3}$') { return $null }
        $parts = @($clean -split '\.')
        while ($parts.Count -lt 2) { $parts += '0' }
        return [version]($parts -join '.')
    }
    $a = & $parse $Left
    $b = & $parse $Right
    if ($null -eq $a -or $null -eq $b) { return $null }
    return $a.CompareTo($b)
}

function New-ToolUpdateStatus([string]$Id, [string]$Status, [string]$Installed = '', [string]$Latest = '', [string]$Message = '') {
    # Current: nothing newer. Available: a newer version is out. Unknown: the
    # latest is known but what is installed is not, so only an update can make
    # sure. SelfManaged: the tool's own installer checks each file as it runs.
    # NotListed: winget does not match the tool to its package, so it can
    # neither compare nor safely update it. Failed: the check did not finish,
    # so nothing is claimed either way.
    [PSCustomObject]@{ Id=$Id; Status=$Status; Installed=$Installed; Latest=$Latest; Message=$Message }
}

function Get-PipPackageName([string]$Requirement) {
    # 'dissect[full]>=3.1' is the package 'dissect'.
    return ([string]$Requirement -replace '\[.*$', '' -replace '(==|>=|<=|~=|!=|<|>).*$', '').Trim()
}

function Get-ToolUpdateStatus($Tool) {
    # Only reads. Nothing is downloaded, installed, or repaired here, so it is
    # safe to run in the background while the window is open.
    $id = [string]$Tool.Id
    try {
        switch ($Tool.InstallKind) {
            'winget' {
                $winget = Get-WingetPath
                if (-not $winget) { return (New-ToolUpdateStatus $id 'Failed' -Message 'winget is not on this computer, so the version could not be checked.') }
                $arguments = @('list','--id',$Tool.Package,'--exact','--source',$Tool.Source,'--accept-source-agreements','--disable-interactivity')
                $run = Invoke-ChildProcess $winget $arguments 120 "The winget version check of $($Tool.Package)" (New-Object Text.UTF8Encoding $false) -KeepLines
                Write-Log 'DEBUG' "winget list exit code $($run.ExitCode) for $($Tool.Package): $(Get-OutputTail (Remove-ProgressNoise $run.Output) 600)"
                # The table is read from the lines as winget wrote them, because
                # the noise filter joins them into one.
                $row = ConvertFrom-WingetListOutput $run.Output $Tool.Package $Tool.Source
                if (-not $row) {
                    return (New-ToolUpdateStatus $id 'NotListed' -Message "winget does not list $($Tool.Package) as installed, so it cannot say whether a newer version is out. The tool may have been installed another way.")
                }
                if ($row.Available) { return (New-ToolUpdateStatus $id 'Available' $row.Installed $row.Available "winget offers $($row.Available).") }
                return (New-ToolUpdateStatus $id 'Current' $row.Installed $row.Installed 'winget offers nothing newer.')
            }
            'github-release' {
                $release = Get-GitHubLatestRelease $Tool.Repo 30
                $tag = [string](Get-JsonField $release 'tag_name' '')
                if (-not $tag) { return (New-ToolUpdateStatus $id 'Failed' -Message "GitHub named no latest release for $($Tool.Repo).") }
                return (Get-ReleaseToolStatus $Tool $tag $tag)
            }
            'mega-page' {
                $offer = Get-MegaPageOffer $Tool
                $name = [string]$offer.Info.Name
                $label = Get-ReleaseVersionNumber $name
                if (-not $label) { $label = $name }
                return (Get-ReleaseToolStatus $Tool $name $label)
            }
            'python-venv' {
                $venvPython = Join-Path (Expand-ToolRootPath $Tool.Dest) 'Scripts\python.exe'
                if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) { return (New-ToolUpdateStatus $id 'Failed' -Message "The venv Python $venvPython is not there.") }
                $several = @($Tool.Packages).Count -gt 1
                $installedParts = New-Object Collections.ArrayList
                $latestParts = New-Object Collections.ArrayList
                $newer = $false
                foreach ($requirement in @($Tool.Packages)) {
                    # A pinned package is never moved by an update, so it has nothing to report.
                    if ($requirement -match '==') { continue }
                    $name = Get-PipPackageName $requirement
                    $run = Invoke-ChildProcess $venvPython @('-c','import importlib.metadata,sys; print(importlib.metadata.version(sys.argv[1]))',$name) 60 "Reading the installed $name version"
                    $have = ([string]$run.Output).Trim()
                    if ($run.ExitCode -ne 0 -or -not $have) { return (New-ToolUpdateStatus $id 'Failed' -Message "The venv could not name its $name version. $(Get-OutputTail $run.Output)") }
                    Initialize-DingoWebSession
                    $pypi = Invoke-RestMethod -Uri "https://pypi.org/pypi/$name/json" -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
                    $latest = [string](Get-JsonField (Get-JsonField $pypi 'info' $null) 'version' '')
                    if (-not $latest) { return (New-ToolUpdateStatus $id 'Failed' -Message "PyPI named no version for $name.") }
                    [void]$installedParts.Add($(if ($several) { "$name $have" } else { $have }))
                    [void]$latestParts.Add($(if ($several) { "$name $latest" } else { $latest }))
                    $order = Compare-ToolVersion $have $latest
                    if (($null -eq $order -and $have -ne $latest) -or ($null -ne $order -and $order -lt 0)) { $newer = $true }
                }
                if (-not $installedParts.Count) { return (New-ToolUpdateStatus $id 'Current' -Message 'Every package is pinned to a version.') }
                $status = if ($newer) { 'Available' } else { 'Current' }
                return (New-ToolUpdateStatus $id $status ($installedParts -join ', ') ($latestParts -join ', ') "PyPI offers $($latestParts -join ', ').")
            }
            default {
                return (New-ToolUpdateStatus $id 'SelfManaged' -Message "The author's install script compares each file with the published one when it runs, and downloads only what changed.")
            }
        }
    } catch {
        return (New-ToolUpdateStatus $id 'Failed' -Message "The version check did not finish: $($_.Exception.Message)")
    }
}

function Get-MissingToolRequirements($Tool) {
    foreach ($id in @($Tool.Requires)) {
        $required = Get-ToolCatalog | Where-Object Id -eq $id | Select-Object -First 1
        if (-not $required) { [string]$id }
        elseif (-not (Find-InstalledTool $required)) { [string]$required.Name }
    }
}

function Install-WingetPackage($Tool, [bool]$AllowUpgrade = $false) {
    $TimeoutSeconds = $Tool.TimeoutSeconds
    # An absent winget is handed on rather than refused here, because Dingo can
    # install one when it holds administrator rights.
    $winget = Resolve-UsableWinget (Get-WingetPath)
    $arguments = @(
        'install','--id',$Tool.Package,'--exact','--source',$Tool.Source,'--scope',$Tool.Scope,
        '--accept-package-agreements','--accept-source-agreements','--disable-interactivity','--silent'
    )
    if (-not $AllowUpgrade) { $arguments += '--no-upgrade' }
    if ([string](Get-JsonField $Tool 'InstallerType' '')) { $arguments += @('--installer-type', $Tool.InstallerType) }
    Write-Log 'INFO' "Installing $($Tool.Name): winget $($arguments -join ' ')"
    # winget writes UTF-8 to a pipe, not the OEM code page. install has no
    # switch to hide its progress bars, so strip them before anything logs them.
    $run = Invoke-ChildProcess $winget $arguments $TimeoutSeconds "The winget install of $($Tool.Package)" (New-Object Text.UTF8Encoding $false)
    $output = Remove-ProgressNoise $run.Output
    Write-Log 'DEBUG' "winget exit code $($run.ExitCode) for $($Tool.Package): $output"
    # SOURCE_DATA_MISSING (0x8A15000F) straight after App Installer was first
    # registered for this account: the client is there, but the package
    # source it reads is a package of its own that this account never got.
    # Mend the source once per run, then try this install one more time.
    if ($run.ExitCode -eq -1978335217 -and -not (Get-RunScopedFlag 'WingetSourceRepairAttempted')) {
        Set-RunScopedFlag 'WingetSourceRepairAttempted' $true
        if (Repair-WingetSource $winget) {
            Write-Log 'INFO' "Trying the $($Tool.Name) install again now that the winget source is mended."
            $run = Invoke-ChildProcess $winget $arguments $TimeoutSeconds "The winget install of $($Tool.Package)" (New-Object Text.UTF8Encoding $false)
            $output = Remove-ProgressNoise $run.Output
            Write-Log 'DEBUG' "winget exit code $($run.ExitCode) for $($Tool.Package): $output"
        }
    }
    # UPDATE_NOT_APPLICABLE (0x8A15002B), or PACKAGE_ALREADY_INSTALLED
    # (0x8A150061) when --no-upgrade prevented an implicit upgrade. The shared
    # executor still verifies installation using the catalog's detection rules.
    if ($run.ExitCode -eq -1978335189 -or (-not $AllowUpgrade -and $run.ExitCode -eq -1978335135)) {
        Write-Log 'INFO' "$($Tool.Name) is already installed; winget made no change."
        return
    }
    if ($run.ExitCode -ne 0) {
        # SOURCE_DATA_MISSING (0x8A15000F). A supported client still reports it
        # when the local source cache is damaged or the machine cannot reach
        # the source, so say what to try rather than only quoting winget.
        $hint = if ($run.ExitCode -eq -1978335217) {
            " The winget package source could not be opened. Run 'winget source reset --force' as an administrator, and check this computer can reach https://cdn.winget.microsoft.com."
        } else { '' }
        throw "winget exited with code $($run.ExitCode) for $($Tool.Package). $(Get-OutputTail $output)$hint"
    }
}

function Get-WingetSourcePackageUrl { 'https://cdn.winget.microsoft.com/cache/source.msix' }

function Test-WingetSourceReadable([string]$Winget) {
    # A search that names no real package still has to open the source first,
    # so its exit code says whether the source can be read at all.
    $run = Invoke-ChildProcess $Winget @('search','--id','Microsoft.PowerShell','--exact','--source','winget','--accept-source-agreements','--disable-interactivity') 120 'The winget source check' (New-Object Text.UTF8Encoding $false)
    return ($run.ExitCode -ne -1978335217)
}

function Repair-WingetSource([string]$Winget) {
    # Returns $true when the winget source can be read afterwards. First the
    # command winget itself suggests; then, if that is not enough, the source
    # package installed straight from Microsoft's winget address.
    Write-Log 'WARN' "winget could not open its package source for $env:USERNAME. Dingo resets the source and tries again."
    try {
        $reset = Invoke-ChildProcess $Winget @('source','reset','--force','--disable-interactivity') 180 'The winget source reset' (New-Object Text.UTF8Encoding $false)
        Write-Log 'DEBUG' "winget source reset exit code $($reset.ExitCode). $(Get-OutputTail (Remove-ProgressNoise $reset.Output))"
        if (Test-WingetSourceReadable $Winget) { Write-Log 'INFO' 'The winget source reset worked.'; return $true }
    } catch { Write-Log 'WARN' "The winget source reset failed: $($_.Exception.Message)" }
    $url = Get-WingetSourcePackageUrl
    $path = Join-Path ([IO.Path]::GetTempPath()) ("dingo-winget-source-{0}.msix" -f [Guid]::NewGuid().ToString('N'))
    try {
        Initialize-DingoWebSession
        try {
            Invoke-WithDownloadRetry { Invoke-WebRequest -Uri $url -OutFile $path -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop } 'The winget source download'
        } catch { throw (New-DownloadFailure 'The winget package source' $url $_) }
        # Add-AppxPackage checks the Microsoft signature on the package itself.
        Add-AppxPackage -Path $path -ErrorAction Stop
        Write-Log 'INFO' "Installed the winget package source for $env:USERNAME from $url."
        if (Test-WingetSourceReadable $Winget) { return $true }
        Write-Log 'WARN' 'winget still cannot open its package source after the source package was installed.'
    } catch {
        Write-Log 'WARN' "Could not install the winget package source: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    return $false
}

function ConvertTo-NativeArgument([AllowEmptyString()][string]$Value) {
    # Windows CRT argv rules: escape quotes and double trailing backslashes.
    if ($Value.IndexOf([char]0) -ge 0) { throw 'A process argument contains a null character.' }
    return '"' + [regex]::Replace([regex]::Replace($Value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
}

function Initialize-ProcessOutputReader {
    if ('Dingo.ProcessOutput' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System.IO;
using System.Text;
using System.Threading.Tasks;
using System.Runtime.InteropServices;
using System.ComponentModel;
namespace Dingo {
    public sealed class InstallerJob : System.IDisposable {
        [StructLayout(LayoutKind.Sequential)] struct BasicLimits {
            public long PerProcess, PerJob; public uint Flags; public System.UIntPtr Min, Max;
            public uint ActiveLimit; public System.UIntPtr Affinity; public uint Priority, Scheduling;
        }
        [StructLayout(LayoutKind.Sequential)] struct IoCounters { public ulong A,B,C,D,E,F; }
        [StructLayout(LayoutKind.Sequential)] struct Limits {
            public BasicLimits Basic; public IoCounters Io; public System.UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
        }
        [StructLayout(LayoutKind.Sequential)] struct Accounting {
            public long A,B,C,D; public uint Faults, Total, Active, Terminated;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern System.IntPtr CreateJobObject(System.IntPtr security, string name);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetInformationJobObject(System.IntPtr job, int kind, ref Limits info, uint size);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool QueryInformationJobObject(System.IntPtr job, int kind, out Accounting info, uint size, System.IntPtr length);
        [DllImport("kernel32.dll", SetLastError=true)] static extern bool AssignProcessToJobObject(System.IntPtr job, System.IntPtr process);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(System.IntPtr handle);
        System.IntPtr handle;
        public InstallerJob() {
            handle=CreateJobObject(System.IntPtr.Zero,null);
            if (handle==System.IntPtr.Zero) throw new Win32Exception();
            var limits=new Limits(); limits.Basic.Flags=0x2000;
            if (!SetInformationJobObject(handle,9,ref limits,(uint)Marshal.SizeOf(typeof(Limits)))) { var error=new Win32Exception(); Dispose(); throw error; }
        }
        public void Assign(System.Diagnostics.Process process) {
            if (!AssignProcessToJobObject(handle,process.Handle)) throw new Win32Exception();
        }
        public uint ActiveProcesses {
            get { Accounting info; if (!QueryInformationJobObject(handle,1,out info,(uint)Marshal.SizeOf(typeof(Accounting)),System.IntPtr.Zero)) throw new Win32Exception(); return info.Active; }
        }
        public void Dispose() { if (handle!=System.IntPtr.Zero) { CloseHandle(handle); handle=System.IntPtr.Zero; } }
    }
    public static class ProcessOutput {
        public static async Task<string> ReadTailAsync(StreamReader reader) {
            var tail = new StringBuilder();
            var buffer = new char[4096];
            int count;
            while ((count = await reader.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0) {
                tail.Append(buffer, 0, count);
                if (tail.Length > 65536) tail.Remove(0, tail.Length - 65536);
            }
            return tail.ToString();
        }
    }
}
'@
}

function Stop-InstallerProcessTree($Process) {
    if ($Process.HasExited) { return }
    $stop = New-Object Diagnostics.ProcessStartInfo
    $stop.FileName = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    $stop.Arguments = "/PID $($Process.Id) /T /F"
    $stop.UseShellExecute = $false
    $stop.CreateNoWindow = $true
    $stop.RedirectStandardOutput = $true
    $stop.RedirectStandardError = $true
    $killer = $null
    try {
        $killer = [Diagnostics.Process]::Start($stop)
        $discardOutput = $killer.StandardOutput.ReadToEndAsync()
        $discardError = $killer.StandardError.ReadToEndAsync()
        if (-not $killer.WaitForExit(5000)) { $killer.Kill() }
        elseif ($killer.ExitCode -ne 0) { Write-Log 'WARN' "Process-tree termination returned $($killer.ExitCode): $($discardError.Result)" }
    } catch { Write-Log 'WARN' "Process-tree termination failed: $($_.Exception.Message)" }
    finally { if ($killer) { $killer.Dispose() } }
    if (-not $Process.HasExited) { try { $Process.Kill() } catch { Write-Log 'WARN' 'Installer process could not be stopped.' } }
    [void]$Process.WaitForExit(5000)
}

function Invoke-ChildProcess([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds, [string]$Label, [Text.Encoding]$PipeEncoding = $null, [switch]$KeepLines) {
    # Start-Process -PassThru does not keep the process handle, so its ExitCode
    # stays empty and a success would look like a failure. Own the handle here.
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    if ($TimeoutSeconds -lt 1 -or $TimeoutSeconds -gt 14400) { throw 'Process timeout must be between 1 and 14400 seconds.' }
    Initialize-ProcessOutputReader
    $startInfo.Arguments = (@($Arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # Without this the pipes are read in the OEM code page, which suits
    # powershell.exe but garbles a child that writes UTF-8.
    if ($PipeEncoding) {
        $startInfo.StandardOutputEncoding = $PipeEncoding
        $startInfo.StandardErrorEncoding = $PipeEncoding
    }
    $process = $null
    $job = New-Object Dingo.InstallerJob
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $process = [Diagnostics.Process]::Start($startInfo)
        try { $job.Assign($process) } catch {
            Stop-InstallerProcessTree $process
            throw "Could not assign the installer to a process job; execution stopped: $($_.Exception.Message)"
        }
        # Read both pipes while the process runs, or a full pipe buffer deadlocks it.
        $standardOutput = [Dingo.ProcessOutput]::ReadTailAsync($process.StandardOutput)
        $standardError = [Dingo.ProcessOutput]::ReadTailAsync($process.StandardError)
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $job.Dispose()
            throw "$Label timed out after $TimeoutSeconds seconds. Process-tree termination was attempted; installation may be partial and detached installer services may still be active. Inspect the workstation before retrying."
        }
        while ($job.ActiveProcesses -gt 0) {
            if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $job.Dispose()
                throw "$Label descendants timed out after $TimeoutSeconds seconds; installation may be partial. Inspect before retrying."
            }
            Start-Sleep -Milliseconds 50
        }
        if (-not $standardOutput.Wait(5000) -or -not $standardError.Wait(5000)) { throw "$Label exited but its output pipes stayed open. A descendant may still be running; inspect before retrying." }
        # Output is squeezed onto one line for the log, unless the caller reads
        # a table from it and needs the lines as they were.
        $output = if ($KeepLines) { [string]$standardOutput.Result + "`n" + [string]$standardError.Result }
            else { (([string]$standardOutput.Result + ' ' + [string]$standardError.Result) -replace '\s+',' ').Trim() }
        return [PSCustomObject]@{ ExitCode = $process.ExitCode; Output = $output }
    } finally {
        $job.Dispose()
        if ($process) { $process.Dispose() }
    }
}

function Get-OutputTail([string]$Text, [int]$Length = 300) {
    if ($Text.Length -gt $Length) { return $Text.Substring($Text.Length - $Length) }
    return $Text
}

function Remove-ProgressNoise([string]$Text) {
    # winget redraws progress in place, so a redirected run holds every frame:
    # block-character bars, spinner runs such as '- \ | /', and 'NN%' or
    # '12.5 MB / 105 MB' counters. One install can write several KB of them.
    # The mojibake form is the same bar, UTF-8 read in the OEM code page.
    $clean = $Text -replace '(?:[\u2580-\u259F]|\u0393\u00FB.)+', ' '
    $clean = $clean -replace '\d+(?:\.\d+)?\s*[KMGT]?B\s*/\s*\d+(?:\.\d+)?\s*[KMGT]?B', ' '
    $clean = $clean -replace '(?<!\S)\d{1,3}%(?!\S)', ' '
    # A lone '-' or '/' can be real text, so only a run of two or more goes.
    $clean = $clean -replace '(?<!\S)[-\\|/](?:\s+[-\\|/])+(?!\S)', ' '
    return ($clean -replace '\s+', ' ').Trim()
}

function Install-ScriptPackage($Tool) {
    if ($Tool.Url -notmatch '^https://') { throw "The install script for $($Tool.Name) must be fetched over https." }
    $scriptPath = Join-Path $env:TEMP ("Dingo-installer-{0}.ps1" -f [Guid]::NewGuid().ToString('N'))
    try {
        Initialize-DingoWebSession
        Write-Log 'INFO' "Downloading the $($Tool.Name) install script from $($Tool.Url)."
        try {
            Invoke-WithDownloadRetry {
                Invoke-WebRequest -Uri $Tool.Url -OutFile $scriptPath -UseBasicParsing -TimeoutSec 120 -MaximumRedirection 0 -ErrorAction Stop
            } "The $($Tool.Name) install script download"
        }
        catch { throw (New-DownloadFailure "The $($Tool.Name) install script" $Tool.Url $_) }
        # Record what was actually executed, so a run can be audited afterwards.
        $hash = (Get-FileHash -LiteralPath $scriptPath -Algorithm SHA256 -ErrorAction Stop).Hash
        Write-Log 'INFO' "Install script SHA256 $hash for $($Tool.Name)."
        $expected = [string](Get-JsonField $Tool 'Sha256' '')
        $signature = Get-AuthenticodeSignature -LiteralPath $scriptPath -ErrorAction Stop
        Write-OperationJournal 'InstallerProvenance' ([Guid]::NewGuid().ToString('N')) $Tool.Id $Tool.Scope @{
            Url=$Tool.Url; Sha256=$hash; ExpectedSha256=$expected; SignatureStatus=[string]$signature.Status
            Signer=if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { '' }
        }
        if ($expected -and $hash -ine $expected) { throw "Installer SHA256 mismatch for $($Tool.Name); the script was not executed." }
        if (-not $expected) { Write-Log 'WARN' "No expected SHA256 configured for $($Tool.Name). Recorded provenance is not a trust check." }

        # The catalog names the folder with the tools-folder token, so resolve it
        # here and check the result before a folder is made or a script runs.
        $destination = Expand-ToolRootPath $Tool.Dest
        if (-not (Test-PathIsOnLocalDrive $destination)) { throw "The install folder '$destination' for $($Tool.Name) is not a full path on a drive of this computer." }
        if (-not (Test-Path -LiteralPath $destination -PathType Container)) {
            New-Item -ItemType Directory -Path $destination -Force -ErrorAction Stop | Out-Null
            Write-Log 'INFO' "Created $destination."
        }
        # An author's script downloads its own files, so how much room it needs
        # is not knowable here. A drive this close to full is worth saying out
        # loud, but it is a warning: only the script itself can prove it is short.
        $free = Get-FreeSpaceBytes $destination
        if ($free -ge 0 -and $free -lt 1GB) {
            Write-Log 'WARN' "The drive holding $destination has only $(Format-ByteSize $free) free. The $($Tool.Name) install may not fit."
        }
        $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-NonInteractive','-File',$scriptPath,'-Dest',$destination) + @($Tool.Arguments)
        Write-Log 'INFO' "Running the $($Tool.Name) install script into $destination."
        $run = Invoke-ChildProcess (Get-PowerShellHostPath) $arguments $Tool.TimeoutSeconds "The $($Tool.Name) install script"
        Write-Log 'DEBUG' "Install script exit code $($run.ExitCode) for $($Tool.Name): $(Get-OutputTail $run.Output 2000)"
        if ($run.ExitCode -ne 0) {
            throw "The $($Tool.Name) install script exited with code $($run.ExitCode). $(Get-OutputTail $run.Output)"
        }
    } finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
    }
}

function Expand-DingoZipArchive([string]$ArchivePath, [string]$Destination, [switch]$StripRootFolder) {
    # Windows PowerShell 5.1 ships Expand-Archive, but it neither overwrites an
    # existing file nor refuses an entry whose name climbs out of the folder.
    # So every entry is checked first, and only then is anything written.
    #
    # Nothing goes into the destination until the whole archive has been unpacked
    # beside it, the drive has been shown to have room, and every file about to
    # be replaced has been shown to be free. A broken archive, a full drive, or a
    # tool that is open at the time then leaves the working install as it was.
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    $root = ([IO.Path]::GetFullPath($Destination)).TrimEnd('\')
    # A sibling of the destination, so the drive is the same one and moving a
    # file into place is a rename rather than a copy.
    $staging = "$root.dingo-unpack-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $archive = [IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        # Some archives wrap everything in one folder that carries the version,
        # such as Arsenal-Image-Mounter-v3.13.368. Keeping that folder would move
        # every program on each update, and every shortcut pointing at one would
        # break. So the catalog can ask for the wrapper to be taken off.
        $strip = ''
        if ($StripRootFolder) {
            $roots = @(@($archive.Entries | ForEach-Object { (([string]$_.FullName).Replace('\', '/')).Trim('/') } |
                Where-Object { $_ } | ForEach-Object { ($_ -split '/')[0] }) | Sort-Object -Unique)
            if ($roots.Count -ne 1) {
                throw "This download was expected to hold everything in one folder, but it holds $($roots.Count). Nothing was unpacked."
            }
            $strip = $roots[0] + '/'
        }
        $planned = New-Object System.Collections.ArrayList
        foreach ($entry in $archive.Entries) {
            $name = ([string]$entry.FullName).Replace('\', '/')
            if ($strip) {
                if (-not $name.StartsWith($strip, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "The archive entry '$($entry.FullName)' sits outside the '$($roots[0])' folder, so nothing was unpacked."
                }
                $name = $name.Substring($strip.Length)
            }
            $relative = $name.Replace('/', '\')
            if ([string]::IsNullOrWhiteSpace($relative)) { continue }
            if ([IO.Path]::IsPathRooted($relative) -or $relative.Contains(':')) {
                throw "The archive entry '$($entry.FullName)' carries a full path, so nothing was unpacked."
            }
            $target = [IO.Path]::GetFullPath((Join-Path $root $relative))
            if (-not $target.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
                throw "The archive entry '$($entry.FullName)' points outside $root, so nothing was unpacked."
            }
            [void]$planned.Add([PSCustomObject]@{
                Entry = $entry; Target = $target; Relative = $relative
                Staged = [IO.Path]::GetFullPath((Join-Path $staging $relative))
                IsFolder = [string]::IsNullOrEmpty($entry.Name); Length = [int64]$entry.Length
            })
        }
        $files = @($planned | Where-Object { -not $_.IsFolder })
        # The staged copy and the copy already in place both sit on this drive
        # at the same moment, so the archive has to fit on it twice.
        $needed = [int64]0
        foreach ($item in $files) { $needed += $item.Length }
        Assert-EnoughFreeSpace $root ($needed * 2) 'Unpacking this download'

        # Unpack beside the destination, never into it. A broken archive or a
        # drive that fills up then leaves the working install exactly as it was.
        New-Item -ItemType Directory -Path $staging -Force -ErrorAction Stop | Out-Null
        foreach ($item in $files) {
            $stagedParent = [IO.Path]::GetDirectoryName($item.Staged)
            if ($stagedParent -and -not (Test-Path -LiteralPath $stagedParent -PathType Container)) {
                New-Item -ItemType Directory -Path $stagedParent -Force -ErrorAction Stop | Out-Null
            }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($item.Entry, $item.Staged, $true)
        }

        # Every file that is about to be replaced is asked whether it is free.
        # Replacing a tool that is running fails half way through otherwise, and
        # leaves a folder that is neither the old version nor the new one.
        $locked = @($files | Where-Object { Test-FileIsLocked $_.Target } | ForEach-Object { [IO.Path]::GetFileName($_.Target) })
        if ($locked.Count) {
            throw "$(Join-WordList $locked) $(if ($locked.Count -eq 1) { 'is' } else { 'are' }) open right now, so nothing was changed. Close the program, then try again."
        }

        $written = 0
        foreach ($item in $planned) {
            if ($item.IsFolder) {
                if (-not (Test-Path -LiteralPath $item.Target -PathType Container)) {
                    New-Item -ItemType Directory -Path $item.Target -Force -ErrorAction Stop | Out-Null
                }
                continue
            }
            $parent = [IO.Path]::GetDirectoryName($item.Target)
            if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
                New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
            }
            # A move within one drive is a rename, so this stage is quick and
            # the window in which the folder is half old and half new is short.
            Move-Item -LiteralPath $item.Staged -Destination $item.Target -Force -ErrorAction Stop
            $written++
        }
        return $written
    } finally {
        $archive.Dispose()
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Expand-DingoGzipFile([string]$ArchivePath, [string]$Destination, [string]$FileName) {
    # A .gz file holds one compressed file, such as velociraptor-v0.77.3-
    # windows-amd64.exe.gz. The catalog names the file it becomes, so the name
    # inside the download is never used as a path. As with a zip, the file is
    # unpacked beside the destination first and moved in only when it is whole.
    if ([string]::IsNullOrWhiteSpace($FileName) -or $FileName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $FileName -match '^\.+$') {
        throw "'$FileName' is not a usable file name, so nothing was unpacked."
    }
    $root = ([IO.Path]::GetFullPath($Destination)).TrimEnd('\')
    $target = Join-Path $root $FileName
    $staged = "$target.dingo-unpack-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        # The last four bytes of a gzip file give the unpacked size, modulo 4 GiB.
        $source = [IO.File]::OpenRead($ArchivePath)
        try {
            if ($source.Length -lt 18) { throw 'This download is too short to be a .gz file. Nothing was unpacked.' }
            $magic = New-Object byte[] 2
            [void]$source.Read($magic, 0, 2)
            if ($magic[0] -ne 0x1f -or $magic[1] -ne 0x8b) { throw 'This download is not a .gz file. Nothing was unpacked.' }
            [void]$source.Seek(-4, [IO.SeekOrigin]::End)
            $sizeBytes = New-Object byte[] 4
            [void]$source.Read($sizeBytes, 0, 4)
            $needed = [int64][BitConverter]::ToUInt32($sizeBytes, 0)
        } finally { $source.Dispose() }
        # The staged copy and the copy already in place sit on this drive at the
        # same moment, so the file has to fit on it twice.
        Assert-EnoughFreeSpace $root ($needed * 2) 'Unpacking this download'

        $source = [IO.File]::OpenRead($ArchivePath)
        try {
            $gzip = New-Object IO.Compression.GZipStream($source, [IO.Compression.CompressionMode]::Decompress)
            try {
                $output = [IO.File]::Create($staged)
                try { $gzip.CopyTo($output) } finally { $output.Dispose() }
            } finally { $gzip.Dispose() }
        } finally { $source.Dispose() }

        if (Test-FileIsLocked $target) {
            throw "$FileName is open right now, so nothing was changed. Close the program, then try again."
        }
        Move-Item -LiteralPath $staged -Destination $target -Force -ErrorAction Stop
        return 1
    } finally {
        Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
    }
}

function Get-GitHubLatestRelease([string]$Repo, [int]$TimeoutSeconds = 60) {
    Initialize-DingoWebSession
    $uri = "https://api.github.com/repos/$Repo/releases/latest"
    $headers = @{ 'Accept' = 'application/vnd.github+json'; 'User-Agent' = "Dingo/$script:DingoVersion" }
    try {
        return (Invoke-WithDownloadRetry {
            Invoke-RestMethod -Uri $uri -Headers $headers -UseBasicParsing -TimeoutSec $TimeoutSeconds -ErrorAction Stop
        } "Reading the latest $Repo release")
    }
    catch {
        # GitHub answers a computer that is not signed in only 60 times an hour,
        # and it counts by address. A whole office behind one address runs out
        # quickly, and the answer is a bare 403 that never mentions waiting.
        $status = Get-WebErrorStatus $_
        if ($status -eq 403 -or $status -eq 429) {
            throw "GitHub refused to name the latest $Repo release, which almost always means this computer's address has asked too many times this hour. Wait an hour and try again, or download the file by hand from https://github.com/$Repo/releases/latest. The server said: $($_.Exception.Message)"
        }
        if ($status -eq 404) {
            throw "GitHub has no published release for $Repo. Check the repository name in the tool catalog. The server said: $($_.Exception.Message)"
        }
        throw (New-DownloadFailure "The latest $Repo release information" $uri $_)
    }
}

function Get-ToolReleaseRecordPath($Tool) {
    Join-Path (Expand-ToolRootPath $Tool.Dest) '.dingo-release.json'
}

function Read-ToolReleaseRecord($Tool) {
    # What Dingo last unpacked into the tool's folder. A tool put there by hand,
    # or by a Dingo older than 0.8.13, has no record.
    try {
        $path = Get-ToolReleaseRecordPath $Tool
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $record = Read-JsonFileTolerantly $path
        $version = [string](Get-JsonField $record 'version' '')
        if (-not $version) { return $null }
        return [PSCustomObject]@{
            Version=$version; Asset=[string](Get-JsonField $record 'asset' '')
            DetectedVersion=[string](Get-JsonField $record 'detectedVersion' '')
        }
    } catch {
        Write-Log 'WARN' "Could not read the release record of $($Tool.Name): $($_.Exception.Message)"
        return $null
    }
}

function Write-ToolReleaseRecord($Tool, [string]$Version, [string]$Asset) {
    $path = Get-ToolReleaseRecordPath $Tool
    # What the program itself reports now, so a later check can tell that
    # someone has since put another release in the folder by hand.
    $detected = ''
    try { $detected = [string](Get-ToolDetection $Tool).Version } catch { $detected = '' }
    $record = [PSCustomObject]@{ version=$Version; asset=$Asset; detectedVersion=$detected; installedUtc=[DateTime]::UtcNow.ToString('o') }
    Write-Utf8FileAtomically $path (ConvertTo-Json -InputObject $record -Depth 3)
}

function Get-ReleaseVersionNumber([string]$Text) {
    # The dotted number in a tag or file name: 'v5.18' gives 5.18, and
    # 'Arsenal-Image-Mounter-v3.13.368.zip' gives 3.13.368.
    $found = [regex]::Match([string]$Text, '\d+(?:\.\d+)+')
    if ($found.Success) { return $found.Value }
    return ''
}

function Compare-ToolVersionPrefix([string]$Installed, [string]$Release) {
    # A program often reports more parts than its release tag: MemProcFS
    # 5.14.13.203 is release v5.14, and AzCopy 10.32.8.0 is v10.32.8. So only
    # as many parts as the release has are compared. -1 older, 0 the same,
    # 1 newer, or $null when either has no dotted number to compare.
    $have = Get-ReleaseVersionNumber $Installed
    $want = Get-ReleaseVersionNumber $Release
    if (-not $have -or -not $want) { return $null }
    $haveParts = @($have.Split('.'))
    $wantParts = @($want.Split('.'))
    for ($i = 0; $i -lt $wantParts.Count; $i++) {
        $a = if ($i -lt $haveParts.Count) { [decimal]$haveParts[$i] } else { [decimal]0 }
        $b = [decimal]$wantParts[$i]
        if ($a -lt $b) { return -1 }
        if ($a -gt $b) { return 1 }
    }
    return 0
}

function Get-ReleaseToolStatus($Tool, [string]$Latest, [string]$LatestLabel) {
    # Shared by the version check and the install, so the card and the update
    # always agree on whether a download is needed.
    $id = [string]$Tool.Id
    $found = Get-ToolDetection $Tool
    $onDisk = if ($found.Complete) { [string]$found.Version } else { '' }
    $record = Read-ToolReleaseRecord $Tool
    # A record is trusted only while the program still agrees with it. It does
    # not when someone has put another release in the folder by hand since.
    $recordHolds = [bool]$record
    if ($recordHolds -and $onDisk) {
        if ($record.DetectedVersion -and $record.DetectedVersion -ne $onDisk) { $recordHolds = $false }
        elseif (-not $record.DetectedVersion -and (Compare-ToolVersionPrefix $onDisk $record.Version) -eq -1) { $recordHolds = $false }
    }
    if ($recordHolds) {
        $have = Get-ReleaseVersionNumber $record.Version
        if (-not $have) { $have = $record.Version }
        if ($record.Version -eq $Latest) { return (New-ToolUpdateStatus $id 'Current' $have $LatestLabel "$LatestLabel is the latest release, and Dingo's record says it is the one in the folder.") }
        return (New-ToolUpdateStatus $id 'Available' $have $LatestLabel "The latest release is $LatestLabel. Dingo's record says $($record.Version) is in the folder.")
    }
    # No record to trust, so ask the program itself.
    $why = if ($record) { "Dingo's record says $($record.Version), but the program now reports $onDisk, so the record is out of date." } else { 'Dingo has no record of this folder.' }
    $order = Compare-ToolVersionPrefix $onDisk $Latest
    if ($order -eq -1) { return (New-ToolUpdateStatus $id 'Available' $onDisk $LatestLabel "$why The program reports $onDisk, and the latest release is $LatestLabel.") }
    if ($order -eq 0) { return (New-ToolUpdateStatus $id 'Current' $onDisk $LatestLabel "$why The program reports $onDisk, which is the latest release, $LatestLabel.") }
    # Newer than the release, or no number to compare: an update is the only
    # way to be sure, and it writes a record for next time.
    return (New-ToolUpdateStatus $id 'Unknown' $onDisk $LatestLabel "$why The program's own version cannot be compared with the latest release, $LatestLabel, so an update installs it and records it.")
}

function Install-GitHubReleasePackage($Tool, [bool]$SkipIfCurrent = $false) {
    # The catalog names a repository and a file pattern, never an address. Dingo
    # builds the address itself, so a catalog entry cannot send the download
    # somewhere else.
    Write-Log 'INFO' "Reading the latest $($Tool.Name) release from github.com/$($Tool.Repo)."
    $release = Get-GitHubLatestRelease $Tool.Repo
    $tag = [string](Get-JsonField $release 'tag_name' '')
    if ($SkipIfCurrent -and $tag) {
        $check = Get-ReleaseToolStatus $Tool $tag $tag
        if ($check.Status -eq 'Current') {
            Write-Log 'INFO' "$($Tool.Name) $tag is already the latest release; nothing was downloaded. $($check.Message)"
            return
        }
        $from = if ($check.Installed) { $check.Installed } else { 'an unknown version' }
        Write-Log 'INFO' "Updating $($Tool.Name) from $from to $tag. $($check.Message)"
    }
    $assets = @(@(Get-JsonField $release 'assets' @()) | Where-Object { ([string](Get-JsonField $_ 'name' '')) -like $Tool.AssetPattern })
    if (-not $assets.Count) { throw "The latest $($Tool.Name) release ($tag) holds no file matching '$($Tool.AssetPattern)'." }
    if ($assets.Count -gt 1) {
        $names = (@($assets | ForEach-Object { [string](Get-JsonField $_ 'name' '') }) -join ', ')
        throw "'$($Tool.AssetPattern)' matches more than one file in the latest $($Tool.Name) release ($tag): $names."
    }
    $assetName = [string](Get-JsonField $assets[0] 'name' '')
    $downloadUrl = [string](Get-JsonField $assets[0] 'browser_download_url' '')
    $assetBytes = [int64](Get-JsonField $assets[0] 'size' 0)
    $expectedPrefix = "https://github.com/$($Tool.Repo)/releases/download/"
    if (-not $downloadUrl.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "The download address for $assetName is '$downloadUrl', which is not a release file of $($Tool.Repo)."
    }

    $isGzip = $assetName -like '*.gz'
    $archivePath = Join-Path $env:TEMP ("Dingo-release-{0}{1}" -f [Guid]::NewGuid().ToString('N'), $(if ($isGzip) { '.gz' } else { '.zip' }))
    $progress = $ProgressPreference
    try {
        # The progress bar makes Invoke-WebRequest many times slower on a large file.
        $ProgressPreference = 'SilentlyContinue'
        # GitHub states the size, so the drive holding the temporary folder can
        # be asked before the download starts rather than when it runs out.
        if ($assetBytes -gt 0) { Assert-EnoughFreeSpace $archivePath $assetBytes "Downloading $assetName" }
        Initialize-DingoWebSession
        Write-Log 'INFO' "Downloading $assetName ($(Format-ByteSize $assetBytes)) from $downloadUrl."
        try {
            Invoke-WithDownloadRetry {
                Invoke-WebRequest -Uri $downloadUrl -OutFile $archivePath -UseBasicParsing -TimeoutSec ([Math]::Min($Tool.TimeoutSeconds, 3600)) -ErrorAction Stop
            } "The $assetName download"
        }
        catch { throw (New-DownloadFailure $assetName $downloadUrl $_) }
        # A release file is built fresh for every version, so no hash can be kept
        # in the catalog. Record what was fetched, so a run can be audited later.
        $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256 -ErrorAction Stop).Hash
        Write-Log 'INFO' "Release file SHA256 $hash for $($Tool.Name) $tag."
        Write-OperationJournal 'InstallerProvenance' ([Guid]::NewGuid().ToString('N')) $Tool.Id $Tool.Scope @{
            Url=$downloadUrl; Sha256=$hash; ExpectedSha256=''; Repository=$Tool.Repo; Tag=$tag; Asset=$assetName
        }

        $destination = Expand-ToolRootPath $Tool.Dest
        if (-not (Test-PathIsOnLocalDrive $destination)) { throw "The install folder '$destination' for $($Tool.Name) is not a full path on a drive of this computer." }
        if (-not (Test-Path -LiteralPath $destination -PathType Container)) {
            New-Item -ItemType Directory -Path $destination -Force -ErrorAction Stop | Out-Null
            Write-Log 'INFO' "Created $destination."
        }
        $written = if ($isGzip) { Expand-DingoGzipFile $archivePath $destination $Tool.FileName } else { Expand-DingoZipArchive $archivePath $destination -StripRootFolder:$Tool.StripRoot }
        Write-Log 'INFO' "Unpacked $written file(s) of $($Tool.Name) $tag into $destination."
        Write-ToolReleaseRecord $Tool $tag $assetName
    } finally {
        $ProgressPreference = $progress
        Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    }
}

function Initialize-MegaCipher {
    if ('Dingo.MegaCipher' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Security.Cryptography;

namespace Dingo {
    // MEGA keeps a file as AES-128-CTR ciphertext and never holds the key. The
    // key lives in the part of the share link after the '#', which a browser
    // does not send to the server. That key also carries a short MAC over the
    // plaintext, so a file that decrypts to the expected MAC is exactly the file
    // the uploader had. That is what stands in for a published SHA256 here.
    public static class MegaCipher {
        // MEGA cuts a file into chunks that grow by 128 KiB for the first eight
        // and then stay at 1 MiB. Each chunk is MACed on its own, and those MACs
        // are folded together into the 8-byte value held in the key.
        public static int ChunkSize(int index) {
            if (index < 0) throw new ArgumentOutOfRangeException("index");
            if (index < 8) return (index + 1) * 131072;
            return 1048576;
        }

        // Decrypts sourcePath into targetPath and returns the 8-byte MAC of what
        // was written. The caller compares it with the MAC from the link.
        public static byte[] DecryptFile(string sourcePath, string targetPath, byte[] key, byte[] nonce) {
            if (key == null || key.Length != 16) throw new ArgumentException("A MEGA file key must be 16 bytes.", "key");
            if (nonce == null || nonce.Length != 8) throw new ArgumentException("A MEGA file nonce must be 8 bytes.", "nonce");

            using (Aes aes = Aes.Create()) {
                aes.Mode = CipherMode.ECB;
                aes.Padding = PaddingMode.None;
                aes.KeySize = 128;
                aes.Key = key;
                using (ICryptoTransform ecb = aes.CreateEncryptor())
                using (FileStream source = new FileStream(sourcePath, FileMode.Open, FileAccess.Read, FileShare.Read, 65536))
                using (FileStream target = new FileStream(targetPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536)) {
                    long total = source.Length;
                    const int Biggest = 1048576;
                    byte[] cipher = new byte[Biggest];
                    byte[] plain = new byte[Biggest];
                    byte[] counters = new byte[Biggest];
                    byte[] stream = new byte[Biggest];
                    byte[] mac = new byte[16];
                    byte[] scratch = new byte[16];
                    byte[] fileMac = new byte[16];

                    // Only the counter half of each block changes as the file is
                    // read, so the nonce half is written once here.
                    for (int offset = 0; offset < Biggest; offset += 16)
                        Buffer.BlockCopy(nonce, 0, counters, offset, 8);

                    long blockCounter = 0;
                    long position = 0;
                    for (int chunkIndex = 0; position < total; chunkIndex++) {
                        int chunk = (int)Math.Min((long)ChunkSize(chunkIndex), total - position);
                        int read = 0;
                        while (read < chunk) {
                            int got = source.Read(cipher, read, chunk - read);
                            if (got <= 0) throw new EndOfStreamException("The download stopped early, so the file is incomplete.");
                            read += got;
                        }
                        int blocks = (chunk + 15) / 16;

                        for (int b = 0; b < blocks; b++) {
                            long counter = blockCounter + b;
                            int at = b * 16 + 8;
                            counters[at]     = (byte)(counter >> 56); counters[at + 1] = (byte)(counter >> 48);
                            counters[at + 2] = (byte)(counter >> 40); counters[at + 3] = (byte)(counter >> 32);
                            counters[at + 4] = (byte)(counter >> 24); counters[at + 5] = (byte)(counter >> 16);
                            counters[at + 6] = (byte)(counter >> 8);  counters[at + 7] = (byte)counter;
                        }
                        ecb.TransformBlock(counters, 0, blocks * 16, stream, 0);
                        for (int i = 0; i < chunk; i++) plain[i] = (byte)(cipher[i] ^ stream[i]);
                        // The MAC runs over whole blocks, so a short final chunk
                        // is padded with zeros. Those bytes are never written.
                        for (int i = chunk; i < blocks * 16; i++) plain[i] = 0;

                        Buffer.BlockCopy(nonce, 0, mac, 0, 8);
                        Buffer.BlockCopy(nonce, 0, mac, 8, 8);
                        for (int b = 0; b < blocks; b++) {
                            int at = b * 16;
                            for (int i = 0; i < 16; i++) mac[i] ^= plain[at + i];
                            ecb.TransformBlock(mac, 0, 16, scratch, 0);
                            Buffer.BlockCopy(scratch, 0, mac, 0, 16);
                        }
                        for (int i = 0; i < 16; i++) fileMac[i] ^= mac[i];
                        ecb.TransformBlock(fileMac, 0, 16, scratch, 0);
                        Buffer.BlockCopy(scratch, 0, fileMac, 0, 16);

                        target.Write(plain, 0, chunk);
                        blockCounter += blocks;
                        position += chunk;
                    }

                    byte[] metaMac = new byte[8];
                    for (int i = 0; i < 4; i++) {
                        metaMac[i] = (byte)(fileMac[i] ^ fileMac[i + 4]);
                        metaMac[i + 4] = (byte)(fileMac[i + 8] ^ fileMac[i + 12]);
                    }
                    return metaMac;
                }
            }
        }
    }
}
'@ -ErrorAction Stop
}

function ConvertFrom-MegaBase64([string]$Text) {
    # MEGA writes base64 with '-' and '_' in place of '+' and '/', and drops the
    # '=' padding. Put all three back before .NET is asked to decode it.
    if ($Text -notmatch '^[A-Za-z0-9_-]+$') { throw 'A MEGA link holds a character that is not part of its alphabet.' }
    $padded = $Text.Replace('-', '+').Replace('_', '/')
    switch ($padded.Length % 4) { 2 { $padded += '==' } 3 { $padded += '=' } 1 { throw 'A MEGA link is the wrong length to decode.' } }
    return [Convert]::FromBase64String($padded)
}

function Get-MegaFileKey([string]$KeyText) {
    # The 32 bytes behind the '#' are four values packed together: the AES key is
    # the first half exclusive-ored with the second, the CTR nonce is the next
    # eight bytes, and the last eight are the MAC of the plaintext.
    $raw = ConvertFrom-MegaBase64 $KeyText
    if ($raw.Length -ne 32) { throw "A MEGA file key must decode to 32 bytes, not $($raw.Length)." }
    $key = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) { $key[$i] = $raw[$i] -bxor $raw[$i + 16] }
    $nonce = New-Object byte[] 8
    [Array]::Copy($raw, 16, $nonce, 0, 8)
    $metaMac = New-Object byte[] 8
    [Array]::Copy($raw, 24, $metaMac, 0, 8)
    return [PSCustomObject]@{ Key = $key; Nonce = $nonce; MetaMac = $metaMac }
}

function Get-MegaShareLinkParts([string]$Link) {
    # Only a public link to a single file is accepted. A folder link, a login, or
    # any other host is refused rather than guessed at.
    $match = [regex]::Match($Link, '^https://mega\.nz/file/(?<id>[A-Za-z0-9_-]{1,32})#(?<key>[A-Za-z0-9_-]{43})$')
    if (-not $match.Success) { throw "'$Link' is not a MEGA link to a single file." }
    return [PSCustomObject]@{ FileId = $match.Groups['id'].Value; KeyText = $match.Groups['key'].Value }
}

function Get-MegaLinksFromHtml([string]$Html) {
    # Every MEGA file link on a page, in page order, each with where it sits.
    # The older '#!id!key' form is turned into the current one, so a vendor who
    # pastes either kind is read the same way.
    $pattern = 'https://mega(?:\.co)?\.nz/(?:file/(?<id>[A-Za-z0-9_-]{1,32})#(?<key>[A-Za-z0-9_-]{43})|#!(?<oldid>[A-Za-z0-9_-]{1,32})!(?<oldkey>[A-Za-z0-9_-]{43}))(?![A-Za-z0-9_-])'
    foreach ($match in [regex]::Matches($Html, $pattern)) {
        $id = if ($match.Groups['id'].Success) { $match.Groups['id'].Value } else { $match.Groups['oldid'].Value }
        $key = if ($match.Groups['key'].Success) { $match.Groups['key'].Value } else { $match.Groups['oldkey'].Value }
        [PSCustomObject]@{ Link = "https://mega.nz/file/$id#$key"; Index = $match.Index; End = $match.Index + $match.Length }
    }
}

function Select-MegaLinkFromHtml([string]$Html, [string]$LinkName, [string]$Where = 'the download page') {
    # A download page lists several products, each with its own link. Take the
    # words just before each link, with the markup taken out, and keep the link
    # whose own product is named there. Reading it this way rather than by tag
    # or class survives a redesign. Anything other than one match stops the
    # install, because guessing which file to run is the one thing never to do.
    #
    # The words looked at stop at the link before, so a product named just
    # above one link is never read as the name of the next one down.
    $found = New-Object System.Collections.ArrayList
    $previousEnd = 0
    foreach ($item in @(Get-MegaLinksFromHtml $Html)) {
        $start = [Math]::Max($previousEnd, $item.Index - 600)
        $previousEnd = $item.End
        $before = ($Html.Substring($start, $item.Index - $start) -replace '<[^>]+>', ' ') -replace '\s+', ' '
        if ($before.IndexOf($LinkName, [StringComparison]::OrdinalIgnoreCase) -ge 0) { [void]$found.Add($item.Link) }
    }
    $unique = @($found | Sort-Object -Unique)
    if ($unique.Count -eq 0) {
        throw "No download link for $LinkName was found on $Where. The page has probably been rebuilt. Download $LinkName by hand from that page, or report this so the catalog can be corrected."
    }
    if ($unique.Count -gt 1) {
        throw "$($unique.Count) download links on $Where look like $LinkName, so Dingo could not tell which one is meant. Download it by hand from that page."
    }
    return $unique[0]
}

function Get-MegaDownloadPage([string]$PageUrl, [string]$LinkName, [int]$TimeoutSeconds = 60) {
    # The vendor publishes a fresh MEGA link for each release, so the address
    # cannot live in the catalog. The catalog names the page and the product
    # instead, and the link is read from the page next to that product name.
    if ($PageUrl -notmatch '^https://[^/\s]+/\S*$') { throw "The download page address '$PageUrl' must be an https:// address." }
    Initialize-DingoWebSession
    Write-Log 'INFO' "Reading the $LinkName download link from $PageUrl."
    try {
        $page = Invoke-WithDownloadRetry {
            Invoke-WebRequest -Uri $PageUrl -UseBasicParsing -TimeoutSec $TimeoutSeconds -ErrorAction Stop
        } "Reading $PageUrl"
    } catch { throw (New-DownloadFailure "The $LinkName download page" $PageUrl $_) }
    return [string]$page.Content
}

function Get-MegaApiFailureMessage([int]$Code) {
    # MEGA answers a bad request with a bare negative number. Turn the ones a
    # download can actually meet into the sentence that says what to do next.
    switch ($Code) {
        -3  { return 'MEGA is busy just now. Wait a few minutes, then try again.' }
        -6  { return 'MEGA has been asked too many times from this address. Wait a while, then try again.' }
        -9  { return 'MEGA no longer holds that file. The download page has probably been updated with a newer release, so try again; if it keeps happening, download the file by hand.' }
        -11 { return 'MEGA refused access to that file.' }
        -16 { return 'MEGA has blocked that file.' }
        -17 { return 'The MEGA download limit for this address has been used up. Wait an hour or use a different network, then try again.' }
        -18 { return 'That MEGA file is temporarily unavailable. Try again shortly.' }
        -509 { return 'The MEGA download limit for this address has been used up. Wait an hour or use a different network, then try again.' }
    }
    return "MEGA refused the request with code $Code."
}

function Get-MegaFileInfo($LinkParts, $FileKey, [int]$TimeoutSeconds = 60) {
    # One call asks MEGA for the size, the encrypted name, and a short-lived
    # address to fetch the ciphertext from. The key never leaves this computer.
    Initialize-DingoWebSession
    $body = '[{"a":"g","g":1,"p":"' + $LinkParts.FileId + '"}]'
    try {
        $answer = Invoke-WithDownloadRetry {
            Invoke-RestMethod -Uri 'https://g.api.mega.co.nz/cs?id=0' -Method Post -Body $body -ContentType 'application/json' -TimeoutSec $TimeoutSeconds -ErrorAction Stop
        } 'Asking MEGA about the file'
    } catch { throw (New-DownloadFailure 'The MEGA file details' 'https://g.api.mega.co.nz/cs' $_) }

    $node = @($answer)[0]
    if ($node -is [int] -or $node -is [long] -or $node -is [double]) { throw (Get-MegaApiFailureMessage ([int]$node)) }
    $size = [int64](Get-JsonField $node 's' 0)
    $downloadUrl = [string](Get-JsonField $node 'g' '')
    $attributeText = [string](Get-JsonField $node 'at' '')
    if ($size -le 0 -or -not $downloadUrl -or -not $attributeText) { throw 'MEGA answered without the file details Dingo needs.' }
    # The temporary address is issued by MEGA and must stay on its own storage.
    # MEGA hands it back as plain http. The ciphertext needs no secrecy in
    # transit, and a changed byte is caught by the checksum in the link, but the
    # storage nodes answer on https too, so ask for that and refuse anything
    # else. It costs nothing and keeps the whole install over TLS.
    if ($downloadUrl -match '^http://([A-Za-z0-9.-]+\.mega(\.co)?\.nz/.*)$') { $downloadUrl = 'https://' + $matches[1] }
    if ($downloadUrl -notmatch '^https://[A-Za-z0-9.-]+\.mega(\.co)?\.nz/') {
        throw "MEGA offered the file from '$downloadUrl', which is not a MEGA storage address."
    }

    # The name is encrypted with the same key, so a name that decodes is itself
    # proof that the key in the link belongs to this file.
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = 'CBC'; $aes.Padding = 'None'; $aes.KeySize = 128
        $aes.Key = $FileKey.Key; $aes.IV = (New-Object byte[] 16)
        $attributes = ConvertFrom-MegaBase64 $attributeText
        if ($attributes.Length % 16 -ne 0) { throw 'MEGA returned file details Dingo could not read.' }
        $decoder = $aes.CreateDecryptor()
        try { $plain = $decoder.TransformFinalBlock($attributes, 0, $attributes.Length) } finally { $decoder.Dispose() }
    } finally { $aes.Dispose() }
    $text = [Text.Encoding]::UTF8.GetString($plain).Trim([char]0)
    if (-not $text.StartsWith('MEGA{')) { throw 'The file name did not decrypt, so the key in the link does not match the file MEGA offered.' }
    $name = ''
    try { $name = [string]((ConvertFrom-Json $text.Substring(4)).n) } catch { throw 'MEGA returned a file name Dingo could not read.' }
    if ([string]::IsNullOrWhiteSpace($name)) { throw 'MEGA returned a file with no name.' }
    return [PSCustomObject]@{ Name = $name; Size = $size; Url = $downloadUrl }
}

function Get-MegaLinkOffer([string]$Link) {
    $parts = Get-MegaShareLinkParts $Link
    $fileKey = Get-MegaFileKey $parts.KeyText
    $info = Get-MegaFileInfo $parts $fileKey
    [PSCustomObject]@{ Link=$Link; Parts=$parts; FileKey=$fileKey; Info=$info }
}

function Get-MegaPageOffer($Tool) {
    # The file the vendor's page offers today. Its name carries the version, such
    # as Arsenal-Image-Mounter-v3.13.368.zip, so the name is the version.
    $html = Get-MegaDownloadPage $Tool.Url $Tool.LinkName
    $byName = $null
    $nameFailure = ''
    try { $byName = Select-MegaLinkFromHtml $html $Tool.LinkName $Tool.Url } catch { $nameFailure = $_.Exception.Message }
    if ($byName) {
        $offer = Get-MegaLinkOffer $byName
        if ($offer.Info.Name -notlike $Tool.AssetPattern) {
            throw "The download page offered '$($offer.Info.Name)' for $($Tool.Name), but a file named like '$($Tool.AssetPattern)' was expected. Nothing was downloaded."
        }
        return $offer
    }

    # The product name did not single out one link, so the page has been laid
    # out again. Ask MEGA for the name of each file on the page instead. The
    # name is decrypted with the key in its own link, so it is the real name
    # of that file, and only a page with exactly one file of the expected name
    # is used. Only file details are fetched here; nothing is downloaded.
    $links = @(@(Get-MegaLinksFromHtml $html) | ForEach-Object { $_.Link } | Select-Object -Unique)
    if (-not $links.Count -or $links.Count -gt 20) { throw $nameFailure }
    Write-Log 'WARN' "$nameFailure Checking the name of each of the $($links.Count) file(s) on the page instead."
    $matching = New-Object System.Collections.ArrayList
    foreach ($candidate in $links) {
        try { $offer = Get-MegaLinkOffer $candidate } catch { Write-Log 'WARN' "Could not read the file behind $candidate. $($_.Exception.Message)"; continue }
        if ($offer.Info.Name -like $Tool.AssetPattern) { [void]$matching.Add($offer) }
    }
    if ($matching.Count -ne 1) {
        throw "$nameFailure Of the $($links.Count) file(s) on the page, $($matching.Count) are named like '$($Tool.AssetPattern)', so Dingo could not tell which one is meant. Download $($Tool.Name) by hand from $($Tool.Url)."
    }
    Write-Log 'INFO' "$($matching[0].Info.Name) is the only file on the page named like '$($Tool.AssetPattern)', so it is used."
    return $matching[0]
}

function Install-MegaPagePackage($Tool, [bool]$SkipIfCurrent = $false) {
    # The vendor publishes only through MEGA, and the link changes with every
    # release, so it is read from their download page each time. Three things
    # are checked before anything is unpacked: the link is a MEGA file link, the
    # name MEGA reports matches the pattern in the catalog, and the plaintext
    # matches the MAC carried in the link. The last one is the strong check: it
    # proves the bytes are exactly what the uploader had.
    $offer = Get-MegaPageOffer $Tool
    $link = $offer.Link
    $fileKey = $offer.FileKey
    $info = $offer.Info
    # Get-MegaPageOffer has already checked the name against the catalog pattern.
    Write-Log 'INFO' "MEGA offers $($info.Name) ($(Format-ByteSize $info.Size)) for $($Tool.Name)."
    if ($SkipIfCurrent) {
        $label = Get-ReleaseVersionNumber $info.Name
        if (-not $label) { $label = $info.Name }
        $check = Get-ReleaseToolStatus $Tool $info.Name $label
        if ($check.Status -eq 'Current') {
            Write-Log 'INFO' "$($Tool.Name) $($info.Name) is already the latest download; nothing was downloaded. $($check.Message)"
            return
        }
        $from = if ($check.Installed) { $check.Installed } else { 'an unknown version' }
        Write-Log 'INFO' "Updating $($Tool.Name) from $from to $($info.Name). $($check.Message)"
    }

    $stem = Join-Path $env:TEMP ("Dingo-mega-{0}" -f [Guid]::NewGuid().ToString('N'))
    $encryptedPath = "$stem.bin"
    $archivePath = "$stem.zip"
    $progress = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        # The encrypted copy and the decrypted copy both exist for a moment.
        Assert-EnoughFreeSpace $encryptedPath ($info.Size * 2) "Downloading $($info.Name)"
        Initialize-MegaCipher
        Write-Log 'INFO' "Downloading $($info.Name) from MEGA."
        try {
            Invoke-WithDownloadRetry {
                Invoke-WebRequest -Uri $info.Url -OutFile $encryptedPath -UseBasicParsing -TimeoutSec ([Math]::Min($Tool.TimeoutSeconds, 3600)) -ErrorAction Stop
            } "The $($info.Name) download"
        } catch { throw (New-DownloadFailure $info.Name 'MEGA' $_) }
        $downloaded = (Get-Item -LiteralPath $encryptedPath -ErrorAction Stop).Length
        if ($downloaded -ne $info.Size) {
            throw "$($info.Name) should be $(Format-ByteSize $info.Size) but $(Format-ByteSize $downloaded) arrived, so nothing was unpacked."
        }

        Write-Log 'INFO' "Decrypting $($info.Name)."
        $actualMac = [Dingo.MegaCipher]::DecryptFile($encryptedPath, $archivePath, $fileKey.Key, $fileKey.Nonce)
        Remove-Item -LiteralPath $encryptedPath -Force -ErrorAction SilentlyContinue
        $wantedMac = ($fileKey.MetaMac | ForEach-Object { $_.ToString('x2') }) -join ''
        $gotMac = ($actualMac | ForEach-Object { $_.ToString('x2') }) -join ''
        $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256 -ErrorAction Stop).Hash
        Write-OperationJournal 'InstallerProvenance' ([Guid]::NewGuid().ToString('N')) $Tool.Id $Tool.Scope @{
            Url=$Tool.Url; Link=$link; Asset=$info.Name; Bytes=$info.Size
            Sha256=$hash; ExpectedSha256=''; MegaMetaMac=$wantedMac; ComputedMetaMac=$gotMac
        }
        if ($wantedMac -ne $gotMac) {
            throw "$($info.Name) does not match the checksum carried in its own download link, so it was thrown away and nothing was unpacked. Try again; if it keeps happening, do not use the file."
        }
        Write-Log 'INFO' "$($info.Name) matches the checksum in its link. SHA256 $hash."

        $destination = Expand-ToolRootPath $Tool.Dest
        if (-not (Test-PathIsOnLocalDrive $destination)) { throw "The install folder '$destination' for $($Tool.Name) is not a full path on a drive of this computer." }
        if (-not (Test-Path -LiteralPath $destination -PathType Container)) {
            New-Item -ItemType Directory -Path $destination -Force -ErrorAction Stop | Out-Null
            Write-Log 'INFO' "Created $destination."
        }
        $written = Expand-DingoZipArchive $archivePath $destination -StripRootFolder:$Tool.StripRoot
        Write-Log 'INFO' "Unpacked $written file(s) of $($info.Name) into $destination."
        Write-ToolReleaseRecord $Tool $info.Name $info.Name
    } finally {
        $ProgressPreference = $progress
        Remove-Item -LiteralPath $encryptedPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    }
}

function Install-PythonVenvPackage($Tool, [bool]$AllowUpgrade = $false) {
    # A pip tool gets a venv of its own inside the tools folder, so its many
    # dependencies never mix with the Python an analyst uses for other work.
    $python = Expand-ToolRootPath $Tool.Python
    if (-not (Test-PathIsOnLocalDrive $python)) { throw "The Python for $($Tool.Name), '$python', is not a full path on a drive of this computer." }
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) {
        throw "$($Tool.Name) is built with the Python at $python, and it is not there. Install the Python card first, then try again."
    }
    $destination = Expand-ToolRootPath $Tool.Dest
    if (-not (Test-PathIsOnLocalDrive $destination)) { throw "The install folder '$destination' for $($Tool.Name) is not a full path on a drive of this computer." }
    $venvPython = Join-Path $destination 'Scripts\python.exe'

    if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
        # pip downloads whatever the packages depend on, so the size is not
        # knowable here. A drive this close to full is worth a warning only.
        $free = Get-FreeSpaceBytes $destination
        if ($free -ge 0 -and $free -lt 1GB) {
            Write-Log 'WARN' "The drive holding $destination has only $(Format-ByteSize $free) free. The $($Tool.Name) install may not fit."
        }
        Write-Log 'INFO' "Creating a Python venv for $($Tool.Name) in $destination with $python."
        $run = Invoke-ChildProcess $python @('-m','venv',$destination) 300 "Creating the $($Tool.Name) venv"
        Write-Log 'DEBUG' "venv exit code $($run.ExitCode) for $($Tool.Name): $(Get-OutputTail $run.Output 2000)"
        if ($run.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
            throw "Python could not create the $($Tool.Name) venv in $destination (exit code $($run.ExitCode)). $(Get-OutputTail $run.Output)"
        }
    }

    # The pip a venv starts with is as old as the Python that made it, and an
    # old pip can miss the wheels a new package publishes for Windows.
    $pipOptions = @('--disable-pip-version-check','--no-input')
    Write-Log 'INFO' "Updating pip in the $($Tool.Name) venv."
    $run = Invoke-ChildProcess $venvPython (@('-m','pip','install','--upgrade','pip') + $pipOptions) 600 "The pip update for $($Tool.Name)"
    Write-Log 'DEBUG' "pip update exit code $($run.ExitCode) for $($Tool.Name): $(Get-OutputTail $run.Output 2000)"
    if ($run.ExitCode -ne 0) { throw "pip could not update itself in the $($Tool.Name) venv (exit code $($run.ExitCode)). $(Get-OutputTail $run.Output)" }

    $arguments = @('-m','pip','install') + $pipOptions
    if ($AllowUpgrade) { $arguments += '--upgrade' }
    $arguments += @($Tool.Packages)
    Write-Log 'INFO' "Installing $($Tool.Name): pip $($arguments[2..($arguments.Count - 1)] -join ' ')"
    $run = Invoke-ChildProcess $venvPython $arguments $Tool.TimeoutSeconds "The pip install of $($Tool.Name)"
    Write-Log 'DEBUG' "pip exit code $($run.ExitCode) for $($Tool.Name): $(Get-OutputTail $run.Output 2000)"
    if ($run.ExitCode -ne 0) { throw "pip exited with code $($run.ExitCode) for $($Tool.Name). $(Get-OutputTail $run.Output)" }

    # PyPI keeps no single file whose hash the catalog could hold, so record
    # every package version the venv ended up with, for an audit afterwards.
    $freeze = Invoke-ChildProcess $venvPython (@('-m','pip','freeze','--all') + $pipOptions) 120 "Listing the $($Tool.Name) packages"
    $installed = if ($freeze.ExitCode -eq 0) { [string]$freeze.Output } else { '' }
    Write-Log 'INFO' "The $($Tool.Name) venv holds: $installed"
    Write-OperationJournal 'InstallerProvenance' ([Guid]::NewGuid().ToString('N')) $Tool.Id $Tool.Scope @{
        Python=$python; Venv=$destination; Packages=(@($Tool.Packages) -join ' '); Installed=$installed
    }
}

function Send-EnvironmentChange {
    if (-not ('Dingo.NativeMethods' -as [type])) { Send-InternationalSettingChange | Out-Null }
    $result = [IntPtr]::Zero
    # WM_SETTINGCHANGE with 'Environment' tells running programs to reread PATH.
    # Already-open windows keep the old value until they are restarted.
    [void][Dingo.NativeMethods]::SendMessageTimeout([IntPtr]0xffff,0x001A,[IntPtr]::Zero,'Environment',2,5000,[ref]$result)
}

function Get-MachinePathValue {
    $key = Get-Item -LiteralPath "HKLM:\$script:MachineEnvironmentSubKey" -ErrorAction Stop
    # Read the raw value. Expanding it would bake entries such as
    # %USERPROFILE%\go\bin into one account's literal path when written back.
    return [string]$key.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
}

function Set-MachinePathValue([string]$Value) {
    if (-not (Test-IsAdministrator)) { throw 'Changing the computer PATH requires elevation.' }
    if ([string]::IsNullOrWhiteSpace($Value)) { throw 'Refusing to write an empty computer PATH.' }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($script:MachineEnvironmentSubKey, $true)
    if (-not $key) { throw 'Could not open the computer environment key for writing.' }
    try { $key.SetValue('Path', $Value, [Microsoft.Win32.RegistryValueKind]::ExpandString) }
    finally { $key.Close() }
}

function Split-PathValue([string]$PathValue) {
    return @(($PathValue -split ';') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
}

function Test-PathContainsFolder([string]$PathValue, [string]$Folder) {
    $target = $Folder.TrimEnd('\')
    foreach ($part in (Split-PathValue $PathValue)) {
        if ($part.TrimEnd('\') -eq $target) { return $true }
    }
    return $false
}

# The two functions below do the string work only. Keeping them free of registry
# access is what lets the self-test prove PATH is never damaged.
function Add-FolderToPathValue([string]$PathValue, [string]$Folder) {
    if (Test-PathContainsFolder $PathValue $Folder) { return $PathValue }
    # Append rather than prepend, so a tool can never shadow a Windows command.
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return $Folder }
    return ($PathValue.TrimEnd(';') + ';' + $Folder)
}

function Remove-FolderFromPathValue([string]$PathValue, [string]$Folder) {
    $target = $Folder.TrimEnd('\')
    return (@(Split-PathValue $PathValue | Where-Object { $_.TrimEnd('\') -ne $target }) -join ';')
}

function Add-FolderToMachinePath([string]$Folder) {
    $current = Get-MachinePathValue
    $updated = Add-FolderToPathValue $current $Folder
    if ($updated -eq $current) { return $false }
    Set-MachinePathValue $updated
    Write-Log 'INFO' "Added '$Folder' to the computer PATH."
    return $true
}

function Remove-FolderFromMachinePath([string]$Folder) {
    $current = Get-MachinePathValue
    if (-not (Test-PathContainsFolder $current $Folder)) { return $false }
    Set-MachinePathValue (Remove-FolderFromPathValue $current $Folder)
    Write-Log 'INFO' "Removed '$Folder' from the computer PATH."
    return $true
}

function Get-ExpectedShims([string]$OnlyToolId = '') {
    # With OnlyToolId, only that tool's launchers come back. Every tool is still
    # walked, so a name another tool already claims is never handed over.
    $shims = New-Object System.Collections.Specialized.OrderedDictionary
    $owners = @{}
    foreach ($tool in (Get-ToolCatalog)) {
        if (-not $tool.Shims) { continue }
        $from = Expand-ToolRootPath $tool.Shims.From
        if (-not (Test-Path -LiteralPath $from -PathType Container)) { continue }
        $files = @(Get-ChildItem -LiteralPath $from -Filter $tool.Shims.Pattern -File -Recurse:$tool.Shims.Recurse -ErrorAction SilentlyContinue)
        $exclude = @(Get-JsonField $tool.Shims 'Exclude' @())
        if ($exclude.Count) { $files = @($files | Where-Object { $fileName = $_.Name; -not @($exclude | Where-Object { $fileName -like $_ }).Count }) }
        # A tool that keeps its version in the program name, such as
        # hayabusa-4.1.0-win-x64.exe, leaves the older copies behind when it is
        # updated. One launcher under a steady name points at the newest one.
        if ([string](Get-JsonField $tool.Shims 'Name' '')) { $files = @($files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1) }
        foreach ($file in $files) {
            $name = [string](Get-JsonField $tool.Shims 'Name' '')
            if (-not $name) { $name = [IO.Path]::GetFileNameWithoutExtension($file.Name) }
            if ($shims.Contains($name)) {
                Write-Log 'WARN' "Two tools both provide '$name'; keeping $($shims[$name])."
                continue
            }
            $shims[$name] = $file.FullName
            $owners[$name] = [string]$tool.Id
        }
    }
    if (-not $OnlyToolId) { return $shims }
    $mine = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($name in @($shims.Keys)) { if ($owners[$name] -eq $OnlyToolId) { $mine[$name] = $shims[$name] } }
    return $mine
}

function Get-DingoShimFiles {
    if (-not (Test-Path -LiteralPath $script:ShimDirectory -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $script:ShimDirectory -Filter '*.cmd' -File -ErrorAction SilentlyContinue | Where-Object {
        $content = Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue
        $content -and $content.Contains($script:ShimMarker)
    })
}

function Test-ShimIsCurrent([string]$ShimPath, [string]$TargetPath) {
    $content = Get-Content -LiteralPath $ShimPath -Raw -ErrorAction SilentlyContinue
    if (-not $content -or -not $content.Contains($script:ShimMarker)) { return $false }
    return $content.Contains('"' + $TargetPath + '"')
}

function Assert-DingoFileOwnership([string]$Path, [ValidateSet('Shim','Shortcut')][string]$Kind) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Cannot replace '$Path': the destination is a directory or link."
    }
    $owned = if ($Kind -eq 'Shim') {
        @(Get-Content -LiteralPath $Path -ErrorAction Stop) -contains $script:ShimMarker
    } else {
        (Read-ShortcutFile $Path).Description -eq $script:ShortcutMarker
    }
    if (-not $owned) { throw "Cannot replace '$Path': this file was not created by Dingo. Rename or move it before retrying." }
}

function Write-ToolShim([string]$Name, [string]$TargetPath) {
    $shimPath = Join-Path $script:ShimDirectory "$Name.cmd"
    Assert-DingoFileOwnership $shimPath Shim
    $lines = @(
        '@echo off',
        $script:ShimMarker,
        ('"{0}" %*' -f $TargetPath)
    )
    # cmd.exe reads .cmd files as ANSI, so do not write a UTF-8 byte order mark.
    [IO.File]::WriteAllText($shimPath, (($lines -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding($false)))
    if (-not (Test-ShimIsCurrent $shimPath $TargetPath)) { throw "Verification failed for the launcher '$Name.cmd'." }
}

function Get-ToolPathKindState($Setting) {
    $expected = Get-ExpectedShims
    $onPath = Test-PathContainsFolder (Get-MachinePathValue) $script:ShimDirectory
    $total = $expected.Count
    $current = 0
    foreach ($name in @($expected.Keys)) {
        $shimPath = Join-Path $script:ShimDirectory "$name.cmd"
        if ((Test-Path -LiteralPath $shimPath -PathType Leaf) -and (Test-ShimIsCurrent $shimPath $expected[$name])) { $current++ }
    }
    $stale = @(Get-DingoShimFiles).Count
    if ($onPath -and $current -eq $total) {
        $detail = if ($total) { "$total launchers in $script:ShimDirectory, and that folder is on the computer PATH." }
                  else { "$script:ShimDirectory is on the computer PATH. No installed tool offers command-line programs yet." }
        return (New-StateResult 'Preferred' $Setting.PreferredState $detail)
    }
    if (-not $onPath -and $stale -eq 0) {
        return (New-StateResult 'Alternate' $Setting.AlternateState "$script:ShimDirectory is not on the computer PATH.")
    }
    $parts = New-Object System.Collections.ArrayList
    [void]$parts.Add($(if ($onPath) { 'the folder is on the computer PATH' } else { 'the folder is not on the computer PATH' }))
    [void]$parts.Add("$current of $total launchers are present and current")
    return (New-StateResult 'Partial' 'Partly set up' (($parts -join ', ') + '.'))
}

function Set-ToolPathKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    if ($DesiredState -eq $Setting.PreferredState) {
        $expected = Get-ExpectedShims
        foreach ($name in @($expected.Keys)) {
            Assert-DingoFileOwnership (Join-Path $script:ShimDirectory "$name.cmd") Shim
        }
        if (-not (Test-Path -LiteralPath $script:ShimDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $script:ShimDirectory -Force -ErrorAction Stop | Out-Null
            Write-Log 'INFO' "Created $script:ShimDirectory."
        }
        foreach ($name in @($expected.Keys)) { Write-ToolShim $name $expected[$name] }
        # Drop launchers Dingo wrote for programs that are no longer installed.
        foreach ($file in (Get-DingoShimFiles)) {
            $name = [IO.Path]::GetFileNameWithoutExtension($file.Name)
            if (-not $expected.Contains($name)) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                Write-Log 'INFO' "Removed the stale launcher '$($file.Name)'."
            }
        }
        [void](Add-FolderToMachinePath $script:ShimDirectory)
        if (-not (Test-PathContainsFolder (Get-MachinePathValue) $script:ShimDirectory)) {
            throw "Verification failed: '$script:ShimDirectory' is not on the computer PATH."
        }
        Write-Log 'INFO' "Wrote $($expected.Count) launcher(s) into $script:ShimDirectory."
    } else {
        [void](Remove-FolderFromMachinePath $script:ShimDirectory)
        if (Test-PathContainsFolder (Get-MachinePathValue) $script:ShimDirectory) {
            throw "Verification failed: '$script:ShimDirectory' is still on the computer PATH."
        }
        foreach ($file in (Get-DingoShimFiles)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue }
        # Leave the folder if anything Dingo did not write is still in it.
        if ((Test-Path -LiteralPath $script:ShimDirectory -PathType Container) -and
            -not @(Get-ChildItem -LiteralPath $script:ShimDirectory -Force -ErrorAction SilentlyContinue).Count) {
            Remove-Item -LiteralPath $script:ShimDirectory -Force -ErrorAction SilentlyContinue
        }
    }
    Send-EnvironmentChange
}

function Get-ExpectedShortcuts([string]$OnlyToolId = '') {
    # With OnlyToolId, only that tool's shortcuts come back, as for launchers.
    $wanted = New-Object System.Collections.Specialized.OrderedDictionary
    $owners = @{}
    foreach ($tool in (Get-ToolCatalog)) {
        foreach ($shortcut in @($tool.Shortcuts)) {
            $target = Expand-ToolRootPath $shortcut.Target
            # The tool may not be installed, or this program may not be part of it.
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { continue }
            if ($wanted.Contains($shortcut.Name)) {
                Write-Log 'WARN' "Two tools both ask for a '$($shortcut.Name)' shortcut; keeping $($wanted[$shortcut.Name].Target)."
                continue
            }
            $wanted[$shortcut.Name] = [PSCustomObject]@{
                # Normalise here, because a shortcut always reports its target
                # with backslashes and the two must compare equal.
                Target = (Get-Item -LiteralPath $target).FullName
                Arguments = [string]$shortcut.Arguments
            }
            $owners[$shortcut.Name] = [string]$tool.Id
        }
    }
    if (-not $OnlyToolId) { return $wanted }
    $mine = New-Object System.Collections.Specialized.OrderedDictionary
    foreach ($name in @($wanted.Keys)) { if ($owners[$name] -eq $OnlyToolId) { $mine[$name] = $wanted[$name] } }
    return $mine
}

function Read-ShortcutFile([string]$Path) {
    $shell = New-Object -ComObject WScript.Shell
    try {
        $link = $shell.CreateShortcut($Path)
        return [PSCustomObject]@{
            Target = [string]$link.TargetPath
            Arguments = [string]$link.Arguments
            Description = [string]$link.Description
        }
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Get-DingoShortcutFiles([string]$Folder) {
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $Folder -Filter '*.lnk' -File -ErrorAction SilentlyContinue | Where-Object {
        try { (Read-ShortcutFile $_.FullName).Description -eq $script:ShortcutMarker } catch { $false }
    })
}

function Test-ShortcutIsCurrent([string]$Path, $Spec) {
    try { $link = Read-ShortcutFile $Path } catch { return $false }
    if ($link.Description -ne $script:ShortcutMarker) { return $false }
    if ($link.Target -ne $Spec.Target) { return $false }
    return ($link.Arguments -eq $Spec.Arguments)
}

function Write-ToolShortcut([string]$Folder, [string]$Name, $Spec) {
    $shortcutPath = Join-Path $Folder ($Name + '.lnk')
    Assert-DingoFileOwnership $shortcutPath Shortcut
    $shell = New-Object -ComObject WScript.Shell
    try {
        $link = $shell.CreateShortcut($shortcutPath)
        $link.TargetPath = $Spec.Target
        $link.Arguments = $Spec.Arguments
        # Several of these tools look for their own files beside themselves.
        $link.WorkingDirectory = [IO.Path]::GetDirectoryName($Spec.Target)
        $link.Description = $script:ShortcutMarker
        $link.Save()
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
    if (-not (Test-ShortcutIsCurrent $shortcutPath $Spec)) { throw "Verification failed for the '$Name' shortcut." }
}

function Get-ShortcutSettingFolder($Setting) {
    $entry = @($Setting.Entries)[0]
    if (-not $entry) { throw "Setting '$($Setting.Id)' has no shortcut folder." }
    return [Environment]::ExpandEnvironmentVariables([string]$entry.Folder)
}

function Get-ShortcutKindState($Setting) {
    $folder = Get-ShortcutSettingFolder $Setting
    $expected = Get-ExpectedShortcuts
    $total = $expected.Count
    $current = 0
    foreach ($name in @($expected.Keys)) {
        $shortcutPath = Join-Path $folder ($name + '.lnk')
        if ((Test-Path -LiteralPath $shortcutPath -PathType Leaf) -and (Test-ShortcutIsCurrent $shortcutPath $expected[$name])) { $current++ }
    }
    $owned = @(Get-DingoShortcutFiles $folder).Count
    if ($total -gt 0 -and $current -eq $total -and $owned -eq $total) {
        return (New-StateResult 'Preferred' $Setting.PreferredState "$total shortcut(s) in $folder.")
    }
    if ($current -eq 0 -and $owned -eq 0) {
        $detail = if ($total) { "None of the $total available shortcuts are in $folder." }
                  else { 'No installed tool asks for a shortcut yet.' }
        return (New-StateResult 'Alternate' $Setting.AlternateState $detail)
    }
    return (New-StateResult 'Partial' 'Partly set up' "$current of $total shortcuts are present and current in $folder.")
}

function Set-ShortcutKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    $folder = Get-ShortcutSettingFolder $Setting
    $expected = Get-ExpectedShortcuts
    if ($DesiredState -eq $Setting.PreferredState) {
        foreach ($name in @($expected.Keys)) {
            Assert-DingoFileOwnership (Join-Path $folder ($name + '.lnk')) Shortcut
        }
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null
            Write-Log 'INFO' "Created $folder."
        }
        foreach ($name in @($expected.Keys)) { Write-ToolShortcut $folder $name $expected[$name] }
        # Drop shortcuts Dingo wrote for programs that are no longer installed.
        foreach ($file in (Get-DingoShortcutFiles $folder)) {
            $name = [IO.Path]::GetFileNameWithoutExtension($file.Name)
            if (-not $expected.Contains($name)) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                Write-Log 'INFO' "Removed the stale shortcut '$($file.Name)'."
            }
        }
        Write-Log 'INFO' "Wrote $($expected.Count) shortcut(s) into $folder."
    } else {
        foreach ($file in (Get-DingoShortcutFiles $folder)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue }
        if (@(Get-DingoShortcutFiles $folder).Count) { throw "Verification failed: Dingo shortcuts are still in $folder." }
        # Only ever remove the folder Dingo made, and only when it is empty. The
        # shared Desktop folder belongs to Windows and is never touched.
        if ($folder -eq $script:StartMenuShortcutDirectory -and
            (Test-Path -LiteralPath $folder -PathType Container) -and
            -not @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue).Count) {
            Remove-Item -LiteralPath $folder -Force -ErrorAction SilentlyContinue
        }
    }
}

# Windows 11 lets scripts pin to the taskbar only through the Start Layout
# policy: a LayoutModification XML file, named by StartLayoutFile, with
# LockedStartLayout set to 1. These are the values the Start Layout policy in
# StartMenu.admx writes. Explorer reads the file when someone signs in.
# A packaged app is pinned by its AUMID. A desktop app is pinned by its own
# Start menu shortcut. Windows puts a pin and a window on one button only when
# both carry the same app ID (AUMID).
# MozillaApp marks a Firefox-based browser. Its window takes the install hash
# as its app ID, but the LibreWolf installer leaves its shortcut without one.
# Pinned as it is, the open window gets a second button (VM test, 2026-10-14).
function Get-TaskbarPinCatalog {
    @(
        [PSCustomObject]@{ Name='Windows Terminal'; Aumid='Microsoft.WindowsTerminal_8wekyb3d8bbwe!App'; Program=''; MozillaApp=$false },
        [PSCustomObject]@{ Name='LibreWolf'; Aumid=''; Program='%ProgramFiles%\LibreWolf\librewolf.exe'; MozillaApp=$true }
    )
}

function Initialize-ShortcutAppIdType {
    if ('Dingo.ShortcutAppId' -as [type]) { return }
    Add-Type @'
using System;
using System.Runtime.InteropServices;
namespace Dingo {
    public static class ShortcutAppId {
        [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
        class ShellLink { }
        [ComImport, Guid("0000010b-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPersistFile {
            void GetClassID(out Guid classId);
            [PreserveSig] int IsDirty();
            void Load([MarshalAs(UnmanagedType.LPWStr)] string fileName, uint mode);
            void Save([MarshalAs(UnmanagedType.LPWStr)] string fileName, [MarshalAs(UnmanagedType.Bool)] bool remember);
            void SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string fileName);
            void GetCurFile(out IntPtr fileName);
        }
        [StructLayout(LayoutKind.Sequential)]
        struct PropertyKey { public Guid Format; public uint Id; }
        [StructLayout(LayoutKind.Sequential)]
        struct PropVariant { public ushort Type; public ushort R1, R2, R3; public IntPtr Value; public IntPtr Value2; }
        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore {
            void GetCount(out uint count);
            void GetAt(uint index, out PropertyKey key);
            void GetValue(ref PropertyKey key, out PropVariant value);
            void SetValue(ref PropertyKey key, ref PropVariant value);
            void Commit();
        }
        [DllImport("ole32.dll")]
        static extern int PropVariantClear(ref PropVariant value);
        static PropertyKey AppIdKey() {
            PropertyKey key = new PropertyKey();
            key.Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
            key.Id = 5;
            return key;
        }
        public static string Get(string path) {
            object link = new ShellLink();
            try {
                ((IPersistFile)link).Load(path, 0);
                PropertyKey key = AppIdKey();
                PropVariant value;
                ((IPropertyStore)link).GetValue(ref key, out value);
                try { return value.Type == 31 ? Marshal.PtrToStringUni(value.Value) : ""; }
                finally { PropVariantClear(ref value); }
            } finally { Marshal.ReleaseComObject(link); }
        }
        public static void Set(string path, string appId) {
            object link = new ShellLink();
            try {
                ((IPersistFile)link).Load(path, 2);
                PropertyKey key = AppIdKey();
                PropVariant value = new PropVariant();
                value.Type = 31;
                value.Value = Marshal.StringToCoTaskMemUni(appId);
                try {
                    IPropertyStore store = (IPropertyStore)link;
                    store.SetValue(ref key, ref value);
                    store.Commit();
                } finally { PropVariantClear(ref value); }
                ((IPersistFile)link).Save(null, true);
            } finally { Marshal.ReleaseComObject(link); }
        }
        // Firefox names an install by CityHash64 of its folder path in UTF-16,
        // as upper-case hex, with the CityHash 1.0 that Mozilla ships. Only the
        // 33 to 64 byte case is here: it is the one checked against real
        // installs, and every folder of 17 to 32 characters falls in it.
        static ulong Fetch(byte[] s, int i) { return BitConverter.ToUInt64(s, i); }
        static ulong Rotate(ulong v, int n) { return n == 0 ? v : (v >> n) | (v << (64 - n)); }
        static ulong ShiftMix(ulong v) { return v ^ (v >> 47); }
        public static string MozillaInstallHash(string folder) {
            byte[] s = System.Text.Encoding.Unicode.GetBytes(folder);
            int n = s.Length;
            if (n < 33 || n > 64) { throw new ArgumentException("Dingo cannot work out the app ID for a folder path of this length: " + folder); }
            const ulong k0 = 0xc3a5c85c97cb3127UL, k2 = 0x9ae16a3b2f90404fUL;
            unchecked {
                ulong z = Fetch(s, 24);
                ulong a = Fetch(s, 0) + ((ulong)n + Fetch(s, n - 16)) * k0;
                ulong b = Rotate(a + z, 52);
                ulong c = Rotate(a, 37);
                a += Fetch(s, 8); c += Rotate(a, 7); a += Fetch(s, 16);
                ulong vf = a + z, vs = b + Rotate(a, 31) + c;
                a = Fetch(s, 16) + Fetch(s, n - 32);
                z = Fetch(s, n - 8);
                b = Rotate(a + z, 52);
                c = Rotate(a, 37);
                a += Fetch(s, n - 24); c += Rotate(a, 7); a += Fetch(s, n - 16);
                ulong wf = a + z, ws = b + Rotate(a, 31) + c;
                ulong r = ShiftMix((vf + ws) * k2 + (wf + vs) * k0);
                return (ShiftMix(r * k0 + vs) * k2).ToString("X");
            }
        }
    }
}
'@
}

function Find-StartMenuShortcutFor([string]$Program) {
    # The installer's own all-users shortcut, not one Dingo wrote.
    $root = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
    foreach ($file in @(Get-ChildItem -LiteralPath $root -Filter '*.lnk' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName)) {
        try { $link = Read-ShortcutFile $file.FullName } catch { continue }
        if ($link.Description -eq $script:ShortcutMarker) { continue }
        if ($link.Target -and [string]::Equals([IO.Path]::GetFullPath($link.Target), [IO.Path]::GetFullPath($Program), [StringComparison]::OrdinalIgnoreCase)) {
            return $file.FullName
        }
    }
    return $null
}

function Get-TaskbarPins {
    # A desktop app that is not installed, or has no Start menu shortcut, is
    # left out, and the card names it.
    $pins = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    foreach ($entry in (Get-TaskbarPinCatalog)) {
        if ($entry.Aumid) {
            [void]$pins.Add([PSCustomObject]@{ Name=$entry.Name; Aumid=$entry.Aumid; LinkPath=''; LinkAumid='' })
            continue
        }
        $program = [Environment]::ExpandEnvironmentVariables($entry.Program)
        $link = if (Test-Path -LiteralPath $program -PathType Leaf) { Find-StartMenuShortcutFor $program } else { $null }
        if (-not $link) { [void]$skipped.Add($entry.Name); continue }
        $linkAumid = ''
        if ($entry.MozillaApp) {
            Initialize-ShortcutAppIdType
            $linkAumid = [Dingo.ShortcutAppId]::MozillaInstallHash((Split-Path -Parent $program))
        }
        [void]$pins.Add([PSCustomObject]@{ Name=$entry.Name; Aumid=''; LinkPath=$link; LinkAumid=$linkAumid })
    }
    [PSCustomObject]@{ Pins=@($pins); Skipped=@($skipped) }
}

function New-TaskbarLayoutXml($Pins) {
    # PinGeneration lets a person unpin a Dingo pin for good. Windows reads it
    # from 24H2 (build 26100) with the June 2025 update. On an older build a
    # layout that uses it pins nothing, so it is left out there.
    $generation = if ([Environment]::OSVersion.Version.Build -ge 26100) { ' PinGeneration="1"' } else { '' }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('<?xml version="1.0" encoding="utf-8"?>')
    [void]$lines.Add('<!-- Written by Dingo. Safe to delete. -->')
    [void]$lines.Add('<LayoutModificationTemplate xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification" xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout" xmlns:start="http://schemas.microsoft.com/Start/2014/StartLayout" xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout" Version="1">')
    [void]$lines.Add('  <CustomTaskbarLayoutCollection>')
    [void]$lines.Add('    <defaultlayout:TaskbarLayout>')
    [void]$lines.Add('      <taskbar:TaskbarPinList>')
    # With no pins, the list holds Microsoft's empty placeholder.
    if (-not @($Pins).Count) { [void]$lines.Add('        <taskbar:DesktopApp DesktopApplicationLinkPath="#leaveempty" />') }
    foreach ($pin in @($Pins)) {
        if ($pin.Aumid) {
            [void]$lines.Add("        <taskbar:UWA AppUserModelID=`"$([Security.SecurityElement]::Escape($pin.Aumid))`"$generation />")
        } else {
            [void]$lines.Add("        <taskbar:DesktopApp DesktopApplicationLinkPath=`"$([Security.SecurityElement]::Escape($pin.LinkPath))`"$generation />")
        }
    }
    [void]$lines.Add('      </taskbar:TaskbarPinList>')
    [void]$lines.Add('    </defaultlayout:TaskbarLayout>')
    [void]$lines.Add('  </CustomTaskbarLayoutCollection>')
    [void]$lines.Add('</LayoutModificationTemplate>')
    return (($lines -join "`r`n") + "`r`n")
}

function Get-TaskbarPolicyValues {
    $values = Get-ItemProperty -LiteralPath "HKLM:\$script:TaskbarPolicySubKey" -ErrorAction SilentlyContinue
    [PSCustomObject]@{
        Locked = Get-JsonField $values 'LockedStartLayout' $null
        File = [string](Get-JsonField $values 'StartLayoutFile' '')
    }
}

function Test-TaskbarPolicyIsDingo($Policy) {
    if ([string]::IsNullOrWhiteSpace($Policy.File)) { return $false }
    $expanded = [Environment]::ExpandEnvironmentVariables($Policy.File)
    return [string]::Equals($expanded, $script:TaskbarLayoutPath, [StringComparison]::OrdinalIgnoreCase)
}

function Get-TaskbarPinKindState($Setting) {
    $policy = Get-TaskbarPolicyValues
    if ($policy.File -and -not (Test-TaskbarPolicyIsDingo $policy)) {
        return (New-StateResult 'Unavailable' 'Set by another policy' "The Start Layout policy already points at $($policy.File). Dingo leaves it alone, so it never replaces your organisation's layout.")
    }
    $wanted = Get-TaskbarPins
    $names = @($wanted.Pins | ForEach-Object Name)
    $skippedText = if ($wanted.Skipped.Count) { " Not installed, so not pinned: $($wanted.Skipped -join ', ')." } else { '' }
    $fileExists = Test-Path -LiteralPath $script:TaskbarLayoutPath -PathType Leaf
    if (-not $policy.File -and -not $fileExists) {
        return (New-StateResult 'Alternate' $Setting.AlternateState "No taskbar layout from Dingo.$skippedText")
    }
    $current = if ($fileExists) { [IO.File]::ReadAllText($script:TaskbarLayoutPath) } else { '' }
    if ($policy.File -and $current -eq (New-TaskbarLayoutXml @())) {
        return (New-StateResult 'Alternate' $Setting.AlternateState "Dingo's taskbar layout is empty, so Windows removes the pins Dingo added at each account's next sign-in.$skippedText")
    }
    $unmatched = @(Get-TaskbarPinsWithoutAppId $wanted.Pins | ForEach-Object Name)
    if ($unmatched.Count) {
        return (New-StateResult 'Partial' 'Partly set up' "The Start menu shortcut for $($unmatched -join ', ') does not carry the app ID its window uses, so the pin and the open window would show as two buttons. Apply the card again.$skippedText")
    }
    if ($policy.File -and "$($policy.Locked)" -eq '1' -and $current -eq (New-TaskbarLayoutXml $wanted.Pins)) {
        return (New-StateResult 'Preferred' $Setting.PreferredState "Pins $($names -join ' and ') for each account at its next sign-in.$skippedText")
    }
    return (New-StateResult 'Partial' 'Partly set up' "The taskbar layout in $script:TaskbarLayoutPath does not match the installed apps. Apply the card again.$skippedText")
}

function Get-TaskbarPinsWithoutAppId($Pins) {
    foreach ($pin in @($Pins)) {
        if (-not $pin.LinkAumid) { continue }
        Initialize-ShortcutAppIdType
        if ([Dingo.ShortcutAppId]::Get($pin.LinkPath) -ne $pin.LinkAumid) { $pin }
    }
}

function Write-TaskbarLayout {
    $pins = (Get-TaskbarPins).Pins
    # Pin and window share a button only when the shortcut carries the window's
    # app ID. Windows copies the shortcut when it pins it, so this comes first.
    foreach ($pin in @(Get-TaskbarPinsWithoutAppId $pins)) {
        [Dingo.ShortcutAppId]::Set($pin.LinkPath, $pin.LinkAumid)
        Write-Log 'INFO' "Gave the $($pin.Name) shortcut $($pin.LinkPath) the app ID $($pin.LinkAumid), which its window uses."
    }
    $folder = Split-Path -Parent $script:TaskbarLayoutPath
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null }
    [IO.File]::WriteAllText($script:TaskbarLayoutPath, (New-TaskbarLayoutXml $pins), (New-Object Text.UTF8Encoding($false)))
    Write-Log 'INFO' "Wrote the taskbar layout with $(@($pins | ForEach-Object Name) -join ', ') to $script:TaskbarLayoutPath."
}

function Set-TaskbarPinKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    $policy = Get-TaskbarPolicyValues
    if ($policy.File -and -not (Test-TaskbarPolicyIsDingo $policy)) {
        throw "The Start Layout policy already points at $($policy.File). Dingo does not replace it."
    }
    $key = "HKLM:\$script:TaskbarPolicySubKey"
    if ($DesiredState -eq $Setting.PreferredState) {
        Write-TaskbarLayout
        if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
        New-ItemProperty -LiteralPath $key -Name 'StartLayoutFile' -Value $script:TaskbarLayoutPath -PropertyType ExpandString -Force -ErrorAction Stop | Out-Null
        New-ItemProperty -LiteralPath $key -Name 'LockedStartLayout' -Value 1 -PropertyType DWord -Force -ErrorAction Stop | Out-Null
    } else {
        # Removing the policy leaves the pins in place (VM test, 2026-10-14).
        # Windows unpins a policy pin only when an updated layout file no
        # longer lists it, so the policy stays and the file is emptied. A
        # computer Dingo never pinned on is left with no policy at all.
        if (-not $policy.File) {
            if (Test-Path -LiteralPath $script:TaskbarLayoutPath -PathType Leaf) { Remove-Item -LiteralPath $script:TaskbarLayoutPath -Force -ErrorAction Stop }
            return
        }
        [IO.File]::WriteAllText($script:TaskbarLayoutPath, (New-TaskbarLayoutXml @()), (New-Object Text.UTF8Encoding($false)))
        Write-Log 'INFO' "Emptied the Dingo taskbar layout in $script:TaskbarLayoutPath. Windows removes the pins at each account's next sign-in."
    }
}

function Update-TaskbarLayoutIfOn {
    # Like launchers, a tool installed after the card is on is added to the
    # layout straight away. A card that is off is never turned on here.
    try {
        if (-not (Test-TaskbarPolicyIsDingo (Get-TaskbarPolicyValues))) { return }
        # An empty layout means the card is off.
        if (-not (Test-Path -LiteralPath $script:TaskbarLayoutPath -PathType Leaf)) { return }
        if ([IO.File]::ReadAllText($script:TaskbarLayoutPath) -eq (New-TaskbarLayoutXml @())) { return }
        Write-TaskbarLayout
    } catch {
        Write-Log 'WARN' "The taskbar layout was not updated: $($_.Exception.Message) Apply Pin to taskbar to update it."
    }
}

function Join-WordList([string[]]$Words) {
    $items = @($Words)
    if ($items.Count -le 1) { return ($items -join '') }
    if ($items.Count -eq 2) { return ($items -join ' and ') }
    return (($items[0..($items.Count - 2)] -join ', ') + ' and ' + $items[-1])
}

function Get-AssociationProgId($Association) {
    # One handler name per program, so two tools can never collide, and so a
    # name starting with Dingo. always means Dingo put it there.
    $stem = [IO.Path]::GetFileNameWithoutExtension((Expand-ToolRootPath $Association.Target))
    return $script:AssociationProgIdPrefix + ($stem -replace '[^A-Za-z0-9]', '')
}

function Get-AssociationTarget($Association) {
    # Catalog paths use forward slashes so Tools.json remains easy to edit, but
    # Explorer's shell association launcher can reject an otherwise valid local
    # executable command written in that form. Store a native Windows path.
    return (Expand-ToolRootPath $Association.Target).Replace('/', '\')
}

function Get-ExtensionUserChoice([string]$Extension) {
    $key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$Extension\UserChoice"
    if (-not (Test-Path -LiteralPath $key)) { return '' }
    $values = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
    if ($values -and $values.PSObject.Properties['ProgId']) { return [string]$values.ProgId }
    return ''
}

function Get-ExtensionHandlerName([string]$Extension) {
    $key = "HKCU:\Software\Classes\$Extension"
    if (-not (Test-Path -LiteralPath $key)) { return '' }
    $values = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
    if ($values -and $values.PSObject.Properties['(default)']) { return [string]$values.'(default)' }
    return ''
}

function Get-AssociationRegistration($Association) {
    $progId = Get-AssociationProgId $Association
    $commandPath = "HKCU:\Software\Classes\$progId\shell\open\command"
    $configuredOpenWithPath = "HKCU:\Software\Classes\$($Association.Extension)\OpenWithProgids"
    # Explorer may copy a used handler into FileExts as REG_NONE. That second
    # reference survives removal from Software\Classes unless it is tracked too.
    $explorerOpenWithPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$($Association.Extension)\OpenWithProgids"
    $command = if (Test-Path -LiteralPath $commandPath) {
        [string](Get-Item -LiteralPath $commandPath -ErrorAction Stop).GetValue('', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } else { '' }
    $configuredOpenWith = (Test-Path -LiteralPath $configuredOpenWithPath) -and
        (@((Get-Item -LiteralPath $configuredOpenWithPath -ErrorAction Stop).GetValueNames()) -contains $progId)
    $explorerOpenWith = (Test-Path -LiteralPath $explorerOpenWithPath) -and
        (@((Get-Item -LiteralPath $explorerOpenWithPath -ErrorAction Stop).GetValueNames()) -contains $progId)
    [PSCustomObject]@{
        Command = $command
        OpenWithRegistered = [bool]($configuredOpenWith -or $explorerOpenWith)
        ConfiguredOpenWithRegistered = [bool]$configuredOpenWith
        ExplorerOpenWithRegistered = [bool]$explorerOpenWith
    }
}

function Get-AssociationStatus($Association) {
    $target = Get-AssociationTarget $Association
    $progId = Get-AssociationProgId $Association
    $current = Get-ExtensionHandlerName $Association.Extension
    $userChoice = Get-ExtensionUserChoice $Association.Extension
    $registration = Get-AssociationRegistration $Association
    $commandCurrent = $registration.Command -eq ('"{0}" "%1"' -f $target)
    $targetExists = Test-Path -LiteralPath $target -PathType Leaf
    $blocked = [bool]($userChoice -and $userChoice -ne $progId)
    $defaultRegistered = $userChoice -eq $progId -or (-not $userChoice -and $current -eq $progId)
    $state = if (-not $targetExists) { 'ToolMissing' }
        elseif (($defaultRegistered -or $registration.OpenWithRegistered) -and -not $commandCurrent) { 'BrokenRegistration' }
        elseif (-not $defaultRegistered -and $commandCurrent -and $registration.OpenWithRegistered) { 'OpenWithOnly' }
        elseif ($blocked) { 'Blocked' }
        elseif ($defaultRegistered -and $commandCurrent) { 'DefaultRegistered' }
        else { 'Available' }
    return [PSCustomObject]@{
        Extension = $Association.Extension
        ProgId = $progId
        Target = $target
        Current = $current
        UserChoice = $userChoice
        State = $state
        Status = 'Present'
        Command = $registration.Command
        CommandCurrent = [bool]$commandCurrent
        OpenWithRegistered = $registration.OpenWithRegistered
        ConfiguredOpenWithRegistered = $registration.ConfiguredOpenWithRegistered
        ExplorerOpenWithRegistered = $registration.ExplorerOpenWithRegistered
        PreferredSatisfied = [bool]($targetExists -and $commandCurrent -and $registration.ConfiguredOpenWithRegistered -and ($defaultRegistered -or $blocked))
        AlternateSatisfied = [bool]($current -ne $progId -and $userChoice -ne $progId -and -not $registration.OpenWithRegistered)
    }
}

function Send-AssociationChange {
    # Tells Explorer to reread file types, so an open window updates its icons
    # without a sign-out.
    try {
        if (-not ('Dingo.NativeShell' -as [type])) {
            $signature = '[DllImport("shell32.dll")] public static extern void SHChangeNotify(int eventId, uint flags, System.IntPtr item1, System.IntPtr item2);'
            Add-Type -Namespace 'Dingo' -Name 'NativeShell' -MemberDefinition $signature -ErrorAction Stop
        }
        # SHCNE_ASSOCCHANGED with SHCNF_IDLIST.
        [Dingo.NativeShell]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch {
        Write-Log 'DEBUG' "Could not notify Explorer of the file type change: $($_.Exception.Message)"
    }
}

function Register-AssociationProgId($Association) {
    $progId = Get-AssociationProgId $Association
    $target = Get-AssociationTarget $Association
    $key = "HKCU:\Software\Classes\$progId"
    New-Item -Path "$key\shell\open\command" -Force -ErrorAction Stop | Out-Null
    New-Item -Path "$key\DefaultIcon" -Force -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $key -Name '(default)' -Value $Association.Description -ErrorAction Stop
    Set-ItemProperty -Path "$key\DefaultIcon" -Name '(default)' -Value ('"{0}",0' -f $target) -ErrorAction Stop
    Set-ItemProperty -Path "$key\shell\open\command" -Name '(default)' -Value ('"{0}" "%1"' -f $target) -ErrorAction Stop
}

function Save-AssociationBackup([string]$Extension, [string]$PreviousHandler) {
    $key = "HKCU:\$script:AssociationBackupSubKey"
    if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
    $existing = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
    # Keep the first value seen. A second apply must not record Dingo's own
    # handler name as the thing to restore.
    if ($existing -and $existing.PSObject.Properties[$Extension]) { return }
    New-ItemProperty -Path $key -Name $Extension -Value $PreviousHandler -PropertyType String -Force | Out-Null
}

function Get-AssociationBackup([string]$Extension) {
    $key = "HKCU:\$script:AssociationBackupSubKey"
    if (-not (Test-Path -LiteralPath $key)) { return '' }
    $values = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
    if ($values -and $values.PSObject.Properties[$Extension]) { return [string]$values.$Extension }
    return ''
}

function Remove-AssociationBackup([string]$Extension) {
    $key = "HKCU:\$script:AssociationBackupSubKey"
    if (-not (Test-Path -LiteralPath $key)) { return }
    Remove-ItemProperty -LiteralPath $key -Name $Extension -Force -ErrorAction SilentlyContinue
}

function Add-AssociationOpenWithEntry($Association) {
    # Works even where the default cannot be changed, so a blocked extension
    # still gains a one-click way to open the tool.
    $key = "HKCU:\Software\Classes\$($Association.Extension)\OpenWithProgids"
    New-Item -Path $key -Force -ErrorAction Stop | Out-Null
    New-ItemProperty -Path $key -Name (Get-AssociationProgId $Association) -Value ([byte[]]@()) -PropertyType Binary -Force -ErrorAction Stop | Out-Null
}

function Remove-AssociationOpenWithEntry($Association) {
    $progId = Get-AssociationProgId $Association
    $keys = @(
        "HKCU:\Software\Classes\$($Association.Extension)\OpenWithProgids",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\$($Association.Extension)\OpenWithProgids"
    )
    foreach ($key in $keys) {
        if (-not (Test-Path -LiteralPath $key)) { continue }
        Remove-ItemProperty -LiteralPath $key -Name $progId -Force -ErrorAction SilentlyContinue
        if (-not @((Get-Item -LiteralPath $key).GetValueNames() | Where-Object { $_ }).Count) {
            Remove-Item -LiteralPath $key -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-ExtensionHandlerName([string]$Extension) {
    # The registry provider will not delete an unnamed default value by name, so
    # open the key for writing and delete it through the registry API instead.
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Software\Classes\$Extension", $true)
    if (-not $key) { return }
    try { $key.DeleteValue('', $false) } finally { $key.Close() }
}

function Remove-EmptyExtensionKey([string]$Extension) {
    $key = "HKCU:\Software\Classes\$Extension"
    if (-not (Test-Path -LiteralPath $key)) { return }
    $item = Get-Item -LiteralPath $key
    # Leave anything somebody else put under this extension alone. The handler
    # name lives in the unnamed default value, which GetValueNames reports as an
    # empty string, so it has to be read directly or a restored value is lost.
    if ($null -ne $item.GetValue('', $null)) { return }
    if (@($item.GetValueNames() | Where-Object { $_ }).Count -or $item.SubKeyCount) { return }
    Remove-Item -LiteralPath $key -Force -ErrorAction SilentlyContinue
}

function Get-AssociationKindState($Setting) {
    $items = @($Setting.Entries | ForEach-Object { Get-AssociationStatus $_ })
    $preferred = @($items | Where-Object PreferredSatisfied).Count
    $alternate = @($items | Where-Object AlternateSatisfied).Count
    $fallback = @($items | Where-Object State -eq 'OpenWithOnly').Count
    $status = if ($items.Count -and $preferred -eq $items.Count) { 'Preferred' }
        elseif ($items.Count -and $alternate -eq $items.Count) { 'Alternate' } else { 'Partial' }
    $text = if ($status -eq 'Preferred') {
        if ($fallback) { "Configured; Open with fallback for $fallback type(s)" } else { 'Default registrations configured' }
    } elseif ($status -eq 'Alternate') { $Setting.AlternateState } else { 'Associations partly configured' }
    $notes = @($items | ForEach-Object {
        "$($_.Extension): $($_.State); open command valid=$($_.CommandCurrent); configured Open with=$($_.ConfiguredOpenWithRegistered); Explorer Open with=$($_.ExplorerOpenWithRegistered); user choice='$($_.UserChoice)'"
    }) -join '; '
    $result = New-StateResult $status $text "$notes. Checks cover registry configuration and target presence; applications are not launched."
    $result | Add-Member NoteProperty Associations $items
    return $result
}

function Set-AssociationKindPart($Setting, [string]$DesiredState, [string]$Scope, $EntryResults = $null) {
    $failures = New-Object Collections.ArrayList
    foreach ($association in @($Setting.Entries)) {
        $before = [PSCustomObject]@{ Status='Error'; Message='Before-state unavailable.' }
        $outcome = 'Succeeded'; $message = ''
        try {
            $before = Get-AssociationStatus $association
            $progId = $before.ProgId
            if ($DesiredState -eq $Setting.PreferredState) {
                if ($before.State -eq 'ToolMissing') { throw "Target program is missing: $($before.Target)" }
                Register-AssociationProgId $association
                # Preserve any protected user choice. A verified Open With entry
                # is a successful fallback, not a claim that the default changed.
                $choice = Get-ExtensionUserChoice $association.Extension
                if ($choice -and $choice -ne $progId) {
                    $message = "Open with registered; protected default '$choice' retained."
                } else {
                    if ($before.Current -ne $progId) { Save-AssociationBackup $association.Extension $before.Current }
                    $extensionPath = "HKCU:\Software\Classes\$($association.Extension)"
                    if (-not (Test-Path -LiteralPath $extensionPath)) { New-Item -Path $extensionPath -ErrorAction Stop | Out-Null }
                    Set-ItemProperty -Path $extensionPath -Name '(default)' -Value $progId -ErrorAction Stop
                    $message = 'Default and Open with registrations configured; open command verified.'
                }
                # Write this after the extension default. Windows PowerShell 5.1's
                # registry provider can recreate a key passed to New-Item -Force,
                # which removes an OpenWithProgids child written beforehand.
                Add-AssociationOpenWithEntry $association
                if (-not (Get-AssociationStatus $association).PreferredSatisfied) { throw 'Association registration verification failed.' }
            } else {
                if ($before.UserChoice -eq $progId) {
                    throw 'Windows still selects this handler through UserChoice. Choose another default in Windows Settings before removing this association; registration retained.'
                }
                if ($before.Current -eq $progId) {
                    $previous = Get-AssociationBackup $association.Extension
                    if ($previous) { Set-ItemProperty -Path "HKCU:\Software\Classes\$($association.Extension)" -Name '(default)' -Value $previous -ErrorAction Stop }
                    else { Remove-ExtensionHandlerName $association.Extension }
                }
                Remove-AssociationOpenWithEntry $association
                Remove-EmptyExtensionKey $association.Extension
                if (-not (Get-AssociationStatus $association).AlternateSatisfied) { throw 'Dingo association references remain after removal.' }
                Remove-AssociationBackup $association.Extension
                # Keep the ProgID: other extensions or protected choices outside
                # this card may reference it. Do not invalidate their commands.
                $message = 'Extension default restored and Open with entry removed; shared program registration retained.'
            }
        } catch {
            $outcome = 'Failed'; $message = $_.Exception.Message
            [void]$failures.Add("$($association.Extension): $message")
        }
        $after = try { Get-AssociationStatus $association } catch { [PSCustomObject]@{ Status='Error'; Message=$_.Exception.Message } }
        $component = New-ChangeComponent $association.Extension $Scope $outcome $message $before $after $DesiredState
        if ($null -ne $EntryResults) { [void]$EntryResults.Add($component) }
        Write-Log 'INFO' ("ENTRY " + (ConvertTo-Json -InputObject $component -Depth 8 -Compress))
    }
    Send-AssociationChange
    if ($failures.Count) { throw ($failures -join '; ') }
}

function Get-PackageKindState($Setting) {
    $tool = @($Setting.Entries)[0]
    $found = Get-ToolDetection $tool
    $missingRuntime = @(Get-MissingToolRequirements $tool)
    $detail = "Detection: $($found.MatchedCount)/$($found.RequiredCount) rules matched ($($found.Mode)). $($found.Evidence)"
    if (-not $found.Complete) { $detail += " Missing detection targets: $($found.Missing -join '; ')." }
    if ($missingRuntime.Count) { $detail += " Missing prerequisites: $($missingRuntime -join ', ')." }
    $status = if ($found.Complete -and -not $missingRuntime.Count) { 'Preferred' } else { 'Partial' }
    $text = if (-not $found.Complete) {
        if ($found.MatchedCount) { 'Incomplete installation' } else { 'Not installed' }
    } elseif ($missingRuntime.Count) { 'Detected; prerequisites missing' }
    elseif ($found.Mode -eq 'all') { 'Minimum inventory detected' }
    elseif ($found.Version) { "Installed ($($found.Version))" } else { 'Installed' }
    $detail += ' Detection does not prove tool execution or every upstream download.'
    # What the background version check found, when the window has run one.
    $known = Get-Variable -Name ToolUpdateInfo -Scope Script -ErrorAction SilentlyContinue
    $update = if ($found.Complete -and $known -and $known.Value -is [hashtable] -and $known.Value.ContainsKey($tool.Id)) { $known.Value[$tool.Id] } else { $null }
    if ($update) {
        $updating = (Get-InstalledToolsMode) -eq 'Update'
        $have = if ($update.Installed) { $update.Installed } elseif ($found.Version) { $found.Version } else { '' }
        switch ([string]$update.Status) {
            'Available' {
                $text = if ($have) { "Installed ($have); $($update.Latest) is out" } else { "Installed; $($update.Latest) is out" }
                # Amber only when the card starts on Update installed tool. With
                # Keep chosen it still says a newer version is out, in green.
                if ($updating -and $status -eq 'Preferred') { $status = 'Partial' }
            }
            'Unknown' {
                $text = if ($have) { "Installed ($have); latest is $($update.Latest), cannot compare" } else { "Installed; version not recorded, latest is $($update.Latest)" }
                if ($updating -and $status -eq 'Preferred') { $status = 'Partial' }
            }
            'Current' {
                if ($status -eq 'Preferred' -and $have) { $text = "Installed ($have), up to date" }
            }
            'SelfManaged' {
                if ($status -eq 'Preferred') { $text = 'Installed; its own script fetches only changed files' }
            }
        }
        $detail = "Version check: $($update.Message) $detail"
    }
    $state = New-StateResult $status $text $detail
    $state | Add-Member NoteProperty Detection $found
    $state | Add-Member NoteProperty MissingPrerequisites $missingRuntime
    return $state
}

function Update-ToolLaunchers($Tool) {
    # The Run tools from anywhere and shortcut cards are the choice to have
    # launchers and shortcuts at all. Once one is on, a tool installed or
    # updated later gets its own straight away, rather than waiting for that
    # card to be applied again. A card that is off is never turned on here, and
    # the PATH is never changed here.
    # Nothing here fails the install: the tool is in place either way, and the
    # card says Partly set up until it is applied.
    try {
        $shims = Get-ExpectedShims $Tool.Id
        if ($shims.Count -and (Test-PathContainsFolder (Get-MachinePathValue) $script:ShimDirectory)) {
            foreach ($name in @($shims.Keys)) { Assert-DingoFileOwnership (Join-Path $script:ShimDirectory "$name.cmd") Shim }
            if (-not (Test-Path -LiteralPath $script:ShimDirectory -PathType Container)) {
                New-Item -ItemType Directory -Path $script:ShimDirectory -Force -ErrorAction Stop | Out-Null
            }
            foreach ($name in @($shims.Keys)) { Write-ToolShim $name $shims[$name] }
            Write-Log 'INFO' "Wrote the launcher(s) $(@($shims.Keys) -join ', ') for $($Tool.Name) into $script:ShimDirectory."
        }
    } catch {
        Write-Log 'WARN' "$($Tool.Name) is installed, but its launchers were not written: $($_.Exception.Message) Apply Run tools from anywhere to write them."
    }
    try {
        $shortcuts = Get-ExpectedShortcuts $Tool.Id
        if ($shortcuts.Count) {
            foreach ($folderInfo in @(
                [PSCustomObject]@{ Folder=$script:StartMenuShortcutDirectory; Card='Start menu shortcuts' },
                [PSCustomObject]@{ Folder=$script:DesktopShortcutDirectory; Card='Desktop shortcuts' }
            )) {
                $folder = [Environment]::ExpandEnvironmentVariables([string]$folderInfo.Folder)
                # A folder with no Dingo shortcut in it means that card is off.
                if (-not @(Get-DingoShortcutFiles $folder).Count) { continue }
                try {
                    foreach ($name in @($shortcuts.Keys)) { Assert-DingoFileOwnership (Join-Path $folder ($name + '.lnk')) Shortcut }
                    foreach ($name in @($shortcuts.Keys)) { Write-ToolShortcut $folder $name $shortcuts[$name] }
                    Write-Log 'INFO' "Wrote the shortcut(s) $(@($shortcuts.Keys) -join ', ') for $($Tool.Name) into $folder."
                } catch {
                    Write-Log 'WARN' "$($Tool.Name) is installed, but its shortcuts were not written to $($folder): $($_.Exception.Message) Apply $($folderInfo.Card) to write them."
                }
            }
        }
    } catch {
        Write-Log 'WARN' "$($Tool.Name) is installed, but its shortcuts were not checked: $($_.Exception.Message)"
    }
    Update-TaskbarLayoutIfOn
}

function Set-PackageKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    Invoke-PackageKindChange $Setting $DesiredState
    Update-ToolLaunchers @($Setting.Entries)[0]
}

function Invoke-PackageKindChange($Setting, [string]$DesiredState) {
    $tool = @($Setting.Entries)[0]
    $update = $DesiredState -eq 'Update installed tool'
    if ($DesiredState -ne $Setting.PreferredState -and -not $update) { throw "Dingo installs or updates $($tool.Name) but never removes it." }
    # Recheck in the executing account immediately before invoking an installer.
    $installed = Find-InstalledTool $tool
    if ($update -and -not $installed) { throw "$($tool.Name) is not installed. Choose Install if missing to install it first." }
    # The card says what happens. Installed installs a missing tool and never
    # touches one that is there. The Options tab only decides which choice a
    # card starts on.
    if ($installed -and -not $update) {
        Write-Log 'INFO' "$($tool.Name) is already installed ($($installed.Version)); leaving it unchanged."
        return
    }
    if (-not $update) {
        if ($tool.InstallKind -eq 'winget') { Install-WingetPackage $tool $false }
        elseif ($tool.InstallKind -eq 'script') { Install-ScriptPackage $tool }
        elseif ($tool.InstallKind -eq 'github-release') { Install-GitHubReleasePackage $tool $false }
        elseif ($tool.InstallKind -eq 'mega-page') { Install-MegaPagePackage $tool $false }
        elseif ($tool.InstallKind -eq 'python-venv') { Install-PythonVenvPackage $tool $false }
        else { throw "Install kind '$($tool.InstallKind)' is not supported in this version of Dingo." }
        return
    }
    # winget would install a second copy of a tool it does not match to its
    # package, so it is asked first, and only an offered version is installed.
    # With no winget at all, the install below repairs winget as it always has.
    if ($tool.InstallKind -eq 'winget' -and (Get-WingetPath)) {
        $check = Get-ToolUpdateStatus $tool
        if ($check.Status -eq 'Current') {
            Write-Log 'INFO' "$($tool.Name) $($check.Installed) is already the latest version; winget made no change."
            return
        }
        if ($check.Status -eq 'NotListed') { throw "$($check.Message) Dingo did not run winget install, because it would install $($tool.Name) a second time. $($tool.Name) is still installed." }
    }
    try {
        if ($tool.InstallKind -eq 'winget') { Install-WingetPackage $tool $true }
        elseif ($tool.InstallKind -eq 'script') { Install-ScriptPackage $tool }
        elseif ($tool.InstallKind -eq 'github-release') { Install-GitHubReleasePackage $tool $true }
        elseif ($tool.InstallKind -eq 'mega-page') { Install-MegaPagePackage $tool $true }
        elseif ($tool.InstallKind -eq 'python-venv') { Install-PythonVenvPackage $tool $true }
        else { throw "Install kind '$($tool.InstallKind)' is not supported in this version of Dingo." }
    } catch {
        # Say plainly that the tool is still there, so a failed update is not
        # read as a failed install.
        $reason = ([string]$_.Exception.Message).Trim()
        if ($reason -notmatch '[.!?]$') { $reason += '.' }
        $still = if (Find-InstalledTool $tool) { " $($tool.Name) is still installed." } else { '' }
        throw "The update of $($tool.Name) did not finish: $reason$still"
    }
}

function Get-ToolDefaultState($Item) {
    # The choice a tool card starts on. With Update chosen on the Options tab, a
    # tool that is installed and has something newer to fetch starts on Update
    # installed tool, so the card says what Apply will do. Everything else
    # starts on the preferred choice, Installed.
    if ($Item.Kind -ne 'Package' -or (Get-InstalledToolsMode) -ne 'Update') { return $Item.PreferredState }
    $state = $Item.CurrentState
    if (-not $state -or -not $state.PSObject.Properties['Detection'] -or -not $state.Detection.Complete) { return $Item.PreferredState }
    $known = Get-Variable -Name ToolUpdateInfo -Scope Script -ErrorAction SilentlyContinue
    $id = [string]@($Item.Entries)[0].Id
    if (-not $known -or $known.Value -isnot [hashtable] -or -not $known.Value.ContainsKey($id)) { return $Item.PreferredState }
    if ([string]$known.Value[$id].Status -in @('Available','Unknown','SelfManaged')) { return 'Update installed tool' }
    return $Item.PreferredState
}

function Set-ToolDefaultChoices([array]$Items) {
    # Puts each tool card on its default choice, unless the person picked one.
    foreach ($item in @($Items)) {
        if ($item.Kind -ne 'Package') { continue }
        if ($item.PSObject.Properties['ChoiceSetByHand'] -and $item.ChoiceSetByHand) { continue }
        $item.DesiredState = Get-ToolDefaultState $item
    }
}

function Get-Settings {
    $advanced = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $edge = 'SOFTWARE\Policies\Microsoft\Edge'
    $windowsUpdate = 'SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $windowsUpdateAU = "$windowsUpdate\AU"
    $settings = New-Object System.Collections.ArrayList

    [void]$settings.Add((New-Setting 'time-zone' 'Region & language' 'Time zone' 'The clock this computer runs on. UTC is preferred, because a timeline read in UTC needs no conversion.' 'UTC' $null 'TimeZone' @() $false $false -StateChoices (Get-TimeZoneChoices)))
    [void]$settings.Add((New-Setting 'region' 'Region & language' 'Region and formats' 'The country and number, currency, and date formats Windows uses for this account. Australia is preferred.' 'Australia (en-AU)' $null 'Region' @() $false $false -StateChoices (@((Get-RegionChoiceTable).Keys))))
    [void]$settings.Add((New-Setting 'display-language' 'Region & language' 'Display language' 'The language of the Windows interface, keyboard, and spelling, and the system locale. Australian English is preferred, to match the region card above. Windows ships no separate Australian interface, so it supplies this one through the British pack and sets the language to en-AU on top of it.' 'Australian English (en-AU)' $null 'Language' @() $false $true -StateChoices (@((Get-LanguageChoiceTable).Keys))))
    # Every date and time choice sets the same seven values, so each entry
    # carries one value per choice instead of a single preferred value.
    $dateTimeFormats = Get-DateTimeFormatChoices
    $dateTimeEntries = @(foreach ($valueName in @('sShortDate','sShortTime','sTimeFormat','sDate','iDate','iTime','iTLZero')) {
        $states = @{}
        foreach ($label in @($dateTimeFormats.Keys)) { $states[$label] = [string]$dateTimeFormats[$label][$valueName] }
        New-Entry User 'Control Panel\International' $valueName $states[@($dateTimeFormats.Keys)[0]] $script:RemoveValue String -States $states
    })
    [void]$settings.Add((New-Setting 'date-time-format' 'Region & language' 'Date and time format' 'How this account writes dates and times. ISO-style is preferred, because yyyy-MM-dd sorts correctly and is never read the wrong way round.' 'ISO-style / 24-hour (yyyy-MM-dd HH:mm)' $null 'Registry' $dateTimeEntries -StateChoices (@($dateTimeFormats.Keys))))

    [void]$settings.Add((New-Setting 'taskbar-search' 'Taskbar' 'Search box' 'Hide or show the taskbar Search box.' 'Hidden' 'Shown' 'Registry' @(
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 0 2)
    ) $true))
    [void]$settings.Add((New-Setting 'task-view' 'Taskbar' 'Task View button' 'Hide or show Task View on the taskbar.' 'Hidden' 'Shown' 'Registry' @(
        (New-Entry User $advanced 'ShowTaskViewButton' 0 $script:RemoveValue)
    ) $true))
    [void]$settings.Add((New-Setting 'widgets' 'Taskbar' 'Windows Widgets' 'Remove the Windows Widgets packages from this Windows account. Other user profiles are left unchanged.' 'Removed' $null 'WidgetsPackage' @() $true $true))
    [void]$settings.Add((New-Setting 'm365-copilot' 'Taskbar' 'Microsoft 365 Copilot app' 'Remove the Microsoft 365 Copilot app from this Windows account. This takes its taskbar pin away, which Windows gives no other way to remove. Other user profiles are left unchanged, and an organisation that manages this computer can install the app again.' 'Removed' $null 'M365CopilotPackage' @() $true))
    [void]$settings.Add((New-Setting 'taskbar-combine' 'Taskbar' 'Combine taskbar buttons' 'Choose whether taskbar buttons are combined.' 'Never combine' 'Always combine' 'Registry' @(
        (New-Entry User $advanced 'TaskbarGlomLevel' 2 $script:RemoveValue),
        (New-Entry User $advanced 'MMTaskbarGlomLevel' 2 $script:RemoveValue)
    ) $true))
    [void]$settings.Add((New-Setting 'end-task' 'Taskbar' 'End task on right-click' 'Enable or disable End task in app taskbar menus.' 'Enabled' 'Disabled' 'Registry' @(
        (New-Entry User "$advanced\TaskbarDeveloperSettings" 'TaskbarEndTask' 1 $script:RemoveValue)
    ) $true))

    [void]$settings.Add((New-Setting 'explorer-landing' 'File Explorer' 'Default landing page' 'Choose This PC or Home for new Explorer windows.' 'This PC' 'Home' 'Registry' @(
        (New-Entry User $advanced 'LaunchTo' 1 $script:RemoveValue)
    ) $true))
    [void]$settings.Add((New-Setting 'hidden-files' 'File Explorer' 'Hidden files and folders' 'Show or hide items carrying the hidden attribute.' 'Shown' 'Hidden' 'Registry' @(
        (New-Entry User $advanced 'Hidden' 1 2)
    ) $true))
    [void]$settings.Add((New-Setting 'file-extensions' 'File Explorer' 'File-name extensions' 'Show or hide extensions such as .exe and .txt.' 'Shown' 'Hidden' 'Registry' @(
        (New-Entry User $advanced 'HideFileExt' 0 1)
    ) $true))
    [void]$settings.Add((New-Setting 'protected-files' 'File Explorer' 'Protected operating-system files' 'CAUTION: showing these exposes sensitive system files.' 'Shown' 'Hidden' 'Registry' @(
        (New-Entry User $advanced 'ShowSuperHidden' 1 0)
    ) $true))
    [void]$settings.Add((New-Setting 'expand-nav' 'File Explorer' 'Expand navigation pane' 'Expand the navigation tree to the current folder.' 'Enabled' 'Disabled' 'Registry' @(
        (New-Entry User $advanced 'NavPaneExpandToCurrentFolder' 1 $script:RemoveValue)
    ) $true))
    [void]$settings.Add((New-Setting 'folder-view' 'File Explorer' 'Default folder view' 'Open every folder in Details view, with name, date, type, and size columns. This also resets the view saved for each folder already opened in this account, and clears the ShellBags that record those folders.' 'Details for every folder' 'Windows default' 'FolderView' @() $true))
    [void]$settings.Add((New-Setting 'long-paths' 'Windows features' 'Win32 long paths' 'Allow long-path-aware applications to exceed MAX_PATH.' 'Enabled' 'Disabled/default' 'Registry' @(
        (New-Entry Machine 'SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled' 1 0)
    ) $false $true))

    [void]$settings.Add((New-Setting 'onedrive' 'Windows features' 'OneDrive file sync' 'Disable by policy without uninstalling OneDrive or deleting files.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC' 1 $script:RemoveValue),
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSync' 1 $script:RemoveValue)
    ) $false $true))
    [void]$settings.Add((New-Setting 'windows-copilot' 'Windows features' 'Windows Copilot and taskbar icon' 'Turns off the built-in Windows Copilot by policy, hides the Copilot taskbar button, and removes the Copilot taskbar pins Dingo can find. It does not uninstall the Copilot app; a pin for that app may need to be removed by hand.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1 $script:RemoveValue),
        (New-Entry ElevatedUser 'Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1 $script:RemoveValue),
        (New-Entry User $advanced 'ShowCopilotButton' 0 1),
        (New-Entry User 'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsCopilot' 'AllowCopilotRuntime' 0 1)
    ) $true $true))

    # This is the switch under Settings > Apps > Resume, not the badge switch
    # under Settings > Taskbar. The badge switch writes IsEnabled under
    # Explorer\Advanced, but Windows 11 25H2 ignores that value when anything
    # other than Settings writes it, even after a sign-out.
    [void]$settings.Add((New-Setting 'resume' 'Windows features' 'Cross-device Resume' 'Turn off Resume, which offers to continue on this PC an app or file you were using on a linked phone. This is the switch in Settings > Apps > Resume. The Resume switch in the taskbar settings only hides a badge, and Dingo cannot change it.' 'Disabled' 'Enabled' 'Registry' @(
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration' 'IsResumeAllowed' 0 1),
        (New-Entry Machine 'SOFTWARE\Microsoft\PolicyManager\default\Connectivity\DisableCrossDeviceResume' 'value' 1 0)
    )))

    [void]$settings.Add((New-Setting 'windows-update' 'Windows Update' 'Automatic updates and restarts' 'Windows installs updates on its own, then restarts the computer to finish them. A restart in the middle of a long job, such as imaging a disk or processing evidence, stops the job and can lose hours of work. This tells Windows not to download or install updates by itself, and not to restart while someone is signed in. You then install updates yourself, from Settings > Windows Update, between jobs. CAUTION: it also hides update messages, including restart warnings, so updates are easy to forget. Works on Pro, Enterprise, and Education editions.' 'Manual (I choose when to update)' 'Automatic (Windows default)' 'Registry' @(
        (New-Entry Machine $windowsUpdateAU 'NoAutoUpdate' 1 $script:RemoveValue),
        (New-Entry Machine $windowsUpdateAU 'NoAutoRebootWithLoggedOnUsers' 1 $script:RemoveValue),
        (New-Entry Machine $windowsUpdate 'SetComplianceDeadlineForQU' 0 $script:RemoveValue),
        (New-Entry Machine $windowsUpdate 'SetComplianceDeadlineForFU' 0 $script:RemoveValue),
        (New-Entry Machine $windowsUpdate 'SetUpdateNotificationLevel' 1 $script:RemoveValue),
        (New-Entry Machine $windowsUpdate 'UpdateNotificationLevel' 2 $script:RemoveValue),
        (New-Entry Machine $windowsUpdate 'NoUpdateNotificationsDuringActiveHours' 0 $script:RemoveValue)
    ) -Requirements @{ Editions=@('Professional','ProfessionalN','ProfessionalEducation','ProfessionalWorkstation','Enterprise','EnterpriseN','EnterpriseS','Education','EducationN','IoTEnterprise') }))

    # Each edition gets the lowest diagnostic data level it obeys. See
    # Get-LowestDiagnosticDataLevel.
    $dataCollection = 'SOFTWARE\Policies\Microsoft\Windows\DataCollection'
    $inputPersonalization = 'Software\Microsoft\InputPersonalization'
    $diagnosticLevel = Get-LowestDiagnosticDataLevel
    $diagnosticText = if ($diagnosticLevel -eq 0) {
        'Turns diagnostic data off, so Windows sends none to Microsoft. This edition of Windows allows that. Microsoft then gets no report when an update fails.'
    } else {
        'Sends Microsoft only the required diagnostic data. This edition of Windows cannot turn diagnostic data off; only Enterprise, Education and Server can.'
    }
    [void]$settings.Add((New-Setting 'diagnostic-data' 'Privacy' 'Diagnostic data and activity tracking' "$diagnosticText Turns off feedback requests and activity history for the computer. For this account, turns off the advertising ID, tailored experiences, online speech recognition, inking and typing data, and app-launch tracking for Start. Also opts PowerShell 7 out of its telemetry. Switching back puts back the values a clean Windows install has. It leaves the advertising ID and tailored experiences as they are, because you choose those during Windows setup." 'Reduced' 'Windows default' 'Registry' @(
        (New-Entry Machine $dataCollection 'AllowTelemetry' $diagnosticLevel $script:RemoveValue),
        (New-Entry Machine $dataCollection 'DoNotShowFeedbackNotifications' 1 $script:RemoveValue),
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0 $script:RemoveValue),
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 0 $script:RemoveValue),
        (New-Entry Machine 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' 'POWERSHELL_TELEMETRY_OPTOUT' '1' $script:RemoveValue String),
        # The Windows default values are what a clean Windows 11 Pro 25H2
        # install held after setup (2026-09-25). A value that install did not
        # have is removed; a switch turned on in Settings still reads as default.
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0 (Get-LeaveValue)),
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0 (Get-LeaveValue)),
        (New-Entry User 'Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 0 $script:RemoveValue -AlsoAccept @(1)),
        (New-Entry User 'Software\Microsoft\Input\TIPC' 'Enabled' 0 $script:RemoveValue -AlsoAccept @(1)),
        (New-Entry User $inputPersonalization 'RestrictImplicitInkCollection' 1 0 -AlsoAccept @($script:RemoveValue)),
        (New-Entry User $inputPersonalization 'RestrictImplicitTextCollection' 1 0 -AlsoAccept @($script:RemoveValue)),
        (New-Entry User "$inputPersonalization\TrainedDataStore" 'HarvestContacts' 0 1 -AlsoAccept @($script:RemoveValue)),
        (New-Entry User 'Software\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0 1 -AlsoAccept @($script:RemoveValue)),
        (New-Entry User $advanced 'Start_TrackProgs' 0 $script:RemoveValue -AlsoAccept @(1))
    ) $true))
    # The Windows default start types are what a clean Windows 11 Pro 25H2
    # install had (2026-09-25). Several of them start with a delay; Set-Service
    # does not touch that flag, so switching back keeps the delay. Services
    # left on Manual keep running until the next restart, because an app may be
    # using one now.
    [void]$settings.Add((New-Setting 'background-services' 'Windows features' 'Background services' 'Stops five Windows services from starting with Windows: Downloaded Maps Manager, Storage Service, Inventory and Compatibility Appraisal, Windows AI Components Host, and Windows Health and Optimized Experiences. They change from Automatic to Manual, so they still start when an app or a Windows feature asks for them. Also disables Microsoft Usage and Quality Insights, which Windows says produces facts for self-healing and optional workflows such as Personalized offers. The change takes full effect at the next restart. Switching back puts back the start types of a clean Windows install.' 'Start only when needed' 'Windows default' 'Service' @(
        (New-ServiceEntry 'MapsBroker' 'Manual' 'Automatic'),
        (New-ServiceEntry 'StorSvc' 'Manual' 'Automatic'),
        (New-ServiceEntry 'InventorySvc' 'Manual' 'Automatic'),
        (New-ServiceEntry 'WSAIFabricSvc' 'Manual' 'Automatic'),
        (New-ServiceEntry 'whesvc' 'Manual' 'Automatic'),
        (New-ServiceEntry 'wuqisvc' 'Disabled' 'Manual')
    )))
    [void]$settings.Add((New-Setting 'telemetry-service' 'Privacy' 'Telemetry service (DiagTrack)' 'Stops and disables the Connected User Experiences and Telemetry service. This is the Windows service that sends diagnostic data to Microsoft. Windows Error Reporting is a separate service and still runs, so crash reports can still be sent. Switching back makes the service start automatically again.' 'Disabled' 'Automatic' 'Service' @(
        (New-ServiceEntry 'DiagTrack' 'Disabled' 'Automatic')
    )))
    [void]$settings.Add((New-Setting 'defender-samples' 'Privacy' 'Defender automatic sample submission' 'Stops Microsoft Defender from uploading suspicious files to Microsoft. On an analysis machine, those files can be case evidence. This is the Automatic sample submission switch in Windows Security. Dingo does not change cloud-delivered protection. CAUTION: Never send also turns off Block at first sight, which blocks new malware within seconds.' 'Never send' 'Send safe samples' 'DefenderSample'))

    [void]$settings.Add((New-Setting 'edge-first-run' 'Microsoft Edge' 'First-run and import extras' 'Suppress or restore default Edge first-run, import, and recommendation policies.' 'Suppressed' 'Allowed/default' 'Registry' @(
        (New-Entry Machine $edge 'HideFirstRunExperience' 1 $script:RemoveValue),
        (New-Entry Machine $edge 'AutoImportAtFirstRun' 4 $script:RemoveValue),
        (New-Entry Machine $edge 'ImportOnEachLaunch' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'ImportBrowserSettings' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'ShowRecommendationsEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'PersonalizationReportingEnabled' 0 $script:RemoveValue)
    )))
    [void]$settings.Add((New-Setting 'edge-passwords' 'Microsoft Edge' 'Edge password manager' 'Disable or restore default password saving, generation, monitoring, and passkeys.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry Machine $edge 'PasswordManagerEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'PasswordGeneratorEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'PasswordMonitorAllowed' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'PasswordManagerPasskeysEnabled' 0 $script:RemoveValue)
    )))
    [void]$settings.Add((New-Setting 'edge-copilot' 'Microsoft Edge' 'Copilot in Edge' 'Disable or restore default Copilot-related Edge surfaces and page access.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry Machine $edge 'HubsSidebarEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'Microsoft365CopilotChatIconEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'CopilotPageContext' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'AllowBrowsingWithCopilot' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'M365LinksAutoOpenCopilotEnabled' 0 $script:RemoveValue)
    )))
    # Edge treats DefaultSearchProvider* as a protected policy and blocks it on a
    # device that is not domain joined, Entra joined, or Intune enrolled, which is
    # every standalone analysis VM. ManagedSearchEngines is not protected and does
    # apply. It replaces the whole engine list, so Bing is never created rather
    # than removed. Written to the Recommended key so an analyst can still change
    # engines afterwards. Only the default entry may carry is_default: adding
    # "is_default": false to another entry makes Edge reject the whole policy
    # silently. DefaultSearchProviderSearchURL suppresses ManagedSearchEngines, so
    # the old values must be absent for the preferred state to hold.
    # DuckDuckGo is the default because Google now asks for a CAPTCHA on most
    # analysis VMs. Google stays in the list.
    $searchEngines = '[{"is_default":true,"keyword":"duckduckgo.com","name":"DuckDuckGo","search_url":"https://duckduckgo.com/?q={searchTerms}","suggest_url":"https://duckduckgo.com/ac/?q={searchTerms}&type=list"},{"keyword":"google.com","name":"Google","search_url":"https://www.google.com/search?q={searchTerms}"}]'
    [void]$settings.Add((New-Setting 'edge-search-engines' 'Microsoft Edge' 'Search engines' 'Offer DuckDuckGo and Google only, with DuckDuckGo as the default. Bing is never added. Restart Edge to finish applying it.' 'DuckDuckGo and Google, no Bing' 'Browser default (includes Bing)' 'Registry' @(
        (New-Entry Machine "$edge\Recommended" 'ManagedSearchEngines' $searchEngines $script:RemoveValue String),
        (New-Entry Machine $edge 'DefaultSearchProviderEnabled' $script:RemoveValue $script:RemoveValue),
        (New-Entry Machine $edge 'DefaultSearchProviderName' $script:RemoveValue $script:RemoveValue String),
        (New-Entry Machine $edge 'DefaultSearchProviderKeyword' $script:RemoveValue $script:RemoveValue String),
        (New-Entry Machine $edge 'DefaultSearchProviderSearchURL' $script:RemoveValue $script:RemoveValue String),
        (New-Entry Machine $edge 'DefaultSearchProviderSuggestURL' $script:RemoveValue $script:RemoveValue String)
    )))

    # None of these are protected policies, so they apply on an unmanaged VM.
    # The three NewTabPage values are what actually removes the news feed,
    # weather, and background images; WinUtil's Edge debloat does not cover them.
    [void]$settings.Add((New-Setting 'edge-debloat' 'Microsoft Edge' 'Clutter, promotions, and new tab page' 'Remove the new tab page news feed, weather, background images, and quick links, plus Collections, shopping, Rewards, Insider and default-browser promotions, feedback, telemetry, and the Copilot Discover Chat extension. Sends Do Not Track. Restart Edge to finish applying it.' 'Removed' 'Edge default' 'Registry' @(
        (New-Entry Machine $edge 'NewTabPageContentEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'NewTabPageAllowedBackgroundTypes' 3 $script:RemoveValue),
        (New-Entry Machine $edge 'NewTabPageQuickLinksEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'EdgeCollectionsEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'EdgeShoppingAssistantEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'ShowMicrosoftRewards' 0 $script:RemoveValue),
        # These retired policies were written by earlier Dingo versions. Remove
        # them for either card choice so an upgrade cleans up existing machines.
        (New-Entry Machine $edge 'WalletDonationEnabled' $script:RemoveValue $script:RemoveValue),
        (New-Entry Machine $edge 'MicrosoftEdgeInsiderPromotionEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'DefaultBrowserSettingsCampaignEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'WebWidgetAllowed' $script:RemoveValue $script:RemoveValue),
        (New-Entry Machine $edge 'UserFeedbackAllowed' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'AlternateErrorPagesEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'EdgeAssetDeliveryServiceEnabled' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'DiagnosticData' 0 $script:RemoveValue),
        (New-Entry Machine $edge 'ConfigureDoNotTrack' 1 $script:RemoveValue),
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\EdgeUpdate' 'CreateDesktopShortcutDefault' 0 $script:RemoveValue),
        # Copilot's "Discover Chat" extension.
        (New-Entry Machine "$edge\ExtensionInstallBlocklist" '1' 'ofefcgjbeghpigppfmkologfjadafddi' $script:RemoveValue String)
    )))

    [void]$settings.Add((New-Setting 'terminal-cwd' 'Windows Terminal' 'Windows PowerShell starting directory' 'Use the parent process directory or the user profile.' 'Parent process directory' 'User profile directory' 'Terminal'))
    [void]$settings.Add((New-Setting 'start-bing' 'Start menu' 'Bing/web search' 'Disable or restore default web suggestions in Start/Search.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry ElevatedUser 'Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1 $script:RemoveValue),
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0 $script:RemoveValue)
    ) $true))
    [void]$settings.Add((New-Setting 'start-recommendations' 'Start menu' 'Recommendations' 'Disable or restore default recent and recommended content.' 'Disabled' 'Enabled/default' 'Registry' @(
        (New-Entry User $advanced 'Start_TrackDocs' 0 1),
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-338388Enabled' 0 $script:RemoveValue),
        (New-Entry User 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SystemPaneSuggestionsEnabled' 0 $script:RemoveValue),
        (New-Entry Machine 'SOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedSection' 1 $script:RemoveValue)
    ) $true))

    # Tools come from a catalog rather than from literals here, so Tools.json can
    # add more of them later without a code change.
    foreach ($tool in (Get-ToolCatalog)) {
        [void]$settings.Add((New-Setting $tool.Id $tool.Category $tool.Name $tool.Description 'Installed' $null 'Package' @($tool) $false $false `
            @{ WingetRequired = ($tool.InstallKind -eq 'winget'); RequiredTools = @($tool.Requires) } 'Install tools' 'Not installed'))
    }
    # Shortcuts come after the tool cards, because a shortcut is only written for
    # a program that is already on disk.
    [void]$settings.Add((New-Setting 'tools-start-menu' 'Tools' 'Start menu shortcuts' `
        "Puts a shortcut for each installed window tool into a DFIR Tools folder in the Start menu, for every account on this computer. Some installers make no shortcut at all, so the program is on disk but nobody can find it. Turning this off removes only the shortcuts Dingo made." `
        'Created' 'Not created' 'Shortcut' @([PSCustomObject]@{ Scope='Machine'; Folder=$script:StartMenuShortcutDirectory }) $false $false @{} 'Tool shortcuts'))
    [void]$settings.Add((New-Setting 'tools-desktop' 'Tools' 'Desktop shortcuts' `
        "Puts the same shortcuts on the shared Desktop, for every account on this computer. Turning this off removes only the shortcuts Dingo made." `
        'Created' 'Not created' 'Shortcut' @([PSCustomObject]@{ Scope='Machine'; Folder=$script:DesktopShortcutDirectory }) $false $false @{} 'Tool shortcuts'))
    # RestartRequired, because Explorer reads the layout when someone signs in.
    [void]$settings.Add((New-Setting 'tools-taskbar-pins' 'Tools' 'Pin to taskbar' `
        "Pins Windows Terminal and LibreWolf to the taskbar for every account on this computer, after the apps already pinned there. It uses the Start Layout policy, the way Microsoft supports for taskbar pins. Sign out and back in after you apply it. Windows can show the pins straight away, but until you sign in again an open LibreWolf gets a second taskbar button. LibreWolf is pinned only once it is installed. Turning this off empties Dingo's layout file, and Windows removes the pins at the next sign-in." `
        'Pinned' 'Not pinned' 'TaskbarPin' @() $false $true @{} 'Tool shortcuts'))
    # Added last on purpose. The elevated worker runs the plan in this order, so
    # the launchers are written after the tools they point at are installed.
    [void]$settings.Add((New-Setting 'tools-on-path' 'Tools' 'Run tools from anywhere' `
        "Puts one small launcher for each installed command-line tool into a bin folder inside your tools folder, then adds that single folder to the computer PATH. You can then type EvtxECmd from any folder. The folder is added at the end of the PATH, so a tool can never shadow a Windows command. The card says which folder once it is read." `
        'On the PATH' 'Not on the PATH' 'ToolPath' @() $false $false @{} 'Tool shortcuts'))
    # File types come last. They point at a program, so the program has to be
    # installed first, and the worker applies the plan in this order.
    foreach ($tool in (Get-ToolCatalog)) {
        if (-not @($tool.Associations).Count) { continue }
        $extensions = @($tool.Associations | ForEach-Object { $_.Extension })
        $settingId = 'assoc-' + ($tool.Id -replace '^tool-', '')
        [void]$settings.Add((New-Setting $settingId $tool.Category "$($tool.Name) file types" `
            ("Open $($extensions -join ', ') with $($tool.Name). This is a choice for your account only, so no administrator approval is needed. Windows refuses to hand over a file type another app already owns; Dingo says which ones on the card and adds an Open with entry for those instead.") `
            'Configure defaults / Open with' 'Dingo extension choices removed' 'Association' @($tool.Associations) $false $false @{} 'File associations'))
    }
    return ,$settings
}

function Test-SettingHasScope($Setting, [ValidateSet('User','Machine','ElevatedUser')][string]$Scope) {
    $handler = Get-SettingHandler $Setting.Kind
    return @(& $handler.GetScopes $Setting.Entries) -contains $Scope
}

function Get-EntryPath($Entry) {
    if ($Entry.Scope -eq 'User') { return "HKCU:\$($Entry.Path)" }
    if ($Entry.Scope -eq 'ElevatedUser') {
        if ($MachineWorker) {
            if ($TargetUserSid -notmatch '^S-\d(?:-\d+)+$') { throw 'The desktop user SID supplied to the administrator step is invalid.' }
            return "Registry::HKEY_USERS\$TargetUserSid\$($Entry.Path)"
        }
        return "HKCU:\$($Entry.Path)"
    }
    return "HKLM:\$($Entry.Path)"
}

function Get-EntryValue($Entry) {
    $path = Get-EntryPath $Entry
    try {
        if (-not (Test-Path -LiteralPath $path -ErrorAction Stop)) {
            return [PSCustomObject]@{ Status='Missing'; Exists=$false; Value=$null; ValueType=''; ErrorMessage='' }
        }
        $properties = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
        $property = $properties.PSObject.Properties[$Entry.Name]
        if (-not $property) {
            return [PSCustomObject]@{ Status='Missing'; Exists=$false; Value=$null; ValueType=''; ErrorMessage='' }
        }
        $valueType = [string](Get-Item -LiteralPath $path -ErrorAction Stop).GetValueKind($Entry.Name)
        return [PSCustomObject]@{ Status='Present'; Exists=$true; Value=$property.Value; ValueType=$valueType; ErrorMessage='' }
    } catch {
        return [PSCustomObject]@{ Status='Error'; Exists=$false; Value=$null; ValueType=''; ErrorMessage=$_.Exception.Message }
    }
}

function Test-EntryValue($Entry, $Expected) {
    if ($Expected -eq (Get-LeaveValue)) { return $true }
    $actual = Get-EntryValue $Entry
    if ($actual.Status -eq 'Error') {
        throw "Could not read $(Get-EntryPath $Entry)\$($Entry.Name): $($actual.ErrorMessage)"
    }
    if ($Expected -eq $script:RemoveValue) { return -not $actual.Exists }
    return $actual.Exists -and $actual.ValueType -eq $Entry.Type -and ([string]$actual.Value -ceq [string]$Expected)
}

function Set-EntryValue($Entry, $DesiredState, $Setting) {
    if ($Entry.Scope -in @('Machine','ElevatedUser') -and -not (Test-IsAdministrator)) { throw 'This registry setting requires elevation.' }
    $wanted = Get-EntryWantedValue $Entry $DesiredState $Setting
    $path = Get-EntryPath $Entry
    if ($wanted -eq (Get-LeaveValue)) {
        Write-Log 'DEBUG' "Left $path\$($Entry.Name) as it is"
        return
    }
    if ($wanted -eq $script:RemoveValue) {
        $current = Get-EntryValue $Entry
        if ($current.Status -eq 'Error') { throw "Could not read $path\$($Entry.Name) before removing it: $($current.ErrorMessage)" }
        if ($current.Exists) { Remove-ItemProperty -LiteralPath $path -Name $Entry.Name -ErrorAction Stop }
    } else {
        if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
        New-ItemProperty -LiteralPath $path -Name $Entry.Name -Value $wanted -PropertyType $Entry.Type -Force | Out-Null
    }
    if (-not (Test-EntryValue $Entry $wanted)) { throw "Verification failed for $path\$($Entry.Name)." }
    Write-Log 'DEBUG' "Verified $path\$($Entry.Name) => $wanted"
}

function Get-TerminalFiles {
    @(
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json')
    ) | Where-Object { Test-Path -LiteralPath $_ }
}

function Get-PowerShellProfiles($SettingsObject) {
    if (-not $SettingsObject.profiles -or -not $SettingsObject.profiles.list) { return @() }
    @($SettingsObject.profiles.list | Where-Object {
        $profileName = if ($_.PSObject.Properties['name']) { [string]$_.name } else { '' }
        $commandLine = if ($_.PSObject.Properties['commandline']) { [string]$_.commandline } else { '' }
        $profileName -eq 'Windows PowerShell' -or $commandLine -match '(^|[\\/])powershell(\.exe)?(\s|$)'
    })
}

function ConvertTo-StrictJson([string]$Text) {
    # Windows Terminal writes JSONC: // and /* */ comments plus trailing commas.
    # Windows PowerShell 5.1 ConvertFrom-Json rejects all three, so remove them
    # before parsing. Scan character by character and skip anything inside a
    # string literal, otherwise the // in a URL such as https://aka.ms would be
    # mistaken for the start of a comment.
    $builder = New-Object Text.StringBuilder
    $length = $Text.Length
    $inString = $false
    $index = 0
    while ($index -lt $length) {
        $character = $Text[$index]
        if ($inString) {
            [void]$builder.Append($character)
            if ($character -eq '\') {
                if ($index + 1 -lt $length) { [void]$builder.Append($Text[$index + 1]) }
                $index += 2
                continue
            }
            if ($character -eq '"') { $inString = $false }
            $index++
            continue
        }
        if ($character -eq '"') {
            $inString = $true
            [void]$builder.Append($character)
            $index++
            continue
        }
        if ($character -eq '/' -and $index + 1 -lt $length) {
            $next = $Text[$index + 1]
            if ($next -eq '/') {
                while ($index -lt $length -and $Text[$index] -notin @("`r","`n")) { $index++ }
                continue
            }
            if ($next -eq '*') {
                $index += 2
                while ($index + 1 -lt $length -and -not ($Text[$index] -eq '*' -and $Text[$index + 1] -eq '/')) { $index++ }
                if ($index + 1 -ge $length) { throw 'Unterminated JSONC block comment.' }
                $index += 2
                # Keep the JSON tokens either side of the comment apart.
                [void]$builder.Append(' ')
                continue
            }
        }
        [void]$builder.Append($character)
        $index++
    }
    # Remove trailing commas only outside strings, after comments have become
    # whitespace. A regex here would also change text such as "keep,}".
    $clean = $builder.ToString()
    [void]$builder.Clear()
    $inString = $false
    for ($index = 0; $index -lt $clean.Length; $index++) {
        $character = $clean[$index]
        if ($inString) {
            [void]$builder.Append($character)
            if ($character -eq '\' -and $index + 1 -lt $clean.Length) {
                $index++
                [void]$builder.Append($clean[$index])
            } elseif ($character -eq '"') { $inString = $false }
            continue
        }
        if ($character -eq '"') { $inString = $true }
        if ($character -eq ',') {
            $nextIndex = $index + 1
            while ($nextIndex -lt $clean.Length -and [char]::IsWhiteSpace($clean[$nextIndex])) { $nextIndex++ }
            if ($nextIndex -lt $clean.Length -and $clean[$nextIndex] -in @('}',']')) {
                # Only a comma that closes a real value is a trailing comma.
                # After another comma, an opening brace, or a colon, the file is
                # broken, and dropping the comma would repair '{"a":1,,}' into
                # '{"a":1,}', which PowerShell 7 accepts and 5.1 rejects. Leave
                # it in place so a broken file is refused on every runtime.
                $previous = $builder.Length - 1
                while ($previous -ge 0 -and [char]::IsWhiteSpace($builder[$previous])) { $previous-- }
                $previousCharacter = if ($previous -ge 0) { $builder[$previous] } else { [char]0 }
                if ($previousCharacter -notin @([char]',',[char]'{',[char]'[',[char]':',[char]0)) { continue }
            }
        }
        [void]$builder.Append($character)
    }
    return $builder.ToString()
}

function Read-JsonFileTolerantly([string]$Path) {
    $raw = Get-Content -LiteralPath $Path -Raw
    try { return ($raw | ConvertFrom-Json -ErrorAction Stop) }
    catch { Write-Log 'DEBUG' "Strict JSON parse of '$Path' failed; retrying without JSONC comments and trailing commas." }
    try { return (ConvertTo-StrictJson $raw | ConvertFrom-Json -ErrorAction Stop) }
    catch { throw "Could not safely parse '$Path'. $($_.Exception.Message)" }
}

function Read-TerminalJson([string]$Path) { Read-JsonFileTolerantly $Path }

function Get-TerminalState {
    $files = @(Get-TerminalFiles)
    if (-not $files) { return 'Unavailable (launch Terminal once)' }
    $states = @()
    foreach ($path in $files) {
        $settingsObject = Read-TerminalJson $path
        $profiles = @(Get-PowerShellProfiles $settingsObject)
        if (-not $profiles) { $states += 'Missing profile'; continue }
        foreach ($profile in $profiles) {
            if ($profile.PSObject.Properties['startingDirectory'] -and $null -eq $profile.startingDirectory) { $states += 'Parent process directory' }
            elseif (-not $profile.PSObject.Properties['startingDirectory'] -or [string]$profile.startingDirectory -eq '%USERPROFILE%') { $states += 'User profile directory' }
            else { $states += "Custom: $($profile.startingDirectory)" }
        }
    }
    $unique = @($states | Select-Object -Unique)
    if ($unique.Count -eq 1) { return $unique[0] }
    return 'Mixed/custom'
}

function Set-TerminalState([string]$DesiredState) {
    $files = @(Get-TerminalFiles)
    if (-not $files) { throw 'Windows Terminal settings.json was not found. Launch Windows Terminal once, then retry.' }
    foreach ($path in $files) {
        $settingsObject = Read-TerminalJson $path
        $profiles = @(Get-PowerShellProfiles $settingsObject)
        if (-not $profiles) { throw "Windows PowerShell profile not found in '$path'." }
        # Rewriting the file serializes plain JSON. Any comment the operator added
        # survives only in the backup, so record that before the file is replaced.
        if ((Get-Content -LiteralPath $path -Raw) -match '(?m)^\s*(//|/\*)') {
            Write-Log 'WARN' "'$path' contains comments. They are preserved in the backup but not in the rewritten file."
        }
        $wanted = if ($DesiredState -eq 'Parent process directory') { $null } else { '%USERPROFILE%' }
        foreach ($profile in $profiles) {
            if ($profile.PSObject.Properties['startingDirectory']) { $profile.startingDirectory = $wanted }
            else { $profile | Add-Member -NotePropertyName startingDirectory -NotePropertyValue $wanted }
        }
        $json = $settingsObject | ConvertTo-Json -Depth 100
        $null = $json | ConvertFrom-Json -ErrorAction Stop
        $backup = "$path.backup-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')-$([Guid]::NewGuid().ToString('N').Substring(0,8))"
        Write-Utf8FileAtomically $path $json $backup
        Write-Log 'DEBUG' "Updated '$path'; backup '$backup'"
        Remove-StaleTerminalBackups $path
    }
    if ((Get-TerminalState) -ne $DesiredState) { throw 'Windows Terminal verification failed.' }
}

function Get-CurrentUserWidgetsPackages {
    $packageNames = @('Microsoft.WidgetsPlatformRuntime','MicrosoftWindows.Client.WebExperience')
    $packages = New-Object System.Collections.ArrayList
    foreach ($packageName in $packageNames) {
        try {
            $found = @(Get-AppxPackage -Name $packageName -ErrorAction Stop)
            foreach ($package in $found) {
                if (-not ($packages | Where-Object PackageFullName -eq $package.PackageFullName)) { [void]$packages.Add($package) }
            }
        } catch {
            throw "Could not inspect the $packageName package for the current Windows account. $($_.Exception.Message)"
        }
    }
    return @($packages)
}

function Get-WidgetsPackageState {
    $packages = @(Get-CurrentUserWidgetsPackages)
    if (-not $packages) { return 'Removed' }
    $names = @($packages | Select-Object -ExpandProperty Name -Unique)
    return "Installed for this account: $($names -join ', ')"
}

function Remove-WidgetsPackages {
    # Stop only Microsoft's own Widgets host processes. A wildcard such as
    # '*Widget*' would also match unrelated third-party tools on an analyst VM.
    Get-Process -Name 'Widgets','WidgetService','WidgetBoard' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    foreach ($package in @(Get-CurrentUserWidgetsPackages)) {
        Write-Log 'DEBUG' "Removing Widgets package $($package.PackageFullName)"
        Remove-AppxPackage -Package $package.PackageFullName -ErrorAction Stop
    }
    $remaining = @(Get-CurrentUserWidgetsPackages)
    if ($remaining) {
        throw "Widgets package removal did not finish for this account. Still installed: $(@($remaining.Name | Select-Object -Unique) -join ', ')."
    }
    Write-Log 'DEBUG' 'Verified that Windows Widgets packages are removed for the current account.'
}

# Explorer picks a folder's view from the template for its folder type. The
# account copy of the templates overrides the computer copy, so Dingo copies
# the computer set into the account and sets every view in it to Details. A
# folder that was already opened keeps the view saved in its shell bag, so the
# bags are cleared too. Explorer rewrites them when it closes, and Dingo
# restarts Explorer after this card for that reason.
function Get-FolderViewPaths {
    [PSCustomObject]@{
        MachineTypes = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\FolderTypes'
        UserTypes = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FolderTypes'
        Bags = @(
            'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags',
            'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\BagMRU',
            'HKCU:\Software\Microsoft\Windows\Shell\Bags',
            'HKCU:\Software\Microsoft\Windows\Shell\BagMRU'
        )
    }
}

function Get-FolderViewState {
    $paths = Get-FolderViewPaths
    if (-not (Test-Path -LiteralPath $paths.UserTypes)) { return 'Windows default' }
    $views = @(Get-ChildItem -LiteralPath $paths.UserTypes -Recurse -ErrorAction Stop | Where-Object { (Split-Path $_.PSParentPath -Leaf) -eq 'TopViews' })
    if (-not $views.Count) { return 'Custom folder views' }
    foreach ($view in $views) {
        $values = Get-ItemProperty -LiteralPath $view.PSPath -ErrorAction Stop
        if ($values.LogicalViewMode -ne 1 -or $values.Mode -ne 4) { return 'Custom folder views' }
    }
    return 'Details for every folder'
}

function Set-FolderViewState([string]$DesiredState) {
    $paths = Get-FolderViewPaths
    if (Test-Path -LiteralPath $paths.UserTypes) { Remove-Item -LiteralPath $paths.UserTypes -Recurse -Force -ErrorAction Stop }
    if ($DesiredState -eq 'Details for every folder') {
        Copy-Item -LiteralPath $paths.MachineTypes -Destination (Split-Path $paths.UserTypes) -Recurse -Force -ErrorAction Stop
        foreach ($view in @(Get-ChildItem -LiteralPath $paths.UserTypes -Recurse -ErrorAction Stop | Where-Object { (Split-Path $_.PSParentPath -Leaf) -eq 'TopViews' })) {
            # LogicalViewMode 1 and Mode 4 are both Details.
            Set-ItemProperty -LiteralPath $view.PSPath -Name LogicalViewMode -Value 1 -Type DWord -ErrorAction Stop
            Set-ItemProperty -LiteralPath $view.PSPath -Name Mode -Value 4 -Type DWord -ErrorAction Stop
        }
    }
    foreach ($bag in $paths.Bags) {
        if (Test-Path -LiteralPath $bag) { Remove-Item -LiteralPath $bag -Recurse -Force -ErrorAction Stop }
    }
    Write-Log 'DEBUG' "Folder view templates set to '$DesiredState' and saved folder views cleared for this account."
    if ((Get-FolderViewState) -ne $DesiredState) { throw 'Folder view verification failed.' }
}

# The Microsoft 365 Copilot app (once the Office hub) is a Store app that
# Windows pins to the taskbar for new accounts. A Store app pin is not a .lnk
# file, and Windows 11 gives scripts no way to unpin one, so removing the app
# for this account is the only thing that takes the pin away.
function Get-CurrentUserM365CopilotPackages {
    try { return @(Get-AppxPackage -Name 'Microsoft.MicrosoftOfficeHub' -ErrorAction Stop) }
    catch { throw "Could not inspect the Microsoft 365 Copilot app for the current Windows account. $($_.Exception.Message)" }
}

function Get-M365CopilotPackageState {
    if (@(Get-CurrentUserM365CopilotPackages).Count) { return 'Installed for this account' }
    return 'Removed'
}

function Remove-M365CopilotPackages {
    foreach ($package in @(Get-CurrentUserM365CopilotPackages)) {
        Write-Log 'DEBUG' "Removing Microsoft 365 Copilot package $($package.PackageFullName)"
        Remove-AppxPackage -Package $package.PackageFullName -ErrorAction Stop
    }
    if (@(Get-CurrentUserM365CopilotPackages).Count) {
        throw 'The Microsoft 365 Copilot app is still installed for this account. Your organisation may manage it.'
    }
    Write-Log 'DEBUG' 'Verified that the Microsoft 365 Copilot app is removed for the current account.'
}

function Test-CopilotTaskbarPinned {
    $pinFolder = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    if (-not (Test-Path -LiteralPath $pinFolder -PathType Container)) { return $false }
    return [bool](Get-ChildItem -LiteralPath $pinFolder -Filter '*.lnk' -ErrorAction Stop | Where-Object Name -match 'Copilot' | Select-Object -First 1)
}

function Unpin-CopilotFromTaskbar {
    $pinFolder = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    if (Test-Path -LiteralPath $pinFolder) {
        Get-ChildItem -LiteralPath $pinFolder -Filter '*.lnk' -ErrorAction SilentlyContinue |
            Where-Object Name -match 'Copilot' |
            Remove-Item -Force -ErrorAction Stop
    }
    if (Test-CopilotTaskbarPinned) { throw 'Windows still reports that a Copilot app is pinned to the taskbar.' }
    Write-Log 'DEBUG' 'Verified that no Copilot shortcut remains in the standard taskbar pin folder.'
}

# Microsoft honours diagnostic data off (0) only on Enterprise, Education and
# Server editions, and treats it as required (1) on every other edition. So
# Dingo writes 0 where Windows obeys it, and 1 elsewhere, so the card reads
# back what Windows really does. ServerRdsh is Enterprise multi-session, the
# edition of many managed VDI images. Pro Education is a Pro edition.
function Get-LowestDiagnosticDataLevel {
    try { $edition = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID -ErrorAction Stop).EditionID }
    catch { return 1 }
    if ($edition -match '^(Enterprise|Education|IoTEnterprise|Server)') { return 0 }
    return 1
}

# A service card names each service with the startup type it wants for each
# choice. The Service Control Manager is told through Set-Service rather than
# by writing the Start value, because a registry write waits for a restart.
function New-ServiceEntry([string]$Name, [string]$Preferred, [string]$Alternate) {
    [PSCustomObject]@{ Scope='Machine'; Name=$Name; Preferred=$Preferred; Alternate=$Alternate }
}

function Get-ServiceStartType([string]$Name) {
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $service) { return $null }
    return [string]$service.StartType
}

function Get-ServiceKindState($Setting) {
    $readings = @(foreach ($entry in @($Setting.Entries)) {
        [PSCustomObject]@{ Entry=$entry; StartType=(Get-ServiceStartType $entry.Name) }
    })
    # Newer services are missing from older builds of Windows. The card still
    # works for the services this computer has, and says which it skips.
    $missing = @($readings | Where-Object { -not $_.StartType } | ForEach-Object { $_.Entry.Name })
    $present = @($readings | Where-Object { $_.StartType })
    if (-not $present.Count) { return New-StateResult 'Unavailable' 'Service not on this computer' "Windows has no service named $($missing -join ', ')." }
    $details = if ($missing.Count) { "This version of Windows has no $($missing -join ', ') service, so Dingo skips it." } else { '' }
    if (-not @($present | Where-Object { $_.StartType -ne $_.Entry.Preferred }).Count) { return New-StateResultForSetting $Setting $Setting.PreferredState $details }
    if (-not @($present | Where-Object { $_.StartType -ne $_.Entry.Alternate }).Count) { return New-StateResultForSetting $Setting $Setting.AlternateState $details }
    New-StateResult 'Partial' (($present | ForEach-Object { "$($_.Entry.Name): $($_.StartType)" }) -join ', ') $details
}

function Set-ServiceKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    if (-not (Test-IsAdministrator)) { throw 'Changing a Windows service requires elevation.' }
    foreach ($entry in @($Setting.Entries)) {
        $wanted = if ($DesiredState -eq $Setting.PreferredState) { $entry.Preferred } else { $entry.Alternate }
        $service = Get-Service -Name $entry.Name -ErrorAction SilentlyContinue
        if (-not $service) {
            Write-Log 'INFO' "Skipped the $($entry.Name) service, which this version of Windows does not have."
            continue
        }
        $before = [string]$service.StartType
        Set-Service -Name $entry.Name -StartupType $wanted -ErrorAction Stop
        # The startup type is the setting. A service that will not stop or start
        # now still takes the new type at the next restart, so that is a warning.
        try {
            if ($wanted -eq 'Disabled' -and $service.Status -ne 'Stopped') { Stop-Service -Name $entry.Name -Force -ErrorAction Stop }
            elseif ($wanted -eq 'Automatic' -and $service.Status -eq 'Stopped') { Start-Service -Name $entry.Name -ErrorAction Stop }
        } catch {
            Write-Log 'WARN' "The $($entry.Name) service is now $wanted, but Windows did not $(if ($wanted -eq 'Disabled') { 'stop' } else { 'start' }) it. The change takes effect at the next restart. $($_.Exception.Message)"
        }
        $after = Get-ServiceStartType $entry.Name
        if ($after -ne $wanted) { throw "The $($entry.Name) service still starts as $after, not $wanted." }
        Write-Log 'INFO' "Verified service $($entry.Name) startup type: $before => $after"
    }
}

# Defender's own names for its sample submission values, from the
# Set-MpPreference reference. The card offers only the first two.
function Get-DefenderSampleChoices {
    $choices = [ordered]@{}
    $choices['Never send'] = 2
    $choices['Send safe samples'] = 1
    $choices['Always prompt'] = 0
    $choices['Send all samples'] = 3
    return $choices
}

function Get-DefenderSampleLabel([int]$Value) {
    $choices = Get-DefenderSampleChoices
    foreach ($label in @($choices.Keys)) { if ($choices[$label] -eq $Value) { return $label } }
    return "Unknown value $Value"
}

function Get-DefenderSamplePolicyValue {
    try {
        $value = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Spynet' -Name SubmitSamplesConsent -ErrorAction Stop).SubmitSamplesConsent
        return [int]$value
    } catch { return $null }
}

function Get-DefenderSampleConsent {
    try { return [int](Get-MpPreference -ErrorAction Stop).SubmitSamplesConsent }
    catch { throw "Microsoft Defender Antivirus did not answer. Another antivirus product may have replaced it. $($_.Exception.Message)" }
}

function Get-DefenderSampleKindState($Setting) {
    try { $value = Get-DefenderSampleConsent }
    catch { return New-StateResult 'Unavailable' 'Microsoft Defender is not available' $_.Exception.Message }
    $details = ''
    $policy = Get-DefenderSamplePolicyValue
    if ($null -ne $policy) { $details = "A policy sets this to $(Get-DefenderSampleLabel $policy). A policy wins over a change Dingo makes." }
    New-StateResultForSetting $Setting (Get-DefenderSampleLabel $value) $details
}

function Set-DefenderSampleKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    if (-not (Test-IsAdministrator)) { throw 'Changing Microsoft Defender requires elevation.' }
    $choices = Get-DefenderSampleChoices
    if (-not $choices.Contains($DesiredState)) { throw "Defender has no sample submission choice named '$DesiredState'." }
    $wanted = [int]$choices[$DesiredState]
    $before = Get-DefenderSampleConsent
    Set-MpPreference -SubmitSamplesConsent $wanted -ErrorAction Stop
    # Microsoft says a blocked change can look as if it worked, so the value is
    # read back from Defender rather than trusted.
    $after = Get-DefenderSampleConsent
    if ($after -ne $wanted) {
        throw "Defender still reports '$(Get-DefenderSampleLabel $after)'. A policy or Tamper Protection may have blocked the change."
    }
    Write-Log 'INFO' "Verified Defender sample submission: $(Get-DefenderSampleLabel $before) => $(Get-DefenderSampleLabel $after)"
}

function Get-RegistrySettingState($Setting) {
    # Each offered choice is tried in turn, so a card with a list of choices
    # reports the one that is actually in place rather than only a pair.
    foreach ($state in @($Setting.StateOptions)) {
        $mismatched = @($Setting.Entries | Where-Object { -not (Test-EntryInState $_ $state $Setting) }).Count
        if ($mismatched -eq 0) { return New-StateResultForSetting $Setting $state }
    }
    if ($Setting.Id -eq 'date-time-format') {
        $shortDate = (Get-EntryValue ($Setting.Entries | Where-Object Name -eq 'sShortDate')).Value
        $shortTime = (Get-EntryValue ($Setting.Entries | Where-Object Name -eq 'sShortTime')).Value
        return New-StateResult 'Partial' "Custom: $shortDate, $shortTime"
    }
    return New-StateResult 'Partial' 'Custom or partly configured'
}

function Get-IsoTimeSetting {
    return $script:Settings | Where-Object Id -eq 'date-time-format' | Select-Object -First 1
}

function Get-ConfiguredDateTimeFormatState {
    # The date/time choice that is in place right now, or an empty string when
    # the formats are something Dingo does not offer.
    $setting = Get-IsoTimeSetting
    if (-not $setting) { return '' }
    foreach ($state in @($setting.StateOptions)) {
        if (@($setting.Entries | Where-Object { -not (Test-EntryValue $_ (Get-EntryWantedValue $_ $state $setting)) }).Count -eq 0) { return [string]$state }
    }
    return ''
}

function Get-LogonSessionSid {
    # S-1-5-5-X-Y names one sign-in. It stays the same when Explorer restarts
    # and changes after a sign-out and sign-in.
    # WindowsIdentity.Groups leaves the logon SID out on .NET Framework, and
    # whoami does not.
    try {
        $sid = [string](& (Join-Path $env:SystemRoot 'System32\whoami.exe') /logonid 2>$null | Select-Object -First 1)
        if ($sid.Trim() -match '^S-1-5-5-\d+-\d+$') { return $sid.Trim() }
    } catch { }
    return ''
}

function Register-InternationalSettingsFinalizer([string]$FormatState = '') {
    $setting = Get-IsoTimeSetting
    # The finalizer runs in a new process after sign-in, so the chosen format is
    # carried on its command line rather than assumed to be the preferred one.
    $state = if ($FormatState) { $FormatState } elseif ($setting) { [string]$setting.PreferredState } else { '' }
    if ($setting -and $state -notin @($setting.StateOptions)) { throw "'$state' is not a date and time format Dingo offers." }
    $runOncePath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
    if (-not (Test-Path -LiteralPath $runOncePath)) { New-Item -Path $runOncePath -Force | Out-Null }
    # Explorer also runs RunOnce when Dingo restarts it, which is before the
    # sign-in this is for. The logon session lets the finalizer tell the two apart.
    $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -FinalizeInternationalSettings -FinalizeFormatState "{1}" -FinalizeLogonSession "{2}" -WorkerLogPath "{3}"' -f $PSCommandPath,$state,(Get-LogonSessionSid),$script:LogFile
    $command = '"{0}" {1}' -f (Join-Path $PSHOME 'powershell.exe'),$arguments
    New-ItemProperty -LiteralPath $runOncePath -Name 'DingoFinalizeInternationalSettings' -Value $command -PropertyType String -Force | Out-Null
    Write-Log 'INFO' "Registered a one-time sign-in finalizer so Windows language initialization cannot replace the '$state' date and time formats."
}

function Send-InternationalSettingChange {
    if (-not ('Dingo.NativeMethods' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
namespace Dingo {
    public static class NativeMethods {
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, string lParam, uint flags, uint timeout, out IntPtr result);
    }
}
'@
    }
    $result = [IntPtr]::Zero
    [void][Dingo.NativeMethods]::SendMessageTimeout([IntPtr]0xffff,0x001A,[IntPtr]::Zero,'intl',2,5000,[ref]$result)
}

function Expand-InstalledLanguageResult($Result) {
    # Get-InstalledLanguage hands back one list object rather than one object
    # per language, and the pipeline does not unroll it. Flatten it here, or a
    # later property read silently answers for every language at once.
    # foreach walks the list directly: @() around a generic list throws
    # 'Argument types do not match' on Windows PowerShell 5.1.
    $entries = New-Object System.Collections.ArrayList
    if ($null -eq $Result) { return $entries.ToArray() }
    foreach ($item in $Result) {
        if ($null -eq $item) { continue }
        if ($item -isnot [string] -and $item -is [System.Collections.IEnumerable]) {
            foreach ($inner in $item) { if ($null -ne $inner) { [void]$entries.Add($inner) } }
        } else {
            [void]$entries.Add($item)
        }
    }
    return $entries.ToArray()
}

function Get-PendingSystemLocaleId {
    # Set-WinSystemLocale records the request here and Windows adopts it only
    # at the next restart, so this is what a just-written system locale looks
    # like while the running one is still the old one.
    try {
        return ([string](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name Default -ErrorAction Stop).Default).Trim()
    } catch {
        Write-Log 'WARN' "Could not read the pending system locale: $($_.Exception.Message)"
        return ''
    }
}

function Test-SystemLocaleAccepted([string]$Tag) {
    # Accepted means either Windows is already running it, or Windows has
    # written it down for the next restart. Demanding the running locale would
    # fail every first-time change, because none of them apply before a restart.
    if ((Get-WinSystemLocale).Name -eq $Tag) { return $true }
    $wanted = try { '{0:X4}' -f ([System.Globalization.CultureInfo]::GetCultureInfo($Tag).LCID) } catch { '' }
    if (-not $wanted) { return $false }
    $pending = ([string](Get-PendingSystemLocaleId)).Trim()
    return [bool]($pending -and $pending.ToUpperInvariant() -eq $wanted)
}

function Get-DisplayLanguagePackSource([string]$Language) {
    # Asked for a variant it does not localise, Windows answers with the parent
    # language that actually carries the resources: a request for en-NZ comes
    # back with en-GB beside it. So the answer is the language id that owns a
    # real pack, not the one that was asked for. An entry with no id, no pack,
    # or a pack of 'None' is no answer, and an empty string means not installed.
    $entries = @(Expand-InstalledLanguageResult (Get-InstalledLanguage -Language $Language -ErrorAction Stop))
    foreach ($entry in $entries) {
        $id = [string](Get-JsonField $entry 'LanguageId' '')
        $packs = [string](Get-JsonField $entry 'LanguagePacks' '')
        if ($id -and $packs -and $packs -ne 'None') { return $id }
    }
    return ''
}

function Test-DisplayLanguagePackInstalled([string]$Language) {
    return [bool](Get-DisplayLanguagePackSource $Language)
}

function Test-WorkerCancelled {
    # The elevated worker cannot be killed by the window that started it, so
    # stopping is cooperative: the window drops a file and the worker notices
    # it between steps and while waiting on a long download.
    $target = Get-Variable -Name WorkerCancelPath -Scope Script -ErrorAction SilentlyContinue
    if (-not $target -or -not $target.Value) { return $false }
    try { return [bool](Test-Path -LiteralPath $target.Value -PathType Leaf) } catch { return $false }
}

function Get-ServicingActivity {
    # Install-Language reports no progress of its own, so liveness is read from
    # what Windows servicing touches while it works: its two logs, the Windows
    # Update download folder, and the servicing processes. Any change in this
    # fingerprint means something is still happening. An empty string means
    # nothing could be read, and the caller must not call that a stall.
    $parts = New-Object System.Collections.ArrayList
    $root = if ($env:SystemRoot) { $env:SystemRoot } else { 'C:\Windows' }
    foreach ($name in @('Logs\DISM\dism.log','Logs\CBS\CBS.log')) {
        try {
            $item = Get-Item -LiteralPath (Join-Path $root $name) -Force -ErrorAction Stop
            [void]$parts.Add("$name=$($item.Length)@$($item.LastWriteTimeUtc.Ticks)")
        } catch { }
    }
    try {
        # Only the immediate children, which is a few dozen entries and a few
        # milliseconds. A recursive scan here would cost more than it is worth.
        $children = @(Get-ChildItem -LiteralPath (Join-Path $root 'SoftwareDistribution\Download') -Force -ErrorAction Stop)
        $newest = @($children | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
        $stamp = if ($newest.Count) { $newest[0].LastWriteTimeUtc.Ticks } else { 0 }
        [void]$parts.Add("download=$($children.Count)@$stamp")
    } catch { }
    foreach ($name in @('TiWorker','TrustedInstaller')) {
        try {
            foreach ($process in @(Get-Process -Name $name -ErrorAction Stop)) {
                $cpu = try { [math]::Round([double]$process.CPU, 1) } catch { 0 }
                [void]$parts.Add("$name=$($process.Id)@$cpu")
            }
        } catch { }
    }
    return ($parts -join ';')
}

function Get-JobProgressReport($Job) {
    # A background job keeps every progress record the command wrote, so the
    # newest one is what the installer is doing right now. Signal changes
    # whenever anything at all moves, which is how a stall is detected.
    $percent = -1
    $status = ''
    $count = 0
    try {
        $records = @($Job.ChildJobs[0].Progress)
        $count = $records.Count
        if ($count) {
            $last = $records[$count - 1]
            $percent = [int]$last.PercentComplete
            $status = [string]$last.StatusDescription
        }
    } catch {
        # A job that has not started yet has no progress stream to read.
    }
    [PSCustomObject]@{ Percent=$percent; Status=$status; Count=$count; Signal="$count|$percent|$status" }
}

function Install-DisplayLanguagePack([string]$Language, [int]$TimeoutSeconds = 900, [int]$StallSeconds = 300) {
    Write-Log 'INFO' "Installing the supported $Language Windows display-language pack. Timeout is $TimeoutSeconds seconds; a stall of $StallSeconds seconds ends it sooner."
    Write-WorkerProgress 'Downloading' "Asking Windows Update for the $Language language pack"
    # Dingo needs only the UI resources. Avoid hot-adding handwriting, OCR,
    # speech, and other text services while this WPF process is running.
    $job = Get-PrestartedPackJob $Language
    if ($job) {
        Write-Log 'INFO' "Taking over the $Language display-language download that was already running in the background."
    } else {
        $job = Install-Language -Language $Language -ExcludeFeatures -AsJob -ErrorAction Stop
    }
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextHeartbeat = 30
        $completed = $null
        $lastSignal = ''
        $lastChange = [TimeSpan]::Zero
        $seenProgress = $false
        $report = $null
        while (-not $completed -and $timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
            $completed = Wait-Job -Job $job -Timeout 5
            if (-not $completed -and (Test-WorkerCancelled)) {
                Stop-PackJob $job $Language
                throw "Stopped at your request while Windows was installing the $Language display pack. Windows may finish the download on its own in the background."
            }
            $report = Get-JobProgressReport $job
            $activity = Get-ServicingActivity
            # Either signal moving counts as work. The cmdlet publishes no
            # progress records of its own, so most of the time it is the second.
            $signal = "$($report.Signal)|$activity"
            if ($signal -ne $lastSignal) {
                $lastSignal = $signal
                $lastChange = $timer.Elapsed
            }
            if ($report.Count -or $activity) { $seenProgress = $true }
            $stalled = $timer.Elapsed - $lastChange
            if (-not $completed -and $timer.Elapsed.TotalSeconds -ge $nextHeartbeat) {
                $where = if ($report.Count) { "$($report.Percent)% - $($report.Status)" } elseif ($activity) { "no percentage reported; Windows servicing last moved $([int]$stalled.TotalSeconds)s ago" } else { 'nothing readable about what Windows is doing' }
                Write-Log 'INFO' "Still installing $Language display-language pack ($([math]::Floor($timer.Elapsed.TotalMinutes))m $($timer.Elapsed.Seconds)s elapsed; $where; job state $($job.State))."
                $nextHeartbeat += 30
            }
            # Published every tick, not only on the heartbeat, so the window shows
            # a figure that is visibly still moving.
            $remaining = [math]::Max(0, [int]($TimeoutSeconds - $timer.Elapsed.TotalSeconds))
            $detail = if ($report.Count) {
                "Windows reports $($report.Percent)% done on the $Language language pack$(if ($report.Status) { " - $($report.Status)" })"
            } elseif ($activity) {
                # Windows gives no percentage for this, so say plainly that it is
                # working rather than invent a figure.
                "Windows is downloading and installing the $Language language pack. It gives no percentage for this, so Dingo watches Windows Update instead"
            } else {
                "Waiting for Windows Update to start on the $Language language pack"
            }
            # Say it has stopped moving well before giving up, so the person sees
            # it coming rather than being surprised by a sudden failure.
            $quietWarning = if ($StallSeconds -gt 0) { [math]::Min(60, [math]::Max(3, $StallSeconds / 3)) } else { 60 }
            if ($stalled.TotalSeconds -ge $quietWarning) {
                $detail += ". Nothing has moved for $([math]::Floor($stalled.TotalMinutes))m $($stalled.Seconds)s"
            } elseif (-not $report.Count -and $activity) {
                $detail += ". Last sign of activity $([int]$stalled.TotalSeconds)s ago"
            }
            Write-WorkerProgress 'Downloading' "$detail. Dingo waits $([math]::Floor($remaining / 60))m $($remaining % 60)s more at most"
            # Sitting out a full timeout while nothing moves helps nobody, so a
            # stall ends the step early and the rest of the plan carries on.
            if (-not $completed -and $seenProgress -and $StallSeconds -gt 0 -and $stalled.TotalSeconds -ge $StallSeconds) {
                Stop-PackJob $job $Language
                $stuckAt = if ($report.Count) { "It sat at $($report.Percent)%" } else { 'Neither Windows Update nor the servicing logs changed' }
                throw "Windows Update stopped making progress on the $Language display pack. $stuckAt for $([math]::Floor($stalled.TotalMinutes))m $($stalled.Seconds)s, so Dingo gave up rather than wait out the full $([math]::Round($TimeoutSeconds / 60))-minute limit. Check Windows Update connectivity and try again."
            }
        }
        if (-not $completed) {
            Stop-PackJob $job $Language
            $where = if ($report -and $report.Count) { " It reached $($report.Percent)%." } else { ' Windows reports no percentage for a language pack, so Dingo cannot say how far it got.' }
            throw "Windows did not finish installing the $Language display pack within $([math]::Round($TimeoutSeconds / 60)) minutes.$where Check Windows Update connectivity and try again."
        }
        Receive-Job -Job $job -ErrorAction Stop | Out-Null
        if ($job.State -ne 'Completed') {
            $reason = if ($job.ChildJobs[0].JobStateInfo.Reason) { $job.ChildJobs[0].JobStateInfo.Reason.Message } else { "job state $($job.State)" }
            throw "Windows failed to install the $Language display pack: $reason"
        }
    } finally {
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Get-AvailableDisplayLanguagePacks {
    # Windows names every display pack Language.UI.Client~~~<tag>~<version>.
    # Reading the list needs elevation, so a read that fails returns nothing
    # and the caller falls back to simply trying each pack in turn.
    try {
        return @(Get-WindowsCapability -Online -Name 'Language.UI.Client*' -ErrorAction Stop |
            ForEach-Object { [regex]::Match([string]$_.Name,'^Language\.UI\.Client~~~([^~]+)~').Groups[1].Value } |
            Where-Object { $_ } | Select-Object -Unique)
    } catch {
        Write-Log 'WARN' "Could not list the Windows display-language packs, so each candidate pack is tried in turn: $($_.Exception.Message)"
        return @()
    }
}

function Select-DisplayLanguagePackToInstall([string[]]$Candidates) {
    # The pack Windows would actually be asked for, or an empty string when
    # nothing needs downloading or nothing can be downloaded.
    foreach ($candidate in $Candidates) {
        if (Get-DisplayLanguagePackSource $candidate) { return '' }
    }
    $available = @(Get-AvailableDisplayLanguagePacks)
    $tryList = @(if ($available.Count) { $Candidates | Where-Object { $available -contains $_ } } else { $Candidates })
    if (-not $tryList.Count) { return '' }
    return [string]$tryList[0]
}

function Start-DisplayLanguagePackPrefetch([string[]]$Candidates) {
    # A language pack is minutes of downloading while every other setting is
    # milliseconds of registry work. Starting it here lets the rest of the plan
    # run while Windows fetches it, instead of queueing behind it.
    if (-not (Get-Variable -Name PackJobs -Scope Script -ErrorAction SilentlyContinue)) { $script:PackJobs = @{} }
    # The window may have started this already. The install step waits for it.
    if (Test-EarlyLanguagePackRunning) {
        Write-Log 'INFO' 'The display pack Dingo started when the card was selected is still installing, so no second download was started.'
        return ''
    }
    # Holding the lock for the rest of the plan stops an early install whose
    # approval came in after Apply from starting a second download.
    Enter-PlanPackLock
    $pack = try { Select-DisplayLanguagePackToInstall $Candidates } catch { '' }
    if (-not $pack -or $script:PackJobs.ContainsKey($pack)) { return '' }
    try {
        $script:PackJobs[$pack] = Install-Language -Language $pack -ExcludeFeatures -AsJob -ErrorAction Stop
        Write-Log 'INFO' "Started the $pack display-language download in the background so the rest of the plan need not wait for it."
        return $pack
    } catch {
        Write-Log 'WARN' "Could not start the $pack display-language download early: $($_.Exception.Message)"
        return ''
    }
}

function Get-PrestartedPackJob([string]$Language) {
    # Handed over once: whoever takes it owns waiting on it and cleaning it up.
    if (-not (Get-Variable -Name PackJobs -Scope Script -ErrorAction SilentlyContinue)) { return $null }
    if (-not $script:PackJobs.ContainsKey($Language)) { return $null }
    $job = $script:PackJobs[$Language]
    [void]$script:PackJobs.Remove($Language)
    return $job
}

function Enter-PlanPackLock {
    # Taken once per plan, on the worker's only thread, and kept until the plan
    # ends. The lock is re-entrant, so the worker never waits on itself.
    if (Get-Variable -Name PlanPackLock -Scope Script -ValueOnly -ErrorAction SilentlyContinue) { return }
    try {
        $createdNew = $false
        $lock = New-Object Threading.Mutex($false, (Get-EarlyPackLockName), [ref]$createdNew)
        $owned = $false
        try { $owned = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if ($owned) { $script:PlanPackLock = $lock } else { $lock.Dispose() }
    } catch {
        Write-Log 'WARN' "Could not take the display-pack lock: $($_.Exception.Message)"
    }
}

function Exit-PlanPackLock {
    $lock = Get-Variable -Name PlanPackLock -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if (-not $lock) { return }
    try { $lock.ReleaseMutex() } catch { }
    $lock.Dispose()
    $script:PlanPackLock = $null
}

function Stop-PrestartedPackJobs {
    Exit-PlanPackLock
    if (-not (Get-Variable -Name PackJobs -Scope Script -ErrorAction SilentlyContinue)) { return }
    foreach ($key in @($script:PackJobs.Keys)) {
        try {
            Stop-PackJob $script:PackJobs[$key] $key
            Remove-Job -Job $script:PackJobs[$key] -Force -ErrorAction SilentlyContinue
            Write-Log 'WARN' "Dropped the unused $key display-language download."
        } catch { }
    }
    $script:PackJobs = @{}
}

function Install-RequiredDisplayLanguagePack([string[]]$Candidates) {
    # Returns the language whose display pack ends up carrying the interface. A
    # choice may name more than one candidate, because Windows localises some
    # English variants only through a parent pack. Nothing already present is
    # downloaded again.
    if (-not @($Candidates).Count) { throw 'No display-language pack was named for this choice.' }
    [void](Wait-EarlyLanguagePack)
    Write-WorkerProgress 'Working' 'Checking which Windows language packs are already installed'
    foreach ($candidate in $Candidates) {
        $source = Get-DisplayLanguagePackSource $candidate
        if ($source) {
            $how = if ($source -eq $candidate) { "The $candidate Windows display pack is already installed" } else { "Windows already serves $candidate from the installed $source display pack" }
            Write-Log 'INFO' "$how; nothing to download."
            return $source
        }
    }
    Write-WorkerProgress 'Working' 'Asking Windows which language packs it can supply'
    $available = @(Get-AvailableDisplayLanguagePacks)
    # The array subexpression wraps the whole choice: an empty result inside an
    # if branch is an empty pipeline, and the if would otherwise yield $null.
    $tryList = @(if ($available.Count) { $Candidates | Where-Object { $available -contains $_ } } else { $Candidates })
    if (-not $tryList.Count) {
        throw "Windows offers no display pack for $($Candidates -join ' or '). Check Windows Update connectivity, or choose another display language."
    }
    $failures = New-Object System.Collections.ArrayList
    foreach ($candidate in $tryList) {
        try {
            Install-DisplayLanguagePack $candidate
            $source = Get-DisplayLanguagePackSource $candidate
            if ($source) {
                Write-Log 'INFO' "Installed the $candidate Windows display pack and verified that $source now carries it."
                return $source
            }
            [void]$failures.Add("$candidate reported success but Windows does not list its pack")
        } catch {
            [void]$failures.Add("$candidate : $($_.Exception.Message)")
        }
        # Windows installs one language pack at a time. A pack it is still
        # working on would only make the next one wait in line and look stuck.
        if ((Get-RunScopedFlag 'PackStillRunning')) {
            throw "Windows is still installing the $candidate display pack in the background, so Dingo did not start another one. $($failures -join '; ') Wait for it to finish, then sign out and back in, or run Dingo again."
        }
        Write-Log 'WARN' "The $candidate Windows display pack did not install; trying the next pack for this language."
    }
    throw "No Windows display pack could be installed for this language: $($failures -join '; ')."
}

function Stop-PackJob($Job, [string]$Language) {
    # Install-Language returns a job that cannot always be stopped. Stop-Job
    # then throws "The method or operation is not implemented", which is a
    # terminating error, so SilentlyContinue does not hold it back. Left
    # alone it replaced the real reason (a timeout or a stall) in the result.
    try {
        Stop-Job -Job $Job -ErrorAction Stop
    } catch {
        Set-RunScopedFlag 'PackStillRunning' $true
        Write-Log 'WARN' "Windows would not stop the $Language display-pack install, so it carries on in the background: $($_.Exception.Message)"
    }
}

function Get-EarlyPackCandidates($Item) {
    $choice = try { Get-LocaleChoice (Get-LanguageChoiceTable) ([string]$Item.DesiredState) } catch { $null }
    if (-not $choice) { return '' }
    return (@($choice.Packs) -join ',')
}

function Get-EarlyPackState($Item) {
    # What the early install is doing for this card's choice, or an empty string
    # when there is none for it.
    $early = Get-Variable -Name EarlyPack -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if (-not $early -or $early.Packs -ne (Get-EarlyPackCandidates $Item)) { return '' }
    return [string]$early.State
}

function Write-EarlyPackStatus([string]$Path, [string]$State, [string]$Pack, [string]$Message) {
    # The window reads this to tell the card what the early install is doing.
    if (-not $Path) { return }
    try {
        Write-Utf8FileAtomically $Path (ConvertTo-Json -InputObject ([PSCustomObject]@{ State=$State; Pack=$Pack; Message=$Message; Updated=(Get-Date).ToString('o') }))
    } catch {
        Write-Log 'WARN' "Could not write the early display-pack status: $($_.Exception.Message)"
    }
}

function Get-EarlyPackLockName {
    # Held by the early display-pack process for as long as it runs. Global, so
    # the administrator worker sees it whichever account each one runs as.
    return 'Global\Dingo_EarlyLanguagePack'
}

function Test-EarlyLanguagePackRunning {
    # True only while another process holds the lock. The lock is re-entrant,
    # so the early process itself, which holds it, gets a false here.
    $mutex = $null
    if (-not [Threading.Mutex]::TryOpenExisting((Get-EarlyPackLockName), [ref]$mutex)) { return $false }
    try {
        $acquired = $false
        try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
        if ($acquired) { $mutex.ReleaseMutex(); return $false }
        return $true
    } catch {
        Write-Log 'WARN' "Could not check for an early display-pack install: $($_.Exception.Message)"
        return $false
    } finally { $mutex.Dispose() }
}

function Wait-EarlyLanguagePack([int]$TimeoutSeconds = 900) {
    # Windows installs one language pack at a time. Starting a second one while
    # the early one runs would only queue behind it, so the worker waits for it
    # instead. True when there was one to wait for.
    if (-not (Test-EarlyLanguagePackRunning)) { return $false }
    $mutex = $null
    if (-not [Threading.Mutex]::TryOpenExisting((Get-EarlyPackLockName), [ref]$mutex)) { return $false }
    Write-Log 'INFO' 'Windows is still installing the display pack that Dingo started when the card was selected. Waiting for it rather than starting another.'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($true) {
            $acquired = $false
            try { $acquired = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $acquired = $true }
            if ($acquired) {
                $mutex.ReleaseMutex()
                Write-Log 'INFO' "The early display-pack install finished after Dingo waited $([int]$timer.Elapsed.TotalSeconds) seconds for it."
                return $true
            }
            if (Test-WorkerCancelled) {
                Set-RunScopedFlag 'PackStillRunning' $true
                throw 'Stopped at your request while Windows was installing the display pack that Dingo started earlier. Windows carries on with it in the background.'
            }
            if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                Set-RunScopedFlag 'PackStillRunning' $true
                throw "Windows did not finish the display pack that Dingo started earlier within $([math]::Round($TimeoutSeconds / 60)) minutes. It carries on in the background. Sign out and back in once it is done, or run Dingo again."
            }
            $remaining = [math]::Max(0, [int]($TimeoutSeconds - $timer.Elapsed.TotalSeconds))
            Write-WorkerProgress 'Downloading' "Windows is still installing the display pack that Dingo started when you selected this card. Waited $([math]::Floor($timer.Elapsed.TotalMinutes))m $($timer.Elapsed.Seconds)s so far; Dingo waits $([math]::Floor($remaining / 60))m $($remaining % 60)s more at most"
        }
    } finally { $mutex.Dispose() }
}

function Get-RegistryKindState($Setting) {
    $state = Get-RegistrySettingState $Setting
    if ($Setting.Id -eq 'windows-copilot' -and $state.Status -eq 'Preferred' -and (Test-CopilotTaskbarPinned)) {
        return New-StateResult 'Partial' "$($state.DisplayText); Copilot app pinned to taskbar"
    }
    if ($state.Status -in @('Preferred','Alternate') -and $state.DisplayText -notlike 'Configured*') {
        # Only say "Configured" when a policy value is really there. With no policy values, the card shows the Windows default.
        $policyEntries = @($Setting.Entries | Where-Object { $_.Path -match '(^SOFTWARE\\Policies\\|PolicyManager\\)' })
        if (@($policyEntries | Where-Object { (Get-EntryValue $_).Exists }).Count) {
            $state.DisplayText = "Configured: $($state.DisplayText)"
        }
    }
    return $state
}

function Get-TimeZoneKindState($Setting) { New-StateResultForSetting $Setting (Get-TimeZone).Id }

function Get-RegionKindState($Setting) {
    $locale = try { (Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\International' -Name LocaleName).LocaleName } catch { (Get-Culture).Name }
    $geo = try { [int](Get-WinHomeLocation).GeoId } catch { -1 }
    $display = "$locale (GeoId $geo)"
    $table = Get-RegionChoiceTable
    foreach ($label in @($table.Keys)) {
        $choice = $table[$label]
        if ($locale -eq $choice.Culture -and $geo -eq [int]$choice.GeoId) { $display = $label; break }
    }
    New-StateResultForSetting $Setting $display
}

function Test-LanguageChoiceInPlace($Choice, $Tags, [string]$SystemPreferred, [string]$SystemLocale, [string]$Override, [string]$UiLanguage) {
    # A choice is in place only when the pack is present, the user list leads
    # with it, the system locale matches, and the interface already shows it or
    # is committed to show it after the next sign-in.
    $accepted = @(@(@($Choice.Tag) + @($Choice.Packs)) | Select-Object -Unique)
    $displayPack = $UiLanguage -in $accepted
    if (-not $displayPack) {
        foreach ($pack in @($Choice.Packs)) {
            try { if (Test-DisplayLanguagePackInstalled $pack) { $displayPack = $true; break } }
            catch { Write-Log 'WARN' "Could not query the $pack display pack while reading language state: $($_.Exception.Message)" }
        }
    }
    $userReady = @($Tags).Count -gt 0 -and @($Tags)[0] -eq $Choice.Tag
    $committedUi = -not $Override -and $SystemPreferred -in $accepted -and $UiLanguage -in $accepted
    $displayReady = $displayPack -and (($Override -eq $Choice.Tag) -or ($UiLanguage -eq $Choice.Tag) -or $committedUi)
    [PSCustomObject]@{
        DisplayPack=$displayPack; UserReady=$userReady; DisplayReady=$displayReady
        InPlace=($SystemLocale -eq $Choice.Tag -and $userReady -and $displayReady)
    }
}

function Get-LanguageKindState($Setting) {
    $tags = @((Get-WinUserLanguageList).LanguageTag)
    $systemPreferred = try { [string](Get-SystemPreferredUILanguage -ErrorAction Stop) } catch { '' }
    $systemLocale = try { (Get-WinSystemLocale).Name } catch { '' }
    $override = try { (Get-WinUILanguageOverride).Name } catch { '' }
    $uiLanguage = try { (Get-UICulture).Name } catch { '' }
    $table = Get-LanguageChoiceTable
    foreach ($label in @($table.Keys)) {
        $check = Test-LanguageChoiceInPlace $table[$label] $tags $systemPreferred $systemLocale $override $uiLanguage
        if ($check.InPlace) { return New-StateResultForSetting $Setting $label }
    }
    # Nothing on offer is fully in place, so say what is missing against the
    # choice that is selected on the card.
    $wantedLabel = if ($table.Contains($Setting.DesiredState)) { $Setting.DesiredState } else { $Setting.PreferredState }
    $wanted = $table[$wantedLabel]
    $accepted = @(@(@($wanted.Tag) + @($wanted.Packs)) | Select-Object -Unique)
    $check = Test-LanguageChoiceInPlace $wanted $tags $systemPreferred $systemLocale $override $uiLanguage
    $parts = New-Object System.Collections.ArrayList
    if (-not $check.DisplayPack) { [void]$parts.Add("no display pack installed for $(@($wanted.Packs) -join ' or ')") }
    if ($systemPreferred -notin $accepted -and $override -ne $wanted.Tag) { [void]$parts.Add("system UI is $systemPreferred") }
    if ($systemLocale -ne $wanted.Tag) {
        # Windows has already recorded the new system locale and is not using it
        # yet. Say so, so the person knows nothing more needs to be applied.
        # Microsoft documents a restart for this change, but on a VDI image it
        # also came into use without one, so the card does not say which.
        if (Test-SystemLocaleAccepted $wanted.Tag) { [void]$parts.Add("system locale $($wanted.Tag) is set but not in use yet (Windows still uses $systemLocale)") }
        else { [void]$parts.Add("system locale is $systemLocale") }
    }
    if (-not $check.UserReady) { [void]$parts.Add("user languages: $(if ($tags) { $tags -join ', ' } else { 'none' })") }
    if ($check.DisplayPack -and $override -ne $wanted.Tag -and $uiLanguage -ne $wanted.Tag) { [void]$parts.Add("user UI is $uiLanguage") }
    New-StateResult 'Partial' ('Partly configured: ' + ($parts -join '; '))
}

function Get-TerminalKindState($Setting) {
    $display = Get-TerminalState
    if ($display -like 'Unavailable*') { return New-StateResult 'Unavailable' $display 'Launch Windows Terminal once, then read settings again.' }
    New-StateResultForSetting $Setting $display
}

function Get-WidgetsKindState($Setting) { New-StateResultForSetting $Setting (Get-WidgetsPackageState) }
function Get-M365CopilotKindState($Setting) { New-StateResultForSetting $Setting (Get-M365CopilotPackageState) }
function Get-FolderViewKindState($Setting) { New-StateResultForSetting $Setting (Get-FolderViewState) }

function Set-RegistryKindPart($Setting, [string]$DesiredState, [string]$Scope, $EntryResults = $null) {
    $failure = ''
    foreach ($entry in @($Setting.Entries | Where-Object Scope -eq $Scope)) {
        $target = "$(Get-EntryPath $entry)\$($entry.Name)"
        $wanted = Get-EntryWantedValue $entry $DesiredState $Setting
        $before = Get-EntryValue $entry
        $outcome = 'Skipped'; $message = 'Not attempted after an earlier entry failed.'
        if (-not $failure) {
            try {
                if ($before.Status -eq 'Error') { throw "Cannot read before-state: $($before.ErrorMessage)" }
                Set-EntryValue $entry $DesiredState $Setting
                $outcome = 'Succeeded'; $message = 'Registry value and type read back successfully.'
            } catch {
                $outcome = 'Failed'; $message = $_.Exception.Message; $failure = "$target : $message"
            }
        }
        $after = Get-EntryValue $entry
        $requested = if ($wanted -eq (Get-LeaveValue)) { $before } else { [PSCustomObject]@{
            Exists=($wanted -ne $script:RemoveValue); Value=$(if ($wanted -ne $script:RemoveValue) { $wanted } else { $null }); ValueType=$entry.Type
        } }
        $component = New-ChangeComponent $target $Scope $outcome $message $before $after $requested
        if ($null -ne $EntryResults) { [void]$EntryResults.Add($component) }
        Write-Log 'INFO' ("ENTRY " + (ConvertTo-Json -InputObject $component -Depth 8 -Compress))
    }
    if ($failure) { throw $failure }
    if ($Scope -eq 'User' -and $Setting.Id -eq 'date-time-format') {
        Send-InternationalSettingChange
        $override = try { (Get-WinUILanguageOverride).Name } catch { '' }
        $uiLanguage = try { (Get-UICulture).Name } catch { '' }
        # A region change in the same run can put the region's own formats back
        # after these were written and checked. On a managed VDI image that happened
        # within ten minutes, so the formats are written once more at sign-in.
        if ($script:LanguageChangePending -or $script:RegionChangedThisRun -or ($override -and $override -ne $uiLanguage)) { Register-InternationalSettingsFinalizer $DesiredState }
    }
    if ($Scope -eq 'User' -and $Setting.Id -eq 'windows-copilot' -and $DesiredState -eq $Setting.PreferredState) { Unpin-CopilotFromTaskbar }
    # The PowerShell 7 opt-out is a machine environment variable. Programs that
    # Explorer starts from now on see it only after this broadcast.
    if ($Scope -eq 'Machine' -and $Setting.Id -eq 'diagnostic-data') { Send-EnvironmentChange }
}

function Set-TimeZoneKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    Set-TimeZone -Id $DesiredState
    if ((Get-TimeZone).Id -ne $DesiredState) { throw 'Time-zone verification failed.' }
}

function Set-RegionKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    $choice = Get-LocaleChoice (Get-RegionChoiceTable) $DesiredState
    Set-Culture -CultureInfo $choice.Culture
    Set-WinHomeLocation -GeoId ([int]$choice.GeoId)
    $locale = (Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\International' -Name LocaleName).LocaleName
    if ($locale -ne $choice.Culture -or [int](Get-WinHomeLocation).GeoId -ne [int]$choice.GeoId) { throw 'Region verification failed.' }
    $script:RegionChangedThisRun = $true
}

function Set-LanguageKindPart($Setting, [string]$DesiredState, [string]$Scope) {
    $choice = Get-LocaleChoice (Get-LanguageChoiceTable) $DesiredState
    if ($Scope -eq 'User') {
        # The computer-wide part runs first and installs the pack. Check it here
        # too, so this part can never point the account at a language Windows
        # has no interface for.
        $installed = @(@($choice.Packs) | Where-Object { Test-DisplayLanguagePackInstalled $_ })
        if (-not $installed.Count) {
            throw "No Windows display pack for $DesiredState is installed, so this account cannot be switched to it yet."
        }
        $list = New-WinUserLanguageList -Language $choice.Tag
        Set-WinUserLanguageList -LanguageList $list -Force
        Set-WinUILanguageOverride -Language $choice.Tag
        $tags = @((Get-WinUserLanguageList).LanguageTag)
        $override = (Get-WinUILanguageOverride).Name
        if ($tags.Count -eq 0 -or $tags[0] -ne $choice.Tag -or $override -ne $choice.Tag) { throw "$DesiredState display-language verification failed." }
        $script:LanguageChangePending = $true
        $formatState = Get-ConfiguredDateTimeFormatState
        if ($formatState) { Register-InternationalSettingsFinalizer $formatState }
    } else {
        # The display pack is settled before anything asks Windows to use the
        # language, so a missing pack fails here rather than half-way through.
        $pack = Install-RequiredDisplayLanguagePack @($choice.Packs)
        if (-not $pack -or -not (Test-DisplayLanguagePackInstalled $pack)) { throw "No Windows display pack for $DesiredState was installed." }
        Set-SystemPreferredUILanguage -Language $choice.Tag -PassThru | Out-Null
        Set-WinSystemLocale -SystemLocale $choice.Tag
        if (-not (Test-SystemLocaleAccepted $choice.Tag)) { throw "Computer-wide $DesiredState locale verification failed." }
        if ((Get-WinSystemLocale).Name -ne $choice.Tag) {
            Write-Log 'INFO' "Windows recorded $($choice.Tag) as the system locale and will start using it after the next restart."
        }
        if ($choice.Tag -ne $pack) {
            Write-Log 'INFO' "The $($choice.Tag) system UI request was accepted using the installed $pack base resources; Windows applies and reports it after sign-out or restart."
        }
    }
}

function Set-TerminalKindPart($Setting, [string]$DesiredState, [string]$Scope) { Set-TerminalState $DesiredState }
function Set-WidgetsKindPart($Setting, [string]$DesiredState, [string]$Scope) { Remove-WidgetsPackages }
function Set-M365CopilotKindPart($Setting, [string]$DesiredState, [string]$Scope) { Remove-M365CopilotPackages }
function Set-FolderViewKindPart($Setting, [string]$DesiredState, [string]$Scope) { Set-FolderViewState $DesiredState }

function Get-SettingState($Setting) {
    try {
        $handler = Get-SettingHandler $Setting.Kind
        $readCommand = [string]$handler.Read
        $state = & $readCommand $Setting
        $state | Add-Member NoteProperty VerificationBasis (Get-VerificationDescription $Setting) -Force
        # A setting can be written and verified and still do nothing, so carry the
        # caveat with the state rather than reporting an unqualified success.
        $advisory = Get-SettingAdvisory $Setting
        if ($advisory) {
            $state.Details = if ($state.Details) { "$($state.Details) $advisory" } else { $advisory }
        }
        return $state
    }
    catch {
        Write-Log 'WARN' "State read failed [$($Setting.Id)]: $($_.Exception.Message)"
        return New-StateResult 'Error' 'Could not read this setting' $_.Exception.Message
    }
}

function Set-SettingPart($Setting, [string]$DesiredState, [ValidateSet('User','Machine','ElevatedUser')][string]$Scope, $EntryResults = $null) {
    if ($DesiredState -notin $Setting.StateOptions) { throw "Invalid desired state '$DesiredState'." }
    if (-not (Test-SettingHasScope $Setting $Scope)) { throw "Setting '$($Setting.Id)' does not support scope '$Scope'." }
    $handler = Get-SettingHandler $Setting.Kind
    $applyCommand = [string]$handler.Apply
    if ($Setting.Kind -in @('Registry','Association')) { & $applyCommand $Setting $DesiredState $Scope $EntryResults }
    else { & $applyCommand $Setting $DesiredState $Scope }
}

function Get-VerificationDescription($Setting) {
    switch ($Setting.Kind) {
        'Registry' { 'Registry value, type, or absence checked; effective Windows/application behavior is not verified.' }
        'Association' { 'Extension choices, Open with entries, open commands, and target presence checked; applications were not launched.' }
        'Package' { 'Catalog detection rules and declared prerequisites checked; execution and every upstream download are not verified.' }
        default { 'Current state checked using the setting handler; restart/sign-in requirements still apply.' }
    }
}

function New-ChangeComponent($Target, $Scope, $Outcome, $Message, $Before, $After, $Requested) {
    $change = if ($Outcome -eq 'Skipped') { 'NotAttempted' }
        elseif ($Before.Status -eq 'Error' -or $After.Status -eq 'Error') { 'Unknown' }
        elseif ((ConvertTo-Json -InputObject $Before -Depth 8 -Compress) -ceq (ConvertTo-Json -InputObject $After -Depth 8 -Compress)) { 'Unchanged' }
        else { 'Changed' }
    $component = New-OperationComponent $Target $Outcome $Message
    $component | Add-Member NoteProperty Scope $Scope
    $component | Add-Member NoteProperty Before $Before
    $component | Add-Member NoteProperty After $After
    $component | Add-Member NoteProperty Requested $Requested
    $component | Add-Member NoteProperty ChangeStatus $change
    return $component
}

function Invoke-SettingPartResults($Setting, $DesiredState, $Scope) {
    $entries = New-Object Collections.ArrayList
    $operationId = [Guid]::NewGuid().ToString('N')
    try {
        Write-OperationJournal Started $operationId $Setting.Id $Scope @{ DesiredState=$DesiredState; BeforeState=$Setting.CurrentState }
        Set-SettingPart $Setting $DesiredState $Scope $entries
        if (-not $entries.Count) { [void]$entries.Add((New-OperationComponent $Scope Succeeded 'Handler completed; final state verification follows.')) }
    } catch {
        if (-not @($entries | Where-Object Outcome -eq 'Failed').Count) {
            [void]$entries.Add((New-OperationComponent $Scope Failed $_.Exception.Message))
        }
    }
    try { Write-OperationJournal Completed $operationId $Setting.Id $Scope @{ Components=@($entries) } }
    catch { [void]$entries.Add((New-OperationComponent 'Recovery journal' Failed "Could not persist completion: $($_.Exception.Message)")) }
    return @($entries)
}

function Write-WorkerProgress([string]$Phase, [string]$Detail = '') {
    # The elevated worker runs in its own process, so the window can only see
    # what is written down. A failed write never stops the actual work.
    # Read with Get-Variable: the test suites load Dingo one function at a time
    # and never run a bare assignment at the top of the file.
    $target = Get-Variable -Name WorkerProgressPath -Scope Script -ErrorAction SilentlyContinue
    $step = Get-Variable -Name WorkerStep -Scope Script -ErrorAction SilentlyContinue
    if (-not $target -or -not $target.Value -or -not $step -or -not $step.Value) { return }
    try {
        $script:WorkerStep.Phase = $Phase
        $script:WorkerStep.Detail = $Detail
        $script:WorkerStep.Updated = (Get-Date).ToString('o')
        Write-Utf8FileAtomically $script:WorkerProgressPath (ConvertTo-Json -InputObject $script:WorkerStep -Depth 4)
    } catch {
        Write-Log 'DEBUG' "Could not publish worker progress: $($_.Exception.Message)"
    }
}

function Set-WorkerProgressStep([int]$Index, [int]$Total, [string]$Id, [string]$Name, [string]$Phase, [string]$Detail = '') {
    $script:WorkerStep = [PSCustomObject]@{
        Index=$Index; Total=$Total; Id=$Id; Name=$Name; Phase=$Phase; Detail=$Detail
        StepStarted=(Get-Date).ToString('o'); Updated=(Get-Date).ToString('o')
    }
    Write-WorkerProgress $Phase $Detail
}

function Write-WorkerResults([System.Collections.IEnumerable]$Results, [string]$Path) {
    $items = @($Results)
    $json = if ($items.Count) { ConvertTo-Json -InputObject $items -Depth 8 } else { '[]' }
    Write-Utf8FileAtomically $Path $json
}

function Write-WorkerCheckpoint([System.Collections.IEnumerable]$Results, [string]$Path) {
    # Only tells the window which cards are done so far. The worker writes the
    # full results again at the end, so a missed checkpoint must not stop it.
    if (-not $Path) { return }
    try {
        Write-WorkerResults $Results $Path
    } catch {
        Write-Log 'WARN' "Could not update the progress results file; the work carries on: $($_.Exception.Message)"
    }
}

function New-ApplyPlan([array]$Selected) {
    # Copy only the model, never WPF controls. Deep-copy nested entries and
    # requirements so later card edits cannot alter a preflighted operation.
    foreach ($item in $Selected) {
        $model = $item | Select-Object Selected,Id,Category,Name,Description,PreferredState,AlternateState,DesiredState,
            DefaultState,DisplayScope,Tab,StateOptions,CanChoose,CurrentState,Status,Details,LastApplyResult,
            Kind,Entries,RequiresAdmin,RestartExplorer,RestartRequired,Requirements
        [Management.Automation.PSSerializer]::Deserialize([Management.Automation.PSSerializer]::Serialize($model, 100))
    }
}

function Publish-PlanState($Item) {
    $card = $script:Settings | Where-Object Id -eq $Item.Id | Select-Object -First 1
    if (-not $card) { return }
    # Results may flow back to the UI; editable choices never flow into the plan.
    foreach ($name in @('Status','Details','CurrentState','LastApplyResult')) { $card.$name = $Item.$name }
}

function Split-SlowPlanRequests([array]$Plan, [array]$AllSettings) {
    # A setting that needs a Windows Update download is minutes long. Moving it
    # behind the quick ones means everything else is finished and reported while
    # it runs, instead of waiting its turn behind it.
    $quick = New-Object System.Collections.ArrayList
    $slow = New-Object System.Collections.ArrayList
    foreach ($request in $Plan) {
        $setting = $AllSettings | Where-Object Id -eq $request.Id | Select-Object -First 1
        $isSlow = $false
        if ($setting) {
            $probe = $setting.PSObject.Copy()
            $probe.DesiredState = [string]$request.DesiredState
            $isSlow = try { Test-SettingNeedsLanguageDownload $probe } catch { $false }
        }
        if ($isSlow) { [void]$slow.Add($request) } else { [void]$quick.Add($request) }
    }
    [PSCustomObject]@{ Quick=@($quick); Slow=@($slow) }
}

function Invoke-AdministratorPlan([array]$Plan, [array]$AllSettings, [string]$CheckpointPath = '') {
    $results = New-Object System.Collections.ArrayList
    $split = Split-SlowPlanRequests $Plan $AllSettings
    $ordered = @(@($split.Quick) + @($split.Slow))
    foreach ($slowRequest in @($split.Slow)) {
        $setting = $AllSettings | Where-Object Id -eq $slowRequest.Id | Select-Object -First 1
        if (-not $setting -or $setting.Kind -ne 'Language') { continue }
        $choice = try { Get-LocaleChoice (Get-LanguageChoiceTable) ([string]$slowRequest.DesiredState) } catch { $null }
        if ($choice) { [void](Start-DisplayLanguagePackPrefetch @($choice.Packs)) }
    }
    $total = @($ordered).Count
    $index = 0
    foreach ($request in $ordered) {
        $index++
        # Checked between settings, so a stop never lands halfway through one.
        if (Test-WorkerCancelled) {
            Write-Log 'WARN' "Administrator worker stopped at the user's request before [$($request.Id)]; $($results.Count) of $total change(s) were done."
            Stop-PrestartedPackJobs
            break
        }
        $setting = $AllSettings | Where-Object Id -eq $request.Id | Select-Object -First 1
        Set-WorkerProgressStep $index $total ([string]$request.Id) $(if ($setting) { [string]$setting.Name } else { [string]$request.Id }) 'Working' 'Reading the current setting'
        if (-not $setting) {
            $unknown = New-ApplyResult ([string]$request.Id) @((New-OperationComponent 'Administrator plan' 'Failed' 'Unknown setting ID.')) 'Unknown setting ID.'
            [void]$results.Add($unknown)
            Write-WorkerCheckpoint $results $CheckpointPath
            continue
        }
        $components = New-Object System.Collections.ArrayList
        Write-Log 'INFO' "ADMINISTRATOR BEGIN [$($setting.Id)] => $($request.DesiredState)"
        foreach ($scope in @('Machine','ElevatedUser')) {
            if (-not (Test-SettingHasScope $setting $scope)) { continue }
            $componentName = if ($scope -eq 'Machine') { 'Whole computer' } else { 'Protected account policy' }
            foreach ($component in @(Invoke-SettingPartResults $setting ([string]$request.DesiredState) $scope)) { [void]$components.Add($component) }
        }
        $failedMessages = @($components | Where-Object Outcome -eq 'Failed' | ForEach-Object { "$($_.Name): $($_.Message)" })
        $message = if ($failedMessages) { $failedMessages -join '; ' } else { 'Administrator handlers completed; final state verification follows.' }
        $result = New-ApplyResult $setting.Id @($components) $message
        [void]$results.Add($result)
        Write-Log $(if ($result.Success) { 'INFO' } else { 'ERROR' }) "ADMINISTRATOR $($result.Outcome.ToUpperInvariant()) [$($setting.Id)] $message"
        Write-WorkerCheckpoint $results $CheckpointPath
        Write-WorkerProgress 'Finished' $message
    }
    # Nothing should still be downloading once the plan is over.
    Stop-PrestartedPackJobs
    return ,$results
}

function Start-AdministratorChanges([array]$Selected) {
    $requests = @($Selected | Where-Object RequiresAdmin | ForEach-Object {
        [PSCustomObject]@{ Id=$_.Id; DesiredState=$_.DesiredState }
    })
    if (-not $requests) { return $null }
    $token = [Guid]::NewGuid().ToString('N')
    $planPath = Join-Path $env:TEMP "Dingo-plan-$token.json"
    $resultPath = Join-Path $env:TEMP "Dingo-result-$token.json"
    $progressPath = Join-Path $env:TEMP "Dingo-progress-$token.json"
    $cancelPath = Join-Path $env:TEMP "Dingo-cancel-$token.flag"
    try {
        Write-Utf8FileAtomically $planPath (ConvertTo-Json -InputObject $requests -Depth 6)
        Write-Utf8FileAtomically $resultPath '[]'
        $desktopSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        # The tools folder is handed over explicitly. The elevated step can run as
        # another account, and that account has its own options file.
        $argumentText = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -ElevationBroker -PlanPath "{1}" -ResultPath "{2}" -WorkerLogPath "{3}" -TargetUserSid "{4}" -ProgressPath "{5}" -CancelPath "{6}" -ToolRoot "{7}"' -f $PSCommandPath,$planPath,$resultPath,$script:LogFile,$desktopSid,$progressPath,$cancelPath,$script:ActiveToolRoot
        $process = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $argumentText -WindowStyle Hidden -PassThru -ErrorAction Stop
        if (-not $process) { throw 'Windows returned no process handle for the elevation broker.' }
        return [PSCustomObject]@{ Process=$process; PlanPath=$planPath; ResultPath=$resultPath; ProgressPath=$progressPath; CancelPath=$cancelPath; Selected=$Selected; Started=Get-Date; StartError=$null }
    } catch {
        Remove-Item -LiteralPath $planPath,$resultPath,$progressPath,$cancelPath -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{ Process=$null; PlanPath=$null; ResultPath=$null; ProgressPath=$null; CancelPath=$null; Selected=$Selected; Started=Get-Date; StartError="The elevation broker could not start: $($_.Exception.Message)" }
    }
}

function Format-Duration([TimeSpan]$Span) {
    if ($Span.TotalSeconds -lt 0) { return '0:00' }
    '{0}:{1:00}' -f [math]::Floor($Span.TotalMinutes),$Span.Seconds
}

function Read-SharedTextFile([string]$Path) {
    # Opens with delete sharing, so the worker can swap the file in while the
    # window reads it. Get-Content does not share delete, and the worker's
    # File.Replace then fails.
    $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = New-Object IO.StreamReader($stream, (New-Object Text.UTF8Encoding($false)), $true)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Read-WorkerProgressFile([string]$Path) {
    # Read failures are normal: the worker replaces this file about twice a
    # second. The caller keeps showing the last good reading instead.
    if (-not $Path) { return $null }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $raw = Read-SharedTextFile $Path
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ConvertFrom-Json $raw
    } catch { return $null }
}

function Read-WorkerFinishedIds([string]$Path) {
    # The worker rewrites its result file after every setting, so the window can
    # tell which cards are already done long before the process exits.
    if (-not $Path) { return @() }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
        $raw = Read-SharedTextFile $Path
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        return @(@(ConvertFrom-JsonList $raw) | ForEach-Object { [string]$_.Id } | Where-Object { $_ })
    } catch { return @() }
}

function Format-WorkerStillWorkingLine($Progress, [TimeSpan]$StepElapsed, [int]$DetailLimit = 110) {
    # Said about a step that has been running a while. It carries no number: the
    # numbered lines count settings that have finished, and this one has not.
    $name = [string](Get-JsonField $Progress 'Name' '')
    $phase = [string](Get-JsonField $Progress 'Phase' '')
    $detail = [string](Get-JsonField $Progress 'Detail' '')
    $words = @($name, $phase) | Where-Object { $_ }
    $line = "  still working: $($words -join ': ')"
    if ($detail -and $detail -ne $phase) {
        # Some steps write a paragraph. A console line that wraps three times is
        # harder to read than a short one, and the log keeps the whole thing.
        if ($detail.Length -gt $DetailLimit) { $detail = $detail.Substring(0, $DetailLimit).TrimEnd() + '...' }
        $line += " - $detail"
    }
    if ($StepElapsed.TotalSeconds -lt 1) { return $line }
    return "$line [$(Format-Duration $StepElapsed) so far]"
}

function Get-RunFollowUpLines($Results, $Selected, [string]$ProcessPath = $null) {
    # What the person still has to do once the run is over. The window says this
    # in a box; a command-line run said nothing at all, so a PATH that reaches
    # new windows only looked like a PATH that had not worked.
    if ($null -eq $ProcessPath) { $ProcessPath = [string]$env:Path }
    $lines = New-Object System.Collections.ArrayList

    $pathApplied = @($Results | Where-Object { $_.Id -eq 'tools-on-path' -and $_.Outcome -ne 'Failed' }).Count -gt 0
    $pathWanted = @($Selected | Where-Object { $_.Id -eq 'tools-on-path' -and $_.DesiredState -eq 'On the PATH' }).Count -gt 0
    # Nothing to say when this very window already has the folder. The person is
    # not waiting on anything, and a needless instruction is worse than silence.
    if ($pathApplied -and $pathWanted -and -not (Test-PathContainsFolder $ProcessPath $script:ShimDirectory)) {
        [void]$lines.Add("Close this terminal and open a new one before the tool commands work. A PATH change reaches new windows only. The launchers are in $script:ShimDirectory.")
    }

    # A change that failed outright needs no sign-out; there is nothing waiting
    # to take effect. One that is only partly applied does.
    $restartNames = @($Results | Where-Object Outcome -ne 'Failed' | ForEach-Object {
        $finishedId = $_.Id
        $Selected | Where-Object { $_.Id -eq $finishedId -and $_.RestartRequired }
    } | ForEach-Object { [string]$_.Name })
    if ($restartNames.Count) { [void]$lines.Add((Get-RestartInstruction $restartNames 'Then run Dingo again to check.')) }

    return @($lines)
}

function Wait-AdministratorChangesOnConsole($Operation, [int]$PollMilliseconds = 500, [int]$HeartbeatSeconds = 60) {
    # A command-line run would otherwise print nothing at all between the Windows
    # approval prompt and the last result, and a tool download can take half an
    # hour.
    #
    # One line per setting, printed when that setting finishes. The count comes
    # from the worker's result file, which only ever grows, so no setting is
    # missed however fast it runs. The progress file says what is running right
    # now, and that is used only for the "still working" line, because a step
    # such as a language pack rewrites it every few seconds.
    if (-not $Operation -or -not $Operation.Process) { return }
    $names = @{}
    $planned = @($Operation.Selected | Where-Object RequiresAdmin)
    foreach ($item in $planned) { $names[[string]$item.Id] = [string]$item.Name }
    $total = $planned.Count
    $announced = @{}
    $done = 0
    $approvalSeen = $false
    $currentKey = ''
    $stepStarted = Get-Date
    $lastHeartbeat = Get-Date
    while ($true) {
        $running = -not $Operation.Process.HasExited
        foreach ($finishedId in @(Read-WorkerFinishedIds $Operation.ResultPath)) {
            if ($announced.ContainsKey($finishedId)) { continue }
            $announced[$finishedId] = $true
            $done++
            $label = if ($names.ContainsKey($finishedId)) { $names[$finishedId] } else { $finishedId }
            Write-CliStatus ("  {0}/{1} {2}" -f $done, $total, $label)
            $approvalSeen = $true
            $lastHeartbeat = Get-Date
        }
        $progress = Read-WorkerProgressFile $Operation.ProgressPath
        if ($progress) {
            $approvalSeen = $true
            $key = '{0}|{1}' -f [string](Get-JsonField $progress 'Id' ''), [string](Get-JsonField $progress 'Phase' '')
            if ($key -ne $currentKey) { $currentKey = $key; $stepStarted = Get-Date }
        }
        if (-not $running) { break }
        if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge $HeartbeatSeconds) {
            $lastHeartbeat = Get-Date
            if (-not $approvalSeen) {
                Write-CliStatus '  Still waiting for administrator approval. Accept the Windows prompt to let Dingo continue.'
            } elseif ($progress) {
                Write-CliStatus (Format-WorkerStillWorkingLine $progress ((Get-Date) - $stepStarted))
            }
        }
        Start-Sleep -Milliseconds $PollMilliseconds
    }
}

function Complete-AdministratorChanges($Operation) {
    $map = @{}
    if (-not $Operation.Process) {
        $map['*'] = New-ApplyResult '*' @((New-OperationComponent 'Administrator broker' 'Failed' $Operation.StartError)) $Operation.StartError
        return $map
    }
    try {
        $Operation.Process.WaitForExit()
        $resultJson = Get-Content -LiteralPath $Operation.ResultPath -Raw
        Write-Log 'DEBUG' "Administrator worker exit code $($Operation.Process.ExitCode); result: $resultJson"
        $results = @(ConvertFrom-JsonList $resultJson)
        foreach ($result in $results) { $map[[string]$result.Id] = $result }
        if (-not $results) {
            $message = "Administrator step returned no results (exit code $($Operation.Process.ExitCode)). See the log for worker diagnostics."
            $map['*'] = New-ApplyResult '*' @((New-OperationComponent 'Administrator worker' 'Failed' $message)) $message
        } elseif ($Operation.Process.ExitCode -ne 0 -and -not $map.ContainsKey('*')) {
            $message = "Administrator step exited with code $($Operation.Process.ExitCode)."
            $map['*'] = New-ApplyResult '*' @((New-OperationComponent 'Administrator worker' 'Failed' $message)) $message
        }
    } catch {
        $message = "Could not read the administrator result: $($_.Exception.Message)"
        $map['*'] = New-ApplyResult '*' @((New-OperationComponent 'Administrator result' 'Failed' $message)) $message
    } finally {
        Remove-Item -LiteralPath $Operation.PlanPath,$Operation.ResultPath,$Operation.ProgressPath,$Operation.CancelPath -Force -ErrorAction SilentlyContinue
    }
    return $map
}

function Invoke-SettingChange($Item, [hashtable]$AdministratorResults) {
    $components = New-Object System.Collections.ArrayList
    # A version check from before the install no longer says anything true, and
    # the check after it is read against what is on disk.
    if ($Item.Kind -eq 'Package') {
        $known = Get-Variable -Name ToolUpdateInfo -Scope Script -ErrorAction SilentlyContinue
        if ($known -and $known.Value -is [hashtable]) { $known.Value.Remove([string]@($Item.Entries)[0].Id) }
    }
    try {
        if ($Item.RequiresAdmin) {
            $administratorResult = if ($AdministratorResults.ContainsKey($Item.Id)) { $AdministratorResults[$Item.Id] } else { $AdministratorResults['*'] }
            if (-not $administratorResult -or -not [bool]$administratorResult.Success) {
                $reason = if ($administratorResult) { $administratorResult.Message } else { 'The administrator step returned no answer.' }
                if ($administratorResult -and $administratorResult.Components) {
                    foreach ($component in @($administratorResult.Components)) { [void]$components.Add($component) }
                } else {
                    [void]$components.Add((New-OperationComponent 'Administrator-required part' 'Failed' $reason))
                }
                throw "Administrator-required part failed: $reason"
            }
            foreach ($component in @($administratorResult.Components)) { [void]$components.Add($component) }
        }
        if (Test-SettingHasScope $Item User) {
            $userResults = @(Invoke-SettingPartResults $Item $Item.DesiredState User)
            foreach ($component in $userResults) { [void]$components.Add($component) }
            $failures = @($userResults | Where-Object Outcome -eq 'Failed')
            if ($failures.Count) { throw (($failures | ForEach-Object Message) -join '; ') }
        }
        $Item.CurrentState = Get-SettingState $Item
        $expectedStatus = if ($Item.Kind -eq 'Package' -or $Item.DesiredState -eq $Item.PreferredState) { 'Preferred' } else { 'Alternate' }
        if ($Item.CurrentState.Status -ne $expectedStatus) {
            $reason = if ($Item.CurrentState.Status -eq 'Error') { "$($Item.CurrentState.DisplayText): $($Item.CurrentState.Details)" } else { $Item.CurrentState.DisplayText }
            $followUp = if ($Item.RestartRequired -and $Item.CurrentState.Status -eq 'Partial') {
                ' ' + (Get-RestartInstruction -SettingNames @([string]$Item.Name))
            } else { '' }
            [void]$components.Add((New-OperationComponent 'Final verification' 'Failed' "Windows reports '$reason'.$followUp"))
            throw "Windows still reports '$reason' instead of '$($Item.DesiredState)'.$followUp"
        }
        $verification = Get-VerificationDescription $Item
        [void]$components.Add((New-OperationComponent 'Final verification' 'Succeeded' "$verification $($Item.CurrentState.Details)"))
        # The write succeeded, so the outcome and the exit code stay successful.
        # Only the operator-facing wording changes when a caveat applies.
        $advisory = Get-SettingAdvisory $Item
        $message = "$verification $($Item.CurrentState.Details)"
        if ($advisory -and -not $message.Contains($advisory)) { $message += " $advisory" }
        $result = New-ApplyResult $Item.Id @($components) $message $Item.RestartExplorer $Item.RestartRequired
        $Item.LastApplyResult = $result
        $Item.Status = if ($advisory) { 'Applied with caveat' } else { 'Succeeded' }
        $Item.Details = "$($Item.CurrentState.DisplayText). $message"
        Write-Log $(if ($advisory) { 'WARN' } else { 'INFO' }) "SUCCESS [$($Item.Id)] => $($Item.CurrentState.DisplayText)$(if ($advisory) { " (caveat: $advisory)" })"
        return $result
    } catch {
        $message = $_.Exception.Message
        if (-not ($components | Where-Object Outcome -eq 'Failed')) {
            [void]$components.Add((New-OperationComponent 'Application' 'Failed' $message))
        }
        $Item.CurrentState = Get-SettingState $Item
        $result = New-ApplyResult $Item.Id @($components) $message $Item.RestartExplorer $Item.RestartRequired
        $Item.LastApplyResult = $result
        $Item.Status = if ($result.Outcome -eq 'PartiallyApplied') { 'Partially applied' } else { 'Failed' }
        $Item.Details = $message
        if ($result.Outcome -eq 'PartiallyApplied') {
            Write-Log 'WARN' "PARTIALLY APPLIED [$($Item.Id)] $message"
        } else {
            Write-Log 'ERROR' "FAILED [$($Item.Id)] $message"
        }
        return $result
    }
}

function Resolve-QuickApplySettings {
    param([array]$AllSettings, [string[]]$IncludeIds, [string[]]$ExcludeIds)
    $known = @{}
    foreach ($setting in $AllSettings) { $known[([string]$setting.Id).ToLowerInvariant()] = $setting }
    $normalise = {
        param([string[]]$Values)
        @($Values | ForEach-Object { @([string]$_ -split ',') } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
    }
    # 'tweaks' and 'tools' stand for every ID in that section. They keep a
    # command line short as the tool list grows, and they let the default
    # apply reach for the tweaks alone without naming each one.
    $groups = @{}
    foreach ($setting in $AllSettings) {
        $groupKey = ([string]$setting.Section).ToLowerInvariant()
        if (-not $groups.ContainsKey($groupKey)) { $groups[$groupKey] = New-Object System.Collections.ArrayList }
        [void]$groups[$groupKey].Add(([string]$setting.Id).ToLowerInvariant())
    }
    # A section word that was also a setting ID would be read two ways, so the
    # catalog is refused rather than guessed at.
    foreach ($groupKey in $groups.Keys) {
        if ($known.ContainsKey($groupKey)) { throw "Setting ID '$groupKey' clashes with the section name of the same spelling. Rename it in Tools.json." }
    }
    $expand = {
        param([string[]]$Keys)
        @($Keys | ForEach-Object { if ($groups.ContainsKey($_)) { @($groups[$_]) } else { $_ } } | Select-Object -Unique)
    }
    $includeKeys = @(& $normalise $IncludeIds)
    $excludeKeys = @(& $normalise $ExcludeIds)
    $unknown = @($includeKeys + $excludeKeys | Where-Object { -not $known.ContainsKey($_) -and -not $groups.ContainsKey($_) } | Select-Object -Unique)
    if ($unknown) { throw "Unknown setting ID or section$(if ($unknown.Count -eq 1) { '' } else { 's' }): $($unknown -join ', '). Sections are 'tweaks' and 'tools'." }
    $includeKeys = @(& $expand $includeKeys)
    $excludeKeys = @(& $expand $excludeKeys)
    $selected = if ($includeKeys) {
        @($AllSettings | Where-Object { ([string]$_.Id).ToLowerInvariant() -in $includeKeys })
    } else {
        @($AllSettings)
    }
    if ($excludeKeys) { $selected = @($selected | Where-Object { ([string]$_.Id).ToLowerInvariant() -notin $excludeKeys }) }
    return $selected
}

function Restart-DesktopExplorer {
    try {
        Stop-Process -Name explorer -Force -ErrorAction Stop
        Start-Sleep -Milliseconds 700
        if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
        Write-Log 'INFO' 'File Explorer restarted for the desktop user.'
        return $true
    } catch {
        Write-Log 'WARN' "File Explorer restart failed: $($_.Exception.Message)"
        return $false
    }
}

function Write-CliStatus([string]$Message) {
    if ($OutputFormat -eq 'Text') { [Console]::Out.WriteLine($Message) }
}

function Get-DingoHelpText {
@'
Dingo - Windows 11 DFIR Tweaks and Tools

GUI:
  Start-Dingo.cmd

Quick apply:
  Start-Dingo.cmd -WhatIf [-Include what] [-Exclude what] [-OutputFormat Text|Json]
  Start-Dingo.cmd -Apply [-Include what] [-Exclude what] [-NoRestartExplorer] [-OutputFormat Text|Json]

  -Apply makes the changes. -WhatIf only previews them. Neither one chooses what
  to change: -Include and -Exclude do that.

  Without -Include, a bare -Apply applies the Tweaks section only. It installs no
  tools. The tool cards are left alone, and the run says so before it starts and
  names how many it skipped.

What to include or exclude:
  A section word, a setting ID, or a comma-separated list of either.
  Sections are 'tweaks' (account and computer settings) and 'tools'
  (installs, shortcuts, and file associations).

  -Include tweaks              the default: settings only, no tools installed
  -Include tools               installs, shortcuts, and file associations
  -Include tweaks,tools        everything
  -Include tools -Exclude tool-7zip    a section, less one card
  -Include date-time-format,hidden-files       named cards only

Discovery:
  Start-Dingo.cmd -ListSettings [-OutputFormat Text|Json]
  Start-Dingo.cmd -RecoveryReport [-OutputFormat Text|Json]
  Start-Dingo.cmd -Version
  Start-Dingo.cmd -Help

Tools:
  Analyst tools sit in the Tools section and use IDs that start with 'tool-'.
  Dingo installs them with winget and never uninstalls them.
  Add your own by placing a Tools.json file next to Dingo.ps1. See the README.

  Each tool has its own licence. Dingo's licence does not cover the tools.
  Read each tool's licence and accept its terms before you use it.

  A tool with no installer of its own goes in C:\DFIR\Tools. Change that folder on
  the Options tab of the window, or for one run only:
  -ToolRoot "D:\DFIR\Tools"        a full path on a drive of this computer

  A selected tool that is already installed is updated when a newer version is
  out, and left alone when it is up to date. -WhatIf shows which. To leave
  installed tools at the version they are, change that on the Options tab, or
  for one run only:
  -InstalledTools Keep             or Update, the default

Exit codes: 0 success, 1 partial/failed application, 2 invalid command/environment, 3 already running.
'@
}

function Write-CliErrorResponse([string]$Message, [int]$ExitCode, [string]$Mode = 'Command') {
    if ($OutputFormat -eq 'Json') {
        [Console]::Out.WriteLine((ConvertTo-Json -InputObject ([PSCustomObject]@{
            Version=$script:DingoVersion; Mode=$Mode; Success=$false; ExitCode=$ExitCode; Error=$Message
        }) -Depth 5))
    } else {
        [Console]::Error.WriteLine($Message)
    }
}

function Register-SettingHandler {
    param(
        [string]$Kind,
        [scriptblock]$GetScopes,
        [string]$ReadCommand,
        [string]$ApplyCommand,
        [hashtable]$RequiredCommands = @{}
    )
    if ([string]::IsNullOrWhiteSpace($Kind) -or -not $GetScopes -or -not $ReadCommand -or -not $ApplyCommand) { throw 'A setting handler is incomplete.' }
    if ($script:SettingHandlers.ContainsKey($Kind)) { throw "A setting handler named '$Kind' is already registered." }
    foreach ($command in @($ReadCommand,$ApplyCommand)) {
        if (-not (Get-Command $command -CommandType Function -ErrorAction SilentlyContinue)) { throw "Setting handler '$Kind' references unavailable function '$command'." }
    }
    $script:SettingHandlers[$Kind] = [PSCustomObject]@{
        Kind=$Kind; GetScopes=$GetScopes; Read=$ReadCommand; Apply=$ApplyCommand; RequiredCommands=$RequiredCommands
    }
}

function Get-SettingHandler([string]$Kind) {
    if (-not $script:SettingHandlers.ContainsKey($Kind)) { throw "No setting handler is registered for kind '$Kind'." }
    return $script:SettingHandlers[$Kind]
}

function Initialize-SettingHandlers {
    Register-SettingHandler 'Registry' { param($entries) @($entries | Select-Object -ExpandProperty Scope -Unique) } 'Get-RegistryKindState' 'Set-RegistryKindPart'
    Register-SettingHandler 'TimeZone' { param($entries) @('Machine') } 'Get-TimeZoneKindState' 'Set-TimeZoneKindPart' @{ Machine=@('Get-TimeZone','Set-TimeZone') }
    Register-SettingHandler 'Region' { param($entries) @('User') } 'Get-RegionKindState' 'Set-RegionKindPart' @{ User=@('Get-Culture','Set-Culture','Get-WinHomeLocation','Set-WinHomeLocation') }
    Register-SettingHandler 'Language' { param($entries) @('User','Machine') } 'Get-LanguageKindState' 'Set-LanguageKindPart' @{
        User=@('Get-WinUserLanguageList','New-WinUserLanguageList','Set-WinUserLanguageList','Get-WinUILanguageOverride','Set-WinUILanguageOverride')
        Machine=@('Get-WinSystemLocale','Set-WinSystemLocale','Get-SystemPreferredUILanguage','Set-SystemPreferredUILanguage','Get-InstalledLanguage','Install-Language')
    }
    # A machine-scope package needs the elevated worker; a per-user package must
    # stay in the signed-in account so it lands in the right profile.
    Register-SettingHandler 'Package' {
        param($entries)
        $tool = @($entries)[0]
        @(if ($tool -and $tool.Scope -eq 'user') { 'User' } else { 'Machine' })
    } 'Get-PackageKindState' 'Set-PackageKindPart'
    Register-SettingHandler 'ToolPath' { param($entries) @('Machine') } 'Get-ToolPathKindState' 'Set-ToolPathKindPart'
    Register-SettingHandler 'Shortcut' { param($entries) @('Machine') } 'Get-ShortcutKindState' 'Set-ShortcutKindPart'
    Register-SettingHandler 'TaskbarPin' { param($entries) @('Machine') } 'Get-TaskbarPinKindState' 'Set-TaskbarPinKindPart'
    # File types are a per-account choice, so this handler never needs elevation.
    Register-SettingHandler 'Association' { param($entries) @('User') } 'Get-AssociationKindState' 'Set-AssociationKindPart'
    Register-SettingHandler 'Terminal' { param($entries) @('User') } 'Get-TerminalKindState' 'Set-TerminalKindPart'
    Register-SettingHandler 'WidgetsPackage' { param($entries) @('User') } 'Get-WidgetsKindState' 'Set-WidgetsKindPart' @{ User=@('Get-AppxPackage','Remove-AppxPackage') }
    Register-SettingHandler 'M365CopilotPackage' { param($entries) @('User') } 'Get-M365CopilotKindState' 'Set-M365CopilotKindPart' @{ User=@('Get-AppxPackage','Remove-AppxPackage') }
    Register-SettingHandler 'FolderView'{ param($entries) @('User') } 'Get-FolderViewKindState' 'Set-FolderViewKindPart'
    Register-SettingHandler 'Service' { param($entries) @('Machine') } 'Get-ServiceKindState' 'Set-ServiceKindPart' @{ Machine=@('Get-Service','Set-Service') }
    Register-SettingHandler 'DefenderSample' { param($entries) @('Machine') } 'Get-DefenderSampleKindState' 'Set-DefenderSampleKindPart' @{ Machine=@('Get-MpPreference','Set-MpPreference') }
}

function Test-SettingPreflight($Setting) {
    $problems = New-Object System.Collections.ArrayList
    try {
        $handler = Get-SettingHandler $Setting.Kind
        foreach ($scope in @(& $handler.GetScopes $Setting.Entries)) {
            foreach ($command in @($handler.RequiredCommands[$scope])) {
                if ($command -and -not (Get-Command $command -ErrorAction SilentlyContinue)) { [void]$problems.Add("$scope requires unavailable command '$command'") }
            }
        }
        if ($Setting.Requirements.ContainsKey('RequiredCommands')) {
            foreach ($command in @($Setting.Requirements['RequiredCommands'])) {
                if ($command -and -not (Get-Command $command -ErrorAction SilentlyContinue)) { [void]$problems.Add("requires unavailable command '$command'") }
            }
        }
        if ($Setting.Requirements.ContainsKey('WingetRequired') -and [bool]$Setting.Requirements['WingetRequired']) {
            if (($Setting.CurrentState.Status -ne 'Preferred' -or $Setting.DesiredState -eq 'Update installed tool') -and -not (Get-WingetPath)) {
                # Dingo can install a missing winget, but only with administrator
                # rights. A card that runs elevated will have them; one that does
                # not is only blocked when this process does not have them either.
                if ($Setting.RequiresAdmin -or (Test-IsAdministrator)) {
                    Write-Log 'WARN' "winget is not on this computer. Dingo will install it before installing $($Setting.Name)."
                } else {
                    [void]$problems.Add('winget is not available, and Dingo needs administrator rights to install it')
                }
            }
        }
        if ($Setting.Kind -eq 'Package' -and $Setting.DesiredState -eq 'Update installed tool' -and
            -not (Find-InstalledTool @($Setting.Entries)[0])) {
            [void]$problems.Add('the tool is not installed; choose Install if missing to install it first')
        }
        if ($Setting.DesiredState -eq $Setting.PreferredState) {
            if ($Setting.Kind -eq 'ToolPath') {
                $expected = Get-ExpectedShims
                foreach ($name in @($expected.Keys)) {
                    Assert-DingoFileOwnership (Join-Path $script:ShimDirectory "$name.cmd") Shim
                }
            } elseif ($Setting.Kind -eq 'Shortcut') {
                $expected = Get-ExpectedShortcuts
                $folder = Get-ShortcutSettingFolder $Setting
                foreach ($name in @($expected.Keys)) {
                    Assert-DingoFileOwnership (Join-Path $folder ($name + '.lnk')) Shortcut
                }
            }
        }
        if ($Setting.Requirements.ContainsKey('Editions')) {
            $supportedEditions = @($Setting.Requirements['Editions'])
            try { $edition = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID -ErrorAction Stop).EditionID }
            catch { [void]$problems.Add("could not determine the Windows edition: $($_.Exception.Message)"); $edition = '' }
            if ($edition -and $edition -notin $supportedEditions) { [void]$problems.Add("Windows edition '$edition' is not supported") }
        }
        if ($Setting.Requirements.ContainsKey('MinimumBuild')) {
            $minimumBuild = [int]$Setting.Requirements['MinimumBuild']
            $build = [Environment]::OSVersion.Version.Build
            if ($build -lt $minimumBuild) { [void]$problems.Add("requires Windows build $minimumBuild or later (current build $build)") }
        }
        if ($Setting.CurrentState.Status -in @('Unknown','Error','Unavailable')) {
            $Setting.CurrentState = Get-SettingState $Setting
        }
        if ($Setting.CurrentState.Status -in @('Error','Unavailable')) {
            $detail = if ($Setting.CurrentState.Details) { $Setting.CurrentState.Details } else { $Setting.CurrentState.DisplayText }
            [void]$problems.Add("current state is not safely actionable: $detail")
        }
    } catch {
        [void]$problems.Add($_.Exception.Message)
    }
    [PSCustomObject]@{ Id=$Setting.Id; Available=($problems.Count -eq 0); Message=($problems -join '; ') }
}

function Test-PlanPreflight([array]$Selected) {
    return @($Selected | ForEach-Object { Test-SettingPreflight $_ })
}

# The tools folder has to be known before the cards are built, because a card's
# text and its state both name folders inside it.
[void](Initialize-DingoToolRoot)
[void](Initialize-DingoInstalledToolsMode)
Initialize-SettingHandlers
$script:Settings = Get-Settings
# The GUI shows this on the Tools tab. Command-line runs have no tab, so say it here.
if ($script:ToolCatalogWarning -and -not $WpfHost) { [Console]::Error.WriteLine($script:ToolCatalogWarning) }
# Same for the tools folder. The Options tab shows it in the window.
# A folder asked for on the command line is refused below instead, with one message.
if ($script:ToolRootWarning -and -not $WpfHost -and -not $ToolRoot) { [Console]::Error.WriteLine($script:ToolRootWarning) }

$unexpectedValues = @($script:UnexpectedArguments)
if ($unexpectedValues.Count) {
    $unexpectedText = @($unexpectedValues | ForEach-Object { "'$_'" }) -join ', '
    $message = "Unrecognised command-line option or argument: $unexpectedText"
    if ($OutputFormat -eq 'Json') {
        [Console]::Out.WriteLine((ConvertTo-Json -InputObject ([PSCustomObject]@{
            Version=$script:DingoVersion; Mode='Command'; Success=$false; ExitCode=2; Error=$message; Help=(Get-DingoHelpText)
        }) -Depth 5))
    } else {
        [Console]::Out.WriteLine($message)
        [Console]::Out.WriteLine('')
        [Console]::Out.WriteLine((Get-DingoHelpText))
    }
    exit 2
}

if ($Help) {
    [Console]::Out.WriteLine((Get-DingoHelpText))
    exit 0
}

if ($Version) { [Console]::Out.WriteLine("Dingo $script:DingoVersion"); exit 0 }

if ($RecoveryReport) {
    $report = @(Get-RecoveryReport (Join-Path $PSScriptRoot 'Logs'))
    if ($OutputFormat -eq 'Json') { [Console]::Out.WriteLine((ConvertTo-Json -InputObject $report -Depth 6)) }
    elseif ($report.Count) { [Console]::Out.WriteLine(($report | Format-List | Out-String).TrimEnd()) }
    else { [Console]::Out.WriteLine('No incomplete scope records found. This does not verify workstation state or installer completion.') }
    exit 0
}

if ($ListSettings) {
    $catalog = @($script:Settings | ForEach-Object {
        [PSCustomObject]@{ Id=$_.Id; Section=$_.Section; Name=$_.Name; Category=$_.Category; Kind=$_.Kind; Scope=$_.DisplayScope; RequiresAdmin=$_.RequiresAdmin; PreferredState=$_.PreferredState; Requirements=$_.Requirements }
    })
    if ($OutputFormat -eq 'Json') { [Console]::Out.WriteLine((ConvertTo-Json -InputObject $catalog -Depth 5)) }
    else { [Console]::Out.WriteLine(($catalog | Format-Table -AutoSize | Out-String -Width 220).TrimEnd()) }
    exit 0
}

if ($UpdateCheck) {
    # The window starts this hidden, so looking for newer versions never holds
    # up the window. It writes what it finds after every tool, so the cards can
    # change one by one. It only reads: nothing is installed or repaired.
    $script:LogFile = $WorkerLogPath
    try {
        if (-not $ResultPath) { throw 'The version check needs -ResultPath.' }
        $found = [ordered]@{}
        foreach ($tool in @(Get-ToolCatalog)) {
            if (-not (Find-InstalledTool $tool)) { continue }
            $status = Get-ToolUpdateStatus $tool
            Write-Log 'INFO' "Version check [$($tool.Id)] $($status.Status): installed '$($status.Installed)', latest '$($status.Latest)'. $($status.Message)"
            $found[$tool.Id] = $status
            Write-Utf8FileAtomically $ResultPath (ConvertTo-Json -InputObject ([PSCustomObject]@{ Complete=$false; Tools=[PSCustomObject]$found }) -Depth 5)
        }
        Write-Utf8FileAtomically $ResultPath (ConvertTo-Json -InputObject ([PSCustomObject]@{ Complete=$true; Tools=[PSCustomObject]$found }) -Depth 5)
        exit 0
    } catch {
        Write-Log 'ERROR' "The version check stopped: $($_.Exception.Message)"
        exit 1
    }
}

if ($ElevationBroker -and $EarlyLanguagePack) {
    # The same hand-off as an apply, for the display pack the window starts
    # early. Its only output is a status file, so a refused prompt goes there.
    try {
        $workerArguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -EarlyLanguagePack -LanguagePacks "{1}" -ResultPath "{2}" -WorkerLogPath "{3}"' -f $PSCommandPath,$LanguagePacks,$ResultPath,$WorkerLogPath
        $workerProcess = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $workerArguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
        if (-not $workerProcess) { throw 'Windows returned no process handle after administrator approval.' }
        exit $workerProcess.ExitCode
    } catch {
        Write-EarlyPackStatus $ResultPath 'Declined' '' "Administrator approval was cancelled or failed: $($_.Exception.Message)"
        exit 1
    }
}

if ($EarlyLanguagePack) {
    $script:LogFile = $WorkerLogPath
    $lock = $null
    try {
        if (-not (Test-IsAdministrator)) { throw 'The early display-pack process was not elevated.' }
        $candidates = @(([string]$LanguagePacks) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $candidates.Count) { throw 'No display-language pack was named.' }
        $createdNew = $false
        $lock = New-Object Threading.Mutex($false, (Get-EarlyPackLockName), [ref]$createdNew)
        $owned = $false
        try { $owned = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) {
            $lock.Dispose(); $lock = $null
            Write-Log 'INFO' 'Dingo is already installing a display pack, in Apply or an earlier early start, so this one did nothing.'
            Write-EarlyPackStatus $ResultPath 'Busy' '' 'Dingo is already installing a display pack, in Apply or an earlier early start.'
            exit 0
        }
        Write-Log 'INFO' "Early display-pack install started as $([Security.Principal.WindowsIdentity]::GetCurrent().Name) for $($candidates -join ', ')."
        Write-EarlyPackStatus $ResultPath 'Running' '' ''
        $source = Install-RequiredDisplayLanguagePack $candidates
        Write-Log 'INFO' "Early display-pack install finished; $source carries the interface."
        Write-EarlyPackStatus $ResultPath 'Done' $source ''
        exit 0
    } catch {
        Write-Log 'ERROR' "Early display-pack install failed: $($_.Exception.Message)"
        Write-EarlyPackStatus $ResultPath 'Failed' '' $_.Exception.Message
        exit 1
    } finally {
        if ($lock) { try { $lock.ReleaseMutex() } catch { }; $lock.Dispose() }
    }
}

if ($ElevationBroker) {
    try {
        # Installing somewhere other than the window asked for would be a quiet
        # surprise, so a folder that cannot be used stops the run instead.
        if ($script:ToolRootRejected) { throw $script:ToolRootRejectMessage }
        $workerArguments = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -MachineWorker -PlanPath "{1}" -ResultPath "{2}" -WorkerLogPath "{3}" -TargetUserSid "{4}" -ProgressPath "{5}" -CancelPath "{6}" -ToolRoot "{7}"' -f $PSCommandPath,$PlanPath,$ResultPath,$WorkerLogPath,$TargetUserSid,$ProgressPath,$CancelPath,$script:ActiveToolRoot
        $workerProcess = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $workerArguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ErrorAction Stop
        if (-not $workerProcess) { throw 'Windows returned no process handle after administrator approval.' }
        exit $workerProcess.ExitCode
    } catch {
        $message = "Administrator approval was cancelled or failed: $($_.Exception.Message)"
        Write-WorkerResults @((New-ApplyResult '*' @((New-OperationComponent 'Administrator approval' 'Failed' $message)) $message)) $ResultPath
        exit 1
    }
}

if ($FinalizeInternationalSettings) {
    $script:LogFile = $WorkerLogPath
    try {
        # A pending display-language change is committed while the user profile is
        # initialising. Apply custom formats afterwards so that commit cannot reset them.
        $isoSetting = Get-IsoTimeSetting
        $formatState = if ($FinalizeFormatState) { $FinalizeFormatState } else { [string]$isoSetting.PreferredState }
        if ($formatState -notin @($isoSetting.StateOptions)) { throw "'$formatState' is not a date and time format Dingo offers." }
        if ($FinalizeLogonSession -and $FinalizeLogonSession -eq (Get-LogonSessionSid)) {
            # Windows deleted the RunOnce value before it started this process.
            Register-InternationalSettingsFinalizer $formatState
            Write-Log 'INFO' 'The sign-in finalizer started in the same sign-in, because Explorer restarted. It waits for the next sign-in.'
            exit 0
        }
        Start-Sleep -Seconds 3
        foreach ($entry in $isoSetting.Entries) { Set-EntryValue $entry $formatState $isoSetting }
        Send-InternationalSettingChange
        Write-Log 'INFO' "One-time sign-in finalizer reapplied and verified the '$formatState' date and time formats."
        exit 0
    } catch {
        Write-Log 'ERROR' "One-time sign-in finalizer failed: $($_.Exception.ToString())"
        exit 1
    }
}

if ($SelfTest) {
    # Tools.json may add tools, so the total is the fixed settings plus the catalog.
    $expectedSettingCount = 37 + @(Get-ToolCatalog).Count + @(Get-ToolCatalog | Where-Object { @($_.Associations).Count }).Count
    if ($script:Settings.Count -ne $expectedSettingCount) { throw "Expected $expectedSettingCount settings, found $($script:Settings.Count)." }
    foreach ($workerHelper in @('Test-DisplayLanguagePackInstalled','Install-DisplayLanguagePack','Write-Utf8FileAtomically','New-ApplyResult','New-OperationComponent')) {
        if (-not (Get-Command $workerHelper -CommandType Function -ErrorAction SilentlyContinue)) { throw "Elevated-worker helper is unavailable: $workerHelper" }
    }
    $selfTestTokens = $null; $selfTestErrors = $null
    $selfTestAst = [Management.Automation.Language.Parser]::ParseFile($PSCommandPath,[ref]$selfTestTokens,[ref]$selfTestErrors)
    if ($selfTestAst.Extent.Text -notmatch 'CmdletBinding\s*\(\s*PositionalBinding\s*=\s*\$false\s*\)' -or $selfTestAst.Extent.Text -notmatch 'ValueFromRemainingArguments\s*=\s*\$true') {
        throw 'Command-line parsing must reject stray positional and unknown arguments through the Dingo help path.'
    }
    $helpText = Get-DingoHelpText
    foreach ($helpTopic in @('-Apply','-ListSettings','-Include tweaks','-Include tools','-Include tweaks,tools')) {
        if ($helpText -notmatch [regex]::Escape($helpTopic)) { throw "The command-line help text does not cover '$helpTopic'." }
    }
    if ($helpText -notmatch 'installs no\s+tools') { throw 'The command-line help text does not say that a bare -Apply installs no tools.' }
    # -ApplyPreferred was the name up to 0.7.7. Dropping the alias would break
    # every existing script and shortcut, so the self test holds on to it.
    if ($selfTestAst.Extent.Text -notmatch "Alias\('ApplyPreferred'\)") { throw 'The -ApplyPreferred compatibility alias is missing from the -Apply parameter.' }
    # The default is a trap if it is undocumented, so the help must state it.
    if ($helpText -notmatch 'Without -Include') { throw 'The command-line help text does not state what a bare apply does.' }
    $launcherAst = $selfTestAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Start-AdministratorChanges' },$true)
    $launcherStart = if ($launcherAst) { $launcherAst.Find({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process' },$true) } else { $null }
    if (-not $launcherStart) { throw 'The asynchronous elevated-worker launcher does not start a process.' }
    if ($launcherAst.Extent.Text -notmatch '-ElevationBroker' -or $launcherAst.Extent.Text -match '-Verb\s+RunAs') { throw 'The WPF launcher must delegate UAC to the non-WPF elevation broker.' }
    $duplicates = $script:Settings | Group-Object Id | Where-Object Count -gt 1
    if ($duplicates) { throw "Duplicate IDs: $($duplicates.Name -join ', ')" }
    if ($script:SettingHandlers.Count -ne 15) { throw "Expected 15 setting handlers, found $($script:SettingHandlers.Count)." }
    foreach ($setting in $script:Settings) { [void](Get-SettingHandler $setting.Kind) }
    foreach ($dispatcherName in @('Get-SettingState','Set-SettingPart')) {
        $dispatcherAst = $selfTestAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $dispatcherName },$true)
        if (-not $dispatcherAst -or $dispatcherAst.Extent.Text -match '\bswitch\s*\(') { throw "The $dispatcherName dispatcher is not using the handler registry." }
    }
    if ($script:Settings | Where-Object { $_.DesiredState -notin $_.StateOptions }) { throw 'A desired state is absent from its options.' }
    if ($script:Settings | Where-Object { $_.CurrentState.Status -ne 'Unknown' -or -not $_.CurrentState.DisplayText }) { throw 'A setting has an invalid initial structured state.' }
    $stateContract = New-StateResult 'Error' 'Could not read this setting' 'test error'
    if ($stateContract.Status -ne 'Error' -or $stateContract.Details -ne 'test error') { throw 'The structured state contract is invalid.' }
    $partialContract = New-ApplyResult 'contract-test' @(
        (New-OperationComponent 'first' 'Succeeded' 'ok'),
        (New-OperationComponent 'second' 'Failed' 'test failure')
    ) 'test'
    if ($partialContract.Outcome -ne 'PartiallyApplied' -or $partialContract.Success -or $partialContract.Components.Count -ne 2) { throw 'The structured apply-result contract is invalid.' }
    $bingSetting = $script:Settings | Where-Object Id -eq 'start-bing'
    if ($bingSetting.DisplayScope -ne 'User' -or -not $bingSetting.RequiresAdmin) { throw 'Bing search must remain an account setting while requesting elevation for its protected policy value.' }
    $widgetsSetting = $script:Settings | Where-Object Id -eq 'widgets'
    if ($widgetsSetting.DisplayScope -ne 'User' -or $widgetsSetting.RequiresAdmin -or -not (Test-SettingHasScope $widgetsSetting 'User')) {
        throw 'Widgets must remain a current-account setting that does not request administrator approval.'
    }
    $preflightMock = $widgetsSetting.PSObject.Copy()
    $preflightMock.Requirements = @{ RequiredCommands=@('Dingo-Definitely-Missing-Command') }
    $preflightResult = Test-SettingPreflight $preflightMock
    if ($preflightResult.Available -or $preflightResult.Message -notmatch 'Dingo-Definitely-Missing-Command') { throw 'Preflight did not reject an unavailable required command.' }
    $quickSelection = @(Resolve-QuickApplySettings $script:Settings @('WIDGETS,time-zone') @('time-zone'))
    if ($quickSelection.Count -ne 1 -or $quickSelection[0].Id -ne 'widgets') { throw 'Quick-apply include/exclude filtering is invalid.' }
    $unknownRejected = $false
    try { [void](Resolve-QuickApplySettings $script:Settings @('not-a-setting') @()) } catch { $unknownRejected = $true }
    if (-not $unknownRejected) { throw 'Quick apply did not reject an unknown setting ID.' }
    $guiApplyAst = $selfTestAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Complete-ApplyChanges' },$true)
    $sharedApplyCall = if ($guiApplyAst) { $guiApplyAst.Find({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-SettingChange' },$true) } else { $null }
    if (-not $sharedApplyCall) { throw 'The GUI is not using the shared setting-application core.' }
    # Every self-test must stay runnable where all processes are elevated, such as
    # Windows Sandbox. Only the real GUI is refused there.
    # Match on the condition, not the body. Searching the body would find this
    # self-test block itself, because the message text appears here too.
    $allConditions = @($selfTestAst.FindAll({ param($node) $node -is [Management.Automation.Language.IfStatementAst] },$true) |
        ForEach-Object { $_.Clauses[0].Item1.Extent.Text })
    $guardCondition = @($allConditions | Where-Object { $_ -match 'Test-IsAdministrator' -and $_ -match 'UiSelfTest' })
    if ($guardCondition.Count -ne 1 -or $guardCondition[0] -notmatch '-not\s+\$UiSelfTest') {
        throw 'The elevated-start guard must let the UI self-test through.'
    }
    # A dry run makes no changes, so it must stay usable where every process is
    # elevated. Only real changes are refused there.
    $dryRunGuard = @($allConditions | Where-Object { $_ -match 'Test-IsAdministrator' -and $_ -match 'WhatIf' })
    if ($dryRunGuard.Count -ne 1 -or $dryRunGuard[0] -notmatch '-not\s+\$WhatIf') {
        throw 'The elevated-start guard must let a dry run through.'
    }
    $launcherPath = Join-Path $PSScriptRoot 'Start-Dingo.cmd'
    if (-not (Test-Path -LiteralPath $launcherPath) -or (Get-Content -LiteralPath $launcherPath -Raw) -notmatch '%\*') { throw 'Start-Dingo.cmd does not forward command-line arguments.' }
    $updateSetting = $script:Settings | Where-Object Id -eq 'windows-update'
    $requiredUpdatePolicies = @{
        NoAutoUpdate=1; NoAutoRebootWithLoggedOnUsers=1
        SetComplianceDeadlineForQU=0; SetComplianceDeadlineForFU=0
        SetUpdateNotificationLevel=1; UpdateNotificationLevel=2
        NoUpdateNotificationsDuringActiveHours=0
    }
    if (-not $updateSetting -or $updateSetting.DisplayScope -ne 'System' -or -not $updateSetting.RequiresAdmin) { throw 'The automatic updates setting must be a computer-wide policy that requests elevation.' }
    if (-not @($updateSetting.Requirements.Editions).Count) { throw 'The automatic updates setting must declare its supported Windows editions.' }
    foreach ($policyName in $requiredUpdatePolicies.Keys) {
        $entry = $updateSetting.Entries | Where-Object Name -eq $policyName | Select-Object -First 1
        if (-not $entry -or $entry.Scope -ne 'Machine' -or [int]$entry.Preferred -ne [int]$requiredUpdatePolicies[$policyName] -or $entry.Alternate -ne $script:RemoveValue) {
            throw "The automatic updates policy '$policyName' is absent, weakened, or not reversible."
        }
    }
    $protocolPath = Join-Path $env:TEMP ("Dingo-protocol-test-{0}.json" -f [Guid]::NewGuid().ToString('N'))
    $atomicPath = Join-Path $env:TEMP ("Dingo-atomic-test-{0}.txt" -f [Guid]::NewGuid().ToString('N'))
    $atomicBackup = "$atomicPath.backup"
    try {
        Write-Utf8FileAtomically $atomicPath 'before'
        Write-Utf8FileAtomically $atomicPath 'after' $atomicBackup
        if ((Get-Content -LiteralPath $atomicPath -Raw) -ne 'after' -or (Get-Content -LiteralPath $atomicBackup -Raw) -ne 'before') { throw 'Atomic replacement or backup verification failed.' }
        [IO.File]::WriteAllText($protocolPath, 'stale', (New-Object Text.UTF8Encoding($false)))
        Write-WorkerResults @(
            (New-ApplyResult 'one' @((New-OperationComponent 'Whole computer' 'Succeeded' 'ok')) 'ok'),
            $partialContract
        ) $protocolPath
        $protocolResults = @(ConvertFrom-JsonList (Get-Content -LiteralPath $protocolPath -Raw))
        if ($protocolResults.Count -ne 2) { throw "The multi-setting administrator result protocol returned $($protocolResults.Count) result(s): $(Get-Content -LiteralPath $protocolPath -Raw)" }
        if ($protocolResults[1].Outcome -ne 'PartiallyApplied' -or @($protocolResults[1].Components).Count -ne 2) { throw 'The administrator protocol did not preserve structured component results.' }
    } finally {
        Remove-Item -LiteralPath $protocolPath,$atomicPath,$atomicBackup -Force -ErrorAction SilentlyContinue
    }
    # Windows Terminal ships JSONC. Windows PowerShell 5.1 rejects comments and
    # trailing commas, so prove the tolerant reader handles them without damaging
    # the // inside a URL or an escaped quote inside a string.
    $jsonCases = @(
        @{ Name='line comment'; Text=("{`n // note`n `"a`": 1 }"); Check={ param($o) $o.a -eq 1 } },
        @{ Name='block comment'; Text='{ /* note */ "a": 1 }'; Check={ param($o) $o.a -eq 1 } },
        @{ Name='trailing comma in object'; Text='{ "a": 1, }'; Check={ param($o) $o.a -eq 1 } },
        @{ Name='trailing comma in array'; Text='{ "a": [1,2,] }'; Check={ param($o) $o.a.Count -eq 2 } },
        @{ Name='url is not a comment'; Text='{ "a": "https://aka.ms/x" }'; Check={ param($o) $o.a -eq 'https://aka.ms/x' } },
        @{ Name='escaped quote is not a delimiter'; Text='{ "a": "say \"//\" here", "b": 2 }'; Check={ param($o) $o.b -eq 2 -and $o.a -eq 'say "//" here' } },
        @{ Name='comment marker inside a string survives'; Text='{ "a": "/* keep */" }'; Check={ param($o) $o.a -eq '/* keep */' } }
    )
    foreach ($jsonCase in $jsonCases) {
        $decoded = try { ConvertTo-StrictJson $jsonCase.Text | ConvertFrom-Json -ErrorAction Stop } catch { throw "JSONC case '$($jsonCase.Name)' did not parse: $($_.Exception.Message)" }
        if (-not (& $jsonCase.Check $decoded)) { throw "JSONC case '$($jsonCase.Name)' parsed to the wrong value." }
    }
    $keepTestDirectory = Join-Path $env:TEMP ("Dingo-keep-test-{0}" -f [Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $keepTestDirectory -Force | Out-Null
        foreach ($ordinal in 1..5) {
            $keepTestFile = Join-Path $keepTestDirectory "sample$ordinal.log"
            [IO.File]::WriteAllText($keepTestFile, 'x', (New-Object Text.UTF8Encoding($false)))
            [IO.File]::SetLastWriteTime($keepTestFile, (Get-Date).AddMinutes(-$ordinal))
        }
        Remove-SupersededFiles $keepTestDirectory '*.log' 2
        $kept = @(Get-ChildItem -LiteralPath $keepTestDirectory -Filter '*.log' -File | Select-Object -ExpandProperty Name | Sort-Object)
        if ($kept.Count -ne 2 -or $kept[0] -ne 'sample1.log' -or $kept[1] -ne 'sample2.log') {
            throw "File retention kept the wrong set: $($kept -join ', ')"
        }
    } finally {
        Remove-Item -LiteralPath $keepTestDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ((Get-Command Remove-WidgetsPackages).Definition -match "Get-Process[^`n]*\*Widget\*") { throw 'Widgets process termination must not use a wildcard name match.' }
    # The Edge search setting must use ManagedSearchEngines, which is not a
    # protected policy, and must clear the protected DefaultSearchProvider*
    # values because they suppress it.
    $searchSetting = $script:Settings | Where-Object Id -eq 'edge-search-engines' | Select-Object -First 1
    if (-not $searchSetting) { throw 'The Edge search-engines setting is missing.' }
    $managedEntry = $searchSetting.Entries | Where-Object Name -eq 'ManagedSearchEngines' | Select-Object -First 1
    if (-not $managedEntry -or $managedEntry.Path -notmatch '\\Recommended$') {
        throw 'ManagedSearchEngines must be written to the Recommended key so an analyst can still change engines.'
    }
    $engineList = $managedEntry.Preferred | ConvertFrom-Json -ErrorAction Stop
    $engineNames = @($engineList | ForEach-Object { [string]$_.name })
    if ($engineNames -notcontains 'Google' -or $engineNames -notcontains 'DuckDuckGo') { throw 'The engine list must offer Google and DuckDuckGo.' }
    if ($engineNames -contains 'Bing') { throw 'Bing must not appear in the engine list.' }
    # Edge rejects the whole policy if a non-default entry carries is_default.
    $defaultEntries = @($engineList | Where-Object { $_.PSObject.Properties['is_default'] })
    if ($defaultEntries.Count -ne 1 -or -not $defaultEntries[0].is_default -or $defaultEntries[0].name -ne 'DuckDuckGo') {
        throw 'Exactly one engine may carry is_default, it must be true, and it must be DuckDuckGo.'
    }
    foreach ($suppressor in @('DefaultSearchProviderEnabled','DefaultSearchProviderSearchURL')) {
        $entry = $searchSetting.Entries | Where-Object Name -eq $suppressor | Select-Object -First 1
        if (-not $entry -or $entry.Preferred -ne $script:RemoveValue) {
            throw "'$suppressor' must be removed by the preferred state; it suppresses ManagedSearchEngines."
        }
    }
    # The Edge debloat setting must be fully reversible and must include the
    # three NewTabPage values, which are the ones that remove the news feed,
    # weather, and background images.
    $debloatSetting = $script:Settings | Where-Object Id -eq 'edge-debloat' | Select-Object -First 1
    if (-not $debloatSetting) { throw 'The Edge debloat setting is missing.' }
    $requiredDebloat = @{
        NewTabPageContentEnabled=0; NewTabPageAllowedBackgroundTypes=3; NewTabPageQuickLinksEnabled=0
        EdgeCollectionsEnabled=0; EdgeShoppingAssistantEnabled=0; ShowMicrosoftRewards=0
        MicrosoftEdgeInsiderPromotionEnabled=0; DefaultBrowserSettingsCampaignEnabled=0
        UserFeedbackAllowed=0; AlternateErrorPagesEnabled=0
        EdgeAssetDeliveryServiceEnabled=0; DiagnosticData=0; ConfigureDoNotTrack=1
        CreateDesktopShortcutDefault=0
    }
    foreach ($valueName in $requiredDebloat.Keys) {
        $entry = $debloatSetting.Entries | Where-Object Name -eq $valueName | Select-Object -First 1
        if (-not $entry) { throw "The Edge debloat setting is missing '$valueName'." }
        if ([int]$entry.Preferred -ne [int]$requiredDebloat[$valueName]) { throw "'$valueName' has the wrong preferred value." }
    }
    foreach ($retiredPolicy in @('WalletDonationEnabled','WebWidgetAllowed')) {
        $entry = $debloatSetting.Entries | Where-Object Name -eq $retiredPolicy | Select-Object -First 1
        if (-not $entry -or $entry.Preferred -ne $script:RemoveValue -or $entry.Alternate -ne $script:RemoveValue) {
            throw "Retired Edge policy '$retiredPolicy' must be removed for either card choice."
        }
    }
    if (-not ($debloatSetting.Entries | Where-Object { $_.Path -match 'ExtensionInstallBlocklist$' })) {
        throw 'The Edge debloat setting must block the Copilot Discover Chat extension.'
    }
    # Every entry must be removable, or the setting could not be undone.
    foreach ($entry in $debloatSetting.Entries) {
        if ($entry.Alternate -ne $script:RemoveValue) { throw "Debloat entry '$($entry.Name)' is not reversible." }
        if ($entry.Scope -ne 'Machine') { throw "Debloat entry '$($entry.Name)' must be a computer-wide policy." }
    }
    if (-not $debloatSetting.CanChoose) { throw 'The Edge debloat setting must be reversible from the card.' }

    # Check managed-device caveats independently of the update-policy caveat.
    $savedManagedState = $script:DeviceIsManaged
    try {
        $advisoryMock = $searchSetting.PSObject.Copy()
        $advisoryMock.Requirements = @{ ManagedDevice=$true }
        $script:DeviceIsManaged = $false
        if ((Get-SettingAdvisory $advisoryMock) -notmatch 'ignores it') { throw 'An unmanaged device must produce a caveat.' }
        if (-not (Test-SettingPreflight $advisoryMock).Available) { throw 'A caveat must never fail preflight.' }
        $script:DeviceIsManaged = $true
        if (Get-SettingAdvisory $advisoryMock) { throw 'A managed device must produce no caveat.' }
        $script:DeviceIsManaged = $false
        # A tool caveat depends on what this machine has installed, so those are
        # checked separately below rather than asserted to be absent.
        foreach ($shipped in @($script:Settings | Where-Object { -not $_.Requirements.ContainsKey('RequiredTools') -or -not @($_.Requirements['RequiredTools']).Count })) {
            if ($shipped.Id -eq 'windows-update') {
                if ((Get-SettingAdvisory $shipped) -notmatch 'not verified') { throw 'Update configuration must disclose its verification limit.' }
            } elseif (Test-SettingNeedsLanguageDownload $shipped) {
                # Whether a display pack is already on this computer is a fact
                # about the machine, not about Dingo. A workstation usually has
                # the pack and gets no caveat; a fresh build agent has none and
                # must get one. So the words are checked rather than the absence,
                # which is the same treatment a tool caveat already gets below.
                if ((Get-SettingAdvisory $shipped) -notmatch 'Windows Update') {
                    throw "Setting '$($shipped.Id)' needs a language download but does not say so."
                }
                if (-not (Test-SettingPreflight $shipped).Available) { throw 'A language download caveat must never fail preflight.' }
            } elseif (Get-SettingAdvisory $shipped) { throw "Setting '$($shipped.Id)' carries an unexpected caveat." }
        }
        # A tool that needs another tool must say so when that one is absent, and
        # must stay silent when it is present. Neither may fail preflight.
        $dependentMock = ($script:Settings | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1).PSObject.Copy()
        $dependentMock.Requirements = @{ RequiredTools = @('tool-definitely-not-in-the-catalog') }
        if ((Get-SettingAdvisory $dependentMock) -notmatch 'will not start') { throw 'A tool with a missing dependency must produce a caveat.' }
        # The same tool, with that dependency in the same run. Dingo installs the
        # runtime first, so telling the person to select it would be wrong.
        $savedPlanned = @(Get-Variable -Name PlannedSettingIds -Scope Script -ErrorAction SilentlyContinue | ForEach-Object { $_.Value })
        try {
            $script:PlannedSettingIds = @('tool-definitely-not-in-the-catalog')
            if (Get-SettingAdvisory $dependentMock) { throw 'A dependency that is in the same run must produce no caveat.' }
            $script:PlannedSettingIds = @('something-else-entirely')
            if ((Get-SettingAdvisory $dependentMock) -notmatch 'will not start') { throw 'A dependency left out of the run must still produce a caveat.' }
        } finally { $script:PlannedSettingIds = $savedPlanned }
        if (-not (Test-SettingPreflight $dependentMock).Available) { throw 'A dependency caveat must never fail preflight.' }
        $dependentMock.Requirements = @{ RequiredTools = @() }
        if (Get-SettingAdvisory $dependentMock) { throw 'A tool with no dependencies must produce no caveat.' }
        $ezRequires = @(($script:Settings | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1).Requirements['RequiredTools'])
        if ($ezRequires -notcontains 'tool-dotnet-desktop-10') { throw "Eric Zimmerman's tools must declare the .NET runtime they need." }
    } finally {
        $script:DeviceIsManaged = $savedManagedState
    }
    # Tool cards offer an explicit update action, but never uninstall.
    $builtInTools = @(Get-BuiltInToolCatalog | ForEach-Object { ConvertTo-ToolDefinition $_ })
    foreach ($expectedId in @('tool-7zip','tool-notepadplusplus','tool-ripgrep','tool-sqlitebrowser','tool-eztools','tool-dotnet-desktop-9','tool-dotnet-desktop-10','tool-memprocfs','tool-volatility3','tool-volatility2','tool-hayabusa','tool-velociraptor','tool-duckdb','tool-uv','tool-librewolf','tool-git','tool-gh')) {
        if (@($builtInTools | Where-Object Id -eq $expectedId).Count -ne 1) { throw "The built-in tool catalog is missing '$expectedId'." }
    }
    # The tools that come straight from a GitHub release. Each one must name a
    # repository rather than an address, must ask for a zip, must unpack inside
    # the tools folder, and must offer its program to the PATH card.
    foreach ($releaseId in @('tool-memprocfs','tool-volatility3','tool-volatility2','tool-hayabusa','tool-velociraptor','tool-duckdb','tool-azcopy')) {
        $releaseTool = $builtInTools | Where-Object Id -eq $releaseId | Select-Object -First 1
        if ($releaseTool.InstallKind -ne 'github-release') { throw "'$releaseId' must use the github-release install kind." }
        if ($releaseTool.Url) { throw "'$releaseId' must not name a download address; Dingo builds it from the repository." }
        if ($releaseTool.Repo -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "'$releaseId' must name a GitHub repository as owner/name." }
        if ($releaseTool.AssetPattern -notlike '*.zip' -and -not ($releaseTool.AssetPattern -like '*.gz' -and $releaseTool.FileName)) { throw "'$releaseId' must ask for a zip file, or a .gz file with a fileName." }
        if ($releaseTool.Dest -notlike "$($script:ToolRootToken)\*") { throw "'$releaseId' must unpack inside the tools folder." }
        if ($releaseTool.Scope -ne 'machine') { throw "Writing to the tools folder needs administrator approval, so '$releaseId' must be machine scope." }
        if (-not $releaseTool.Shims -or $releaseTool.Shims.From -notlike "$($script:ToolRootToken)/*") { throw "'$releaseId' must offer its command-line program from the tools folder." }
        $releaseSetting = $script:Settings | Where-Object Id -eq $releaseId | Select-Object -First 1
        if (-not $releaseSetting) { throw "'$releaseId' produced no card." }
        if (-not $releaseSetting.RequiresAdmin) { throw "'$releaseId' must request administrator approval." }
        if ([bool]$releaseSetting.Requirements['WingetRequired']) { throw "A release download must not be blocked by a missing winget." }
    }
    # AzCopy wraps its program in a versioned folder. Without stripping it, each
    # update would add a second azcopy.exe beside the first.
    $azcopyTool = $builtInTools | Where-Object Id -eq 'tool-azcopy' | Select-Object -First 1
    if (-not $azcopyTool.StripRoot) { throw 'AzCopy must drop the versioned folder, or its launcher breaks on every update.' }
    if ((Get-Command Install-GitHubReleasePackage).Definition -notmatch 'StripRootFolder:\$Tool\.StripRoot') { throw 'A release download must honour stripRoot.' }
    # Hayabusa stamps its version into the program name, so its launcher is named
    # by hand. Every other tool takes the name from the file.
    $hayabusaTool = $builtInTools | Where-Object Id -eq 'tool-hayabusa' | Select-Object -First 1
    if ($hayabusaTool.Shims.Name -ne 'hayabusa') { throw 'The Hayabusa launcher must be called hayabusa.' }
    if ((($builtInTools | Where-Object Id -eq 'tool-duckdb' | Select-Object -First 1).Shims.Name)) { throw 'DuckDB names its own launcher, so no override is needed.' }
    # Volatility 2 must not take vol, which belongs to Volatility 3.
    $vol2Tool = $builtInTools | Where-Object Id -eq 'tool-volatility2' | Select-Object -First 1
    if ($vol2Tool.Shims.Name -ne 'vol2') { throw 'The Volatility 2 launcher must be called vol2.' }
    if (-not $vol2Tool.StripRoot) { throw 'Volatility 2 must drop the versioned folder, or its launcher moves.' }
    # Velociraptor ships one .gz program whose name carries the version, so it
    # is unpacked to one steady name, and the -legacy build is never taken.
    $veloTool = $builtInTools | Where-Object Id -eq 'tool-velociraptor' | Select-Object -First 1
    if ($veloTool.FileName -ne 'velociraptor.exe') { throw 'Velociraptor must unpack to velociraptor.exe.' }
    if ('velociraptor-v0.77.3-windows-amd64.exe.gz' -notlike $veloTool.AssetPattern) { throw 'Velociraptor must match the Windows AMD64 program.' }
    foreach ($otherAsset in @('velociraptor-v0.77.3-windows-amd64-legacy.exe.gz','velociraptor-v0.77.3-windows-amd64.msi','velociraptor-v0.77.3-windows-arm64.exe.gz','velociraptor-v0.77.3-windows-amd64.exe.sig')) {
        if ($otherAsset -like $veloTool.AssetPattern) { throw "Velociraptor must not match $otherAsset." }
    }
    # DuckDB 2.0 renamed its zip from duckdb_cli-... to duckdb-cli-...
    $duckTool = $builtInTools | Where-Object Id -eq 'tool-duckdb' | Select-Object -First 1
    foreach ($duckAsset in @('duckdb_cli-windows-amd64.zip','duckdb-cli-windows-amd64.zip')) {
        if ($duckAsset -notlike $duckTool.AssetPattern) { throw "DuckDB must match $duckAsset." }
    }
    foreach ($otherAsset in @('duckdb-cli-windows-arm64.zip','duckdb-cli-windows-amd64.tar.gz','duckdb-shared-libs-windows-amd64.tar.gz','libduckdb-windows-amd64.zip')) {
        if ($otherAsset -like $duckTool.AssetPattern) { throw "DuckDB must not match $otherAsset." }
    }
    if ((Get-Command Install-GitHubReleasePackage).Definition -notmatch 'Expand-DingoGzipFile \$archivePath \$destination \$Tool\.FileName') { throw 'A .gz release download must unpack to the catalog fileName.' }
    # A .gz release needs a fileName, and a zip release must not carry one.
    foreach ($badGz in @(
        [PSCustomObject]@{ id='tool-test-gz'; name='Test'; install=[PSCustomObject]@{ kind='github-release'; repo='a/b'; assetPattern='t-*.exe.gz'; dest='%DINGO_TOOL_ROOT%\T' }; detect=@([PSCustomObject]@{ kind='file'; path='C:/t.exe' }) },
        [PSCustomObject]@{ id='tool-test-gz'; name='Test'; install=[PSCustomObject]@{ kind='github-release'; repo='a/b'; assetPattern='t-*.exe.gz'; fileName='..\t.exe'; dest='%DINGO_TOOL_ROOT%\T' }; detect=@([PSCustomObject]@{ kind='file'; path='C:/t.exe' }) },
        [PSCustomObject]@{ id='tool-test-gz'; name='Test'; install=[PSCustomObject]@{ kind='github-release'; repo='a/b'; assetPattern='t-*.zip'; fileName='t.exe'; dest='%DINGO_TOOL_ROOT%\T' }; detect=@([PSCustomObject]@{ kind='file'; path='C:/t.exe' }) }
    )) {
        $refused = $false
        try { [void](ConvertTo-ToolDefinition $badGz) } catch { $refused = $true }
        if (-not $refused) { throw "A release entry with assetPattern '$($badGz.install.assetPattern)' and fileName '$($badGz.install.fileName)' was accepted." }
    }
    # An archive must never write outside the folder it was told to fill.
    $zipTestRoot = Join-Path $env:TEMP ("Dingo-zip-test-{0}" -f [Guid]::NewGuid().ToString('N'))
    try {
        Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        New-Item -ItemType Directory -Path $zipTestRoot -Force -ErrorAction Stop | Out-Null
        $goodZip = Join-Path $zipTestRoot 'good.zip'
        $escapeZip = Join-Path $zipTestRoot 'escape.zip'
        foreach ($case in @(
            [PSCustomObject]@{ Path=$goodZip; Entry='inner/tool.txt' },
            [PSCustomObject]@{ Path=$escapeZip; Entry='../escaped.txt' }
        )) {
            $archive = [IO.Compression.ZipFile]::Open($case.Path, [IO.Compression.ZipArchiveMode]::Create)
            try {
                $writer = New-Object IO.StreamWriter (($archive.CreateEntry($case.Entry)).Open())
                try { $writer.Write('dingo') } finally { $writer.Dispose() }
            } finally { $archive.Dispose() }
        }
        $unpackRoot = Join-Path $zipTestRoot 'unpack'
        New-Item -ItemType Directory -Path $unpackRoot -Force -ErrorAction Stop | Out-Null
        if ((Expand-DingoZipArchive $goodZip $unpackRoot) -ne 1) { throw 'A plain archive did not unpack one file.' }
        if (-not (Test-Path -LiteralPath (Join-Path $unpackRoot 'inner\tool.txt') -PathType Leaf)) { throw 'A plain archive did not land where it was told.' }
        # Unpacking the same archive again must overwrite rather than fail.
        if ((Expand-DingoZipArchive $goodZip $unpackRoot) -ne 1) { throw 'Unpacking the same archive twice must overwrite.' }
        $escapeRefused = $false
        try { [void](Expand-DingoZipArchive $escapeZip $unpackRoot) } catch { $escapeRefused = $true }
        if (-not $escapeRefused) { throw 'An archive entry pointing outside the folder was accepted.' }
        if (Test-Path -LiteralPath (Join-Path $zipTestRoot 'escaped.txt')) { throw 'An archive entry escaped the folder it was given.' }
        # A .gz file becomes the one file the catalog names, and again must
        # overwrite on a second run.
        $gzPath = Join-Path $zipTestRoot 'tool-v1.2.3.exe.gz'
        $gzOut = [IO.File]::Create($gzPath)
        try {
            $gzWriter = New-Object IO.Compression.GZipStream($gzOut, [IO.Compression.CompressionMode]::Compress)
            try { $gzBytes = [Text.Encoding]::ASCII.GetBytes('dingo-gz'); $gzWriter.Write($gzBytes, 0, $gzBytes.Length) } finally { $gzWriter.Dispose() }
        } finally { $gzOut.Dispose() }
        foreach ($pass in 1..2) {
            if ((Expand-DingoGzipFile $gzPath $unpackRoot 'tool.exe') -ne 1) { throw 'A .gz file did not unpack one file.' }
        }
        if ([IO.File]::ReadAllText((Join-Path $unpackRoot 'tool.exe')) -ne 'dingo-gz') { throw 'A .gz file did not unpack to the name it was given.' }
        if (@(Get-ChildItem -LiteralPath $unpackRoot -Filter '*.dingo-unpack-*' -Force).Count) { throw 'Unpacking a .gz file left its staged copy behind.' }
        foreach ($badName in @('..\escaped.exe','..','')) {
            $refused = $false
            try { [void](Expand-DingoGzipFile $gzPath $unpackRoot $badName) } catch { $refused = $true }
            if (-not $refused) { throw "A .gz file was unpacked to the name '$badName'." }
        }
        $refused = $false
        try { [void](Expand-DingoGzipFile $goodZip $unpackRoot 'notgz.exe') } catch { $refused = $true }
        if (-not $refused -or (Test-Path -LiteralPath (Join-Path $unpackRoot 'notgz.exe'))) { throw 'A file that is not .gz was unpacked as one.' }
    } finally {
        Remove-Item -LiteralPath $zipTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $toolSettings = @($script:Settings | Where-Object Kind -eq 'Package')
    if ($toolSettings.Count -ne @(Get-ToolCatalog).Count) { throw "Every catalog tool must become a setting; found $($toolSettings.Count)." }
    foreach ($toolSetting in $toolSettings) {
        if ($toolSetting.Tab -ne 'Install tools') { throw "Tool '$($toolSetting.Id)' must sit on the Install tools tab." }
        if ($toolSetting.StateOptions.Count -ne 2 -or $toolSetting.StateOptions -notcontains 'Update installed tool' -or $toolSetting.AlternateState) {
            throw "Tool '$($toolSetting.Id)' must offer install and explicit update, with no uninstall option."
        }
        if ($toolSetting.DefaultState -ne 'Not installed') { throw "Tool '$($toolSetting.Id)' must report 'Not installed' as the untouched state." }
        if (@($toolSetting.Entries).Count -ne 1) { throw "Tool '$($toolSetting.Id)' must carry exactly one tool definition." }
    }
    # Scope decides elevation, so prove both directions with stand-in settings.
    $scopeProbe = @{
        user = (New-Setting 'tool-scope-user' 'Tools' 'User scope' 'probe' 'Installed' $null 'Package' @(($builtInTools | Where-Object Scope -eq 'user' | Select-Object -First 1)) $false $false @{} 'Tools' 'Not installed')
        machine = (New-Setting 'tool-scope-machine' 'Tools' 'Machine scope' 'probe' 'Installed' $null 'Package' @(($builtInTools | Where-Object Scope -eq 'machine' | Select-Object -First 1)) $false $false @{} 'Tools' 'Not installed')
    }
    if ($scopeProbe.user.RequiresAdmin -or -not (Test-SettingHasScope $scopeProbe.user 'User')) {
        throw 'A per-user package must stay in the signed-in account and must not request administrator approval.'
    }
    if (-not $scopeProbe.machine.RequiresAdmin -or -not (Test-SettingHasScope $scopeProbe.machine 'Machine')) {
        throw 'A machine-wide package must request administrator approval.'
    }
    # Dingo must refuse to run a tool definition it cannot understand.
    foreach ($badTool in @(
        [PSCustomObject]@{ id='7zip'; name='x'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name=''; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a'; kind='chocolatey' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a'; scope='everyone' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a' }; detect=@() },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='guess' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a'; installerType='--force' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a'; timeoutMinutes=0 }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a'; timeoutMinutes=999 }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        # A downloaded installer script runs elevated, so plain http, a non-url,
        # and a missing destination must all be refused.
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='script'; url='http://example.com/a.ps1'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='script'; url='file:///c:/a.ps1'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='script'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='script'; url='https://example.com/a.ps1' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        # A release download builds its own address, so the repository name must
        # be a plain owner/name, the file must be a zip, and the folder is needed.
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; assetPattern='a.zip'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='https://evil.example.com/o/r'; assetPattern='a.zip'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='owner/name/extra'; assetPattern='a.zip'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='owner/name'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='owner/name'; assetPattern='..\\a.zip'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='owner/name'; assetPattern='a.exe'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='github-release'; repo='owner/name'; assetPattern='a.zip' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        # A venv must name the python.exe that builds it, and pip must never be
        # handed an option dressed up as a package name.
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; packages=@('a'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='python'; packages=@('a'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='C:\Python3*\python.exe'; packages=@('a'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='C:\P\python.exe'; dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='C:\P\python.exe'; packages=@('--index-url=https://evil.example.com/simple'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='C:\P\python.exe'; packages=@('a b'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ kind='python-venv'; python='C:\P\python.exe'; packages=@('a') }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) },
        [PSCustomObject]@{ id='tool-x'; name='x'; install=[PSCustomObject]@{ package='a' }; shims=[PSCustomObject]@{ from='C:\x'; exclude=@('..\python.exe') }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) }
    )) {
        $rejected = $false
        try { [void](ConvertTo-ToolDefinition $badTool) } catch { $rejected = $true }
        if (-not $rejected) { throw "An invalid tool definition was accepted: $($badTool.id)." }
    }
    # An optional field left out must not throw under Set-StrictMode 2.0.
    $minimalTool = ConvertTo-ToolDefinition ([PSCustomObject]@{ id='tool-minimal'; name='Minimal'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='command'; command='cmd.exe' }) })
    if ($minimalTool.Scope -ne 'machine' -or $minimalTool.Source -ne 'winget' -or $minimalTool.Category -ne 'Tools') { throw 'Tool defaults are wrong.' }
    if (-not (Find-InstalledTool $minimalTool)) { throw 'Tool detection did not find cmd.exe on the PATH.' }
    # winget progress must not reach the log, but its real messages must.
    $bar = [string][char]0x2588 * 6 + [string][char]0x2592 * 4
    $mojibake = ([string][char]0x0393 + [char]0x00FB + [char]0x00EA) * 3
    $noisy = "Found PowerShell - \ | / - \ | / Downloading https://example.test/a.msi $bar 12.5 MB / 105 MB $bar 100% $mojibake 42% Successfully installed - done / 7"
    $quiet = Remove-ProgressNoise $noisy
    if ($quiet -ne 'Found PowerShell Downloading https://example.test/a.msi Successfully installed - done / 7') { throw "winget progress noise was not stripped: '$quiet'" }
    # Eric Zimmerman's tools are fetched by the author's own script, not by winget.
    $ezTool = $builtInTools | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1
    if ($ezTool.InstallKind -ne 'script') { throw 'The Eric Zimmerman tool set must use the script install kind.' }
    if ($ezTool.Url -notmatch '^https://raw\.githubusercontent\.com/EricZimmerman/') { throw 'The Get-ZimmermanTools script must come from its own repository over https.' }
    # The folder is named with the token, not a literal, so the Options tab can
    # move it. A literal here would silently ignore the option.
    if ($ezTool.Dest -ne "$($script:ToolRootToken)\EZTools") { throw "The Eric Zimmerman tool set must install to $($script:ToolRootToken)\EZTools." }
    if ($ezTool.Scope -ne 'machine') { throw 'Writing to the tools folder needs administrator approval.' }
    # Upstream stopped publishing .NET 9 builds in October 2026. The script now
    # saves to EZTools\net, and without -NoUpdate it replaces itself with a newer
    # copy and stops before it downloads anything.
    $ezArguments = @($ezTool.Arguments)
    if (($ezArguments -join ' ') -notmatch '(^| )-NetVersion 10( |$)') { throw 'The Eric Zimmerman tool set must ask for the .NET 10 builds.' }
    if ($ezArguments -notcontains '-NoUpdate') { throw 'The pinned Get-ZimmermanTools script must not update itself.' }
    if (@($ezTool.Shortcuts | Where-Object { [string]$_.Target -notlike '*/EZTools/net/*' }).Count) { throw 'An Eric Zimmerman shortcut points outside the EZTools\net folder.' }
    $venvTool = ConvertTo-ToolDefinition ([PSCustomObject]@{ id='tool-venv'; name='Venv'; install=[PSCustomObject]@{ kind='python-venv'; python='C:/P/python.exe'; packages=@('dissect','dissect.target[full]==3.25.1'); dest='C:\x' }; detect=@([PSCustomObject]@{ kind='file'; path='x' }) })
    if ($venvTool.Packages.Count -ne 2 -or $venvTool.TimeoutSeconds -ne 1800) { throw 'A python-venv tool lost its packages or its default timeout.' }
    # Dissect is built in a venv from the Python card, never from the PATH, and
    # its venv's own python.exe must not get a launcher that hides the real one.
    $pwshTool = $builtInTools | Where-Object Id -eq 'tool-powershell' | Select-Object -First 1
    if ($pwshTool.InstallerType -ne 'wix') { throw 'PowerShell 7 must ask winget for the MSI; the MSIX fails machine-wide.' }
    $dissectTool = $builtInTools | Where-Object Id -eq 'tool-dissect' | Select-Object -First 1
    $pythonTool = $builtInTools | Where-Object Id -eq 'tool-python' | Select-Object -First 1
    if ($dissectTool.InstallKind -ne 'python-venv' -or $dissectTool.Requires -notcontains 'tool-python') { throw 'Dissect must install into a venv and require the Python card.' }
    if ($dissectTool.Python -ne $pythonTool.Detect[0].Path) { throw 'Dissect must be built with the same python.exe the Python card detects.' }
    if ([array]::IndexOf(@($builtInTools.Id), 'tool-python') -gt [array]::IndexOf(@($builtInTools.Id), 'tool-dissect')) { throw 'Python must come before Dissect, because the worker installs in catalog order.' }
    foreach ($hidden in @('python.exe','pythonw.exe','pip.exe','pip3.13.exe','ipython.exe')) {
        if (-not @($dissectTool.Shims.Exclude | Where-Object { $hidden -like $_ }).Count) { throw "Dissect would get a launcher for $hidden." }
    }
    if (@($dissectTool.Shims.Exclude | Where-Object { 'target-query.exe' -like $_ }).Count) { throw 'Dissect would get no launcher for target-query.' }
    # The tools folder: one rule set decides what may be used, and the token is
    # what makes every catalog path follow it.
    foreach ($bad in @(
        '', '   ', 'DFIR\Tools', '\DFIR\Tools', 'C:', 'C:\', '\\server\share\Tools',
        'C:\DFIR\To*ls', "$($env:SystemRoot)\Tools", "$($env:SystemRoot)",
        "$(${env:ProgramFiles})\Tools", "$($env:SystemDrive)\Users\Public\Tools"
    )) {
        if (-not (Test-ToolRootIsUsable $bad)) { throw "An unusable tools folder was accepted: '$bad'." }
        $refused = $false
        try { [void](Resolve-ToolRootValue $bad) } catch { $refused = $true }
        if (-not $refused) { throw "Resolving an unusable tools folder did not fail: '$bad'." }
    }
    foreach ($good in @('C:\DFIR\Tools', 'C:\DFIR\Tools\', 'C:\Dingo Tools\set 1')) {
        $reason = Test-ToolRootIsUsable $good
        if ($reason) { throw "A usable tools folder was refused: '$good'. $reason" }
    }
    if ((Resolve-ToolRootValue 'C:\DFIR\Tools\') -ne 'C:\DFIR\Tools') { throw 'A trailing backslash must be trimmed from the tools folder.' }
    if ($script:DefaultToolRoot -ne 'C:\DFIR\Tools') { throw 'The default tools folder changed.' }
    $savedToolRoot = $script:ActiveToolRoot
    $toolRootTestFile = Join-Path $env:TEMP ("Dingo-toolroot-test-{0}.json" -f [Guid]::NewGuid().ToString('N'))
    try {
        [void](Set-DingoToolRoot 'C:\Dingo-ToolRoot-Test')
        if ($script:ShimDirectory -ne 'C:\Dingo-ToolRoot-Test\bin') { throw 'The launcher folder must sit inside the tools folder.' }
        if ([Environment]::GetEnvironmentVariable($script:ToolRootVariableName) -ne 'C:\Dingo-ToolRoot-Test') { throw 'The tools folder was not published to the environment.' }
        if ((Expand-ToolRootPath "$($script:ToolRootToken)\EZTools") -ne 'C:\Dingo-ToolRoot-Test\EZTools') { throw 'The tools folder token did not expand.' }
        $ezPath = Expand-ToolRootPath ($builtInTools | Where-Object Id -eq 'tool-eztools').Dest
        if ($ezPath -ne 'C:\Dingo-ToolRoot-Test\EZTools') { throw "The Eric Zimmerman install folder ignored the tools folder: $ezPath" }
        $ezShortcut = Expand-ToolRootPath (($builtInTools | Where-Object Id -eq 'tool-eztools').Shortcuts[0].Target)
        if ($ezShortcut -notlike 'C:\Dingo-ToolRoot-Test/*') { throw "A tool shortcut ignored the tools folder: $ezShortcut" }
        # An unset token must be reported, never turned into a folder name.
        [Environment]::SetEnvironmentVariable($script:ToolRootVariableName, $null, 'Process')
        $tokenRefused = $false
        try { [void](Expand-ToolRootPath "$($script:ToolRootToken)\EZTools") } catch { $tokenRefused = $true }
        if (-not $tokenRefused) { throw 'An unresolved tools folder token must not be used as a path.' }
        # The saved option round trips, and rubbish in the file is ignored.
        [void](Save-DingoToolRootPreference 'C:\Dingo-ToolRoot-Test\deeper' $toolRootTestFile)
        if ((Read-DingoToolRootPreference $toolRootTestFile) -ne 'C:\Dingo-ToolRoot-Test\deeper') { throw 'The saved tools folder did not read back.' }
        [IO.File]::WriteAllText($toolRootTestFile, 'not json at all')
        $script:ToolRootWarning = ''
        if ((Read-DingoToolRootPreference $toolRootTestFile) -ne '') { throw 'An unreadable options file must not supply a tools folder.' }
        if (-not $script:ToolRootWarning) { throw 'An unreadable options file must be reported.' }
        if ((Read-DingoToolRootPreference (Join-Path $env:TEMP "Dingo-absent-$([Guid]::NewGuid().ToString('N')).json")) -ne '') { throw 'A missing options file must be silent.' }
    } finally {
        $script:ToolRootWarning = ''
        Remove-Item -LiteralPath $toolRootTestFile -Force -ErrorAction SilentlyContinue
        [void](Set-DingoToolRoot $savedToolRoot)
    }
    if ((Get-DingoConfigPath) -notlike "$($env:LOCALAPPDATA)\*") { throw 'The options file must live in the account it belongs to.' }
    if ($ezTool.TimeoutSeconds -lt 1800) { throw 'The Eric Zimmerman download needs a long timeout.' }
    $ezSetting = $script:Settings | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1
    if (-not $ezSetting.RequiresAdmin) { throw 'The Eric Zimmerman tool set must request administrator approval.' }
    if ([bool]$ezSetting.Requirements['WingetRequired']) { throw 'A script install must not be blocked by a missing winget.' }
    # Eric Zimmerman's tools will not start without the .NET 10 Desktop Runtime,
    # and a fresh Windows 11 install does not have it. It must be offered, and it
    # must be installed first, because the worker applies the plan in this order.
    $runtimeIndex = [array]::IndexOf(@($builtInTools | ForEach-Object { $_.Id }), 'tool-dotnet-desktop-10')
    $ezIndex = [array]::IndexOf(@($builtInTools | ForEach-Object { $_.Id }), 'tool-eztools')
    if ($runtimeIndex -lt 0 -or $ezIndex -lt 0 -or $runtimeIndex -gt $ezIndex) {
        throw 'The .NET runtime must be listed before the tools that need it.'
    }
    # The .NET runtimes live side by side. Each must look for its own major
    # version only, or installing one would mark the other as already present.
    foreach ($pair in @(@('tool-dotnet-desktop-9','9'), @('tool-dotnet-desktop-10','10'))) {
        $runtimeTool = $builtInTools | Where-Object Id -eq $pair[0] | Select-Object -First 1
        if (-not $runtimeTool) { throw "The catalog is missing '$($pair[0])'." }
        if ($runtimeTool.Package -ne "Microsoft.DotNet.DesktopRuntime.$($pair[1])") { throw "'$($pair[0])' must install the .NET $($pair[1]) desktop runtime." }
        $paths = @($runtimeTool.Detect | ForEach-Object { $_.Path })
        if (@($paths | Where-Object { $_ -like "*/Microsoft.WindowsDesktop.App/$($pair[1]).*" }).Count -ne 1) {
            throw "'$($pair[0])' must detect only its own major version."
        }
    }
    # Arsenal Recon publish only through their own page, behind a link that
    # changes with every release. The card must therefore name a page and a
    # product rather than an address, and must still land in the tools folder.
    $aimTool = $builtInTools | Where-Object Id -eq 'tool-arsenalimagemounter' | Select-Object -First 1
    if (-not $aimTool) { throw "The catalog is missing 'tool-arsenalimagemounter'." }
    if ($aimTool.InstallKind -ne 'mega-page') { throw 'Arsenal Image Mounter must use the mega-page install kind.' }
    if ($aimTool.Url -notmatch '^https://arsenalrecon\.com/') { throw 'Arsenal Image Mounter must read its link from the vendor page over https.' }
    if ($aimTool.LinkName -ne 'Arsenal Image Mounter') { throw 'Arsenal Image Mounter must name the product to look for on the page.' }
    if ($aimTool.AssetPattern -notlike '*.zip') { throw 'Arsenal Image Mounter must expect a .zip file.' }
    if (-not $aimTool.StripRoot) { throw 'Arsenal Image Mounter must drop the versioned folder, or its shortcut breaks on every update.' }
    if ($aimTool.Scope -ne 'machine') { throw 'Writing to the tools folder needs administrator approval, so Arsenal Image Mounter must be machine scope.' }
    if ($aimTool.Dest -notlike "$($script:ToolRootToken)*") { throw 'Arsenal Image Mounter must unpack inside the tools folder.' }
    if (@($aimTool.Requires) -notcontains 'tool-dotnet-desktop-10') { throw 'Arsenal Image Mounter must declare the .NET 10 runtime it needs.' }
    # The runtime has to be installed before the tool that will not start without it.
    $aimIndex = [array]::IndexOf(@($builtInTools | ForEach-Object { $_.Id }), 'tool-arsenalimagemounter')
    $net10Index = [array]::IndexOf(@($builtInTools | ForEach-Object { $_.Id }), 'tool-dotnet-desktop-10')
    if ($net10Index -lt 0 -or $aimIndex -lt 0 -or $net10Index -gt $aimIndex) {
        throw 'The .NET 10 runtime must be listed before Arsenal Image Mounter.'
    }
    $aimSetting = $script:Settings | Where-Object Id -eq 'tool-arsenalimagemounter' | Select-Object -First 1
    if (-not $aimSetting) { throw 'Arsenal Image Mounter produced no card.' }
    if (-not $aimSetting.RequiresAdmin) { throw 'Arsenal Image Mounter must request administrator approval.' }
    if ([bool]$aimSetting.Requirements['WingetRequired']) { throw 'A page download must not be blocked by a missing winget.' }
    # Storage Explorer 1.42.0 and later will not start without a .NET 10 runtime.
    $aseTool = $builtInTools | Where-Object Id -eq 'tool-azurestorageexplorer' | Select-Object -First 1
    if (-not $aseTool) { throw "The catalog is missing 'tool-azurestorageexplorer'." }
    if ($aseTool.InstallKind -ne 'winget' -or $aseTool.Package -ne 'Microsoft.Azure.StorageExplorer' -or $aseTool.Scope -ne 'machine') { throw 'Azure Storage Explorer must install machine-wide from winget.' }
    if (@($aseTool.Requires) -notcontains 'tool-dotnet-desktop-10') { throw 'Azure Storage Explorer must declare the .NET 10 runtime it needs.' }
    $aseIndex = [array]::IndexOf(@($builtInTools | ForEach-Object { $_.Id }), 'tool-azurestorageexplorer')
    if ($net10Index -gt $aseIndex) { throw 'The .NET 10 runtime must be listed before Azure Storage Explorer.' }

    # A mega-page entry that could send the download elsewhere is refused.
    foreach ($badInstall in @(
        @{ Why = 'a page that is not https'; Install = [PSCustomObject]@{ kind='mega-page'; url='http://example.com/d'; linkName='X'; assetPattern='x.zip'; dest='%DINGO_TOOL_ROOT%/X' } },
        @{ Why = 'no product name to look for'; Install = [PSCustomObject]@{ kind='mega-page'; url='https://example.com/d'; assetPattern='x.zip'; dest='%DINGO_TOOL_ROOT%/X' } },
        @{ Why = 'a file that is not a zip'; Install = [PSCustomObject]@{ kind='mega-page'; url='https://example.com/d'; linkName='X'; assetPattern='x.exe'; dest='%DINGO_TOOL_ROOT%/X' } },
        @{ Why = 'no folder to unpack into'; Install = [PSCustomObject]@{ kind='mega-page'; url='https://example.com/d'; linkName='X'; assetPattern='x.zip' } }
    )) {
        $refused = $false
        try {
            [void](ConvertTo-ToolDefinition ([PSCustomObject]@{
                id='tool-badmega'; name='Bad'; install=$badInstall.Install
                detect=@([PSCustomObject]@{ kind='file'; path='C:/nowhere.exe' })
            }))
        } catch { $refused = $true }
        if (-not $refused) { throw "A mega-page tool with $($badInstall.Why) was accepted." }
    }

    # MEGA writes base64 with a different alphabet and no padding.
    $keyBytes = New-Object byte[] 32
    for ($i = 0; $i -lt 32; $i++) { $keyBytes[$i] = [byte]($i * 7 -band 0xFF) }
    $keyText = ([Convert]::ToBase64String($keyBytes).TrimEnd('=')).Replace('+', '-').Replace('/', '_')
    $roundTrip = ConvertFrom-MegaBase64 $keyText
    if ($roundTrip.Length -ne 32) { throw "A MEGA key decoded to $($roundTrip.Length) bytes, not 32." }
    for ($i = 0; $i -lt 32; $i++) { if ($roundTrip[$i] -ne $keyBytes[$i]) { throw 'A MEGA key did not survive decoding.' } }
    $parsedKey = Get-MegaFileKey $keyText
    if ($parsedKey.Key.Length -ne 16 -or $parsedKey.Nonce.Length -ne 8 -or $parsedKey.MetaMac.Length -ne 8) {
        throw 'A MEGA file key must split into a 16-byte key, an 8-byte nonce, and an 8-byte checksum.'
    }
    for ($i = 0; $i -lt 16; $i++) {
        if ($parsedKey.Key[$i] -ne ($keyBytes[$i] -bxor $keyBytes[$i + 16])) { throw 'The MEGA AES key is not the two halves combined.' }
    }
    foreach ($badKey in @('', 'not base64!', 'AAAA')) {
        $refused = $false
        try { [void](Get-MegaFileKey $badKey) } catch { $refused = $true }
        if (-not $refused) { throw "A MEGA key of '$badKey' was accepted." }
    }

    # Only a public link to one file is accepted.
    $goodLink = "https://mega.nz/file/n5ADXSZR#$keyText"
    $linkParts = Get-MegaShareLinkParts $goodLink
    if ($linkParts.FileId -ne 'n5ADXSZR' -or $linkParts.KeyText -ne $keyText) { throw 'A MEGA file link was not read correctly.' }
    foreach ($badLink in @(
        "http://mega.nz/file/n5ADXSZR#$keyText",
        "https://mega.nz.example.com/file/n5ADXSZR#$keyText",
        "https://mega.nz/folder/n5ADXSZR#$keyText",
        'https://mega.nz/file/n5ADXSZR',
        "https://example.com/file/n5ADXSZR#$keyText"
    )) {
        $refused = $false
        try { [void](Get-MegaShareLinkParts $badLink) } catch { $refused = $true }
        if (-not $refused) { throw "'$badLink' was accepted as a MEGA file link." }
    }

    # Reading the right link off a page that lists several products.
    $otherKey = ([Convert]::ToBase64String((New-Object byte[] 32)).TrimEnd('=')).Replace('+', '-').Replace('/', '_')
    $samplePage = @"
<div><img alt="Hibernation Recon"> Hibernation Recon <a href="https://mega.nz/file/AAAAAAAA#$otherKey">DOWNLOAD</a></div>
<div><img alt="Arsenal Image Mounter"> Arsenal Image Mounter <a href="$goodLink">DOWNLOAD v3.13.368</a></div>
"@
    if ((Select-MegaLinkFromHtml $samplePage 'Arsenal Image Mounter') -ne $goodLink) { throw 'The wrong download link was read from the sample page.' }
    $refused = $false
    try { [void](Select-MegaLinkFromHtml $samplePage 'Nothing Like This') } catch { $refused = $true }
    if (-not $refused) { throw 'A page with no matching product must stop the install.' }
    $refused = $false
    try { [void](Select-MegaLinkFromHtml ($samplePage + $samplePage.Replace($goodLink, "https://mega.nz/file/BBBBBBBB#$otherKey")) 'Arsenal Image Mounter') } catch { $refused = $true }
    if (-not $refused) { throw 'A page offering two links for one product must stop the install, not guess.' }
    # A short layout puts one product's name close above the next product's
    # link. Only the words since the link before may name a link.
    $tightPage = "<p>Arsenal Image Mounter <a href=`"$goodLink`">DOWNLOAD</a></p><p>Hibernation Recon <a href=`"https://mega.nz/file/AAAAAAAA#$otherKey`">DOWNLOAD</a></p>"
    if ((Select-MegaLinkFromHtml $tightPage 'Arsenal Image Mounter') -ne $goodLink) { throw 'A product name was read as the name of the next link down.' }
    # The older '#!id!key' form of a link is read as the current form.
    if ((Select-MegaLinkFromHtml "Arsenal Image Mounter <a href=`"https://mega.nz/#!n5ADXSZR!$keyText`">" 'Arsenal Image Mounter') -ne $goodLink) { throw 'An older MEGA link was not read.' }

    # The MEGA cipher. CTR undoes itself, so decrypting twice must give back
    # exactly what went in. The size is chosen to cross several chunk edges and
    # to leave a part-full chunk at the end, which is where a MAC goes wrong.
    Initialize-MegaCipher
    if ([Dingo.MegaCipher]::ChunkSize(0) -ne 131072) { throw 'The first MEGA chunk must be 128 KiB.' }
    if ([Dingo.MegaCipher]::ChunkSize(7) -ne 1048576 -or [Dingo.MegaCipher]::ChunkSize(8) -ne 1048576) { throw 'MEGA chunks must level off at 1 MiB.' }
    $cipherRoot = Join-Path $env:TEMP ("Dingo-megatest-{0}" -f [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $cipherRoot -Force -ErrorAction Stop | Out-Null
    try {
        $plainPath = Join-Path $cipherRoot 'plain.bin'
        $middlePath = Join-Path $cipherRoot 'middle.bin'
        $backPath = Join-Path $cipherRoot 'back.bin'
        $sample = New-Object byte[] 700000
        (New-Object Random 20260917).NextBytes($sample)
        [IO.File]::WriteAllBytes($plainPath, $sample)
        $firstMac = [Dingo.MegaCipher]::DecryptFile($plainPath, $middlePath, $parsedKey.Key, $parsedKey.Nonce)
        $secondMac = [Dingo.MegaCipher]::DecryptFile($middlePath, $backPath, $parsedKey.Key, $parsedKey.Nonce)
        $returned = [IO.File]::ReadAllBytes($backPath)
        if ($returned.Length -ne $sample.Length) { throw 'The MEGA cipher changed the length of the file.' }
        for ($i = 0; $i -lt $sample.Length; $i++) {
            if ($returned[$i] -ne $sample[$i]) { throw "The MEGA cipher did not undo itself at byte $i." }
        }
        if ($firstMac.Length -ne 8 -or $secondMac.Length -ne 8) { throw 'A MEGA checksum must be 8 bytes.' }
        # The checksum is taken over what was written, so the two passes wrote
        # different data and must not agree.
        if ((($firstMac | ForEach-Object { $_.ToString('x2') }) -join '') -eq (($secondMac | ForEach-Object { $_.ToString('x2') }) -join '')) {
            throw 'The MEGA checksum does not depend on the file it is taken over.'
        }
        # A changed byte must change the checksum, or the check is worthless.
        $tampered = Join-Path $cipherRoot 'tampered.bin'
        $middle = [IO.File]::ReadAllBytes($middlePath)
        $middle[500000] = [byte](($middle[500000] + 1) -band 0xFF)
        [IO.File]::WriteAllBytes($tampered, $middle)
        $tamperedMac = [Dingo.MegaCipher]::DecryptFile($tampered, (Join-Path $cipherRoot 'out.bin'), $parsedKey.Key, $parsedKey.Nonce)
        if ((($tamperedMac | ForEach-Object { $_.ToString('x2') }) -join '') -eq (($secondMac | ForEach-Object { $_.ToString('x2') }) -join '')) {
            throw 'One changed byte left the MEGA checksum the same.'
        }

        # Taking the versioned wrapper folder off an archive.
        Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $zipPath = Join-Path $cipherRoot 'wrapped.zip'
        $zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
        try {
            foreach ($entryName in @('Tool-v1.2.3/', 'Tool-v1.2.3/tool.exe', 'Tool-v1.2.3/sub/data.txt')) {
                [void]$zip.CreateEntry($entryName)
            }
        } finally { $zip.Dispose() }
        $unpackRoot = Join-Path $cipherRoot 'unpacked'
        [void](Expand-DingoZipArchive $zipPath $unpackRoot -StripRootFolder)
        if (-not (Test-Path -LiteralPath (Join-Path $unpackRoot 'tool.exe') -PathType Leaf)) {
            throw 'The versioned wrapper folder was not taken off the archive.'
        }
        if (Test-Path -LiteralPath (Join-Path $unpackRoot 'Tool-v1.2.3') ) {
            throw 'The versioned wrapper folder was left in place.'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $unpackRoot 'sub\data.txt') -PathType Leaf)) {
            throw 'A file below the wrapper folder was lost.'
        }
        # Two top-level folders means the archive is not shaped as expected, and
        # unpacking it would scatter files. It must stop instead.
        $twoRootZip = Join-Path $cipherRoot 'two-roots.zip'
        $zip = [IO.Compression.ZipFile]::Open($twoRootZip, 'Create')
        try {
            [void]$zip.CreateEntry('one/a.txt')
            [void]$zip.CreateEntry('two/b.txt')
        } finally { $zip.Dispose() }
        $refused = $false
        try { [void](Expand-DingoZipArchive $twoRootZip (Join-Path $cipherRoot 'scattered') -StripRootFolder) } catch { $refused = $true }
        if (-not $refused) { throw 'An archive with two top-level folders was unpacked anyway.' }
    } finally {
        Remove-Item -LiteralPath $cipherRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    $missingTool = ConvertTo-ToolDefinition ([PSCustomObject]@{ id='tool-absent'; name='Absent'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='file'; path='%ProgramFiles%\Dingo-Definitely-Absent\x.exe' }) })
    if (Find-InstalledTool $missingTool) { throw 'Tool detection reported a missing tool as installed.' }
    # A wildcard rule must match a versioned folder and report its name as the version.
    $wildcardTool = ConvertTo-ToolDefinition ([PSCustomObject]@{ id='tool-wildcard'; name='Wildcard'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='file'; path='C:/Windows/Dingo-Definitely-Absent-*' }) })
    if (Find-InstalledTool $wildcardTool) { throw 'A wildcard rule matched a folder that does not exist.' }
    $wildcardHit = ConvertTo-ToolDefinition ([PSCustomObject]@{ id='tool-wildcard2'; name='Wildcard'; install=[PSCustomObject]@{ package='a' }; detect=@([PSCustomObject]@{ kind='file'; path='C:/Windows/Microsoft.NET/Frame*' }) })
    $wildcardFound = Find-InstalledTool $wildcardHit
    if (-not $wildcardFound -or -not $wildcardFound.Version) { throw 'A wildcard rule did not match a folder that does exist.' }
    # PATH damage is the worst thing this tool could do, so prove the string
    # handling on a stand-in value before it is ever written to the registry.
    # A command-line run reads the worker's progress file and says what it says,
    # so a long step never looks like a hang. PowerShell defines a function only
    # when execution reaches it, and a quick apply exits long before the window
    # code is read, so every reader it uses must stand above that block.
    $sourceText = Get-Content -LiteralPath $PSCommandPath -Raw -ErrorAction Stop
    $quickApplyOffset = $sourceText.LastIndexOf('Dingo quick apply: applying')
    if ($quickApplyOffset -lt 0) { throw 'The quick-apply block could not be found in the source.' }
    foreach ($needed in @('Format-Duration','Read-WorkerProgressFile','Read-WorkerFinishedIds','Format-WorkerStillWorkingLine','Wait-AdministratorChangesOnConsole')) {
        $definedAt = $sourceText.IndexOf("function $needed")
        if ($definedAt -lt 0) { throw "'$needed' is missing." }
        if ($definedAt -gt $quickApplyOffset) { throw "'$needed' is defined after the quick-apply block, so a command-line run could never call it." }
    }
    if ($sourceText.IndexOf('Wait-AdministratorChangesOnConsole $operation') -lt 0) { throw 'A command-line run must watch the administrator step.' }
    # The "still working" line names the step and how long it has run, and it
    # carries no counter: the numbered lines count settings that have finished.
    $workingLine = Format-WorkerStillWorkingLine ([PSCustomObject]@{
        Index=2; Total=5; Id='tool-eztools'; Name="Eric Zimmerman's tools"; Phase='Installing'; Detail='Downloading'
    }) ([TimeSpan]::FromSeconds(90))
    foreach ($part in @('still working', "Eric Zimmerman's tools", 'Installing', 'Downloading', '1:30 so far')) {
        if ($workingLine -notmatch [regex]::Escape($part)) { throw "A working line lost '$part': $workingLine" }
    }
    if ($workingLine -match '2/5') { throw "A working line must carry no counter: $workingLine" }
    $sparseLine = Format-WorkerStillWorkingLine ([PSCustomObject]@{ Name='Widgets'; Phase='Applying' }) ([TimeSpan]::Zero)
    if ($sparseLine -notmatch 'Widgets: Applying') { throw "A working line with no detail read badly: $sparseLine" }
    if ($sparseLine -match ' - ') { throw "An absent detail must not be printed: $sparseLine" }
    if ($sparseLine -match 'so far') { throw "A step that just started must not print a time: $sparseLine" }
    # A step that writes a paragraph must not wrap the console three times.
    $longDetail = 'Windows is downloading and installing the en-GB language pack. ' * 6
    $trimmed = Format-WorkerStillWorkingLine ([PSCustomObject]@{ Name='Display language'; Phase='Downloading'; Detail=$longDetail }) ([TimeSpan]::Zero)
    if ($trimmed.Length -gt 180) { throw "A long detail was not shortened: $($trimmed.Length) characters." }
    if ($trimmed -notmatch '\.\.\.$') { throw "A shortened detail must say it was shortened: $trimmed" }
    # Both counts must be named, so nobody has to guess what 26 and 43 mean.
    if ($sourceText -notmatch 'Step 1 of 2: \$administratorCount of the \$planCount change') { throw 'The administrator count must say what it counts.' }
    if ($sourceText -notmatch 'Step 2 of 2: applying and checking all \$planCount change') { throw 'The whole-plan count must say what it counts.' }
    # A caveat has to reach the screen before the work starts, or a ten minute
    # download is just an unexplained wait. A dry run has always printed them;
    # so must a real run, and before the administrator step is started.
    $noteOffset = $sourceText.LastIndexOf('Write-CliStatus "  Note [$($item.Id)]: $advisory"')
    $adminStartOffset = $sourceText.LastIndexOf('$operation = Start-AdministratorChanges $selected')
    if ($noteOffset -lt 0) { throw 'A quick apply must print the caveats it knows about.' }
    if ($adminStartOffset -lt 0 -or $noteOffset -gt $adminStartOffset) { throw 'Caveats must be printed before the administrator step starts.' }
    if ($noteOffset -lt $quickApplyOffset) { throw 'The caveats must belong to the quick-apply block.' }
    # The display language caveat is the one that costs real time, so prove it
    # says how long, rather than only that something is slow.
    foreach ($mustSay in @('about ten minutes', 'Windows Update', 'every other selected change still runs')) {
        if ($sourceText -notmatch [regex]::Escape($mustSay)) { throw "The display language caveat no longer says '$mustSay'." }
    }
    # A run that changes the PATH or needs a sign-out has to say so at the end.
    # The window puts it in a box; a command-line run has only this line.
    # Searched from the end: every phrase below also appears in the line that
    # searches for it, and the code being checked comes after the self-test.
    $followUpOffset = $sourceText.LastIndexOf('Write-CliStatus "Next: $line"')
    if ($followUpOffset -lt 0) { throw 'A command-line run must say what is still needed when it finishes.' }
    if ($followUpOffset -lt $sourceText.LastIndexOf('Dingo finished: $succeeded succeeded')) { throw 'The follow-up must come after the results, not before them.' }
    # The PATH line, driven rather than read out of the source. The folder is on
    # the stand-in PATH in one case and absent in the other, and nothing here
    # touches the real environment.
    $pathPlan = @([PSCustomObject]@{ Id='tools-on-path'; DesiredState='On the PATH'; Name='Run tools from anywhere'; RestartRequired=$false })
    $pathDone = @([PSCustomObject]@{ Id='tools-on-path'; Outcome='Succeeded' })
    $pathLines = @(Get-RunFollowUpLines $pathDone $pathPlan 'C:\Windows;C:\Windows\System32')
    if ($pathLines.Count -ne 1) { throw "A PATH change must produce one instruction; got $($pathLines.Count)." }
    if ($pathLines[0] -notmatch 'Close this terminal and open a new one') { throw "The PATH instruction reads wrong: $($pathLines[0])" }
    if ($pathLines[0] -notmatch [regex]::Escape($script:ShimDirectory)) { throw 'The PATH instruction must name the launcher folder.' }
    $alreadyOnPath = @(Get-RunFollowUpLines $pathDone $pathPlan "C:\Windows;$($script:ShimDirectory)")
    if ($alreadyOnPath.Count) { throw "A terminal that already has the folder needs no instruction: $($alreadyOnPath[0])" }
    $pathFailed = @(Get-RunFollowUpLines @([PSCustomObject]@{ Id='tools-on-path'; Outcome='Failed' }) $pathPlan 'C:\Windows')
    if ($pathFailed.Count) { throw 'A PATH change that failed must not claim a new terminal will help.' }
    $pathRemoved = @(Get-RunFollowUpLines $pathDone @([PSCustomObject]@{ Id='tools-on-path'; DesiredState='Not on the PATH'; Name='Run tools from anywhere'; RestartRequired=$false }) 'C:\Windows')
    if ($pathRemoved.Count) { throw 'Taking the folder off the PATH must not ask for a new terminal.' }
    # The sign-out line, and both together.
    $signOutPlan = @([PSCustomObject]@{ Id='display-language'; DesiredState='Australian English (en-AU)'; Name='Display language'; RestartRequired=$true })
    $signOutLines = @(Get-RunFollowUpLines @([PSCustomObject]@{ Id='display-language'; Outcome='PartiallyApplied' }) $signOutPlan 'C:\Windows')
    if ($signOutLines.Count -ne 1 -or $signOutLines[0] -notmatch 'sign out and back in') { throw "A change needing a sign-out must say so: $($signOutLines -join ' | ')" }
    if ($signOutLines[0] -match 'click') { throw 'A command line has no button to click.' }
    $bothLines = @(Get-RunFollowUpLines ($pathDone + @([PSCustomObject]@{ Id='display-language'; Outcome='Succeeded' })) ($pathPlan + $signOutPlan) 'C:\Windows')
    if ($bothLines.Count -ne 2) { throw "Two outstanding jobs must produce two lines; got $($bothLines.Count)." }
    # A quiet run says nothing at all.
    $quietLines = @(Get-RunFollowUpLines @([PSCustomObject]@{ Id='hidden-files'; Outcome='Succeeded' }) @([PSCustomObject]@{ Id='hidden-files'; DesiredState='Shown'; Name='Hidden files'; RestartRequired=$false }) 'C:\Windows')
    if ($quietLines.Count) { throw "A run with nothing outstanding must stay quiet: $($quietLines[0])" }
    # The closing sentence has to suit where it is read.
    $windowRestart = Get-RestartInstruction @('Display language')
    if ($windowRestart -notmatch 'Then click Read settings again\.$') { throw "The window wording changed: $windowRestart" }
    $consoleRestart = Get-RestartInstruction @('Display language') 'Then run Dingo again to check.'
    if ($consoleRestart -notmatch 'Then run Dingo again to check\.$') { throw "The command-line wording is wrong: $consoleRestart" }
    if ($consoleRestart -match 'click') { throw "A command line has no button to click: $consoleRestart" }
    if ($consoleRestart -notmatch 'Display language') { throw 'The restart line must name the setting that needs it.' }
    $manyRestart = Get-RestartInstruction @('Display language','Region and formats') 'Then run Dingo again to check.'
    if ($manyRestart -notmatch 'Display language, Region and formats') { throw "Two settings did not both get named: $manyRestart" }
    # A plan holds tools, shortcuts, file types and the PATH as well as Windows
    # settings, so no count may call the whole lot "settings".
    foreach ($countedLine in @($sourceText -split "`n" | Where-Object { $_ -match 'Write-CliStatus' -and $_ -match '\$planCount|\$\(\$selected\.Count\)' })) {
        if ($countedLine -match 'setting\(s\)') { throw "A count calls mixed changes settings: $($countedLine.Trim())" }
    }
    # A step with nothing running must return at once rather than wait for ever.
    Wait-AdministratorChangesOnConsole $null
    Wait-AdministratorChangesOnConsole ([PSCustomObject]@{ Process=$null; ProgressPath='' })
    # Closing File Explorer repaints every console on the desktop, so a command
    # line run must have finished printing before it happens. Otherwise stale
    # lines are redrawn over the results and a good run looks like a bad one.
    $finishedOffset = $sourceText.LastIndexOf('Dingo finished: $succeeded succeeded')
    $restartOffset = $sourceText.LastIndexOf('if ($restartExplorer -and -not $NoRestartExplorer)')
    if ($finishedOffset -lt 0 -or $restartOffset -lt 0) { throw 'The quick-apply ending could not be found in the source.' }
    if ($restartOffset -lt $finishedOffset) { throw 'A command-line run must print its results before File Explorer is restarted.' }
    $pathSetting = $script:Settings | Where-Object Id -eq 'tools-on-path' | Select-Object -First 1
    if (-not $pathSetting) { throw 'The command-line access setting is missing.' }
    if ($pathSetting.Tab -ne 'Tool shortcuts' -or -not $pathSetting.RequiresAdmin -or -not $pathSetting.CanChoose) {
        throw 'Command-line access must be a reversible Tool shortcuts card that requests administrator approval.'
    }
    $settingOrder = @($script:Settings | ForEach-Object { $_.Id })
    if ([array]::IndexOf($settingOrder, 'tools-on-path') -lt [array]::IndexOf($settingOrder, @($toolSettings)[-1].Id)) {
        throw 'Command-line access must be applied after the tools its launchers point at.'
    }
    $samplePath = 'C:\Windows\system32;%USERPROFILE%\go\bin;C:\Program Files\Git\cmd'
    if (@(Split-PathValue "$samplePath;;  ;").Count -ne 3) { throw 'Empty PATH entries must be dropped.' }
    if ((Split-PathValue $samplePath)[1] -ne '%USERPROFILE%\go\bin') { throw 'PATH entries must not be expanded.' }
    foreach ($variant in @('C:\DFIR\Tools\bin','c:\dfir\tools\bin','C:\DFIR\Tools\bin\')) {
        if (-not (Test-PathContainsFolder "$samplePath;C:\DFIR\Tools\bin" $variant)) { throw "PATH matching failed for '$variant'." }
    }
    if (Test-PathContainsFolder $samplePath 'C:\DFIR\Tools\bin') { throw 'PATH matching reported a folder that is absent.' }
    $added = Add-FolderToPathValue $samplePath 'C:\DFIR\Tools\bin'
    if ($added -ne "$samplePath;C:\DFIR\Tools\bin") { throw 'Adding to PATH must append one entry to the end.' }
    if ((Add-FolderToPathValue $added 'C:\DFIR\Tools\bin') -ne $added) { throw 'Adding to PATH twice must change nothing.' }
    if ((Remove-FolderFromPathValue $added 'C:\DFIR\Tools\bin') -ne $samplePath) { throw 'Removing from PATH must restore the original value.' }
    if ((Remove-FolderFromPathValue $samplePath 'C:\DFIR\Tools\bin') -ne $samplePath) { throw 'Removing an absent folder must change nothing.' }
    $emptyRejected = $false
    try { Set-MachinePathValue '  ' } catch { $emptyRejected = $true }
    if (-not $emptyRejected) { throw 'Writing an empty computer PATH must be refused.' }
    # Launchers: written correctly, recognised again, and never deleting a file
    # somebody else put in the same folder.
    $shimTestDirectory = Join-Path $env:TEMP ("Dingo-shim-test-{0}" -f [Guid]::NewGuid().ToString('N'))
    $savedShimDirectory = $script:ShimDirectory
    try {
        $script:ShimDirectory = $shimTestDirectory
        New-Item -ItemType Directory -Path $shimTestDirectory -Force | Out-Null
        $foreignPath = Join-Path $shimTestDirectory 'mine.cmd'
        [IO.File]::WriteAllText($foreignPath, "@echo off`r`necho hand written`r`n", (New-Object Text.UTF8Encoding($false)))
        Write-ToolShim 'EvtxECmd' 'C:\DFIR\Tools\EZTools\net\EvtxeCmd\EvtxECmd.exe'
        $shimPath = Join-Path $shimTestDirectory 'EvtxECmd.cmd'
        $shimText = Get-Content -LiteralPath $shimPath -Raw
        $expectedCall = '"C:\DFIR\Tools\EZTools\net\EvtxeCmd\EvtxECmd.exe" %*'
        if (-not $shimText.Contains($expectedCall)) { throw 'The launcher does not call its program with the supplied arguments.' }
        if ([IO.File]::ReadAllBytes($shimPath)[0] -eq 0xEF) { throw 'A launcher must not start with a byte order mark; cmd.exe would choke on it.' }
        if (-not (Test-ShimIsCurrent $shimPath 'C:\DFIR\Tools\EZTools\net\EvtxeCmd\EvtxECmd.exe')) { throw 'A freshly written launcher was not recognised.' }
        if (Test-ShimIsCurrent $shimPath 'C:\Somewhere\Else.exe') { throw 'A launcher pointing elsewhere was treated as current.' }
        if (Test-ShimIsCurrent $foreignPath 'C:\anything.exe') { throw 'A hand-written file must never be treated as a Dingo launcher.' }
        $owned = @(Get-DingoShimFiles | Select-Object -ExpandProperty Name)
        if ($owned.Count -ne 1 -or $owned[0] -ne 'EvtxECmd.cmd') { throw "Dingo claimed the wrong launcher files: $($owned -join ', ')" }
        if (-not (Test-Path -LiteralPath $foreignPath)) { throw 'The hand-written file disappeared.' }
    } finally {
        $script:ShimDirectory = $savedShimDirectory
        Remove-Item -LiteralPath $shimTestDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Hiding the console is only ever right for the GUI. Prove the launcher asks
    # for it on a bare run, and that Dingo obeys nothing else.
    $launcherPath = Join-Path $PSScriptRoot 'Start-Dingo.cmd'
    if (Test-Path -LiteralPath $launcherPath -PathType Leaf) {
        $launcherText = Get-Content -LiteralPath $launcherPath -Raw
        if ($launcherText -notmatch 'if\s+"%~1"=="" set "DINGO_HIDE_CONSOLE=1"') {
            throw 'The launcher must ask for a hidden console only when no arguments were supplied.'
        }
    }
    $hideCall = $selfTestAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -match '\$env:DINGO_HIDE_CONSOLE'
    }, $true)
    if (@($hideCall).Count -ne 1) { throw 'The console must be hidden only behind the launcher environment check.' }
    if (@($hideCall)[0].Clauses[0].Item2.Extent.Text -notmatch 'Set-DingoConsoleVisible\s+\$false') {
        throw 'The launcher environment check must hide the console, and nothing else.'
    }
    Set-DingoConsoleVisible $true

    # Shortcuts: written correctly, recognised again, and never deleting one that
    # an installer or a person put in the same folder.
    foreach ($shortcutId in @('tools-start-menu','tools-desktop')) {
        $shortcutSetting = $script:Settings | Where-Object Id -eq $shortcutId | Select-Object -First 1
        if (-not $shortcutSetting) { throw "The '$shortcutId' setting is missing." }
        if ($shortcutSetting.Tab -ne 'Tool shortcuts' -or -not $shortcutSetting.RequiresAdmin -or -not $shortcutSetting.CanChoose) {
            throw "'$shortcutId' must be a reversible Tool shortcuts card that requests administrator approval."
        }
        $shortcutIndex = [array]::IndexOf(@($script:Settings | ForEach-Object { $_.Id }), $shortcutId)
        $lastToolIndex = [array]::IndexOf(@($script:Settings | ForEach-Object { $_.Id }), @($toolSettings)[-1].Id)
        if ($shortcutIndex -lt $lastToolIndex) { throw "'$shortcutId' must be applied after the tools it points at." }
    }
    $pinSetting = $script:Settings | Where-Object Id -eq 'tools-taskbar-pins' | Select-Object -First 1
    if (-not $pinSetting -or $pinSetting.Tab -ne 'Tool shortcuts' -or -not $pinSetting.RequiresAdmin -or -not $pinSetting.CanChoose -or -not $pinSetting.RestartRequired) {
        throw "'tools-taskbar-pins' must be a reversible Tool shortcuts card that requests administrator approval and asks for a sign-out."
    }
    $pinXml = [xml](New-TaskbarLayoutXml @(
        [PSCustomObject]@{ Name='A'; Aumid='Microsoft.WindowsTerminal_8wekyb3d8bbwe!App'; LinkPath=''; LinkAumid='' },
        [PSCustomObject]@{ Name='B'; Aumid=''; LinkPath='C:\ProgramData\Microsoft\Windows\Start Menu\Programs\A & B.lnk'; LinkAumid='' }
    ))
    # Read from installs.ini and the open windows of real installs.
    Initialize-ShortcutAppIdType
    if ([Dingo.ShortcutAppId]::MozillaInstallHash('C:\Program Files\LibreWolf') -ne '83C1C0F3FA8524B1') { throw 'The LibreWolf app ID must match the one its window uses.' }
    if ([Dingo.ShortcutAppId]::MozillaInstallHash('C:\Program Files\Mozilla Firefox') -ne '308046B0AF4A39CB') { throw 'The Firefox install hash must match the one Firefox uses.' }
    $pinNs = New-Object Xml.XmlNamespaceManager $pinXml.NameTable
    $pinNs.AddNamespace('t', 'http://schemas.microsoft.com/Start/2014/TaskbarLayout')
    if ($pinXml.SelectNodes('//t:TaskbarPinList/*', $pinNs).Count -ne 2) { throw 'The taskbar layout must list one pin per app.' }
    if ($pinXml.SelectSingleNode('//t:DesktopApp', $pinNs).DesktopApplicationLinkPath -ne 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\A & B.lnk') { throw 'The taskbar layout must escape a shortcut path.' }
    if ($pinXml.DocumentElement.SelectSingleNode('*[local-name()="CustomTaskbarLayoutCollection"]').GetAttribute('PinListPlacement')) { throw 'The taskbar layout must add pins, never replace the existing ones.' }
    $ezShortcuts = @(($builtInTools | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1).Shortcuts)
    if (@($ezShortcuts | Where-Object Name -eq 'Timeline Explorer').Count -ne 1) {
        throw "Eric Zimmerman's tools must offer a Timeline Explorer shortcut, because its installer makes none."
    }
    $badShortcutRejected = $false
    try {
        [void](ConvertTo-ToolDefinition ([PSCustomObject]@{
            id='tool-badshortcut'; name='Bad'; install=[PSCustomObject]@{ kind='winget'; package='a.b' }
            detect=@([PSCustomObject]@{ kind='command'; command='a.exe' })
            shortcuts=@([PSCustomObject]@{ name='..\..\evil'; target='C:/Windows/notepad.exe' })
        }))
    } catch { $badShortcutRejected = $true }
    if (-not $badShortcutRejected) { throw 'A shortcut name that is not a usable file name must be refused.' }
    $shortcutTestDirectory = Join-Path $env:TEMP ("Dingo-shortcut-test-{0}" -f [Guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $shortcutTestDirectory -Force | Out-Null
        $notepadPath = Join-Path $env:SystemRoot 'notepad.exe'
        $shortcutSpec = [PSCustomObject]@{ Target=$notepadPath; Arguments='' }
        # A shortcut somebody else made, in the same folder.
        $foreignShortcut = Join-Path $shortcutTestDirectory 'Theirs.lnk'
        $foreignShell = New-Object -ComObject WScript.Shell
        try {
            $foreignLink = $foreignShell.CreateShortcut($foreignShortcut)
            $foreignLink.TargetPath = $notepadPath
            $foreignLink.Description = 'Made by hand'
            $foreignLink.Save()
        } finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($foreignShell) }
        Write-ToolShortcut $shortcutTestDirectory 'Test Tool' $shortcutSpec
        $writtenShortcut = Join-Path $shortcutTestDirectory 'Test Tool.lnk'
        if (-not (Test-Path -LiteralPath $writtenShortcut -PathType Leaf)) { throw 'The shortcut file was not created.' }
        if (-not (Test-ShortcutIsCurrent $writtenShortcut $shortcutSpec)) { throw 'A freshly written shortcut was not recognised.' }
        if (Test-ShortcutIsCurrent $writtenShortcut ([PSCustomObject]@{ Target='C:\Somewhere\Else.exe'; Arguments='' })) {
            throw 'A shortcut pointing elsewhere was treated as current.'
        }
        if (Test-ShortcutIsCurrent $foreignShortcut $shortcutSpec) { throw 'A hand-made shortcut must never be treated as a Dingo shortcut.' }
        $ownedShortcuts = @(Get-DingoShortcutFiles $shortcutTestDirectory | Select-Object -ExpandProperty Name)
        if ($ownedShortcuts.Count -ne 1 -or $ownedShortcuts[0] -ne 'Test Tool.lnk') {
            throw "Dingo claimed the wrong shortcut files: $($ownedShortcuts -join ', ')"
        }
        if (-not (Test-Path -LiteralPath $foreignShortcut)) { throw 'The hand-made shortcut disappeared.' }
    } finally {
        Remove-Item -LiteralPath $shortcutTestDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
    # File types: the cards exist, need no elevation, run after the tools they
    # point at, and never claim a type Windows will not hand over.
    $associationSettings = @($script:Settings | Where-Object Kind -eq 'Association')
    if ($associationSettings.Count -lt 3) { throw "Expected at least three file type cards, found $($associationSettings.Count)." }
    foreach ($associationSetting in $associationSettings) {
        if ($associationSetting.Tab -ne 'File associations') { throw "'$($associationSetting.Id)' must sit on the File associations tab." }
        if ($associationSetting.RequiresAdmin) { throw "'$($associationSetting.Id)' is a per-account choice and must not ask for administrator approval." }
        if (-not $associationSetting.CanChoose) { throw "'$($associationSetting.Id)' must be reversible." }
        $associationIndex = [array]::IndexOf($settingOrder, $associationSetting.Id)
        if ($associationIndex -lt [array]::IndexOf($settingOrder, @($toolSettings)[-1].Id)) {
            throw "'$($associationSetting.Id)' must be applied after the tools it points at."
        }
    }
    $notepadAssociations = @(($builtInTools | Where-Object Id -eq 'tool-notepadplusplus' | Select-Object -First 1).Associations | ForEach-Object { $_.Extension })
    foreach ($ownedExtension in @('.txt', '.log')) {
        if ($notepadAssociations -contains $ownedExtension) {
            throw "$ownedExtension is owned by the Windows Notepad app through a protected user choice; Dingo must not offer to take it."
        }
    }
    if (-not $notepadAssociations.Count -or $notepadAssociations -notcontains '.json') { throw 'Notepad++ should offer to open .json.' }
    # One card can point different file types at different programs. .dat is a
    # registry hive, so it must go to Registry Explorer, not Timeline Explorer.
    $hiveAssociation = @(($builtInTools | Where-Object Id -eq 'tool-eztools' | Select-Object -First 1).Associations |
        Where-Object Extension -eq '.dat')
    if ($hiveAssociation.Count -ne 1) { throw 'Eric Zimmerman''s tools should offer to open .dat.' }
    if ($hiveAssociation[0].Target -notlike '*RegistryExplorer.exe') { throw '.dat must open with Registry Explorer.' }
    $badExtensionRejected = $false
    try {
        [void](ConvertTo-ToolDefinition ([PSCustomObject]@{
            id='tool-badassoc'; name='Bad'; install=[PSCustomObject]@{ kind='winget'; package='a.b' }
            detect=@([PSCustomObject]@{ kind='command'; command='a.exe' })
            associations=@([PSCustomObject]@{ extension='not-an-extension'; target='C:/Windows/notepad.exe' })
        }))
    } catch { $badExtensionRejected = $true }
    if (-not $badExtensionRejected) { throw 'A file association without a leading dot must be refused.' }
    $sampleAssociation = [PSCustomObject]@{ Scope='User'; Extension='.dingotest'; Target='C:\Windows\System32\notepad.exe'; Description='Test' }
    if ((Get-AssociationProgId $sampleAssociation) -ne 'Dingo.notepad') { throw "Handler names must start with $script:AssociationProgIdPrefix and carry the program name." }
    if ((Join-WordList @('.a')) -ne '.a' -or (Join-WordList @('.a','.b')) -ne '.a and .b' -or (Join-WordList @('.a','.b','.c')) -ne '.a, .b and .c') {
        throw 'The extension list is not being written as readable English.'
    }
    # A key holding only an unnamed default value must never be treated as
    # empty. Getting this wrong deleted the handler Dingo had just put back.
    $emptyKeyTest = 'HKCU:\Software\Classes\.dingoselftest'
    try {
        New-Item -Path $emptyKeyTest -Force | Out-Null
        Set-ItemProperty -Path $emptyKeyTest -Name '(default)' -Value 'Somebody.Else'
        Remove-EmptyExtensionKey '.dingoselftest'
        if (-not (Test-Path -LiteralPath $emptyKeyTest)) { throw 'A file type still holding a handler name was deleted.' }
        Remove-ExtensionHandlerName '.dingoselftest'
        if ((Get-ExtensionHandlerName '.dingoselftest')) { throw 'The handler name was not removed.' }
        Remove-EmptyExtensionKey '.dingoselftest'
        if (Test-Path -LiteralPath $emptyKeyTest) { throw 'An empty file type key was left behind.' }
    } finally {
        Remove-Item -LiteralPath $emptyKeyTest -Recurse -Force -ErrorAction SilentlyContinue
    }
    $toggleCount = @($script:Settings | Where-Object { $_.CanChoose -and $_.Kind -ne 'Package' }).Count
    if ($toggleCount -lt 20) { throw "Expected at least 20 reversible settings, found $toggleCount." }
    "Self-test passed: $($script:Settings.Count) settings; $toggleCount reversible; $($toolSettings.Count) tools."
    exit 0
}

if ($StateSelfTest) {
    foreach ($setting in $script:Settings) {
        $state = Get-SettingState $setting
        [PSCustomObject]@{ Id=$setting.Id; Status=$state.Status; CurrentState=$state.DisplayText; Details=$state.Details; PreferredState=$setting.PreferredState }
    }
    exit 0
}

if ($MachineWorker) {
    $script:LogFile = $WorkerLogPath
    $script:WorkerProgressPath = $ProgressPath
    $script:WorkerCancelPath = $CancelPath
    try {
        Write-Log 'INFO' "Administrator worker started as $([Security.Principal.WindowsIdentity]::GetCurrent().Name) for desktop SID $TargetUserSid."
        if (-not (Test-IsAdministrator)) { throw 'The machine worker was not elevated.' }
        if ($script:ToolRootRejected) { throw $script:ToolRootRejectMessage }
        Write-Log 'INFO' "Administrator worker is using the tools folder $($script:ActiveToolRoot)."

        if ($TargetUserSid -notmatch '^S-\d(?:-\d+)+$') { throw 'The desktop user SID supplied to the administrator step is invalid.' }
        $plan = @(ConvertFrom-JsonList (Get-Content -LiteralPath $PlanPath -Raw))
        Write-Log 'INFO' "Administrator worker received $($plan.Count) change(s)."
        Set-WorkerProgressStep 0 @($plan).Count '' '' 'Starting' 'Administrator approval accepted'
        $results = Invoke-AdministratorPlan $plan $script:Settings $ResultPath
        Write-WorkerResults $results $ResultPath
        exit 0
    } catch {
        Write-Log 'ERROR' "Machine worker fatal error: $($_.Exception.ToString())"
        Write-WorkerResults @((New-ApplyResult '*' @((New-OperationComponent 'Administrator worker' 'Failed' $_.Exception.Message)) $_.Exception.Message)) $ResultPath
        exit 1
    }
}

if ($ToolRoot -and $script:ToolRootRejected -and -not ($MachineWorker -or $ElevationBroker -or $WpfHost)) {
    Write-CliErrorResponse $script:ToolRootRejectMessage 2
    exit 2
}

if ($Apply -or $WhatIf -or $Include -or $Exclude) {
    $exitCode = 0
    if (-not ($Apply -or $WhatIf)) {
        Write-CliErrorResponse 'Use -Apply to make changes, or -WhatIf to preview them.' 2
        exit 2
    }
    # A dry run changes nothing, so it stays available where every process is
    # elevated, such as Windows Sandbox. Only real changes are refused.
    if ((Test-IsAdministrator) -and -not $WhatIf -and (Test-ElevatedAsOtherAccount)) {
        Write-CliErrorResponse 'This elevated window is a different account from the signed-in desktop. Start Dingo from the signed-in desktop account. Dingo will request administrator approval only for settings that need it.' 2 'Apply'
        exit 2
    }
    $elevatedDryRun = [bool]((Test-IsAdministrator) -and $WhatIf)
    if ($elevatedDryRun) {
        Write-CliStatus 'Note: this dry run is elevated, so account settings are read from the elevated account. That is the same account under UAC, but not if you elevated as somebody else.'
    }
    if (-not (Enter-DingoSingleInstance)) {
        Write-CliErrorResponse 'Dingo is already running for this Windows account.' 3 $(if ($WhatIf) { 'WhatIf' } else { 'Apply' })
        exit 3
    }
    try {
        Initialize-Log
        # Dingo started life as a set of tweaks, and that is what a bare command
        # line still does. Installing software is a bigger act than changing a
        # registry value, so the tool cards are reached only when they are asked
        # for by name or by the 'tools' section word.
        $effectiveInclude = if ($Include) { $Include } else { @('tweaks') }
        $selected = @(New-ApplyPlan @(Resolve-QuickApplySettings $script:Settings $effectiveInclude $Exclude))
        if (-not $selected) { throw 'The include/exclude filters selected no settings.' }
        # A quiet behaviour change is a trap, so a run that used the default says
        # out loud which cards it left alone and how to ask for them.
        $skipped = $null
        if (-not $Include) {
            $skippedIds = @($script:Settings | Where-Object { $_.Section -eq 'Tools' } | ForEach-Object { [string]$_.Id })
            if ($skippedIds.Count) {
                $skipped = [PSCustomObject]@{
                    Section = 'Tools'
                    Count = $skippedIds.Count
                    Ids = $skippedIds
                    Reason = 'No -Include was given, so this run applies the Tweaks section only and installs no tools.'
                    Hint = 'Use -Include tools for the tool cards, or -Include tweaks,tools for both.'
                }
            }
        }
        $skippedNotice = if ($skipped) { "$($skipped.Reason) $($skipped.Count) tool card(s) are left alone. $($skipped.Hint)" } else { '' }
        # Settled before any state is read, because reading a state produces the
        # caveats, and a caveat has to know what else this run will do.
        $script:PlannedSettingIds = @($selected | ForEach-Object { [string]$_.Id })
        foreach ($item in $selected) {
            $item.DesiredState = $item.PreferredState
            $item.CurrentState = Get-SettingState $item
        }
        # A run with no window checks installed tools here, so a tool gets the
        # same choice its card would start on. -WhatIf shows that choice.
        if ((Get-InstalledToolsMode) -eq 'Update') {
            foreach ($item in @($selected | Where-Object { $_.Kind -eq 'Package' -and $_.CurrentState.PSObject.Properties['Detection'] -and $_.CurrentState.Detection.Complete })) {
                $tool = @($item.Entries)[0]
                $script:ToolUpdateInfo[$tool.Id] = Get-ToolUpdateStatus $tool
                $item.CurrentState = Get-SettingState $item
                $item.DesiredState = Get-ToolDefaultState $item
            }
        }
        $preflight = @(Test-PlanPreflight $selected)
        $blocked = @($preflight | Where-Object { -not $_.Available })
        if ($WhatIf) {
            $plan = @($selected | ForEach-Object {
                $item = $_
                $check = $preflight | Where-Object Id -eq $item.Id | Select-Object -First 1
                [PSCustomObject]@{
                    Id=$item.Id; Name=$item.Name; Kind=$item.Kind; Scope=$item.DisplayScope; RequiresAdmin=$item.RequiresAdmin
                    Available=$check.Available; PreflightMessage=$check.Message
                    CurrentStatus=$item.CurrentState.Status; CurrentState=$item.CurrentState.DisplayText; State=$item.CurrentState; Target=$item.DesiredState
                    VerificationBasis=(Get-VerificationDescription $item)
                    Advisory=(Get-SettingAdvisory $item)
                }
            })
            $exitCode = if ($blocked) { 2 } else { 0 }
            if ($OutputFormat -eq 'Json') {
                [Console]::Out.WriteLine((ConvertTo-Json -InputObject ([PSCustomObject]@{
                    Version=$script:DingoVersion; Mode='WhatIf'; Success=(-not [bool]$blocked); ExitCode=$exitCode; Changed=$false; Elevated=$elevatedDryRun; Skipped=$skipped; Plan=$plan
                }) -Depth 7))
            } else {
                Write-CliStatus "Dingo dry run: $($selected.Count) change(s) would be made. Nothing was changed."
                if ($skippedNotice) { Write-CliStatus $skippedNotice }
                [Console]::Out.WriteLine(($plan | Format-Table Id,Name,Kind,Scope,RequiresAdmin,Available,CurrentStatus,CurrentState,Target -AutoSize | Out-String -Width 240).TrimEnd())
                foreach ($advised in @($plan | Where-Object Advisory)) { [Console]::Out.WriteLine("[$($advised.Id)] Caveat: $($advised.Advisory)") }
                foreach ($failure in $blocked) { [Console]::Error.WriteLine("[$($failure.Id)] Preflight failed: $($failure.Message)") }
            }
            Write-Log 'INFO' "Quick-apply dry run completed for $($selected.Count) change(s)."
        } else {
            if ($blocked) { throw "Preflight failed: $(@($blocked | ForEach-Object { "[$($_.Id)] $($_.Message)" }) -join '; ')" }
            $planCount = $selected.Count
            Write-CliStatus "Dingo quick apply: applying $planCount change(s)."
            if ($skippedNotice) { Write-CliStatus $skippedNotice }
            Write-Log 'INFO' "Quick apply started for $planCount change(s)."
            if ($skippedNotice) { Write-Log 'INFO' $skippedNotice }
            # A caveat is worth far more before the work starts than in the
            # results afterwards. A dry run has always printed these. A real run
            # did not, so the display language pack, which alone can turn a two
            # minute run into ten, arrived as an unexplained wait.
            foreach ($item in $selected) {
                $advisory = Get-SettingAdvisory $item
                if (-not $advisory) { continue }
                Write-CliStatus "  Note [$($item.Id)]: $advisory"
                Write-Log 'INFO' "Caveat [$($item.Id)]: $advisory"
            }
            $administratorResults = @{}
            $administratorCount = @($selected | Where-Object RequiresAdmin).Count
            if ($administratorCount) {
                # Two counts appear in this output, so say what each one is for.
                # These are the settings Windows must approve; they are applied
                # first, by a second process, and counted out of their own total.
                Write-CliStatus "Step 1 of 2: $administratorCount of the $planCount change(s) need administrator approval."
                $operation = Start-AdministratorChanges $selected
                Wait-AdministratorChangesOnConsole $operation
                $administratorResults = Complete-AdministratorChanges $operation
            }
            # Every selected setting passes through here, approved ones included:
            # this is where each one is finished off and its final state read
            # back. So this count is the whole plan, not the administrator part.
            Write-CliStatus "Step 2 of 2: applying and checking all $planCount change(s)."
            $results = New-Object System.Collections.ArrayList
            $stepNumber = 0
            foreach ($item in $selected) {
                $stepNumber++
                Write-CliStatus "  $stepNumber/$planCount [$($item.Id)] Applying $($item.DesiredState)..."
                $result = Invoke-SettingChange $item $administratorResults
                [void]$results.Add($result)
                Write-CliStatus "  $stepNumber/$planCount [$($item.Id)] $($result.Outcome): $($item.CurrentState.DisplayText)"
            }
            $restartExplorer = @($results | Where-Object Outcome -ne 'Failed' | ForEach-Object {
                $resultId = $_.Id
                $selected | Where-Object { $_.Id -eq $resultId -and $_.RestartExplorer }
            }).Count -gt 0
            $resultRows = @($results | ForEach-Object {
                $item = $selected | Where-Object Id -eq $_.Id | Select-Object -First 1
                [PSCustomObject]@{ Id=$_.Id; Outcome=$_.Outcome; CurrentStatus=$item.CurrentState.Status; CurrentState=$item.CurrentState.DisplayText; State=$item.CurrentState; VerificationBasis=(Get-VerificationDescription $item); Message=$_.Message; Components=$_.Components }
            })
            $succeeded = @($results | Where-Object Outcome -eq 'Succeeded').Count
            $partial = @($results | Where-Object Outcome -eq 'PartiallyApplied').Count
            $failed = @($results | Where-Object Outcome -eq 'Failed').Count
            if ($partial -or $failed) { $exitCode = 1 }
            if ($OutputFormat -eq 'Json') {
                [Console]::Out.WriteLine((ConvertTo-Json -InputObject ([PSCustomObject]@{
                    Version=$script:DingoVersion; Mode='Apply'; Success=($exitCode -eq 0); ExitCode=$exitCode; Skipped=$skipped
                    Summary=[PSCustomObject]@{Succeeded=$succeeded;PartiallyApplied=$partial;Failed=$failed}
                    RestartRequired=[bool](@($results | Where-Object RestartRequired).Count); LogPath=$script:LogFile; Results=$resultRows
                }) -Depth 9))
            } else {
                [Console]::Out.WriteLine(($resultRows | Format-Table Id,Outcome,CurrentState,Message -AutoSize | Out-String -Width 220).TrimEnd())
                Write-CliStatus "Dingo finished: $succeeded succeeded; $partial partially applied; $failed failed. Log: $script:LogFile"
            }
            foreach ($line in @(Get-RunFollowUpLines $results $selected)) {
                Write-CliStatus "Next: $line"
                Write-Log 'INFO' "Follow-up: $line"
            }
            # Last of all, because closing File Explorer repaints every console
            # on the desktop. Doing it earlier redraws stale lines over the
            # results table, and the run then looks like it went wrong.
            if ($restartExplorer -and -not $NoRestartExplorer) {
                Write-CliStatus 'Restarting File Explorer to finish. The desktop blinks once.'
                [void](Restart-DesktopExplorer)
            }
            Write-Log 'INFO' "Quick apply finished: $succeeded succeeded; $partial partially applied; $failed failed."
        }
    } catch {
        Write-CliErrorResponse $_.Exception.Message 2 $(if ($WhatIf) { 'WhatIf' } else { 'Apply' })
        Write-Log 'ERROR' "Quick apply failed: $($_.Exception.ToString())"
        $exitCode = 2
    } finally {
        Exit-DingoSingleInstance
    }
    exit $exitCode
}

# The UI self-test builds the window, checks it, and closes it without changing
# anything, so it must stay runnable where every process is elevated, such as
# Windows Sandbox. The other self-tests already run before this guard.
if ((Test-IsAdministrator) -and -not $UiSelfTest -and (Test-ElevatedAsOtherAccount)) {
    Add-Type -AssemblyName PresentationFramework
    $message = @(
        'Dingo was started as an administrator account that is not the signed-in desktop account. Close this window and start it normally.',
        '',
        'Double-click Start-Dingo.cmd. Do not use "Run as administrator".',
        '',
        'Dingo must keep the main window in your signed-in account so settings such as Taskbar Widgets affect your desktop. It will ask for administrator credentials automatically when a whole-computer setting needs them.'
    ) -join [Environment]::NewLine
    [System.Windows.MessageBox]::Show($message, 'Start Dingo normally', 'OK', 'Warning') | Out-Null
    exit 2
}

Initialize-Log
if (Test-IsAdministrator) { Write-Log 'INFO' 'Dingo is elevated, and it runs as the signed-in desktop account. Continuing.' }
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Dingo - Windows 11 DFIR Tweaks and Tools" Width="1280" Height="820" MinWidth="980" MinHeight="640"
        WindowStartupLocation="CenterScreen" Background="#F4F6F8" FontFamily="Segoe UI">
  <Window.Resources>
    <Style TargetType="Button"><Setter Property="Padding" Value="13,8"/><Setter Property="Margin" Value="0,0,8,0"/></Style>
    <Style TargetType="RadioButton"><Setter Property="Margin" Value="0,4,14,2"/><Setter Property="FontSize" Value="14"/></Style>
    <Style x:Key="SelectionToggleStyle" TargetType="{x:Type ToggleButton}">
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="22"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type ToggleButton}">
            <Grid Background="Transparent">
              <Border x:Name="FocusRing" BorderBrush="#0B6EBD" BorderThickness="2" CornerRadius="13" Margin="-3" Opacity="0"/>
              <Border x:Name="Track" Background="#A9B7C5" BorderBrush="#8FA1B2" BorderThickness="1" CornerRadius="11">
                <Ellipse x:Name="Thumb" Width="16" Height="16" Margin="2" HorizontalAlignment="Left" Fill="White"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Track" Property="Background" Value="#0B6EBD"/>
                <Setter TargetName="Track" Property="BorderBrush" Value="#0B6EBD"/>
                <Setter TargetName="Thumb" Property="HorizontalAlignment" Value="Right"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="FocusRing" Property="Opacity" Value="1"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.5"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid Margin="18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>
    <Grid Grid.Row="0" Margin="0,0,0,12">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel Grid.Column="0">
        <TextBlock Name="TitleText" Text="Dingo - Windows 11 DFIR Tweaks and Tools" FontSize="25" FontWeight="SemiBold" Foreground="#17212B"/>
        <TextBlock Name="IntroText" Text="Tweaks changes Windows settings. Tools installs analyst software and wires it up. Options is about Dingo itself. Nothing changes until you click Apply selected changes." Foreground="#52606D" FontSize="14" TextWrapping="Wrap" Margin="0,4,0,0"/>
      </StackPanel>
      <TextBlock Name="VersionText" Grid.Column="1" Text="" Foreground="#52606D" FontSize="13" VerticalAlignment="Top" HorizontalAlignment="Right" Margin="16,6,0,0"/>
    </Grid>
    <TabControl Name="SectionTabs" Grid.Row="2" FontSize="14">
      <TabItem Header="Tweaks">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <WrapPanel Grid.Row="0" Margin="8,10,8,0">
            <Button Name="AllPreferredButton" Content="Choose all my preferred settings" Background="#E5F2FF"/>
            <Button Name="NeededButton" Content="Select only settings that need changing"/>
            <TextBlock Text="These two buttons act on the Tweaks section only." VerticalAlignment="Center" Foreground="#52606D" Margin="12,0,0,0"/>
          </WrapPanel>
        <TabControl Name="TweakTabs" Grid.Row="1" BorderThickness="0" Margin="0,6,0,0" FontSize="14"/>
        </Grid>
      </TabItem>
      <TabItem Header="Tools">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <WrapPanel Grid.Row="0" Margin="8,10,8,0">
            <Button Name="AllToolsButton" Content="Choose all tools" Background="#E5F2FF"/>
            <Button Name="MissingToolsButton" Content="Select only tools missing or out of date"/>
            <TextBlock Text="These two buttons act on the Tools section only." VerticalAlignment="Center" Foreground="#52606D" Margin="12,0,0,0"/>
          </WrapPanel>
        <TabControl Name="ToolTabs" Grid.Row="1" BorderThickness="0" Margin="0,6,0,0" FontSize="14">
          <TabItem Header="Install tools">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Border Background="#E8F6EE" Padding="12" Margin="8">
                <TextBlock Name="ToolsScopeText" Text="Analyst tools. Dingo checks whether each one is already installed, and installs the missing ones with winget. Dingo never removes a tool." TextWrapping="Wrap"/>
              </Border>
              <Grid Grid.Row="1" Margin="8,0,8,6">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <TextBox Name="ToolFilterTextBox" Grid.Column="0" Padding="6,5" VerticalAlignment="Center" AutomationProperties.Name="Search the tool list"/>
                <Button Name="ToolFilterClearButton" Grid.Column="1" Content="Clear" Margin="8,0,0,0"/>
                <TextBlock Name="ToolFilterCountText" Grid.Column="2" Text="" VerticalAlignment="Center" Foreground="#52606D" Margin="12,0,4,0"/>
              </Grid>
              <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel Name="ToolSettingsPanel" Margin="8,0,8,8"/>
              </ScrollViewer>
            </Grid>
          </TabItem>
          <TabItem Header="Tool shortcuts">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Border Background="#E8F6EE" Padding="12" Margin="8">
                <TextBlock Name="ShortcutsScopeText" Text="Ways to reach the tools you installed: Start menu and Desktop shortcuts, and launchers that let you run the command-line tools from any folder." TextWrapping="Wrap"/>
              </Border>
              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel Name="ShortcutSettingsPanel" Margin="8,0,8,8"/>
              </ScrollViewer>
            </Grid>
          </TabItem>
          <TabItem Header="File associations">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Border Background="#E8F6EE" Padding="12" Margin="8">
                <TextBlock Name="AssociationScopeText" Text="Which program opens which file type. These are your account's choices, so no administrator approval is needed." TextWrapping="Wrap"/>
              </Border>
              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel Name="AssociationSettingsPanel" Margin="8,0,8,8"/>
              </ScrollViewer>
            </Grid>
          </TabItem>
        </TabControl>
        </Grid>
      </TabItem>
      <TabItem Header="Options">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <Border Background="#EEF1F4" Padding="12" Margin="8">
            <TextBlock Text="How Dingo behaves when it runs. These are not Windows settings, and nothing here is changed on your computer." TextWrapping="Wrap"/>
          </Border>
          <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
          <StackPanel Margin="20,8,20,8">
            <TextBlock Text="When applying changes" FontWeight="SemiBold" Foreground="#17212B" Margin="0,8,0,6"/>
            <CheckBox Name="RestartExplorerCheckBox" Content="Restart File Explorer when finished" IsChecked="True"/>
            <TextBlock Text="Some File Explorer and taskbar changes only appear after Explorer restarts. Dingo restarts it only when a change it applied needs it." TextWrapping="Wrap" Foreground="#52606D" Margin="24,4,0,0"/>
            <TextBlock Text="Where tools are installed" FontWeight="SemiBold" Foreground="#17212B" Margin="0,20,0,6"/>
            <TextBlock Text="Some tools have no installer of their own, so Dingo puts those in this folder. A tool that carries its own installer is not affected. Changing this does not move a tool that is already installed, and does not remove the old folder." TextWrapping="Wrap" Foreground="#52606D" Margin="0,0,0,8"/>
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox Name="ToolRootTextBox" Grid.Column="0" VerticalAlignment="Center" Padding="6,5" FontFamily="Consolas"/>
              <Button Name="ToolRootBrowseButton" Grid.Column="1" Content="Browse" Margin="8,0,0,0"/>
            </Grid>
            <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
              <Button Name="ToolRootSaveButton" Content="Save tools folder"/>
              <Button Name="ToolRootDefaultButton" Content="Use the default folder"/>
            </StackPanel>
            <TextBlock Name="ToolRootStatusText" Text="" TextWrapping="Wrap" Foreground="#52606D" Margin="0,8,0,0"/>
            <TextBlock Text="Tools that are already installed" FontWeight="SemiBold" Foreground="#17212B" Margin="0,20,0,6"/>
            <TextBlock Text="When the window opens, Dingo looks for a newer version of each installed tool and says on its card what it found. This choice decides which choice those cards start on. You can still change any card by hand." TextWrapping="Wrap" Foreground="#52606D" Margin="0,0,0,8"/>
            <RadioButton Name="InstalledToolsUpdateRadio" GroupName="InstalledTools" Content="Start an out-of-date tool on Update installed tool" Margin="0,0,0,4"/>
            <RadioButton Name="InstalledToolsKeepRadio" GroupName="InstalledTools" Content="Start every tool on Install if missing, which leaves it at the version it is"/>
            <TextBlock Name="InstalledToolsStatusText" Text="" TextWrapping="Wrap" Foreground="#52606D" Margin="0,8,0,0"/>
            <TextBlock Text="Logs" FontWeight="SemiBold" Foreground="#17212B" Margin="0,20,0,6"/>
            <TextBlock Text="Dingo writes what it read and what it changed to a log file for this run." TextWrapping="Wrap" Foreground="#52606D" Margin="0,0,0,6"/>
            <TextBlock Name="LogPathText" Text="" TextWrapping="Wrap" Foreground="#52606D" FontFamily="Consolas" Margin="0,0,0,8"/>
            <Button Name="OpenLogButton" Content="Open log folder" HorizontalAlignment="Left" Margin="0"/>
          </StackPanel>
          </ScrollViewer>
        </Grid>
      </TabItem>
    </TabControl>
    <ProgressBar Name="ProgressBar" Grid.Row="3" Height="8" Margin="0,10,0,8" Minimum="0" Maximum="100"/>
    <Grid Grid.Row="4">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <TextBlock Name="SummaryText" Grid.Row="0" Text="Reading current settings..." VerticalAlignment="Center" Foreground="#334E68" TextWrapping="Wrap" Margin="0,0,0,6"/>
      <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right">
        <TextBlock Name="AdminSummaryText" Visibility="Collapsed" VerticalAlignment="Center" Foreground="#8A4B08" FontWeight="SemiBold" TextWrapping="Wrap" MaxWidth="250" Margin="0,0,14,0"/>
        <Button Name="StopButton" Content="Stop" Visibility="Collapsed" Background="#FCE9E7" Foreground="#8A2B21" FontWeight="SemiBold"/>
        <Button Name="RefreshButton" Content="Read settings again"/>
        <Button Name="UncheckButton" Content="Clear all selections"/>
        <Button Name="ApplyButton" Content="Apply selected changes" Background="#0B6EBD" Foreground="White" FontWeight="SemiBold"/>
      </StackPanel>
    </Grid>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)
$script:DingoWindow = $window
foreach ($name in @('TitleText','IntroText','VersionText','SectionTabs','TweakTabs','ToolTabs','ToolsScopeText','ShortcutsScopeText','AssociationScopeText','ToolFilterTextBox','ToolFilterClearButton','ToolFilterCountText','ToolSettingsPanel','ShortcutSettingsPanel','AssociationSettingsPanel','AllPreferredButton','NeededButton','AllToolsButton','MissingToolsButton','UncheckButton','RefreshButton','RestartExplorerCheckBox','StopButton','ProgressBar','SummaryText','AdminSummaryText','LogPathText','OpenLogButton','ToolRootTextBox','ToolRootBrowseButton','ToolRootSaveButton','ToolRootDefaultButton','ToolRootStatusText','InstalledToolsUpdateRadio','InstalledToolsKeepRadio','InstalledToolsStatusText','ApplyButton')) {
    Set-Variable -Name $name -Value $window.FindName($name) -Scope Script
}
# One tab per area of Windows. The pills on each card say who a tweak affects,
# so the tab does not have to.
$script:TweakPanels = @{}
foreach ($tabName in (Get-TweakTabOrder)) {
    $scroll = New-Object Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'
    $scroll.HorizontalScrollBarVisibility = 'Disabled'
    $panel = New-Object Windows.Controls.StackPanel
    $panel.Margin = '8,8,8,8'
    $scroll.Content = $panel
    $tabItem = New-Object Windows.Controls.TabItem
    $tabItem.Header = $tabName
    $tabItem.Content = $scroll
    [void]$TweakTabs.Items.Add($tabItem)
    $script:TweakPanels[$tabName] = $panel
}
# Kept in both texts below, so a catalogue warning does not hide it.
$toolLicenceText = "Each tool has its own licence, and Dingo's licence does not cover it. Read each tool's licence and accept its terms before you use it."
$ToolsScopeText.Text = "Install if missing installs a missing tool and leaves one that is there alone. Update installed tool fetches a newer version. A card with a newer version out starts on Update installed tool; the Options tab can turn that off. Dingo never removes a tool. Add more tools with Tools.json beside Dingo.ps1. Shortcuts and command-line access are on the next tab. $toolLicenceText"
if ($script:ToolCatalogWarning) {
    $ToolsScopeText.Text = "$($script:ToolCatalogWarning) The built-in tool list is being used instead. $toolLicenceText"
    $ToolsScopeText.Foreground = '#8A2B21'
}
$VersionText.Text = "Version $($script:DingoVersion)"
$LogPathText.Text = [string]$script:LogFile
$ToolRootTextBox.Text = $script:ActiveToolRoot
# The tools folder is changed here too, so it is locked while a plan runs.
$script:ActionButtons = @($ApplyButton,$AllPreferredButton,$NeededButton,$AllToolsButton,$MissingToolsButton,$UncheckButton,$RefreshButton,
    $ToolRootTextBox,$ToolRootBrowseButton,$ToolRootSaveButton,$ToolRootDefaultButton,$InstalledToolsUpdateRadio,$InstalledToolsKeepRadio)

function Set-ToolRootStatus([string]$Text, [bool]$IsProblem) {
    $ToolRootStatusText.Text = $Text
    $ToolRootStatusText.Foreground = if ($IsProblem) { '#8A2B21' } else { '#52606D' }
}

function Show-ToolRootInUse([string]$Prefix) {
    $text = "Tools without their own installer go in $($script:ActiveToolRoot). Command-line launchers go in $($script:ShimDirectory)."
    Set-ToolRootStatus (("$Prefix $text").Trim()) $false
}

function Save-ToolRootChoice([string]$Wanted) {
    $reason = Test-ToolRootIsUsable $Wanted
    if ($reason) { Set-ToolRootStatus $reason $true; return }
    try {
        $resolved = Save-DingoToolRootPreference $Wanted
        [void](Set-DingoToolRoot $resolved)
        $ToolRootTextBox.Text = $resolved
    } catch {
        Set-ToolRootStatus "The tools folder was not changed. $($_.Exception.Message)" $true
        return
    }
    # A tool card reports what is on disk, so the cards are read again with the
    # new folder. Nothing on disk is moved or removed.
    Show-ToolRootInUse 'Saved.'
    $saved = $ToolRootStatusText.Text
    Stop-ToolUpdateCheck
    $script:ToolUpdateInfo = @{}
    Update-CurrentStates
    Start-ToolUpdateCheck
    Set-ToolRootStatus $saved $false
}

# Say straight away where tools go, or why the saved folder was not used.
if ($script:ToolRootWarning) { Set-ToolRootStatus $script:ToolRootWarning $true } else { Show-ToolRootInUse '' }

function Show-InstalledToolsMode([string]$Prefix = '') {
    $text = if ((Get-InstalledToolsMode) -eq 'Keep') {
        'Every tool card starts on Install if missing. Apply leaves a tool that is already installed at the version it is, unless you choose Update installed tool on its card.'
    } else {
        'A tool card with a newer version out starts on Update installed tool. An up-to-date tool starts on Install if missing, and Apply leaves it alone.'
    }
    if ($InstalledTools) { $text += ' The command line chose this for this run only. Pick a choice here to save it for later runs too.' }
    $InstalledToolsStatusText.Text = ("$Prefix $text").Trim()
}

function Save-InstalledToolsChoice([string]$Wanted) {
    if ($Wanted -eq (Get-InstalledToolsMode)) { return }
    try { Save-DingoInstalledToolsPreference $Wanted }
    catch {
        $InstalledToolsStatusText.Text = "The choice was used for this run but not saved. $($_.Exception.Message)"
        $script:InstalledToolsMode = $Wanted
        return
    }
    $script:InstalledToolsMode = $Wanted
    # A card's colour says whether Apply would act on it, and that depends on
    # this choice, so the tool cards are read again. Nothing else changes.
    $tools = @($script:Settings | Where-Object Kind -eq 'Package')
    foreach ($item in $tools) { $item.CurrentState = Get-SettingState $item }
    Set-ToolDefaultChoices $tools
    Refresh-UI
    Show-InstalledToolsMode 'Saved.'
}

$InstalledToolsUpdateRadio.IsChecked = (Get-InstalledToolsMode) -eq 'Update'
$InstalledToolsKeepRadio.IsChecked = (Get-InstalledToolsMode) -eq 'Keep'
Show-InstalledToolsMode


function Show-StopButton([bool]$Visible) {
    $StopButton.Visibility = if ($Visible) { 'Visible' } else { 'Collapsed' }
    $StopButton.IsEnabled = $Visible
    $StopButton.Content = 'Stop'
}

function Set-ActionButtonsEnabled([bool]$Enabled) {
    # Everything that starts work or changes a choice is locked while a plan
    # runs. The sections themselves are not: disabling the tab control froze
    # scrolling and tab switching too, so a card finishing on another tab could
    # not be seen. Reading is allowed, changing is not.
    foreach ($control in $script:ActionButtons) { $control.IsEnabled = $Enabled }
    $RestartExplorerCheckBox.IsEnabled = $Enabled
    foreach ($item in $script:Settings) {
        if ($item.PSObject.Properties['ApplyControl']) { $item.ApplyControl.IsEnabled = $Enabled }
        if ($item.PSObject.Properties['ChoiceControls']) {
            foreach ($choice in $item.ChoiceControls) { $choice.IsEnabled = $Enabled }
        }
    }
}

# ContentRendered starts the initial state scan. Prevent actions from using the
# placeholder/partially read state before that scan has finished.
Set-ActionButtonsEnabled $false

function New-CardText {
    param([string]$Text, [double]$Size = 13, [string]$Weight = 'Normal', [string]$Colour = '#243B53')
    $control = New-Object Windows.Controls.TextBlock
    $control.Text = $Text
    $control.FontSize = $Size
    $control.FontWeight = $Weight
    $control.Foreground = $Colour
    $control.TextWrapping = 'Wrap'
    $control.Margin = '0,1,8,2'
    return $control
}

function Add-CardColumn($Grid, $Control, [int]$Column) {
    [Windows.Controls.Grid]::SetColumn($Control, $Column)
    [void]$Grid.Children.Add($Control)
}

# The words and colours of the pill that says who a tweak affects.
function Get-ScopePill([string]$DisplayScope) {
    switch ($DisplayScope) {
        'User' { [PSCustomObject]@{ Text='Account only'; Background='#EAF4FF'; Foreground='#1D4E89'; ToolTip='This setting changes only the Windows account you are signed in with. Other accounts on this computer are left alone.' } }
        'System' { [PSCustomObject]@{ Text='Whole computer'; Background='#E4E7EB'; Foreground='#323F4B'; ToolTip='This setting changes the whole computer, so it affects every account that signs in to it.' } }
        'Both' { [PSCustomObject]@{ Text='Account + computer'; Background='#F2EBFF'; Foreground='#5B3A99'; ToolTip='This setting has two parts: one for the account you are signed in with, and one for the whole computer.' } }
        default { throw "Unknown display scope '$DisplayScope'." }
    }
}

function New-CardPill([string]$Text, [string]$Background, [string]$Foreground, [string]$ToolTip) {
    $pill = New-Object Windows.Controls.Border
    $pill.Background = $Background
    $pill.CornerRadius = '9'
    $pill.Padding = '7,2'
    $pill.Margin = '0,0,6,0'
    $pill.HorizontalAlignment = 'Left'
    $pill.ToolTip = $ToolTip
    $pillText = New-CardText $Text 10 'SemiBold' $Foreground
    $pillText.Margin = '0'
    $pill.Child = $pillText
    return $pill
}

function Request-AdministratorStop($Pending) {
    # Two ways to stop, because only one of them is available at a time. Before
    # the Windows approval prompt is answered there is no elevated process yet,
    # so the broker can simply be closed. Afterwards the worker runs elevated
    # and this window cannot kill it, so it is asked to stop instead.
    if (-not $Pending) { return $false }
    # Read when the results come in, so the cards not yet started are skipped,
    # the ones that need no administrator included.
    $script:ApplyStopRequested = $true
    $asked = $false
    if ($Pending.CancelPath) {
        try {
            Write-Utf8FileAtomically $Pending.CancelPath 'stop'
            $asked = $true
        } catch {
            Write-Log 'WARN' "Could not write the stop request: $($_.Exception.Message)"
        }
    }
    $started = $Pending.PSObject.Properties['LastProgress'] -and $Pending.LastProgress
    if (-not $started -and $Pending.Process -and -not $Pending.Process.HasExited) {
        # Nothing has been applied yet, so closing the broker cancels the whole
        # thing cleanly, prompt and all.
        try { $Pending.Process.Kill() } catch { Write-Log 'WARN' "Could not close the elevation broker: $($_.Exception.Message)" }
        $asked = $true
    }
    Write-Log 'WARN' 'The user asked Dingo to stop the administrator step.'
    return $asked
}

function Update-AdministratorProgress($Pending) {
    $totalElapsed = Format-Duration ((Get-Date) - $Pending.Started)
    $progress = Read-WorkerProgressFile $Pending.ProgressPath
    if ($progress) {
        $Pending | Add-Member -NotePropertyName LastProgress -NotePropertyValue $progress -Force
    } elseif ($Pending.PSObject.Properties['LastProgress']) {
        # The worker replaces this file about twice a second, so a read can land
        # mid-write. Keep showing the last good reading rather than pretending
        # the worker has not started.
        $progress = $Pending.LastProgress
    }
    if (-not $progress) {
        # Nothing has ever been published, which almost always means the Windows
        # approval prompt is still on screen.
        $ProgressBar.IsIndeterminate = $true
        $SummaryText.Text = "Waiting for administrator approval ($totalElapsed). Accept the Windows prompt to let Dingo continue."
        return
    }
    $finished = @(Read-WorkerFinishedIds $Pending.ResultPath)
    $total = [int]$progress.Total
    $index = [int]$progress.Index
    $name = [string]$progress.Name
    $phase = [string]$progress.Phase
    $detail = [string]$progress.Detail
    # Each card says where it stands, so a long step never looks like a hang.
    foreach ($planned in @($Pending.Selected | Where-Object RequiresAdmin)) {
        $card = $script:Settings | Where-Object Id -eq $planned.Id | Select-Object -First 1
        if (-not $card -or -not $card.PSObject.Properties['DetailsControl']) { continue }
        $text = if ($finished -contains [string]$planned.Id) {
            'Administrator part finished; waiting to verify.'
        } elseif ([string]$progress.Id -eq [string]$planned.Id) {
            if ($detail) { $detail } else { 'Working...' }
        } else {
            'Waiting for the administrator step...'
        }
        $card.Details = $text
        $card.DetailsControl.Text = $text
    }
    if ($total -gt 0 -and $finished.Count -le $total) {
        $ProgressBar.IsIndeterminate = $false
        $ProgressBar.Value = [math]::Round(($finished.Count / $total) * 100)
    }
    $stepElapsed = ''
    try {
        if ($progress.StepStarted) { $stepElapsed = Format-Duration ((Get-Date) - [datetime]::Parse([string]$progress.StepStarted)) }
    } catch { $stepElapsed = '' }
    $heading = if ($index -ge 1 -and $total -ge 1 -and $name) {
        "Administrator step $index of ${total}: $name"
    } else {
        'Administrator step starting'
    }
    $body = if ($detail) { ' - ' + $detail.TrimEnd('.',' ') + '.' } else { '.' }
    $clock = if ($stepElapsed) { " $stepElapsed on this step, $totalElapsed in total." } else { " $totalElapsed elapsed." }
    $done = if ($total -ge 1) { " $($finished.Count) of $total finished." } else { '' }
    $hint = if ($phase -eq 'Downloading') { ' A language pack comes from Windows Update, so this step is the slow one.' } else { '' }
    $SummaryText.Text = "$heading$body$clock$done$hint"
}

function Request-EarlyLanguagePack {
    # A display pack is about ten minutes of Windows work that nothing else in
    # the plan depends on. On a test VM almost all of it was Windows unpacking
    # and installing, not downloading, so it cannot be made smaller. It can be
    # started sooner: the moment the card is selected, so it runs while the
    # person chooses everything else instead of after Apply.
    # Read with Get-Variable: the test suites load Dingo one function at a time
    # and never run the assignments at the top of the file.
    foreach ($name in @('UiSelfTest','ApplyInProgress','EarlyPackDeclined')) {
        if (Get-Variable -Name $name -Scope Script -ValueOnly -ErrorAction SilentlyContinue) { return }
    }
    if ($null -eq (Get-Variable -Name EarlyPackTried -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) { return }
    $running = Get-Variable -Name EarlyPack -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($running -and $running.State -in @('Asking','Running')) { return }
    $item = @($script:Settings | Where-Object { $_.Kind -eq 'Language' -and $_.Selected }) | Select-Object -First 1
    if (-not $item) { return }
    if (-not (Test-SettingNeedsLanguageDownload $item)) { return }
    $packs = Get-EarlyPackCandidates $item
    # One try per choice. A failure is left to Apply, which tries again and
    # reports it on the card.
    if (-not $packs -or $script:EarlyPackTried.ContainsKey($packs)) { return }
    $script:EarlyPackTried[$packs] = $true
    $statusPath = Join-Path $env:TEMP "Dingo-earlypack-$([Guid]::NewGuid().ToString('N')).json"
    $logPath = if ($script:LogFile) { [IO.Path]::ChangeExtension($script:LogFile, '.language-pack.log') } else { '' }
    # UAC goes through the broker, as it does for Apply, so the window never
    # waits on the prompt.
    $arguments = '-NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -ElevationBroker -EarlyLanguagePack -LanguagePacks "{1}" -ResultPath "{2}" -WorkerLogPath "{3}"' -f $PSCommandPath,$packs,$statusPath,$logPath
    try {
        $process = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $arguments -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        Write-Log 'WARN' "The early display-pack install could not start, so Apply will do it: $($_.Exception.Message)"
        return
    }
    Write-Log 'INFO' "Asked for administrator approval to start the $packs display pack early (process $($process.Id)); its log is $logPath."
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(2)
    $script:EarlyPack = [PSCustomObject]@{ Process=$process; Packs=$packs; StatusPath=$statusPath; Timer=$timer; State='Asking'; Item=$item }
    Update-CardAdvisory $item
    $timer.Add_Tick({
        param($sender,$eventArgs)
        $early = $script:EarlyPack
        if (-not $early) { $sender.Stop(); return }
        $status = $null
        try { if (Test-Path -LiteralPath $early.StatusPath -PathType Leaf) { $status = ConvertFrom-Json (Read-SharedTextFile $early.StatusPath) } } catch { }
        $exited = $early.Process.HasExited
        $state = if ($status) { [string]$status.State } elseif ($exited) { 'Failed' } else { $early.State }
        if ($state -ne $early.State) {
            $early.State = $state
            if ($state -eq 'Running') { Write-Log 'INFO' "Administrator approval given; Windows is installing the $($early.Packs) display pack in the background." }
            Update-CardAdvisory $early.Item
        }
        if (-not $exited) { return }
        $sender.Stop()
        Remove-Item -LiteralPath $early.StatusPath -Force -ErrorAction SilentlyContinue
        $message = if ($status) { [string]$status.Message } else { 'it stopped without saying why' }
        switch ($state) {
            'Done' {
                Write-Log 'INFO' "The early display-pack install finished; $($status.Pack) carries the interface."
                Clear-DisplayPackCache
                if (-not $script:ApplyInProgress) { $SummaryText.Text = "The display pack for $($early.Item.DesiredState) is installed. Click Apply selected changes to switch to it." }
            }
            'Declined' {
                $script:EarlyPackDeclined = $true
                Write-Log 'INFO' "The early display-pack install did not start, so Apply will do it: $message"
            }
            'Running' {
                # The process ended without writing its last word.
                $early.State = 'Failed'
                Write-Log 'WARN' 'The early display-pack process ended while still marked as running; Apply will check the pack again.'
            }
            default { Write-Log 'WARN' "The early display-pack install did not finish ($state), so Apply will try again: $message" }
        }
        Update-CardAdvisory $early.Item
    })
    $timer.Start()
}

function Update-SelectionSummary {
    $selected = @($script:Settings | Where-Object Selected)
    $selectedAdmin = @($selected | Where-Object RequiresAdmin)
    $ApplyButton.Content = if ($selected.Count) {
        "Apply $($selected.Count) selected change$(if ($selected.Count -eq 1) { '' } else { 's' })"
    } else {
        'Apply selected changes'
    }
    if ($selectedAdmin.Count) {
        $AdminSummaryText.Text = "$($selectedAdmin.Count) selected setting$(if ($selectedAdmin.Count -eq 1) { '' } else { 's' }) require$(if ($selectedAdmin.Count -eq 1) { 's' }) administrator approval"
        $AdminSummaryText.Visibility = 'Visible'
    } else {
        $AdminSummaryText.Text = ''
        $AdminSummaryText.Visibility = 'Collapsed'
    }
    Request-EarlyLanguagePack
}

function Update-CardAdvisory($Item) {
    # The caveat depends on the choice, so it is recomputed rather than frozen
    # at the moment the card was drawn.
    if (-not $Item.PSObject.Properties['AdvisoryControl'] -or -not $Item.AdvisoryControl) { return }
    $note = Get-SettingAdvisory $Item
    $Item.AdvisoryControl.Text = if ($note) { "Note: $note" } else { '' }
    $Item.AdvisoryControl.Parent.Visibility = if ($note) { 'Visible' } else { 'Collapsed' }
}

function New-SettingCard($Item) {
    $border = New-Object Windows.Controls.Border
    $border.Background = 'White'
    $border.BorderBrush = '#D6DEE6'
    $border.BorderThickness = '1'
    $border.CornerRadius = '4'
    $border.Padding = '12'
    $border.Margin = '0,0,0,8'

    $grid = New-Object Windows.Controls.Grid
    foreach ($width in @(58,315,220,300,200)) {
        $column = New-Object Windows.Controls.ColumnDefinition
        $column.Width = $width
        [void]$grid.ColumnDefinitions.Add($column)
    }

    $applyCheck = New-Object Windows.Controls.Primitives.ToggleButton
    $applyCheck.Style = $window.FindResource('SelectionToggleStyle')
    $applyCheck.IsChecked = $Item.Selected
    $applyCheck.VerticalAlignment = 'Top'
    $applyCheck.Margin = '5,7,0,0'
    $applyCheck.ToolTip = 'Include this setting in the next apply.'
    [System.Windows.Automation.AutomationProperties]::SetName($applyCheck, "Select $($Item.Name) for changes")
    $applyCheck.Tag = $Item
    $applyCheck.Add_Checked({ param($sender,$eventArgs) $sender.Tag.Selected = $true; Update-SelectionSummary })
    $applyCheck.Add_Unchecked({ param($sender,$eventArgs) $sender.Tag.Selected = $false; Update-SelectionSummary })
    Add-CardColumn $grid $applyCheck 0

    $about = New-Object Windows.Controls.StackPanel
    [void]$about.Children.Add((New-CardText $Item.Name 15 'SemiBold' '#17212B'))
    # A tweak's tab already names its area, so its card shows who it affects
    # instead. A tool card keeps its category, because its tab does not say it.
    if ($Item.Section -ne 'Tweaks') {
        [void]$about.Children.Add((New-CardText $Item.Category 11 'SemiBold' '#627D98'))
    }
    $descriptionText = New-CardText $Item.Description 12 'Normal' '#52606D'
    [void]$about.Children.Add($descriptionText)
    $pills = New-Object Windows.Controls.WrapPanel
    $pills.Margin = '0,7,0,0'
    $scopeBadge = $null
    if ($Item.Section -eq 'Tweaks') {
        $scopePill = Get-ScopePill $Item.DisplayScope
        $scopeBadge = New-CardPill $scopePill.Text $scopePill.Background $scopePill.Foreground $scopePill.ToolTip
        [void]$pills.Children.Add($scopeBadge)
    }
    $adminBadge = $null
    if ($Item.RequiresAdmin) {
        $adminToolTip = if ($Item.DisplayScope -eq 'User') {
            'This setting affects only your account, but Windows protects its policy value and requires administrator approval to change it.'
        } else {
            'This setting includes a computer-wide change and requires administrator approval.'
        }
        $adminBadge = New-CardPill 'Admin approval required' '#FFF4DF' '#8A4B08' $adminToolTip
        [void]$pills.Children.Add($adminBadge)
    }
    if ($pills.Children.Count) { [void]$about.Children.Add($pills) }
    # Show a caveat that applying the setting cannot resolve, so the card never
    # implies a result Windows or the target application will not honour.
    $advisory = Get-SettingAdvisory $Item
    # Built whether or not there is a caveat right now, and hidden when there is
    # none. A note that only exists when the card is first drawn could never
    # appear later, and a card with a list of choices can earn one at any time.
    $advisoryBorder = New-Object Windows.Controls.Border
    $advisoryBorder.Background = '#FFF1F0'
    $advisoryBorder.BorderBrush = '#F3B3AE'
    $advisoryBorder.BorderThickness = '1'
    $advisoryBorder.CornerRadius = '4'
    $advisoryBorder.Padding = '8,5'
    $advisoryBorder.Margin = '0,7,8,0'
    $advisoryText = New-CardText '' 11 'SemiBold' '#8A2B21'
    $advisoryText.Margin = '0'
    $advisoryBorder.Child = $advisoryText
    [void]$about.Children.Add($advisoryBorder)
    Add-CardColumn $grid $about 1

    $state = New-Object Windows.Controls.StackPanel
    [void]$state.Children.Add((New-CardText 'WINDOWS NORMALLY USES' 10 'Bold' '#829AB1'))
    [void]$state.Children.Add((New-CardText $Item.DefaultState 13 'Normal' '#334E68'))
    [void]$state.Children.Add((New-CardText 'CURRENT SETTING' 10 'Bold' '#829AB1'))
    $currentText = New-CardText $Item.CurrentState.DisplayText 14 'SemiBold' '#B45309'
    [void]$state.Children.Add($currentText)
    Add-CardColumn $grid $state 2

    $choices = New-Object Windows.Controls.StackPanel
    [void]$choices.Children.Add((New-CardText 'CHOOSE WHAT YOU WANT' 10 'Bold' '#829AB1'))
    $choiceControls = New-Object System.Collections.ArrayList
    if ($Item.StateOptions.Count -gt (Get-MaxRadioChoices)) {
        # A long list of radio buttons would not fit the card, so offer a
        # drop-down list instead. The preferred choice still leads the list.
        $combo = New-Object Windows.Controls.ComboBox
        $combo.Margin = '0,2,8,0'
        $combo.MaxWidth = 260
        $combo.HorizontalAlignment = 'Left'
        [Windows.Automation.AutomationProperties]::SetName($combo, "Choose what you want for $($Item.Name)")
        foreach ($option in $Item.StateOptions) {
            [void]$combo.Items.Add([string]$option)
        }
        $combo.SelectedItem = [string]$Item.DesiredState
        $combo.Tag = [PSCustomObject]@{ Setting=$Item; Value=$null; ApplyCheck=$applyCheck }
        $combo.Add_SelectionChanged({
            param($sender,$eventArgs)
            if ($null -eq $sender.SelectedItem) { return }
            if (Test-SyncingChoices) { return }
            $sender.Tag.Setting.ChoiceSetByHand = $true
            $sender.Tag.Setting.DesiredState = [string]$sender.SelectedItem
            $sender.Tag.Setting.Selected = $true
            $sender.Tag.ApplyCheck.IsChecked = $true
            # Shown the moment the choice is made, not only at the next refresh.
            Update-CardAdvisory $sender.Tag.Setting
            # A card that was already selected raises no Checked event, so a new
            # language choice asks for its pack here.
            Request-EarlyLanguagePack
        })
        [void]$choices.Children.Add($combo)
        [void]$choices.Children.Add((New-CardText "Dingo prefers $($Item.PreferredState)." 11 'Normal' '#627D98'))
        [void]$choiceControls.Add($combo)
    } else {
        foreach ($option in $Item.StateOptions) {
            $radio = New-Object Windows.Controls.RadioButton
            # A TextBlock rather than a plain string, so a long choice wraps
            # inside its column instead of running under the Result column.
            # A tool card starts on whichever choice fits the tool, Installed or
            # Update installed tool, so it marks neither one as the preference.
            # Installed is the state the command line and JSON keep; the window
            # names the action it stands for, because Apply leaves a tool that
            # is already there alone.
            $label = if ($option -eq $Item.PreferredState -and $Item.Kind -ne 'Package') { "$option  (my preference)" }
                elseif ($Item.Kind -eq 'Package' -and $option -eq 'Installed') { 'Install if missing' }
                else { [string]$option }
            $radioText = New-Object Windows.Controls.TextBlock
            $radioText.Text = $label
            $radioText.TextWrapping = 'Wrap'
            $radioText.Margin = '0,0,8,0'
            $radio.Content = $radioText
            [Windows.Automation.AutomationProperties]::SetName($radio, $label)
            $radio.GroupName = "choice-$($Item.Id)"
            $radio.IsChecked = ($Item.DesiredState -eq $option)
            $radio.Tag = [PSCustomObject]@{ Setting=$Item; Value=[string]$option; ApplyCheck=$applyCheck }
            $radio.Add_Checked({
                param($sender,$eventArgs)
                if (Test-SyncingChoices) { return }
                $sender.Tag.Setting.ChoiceSetByHand = $true
                $sender.Tag.Setting.DesiredState = $sender.Tag.Value
                $sender.Tag.Setting.Selected = $true
                $sender.Tag.ApplyCheck.IsChecked = $true
                Update-CardAdvisory $sender.Tag.Setting
            })
            [void]$choices.Children.Add($radio)
            [void]$choiceControls.Add($radio)
        }
    }
    if (-not $Item.CanChoose) {
        [void]$choices.Children.Add((New-CardText 'This item has one recommended target. Turn off its selection switch if you want to leave it alone.' 11 'Normal' '#627D98'))
    }
    Add-CardColumn $grid $choices 3

    $result = New-Object Windows.Controls.StackPanel
    [void]$result.Children.Add((New-CardText 'RESULT' 10 'Bold' '#829AB1'))
    $statusText = New-CardText $Item.Status 13 'SemiBold' '#334E68'
    $detailsText = New-CardText $Item.Details 11 'Normal' '#52606D'
    [void]$result.Children.Add($statusText)
    [void]$result.Children.Add($detailsText)
    Add-CardColumn $grid $result 4

    $border.Child = $grid
    $Item | Add-Member -NotePropertyName ApplyControl -NotePropertyValue $applyCheck -Force
    $Item | Add-Member -NotePropertyName CurrentControl -NotePropertyValue $currentText -Force
    $Item | Add-Member -NotePropertyName StatusControl -NotePropertyValue $statusText -Force
    $Item | Add-Member -NotePropertyName DetailsControl -NotePropertyValue $detailsText -Force
    $Item | Add-Member -NotePropertyName ChoiceControls -NotePropertyValue $choiceControls -Force
    $Item | Add-Member -NotePropertyName AdminBadgeControl -NotePropertyValue $adminBadge -Force
    $Item | Add-Member -NotePropertyName ScopeBadgeControl -NotePropertyValue $scopeBadge -Force
    $Item | Add-Member -NotePropertyName DescriptionControl -NotePropertyValue $descriptionText -Force
    $Item | Add-Member -NotePropertyName AdvisoryControl -NotePropertyValue $advisoryText -Force
    Update-CardAdvisory $Item
    return $border
}

# The catalog order is the order the elevated worker applies the plan in, so a
# tool that another one needs is listed first. That order is no help to a reader
# looking for one name in a growing list, so the two tool lists are shown in
# name order instead. Only the cards move; the plan still runs in catalog order.
function Get-CardDisplayOrder($Items) {
    $sortedTabs = @('Install tools','File associations')
    $result = New-Object System.Collections.ArrayList
    foreach ($item in $Items) { if ($item.Tab -notin $sortedTabs) { [void]$result.Add($item) } }
    foreach ($tab in $sortedTabs) {
        # A leading dot or digit, as in '.NET 10', must not jump the queue, and
        # 'ripgrep' must sit with the letter R rather than after Z.
        $ofTab = @($Items | Where-Object { $_.Tab -eq $tab } | Sort-Object @{ Expression = { ($_.Name -replace '[^A-Za-z0-9 ]', '').Trim() } }, Name)
        foreach ($item in $ofTab) { [void]$result.Add($item) }
    }
    return ,$result
}

foreach ($item in (Get-CardDisplayOrder $script:Settings)) {
    $card = New-SettingCard $item
    $item | Add-Member -NotePropertyName CardControl -NotePropertyValue $card -Force
    if ($item.Section -eq 'Tweaks') {
        if (-not $script:TweakPanels.ContainsKey($item.Tab)) { throw "Setting '$($item.Id)' asks for unknown tab '$($item.Tab)'." }
        [void]$script:TweakPanels[$item.Tab].Children.Add($card)
        continue
    }
    switch ($item.Tab) {
        'Install tools' { [void]$ToolSettingsPanel.Children.Add($card) }
        'Tool shortcuts' { [void]$ShortcutSettingsPanel.Children.Add($card) }
        'File associations' { [void]$AssociationSettingsPanel.Children.Add($card) }
        default { throw "Setting '$($item.Id)' asks for unknown tab '$($item.Tab)'." }
    }
}

# A signpost is not a setting. It has no switch, and its button only takes you
# to the tab where the real card is.
$script:SignpostControls = New-Object System.Collections.ArrayList
foreach ($signpost in (Get-TweakSignposts)) {
    $target = $script:Settings | Where-Object Id -eq $signpost.Id | Select-Object -First 1
    if (-not $target) { throw "Signpost on '$($signpost.Tab)' points at unknown setting '$($signpost.Id)'." }
    if ($target.Tab -eq $signpost.Tab) { throw "Signpost for '$($signpost.Id)' sits on the tab that already holds its card." }
    $border = New-Object Windows.Controls.Border
    $border.Background = '#F5F7FA'
    $border.BorderBrush = '#CBD2D9'
    $border.BorderThickness = '1'
    $border.CornerRadius = '4'
    $border.Padding = '12'
    $border.Margin = '0,0,0,8'
    $row = New-Object Windows.Controls.DockPanel
    $button = New-Object Windows.Controls.Button
    $button.Content = "Go to $($target.Tab)"
    $button.VerticalAlignment = 'Center'
    $button.Tag = $target
    $button.Add_Click({
        param($sender, $eventArgs)
        $card = $sender.Tag
        $TweakTabs.SelectedItem = @($TweakTabs.Items | Where-Object { $_.Header -eq $card.Tab })[0]
        $card.CardControl.BringIntoView()
    })
    [Windows.Controls.DockPanel]::SetDock($button, 'Right')
    [void]$row.Children.Add($button)
    $words = New-Object Windows.Controls.StackPanel
    [void]$words.Children.Add((New-CardText $target.Name 15 'SemiBold' '#52606D'))
    [void]$words.Children.Add((New-CardText $signpost.Text 12 'Normal' '#52606D'))
    [void]$row.Children.Add($words)
    $border.Child = $row
    [void]$script:TweakPanels[$signpost.Tab].Children.Add($border)
    [void]$script:SignpostControls.Add([PSCustomObject]@{ Signpost=$signpost; Control=$border; Button=$button })
}

# The search box hides cards, it does not unselect them. A tool you already
# turned on stays in the plan while it is out of sight, so a half-typed search
# can never quietly drop a tool from the run.
function Update-ToolFilter {
    $text = [string]$ToolFilterTextBox.Text
    $needle = $text.Trim()
    $toolItems = @($script:Settings | Where-Object { $_.Tab -eq 'Install tools' })
    $shown = 0
    foreach ($item in $toolItems) {
        if (-not $item.CardControl) { continue }
        $hit = $true
        if ($needle) {
            $haystack = @($item.Name, $item.Category, $item.Description) -join ' '
            # Each word must appear somewhere, so 'log haya' finds Hayabusa too.
            foreach ($word in @($needle -split '\s+' | Where-Object { $_ })) {
                if ($haystack.IndexOf($word, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $hit = $false; break }
            }
        }
        $item.CardControl.Visibility = if ($hit) { 'Visible' } else { 'Collapsed' }
        if ($hit) { $shown++ }
    }
    $ToolFilterClearButton.IsEnabled = [bool]$needle
    $ToolFilterCountText.Text = if (-not $needle) { "$($toolItems.Count) tools" }
        elseif ($shown -eq 0) { "No tool matches '$needle'" }
        else { "$shown of $($toolItems.Count) tools" }
}
$ToolFilterTextBox.Add_TextChanged({ Update-ToolFilter })
$ToolFilterClearButton.Add_Click({ $ToolFilterTextBox.Text = ''; [void]$ToolFilterTextBox.Focus() })
Update-ToolFilter

if ($UiSelfTest) {
    if ($script:ActionButtons | Where-Object IsEnabled) { throw 'Action buttons must remain disabled until the initial state scan finishes.' }
    foreach ($item in $script:Settings) {
        if ($item.ApplyControl -isnot [Windows.Controls.Primitives.ToggleButton] -or $null -ne $item.ApplyControl.Content) {
            throw "Setting '$($item.Id)' does not use the unlabelled selection switch."
        }
        if ([Windows.Automation.AutomationProperties]::GetName($item.ApplyControl) -ne "Select $($item.Name) for changes") {
            throw "Setting '$($item.Id)' selection switch has no accessible name."
        }
    }
    $adminSettings = @($script:Settings | Where-Object RequiresAdmin)
    if ($adminSettings | Where-Object { -not $_.AdminBadgeControl }) { throw 'Every setting that requires administrator approval must show an admin badge.' }
    if (-not $AdminSummaryText) { throw 'The selected administrator-change summary is unavailable.' }
    # Tweaks and Tools are separate jobs, and Options is about Dingo itself.
    if ($SectionTabs.Items.Count -ne 3) { throw "Expected the Tweaks, Tools, and Options sections, found $($SectionTabs.Items.Count) section(s)." }
    foreach ($sectionName in @('Tweaks','Tools','Options')) {
        $sectionTab = @($SectionTabs.Items | Where-Object { $_.Header -eq $sectionName })
        if ($sectionTab.Count -ne 1) { throw "The '$sectionName' section is missing from the window." }
    }
    # Every tab must hold cards, so a renamed tab cannot leave an empty one.
    $innerTabCount = $TweakTabs.Items.Count + $ToolTabs.Items.Count
    if ($innerTabCount -ne @($script:Settings | Group-Object Tab).Count) {
        throw "Every tab must hold cards: $innerTabCount tabs for $(@($script:Settings | Group-Object Tab).Count) groups of cards."
    }
    # A card that offers a list must still lead with the choice Dingo prefers.
    foreach ($listCard in @($script:Settings | Where-Object { $_.StateOptions.Count -gt (Get-MaxRadioChoices) })) {
        if ($listCard.StateOptions[0] -ne $listCard.PreferredState) { throw "Setting '$($listCard.Id)' does not lead its list with its preferred choice." }
        if ($listCard.ChoiceControls.Count -ne 1 -or $listCard.ChoiceControls[0] -isnot [Windows.Controls.ComboBox]) {
            throw "Setting '$($listCard.Id)' offers a long list but does not use a drop-down list."
        }
    }
    # A card must never land in the wrong half of the window.
    if ($TweakTabs.Items.Count -ne @($script:Settings | Where-Object { $_.Section -eq 'Tweaks' } | Group-Object Tab).Count) {
        throw 'The Tweaks section does not hold exactly the tweak tabs.'
    }
    $tweakHeaders = @($TweakTabs.Items | ForEach-Object { [string]$_.Header })
    if (($tweakHeaders -join '|') -ne ((Get-TweakTabOrder) -join '|')) { throw "The Tweaks tabs are out of order: $($tweakHeaders -join ', ')" }
    if (@($script:Settings | Where-Object { $_.Section -eq 'Tweaks' -and -not $_.ScopeBadgeControl }).Count) { throw 'Every tweak card must show who it affects.' }
    if (@($script:Settings | Where-Object { -not $_.DescriptionControl -or $_.DescriptionControl.Text -ne $_.Description }).Count) { throw 'Every card must show its description.' }
    foreach ($shown in $script:SignpostControls) {
        if (-not $script:TweakPanels[$shown.Signpost.Tab].Children.Contains($shown.Control)) { throw "The signpost for '$($shown.Signpost.Id)' is not on the $($shown.Signpost.Tab) tab." }
        $shown.Button.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
        $wanted = ($script:Settings | Where-Object Id -eq $shown.Signpost.Id).Tab
        if ([string]$TweakTabs.SelectedItem.Header -ne $wanted) { throw "The signpost for '$($shown.Signpost.Id)' did not open the $wanted tab." }
    }
    $TweakTabs.SelectedIndex = 0
    if ($ToolTabs.Items.Count -ne @($script:Settings | Where-Object { $_.Section -eq 'Tools' } | Group-Object Tab).Count) {
        throw 'The Tools section does not hold exactly the tool tabs.'
    }
    # The tool lists are shown in name order, so a growing catalog stays readable.
    foreach ($sortedTab in @('Install tools','File associations')) {
        $panel = if ($sortedTab -eq 'Install tools') { $ToolSettingsPanel } else { $AssociationSettingsPanel }
        $shownNames = @($script:Settings | Where-Object { $_.Tab -eq $sortedTab } | Where-Object { $panel.Children.Contains($_.CardControl) } | Sort-Object { $panel.Children.IndexOf($_.CardControl) } | ForEach-Object { $_.Name })
        if ($shownNames.Count -ne @($script:Settings | Where-Object { $_.Tab -eq $sortedTab }).Count) {
            throw "Not every '$sortedTab' card reached its panel."
        }
        $wanted = @($shownNames | Sort-Object @{ Expression = { ($_ -replace '[^A-Za-z0-9 ]', '').Trim() } }, @{ Expression = { $_ } })
        if (($shownNames -join '|') -ne ($wanted -join '|')) {
            throw "The '$sortedTab' cards are not in name order: $($shownNames -join ', ')"
        }
    }
    # The catalog order is what the worker runs, and it must not have been
    # reordered to match the display. The runtime still comes before its tools.
    $displayedToolOrder = @($script:Settings | Where-Object { $_.Tab -eq 'Install tools' } | Sort-Object { $ToolSettingsPanel.Children.IndexOf($_.CardControl) } | ForEach-Object { $_.Id })
    $planToolOrder = @($script:Settings | Where-Object { $_.Tab -eq 'Install tools' } | ForEach-Object { $_.Id })
    if ([array]::IndexOf($planToolOrder, 'tool-dotnet-desktop-10') -gt [array]::IndexOf($planToolOrder, 'tool-eztools')) {
        throw 'Sorting the cards must not reorder the plan.'
    }
    if ($displayedToolOrder.Count -ne $planToolOrder.Count) { throw 'The tool cards and the tool plan hold different tools.' }
    # The search box hides cards. It must never change what is selected.
    $filterProbe = $script:Settings | Where-Object { $_.Tab -eq 'Install tools' } | Select-Object -First 1
    $savedFilterChoice = $filterProbe.ApplyControl.IsChecked
    try {
        $filterProbe.ApplyControl.IsChecked = $true
        $ToolFilterTextBox.Text = 'zzz-no-tool-is-called-this'
        if (@($script:Settings | Where-Object { $_.Tab -eq 'Install tools' -and $_.CardControl.Visibility -eq 'Visible' }).Count -ne 0) {
            throw 'A search that matches nothing must hide every tool card.'
        }
        if ($ToolFilterCountText.Text -notmatch 'No tool matches') { throw 'A search that matches nothing must say so.' }
        if (-not $filterProbe.ApplyControl.IsChecked) { throw 'The search box must not change what is selected.' }
        $ToolFilterTextBox.Text = 'haya'
        $hayaMatches = @($script:Settings | Where-Object { $_.Tab -eq 'Install tools' -and $_.CardControl.Visibility -eq 'Visible' })
        if ($hayaMatches.Count -ne 1 -or $hayaMatches[0].Id -ne 'tool-hayabusa') { throw "Typing 'haya' must show Hayabusa alone." }
        $ToolFilterTextBox.Text = ''
        if (@($script:Settings | Where-Object { $_.Tab -eq 'Install tools' -and $_.CardControl.Visibility -ne 'Visible' }).Count -ne 0) {
            throw 'An empty search box must show every tool card.'
        }
        if ($ToolFilterClearButton.IsEnabled) { throw 'The Clear button must be off when the search box is empty.' }
    } finally {
        $ToolFilterTextBox.Text = ''
        $filterProbe.ApplyControl.IsChecked = $savedFilterChoice
    }
    if (-not $RestartExplorerCheckBox) { throw 'The Options section does not hold the File Explorer restart choice.' }
    if (-not $OpenLogButton) { throw 'The Options section does not hold the log folder button.' }
    if (-not $ToolRootTextBox -or -not $ToolRootSaveButton -or -not $ToolRootDefaultButton -or -not $ToolRootBrowseButton) {
        throw 'The Options section does not hold the tools folder controls.'
    }
    if ($ToolRootTextBox.Text -ne $script:ActiveToolRoot) { throw 'The Options section does not show the tools folder in use.' }
    if (-not $ToolRootStatusText.Text) { throw 'The Options section does not say where tools are installed.' }
    if (-not $LogPathText.Text) { throw 'The Options section does not name the log file.' }
    # A window showing a stale version is worse than one showing none at all.
    if ($VersionText.Text -notmatch [regex]::Escape($script:DingoVersion)) {
        throw "The window shows '$($VersionText.Text)' but Dingo reports version $($script:DingoVersion)."
    }
    foreach ($sectionName in @('Tweaks','Tools','Options')) {
        if ($IntroText.Text -notmatch $sectionName) { throw "The window's opening sentence does not mention the '$sectionName' section." }
    }
    # The name is written in three places: the title bar, the heading on screen,
    # and the first line of -Help. They drifted apart once, and the old name
    # outlived what Dingo had grown into, so they are tied together here.
    if ($window.Title -ne $TitleText.Text) {
        throw "The title bar says '$($window.Title)' but the heading says '$($TitleText.Text)'."
    }
    $helpTitle = @((Get-DingoHelpText) -split "`n")[0].Trim()
    if ($helpTitle -ne $TitleText.Text) {
        throw "-Help opens with '$helpTitle' but the window says '$($TitleText.Text)'."
    }
    "UI self-test passed: $($script:Settings.Count) setting cards across $innerTabCount tabs, plus an Options section."
    $window.Close()
    exit 0
}

function Test-SyncingChoices {
    $syncing = Get-Variable -Name SyncingChoices -Scope Script -ErrorAction SilentlyContinue
    return [bool]($syncing -and $syncing.Value)
}

function Refresh-UI {
    foreach ($item in $script:Settings) {
        $item.ApplyControl.IsChecked = $item.Selected
        $item.CurrentControl.Text = $item.CurrentState.DisplayText
        $item.CurrentControl.ToolTip = if ($item.CurrentState.Details) { $item.CurrentState.Details } else { $null }
        $item.CurrentControl.Foreground = switch ($item.CurrentState.Status) {
            'Preferred' { '#16803C' }
            'Error' { '#B42318' }
            'Unavailable' { '#627D98' }
            default { '#B45309' }
        }
        $item.StatusControl.Text = $item.Status
        $item.StatusControl.Foreground = switch ($item.Status) {
            'Succeeded' { '#16803C' }
            'Failed' { '#B42318' }
            'Partially applied' { '#B45309' }
            'Applied with caveat' { '#B45309' }
            'Running' { '#0B6EBD' }
            default { '#334E68' }
        }
        $item.DetailsControl.Text = $item.Details
        # The note follows the drop-down: pick a language whose pack is already
        # here and the download warning goes away by itself.
        Update-CardAdvisory $item
        # Moving a choice to match the card is not the person choosing it, so
        # the handlers are told to ignore it rather than select the card.
        $script:SyncingChoices = $true
        try {
            foreach ($choice in $item.ChoiceControls) {
                if ($choice -is [Windows.Controls.ComboBox]) {
                    if ([string]$choice.SelectedItem -ne $item.DesiredState) { $choice.SelectedItem = [string]$item.DesiredState }
                } else {
                    $choice.IsChecked = ($choice.Tag.Value -eq $item.DesiredState)
                }
            }
        } finally { $script:SyncingChoices = $false }
    }
    Update-SelectionSummary
    $window.Dispatcher.Invoke([Action]{}, [Windows.Threading.DispatcherPriority]::Background)
}

function Update-CurrentStates {
    Clear-DisplayPackCache
    Set-ActionButtonsEnabled $false
    try {
        $count = $script:Settings.Count
        for ($i = 0; $i -lt $count; $i++) {
            $item = $script:Settings[$i]
            $SummaryText.Text = "Reading setting $($i + 1) of $count..."
            Write-Log 'DEBUG' "STATE READ BEGIN [$($item.Id)]"
            $item.CurrentState = Get-SettingState $item
            Write-Log 'DEBUG' "STATE READ $($item.CurrentState.Status.ToUpperInvariant()) [$($item.Id)] $($item.CurrentState.DisplayText)"
            $ProgressBar.Value = [math]::Round((($i + 1) / $count) * 100)
            Refresh-UI
        }
        $preferred = @($script:Settings | Where-Object { $_.CurrentState.Status -eq 'Preferred' }).Count
        $unreadable = @($script:Settings | Where-Object { $_.CurrentState.Status -in @('Error','Unavailable') }).Count
        # One number across both halves hides more than it tells: a tweak that
        # matches a preference and a tool that is installed are different facts.
        $sectionParts = New-Object System.Collections.ArrayList
        foreach ($sectionName in @('Tweaks','Tools')) {
            $sectionItems = @($script:Settings | Where-Object { $_.Section -eq $sectionName })
            if (-not $sectionItems.Count) { continue }
            $sectionReady = @($sectionItems | Where-Object { $_.CurrentState.Status -eq 'Preferred' }).Count
            $wording = if ($sectionName -eq 'Tools') { 'already in place' } else { 'already match your preference' }
            [void]$sectionParts.Add("$($sectionName): $sectionReady of $($sectionItems.Count) $wording")
        }
        $SummaryText.Text = "$($sectionParts -join '. '). Nothing changes until you click Apply selected changes."
        Set-SummaryEmphasis $SummaryText $false
        if ($unreadable) { $SummaryText.Text += " $unreadable setting$(if ($unreadable -eq 1) { '' } else { 's' }) could not be evaluated and will not be auto-selected." }
        Write-Log 'INFO' "State refresh complete: $preferred of $count preferred ($($sectionParts -join '; '))."
    } finally {
        $ProgressBar.Value = 0
        Set-ActionButtonsEnabled $true
    }
}

function Stop-ToolUpdateCheck {
    $check = $script:ToolUpdateCheck
    $script:ToolUpdateCheck = $null
    if (-not $check) { return }
    try { $check.Timer.Stop() } catch {}
    try { if (-not $check.Process.HasExited) { $check.Process.Kill() } } catch {}
    Remove-Item -LiteralPath $check.ResultPath -Force -ErrorAction SilentlyContinue
}

function Read-ToolUpdateCheckResult($Check) {
    # The checker replaces the file whole after every tool, so a read either
    # sees the last version or the one before it, never half of one.
    if (-not (Test-Path -LiteralPath $Check.ResultPath -PathType Leaf)) { return $null }
    try {
        $text = [IO.File]::ReadAllText($Check.ResultPath)
        if ($text -eq $Check.LastText) { return $null }
        $Check.LastText = $text
        return (ConvertFrom-Json $text -ErrorAction Stop)
    } catch { return $null }
}

function Update-ToolCardsFromCheck($Result) {
    $changed = $false
    foreach ($property in @($Result.Tools.PSObject.Properties)) {
        $script:ToolUpdateInfo[$property.Name] = $property.Value
        # Cards being applied right now are left to the apply, which reads them itself.
        if ($script:ApplyInProgress) { continue }
        $item = $script:Settings | Where-Object { $_.Kind -eq 'Package' -and @($_.Entries)[0].Id -eq $property.Name } | Select-Object -First 1
        if ($item) {
            $item.CurrentState = Get-SettingState $item
            Set-ToolDefaultChoices @($item)
            $changed = $true
        }
    }
    if ($changed) { Refresh-UI }
}

function Get-ToolUpdateSummary {
    $values = @($script:ToolUpdateInfo.Values)
    $newer = @($values | Where-Object Status -eq 'Available').Count
    $unknown = @($values | Where-Object Status -eq 'Unknown').Count
    $failed = @($values | Where-Object { $_.Status -in @('Failed','NotListed') }).Count
    $parts = New-Object Collections.ArrayList
    if ($newer) { [void]$parts.Add("$newer $(if ($newer -eq 1) { 'has' } else { 'have' }) a newer version out") }
    if ($unknown) { [void]$parts.Add("$unknown $(if ($unknown -eq 1) { 'has' } else { 'have' }) no recorded version") }
    if ($failed) { [void]$parts.Add("$failed could not be checked") }
    if (-not $parts.Count) { return 'Every installed tool that Dingo can check is up to date.' }
    $text = "Installed tools: $($parts -join ', '). Each card says which."
    if ($newer -or $unknown) {
        $text += if ((Get-InstalledToolsMode) -eq 'Keep') { ' The Options tab says to leave installed tools as they are, so those cards stay on Install if missing.' }
            else { ' Those cards are set to Update installed tool.' }
    }
    return $text
}

function Start-ToolUpdateCheck {
    # Looking for newer versions takes a winget call or a web request per tool,
    # so it runs in a hidden process and the window stays free. Cards change as
    # each answer comes in.
    Stop-ToolUpdateCheck
    $script:ToolUpdateInfo = @{}
    $token = [Guid]::NewGuid().ToString('N')
    $resultPath = Join-Path $env:TEMP "Dingo-updatecheck-$token.json"
    # A log of its own, so two processes never append to one file at once.
    $logPath = if ($script:LogFile) { [IO.Path]::ChangeExtension($script:LogFile, '.update-check.log') } else { '' }
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -UpdateCheck -ResultPath "{1}" -WorkerLogPath "{2}" -ToolRoot "{3}"' -f $PSCommandPath,$resultPath,$logPath,$script:ActiveToolRoot
    try {
        $process = Start-Process -FilePath (Get-PowerShellHostPath) -ArgumentList $arguments -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch {
        Write-Log 'WARN' "The version check could not start: $($_.Exception.Message)"
        return
    }
    Write-Log 'INFO' "Started the version check of installed tools (process $($process.Id)); its log is $logPath."
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $script:ToolUpdateCheck = [PSCustomObject]@{ Process=$process; ResultPath=$resultPath; Timer=$timer; LastText='' }
    $timer.Add_Tick({
        param($sender,$eventArgs)
        $check = $script:ToolUpdateCheck
        if (-not $check) { $sender.Stop(); return }
        $exited = $check.Process.HasExited
        $result = Read-ToolUpdateCheckResult $check
        if ($result) { Update-ToolCardsFromCheck $result }
        if (-not $exited) { return }
        $sender.Stop()
        $script:ToolUpdateCheck = $null
        Remove-Item -LiteralPath $check.ResultPath -Force -ErrorAction SilentlyContinue
        $summary = Get-ToolUpdateSummary
        Write-Log 'INFO' "Version check finished. $summary"
        if (-not $script:ApplyInProgress) { $SummaryText.Text = "$($SummaryText.Text) $summary" }
    })
    $timer.Start()
}

function Test-ApplyStopRequested {
    # Read with Get-Variable: the test suites load Dingo one function at a time.
    $flag = Get-Variable -Name ApplyStopRequested -Scope Script -ErrorAction SilentlyContinue
    return [bool]($flag -and $flag.Value)
}

function Skip-StoppedSettingChange($Item) {
    $message = 'Not started: you stopped Dingo before this card. Nothing was changed.'
    $result = New-ApplyResult $Item.Id @((New-OperationComponent 'Application' 'Skipped' $message)) $message
    $Item.LastApplyResult = $result
    $Item.Status = 'Skipped'
    $Item.Details = $message
    Write-Log 'WARN' "SKIPPED [$($Item.Id)] $message"
    return $result
}

function Complete-ApplyChanges([array]$Selected, [hashtable]$AdministratorResults) {
    try {
        $success = 0; $partial = 0; $failed = 0; $skipped = 0; $needsExplorer = $false; $needsRestart = $false
        $restartNames = New-Object System.Collections.ArrayList
        $partialRestartNames = New-Object System.Collections.ArrayList
        $applyResults = New-Object System.Collections.ArrayList
        $ProgressBar.IsIndeterminate = $false
        $stopped = Test-ApplyStopRequested
        for ($i = 0; $i -lt $Selected.Count; $i++) {
            $item = $Selected[$i]
            # After Stop, only a card whose administrator part already ran is
            # finished, so it is not left half done. Every other card is skipped:
            # it did not fail, it was never started.
            if ($stopped -and -not ($item.RequiresAdmin -and $AdministratorResults.ContainsKey([string]$item.Id))) {
                $result = Skip-StoppedSettingChange $item
                Publish-PlanState $item
                [void]$applyResults.Add($result)
                $skipped++
                $ProgressBar.Value = [math]::Round((($i + 1) / $Selected.Count) * 100)
                continue
            }
            $item.Status = 'Running'; $item.Details = 'Changing this setting...'
            Publish-PlanState $item
            $SummaryText.Text = "Changing $($i + 1) of $($Selected.Count): $($item.Name)"
            Refresh-UI
            $result = Invoke-SettingChange $item $AdministratorResults
            Publish-PlanState $item
            [void]$applyResults.Add($result)
            if ($result.Outcome -eq 'Succeeded') {
                $success++
                if ($item.RestartExplorer) { $needsExplorer = $true }
                if ($item.RestartRequired) {
                    $needsRestart = $true
                    if (-not $restartNames.Contains([string]$item.Name)) { [void]$restartNames.Add([string]$item.Name) }
                }
            } else {
                if ($result.Outcome -eq 'PartiallyApplied') {
                    $partial++
                    if ($item.RestartRequired -and -not $partialRestartNames.Contains([string]$item.Name)) {
                        [void]$partialRestartNames.Add([string]$item.Name)
                    }
                } else {
                    $failed++
                }
                if (@($result.Components | Where-Object Outcome -eq 'Succeeded').Count) {
                    if ($item.RestartExplorer) { $needsExplorer = $true }
                    if ($item.RestartRequired) {
                        $needsRestart = $true
                        if (-not $restartNames.Contains([string]$item.Name)) { [void]$restartNames.Add([string]$item.Name) }
                    }
                }
            }
            $ProgressBar.Value = [math]::Round((($i + 1) / $Selected.Count) * 100)
            Refresh-UI
        }

        if ($needsExplorer -and $script:ApplyRestartExplorer) {
            [void](Restart-DesktopExplorer)
        }
        $guidanceNames = if ($partialRestartNames.Count) { @($partialRestartNames) } else { @($restartNames) }
        $restartMessage = if ($needsRestart) { Get-RestartInstruction -SettingNames $guidanceNames } else { '' }
        $suffix = if ($restartMessage) { ' ' + $restartMessage } else { '' }
        $SummaryText.Text = if ($stopped) {
            "Stopped: $success worked; $partial partially applied; $failed failed; $skipped not started because you stopped Dingo. Select them and click Apply to run them later.$suffix"
        } else { "Finished: $success worked; $partial partially applied; $failed failed.$suffix" }
        Write-Log 'INFO' "Apply $(if ($stopped) { 'stopped' } else { 'finished' }): $success worked; $partial partially applied; $failed failed; $skipped not started."
        Set-SummaryEmphasis $SummaryText ([bool]$restartMessage)
        $ProgressBar.Value = 100
        # An applied tool dropped its version check, so it starts on Installed
        # again rather than offering the update it just had.
        Set-ToolDefaultChoices @($Selected | Where-Object { -not ($_.PSObject.Properties['ChoiceSetByHand'] -and $_.ChoiceSetByHand) })
        Refresh-UI
        if ($restartMessage) { [void](Show-RestartNotice $restartMessage) }
        return ,@($applyResults)
    } finally {
        $script:ApplyInProgress = $false
        Set-ActionButtonsEnabled $true
    }
}

# These two buttons live in the Tweaks half of the window, so they reach only
# the tweak cards. A tool card is an install, not a preference, and it is never
# selected on the strength of a button the person clicked somewhere else. Tool
# selections already made are left exactly as they are.
function Get-TweakSettings {
    @($script:Settings | Where-Object { $_.Section -eq 'Tweaks' })
}
$AllPreferredButton.Add_Click({
    foreach ($item in (Get-TweakSettings)) { $item.DesiredState = $item.PreferredState; $item.Selected = $true }
    Refresh-UI
    Write-Log 'INFO' "Button: Choose all my preferred settings. $(@(Get-TweakSettings | Where-Object Selected).Count) Tweaks card(s) selected."
    $SummaryText.Text = 'Every Tweaks setting is selected and set to the choice marked "my preference". Tool selections were left as they are. Click Apply selected changes when ready.'
})
$NeededButton.Add_Click({
    $tweaks = Get-TweakSettings
    foreach ($item in $tweaks) {
        $item.DesiredState = $item.PreferredState
        $item.Selected = ($item.CurrentState.Status -in @('Alternate','Partial'))
    }
    Refresh-UI
    $unknown = @($tweaks | Where-Object { $_.CurrentState.Status -in @('Error','Unavailable','Unknown') }).Count
    Write-Log 'INFO' "Button: Select only settings that need changing. $(@($tweaks | Where-Object Selected).Count) Tweaks card(s) selected."
    $SummaryText.Text = 'Only Tweaks settings known not to match your preference are selected. Tool selections were left as they are.'
    if ($unknown) { $SummaryText.Text += " $unknown unreadable or unavailable setting$(if ($unknown -eq 1) { ' was' } else { 's were' }) left unselected." }
})
# The same pair for the Tools half: every tab in it, so the shortcuts, the
# PATH launchers and the file types come with the tools they point at. A
# tweak is never touched. A tool card goes back to its default choice, which
# is Update installed tool when the version check found something to fetch.
function Get-ToolSectionSettings {
    @($script:Settings | Where-Object { $_.Section -eq 'Tools' })
}
$AllToolsButton.Add_Click({
    foreach ($item in (Get-ToolSectionSettings)) { $item.ChoiceSetByHand = $false; $item.DesiredState = $item.PreferredState; $item.Selected = $true }
    Set-ToolDefaultChoices (Get-ToolSectionSettings)
    Refresh-UI
    Write-Log 'INFO' "Button: Choose all tools. $(@(Get-ToolSectionSettings | Where-Object Selected).Count) Tools card(s) selected."
    $SummaryText.Text = 'Every tool is selected, with its shortcuts, launchers and file types. Tweaks selections were left as they are. Click Apply selected changes when ready.'
})
$MissingToolsButton.Add_Click({
    $tools = Get-ToolSectionSettings
    foreach ($item in $tools) {
        $item.ChoiceSetByHand = $false
        $item.DesiredState = $item.PreferredState
        $item.Selected = ($item.CurrentState.Status -in @('Alternate','Partial'))
    }
    Set-ToolDefaultChoices $tools
    Refresh-UI
    $chosen = @($tools | Where-Object Selected).Count
    Write-Log 'INFO' "Button: Select only tools missing or out of date. $chosen Tools card(s) selected: $(@($tools | Where-Object Selected | ForEach-Object Id) -join ', ')."
    $SummaryText.Text = if ($chosen) {
        "Only tools, shortcuts, launchers and file types missing or out of date are selected: $chosen. Tweaks selections were left as they are."
    } else { 'Every tool is already in place. Nothing in the Tools section is selected.' }
    $checking = Get-Variable -Name ToolUpdateCheck -Scope Script -ErrorAction SilentlyContinue
    if ($checking -and $checking.Value) { $SummaryText.Text += ' The version check is still running, so a tool it has not reached yet may be out of date.' }
    $unknown = @($tools | Where-Object { $_.CurrentState.Status -in @('Error','Unavailable','Unknown') }).Count
    if ($unknown) { $SummaryText.Text += " $unknown unreadable or unavailable card$(if ($unknown -eq 1) { ' was' } else { 's were' }) left unselected." }
})
$UncheckButton.Add_Click({
    foreach ($item in $script:Settings) { $item.Selected = $false }
    Refresh-UI
    Write-Log 'INFO' 'Button: Clear all selections.'
    $SummaryText.Text = 'All selections are cleared. No setting will be changed.'
})
$RefreshButton.Add_Click({
    # Old answers are dropped first, so no card shows a version check from
    # before the reread.
    Stop-ToolUpdateCheck
    $script:ToolUpdateInfo = @{}
    Update-CurrentStates
    Set-ToolDefaultChoices $script:Settings
    Refresh-UI
    Start-ToolUpdateCheck
})
$InstalledToolsUpdateRadio.Add_Checked({ Save-InstalledToolsChoice 'Update' })
$InstalledToolsKeepRadio.Add_Checked({ Save-InstalledToolsChoice 'Keep' })
$OpenLogButton.Add_Click({ Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $script:LogFile) })
$ToolRootSaveButton.Add_Click({ Save-ToolRootChoice ([string]$ToolRootTextBox.Text) })
$ToolRootDefaultButton.Add_Click({ Save-ToolRootChoice $script:DefaultToolRoot })
$ToolRootBrowseButton.Add_Click({
    # The folder picker lives in Windows Forms, which the window does not need
    # otherwise, so it is loaded only when the button is used. Typing the path
    # still works if loading fails.
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = 'Choose the folder for tools that have no installer of their own.'
        $dialog.ShowNewFolderButton = $true
        if (Test-Path -LiteralPath $ToolRootTextBox.Text -PathType Container) { $dialog.SelectedPath = $ToolRootTextBox.Text }
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $ToolRootTextBox.Text = $dialog.SelectedPath
            $reason = Test-ToolRootIsUsable $dialog.SelectedPath
            if ($reason) { Set-ToolRootStatus $reason $true }
            else { Set-ToolRootStatus 'Click Save tools folder to use this folder.' $false }
        }
        $dialog.Dispose()
    } catch {
        Set-ToolRootStatus "The folder picker could not open, so type the full path instead. $($_.Exception.Message)" $true
    }
})

$ApplyButton.Add_Click({
    if ($script:ApplyInProgress) { return }
    $selected = @(New-ApplyPlan @($script:Settings | Where-Object Selected))
    if (-not $selected) {
        [System.Windows.MessageBox]::Show('Nothing is selected. Turn on the switches for the settings you want Dingo to change.', 'Nothing selected') | Out-Null
        return
    }
    Set-ActionButtonsEnabled $false
    $script:ApplyInProgress = $true
    $script:ApplyStopRequested = $false
    $script:ApplyRestartExplorer = [bool]$RestartExplorerCheckBox.IsChecked
    try {
        $preflight = @(Test-PlanPreflight $selected)
        $blocked = @($preflight | Where-Object { -not $_.Available })
        if ($blocked) {
            foreach ($failure in $blocked) {
                $item = $script:Settings | Where-Object Id -eq $failure.Id | Select-Object -First 1
                $item.Status = 'Failed'
                $item.Details = "Preflight failed: $($failure.Message)"
            }
            Refresh-UI
            $message = @($blocked | ForEach-Object { "$($_.Id): $($_.Message)" }) -join [Environment]::NewLine
            [System.Windows.MessageBox]::Show("Dingo did not make any changes because the preflight check failed:`n`n$message", 'Cannot apply this plan', 'OK', 'Warning') | Out-Null
            $script:ApplyInProgress = $false
            Set-ActionButtonsEnabled $true
            return
        }
        Set-ActionButtonsEnabled $false
        Write-Log 'INFO' "Applying $($selected.Count) change(s) as desktop user $([Security.Principal.WindowsIdentity]::GetCurrent().Name)."
        # The cards, so a run that did more than expected can be traced to what was ticked.
        Write-Log 'INFO' "Selected cards: $(@($selected | ForEach-Object { "$($_.Id) => $($_.DesiredState)" }) -join '; ')"
        $adminItems = @($selected | Where-Object RequiresAdmin)
        if (-not $adminItems) {
            Complete-ApplyChanges $selected @{}
            return
        }
        foreach ($item in $adminItems) {
            $item.Status = 'Running'; $item.Details = 'Waiting for the administrator step...'
            Publish-PlanState $item
        }
        $SummaryText.Text = 'Waiting for administrator approval. Accept the Windows prompt to let Dingo continue.'
        $ProgressBar.IsIndeterminate = $true
        Show-StopButton $true
        Refresh-UI

        $operation = Start-AdministratorChanges $selected
        if (-not $operation.Process) {
            Complete-ApplyChanges $selected (Complete-AdministratorChanges $operation)
            return
        }

        $pollTimer = New-Object Windows.Threading.DispatcherTimer
        $pollTimer.Interval = [TimeSpan]::FromMilliseconds(500)
        $operation | Add-Member -NotePropertyName Timer -NotePropertyValue $pollTimer
        $script:PendingApply = $operation
        $pollTimer.Add_Tick({
            param($sender,$eventArgs)
            $pending = $script:PendingApply
            if (-not $pending) { $sender.Stop(); return }
            if (-not $pending.Process.HasExited) {
                Update-AdministratorProgress $pending
                return
            }
            $sender.Stop()
            Show-StopButton $false
            $administratorResults = Complete-AdministratorChanges $pending
            $selectedItems = $pending.Selected
            $script:PendingApply = $null
            Complete-ApplyChanges $selectedItems $administratorResults
        })
        $pollTimer.Start()
    } catch {
        $script:ApplyInProgress = $false
        Set-ActionButtonsEnabled $true
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Dingo could not complete the plan', 'OK', 'Error') | Out-Null
    }
})

$StopButton.Add_Click({
    $pending = $script:PendingApply
    if (-not $pending) { return }
    $answer = [System.Windows.MessageBox]::Show(
        "Stop the administrator step?" + [Environment]::NewLine + [Environment]::NewLine +
        "Changes already applied stay applied. Dingo finishes the setting it is on, skips the rest, and then shows you the results." + [Environment]::NewLine + [Environment]::NewLine +
        "A Windows language download cannot be called back, so Windows may finish it on its own.",
        'Stop Dingo', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $StopButton.IsEnabled = $false
    $StopButton.Content = 'Stopping...'
    if (Request-AdministratorStop $pending) {
        $SummaryText.Text = 'Stopping. Dingo is finishing the setting it is on, then it will show you the results.'
    } else {
        $SummaryText.Text = 'Dingo could not pass on the stop request. It will show the results as soon as the administrator step ends.'
    }
})

$window.Add_ContentRendered({ Update-CurrentStates; Start-ToolUpdateCheck })
$window.Add_Closing({
    param($sender,$eventArgs)
    if (-not $script:ApplyInProgress) { return }
    $eventArgs.Cancel = $true
    $running = $script:PendingApply -and $script:PendingApply.Process -and -not $script:PendingApply.Process.HasExited
    if (-not $running) {
        [System.Windows.MessageBox]::Show(
            'Dingo is collecting and verifying the administrator results. Please wait for the finished summary before closing the window.',
            'Dingo is still working', 'OK', 'Information') | Out-Null
        return
    }
    # Closing is a request to stop, so offer the stop rather than only refusing.
    $answer = [System.Windows.MessageBox]::Show(
        "An administrator step is still running, so Dingo cannot close yet." + [Environment]::NewLine + [Environment]::NewLine +
        "Stop it now? Changes already applied stay applied. Dingo finishes the setting it is on, shows you the results, and then you can close it." + [Environment]::NewLine + [Environment]::NewLine +
        "Choose No to keep waiting.",
        'Dingo is still working', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $StopButton.IsEnabled = $false
    $StopButton.Content = 'Stopping...'
    if (Request-AdministratorStop $script:PendingApply) {
        $SummaryText.Text = 'Stopping. Dingo is finishing the setting it is on, then it will show you the results.'
    }
})
$window.Add_Closed({
    Stop-ToolUpdateCheck
    # Windows cannot always call a language pack back, so it is left to finish.
    if ($script:EarlyPack -and $script:EarlyPack.State -in @('Asking','Running')) {
        try { $script:EarlyPack.Timer.Stop() } catch {}
        Write-Log 'INFO' "Closed while the early $($script:EarlyPack.Packs) display-pack install was still $($script:EarlyPack.State.ToLowerInvariant()); Windows finishes it in the background."
    }
    Write-Log 'INFO' 'Application closed.'
})
[void]$window.ShowDialog()
