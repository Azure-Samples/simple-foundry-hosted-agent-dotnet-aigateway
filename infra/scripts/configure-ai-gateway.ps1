$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $true

$aiGatewayApiVersion = "2026-11-01"
$legacyAiGatewayApiVersion = "2025-09-01-preview"
$foundryUserRoleId = "53ca6127-db72-4b80-b1b0-d745d6d5456d"
$monitoringMetricsPublisherRoleId = "3913510d-42f4-4e42-8a64-420c390055eb"
$appInsightsApiVersion = "2020-02-02"
$roleAssignmentsApiVersion = "2022-04-01"
$defaultRepository = "microsoft/agent-framework"
$githubMcpServer = "https://api.githubcopilot.com/mcp/"
$githubMcpTools = "list_pull_requests,list_issues,actions_list"
$toolboxName = "repo-digest-tools"
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path

function Get-AzdValue($Name) {
    $PSNativeCommandUseErrorActionPreference = $false
    $value = azd env get-value $Name 2>$null
    if ($LASTEXITCODE -eq 0) { return ([string]$value).Trim() }
    return ""
}

function First-Value([string[]]$Values) {
    foreach ($value in $Values) {
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
    }
    return ""
}

function Require-Value($Name, $Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw "$Name is required after azd provision."
    }
    return $Value
}

function Get-SubscriptionId {
    $value = First-Value @($env:AZURE_SUBSCRIPTION_ID, (Get-AzdValue "AZURE_SUBSCRIPTION_ID"))
    if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
    $PSNativeCommandUseErrorActionPreference = $false
    $accountJson = az account show -o json 2>$null
    if ($LASTEXITCODE -eq 0) {
        return [string]($accountJson | Out-String | ConvertFrom-Json).id
    }
    return ""
}

function Test-GitHubMcpCredential([string]$Repository, [string]$Token) {
    $leastPrivilegeDoc = "IMPLEMENTATION_NOTES.md#tighten-the-github-credential-to-least-privilege"
    if ($Repository -notmatch "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$") {
        throw "GITHUB_REPOSITORY must use the owner/repository format."
    }
    if ([string]::IsNullOrWhiteSpace($Token)) {
        throw "GITHUB_MCP_TOKEN_TO_VALIDATE is required."
    }

    $warnings = [System.Collections.Generic.List[string]]::new()
    if (-not ($Token.StartsWith("github_pat_", [StringComparison]::Ordinal) -or
              $Token.StartsWith("ghs_", [StringComparison]::Ordinal))) {
        $warnings.Add(
            "Using a broad, account-wide GitHub credential (OAuth or classic token). " +
            "It works, but the postprovision hook stores it in the cloud AI Gateway ToolServer. " +
            "For the least-privilege fix (GitHub portal and command-line steps), open $leastPrivilegeDoc"
        )
    } else {
        $headers = @{
            Accept = "application/vnd.github+json"
            Authorization = "Bearer $Token"
            "User-Agent" = "foundry-ai-gateway-sample"
            "X-GitHub-Api-Version" = "2022-11-28"
        }
        $repositoryUrl = "https://api.github.com/repos/$Repository"
        try {
            $payload = Invoke-RestMethod -Method Get -Uri $repositoryUrl -Headers $headers -TimeoutSec 30
            if ($null -ne $payload.permissions) {
                if ($payload.permissions.pull -ne $true) {
                    $warnings.Add("The GitHub credential may not have read access to $Repository.")
                }
                $grantedWrite = @()
                foreach ($perm in @("admin", "maintain", "push", "triage")) {
                    if ($payload.permissions.$perm -eq $true) {
                        $grantedWrite += $perm
                    }
                }
                if ($grantedWrite.Count -gt 0) {
                    $warnings.Add(
                        "The GitHub credential has write-capable repository permissions (" +
                        ($grantedWrite -join ", ") +
                        "). Prefer a read-only token; see $leastPrivilegeDoc"
                    )
                }
            }
            $endpoints = @(
                @{ Description = "repository contents"; Path = "contents" },
                @{ Description = "repository issues"; Path = "issues?per_page=1" },
                @{ Description = "repository pull requests"; Path = "pulls?per_page=1" },
                @{ Description = "repository Actions runs"; Path = "actions/runs?per_page=1" }
            )
            foreach ($ep in $endpoints) {
                try {
                    Invoke-RestMethod -Method Get -Uri "$repositoryUrl/$($ep.Path)" -Headers $headers -TimeoutSec 30 | Out-Null
                } catch {
                    $warnings.Add("Could not verify $($ep.Description) read access ($($_.Exception.Message)).")
                }
            }
        } catch {
            $warnings.Add("Could not verify repository read access for $Repository ($($_.Exception.Message)). Provisioning continues.")
        }
    }

    foreach ($warning in $warnings) {
        [Console]::Error.WriteLine("Warning: $warning")
    }
    if ($warnings.Count -gt 0) {
        Write-Host "Continuing with the selected GitHub credential. See the warnings above to tighten it to least privilege."
    } else {
        Write-Host "GitHub MCP credential has the required read access and no coarse write role on the target repository."
    }
}

