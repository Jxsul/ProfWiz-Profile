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
# check the Microsoft Graph modules are installed and up to date
#
#
$isadmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")

# Use PSResourceGet when it's available: it is much faster than the PowerShellGet
# (Find-Module/Install-Module) that ships with Windows PowerShell 5.1.
$usepsresourceget = [bool](Get-Command -Name Install-PSResource -ErrorAction SilentlyContinue)

$available = Get-Module -ListAvailable -Name $graphmodules
$missing = @($graphmodules | Where-Object { -not ($available | Where-Object Name -eq $_) })

# Graph modules are released in lockstep, so one gallery lookup for
# Microsoft.Graph.Authentication gives the target version for all of them.
$latestversion = $null
if (-not $SkipUpdateCheck -or $missing)
{
    # Windows PowerShell 5.1 may default to TLS 1.0, which the PowerShell Gallery rejects
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    if ($usepsresourceget)
    {
        $latestversion = (Find-PSResource -Name 'Microsoft.Graph.Authentication' -Repository PSGallery -ErrorAction SilentlyContinue).Version
    }
    else
    {
        $latestversion = (Find-Module -Name 'Microsoft.Graph.Authentication' -Repository PSGallery -ErrorAction SilentlyContinue).Version
    }
}

$outdated = @()
if ($latestversion)
{
    foreach ($module in $graphmodules)
    {
        $installedversion = ($available | Where-Object Name -eq $module | Sort-Object Version -Descending | Select-Object -First 1).Version
        if ($installedversion -and $installedversion -lt $latestversion)
        {
            $outdated += $module
        }
    }
}

$toinstall = @()

if ($missing)
{
    if (-not $latestversion)
    {
        Write-Warning "The following Microsoft Graph PowerShell modules are not installed and the PowerShell Gallery could not be reached:`n  $($missing -join "`n  ")"
        Exit
    }

    # Install the missing modules, and bring any installed ones up to the same version
    $toinstall = $missing + $outdated
    Write-Host "The following Microsoft Graph PowerShell modules need to be installed or updated to version $($latestversion):`n  $($toinstall -join "`n  ")"

    if (-not $isadmin)
    {
        Write-Warning "Administrator permissions are needed to install the Microsoft Graph PowerShell modules.`nPlease re-run this script as an Administrator."
        Exit
    }

    $install = Read-Host 'Do you want to install them now? (Y/n)'
    if (@('', 'Y', 'Yes') -notcontains $install)
    {
        exit
    }
}
elseif ($outdated)
{
    Write-Host "Version $latestversion of the following Microsoft Graph PowerShell modules is available:`n  $($outdated -join "`n  ")"

    if (-not $isadmin)
    {
        Write-Warning "Administrator permissions are needed to update the Microsoft Graph PowerShell modules. Continuing with the installed version."
    }
    else
    {
        $install = Read-Host 'Do you want to update them now? (Y/n)'
        if (@('', 'Y', 'Yes') -contains $install)
        {
            $toinstall = $outdated
        }
        else
        {
            Write-Warning "Continuing with the installed version of the Microsoft Graph PowerShell modules."
        }
    }
}

foreach ($module in $toinstall)
{
    Write-Host "Installing $module $latestversion..."
    if ($usepsresourceget)
    {
        Install-PSResource -Name $module -Version $latestversion -Repository PSGallery -Scope AllUsers -TrustRepository -ErrorAction Stop
    }
    else
    {
        Install-Module -Name $module -RequiredVersion $latestversion -Repository PSGallery -Scope AllUsers -Force -ErrorAction Stop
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
    Write-Warning "No single version of the Microsoft Graph PowerShell modules is installed for all of:`n  $($graphmodules -join "`n  ")`nPlease re-run this script as an Administrator to update them."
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