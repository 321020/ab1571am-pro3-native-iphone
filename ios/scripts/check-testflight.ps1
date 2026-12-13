#Requires -Version 7.0
<#
Read-only. Checks the repository controls, build evidence and secret *names*.
No Apple login, key values, environment changes, signing or workflow dispatch.
#>
[CmdletBinding()]
param([switch]$Json, [switch]$RequireSigning)
$ErrorActionPreference = 'Stop'
$repo = 'JoJoJoinme/ab1571am-pro3-native-iphone'
$required = @(
    'ASC_KEY_ID','ASC_ISSUER_ID','ASC_KEY_P8_BASE64',
    'IOS_DISTRIBUTION_P12_BASE64','IOS_DISTRIBUTION_P12_PASSWORD','IOS_PROFILE_BASE64'
)
$gh = (Get-Command gh -CommandType Application -ErrorAction Stop).Source
function Read-EarbudGitHub([string]$Resource) {
    $lines = & $gh api --hostname github.com --method GET "repos/$repo/$Resource"
    if ($LASTEXITCODE -ne 0) {throw "Cannot read GitHub resource $Resource. Check gh authentication and repository access."}
    return ($lines | ConvertFrom-Json)
}
$envRules = Read-EarbudGitHub 'environments/testflight'
$branches = Read-EarbudGitHub 'environments/testflight/deployment-branch-policies'
$restricted = $envRules.deployment_branch_policy.custom_branch_policies -eq $true -and
              $branches.total_count -eq 1 -and $branches.branch_policies[0].name -ceq 'main' -and
              $branches.branch_policies[0].type -ceq 'branch'
$names = & $gh secret list --repo "github.com/$repo" --env testflight --json name | ConvertFrom-Json
if ($LASTEXITCODE -ne 0){throw 'Cannot read TestFlight environment secret names.'}
$missing = @($required | Where-Object { $_ -notin @($names.name) })
$variables = & $gh variable list --repo "github.com/$repo" --json name | ConvertFrom-Json
if ($LASTEXITCODE -ne 0){throw 'Cannot read repository variable names.'}
$bundle = 'xyz.helious.earbudlab'
if ('IOS_BUNDLE_ID' -in @($variables.name)) {
    $bundle = & $gh variable get IOS_BUNDLE_ID --repo "github.com/$repo"
    if ($LASTEXITCODE -ne 0){throw 'Cannot read IOS_BUNDLE_ID.'}
}
$sha = (Read-EarbudGitHub 'commits/main').sha
$runs = [ordered]@{}
foreach ($workflow in @('ios.yml','testflight.yml')) {
    $all = Read-EarbudGitHub "actions/workflows/$workflow/runs?branch=main&per_page=20"
    $run = @($all.workflow_runs | Where-Object { $_.head_sha -ceq $sha -and
        ($workflow -eq 'ios.yml' -or $_.event -eq 'workflow_dispatch') } | Select-Object -First 1)
    if (!$run.Count) {
        $runs[$workflow] = [ordered]@{ status='no matching run'; url=$null }
        continue
    }
    $value = if ($run[0].status -eq 'completed') {$run[0].conclusion} else {$run[0].status}
    if ($workflow -eq 'testflight.yml' -and $value -eq 'success') {
        $evidence = Read-EarbudGitHub "actions/runs/$($run[0].id)/artifacts"
        $preflight = @($evidence.artifacts | Where-Object { $_.name -like 'testflight-preflight-*' -and !$_.expired })
        if (!$preflight.Count) { $value='no current unsigned archive evidence' }
    }
    $runs[$workflow] = [ordered]@{ status=$value; url=$run[0].html_url }
}
$checksOK = $runs['ios.yml'].status -eq 'success' -and $runs['testflight.yml'].status -eq 'success'
$report = [ordered]@{
    repository=$repo; branch='main'; commit=$sha; bundle=$bundle; deploymentRestrictedToMain=$restricted
    workflows=$runs; missingEnvironmentSecrets=$missing
    readyToValidate=($restricted -and $checksOK -and !$missing.Count)
    appleAccountChecked=$false; signingChecked=$false; uploaded=$false
}
if ($Json) { $report | ConvertTo-Json -Depth 6 }
else {
    Write-Host "EarbudLab $sha ($bundle)"
    foreach ($key in $runs.Keys) { Write-Host "$key $($runs[$key].status) $($runs[$key].url)" }
    if (!$restricted) {Write-Warning 'Restrict testflight deployments to the main branch.'}
    if ($missing.Count) {Write-Host ('Missing names in testflight environment: ' + ($missing -join ', '))}
    if ($report.readyToValidate) {Write-Host 'Ready for manual validate. Signing and Apple access remain unverified.'}
    else {Write-Host 'Not ready for signed validation. See ios/TESTFLIGHT.md.'}
}
if ($RequireSigning -and !$report.readyToValidate) {exit 2}