function Remove-AzdEnvValues([string[]]$Names) {
    $envFile = $env:AZD_ENV_FILE
    if ([string]::IsNullOrWhiteSpace($envFile)) {
        $envFile = Join-Path (Get-Location) ".azure/$environmentName/.env"
    }
    if (-not (Test-Path $envFile)) { return }
    $remove = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $Names) { [void]$remove.Add($name) }
    $lines = Get-Content $envFile | Where-Object {
        $key = ($_ -split "=", 2)[0]
        -not $remove.Contains($key)
    }
    Set-Content -Path $envFile -Value $lines
}

function Test-AzRestResource($Uri) {
    $PSNativeCommandUseErrorActionPreference = $false
    az rest --method get --uri $Uri -o none 2>$null | Out-Null
    return $LASTEXITCODE -eq 0
}

function Get-AzRestOptional($Uri) {
    $PSNativeCommandUseErrorActionPreference = $false
    $json = az rest --method get --uri $Uri -o json 2>$null
    if ($LASTEXITCODE -eq 0) {
        return $json | Out-String | ConvertFrom-Json
    }
    return $null
}

function Invoke-AzRestPutJson($Uri, $Body) {
    $tempFile = [IO.Path]::GetTempFileName()
    try {
        $json = $Body | ConvertTo-Json -Depth 30 -Compress
        [IO.File]::WriteAllText($tempFile, $json, [Text.UTF8Encoding]::new($false))
        az rest --method put --uri $Uri --body "@$tempFile" -o none | Out-Null
    } finally {
        Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
    }
}

function Test-GatewayModelRoute($GatewayUrl, $Model) {
    $uri = $GatewayUrl.TrimEnd("/") + "/default/models/openai/v1/responses"
    $tokenJson = az account get-access-token --subscription $subscriptionId `
        --scope https://ai.gateway.azure.com/Data.All -o json
    if ($LASTEXITCODE -ne 0) { throw "Could not acquire an AI Gateway delegated token." }
    $token = [string]($tokenJson | Out-String | ConvertFrom-Json).accessToken
    $token = Require-Value "AI Gateway delegated token (run az login)" $token
    $headers = @{ Authorization = "Bearer $token" }
    $body = @{
        model = $Model
        input = "Reply with exactly one word: ok"
        max_output_tokens = 128
        store = $false
    } | ConvertTo-Json -Depth 5 -Compress
    $status = "unavailable"

    for ($attempt = 1; $attempt -le 15; $attempt++) {
        try {
            $response = Invoke-WebRequest `
                -Method Post `
                -Uri $uri `
                -Headers $headers `
                -ContentType "application/json" `
                -Body $body -TimeoutSec 60 -SkipHttpErrorCheck
            $status = [int]$response.StatusCode
            if ($status -ge 200 -and $status -lt 300) {
                Write-Host "AI Gateway model route is ready."
                return
            }
        } catch {
            throw "AI Gateway model route request failed; check network connectivity."
        }
        if ($status -notin @(403, 404, 429) -and $status -lt 500) { break }
        if ($attempt -lt 15) {
            Write-Host "Waiting for the AI Gateway model route, attempt=$attempt, status=$status"
            Start-Sleep -Seconds 4
        }
    }

    throw "AI Gateway model route failed with HTTP $status. Check the Entra token audience, alias-scoped Models User role, role propagation, and backend readiness."
}

