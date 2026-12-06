param($sourceId, $managedEntityId, $DiscoveriesJson, $ModuleTimeoutSeconds = 0)

#=================================================================================
# Squared Up Enterprise Application Monitoring
# PowerShell discovery for additional objects and relationships for Enterprise
# Applications
#
# Copyright (c) Squared Up Ltd
#=================================================================================

# Load required SCOM PowerShell functionality
#=================================================================================

# Import using absolute path (non-default path SCOM installs don't update $env:PSModulePath
# to allow an import by name to work reliably).
$setupKey = Get-Item -Path "HKLM:\Software\Microsoft\Microsoft Operations Manager\3.0\Setup" -ErrorAction SilentlyContinue
$installDirectory = $setupKey.GetValue("InstallDirectory") | Split-Path -ErrorAction SilentlyContinue
$psmPath = "$installdirectory\Powershell\OperationsManager\OperationsManager.psm1"
Import-Module $psmPath -ErrorAction SilentlyContinue

# Constants
#=================================================================================
$ScriptName = "SquaredUp.EAM.Discovery.ps1"
$EventID = "8011"
$ErrorEventID = "8012"
$TimeBudgetReserveSeconds = 60
#=================================================================================

# Logging
#=================================================================================
function Write-ErrorLog {
    param (
        $message
    )

	# No pipeline output here: it would become the calling function's return value.
	$SCRIPT:momapi.LogScriptEvent($ScriptName,$ErrorEventID,1,"eaId='$eaId' '$eaDisplayName' `n $message")
}

function Write-InfoLog{
	param(
		$message
	)

	$SCRIPT:momapi.LogScriptEvent($ScriptName, $EventID, 0, "eaId='$eaId' '$eaDisplayName' `n  $message")
}
#=================================================================================

# Start
#=================================================================================
$start = [DateTime]::UtcNow
$whoami = whoami
$SCRIPT:momapi = New-Object -ComObject 'MOM.ScriptAPI'
$SCRIPT:momapi.LogScriptEvent($ScriptName,$EventID,0,"`n Script is starting. `n Running as ($whoami).")
$discoveryData = $SCRIPT:momapi.CreateDiscoveryData(0, $sourceId, $managedEntityId)
$objInstancesByInstanceId = @{}

# Discovery data is a snapshot: anything left out is deleted. If the snapshot can't be
# built completely, return nothing so SCOM keeps the last good one.
$SCRIPT:noSubmitMessage = "Discovery data not submitted; the last successful discovery is kept."
$SCRIPT:sdkLookupFailures = 0
$SCRIPT:hostingWalkObjects = @()

# Hosting-walk caches; relationship types and classes don't change during a run.
$SCRIPT:isHostingRelationshipCache = @{}
$SCRIPT:classCache = @{}

$eaId = $managedEntityId
$eaDisplayName = "unknown"

# Check the OperationsManager module loaded
#=================================================================================
if (-not (Get-Command -Name Get-SCOMClassInstance -ErrorAction SilentlyContinue)) {
	Write-ErrorLog "The OperationsManager PowerShell module could not be loaded from '$psmPath'. $noSubmitMessage"
	return
}

# Parse the discovery definition
#=================================================================================
try {
	$discoveries = $DiscoveriesJson | ConvertFrom-Json -ErrorAction Stop
	if (-not $discoveries) { throw "DiscoveriesJson is empty" }
} catch {
	Write-ErrorLog "DiscoveriesJson could not be parsed, error '$_'. $noSubmitMessage"
	return
}

# Get the EA's name. This is also the SDK connectivity check: the EA must exist.
#=================================================================================
try {
	$EA = Get-SCOMClassInstance -Id $managedEntityId -ErrorAction Stop
	if (-not $EA) { throw "no object returned" }
	$eaDisplayName = $EA.DisplayName
}
catch {
	Write-ErrorLog "Could not read the Enterprise Application from the SCOM SDK, error '$_'. $noSubmitMessage"
	return
}


#=================================================================================

# Functions
#=================================================================================

function Get-CachedClass {
	param($classId)

	if (-not $SCRIPT:classCache.ContainsKey($classId)) {
		$cls = Get-SCOMClass -Id $classId -ErrorAction Stop
		if (-not $cls) { throw "Get-SCOMClass -Id '$classId' returned nothing" }
		$SCRIPT:classCache[$classId] = $cls
	}
	return $SCRIPT:classCache[$classId]
}

