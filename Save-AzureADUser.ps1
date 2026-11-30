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
    $ellipsis      = [string][char]0x2026
}
else
{
    $spinnerframes = @('|', '/', '-', '\')
    $symbolok      = '+'
    $ellipsis      = '...'
}
$symbolwarn = '!'

# Runs $ScriptBlock in a background runspace while an animated spinner is shown.
# The script block's first parameter is a synchronised hashtable: setting its Text
# key updates the status shown next to the spinner.
function Invoke-WithSpinner
{
    param(
        [string]$Message,
        [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList
    )

    $status = [hashtable]::Synchronized(@{ Text = '' })
    $ps = [powershell]::Create()
    [void]$ps.AddScript($ScriptBlock.ToString()).AddArgument($status)
    foreach ($argument in $ArgumentList)
    {
        [void]$ps.AddArgument($argument)
    }

    $timer  = [Diagnostics.Stopwatch]::StartNew()
    $handle = $ps.BeginInvoke()

    try
    {
        if ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsOutputRedirected)
        {
            $width = 80
            try { $width = $Host.UI.RawUI.WindowSize.Width } catch { }
            $cursorvisible = $true
            try { $cursorvisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }

            try
            {
                $frame = 0
                while (-not $handle.IsCompleted)
                {
                    $spinner = $spinnerframes[$frame % $spinnerframes.Count]
                    $detail  = "$($status.Text) ($([int]$timer.Elapsed.TotalSeconds)s)"
                    $padding = [Math]::Max(0, $width - 1 - ("  $spinner $Message  $detail").Length)

                    Write-Host "`r  " -NoNewline
                    Write-Host $spinner -NoNewline -ForegroundColor Cyan
                    Write-Host " $Message  " -NoNewline
                    Write-Host ($detail + (' ' * $padding)) -NoNewline -ForegroundColor DarkGray

                    $frame++
                    Start-Sleep -Milliseconds 80
                }
            }
            finally
            {
                # clear the spinner line and restore the cursor, even on Ctrl+C
                Write-Host ("`r" + (' ' * ($width - 1)) + "`r") -NoNewline
                try { [Console]::CursorVisible = $cursorvisible } catch { }
            }
        }
        else
        {
            # ISE or redirected output: no animation, just wait
            Write-Host "  $Message"
            while (-not $handle.IsCompleted) { Start-Sleep -Milliseconds 100 }
        }

        @($ps.EndInvoke($handle))[0]
    }
    finally
    {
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

    $status.Text = 'scanning installed modules'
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
            $status.Text = 'checking the PowerShell Gallery'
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
$checks = Invoke-WithSpinner -Message "Checking script dependencies$ellipsis" -ScriptBlock $dependencycheck -ArgumentList @($graphmodules, $SkipUpdateCheck.IsPresent, $usepsresourceget)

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

foreach ($module in $toinstall)
{
    Write-Host "  Installing $module $latestversion ($installscope)$ellipsis"
    if ($usepsresourceget)
    {
        Install-PSResource -Name $module -Version $latestversion -Repository PSGallery -Scope $installscope -TrustRepository -ErrorAction Stop
    }
    else
    {
        Install-Module -Name $module -RequiredVersion $latestversion -Repository PSGallery -Scope $installscope -Force -ErrorAction Stop
    }
    Write-Host "  " -NoNewline
    Write-Host $symbolok -NoNewline -ForegroundColor Green
    Write-Host " Installed $module"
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

foreach ($module in $graphmodules)
{
    Import-Module -Name $module -RequiredVersion $graphversion -ErrorAction Stop
}

#--------------------------------------------------------------------------------
#
# main process
#


# Clear any existing or cached Graph sign-in so a previous account or tenant is never reused
try
{
    Disconnect-MgGraph -ErrorAction Stop | Out-Null
}
catch
{
    # nothing was connected
}

# make new connection
# -ContextScope Process keeps the sign-in in memory for this run only: nothing is cached to
# disk, so every run needs an interactive sign-in and a later run can't silently reuse it.
connect-mggraph -scopes "User.Read.All,Organization.Read.All" -ContextScope Process -NoWelcome -ErrorAction Stop

# Confirm the tenant before exporting. Windows offers the PC's own work account first in the
# sign-in window, so make sure that wasn't picked by mistake.
$tenant=get-mgorganization
Write-Host "Signed in as $((Get-MgContext).Account) to tenant: $($tenant.DisplayName) ($($tenant.Id))" -ForegroundColor Yellow
$confirm = Read-Host 'Is this the correct tenant? (Y/n)'
if (@('', 'Y', 'Yes') -notcontains $confirm)
{
    disconnect-mggraph | Out-Null
    exit
}

# Get details
$users=get-mguser -all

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

disconnect-mggraph

write-host "Azure user ID file created: $((Get-Location).Path)\ForensiTAzureID.xml" -ForegroundColor Green