function Configure-GatewayMonitoring($MonitoringEnabled, $GatewayResourceId, $SubscriptionId) {
    if ($MonitoringEnabled -notmatch "^(true|1|yes)$") {
        Write-Host "AI Gateway monitoring is disabled; skipping OpenTelemetry exporter setup."
        return
    }

    $gatewayAppInsightsId = Require-Value "AI_GATEWAY_APP_INSIGHTS_ID" (First-Value @($env:AI_GATEWAY_APP_INSIGHTS_ID, (Get-AzdValue "AI_GATEWAY_APP_INSIGHTS_ID")))
    $logAnalyticsWorkspaceId = Require-Value "AI_GATEWAY_LOG_ANALYTICS_WORKSPACE_ID" (First-Value @($env:AI_GATEWAY_LOG_ANALYTICS_WORKSPACE_ID, (Get-AzdValue "AI_GATEWAY_LOG_ANALYTICS_WORKSPACE_ID")))
    $gatewayPrincipalId = Require-Value "AI_GATEWAY_PRINCIPAL_ID" (First-Value @($env:AI_GATEWAY_PRINCIPAL_ID, (Get-AzdValue "AI_GATEWAY_PRINCIPAL_ID")))

    $providerJson = az provider show --namespace Microsoft.Monitor -o json
    if ($LASTEXITCODE -ne 0) { throw "Could not read Microsoft.Monitor resource provider registration." }
    $providerState = [string]($providerJson | Out-String | ConvertFrom-Json).registrationState
    if ($providerState -ne "Registered") {
        Write-Host "Registering the Microsoft.Monitor resource provider."
        az provider register --namespace Microsoft.Monitor --wait | Out-Null
    }

    $appInsightsUri = "https://management.azure.com${gatewayAppInsightsId}?api-version=$appInsightsApiVersion"
    $appInsightsProperties = $null
    $ingestionEndpoint = ""
    $metricsEndpoint = ""
    $logsEndpoint = ""
    $tracesEndpoint = ""
    $dcrScope = ""
    for ($attempt = 1; $attempt -le 60; $attempt++) {
        $appInsights = Get-AzRestOptional $appInsightsUri
        $appInsightsProperties = $appInsights.properties
        if ($null -ne $appInsightsProperties) {
            $ingestionEndpoint = First-Value @([string]$appInsightsProperties.IngestionEndpoint, [string]$appInsightsProperties.ConnectionString)
            $metricsEndpoint = First-Value @([string]$appInsightsProperties.MetricsIngestionEndpoint, [string]$appInsightsProperties.OTLPMetricsEndpoint)
            $logsEndpoint = First-Value @([string]$appInsightsProperties.LogsIngestionEndpoint, [string]$appInsightsProperties.OTLPLogsEndpoint)
            $tracesEndpoint = First-Value @([string]$appInsightsProperties.TracesIngestionEndpoint, [string]$appInsightsProperties.OTLPTracesEndpoint)
            $dcrScope = First-Value @([string]$appInsightsProperties.DefaultDataCollectionRuleResourceId, [string]$appInsightsProperties.DataCollectionRuleResourceId)
            if (-not [string]::IsNullOrWhiteSpace($ingestionEndpoint) -and
                -not [string]::IsNullOrWhiteSpace($metricsEndpoint) -and
                -not [string]::IsNullOrWhiteSpace($logsEndpoint) -and
                -not [string]::IsNullOrWhiteSpace($tracesEndpoint) -and
                -not [string]::IsNullOrWhiteSpace($dcrScope)) {
                break
            }
        }
        Write-Host "Waiting for Application Insights managed DCR/DCE and OTLP endpoints, attempt=$attempt."
        Start-Sleep -Seconds 10
    }
    if ($null -eq $appInsightsProperties -or
        [string]::IsNullOrWhiteSpace($ingestionEndpoint) -or
        [string]::IsNullOrWhiteSpace($metricsEndpoint) -or
        [string]::IsNullOrWhiteSpace($logsEndpoint) -or
        [string]::IsNullOrWhiteSpace($tracesEndpoint) -or
        [string]::IsNullOrWhiteSpace($dcrScope)) {
        throw "Application Insights did not populate its managed DCR/DCE and OTLP endpoints."
    }
    if ($appInsightsProperties.WorkspaceResourceId -ne $logAnalyticsWorkspaceId) {
        throw "AI Gateway Application Insights is not connected to the expected Log Analytics workspace."
    }

    $identityBytes = [Text.Encoding]::UTF8.GetBytes("$dcrScope|$gatewayPrincipalId|$monitoringMetricsPublisherRoleId")
    $identityHash = [Security.Cryptography.SHA256]::HashData($identityBytes)
    $roleAssignmentName = [guid]::new([byte[]]$identityHash[0..15]).ToString()
    $roleAssignmentId = "$dcrScope/providers/Microsoft.Authorization/roleAssignments/$roleAssignmentName"
    $roleDefinitionId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$monitoringMetricsPublisherRoleId"
    $roleAssignmentBody = @{
        properties = @{
            principalId = $gatewayPrincipalId
            principalType = "ServicePrincipal"
            roleDefinitionId = $roleDefinitionId
        }
    }
    Write-Host "Assigning Monitoring Metrics Publisher at the Application Insights managed DCR scope."
    Invoke-AzRestPutJson "https://management.azure.com${roleAssignmentId}?api-version=$roleAssignmentsApiVersion" $roleAssignmentBody

    $exporterUri = "https://management.azure.com${GatewayResourceId}/workspaces/default/telemetryExporters/applicationInsights?api-version=$aiGatewayApiVersion"
    $exporter = Get-AzRestOptional $exporterUri
    $exporterExists = $null -ne $exporter
    $exporterKind = [string]$exporter.properties.telemetryExporterType
    if ($exporterExists -and $exporterKind -ne "OpenTelemetry") {
        Write-Host "Replacing the legacy Application Insights exporter because exporter kind is immutable."
        az rest --method delete --uri $exporterUri -o none
        $exporterDeleted = $false
        for ($attempt = 1; $attempt -le 30; $attempt++) {
            if (-not (Test-AzRestResource $exporterUri)) {
                $exporterDeleted = $true
                break
            }
            Write-Host "Waiting for the legacy telemetry exporter deletion, attempt=$attempt."
            Start-Sleep -Seconds 2
        }
        if (-not $exporterDeleted) {
            throw "The legacy telemetry exporter was not deleted before recreation."
        }
    }

    $exporterBody = @{
        properties = @{
            telemetryExporterType = "OpenTelemetry"
            payloadCapture = $false
            openTelemetry = @{
                metricsEndpoint = @{ url = $metricsEndpoint }
                logsEndpoint = @{ url = $logsEndpoint }
                tracesEndpoint = @{ url = $tracesEndpoint }
            }
            authentication = @{
                managedIdentity = @{
                    resource = "https://monitor.azure.com"
                }
            }
        }
    }
    Write-Host "Configuring the native OpenTelemetry exporter for AI Gateway."
    Invoke-AzRestPutJson $exporterUri $exporterBody
}

