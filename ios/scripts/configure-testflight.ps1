#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$P12,
    [Parameter(Mandatory)][string]$Provision,
    [Parameter(Mandatory)][string]$P8,
    [Parameter(Mandatory)][guid]$IssuerId,
    [ValidatePattern('^[A-Z0-9]{10}$')][string]$KeyId,
    [ValidatePattern('^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$')][string]$BundleId = 'xyz.helious.earbudlab',
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
$repo = 'JoJoJoinme/ab1571am-pro3-native-iphone'
$environment = 'testflight'

function Read-Base64ForSecret([string]$File, [string]$Suffix) {
    $resolved = Get-Item -LiteralPath $File
    if ($resolved.Extension -ne $Suffix -or $resolved.PSIsContainer -or $resolved.Length -lt 64) {
        throw "Expected a nonempty $Suffix file."
    }
    $data = [IO.File]::ReadAllBytes($resolved.FullName)
    try {
        $encoded = [Convert]::ToBase64String($data)
        if ($encoded.Length -gt 49152) { throw "File exceeds the GitHub Actions secret limit after Base64 conversion." }
        return $encoded
    } finally { [Array]::Clear($data, 0, $data.Length) }
}
function Set-EarbudSecret([string]$Name, [string]$Value) {
    # Redirect standard input, without a shell, a command argument containing the value or a temp file.
    $proc = [System.Diagnostics.Process]::new()
    try {
        $proc.StartInfo.FileName = (Get-Command gh -CommandType Application -ErrorAction Stop).Source
        $proc.StartInfo.UseShellExecute = $false
        $proc.StartInfo.RedirectStandardInput = $true
        $proc.StartInfo.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
        $proc.StartInfo.Environment.Remove('GH_DEBUG') | Out-Null
        foreach ($arg in @('secret','set',$Name,'--env',$environment,'--repo',"github.com/$repo")) {
            $proc.StartInfo.ArgumentList.Add($arg)
        }
        if (!$proc.Start()) { throw "Unable to start GitHub CLI." }
        $proc.StandardInput.Write($Value)
        $proc.StandardInput.Close()
        $proc.WaitForExit()
        if ($proc.ExitCode) { throw "Failed to set $Name. Correct the configuration and repeat the full command." }
        Write-Host "Updated $Name"
    } finally { $proc.Dispose() }
}

if (!$KeyId) {
    if ([IO.Path]::GetFileName($P8) -cnotmatch '^AuthKey_([A-Z0-9]{10})\.p8$') {
        throw 'Pass -KeyId explicitly or use the original AuthKey_XXXXXXXXXX.p8 filename.'
    }
    $KeyId = $Matches[1]
}
if ($BundleId.StartsWith('com.example.') -or $KeyId -cnotmatch '^[A-Z0-9]{10}$' -or $IssuerId -eq [guid]::Empty) {
    throw 'Review Bundle ID, Key ID and Issuer ID.'
}
$inputs = [ordered]@{
    ASC_KEY_ID = $KeyId
    ASC_ISSUER_ID = $IssuerId.ToString()
    ASC_KEY_P8_BASE64 = Read-Base64ForSecret $P8 '.p8'
    IOS_DISTRIBUTION_P12_BASE64 = Read-Base64ForSecret $P12 '.p12'
    IOS_PROFILE_BASE64 = Read-Base64ForSecret $Provision '.mobileprovision'
}
if (![IO.File]::ReadAllText((Get-Item -LiteralPath $P8).FullName).Contains('BEGIN PRIVATE KEY')) {
    throw 'The .p8 file is not an Apple private key in PEM format.'
}
Write-Host "Target github.com/$repo / $environment. Bundle ID $BundleId."
if (!$Apply -or !$PSCmdlet.ShouldProcess("$repo / $environment", 'Set six environment secrets and the repository bundle ID variable')) {
    Write-Host 'Local file and identifier checks passed. Nothing has been uploaded. Certificate and profile matching runs on macOS.'
    return
}

$rules = gh api --hostname github.com "repos/$repo/environments/$environment/deployment-branch-policies" | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $rules.total_count -ne 1 -or $rules.branch_policies[0].name -cne 'main' -or $rules.branch_policies[0].type -ne 'branch') {
    throw 'The testflight environment must be restricted to the main branch.'
}
$password = Read-Host 'Apple Distribution .p12 password' -AsSecureString
if (!$password.Length) { throw 'A nonempty P12 password is required.' }
try {
    $credential = [pscredential]::new('P12', $password)
    $inputs['IOS_DISTRIBUTION_P12_PASSWORD'] = $credential.GetNetworkCredential().Password
    foreach ($key in $inputs.Keys) { Set-EarbudSecret $key $inputs[$key] }
    gh variable set IOS_BUNDLE_ID --repo "github.com/$repo" --body $BundleId
    if ($LASTEXITCODE) { throw 'Failed to set IOS_BUNDLE_ID.' }
    Write-Host 'Values configured. Run the validation action manually before uploading.'
} finally {
    $inputs.Clear()
    $password.Dispose()
    Remove-Variable credential -ErrorAction SilentlyContinue
}