#
# Is this relationship type System.Hosting, or derived from it?
#
function Test-IsHostingRelationship {
	param($relationshipId)

	if (-not $SCRIPT:isHostingRelationshipCache.ContainsKey($relationshipId)) {
		$isHosting = $false
		$relCls = Get-SCRelationship -Id $relationshipId -ErrorAction Stop
		if (-not $relCls) { throw "Get-SCRelationship -Id '$relationshipId' returned nothing" }
		while ($relCls) {
			if ($relCls.Name -eq "System.Hosting") { $isHosting = $true; break }
			if (-not $relCls.Base) { break }
			$baseId = $relCls.Base.Id
			$relCls = Get-SCRelationship -Id $baseId -ErrorAction Stop
			if (-not $relCls) { throw "Get-SCRelationship -Id '$baseId' returned nothing" }
		}
		$SCRIPT:isHostingRelationshipCache[$relationshipId] = $isHosting
	}
	return $SCRIPT:isHostingRelationshipCache[$relationshipId]
}

#
# Get an object's hosting parent, or $null if it is unhosted
#
function Get-HostingParent {
	param($obj)

	$relInsts = @(Get-SCRelationshipInstance -TargetInstance $obj -ErrorAction Stop | Where-Object { -not $_.IsDeleted })
	foreach ($relInst in $relInsts) {
		if (Test-IsHostingRelationship $relInst.RelationshipId) {
			$parent = Get-SCOMClassInstance -Id $relInst.SourceObject.Id -ErrorAction Stop
			if (-not $parent) { throw "Hosting parent '$($relInst.SourceObject.Id)' of '$($obj.Id)' could not be read" }
			return $parent
		}
	}
	return $null
}

#
# Read each hosting level's keys from that level's own object. Fallback for hosted objects
# that return null for a host key, e.g. APM's WCFWebServiceComponent (PR #5).
#
function Get-KeyValuesByHostingWalk {
	param($obj)

	$keyValues = @()
	$inst = $obj
	while ($inst) {
		$instCl = Get-CachedClass $inst.LeastDerivedNonAbstractManagementPackClassId
		$cl = $instCl
		while ($cl) {
			foreach ($keyProp in $cl.GetKeyProperties()) {
				$keyValues += [PSCustomObject]@{
					Property = $keyProp
					RawValue = $inst."[$($cl.Name)].$($keyProp.Name)".Value
				}
			}
			$cl = $cl.GetBaseType()
		}
		$parent = Get-HostingParent $inst
		if (-not $parent -and $instCl.Hosted) {
			throw "'$($inst.Id)' is of hosted class '$($instCl.Name)' but no hosting parent was found"
		}
		$inst = $parent
	}
	return $keyValues
}

function Test-IsEmptyKeyValue {
	param($value)

	if ($null -eq $value) { return $true }
	if ($value -is [string]) { return $value.Length -eq 0 }
	if ($value -is [Guid]) { return $value -eq [Guid]::Empty }
	return $false
}

#
# Key properties of an object and its whole hosting chain, which together identify it in SCOM
#
function Get-KeyValues {
	param($obj)

	try {
		$keyProps = @($obj.GetProperties() | Where-Object { $_.Key })
	} catch {
		throw "GetProperties() on '$($obj.Id)' threw '$_'"
	}
	$keyValues = @(foreach ($keyProp in $keyProps) {
		[PSCustomObject]@{ Property = $keyProp; RawValue = $obj[$keyProp].Value }
	})
	# Check raw values: converting a null Guid throws.
	$emptyKeys = @($keyValues | Where-Object { Test-IsEmptyKeyValue $_.RawValue })
	if ($emptyKeys.Count -eq 0) {
		return $keyValues
	}
	$emptyKeyNames = ($emptyKeys | ForEach-Object { $_.Property.Name }) -join ", "
	$SCRIPT:hostingWalkObjects += "'$($obj.Id)' ($($obj.FullName)), empty: $emptyKeyNames"
	try {
		return Get-KeyValuesByHostingWalk $obj
	} catch {
		throw "Hosting walk for '$($obj.Id)' failed, error '$_'"
	}
}

