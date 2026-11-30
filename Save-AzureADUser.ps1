#--------------------------------------------------------------------------------
#
# Save-AzureADUser.ps1
#
#   -SkipUpdateCheck   Don't check the PowerShell Gallery for newer Microsoft Graph
#                      modules. Missing modules are still installed.
#
param(
    [switch]$SkipUpdateCheck
)

#--------------------------------------------------------------------------------
#
# Microsoft Graph modules used by this script
#
# Only the Graph sub-modules whose cmdlets this script calls are checked and
# installed, rather than the full Microsoft.Graph roll-up (around 40 modules).
#
#   Microsoft.Graph.Authentication                Connect-MgGraph, Disconnect-MgGraph, Get-MgContext
#   Microsoft.Graph.Users                         Get-MgUser
#   Microsoft.Graph.Identity.DirectoryManagement  Get-MgOrganization
#
$graphmodules = @(
    'Microsoft.Graph.Authentication',
    'Microsoft.Graph.Users',
    'Microsoft.Graph.Identity.DirectoryManagement'
)

#--------------------------------------------------------------------------------
#
# console helpers
#
# Unicode symbols are only used where the terminal font has them (Windows Terminal,
# VS Code), with plain ASCII elsewhere. They are built from code points because
# Windows PowerShell 5.1 reads this file as ANSI.
#
if ($env:WT_SESSION -or $env:TERM_PROGRAM -eq 'vscode')
{
    $spinnerframes = @(0x280B, 0x2819, 0x2839, 0x2838, 0x283C, 0x2834, 0x2826, 0x2827, 0x2807, 0x280F | ForEach-Object { [string][char]$_ })
    $symbolok      = [string][char]0x2713
    $symbolfail    = [string][char]0x2717
    $symbolpending = [string][char]0x2022
    $ellipsis      = [string][char]0x2026
}
else
{
    $spinnerframes = @('|', '/', '-', '\')
    $symbolok      = '+'
    $symbolfail    = 'x'
    $symbolpending = '-'
    $ellipsis      = '...'
}
$symbolwarn = '!'

# The spinner redraws its line in place, which only works in a real console
$canredraw = $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsOutputRedirected

function Format-Elapsed([TimeSpan]$Elapsed)
{
    if ($Elapsed.TotalSeconds -ge 60)
    {
        '{0}m {1:00}s' -f [Math]::Floor($Elapsed.TotalMinutes), $Elapsed.Seconds
    }
    else
    {
        '{0}s' -f [Math]::Floor($Elapsed.TotalSeconds)
    }
}

# Writes "  <symbol> <text> <detail>" with a coloured symbol and grey detail
function Write-Status([string]$Symbol, [string]$Colour, [string]$Text, [string]$Detail)
{
    Write-Host "  " -NoNewline
    Write-Host $Symbol -NoNewline -ForegroundColor $Colour
    if ($Detail)
    {
        Write-Host " $Text " -NoNewline
        Write-Host $Detail -ForegroundColor DarkGray
    }
    else
    {
        Write-Host " $Text"
    }
}

# Draws the spinner. It runs on a background thread that shares this console, so it
# keeps moving while this session is busy (installing, loading modules, signing in...).
# Everything it shows comes from the synchronised hashtable $sync, which can be
# changed while it runs:
#   Message     main text
#   Detail      grey status text
#   ThenDetail  replaces Detail once ThenAfter seconds have passed
#   Hint        added to the status once HintAfter seconds have passed
#   Progress    latest progress message from background work; overrides the above
#   Stop        set to $true to stop drawing
$spinnerdraw = {
    param($sync)

    $width = 80
    try { $width = $Host.UI.RawUI.WindowSize.Width } catch { }
    $frames = $sync.Frames
    $frame  = 0

    while (-not $sync.Stop)
    {
        $elapsed = $sync.Timer.Elapsed
        if ($elapsed.TotalSeconds -ge 60)
        {
            $time = '{0}m {1:00}s' -f [Math]::Floor($elapsed.TotalMinutes), $elapsed.Seconds
        }
        else
        {
            $time = '{0}s' -f [Math]::Floor($elapsed.TotalSeconds)
        }

        if ($sync.Progress)
        {
            $detail = $sync.Progress
        }
        else
        {
            $detail = $sync.Detail
            if ($sync.ThenDetail -and $elapsed.TotalSeconds -ge $sync.ThenAfter)
            {
                $detail = $sync.ThenDetail
            }
            if ($sync.Hint -and $elapsed.TotalSeconds -ge $sync.HintAfter)
            {
                $detail = (@($detail, $sync.Hint) | Where-Object { $_ }) -join ' - '
            }
        }

        # "  <spinner> <message>  (<elapsed>)  <detail>", cut to fit on one line
        $room  = $width - 4
        $part1 = " $($sync.Message)  "
        if ($part1.Length -gt $room) { $part1 = $part1.Substring(0, $room) }
        $room -= $part1.Length
        $part2 = "($time)"
        if ($detail) { $part2 += "  $detail" }
        if ($part2.Length -gt $room) { $part2 = $part2.Substring(0, [Math]::Max(0, $room)) }

        Write-Host "`r  " -NoNewline
        Write-Host $frames[$frame % $frames.Count] -NoNewline -ForegroundColor Cyan
        Write-Host $part1 -NoNewline
        Write-Host $part2.PadRight([Math]::Max(0, $room)) -NoNewline -ForegroundColor DarkGray

        $frame++
        Start-Sleep -Milliseconds 80
    }

    # clear the spinner line
    Write-Host ("`r" + (' ' * ($width - 1)) + "`r") -NoNewline
}

# Starts a spinner and returns it. Always stop it with Stop-Spinner in a finally block,
# so Ctrl+C can't leave it spinning. Afterwards, $spinner.Sync.Timer.Elapsed is how long
# it ran.
function Start-Spinner
{
    param(
        [string]$Message,
        [string]$Detail = '',
        [string]$ThenDetail = '',
        [double]$ThenAfter = 0,
        [string]$Hint = '',
        [double]$HintAfter = 20
    )

    $sync = [hashtable]::Synchronized(@{
        Message    = $Message
        Detail     = $Detail
        ThenDetail = $ThenDetail
        ThenAfter  = $ThenAfter
        Hint       = $Hint
        HintAfter  = $HintAfter
        Progress   = ''
        Stop       = $false
        Frames     = $spinnerframes
        Timer      = [Diagnostics.Stopwatch]::StartNew()
    })
    $spinner = [pscustomobject]@{ Sync = $sync; PowerShell = $null; Handle = $null; CursorVisible = $true }

    if ($canredraw)
    {
        try { $spinner.CursorVisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }

        # a runspace given this host writes to this console from its own thread
        $runspace = [runspacefactory]::CreateRunspace($Host)
        $runspace.Open()
        $spinner.PowerShell = [powershell]::Create()
        $spinner.PowerShell.Runspace = $runspace
        [void]$spinner.PowerShell.AddScript($spinnerdraw.ToString()).AddArgument($sync)
        $spinner.Handle = $spinner.PowerShell.BeginInvoke()
    }
    else
    {
        # ISE or redirected output: no animation, just say what's happening
        Write-Host "  $Message"
    }

    $spinner
}

function Stop-Spinner($Spinner)
{
    $Spinner.Sync.Stop = $true
    $Spinner.Sync.Timer.Stop()

    if ($Spinner.PowerShell)
    {
        # wait for the spinner to clear its line
        try { [void]$Spinner.PowerShell.EndInvoke($Spinner.Handle) } catch { }
        $Spinner.PowerShell.Runspace.Dispose()
        $Spinner.PowerShell.Dispose()
        $Spinner.PowerShell = $null
        try { [Console]::CursorVisible = $Spinner.CursorVisible } catch { }
    }
}

# Runs $ScriptBlock in a background runspace while a spinner is shown, and returns the
# script block's first output. The script block's first parameter is the spinner's
# synchronised hashtable: setting its Detail key updates the status text. Progress
# messages from the background work (e.g. download progress) are shown automatically.
function Invoke-WithSpinner
{
    param(
        [string]$Message,
        [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList,
        [string]$Hint = '',
        [double]$HintAfter = 20
    )

    $spinner = Start-Spinner -Message $Message -Hint $Hint -HintAfter $HintAfter
    $ps = [powershell]::Create()
    try
    {
        [void]$ps.AddScript($ScriptBlock.ToString()).AddArgument($spinner.Sync)
        foreach ($argument in $ArgumentList)
        {
            [void]$ps.AddArgument($argument)
        }
        $handle = $ps.BeginInvoke()

        while (-not $handle.IsCompleted)
        {
            # pass the newest progress message from the background work to the spinner
            $progress = $ps.Streams.Progress
            if ($progress.Count -gt 0)
            {
                $record = $progress[$progress.Count - 1]
                $progress.Clear()
                if ($record.RecordType -eq 'Completed')
                {
                    $spinner.Sync.Progress = ''
                }
                else
                {
                    $text = $record.Activity
                    if ($record.StatusDescription -and $record.StatusDescription -ne $record.Activity)
                    {
                        $text += ": $($record.StatusDescription)"
                    }
                    $spinner.Sync.Progress = $text
                }
            }
            Start-Sleep -Milliseconds 100
        }

        @($ps.EndInvoke($handle))[0]
    }
    finally
    {
        Stop-Spinner $spinner
        $ps.Dispose()
    }
}

#--------------------------------------------------------------------------------
#
# check the Microsoft Graph modules are installed and up to date
#
#
$isadmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")

# Use PSResourceGet when it's available: it is much faster than the PowerShellGet
# (Find-Module/Install-Module) that ships with Windows PowerShell 5.1.
$usepsresourceget = [bool](Get-Command -Name Install-PSResource -ErrorAction SilentlyContinue)

# Windows PowerShell 5.1 may default to TLS 1.0, which the PowerShell Gallery rejects
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# Runs in the background while the spinner is shown
$dependencycheck = {
    param($status, $modules, $skipupdatecheck, $usepsresourceget)

    $status.Detail = 'scanning installed modules'
    $available = @(Get-Module -ListAvailable -Name $modules | Select-Object Name, Version)
    $missing   = @($modules | Where-Object { -not ($available | Where-Object Name -eq $_) })

    $result = [pscustomobject]@{ Available = $available; Latest = $null; NeedsForeground = $false }

    if (-not $skipupdatecheck -or $missing)
    {
        if (-not $usepsresourceget -and -not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue))
        {
            # PowerShellGet will need to prompt to install the NuGet provider,
            # which can't be done from the background
            $result.NeedsForeground = $true
        }
        else
        {
            # Graph modules are released in lockstep, so one gallery lookup for
            # Microsoft.Graph.Authentication gives the target version for all of them.
            $status.Detail = 'checking the PowerShell Gallery'
            if ($usepsresourceget)
            {
                $result.Latest = (Find-PSResource -Name 'Microsoft.Graph.Authentication' -Repository PSGallery -ErrorAction SilentlyContinue).Version
            }
            else
            {
                $result.Latest = (Find-Module -Name 'Microsoft.Graph.Authentication' -Repository PSGallery -ErrorAction SilentlyContinue).Version
            }
        }
    }

    $result
}

Write-Host ""
$checktimer = [Diagnostics.Stopwatch]::StartNew()
$checks = Invoke-WithSpinner -Message "Checking script dependencies$ellipsis" -ScriptBlock $dependencycheck -ArgumentList @($graphmodules, $SkipUpdateCheck.IsPresent, $usepsresourceget) -Hint 'still working, this can take a minute' -HintAfter 15

$available     = $checks.Available
$latestversion = $checks.Latest

if ($checks.NeedsForeground)
{
    Write-Host "  Checking the PowerShell Gallery$ellipsis (you may be asked to install the NuGet provider)"
    $latestversion = (Find-Module -Name 'Microsoft.Graph.Authentication' -Repository PSGallery -ErrorAction SilentlyContinue).Version
}
$checktimer.Stop()

# Summarise what was found
$missing  = @()
$outdated = @()
$rows = foreach ($module in $graphmodules)
{
    $installedversion = ($available | Where-Object Name -eq $module | Sort-Object Version -Descending | Select-Object -First 1).Version
    if (-not $installedversion)
    {
        $missing += $module
        $version = '-'
        $state   = 'not installed'
        $colour  = 'Red'
    }
    elseif ($latestversion -and $installedversion -lt $latestversion)
    {
        $outdated += $module
        $version = $installedversion
        $state   = "update available ($latestversion)"
        $colour  = 'Yellow'
    }
    else
    {
        $version = $installedversion
        if ($latestversion) { $state = 'up to date' } else { $state = 'installed' }
        $colour  = 'Green'
    }
    [pscustomobject]@{ Name = $module; Version = $version; State = $state; Colour = $colour }
}

if ($missing -or $outdated)
{
    $icon = $symbolwarn; $iconcolour = 'Yellow'
}
else
{
    $icon = $symbolok; $iconcolour = 'Green'
}
Write-Host "  " -NoNewline
Write-Host $icon -NoNewline -ForegroundColor $iconcolour
Write-Host " Script dependencies checked " -NoNewline
Write-Host "($([Math]::Round($checktimer.Elapsed.TotalSeconds, 1))s)" -ForegroundColor DarkGray
foreach ($row in $rows)
{
    Write-Host ("      {0,-46}{1,-10}" -f $row.Name, $row.Version) -NoNewline
    Write-Host $row.State -ForegroundColor $row.Colour
}
if (-not $latestversion)
{
    if ($SkipUpdateCheck -and -not $missing)
    {
        Write-Host "      Update check skipped (-SkipUpdateCheck)" -ForegroundColor DarkGray
    }
    else
    {
        Write-Host "      The PowerShell Gallery could not be reached" -ForegroundColor DarkGray
    }
}
Write-Host ""

if ($missing -and -not $latestversion)
{
    Write-Warning "Missing Microsoft Graph PowerShell modules can't be installed because the PowerShell Gallery could not be reached."
    Exit
}

$toinstall    = @()
$installscope = 'AllUsers'

if ($missing -or $outdated)
{
    # Install anything missing and bring any installed modules up to the same version
    $toinstall = $missing + $outdated

    if ($isadmin)
    {
        if ($missing)
        {
            $install = Read-Host "Install the modules above (version $latestversion) for all users now? (Y/n)"
            if (@('', 'Y', 'Yes') -notcontains $install)
            {
                exit
            }
        }
        else
        {
            $install = Read-Host "Update the modules above to version $latestversion for all users now? (Y/n)"
            if (@('', 'Y', 'Yes') -notcontains $install)
            {
                Write-Warning "Continuing with the installed version of the Microsoft Graph PowerShell modules."
                $toinstall = @()
            }
        }
    }
    else
    {
        $documents  = [Environment]::GetFolderPath('MyDocuments')
        $userpath   = Join-Path $documents "$(if ($PSVersionTable.PSEdition -eq 'Core') { 'PowerShell' } else { 'WindowsPowerShell' })\Modules"
        $validchoices = @('1', '2', 'Q')

        Write-Host "  $symbolwarn This PowerShell window is not running as administrator." -ForegroundColor Yellow
        Write-Host "    Installing the modules for all users on this PC needs an elevated window." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "    [1] Install for my user profile only ($env:USERNAME) - no admin needed"
        Write-Host "        Installs to $userpath" -ForegroundColor DarkGray
        if ($documents -match 'OneDrive')
        {
            Write-Host "        Note: your Documents folder is synced by OneDrive, which can cause problems with these modules." -ForegroundColor DarkYellow
        }
        Write-Host "    [2] Install for all users - show me how to run this script as administrator"
        if (-not $missing)
        {
            Write-Host "    [3] Skip the update and continue with the installed version"
            $validchoices += '3'
        }
        Write-Host "    [Q] Quit"
        Write-Host ""

        do
        {
            $choice = (Read-Host "  Choose an option").Trim().ToUpper()
        }
        until ($validchoices -contains $choice)

        switch ($choice)
        {
            '1'
            {
                $installscope = 'CurrentUser'
            }
            '2'
            {
                Write-Host ""
                Write-Host "  To install for all users, run this script from an elevated PowerShell window:" -ForegroundColor Cyan
                Write-Host "    1. Close this window."
                Write-Host "    2. Open the Start menu, type PowerShell, right-click it and choose 'Run as administrator'."
                Write-Host "       ('Open PowerShell window here' in File Explorer is never elevated.)" -ForegroundColor DarkGray
                Write-Host "    3. Run these two commands:"
                Write-Host "         cd `"$((Get-Location).Path)`"" -ForegroundColor White
                Write-Host "         powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -ForegroundColor White
                Write-Host ""
                exit
            }
            '3'
            {
                Write-Warning "Continuing with the installed version of the Microsoft Graph PowerShell modules."
                $toinstall = @()
            }
            'Q'
            {
                exit
            }
        }
    }
}

if ($toinstall)
{
    # Install in dependency order (Authentication first) so the later modules can reuse it
    $toinstall = @($graphmodules | Where-Object { $toinstall -contains $_ })

    if ($installscope -eq 'AllUsers')
    {
        $scopetext = 'all users'
    }
    else
    {
        $scopetext = "your user profile ($env:USERNAME)"
    }

    Write-Host ""
    Write-Host "  Installing $($toinstall.Count) Microsoft Graph module(s) for $scopetext."
    Write-Host "  Downloads can take a few minutes. Please don't close this window." -ForegroundColor DarkGray
    Write-Host ""

    # Runs in the background while the spinner is shown. Returns an error message, or nothing.
    $installmodule = {
        param($status, $module, $version, $scope, $usepsresourceget)

        $status.Detail = 'downloading from the PowerShell Gallery'
        try
        {
            if ($usepsresourceget)
            {
                Install-PSResource -Name $module -Version $version -Repository PSGallery -Scope $scope -TrustRepository -ErrorAction Stop
            }
            else
            {
                Install-Module -Name $module -RequiredVersion $version -Repository PSGallery -Scope $scope -Force -ErrorAction Stop
            }
        }
        catch
        {
            $_.Exception.Message
        }
    }

    $count = 0
    foreach ($module in $toinstall)
    {
        $count++
        $installtimer = [Diagnostics.Stopwatch]::StartNew()
        $installerror = Invoke-WithSpinner -Message "Installing $module $latestversion ($count of $($toinstall.Count))" -ScriptBlock $installmodule -ArgumentList @($module, "$latestversion", $installscope, $usepsresourceget) -Hint 'still working, large modules can take a few minutes'
        $installtimer.Stop()

        if ($installerror)
        {
            Write-Status $symbolfail 'Red' "Failed to install $module $latestversion"
            Write-Warning $installerror
            Exit
        }
        Write-Status $symbolok 'Green' "Installed $module $latestversion" "($(Format-Elapsed $installtimer.Elapsed))"
    }
}

# Load one matching version of all the Graph modules. If several Graph versions are
# installed side by side, auto-loading can mix them and fail with
# "Assembly with same name is already loaded".
$graphversion = Get-Module -ListAvailable -Name $graphmodules |
    Group-Object { $_.Version.ToString() } |
    Where-Object { @($_.Group.Name | Sort-Object -Unique).Count -eq $graphmodules.Count } |
    ForEach-Object { [version]$_.Name } |
    Sort-Object -Descending |
    Select-Object -First 1

if (-not $graphversion)
{
    Write-Warning "No single version of the Microsoft Graph PowerShell modules is installed for all of:`n  $($graphmodules -join "`n  ")`nPlease re-run this script to update them."
    Exit
}

# Importing has to happen in this session, so the spinner runs on its own thread meanwhile
Write-Host ""
foreach ($module in $graphmodules)
{
    $spinner = Start-Spinner -Message "Loading $module $graphversion$ellipsis" -Hint 'large modules can take a little while to load' -HintAfter 10
    try
    {
        Import-Module -Name $module -RequiredVersion $graphversion -ErrorAction Stop
    }
    finally
    {
        Stop-Spinner $spinner
    }
    Write-Status $symbolok 'Green' "Loaded $module $graphversion" "($(Format-Elapsed $spinner.Sync.Timer.Elapsed))"
}

#--------------------------------------------------------------------------------
#
# main process
#


# Clear any existing or cached Graph sign-in so a previous account or tenant is never
# reused, then make a new connection.
# -ContextScope Process keeps the sign-in in memory for this run only: nothing is cached to
# disk, so every run needs an interactive sign-in and a later run can't silently reuse it.
Write-Host ""
Write-Host "  Sign in with an account from the tenant you're exporting users from."
Write-Host "  The sign-in window can open behind this one, so check the taskbar if you can't see it." -ForegroundColor DarkGray
Write-Host ""

$spinner = Start-Spinner -Message "Signing in to Microsoft Graph$ellipsis" -Detail 'clearing any previous sign-in'
try
{
    try
    {
        Disconnect-MgGraph -ErrorAction Stop | Out-Null
    }
    catch
    {
        # nothing was connected
    }

    $spinner.Sync.Detail     = 'launching the sign-in window'
    $spinner.Sync.ThenDetail = 'waiting for you to sign in'
    $spinner.Sync.ThenAfter  = $spinner.Sync.Timer.Elapsed.TotalSeconds + 4
    $spinner.Sync.Hint       = "can't see it? check behind this window"
    $spinner.Sync.HintAfter  = $spinner.Sync.Timer.Elapsed.TotalSeconds + 20

    connect-mggraph -scopes "User.Read.All,Organization.Read.All" -ContextScope Process -NoWelcome -ErrorAction Stop
}
finally
{
    Stop-Spinner $spinner
}
Write-Status $symbolok 'Green' 'Signed in to Microsoft Graph' "($(Format-Elapsed $spinner.Sync.Timer.Elapsed))"

$spinner = Start-Spinner -Message "Reading tenant details$ellipsis"
try
{
    $tenant=get-mgorganization
}
finally
{
    Stop-Spinner $spinner
}

# Confirm the tenant before exporting. Windows offers the PC's own work account first in the
# sign-in window, so make sure that wasn't picked by mistake.
Write-Host ""
Write-Host "  Signed in as $((Get-MgContext).Account) to tenant: $($tenant.DisplayName) ($($tenant.Id))" -ForegroundColor Yellow
$confirm = Read-Host '  Is this the correct tenant? (Y/n)'
if (@('', 'Y', 'Yes') -notcontains $confirm)
{
    disconnect-mggraph | Out-Null
    Write-Status $symbolwarn 'Yellow' 'Signed out of Microsoft Graph. No file was created.'
    exit
}
Write-Host ""

# Get details
$spinner = Start-Spinner -Message "Fetching users from $($tenant.DisplayName)$ellipsis" -Hint 'large tenants can take a few minutes' -HintAfter 15
try
{
    $users=get-mguser -all
}
finally
{
    Stop-Spinner $spinner
}
Write-Status $symbolok 'Green' "Fetched $(@($users).Count) users" "($(Format-Elapsed $spinner.Sync.Timer.Elapsed))"

# Status line while the XML file is written; it's redrawn as done afterwards
$writingtext = "  $symbolpending Writing ForensiTAzureID.xml$ellipsis"
Write-Host $writingtext -NoNewline:$canredraw -ForegroundColor DarkGray

# Create the XML file
$xmlsettings = New-Object System.Xml.XmlWriterSettings
$xmlsettings.Indent = $true
$xmlsettings.IndentChars = "    "

$XmlWriter = [System.XML.XmlWriter]::Create("$((Get-Location).Path)\ForensiTAzureID.xml", $xmlsettings)

# Write the XML Declaration and set the XSL
$xmlWriter.WriteStartDocument()
$xmlWriter.WriteProcessingInstruction("xml-stylesheet", "type='text/xsl' href='style.xsl'")

# Start the Root Element 
$xmlWriter.WriteStartElement("ForensiTAzureID")

# Write the Azure AD domain details as attributes
$xmlWriter.WriteAttributeString("ObjectId", $($tenant.Id))
$xmlWriter.WriteAttributeString("Name", $($tenant.VerifiedDomains.Name));
$xmlWriter.WriteAttributeString("DisplayName", $($tenant.DisplayName));


#Parse the data
ForEach ($user in $users)
{
    $xmlWriter.WriteStartElement("User")
    $xmlWriter.WriteElementString("UserPrincipalName",$($user.UserPrincipalName))
    $xmlWriter.WriteElementString("ObjectId",$($user.Id))
    $xmlWriter.WriteElementString("DisplayName",$($user.DisplayName))
    $xmlWriter.WriteEndElement()
}

$xmlWriter.WriteEndElement()

# Close the XML Document
$xmlWriter.WriteEndDocument()
$xmlWriter.Flush()
$xmlWriter.Close()

if ($canredraw)
{
    Write-Host ("`r" + (' ' * $writingtext.Length) + "`r") -NoNewline
}
Write-Status $symbolok 'Green' "Wrote $(@($users).Count) users to ForensiTAzureID.xml"

disconnect-mggraph | Out-Null
Write-Status $symbolok 'Green' 'Signed out of Microsoft Graph'
Write-Host ""

write-host "Azure user ID file created: $((Get-Location).Path)\ForensiTAzureID.xml" -ForegroundColor Green