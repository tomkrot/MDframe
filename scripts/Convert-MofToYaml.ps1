<#
.SYNOPSIS
    Converts MOF files to human-readable YAML format.

.PARAMETER MofPath
    Path to the directory containing MOF files.

.PARAMETER OutputPath
    Path to store the YAML output. Default is './output/YAML'.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$MofPath,

    [Parameter()]
    [string]$OutputPath = './output/YAML'
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Converting MOF to YAML" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Input:  $MofPath" -ForegroundColor Gray
Write-Host "Output: $OutputPath" -ForegroundColor Gray
Write-Host ""

function ConvertFrom-MofToObject {
    param([string]$MofContent)

    $resources = [System.Collections.ArrayList]::new()
    $currentResource = $null
    $currentProperties = @{}

    foreach ($line in ($MofContent -split "`n")) {
        $line = $line.Trim()

        # Start of a resource instance
        if ($line -match '^instance of (\S+) as \$(\S+)') {
            if ($currentResource) {
                [void]$resources.Add(@{
                    ResourceType = $currentResource
                    Properties   = $currentProperties
                })
            }
            $currentResource = $Matches[1]
            $currentProperties = @{}
        }
        # Property line
        elseif ($line -match '^(\w+)\s*=\s*(.+);$') {
            $propName = $Matches[1]
            $propValue = $Matches[2].Trim().TrimEnd(';')

            # Clean up quoted strings
            if ($propValue -match '^"(.*)"$') {
                $propValue = $Matches[1]
            }
            # Handle boolean
            elseif ($propValue -eq 'True' -or $propValue -eq 'False') {
                $propValue = [bool]($propValue -eq 'True')
            }
            # Handle arrays
            elseif ($propValue -match '^\{(.+)\}$') {
                $propValue = ($Matches[1] -split ',') | ForEach-Object { $_.Trim().Trim('"') }
            }

            $currentProperties[$propName] = $propValue
        }
        # End of resource
        elseif ($line -eq '};') {
            if ($currentResource) {
                [void]$resources.Add(@{
                    ResourceType = $currentResource
                    Properties   = $currentProperties
                })
                $currentResource = $null
                $currentProperties = @{}
            }
        }
    }

    return $resources
}