function Prepare-BicepRbac {
    $subscriptionId = Get-SubscriptionId
    $resourceGroup = First-Value @($env:AI_GATEWAY_RESOURCE_GROUP, (Get-AzdValue "AI_GATEWAY_RESOURCE_GROUP"), $env:RESOURCE_GROUP, $env:AZURE_RESOURCE_GROUP, (Get-AzdValue "RESOURCE_GROUP"), (Get-AzdValue "AZURE_RESOURCE_GROUP"))
    $gatewayName = First-Value @($env:AI_GATEWAY_NAME, (Get-AzdValue "AI_GATEWAY_NAME"))
    if ([string]::IsNullOrWhiteSpace($subscriptionId) -or
        [string]::IsNullOrWhiteSpace($resourceGroup) -or
        [string]::IsNullOrWhiteSpace($gatewayName)) {
        return
    }

    $gatewayResourceId = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ApiManagement/aigateways/$gatewayName"
    $legacyGatewayResourceId = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ApiManagement/service/$gatewayName"
    $gatewayUri = "https://management.azure.com${gatewayResourceId}?api-version=$aiGatewayApiVersion"
    if (-not (Test-AzRestResource $gatewayUri)) {
        $legacyGatewayUri = "https://management.azure.com${legacyGatewayResourceId}?api-version=$legacyAiGatewayApiVersion"
        if (Test-AzRestResource $legacyGatewayUri) {
            throw "The environment uses the retired Microsoft.ApiManagement/service AI Gateway resource. Use a fresh azd environment; Bicep will not create a canonical gateway alongside it."
        }
        return
    }

    $gatewayJson = az rest --method get --uri $gatewayUri -o json
    if ($LASTEXITCODE -ne 0) { throw "Could not read the AI Gateway identity." }
    $principalId = [string]($gatewayJson | Out-String | ConvertFrom-Json).identity.principalId
    $provider = Get-AzRestOptional "https://management.azure.com${gatewayResourceId}/workspaces/default/modelProviders/foundry?api-version=$aiGatewayApiVersion"
    $accountId = [string](@($provider.properties.foundry.resourceIds) | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($accountId)) {
        $accountId = Get-AzdValue "FOUNDRY_MODELS_RESOURCE_ID"
    }
    if ([string]::IsNullOrWhiteSpace($principalId) -or [string]::IsNullOrWhiteSpace($accountId)) {
        return
    }

    $expectedAssignmentName = Get-AzdValue "AI_GATEWAY_FOUNDRY_ROLE_ASSIGNMENT_NAME"
    $expectedAssignmentPrincipalId = Get-AzdValue "AI_GATEWAY_FOUNDRY_ROLE_ASSIGNMENT_PRINCIPAL_ID"
    if (-not [string]::IsNullOrWhiteSpace($expectedAssignmentName) -and
        $expectedAssignmentPrincipalId -ne $principalId) {
        $savedAssignmentsJson = az role assignment list `
            --subscription $subscriptionId `
            --scope $accountId `
            -o json
        if ($LASTEXITCODE -ne 0) { throw "Could not list the previous Gateway identity's role assignments." }
        $savedAssignmentId = [string]($savedAssignmentsJson | Out-String | ConvertFrom-Json |
            Where-Object { $_.name -ceq $expectedAssignmentName } | Select-Object -First 1).id
        if (-not [string]::IsNullOrWhiteSpace($savedAssignmentId)) {
            Write-Host "Removing the previous Gateway identity's Foundry User assignment."
            az role assignment delete --subscription $subscriptionId --ids $savedAssignmentId
        }
        $expectedAssignmentName = ""
    }

    $assignmentsJson = az role assignment list `
        --subscription $subscriptionId `
        --assignee-object-id $principalId `
        --scope $accountId `
        --role $foundryUserRoleId `
        -o json
    if ($LASTEXITCODE -ne 0) { throw "Could not list the Gateway identity's Foundry User assignments." }
    $assignments = $assignmentsJson | Out-String | ConvertFrom-Json
    foreach ($assignment in $assignments) {
        if (-not [string]::IsNullOrWhiteSpace($expectedAssignmentName) -and
            $expectedAssignmentPrincipalId -eq $principalId -and
            $assignment.name -eq $expectedAssignmentName) {
            continue
        }
        Write-Host "Removing the legacy script-owned Foundry User assignment so Bicep can adopt it."
        az role assignment delete --subscription $subscriptionId --ids $assignment.id
    }
}

$mode = $args.Count -gt 0 ? $args[0] : ""
if ($mode -eq "--prepare-bicep") {
    & (Join-Path $PSScriptRoot "manage-ai-gateway-lifecycle.ps1") prepare
    Prepare-BicepRbac
    exit 0
}
if (-not [string]::IsNullOrWhiteSpace($mode)) {
    throw "Usage: $PSCommandPath [--prepare-bicep]"
}

Write-Host "Finishing the Bicep-provisioned AI Gateway with the local GitHub MCP credential."

$environmentName = Require-Value "AZURE_ENV_NAME" (First-Value @($env:AZURE_ENV_NAME, (Get-AzdValue "AZURE_ENV_NAME")))
$subscriptionId = Require-Value "AZURE_SUBSCRIPTION_ID" (Get-SubscriptionId)
$resourceGroup = Require-Value "AI_GATEWAY_RESOURCE_GROUP" (First-Value @($env:AI_GATEWAY_RESOURCE_GROUP, (Get-AzdValue "AI_GATEWAY_RESOURCE_GROUP"), $env:RESOURCE_GROUP, $env:AZURE_RESOURCE_GROUP, (Get-AzdValue "RESOURCE_GROUP"), (Get-AzdValue "AZURE_RESOURCE_GROUP")))
$gatewayName = Require-Value "AI_GATEWAY_NAME" (First-Value @($env:AI_GATEWAY_NAME, (Get-AzdValue "AI_GATEWAY_NAME")))
$gatewayModel = Require-Value "AZURE_AI_GATEWAY_MODEL" (First-Value @($env:AZURE_AI_GATEWAY_MODEL, (Get-AzdValue "AZURE_AI_GATEWAY_MODEL")))
$gatewayMiniModel = Require-Value "AZURE_AI_GATEWAY_MINI_MODEL" (First-Value @($env:AZURE_AI_GATEWAY_MINI_MODEL, (Get-AzdValue "AZURE_AI_GATEWAY_MINI_MODEL")))
$githubRepository = First-Value @($env:GITHUB_REPOSITORY, (Get-AzdValue "GITHUB_REPOSITORY"), $defaultRepository)
$projectEndpoint = Require-Value "FOUNDRY_PROJECT_ENDPOINT" (First-Value @($env:FOUNDRY_PROJECT_ENDPOINT, (Get-AzdValue "FOUNDRY_PROJECT_ENDPOINT")))

$gatewayResourceId = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ApiManagement/aigateways/$gatewayName"
$legacyGatewayResourceId = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup/providers/Microsoft.ApiManagement/service/$gatewayName"
$workspaceName = First-Value @($env:AI_GATEWAY_WORKSPACE_NAME, "default")
$workspaceResourceId = "$gatewayResourceId/workspaces/$workspaceName"
$gatewayUri = "https://management.azure.com${gatewayResourceId}?api-version=$aiGatewayApiVersion"

if (-not (Test-AzRestResource $gatewayUri)) {
    $legacyGatewayUri = "https://management.azure.com${legacyGatewayResourceId}?api-version=$legacyAiGatewayApiVersion"
    if (Test-AzRestResource $legacyGatewayUri) {
        throw "The environment uses the retired Microsoft.ApiManagement/service AI Gateway resource. Use a fresh azd environment; this hook will not access hidden projected APIM resources."
    }
    throw "Bicep did not create the expected Microsoft.ApiManagement/aigateways resource: $gatewayName"
}

$gatewayJson = az rest --method get --uri $gatewayUri -o json
if ($LASTEXITCODE -ne 0) { throw "Could not read the Bicep-provisioned AI Gateway." }
$gateway = $gatewayJson | Out-String | ConvertFrom-Json
$gatewayState = [string]$gateway.properties.provisioningState
if ($gatewayState -ne "Succeeded") {
    throw "The Bicep-provisioned AI Gateway is not ready: $gatewayState"
}

$identityType = [string]$gateway.identity.type
if (@("SystemAssigned", "SystemAssigned, UserAssigned") -notcontains $identityType) {
    throw "Bicep did not enable the required AI Gateway system-assigned identity."
}

$gatewayHost = Require-Value "AZURE_AI_GATEWAY_ENDPOINT" (First-Value @([string]$gateway.properties.frontend.defaultHostname, [string]$gateway.properties.gatewayUrl))
if ($gatewayHost.StartsWith("https://", [StringComparison]::OrdinalIgnoreCase)) {
    $gatewayUrl = $gatewayHost
} elseif ($gatewayHost.StartsWith("http://", [StringComparison]::OrdinalIgnoreCase)) {
    $gatewayUrl = "https://" + $gatewayHost.Substring(7)
} else {
    $gatewayUrl = "https://$gatewayHost"
}
if (-not $gatewayUrl.EndsWith("/", [StringComparison]::Ordinal)) {
    $gatewayUrl += "/"
}

$workspaceChildrenUri = "https://management.azure.com${workspaceResourceId}/modelProviders?api-version=$aiGatewayApiVersion"
$workspaceChildrenReady = $false
for ($attempt = 1; $attempt -le 30; $attempt++) {
    if (Test-AzRestResource $workspaceChildrenUri) {
        $workspaceChildrenReady = $true
        break
    }
    Write-Host "Waiting for the Bicep-provisioned default workspace, attempt=$attempt"
    Start-Sleep -Seconds 2
}
if (-not $workspaceChildrenReady) {
    throw "AI Gateway did not expose child APIs for the required $workspaceName workspace."
}

$providerUri = "https://management.azure.com${workspaceResourceId}/modelProviders/foundry?api-version=$aiGatewayApiVersion"
$providerJson = az rest --method get --uri $providerUri -o json
if ($LASTEXITCODE -ne 0) { throw "Could not read the Foundry provider authentication." }
$providerAuth = [string]($providerJson | Out-String | ConvertFrom-Json).properties.authentication.managedIdentity.resource
if ($providerAuth -ne "https://cognitiveservices.azure.com/") {
    throw "Bicep did not configure the Foundry provider for managed identity."
}

$monitoringEnabled = First-Value @($env:ENABLE_MONITORING, (Get-AzdValue "ENABLE_MONITORING"), "true")
Configure-GatewayMonitoring $monitoringEnabled $gatewayResourceId $subscriptionId

Remove-AzdEnvValues @("GITHUB_MCP_TOKEN", "GITHUB_TOKEN")
$githubToken = ""
if ($null -ne (Get-Command gh -ErrorAction SilentlyContinue)) {
    $legacyGitHubToken = $env:GITHUB_TOKEN
    $nativeErrorPreference = $PSNativeCommandUseErrorActionPreference
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
        if ([string]::IsNullOrWhiteSpace($env:GITHUB_MCP_GH_USER)) {
            $githubToken = [string](gh auth token --hostname github.com 2>$null)
        } else {
            $githubToken = [string](gh auth token --hostname github.com --user $env:GITHUB_MCP_GH_USER 2>$null)
        }
        if ($LASTEXITCODE -ne 0) { $githubToken = "" }
    } finally {
        $PSNativeCommandUseErrorActionPreference = $nativeErrorPreference
        if ($null -eq $legacyGitHubToken) {
            Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
        } else {
            $env:GITHUB_TOKEN = $legacyGitHubToken
        }
    }
}
if ([string]::IsNullOrWhiteSpace($githubToken)) {
    throw "GitHub authentication is required for GitHub MCP. Run 'gh auth login --hostname github.com', or provide GH_TOKEN to GitHub CLI in CI."
}
Test-GitHubMcpCredential -Repository $githubRepository -Token $githubToken
Write-Host "Using the active GitHub CLI login for GitHub MCP."
if ($githubToken.StartsWith("Bearer ", [StringComparison]::OrdinalIgnoreCase)) {
    $githubAuthorization = $githubToken
} else {
    $githubAuthorization = "Bearer $githubToken"
}