#
# Create a discovery class instance from an already extant SCOM object given its ID
#
function CreateClassInstanceFromId {
	param(
        $discoveryObject,
        $discoveryData
    )

	# Get the object and create a class instance discovery object using its type
	$obj = $null
	try {
		$obj = Get-SCOMClassInstance -Id $discoveryObject.ObjId
	} catch {
		Write-ErrorLog "Get-SCOMClassInstance -Id '$($discoveryObject.ObjId)' threw '$_'"
	}
	if ($obj) {
		if ($obj.LeastDerivedNonAbstractMonitoringClassId -and $obj.LeastDerivedNonAbstractMonitoringClassId -ne [Guid]::Empty) {
			$class = $obj.LeastDerivedNonAbstractMonitoringClassId
		} else {
			Write-ErrorLog "CreateClassInstanceFromId $($discoveryObject.ObjId) - Got object with ID $($discoveryObject.ObjId) but no sensible value in LeastDerivedNonAbstractMonitoringClassId"
			return $null
		}
	} else {
		# A deleted object, or the SDK failing; the SDK is re-checked before submitting.
		$SCRIPT:sdkLookupFailures++
		Write-ErrorLog "CreateClassInstanceFromId $($discoveryObject.ObjId) - Failed to get object with ID $($discoveryObject.ObjId)"
		return $null
	}

	# Create the class instance in the discovery data
	$objDiscoveryInstance = $discoveryData.CreateClassInstance($class)

	# Failures throw: a half-built instance can make SCOM reject the whole submission.
	foreach ($keyValue in (Get-KeyValues $obj)) {
		$keyProp = $keyValue.Property
		$propRawValue = $keyValue.RawValue
		if ($keyProp.SystemType.FullName -eq "System.Guid") {
			# SCOM requires specific string syntax for GUIDs
			$propValue = $propRawValue.ToString("b")
		} elseif ($keyProp.SystemType.FullName -eq "System.Enum") {
			# For enums, we use the ID GUID in SCOM's preferred notation
			$propValue = $propRawValue.Id.ToString("b")
		} else {
			$propValue = [System.Management.Automation.LanguagePrimitives]::ConvertTo($propRawValue, $keyProp.SystemType)
		}
		try {
			$objDiscoveryInstance.AddProperty($keyProp.Id, $propValue)
		} catch {
			throw "AddProperty($($keyProp.Id), $propValue) threw '$_'"
		}
	}

	# Return the result
	return $objDiscoveryInstance
}

#
# Create a discovery class instance from the type ID and property information supplied
#
function CreateClassInstanceFromTypeId {
	param(
        $discoveryObject,
        $discoveryData
    )

	$objDiscoveryInstance = $discoveryData.CreateClassInstance($discoveryObject.TypeId)
	foreach ($discoveryProperty in $discoveryObject.Properties) {
		$objDiscoveryInstance.AddProperty($discoveryProperty.PropertyId, $discoveryProperty.Value)
	}
	return $objDiscoveryInstance
}

#=================================================================================


# Main
#=================================================================================

