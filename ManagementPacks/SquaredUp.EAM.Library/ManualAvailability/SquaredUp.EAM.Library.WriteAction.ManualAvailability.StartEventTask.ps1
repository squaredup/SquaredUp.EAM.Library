param(
	$ManagedEntityId, 
	$State, 
	$Description, 
	$DisplayName, 
	$ManagementServer, 
	$SetByUser
)

$scriptName = "SquaredUp.EAM.Library.WriteAction.ManualAvailability.StartEventTask.ps1"
$scriptStart = [DateTime]::UtcNow
$pollTimeoutSeconds = 50   # under the write action's 60 s module timeout

$momapi = New-Object -comObject MOM.ScriptAPI
$momapi.LogScriptEvent($scriptName,8998,0,"`n Script is starting. `n Attempting to trigger health state change to '$State' with description '$Description' for '$DisplayName' on $ManagementServer")

# Import by path: non-default SCOM installs don't update $env:PSModulePath.
$psmPath = $null
$setupKey = Get-Item -Path "HKLM:\Software\Microsoft\Microsoft Operations Manager\3.0\Setup" -ErrorAction SilentlyContinue
if ($setupKey -and $setupKey.GetValue("InstallDirectory")) {
	$psmPath = "$($setupKey.GetValue("InstallDirectory") | Split-Path)\Powershell\OperationsManager\OperationsManager.psm1"
}
if ($psmPath -and (Test-Path $psmPath)) {
	Import-Module $psmPath
} else {
	Import-Module OperationsManager
}

$ms = Get-SCOMClassInstance -Id $ManagementServer

$task = Get-SCOMTask -Id "$MPElement[Name='SquaredUp.EAM.Library.AgentTask.ManualAvailability.MS.Unhealthy']$"

$overrides = @{
	"State"=$State
	"Description"=$Description
	"ManagedEntityId"=$ManagedEntityId
	"TargetDisplayName"=$DisplayName
	"SetByUser"=$SetByUser
}

$momapi.LogScriptEvent($scriptName,8998,0,"Triggering task to set health for '$DisplayName'")
try {
    $taskOut = Start-SCOMTask -Task $task -Instance $ms -Override $overrides -TaskCredentials $null
}
catch {
    $momapi.LogScriptEvent($scriptName,8998,1,"`n Start-SCOMTask failed for '$DisplayName' on $ManagementServer. `n Error: $_")
    throw "Start-SCOMTask failed: $_"
}

if ($taskOut.BatchId -ne $null){

	$results = $null
	$momapi.LogScriptEvent($scriptName,8998,0,"Polling for results...")

	$pollDeadline = $scriptStart.AddSeconds($pollTimeoutSeconds)

	while ($results -eq $null){

		$currentState = Get-SCOMTaskResult -BatchID $taskOut.BatchId

		if ($currentState.TimeFinished -ne $null){
			$results = $currentState
		}
		elseif ([DateTime]::UtcNow -gt $pollDeadline){
			$momapi.LogScriptEvent($scriptName,8998,1,"`n Task to set health for '$DisplayName' not finished after $pollTimeoutSeconds s (batch ID $($taskOut.BatchId)).")
			throw "Task not finished after $pollTimeoutSeconds s (batch ID $($taskOut.BatchId))"
		}
		else{
			Start-Sleep -Milliseconds 300
		}
	}
}
else {
	throw "Start-SCOMTask returned no batch ID"
}

if ($results.status -eq 'Succeeded'){
	Write-Host $results.Status
}
else {
	Throw "Task failed with state '$($results.Status)', error: $($results.ErrorCode) $($results.ErrorMessage)"
}


$momapi.LogScriptEvent($scriptName,8998,0,"`n Script is Complete.")