function ConvertTo-YamlString {
    param($Object, [int]$Indent = 0)

    $yaml = ""
    $pad = "  " * $Indent

    if ($Object -is [hashtable] -or $Object -is [System.Collections.Specialized.OrderedDictionary]) {
        foreach ($key in $Object.Keys | Sort-Object) {
            $value = $Object[$key]
            if ($value -is [hashtable] -or $value -is [System.Collections.Specialized.OrderedDictionary]) {
                $yaml += "${pad}${key}:`n"
                $yaml += ConvertTo-YamlString -Object $value -Indent ($Indent + 1)
            } elseif ($value -is [array]) {
                $yaml += "${pad}${key}:`n"
                foreach ($item in $value) {
                    if ($item -is [hashtable]) {
                        $yaml += "${pad}- `n"
                        $yaml += ConvertTo-YamlString -Object $item -Indent ($Indent + 1)
                    } else {
                        $yaml += "${pad}- $item`n"
                    }
                }
            } else {
                $displayValue = if ($null -eq $value) { 'null' }
                               elseif ($value -is [bool]) { $value.ToString().ToLower() }
                               elseif ($value -match '[\s:#\[\]{},]') { "`"$value`"" }
                               else { $value }
                $yaml += "${pad}${key}: $displayValue`n"
            }
        }
    }

    return $yaml
}

try {
    if (-not (Test-Path $MofPath)) {
        throw "MOF directory not found: $MofPath"
    }

    if (-not (Test-Path $OutputPath)) {
        New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
    }

    $mofFiles = Get-ChildItem -Path $MofPath -Filter '*.mof' -ErrorAction SilentlyContinue
    if (-not $mofFiles) {
        throw "No MOF files found in: $MofPath"
    }

    foreach ($mofFile in $mofFiles) {
        Write-Host "Processing: $($mofFile.Name)..."
        $mofContent = Get-Content $mofFile.FullName -Raw
        $resources = ConvertFrom-MofToObject -MofContent $mofContent

        # Group resources by type
        $grouped = @{}
        foreach ($resource in $resources) {
            $type = $resource.ResourceType
            if (-not $grouped[$type]) { $grouped[$type] = @() }
            $grouped[$type] += $resource.Properties
        }

        # Build YAML structure
        $yamlData = [ordered]@{
            metadata = [ordered]@{
                generated   = (Get-Date -Format "yyyy-MM-dd HH:mm:ss UTC")
                source      = $mofFile.Name
                resources   = $resources.Count
                types       = $grouped.Keys.Count
            }
            configuration = $grouped
        }

        $yamlContent = "---`n"
        $yamlContent += ConvertTo-YamlString -Object $yamlData

        $yamlFileName = [System.IO.Path]::GetFileNameWithoutExtension($mofFile.Name) + '.yaml'
        $yamlFilePath = Join-Path $OutputPath $yamlFileName
        $yamlContent | Out-File $yamlFilePath -Encoding UTF8

        $size = [math]::Round((Get-Item $yamlFilePath).Length / 1KB, 2)
        Write-Host "YAML created: $yamlFileName ($size KB)" -ForegroundColor Green
    }

    # Generate summary YAML
    $summaryData = [ordered]@{
        export_summary = [ordered]@{
            timestamp      = (Get-Date -Format "yyyy-MM-dd HH:mm:ss UTC")
            mof_files      = $mofFiles.Count
            total_resources = ($resources | Measure-Object).Count
            resource_types  = ($grouped.Keys | Sort-Object) -join ', '
        }
    }
    $summaryYaml = "---`n" + (ConvertTo-YamlString -Object $summaryData)
    $summaryYaml | Out-File (Join-Path $OutputPath '_summary.yaml') -Encoding UTF8

    Write-Host ""
    Write-Host "Conversion complete. $($mofFiles.Count) MOF file(s) converted." -ForegroundColor Green

    # ======================================================================
    #  YAML SCHEMA VALIDATION
    # ======================================================================
    Write-Host ""
    Write-Host "Validating YAML output..." -ForegroundColor Yellow

    # Try to use powershell-yaml module for proper parsing validation
    $hasYamlModule = $false
    try {
        if (-not (Get-Module -ListAvailable -Name powershell-yaml -EA SilentlyContinue)) {
            Write-Host "Installing powershell-yaml for validation..." -ForegroundColor Gray
            Install-Module -Name powershell-yaml -Scope CurrentUser -Force -EA Stop
        }
        Import-Module powershell-yaml -EA Stop
        $hasYamlModule = $true
        Write-Host "Using powershell-yaml module for validation" -ForegroundColor Gray
    } catch {
        Write-Host "powershell-yaml not available, using structural validation" -ForegroundColor DarkYellow
    }

    $yamlFiles = Get-ChildItem -Path $OutputPath -Filter '*.yaml' -EA SilentlyContinue
    $validCount   = 0
    $invalidCount = 0

    foreach ($yf in $yamlFiles) {
        $content = Get-Content $yf.FullName -Raw -EA SilentlyContinue
        if (-not $content) { continue }

        $isValid  = $true
        $errorMsg = $null

        if ($hasYamlModule) {
            # Full parse validation via powershell-yaml
            try {
                $null = ConvertFrom-Yaml -Yaml $content -EA Stop
            } catch {
                $isValid  = $false
                $errorMsg = $_.Exception.Message
            }
        } else {
            # Structural validation fallback
            $lines = $content -split "`n"
            foreach ($line in $lines) {
                # Check for tab characters (invalid in YAML)
                if ($line -match "`t") {
                    $isValid  = $false
                    $errorMsg = "Tab character found (YAML requires spaces)"
                    break
                }
                # Check for unbalanced quotes in value positions
                $stripped = $line.TrimStart()
                if ($stripped -and -not $stripped.StartsWith('#') -and -not $stripped.StartsWith('---')) {
                    $quoteCount = ($stripped.ToCharArray() | Where-Object { $_ -eq '"' }).Count
                    if ($quoteCount % 2 -ne 0) {
                        $isValid  = $false
                        $errorMsg = "Unbalanced quotes detected"
                        break
                    }
                }
            }
        }

        if ($isValid) {
            $validCount++
            Write-Host "  VALID: $($yf.Name)" -ForegroundColor Green
        } else {
            $invalidCount++
            Write-Host "##vso[task.logissue type=warning;]YAML validation failed: $($yf.Name) - $errorMsg"
            Write-Host "  INVALID: $($yf.Name) - $errorMsg" -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host "Validation: $validCount valid, $invalidCount invalid out of $($yamlFiles.Count) file(s)" -ForegroundColor $(if ($invalidCount -eq 0) { 'Green' } else { 'Yellow' })

} catch {
    Write-Host "##vso[task.logissue type=error;]MOF to YAML conversion failed: $($_.Exception.Message)"
    Write-Host "ERROR converting MOF to YAML: $($_.Exception.Message)" -ForegroundColor Red
    throw
}