$toolServerUri = "https://management.azure.com${workspaceResourceId}/toolServers/github?api-version=$aiGatewayApiVersion"
$toolServerBody = @{
    properties = @{
        displayName = "GitHub repository digest"
        toolServerType = "mcp"
        policies = @(
            @{
                type = "contentSafety"
                hateSeverity = "Medium"
                selfHarmSeverity = "Medium"
                sexualSeverity = "Medium"
                violenceSeverity = "Medium"
            }
        )
        endpoints = @(
            @{
                namespace = "github"
                kind = "mcp"
                mode = "failClosed"
                mcp = @{
                    endpoint = @{ url = $githubMcpServer }
                    transport = "streamableHttp"
                }
                authentication = @{
                    headers = @(
                        @{ name = "Authorization"; value = $githubAuthorization }
                        @{ name = "X-MCP-Readonly"; value = "true" }
                        @{ name = "X-MCP-Tools"; value = $githubMcpTools }
                    )
                }
            }
        )
    }
}
Write-Host "Injecting the read-only GitHub MCP credential into the Bicep-provisioned ToolServer."
Invoke-AzRestPutJson $toolServerUri $toolServerBody
$githubToken = $null
$githubAuthorization = $null
$toolServerBody = $null

$projectPrincipalId = Require-Value "FOUNDRY_PROJECT_PRINCIPAL_ID" (First-Value @($env:FOUNDRY_PROJECT_PRINCIPAL_ID, (Get-AzdValue "FOUNDRY_PROJECT_PRINCIPAL_ID")))
az deployment group create --subscription $subscriptionId `
    --resource-group $resourceGroup --name gateway-github-tools-user `
    --template-file (Join-Path $repoRoot "infra/ai-gateway/tools-user-role.bicep") `
    --parameters "gatewayName=$gatewayName" "projectPrincipalId=$projectPrincipalId" `
    -o none

