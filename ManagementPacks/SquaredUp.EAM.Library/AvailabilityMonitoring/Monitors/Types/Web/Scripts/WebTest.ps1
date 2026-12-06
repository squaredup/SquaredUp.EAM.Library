$testResult = Invoke-WebRequest -Uri $config.url -UseBasicParsing -UseDefaultCredentials

# test response
# Any 2xx passes. Invoke-WebRequest follows redirects and throws on 4xx/5xx.
$statusCodePassed = $testResult.StatusCode -ge 200 -and $testResult.StatusCode -lt 300
$matchPassed = $config.match.length -eq 0 -or $testResult.RawContent -match $config.match
$notMatchPassed = $config.notmatch.length -eq 0 -or $testResult.RawContent -notmatch $config.notmatch
$passed = $statusCodePassed -and $matchPassed -and $notMatchPassed

# return result
$result = New-Object -TypeName PSobject -Property (@{'Success'=$passed;'Description'=''})

if (-not $statusCodePassed) {
	$result.description = "HTTP status code $($testResult.StatusCode) returned."
}
else {
	if (-not $matchPassed) {
		$result.description += "Content did not match expression $($config.match)"
	}

	if (-not $notMatchPassed) {
		$result.description += "Content matched expression $($config.notmatch)"
	}

	if (-not ($matchPassed -and $notMatchPassed)) {
		# Truncated: this ends up in state-change and alert context in the OpsDB.
		$maxContentLength = 4096
		$responseContent = $testResult.RawContent
		if ($responseContent.Length -gt $maxContentLength) {
			$responseContent = $responseContent.Substring(0, $maxContentLength) + "`n... [truncated, $($responseContent.Length) characters in total]"
		}
		$result | Add-Member -MemberType NoteProperty -Name "ResponseContent" -Value $responseContent
	}
}

return $result