$SCRIPT:incompleteObjects = 0
try {
	$TimeBudgetSeconds = ($ModuleTimeoutSeconds -as [int]) - $TimeBudgetReserveSeconds
	$existingObjectCount = @($discoveries.ExistingObjects).Count
	$existingObjectsDone = 0
	foreach ($discoveryObject in $discoveries.ExistingObjects) {
		# Stop before the module timeout so the failure is logged; a timeout kill isn't.
		# Existing-object lookups are the only expensive step.
		$elapsedSeconds = ([DateTime]::UtcNow - $start).TotalSeconds
		if ($TimeBudgetSeconds -gt 0 -and $elapsedSeconds -gt $TimeBudgetSeconds) {
			Write-ErrorLog "Time budget of $TimeBudgetSeconds s used after $existingObjectsDone of $existingObjectCount existing objects. $noSubmitMessage"
			return
		}
		$existingObjectsDone++

		# Catch per object so every failure is logged before the run stops.
		try {
			# Create a discovery data instance object from the ID of an existing object
			$objDiscoveryInstance = CreateClassInstanceFromId $discoveryObject $discoveryData

			# Record instance if required for relationship(s)
			if ($objDiscoveryInstance -and $discoveryObject.InstanceId) {
				$objInstancesByInstanceId[$discoveryObject.InstanceId] = $objDiscoveryInstance
			}
		} catch {
			$SCRIPT:incompleteObjects++
			Write-ErrorLog "Existing object '$($discoveryObject.ObjId)' ('$($discoveryObject.InstanceId)') could not be built completely, error '$_'"
		}
	}

	foreach ($discoveryObject in $discoveries.NewObjects) {
		# Create a discovery data instance object from the TypeID and properties for a new object
		$objDiscoveryInstance = CreateClassInstanceFromTypeId $discoveryObject $discoveryData

		# Add it to the discovery data
		$discoveryData.AddInstance($objDiscoveryInstance)

		# Record instance if required for relationship(s)
		if ($objDiscoveryInstance -and $discoveryObject.InstanceId) {
			$objInstancesByInstanceId[$discoveryObject.InstanceId] = $objDiscoveryInstance
		}
	}

	foreach ($discoveryRelationship in $discoveries.Relationships) {
		# Check if both objects exist
		if ($objInstancesByInstanceId.ContainsKey($discoveryRelationship.SourceInstanceId) -and
			$objInstancesByInstanceId.ContainsKey($discoveryRelationship.TargetInstanceId)) {

			try {
				# Create a discovered relationship instance
				$relInstance = $discoveryData.CreateRelationshipInstance($discoveryRelationship.TypeId)
				$relInstance.Source = $objInstancesByInstanceId[$discoveryRelationship.SourceInstanceId]
				$relInstance.Target = $objInstancesByInstanceId[$discoveryRelationship.TargetInstanceId]

				# Add any properties
				foreach ($discoveryProperty in $discoveryRelationship.Properties) {
					$relInstance.AddProperty($discoveryProperty.PropertyId, $discoveryProperty.Value)
				}

				$discoveryData.AddInstance($relInstance)
			} catch {
				Write-ErrorLog "Relationship '$($discoveryRelationship.SourceInstanceId)' -> '$($discoveryRelationship.TargetInstanceId)' skipped, error '$_'"
			}
		} else {
			if (-not $objInstancesByInstanceId.ContainsKey($discoveryRelationship.SourceInstanceId)) {
				Write-ErrorLog "Relationship missing source '$($discoveryRelationship.SourceInstanceId)'"
			}
			if (-not $objInstancesByInstanceId.ContainsKey($discoveryRelationship.TargetInstanceId)) {
				Write-ErrorLog "Relationship missing target '$($discoveryRelationship.TargetInstanceId)'"
			}
		}
	}
} catch {
	Write-ErrorLog "Unhandled exception '$_'. $noSubmitMessage"
	return
}

# Don't submit if an existing object couldn't be built
#=================================================================================
if ($SCRIPT:incompleteObjects -gt 0) {
	Write-ErrorLog "$($SCRIPT:incompleteObjects) existing object(s) could not be built completely. $noSubmitMessage"
	return
}

# A failed lookup means a deleted object only if the SDK is still healthy; otherwise
# the snapshot may be missing live objects.
#=================================================================================
if ($SCRIPT:sdkLookupFailures -gt 0) {
	$sdkHealthy = $false
	try {
		$sdkHealthy = [bool](Get-SCOMClassInstance -Id $managedEntityId -ErrorAction Stop)
	} catch {
		Write-ErrorLog "SDK health re-check threw '$_'"
	}
	if (-not $sdkHealthy) {
		Write-ErrorLog "$($SCRIPT:sdkLookupFailures) SDK lookup(s) failed and the SDK is no longer responding. $noSubmitMessage"
		return
	}
}

# Report objects whose keys came from the hosting walk
#=================================================================================
if ($SCRIPT:hostingWalkObjects.Count -gt 0) {
	Write-InfoLog "Key properties read by hosting walk for $($SCRIPT:hostingWalkObjects.Count) existing object(s): `n $($SCRIPT:hostingWalkObjects -join "`n ")"
}

# End
#=================================================================================
# Log an event for script ending and total execution time.
$end = [DateTime]::UtcNow
Write-InfoLog "Script Completed after $($end - $start)"

# Return discovery data
$discoveryData
#=================================================================================