Test-GatewayModelRoute $gatewayUrl $gatewayModel

azd env set AZURE_AI_GATEWAY_ENDPOINT $gatewayUrl
azd env set AZURE_AI_GATEWAY_MODEL $gatewayModel
azd env set AZURE_AI_GATEWAY_MINI_MODEL $gatewayMiniModel
azd env set GITHUB_REPOSITORY $githubRepository
azd env set TOOLBOX_NAME $toolboxName

Write-Host "Connecting Foundry Toolbox using the Bicep-provisioned aigw-github connection."

$nativeErrorPreference = $PSNativeCommandUseErrorActionPreference
try {
    $PSNativeCommandUseErrorActionPreference = $false
    $toolboxJson = azd ai toolbox show $toolboxName `
        --no-prompt `
        --project-endpoint $projectEndpoint `
        -o json 2>$null
    $toolboxExists = $LASTEXITCODE -eq 0
} finally {
    $PSNativeCommandUseErrorActionPreference = $nativeErrorPreference
}
if (-not $toolboxExists) {
    Write-Host "Creating the Foundry Toolbox."
    $toolboxJson = azd ai toolbox create $toolboxName `
        --from-file (Join-Path $repoRoot "toolbox.yaml") `
        --no-prompt `
        --project-endpoint $projectEndpoint `
        -o json
}
$toolboxEndpoint = ($toolboxJson | Out-String | ConvertFrom-Json).endpoint
azd env set TOOLBOX_ENDPOINT $toolboxEndpoint
Remove-AzdEnvValues @(
    "AZURE_AI_GATEWAY_API_KEY",
    "AI_SERVICES_NAME",
    "AI_GATEWAY_INTERNAL_MODEL_DEPLOYMENT",
    "AI_GATEWAY_INTERNAL_MODEL_NAME",
    "AI_GATEWAY_INTERNAL_MODEL_VERSION",
    "AI_GATEWAY_INTERNAL_MINI_MODEL_DEPLOYMENT",
    "AI_GATEWAY_INTERNAL_MINI_MODEL_NAME",
    "AI_GATEWAY_INTERNAL_MINI_MODEL_VERSION",
    "MODEL_DEPLOYMENT_NAME",
    "AZURE_AI_MODEL_DEPLOYMENT_NAME",
    "MODEL_NAME",
    "MODEL_VERSION",
    "LATEST_MODEL_DEPLOYMENT_NAME",
    "LATEST_MODEL_NAME",
    "LATEST_MODEL_VERSION",
    "AI_PROJECT_DEPLOYMENTS",
    "AZURE_AI_GATEWAY_MODEL_ALIAS",
    "AZURE_AI_GATEWAY_MODEL_VERSION",
    "AZURE_AI_GATEWAY_BASE_MODEL",
    "AZURE_AI_GATEWAY_BASE_MINI_MODEL",
    "AZURE_AI_GATEWAY_LATEST_MODEL_ALIAS",
    "AZURE_AI_GATEWAY_LATEST_MODEL",
    "AZURE_AI_GATEWAY_LATEST_MODEL_VERSION",
    "AZURE_AI_GATEWAY_MODEL_ALIASES",
    "AZURE_AI_GATEWAY_MODELS",
    "GITHUB_MCP_TOKEN",
    "GITHUB_TOKEN",
    "FOUNDRY_API_KEY"
)

& (Join-Path $repoRoot "scripts/create-dev-env.ps1") -Force

Write-Host "AI Gateway setup complete. Runtime callers use Microsoft Entra ID; the GitHub credential remains on the gateway."
