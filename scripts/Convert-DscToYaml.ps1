<#
.SYNOPSIS
    Converts M365DSC export files (.ps1 or .mof) to per-resource-type YAML files.

.DESCRIPTION
    Parses DSC configuration exports into structured YAML, producing one file per
    M365 resource type (e.g., AADConditionalAccessPolicy.yaml, EXOTransportRule.yaml).

    Parser priority:
      1. DSCParser module (ConvertTo-DSCObject) — parses .ps1 DSC scripts directly.
         This is the same parser Microsoft365DSC itself uses internally.
      2. Regex fallback — line-by-line .mof parser for environments without DSCParser.

.PARAMETER DscScriptPath
    Path to one or more .ps1 DSC configuration export files. This is the preferred
    input — DSCParser reads the PowerShell AST directly, handling nested CIM instances,
    multi-line strings, and arrays correctly.

.PARAMETER MofPath
    Path to a directory containing compiled .mof files. Used as fallback when .ps1
    exports are not available. Parsed with a built-in regex engine (less reliable
    for deeply nested Intune resources).

.PARAMETER OutputPath
    Directory for YAML output. Created if it does not exist. Default: './output/YAML'

.PARAMETER SingleFile
    When set, produces a single YAML file per source instead of per-resource-type files.
    Default behavior is per-resource-type (one YAML per DSC resource type).

.EXAMPLE
    # Preferred: Parse .ps1 export directly (pipeline default)
    .\Convert-DscToYaml.ps1 -DscScriptPath "./output/M365Config-Set1.ps1"

.EXAMPLE
    # Fallback: Parse compiled MOF files
    .\Convert-DscToYaml.ps1 -MofPath "./output/MOF"

.EXAMPLE
    # Multiple .ps1 exports (parallel pipeline sets)
    .\Convert-DscToYaml.ps1 -DscScriptPath "./output/M365Config-Set1.ps1","./output/M365Config-Set2.ps1"
#>

[CmdletBinding(DefaultParameterSetName = 'DscScript')]
param(
    [Parameter(ParameterSetName = 'DscScript', Mandatory = $true)]
    [string[]]$DscScriptPath,

    [Parameter(ParameterSetName = 'Mof', Mandatory = $true)]
    [string]$MofPath,

    [Parameter()]
    [string]$OutputPath = './output/YAML',

    [Parameter()]
    [switch]$SingleFile
)

$ErrorActionPreference = 'Stop'

# ======================================================================
#  BANNER
# ======================================================================
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "DSC to YAML Conversion"                   -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Mode:   $($PSCmdlet.ParameterSetName)"    -ForegroundColor Gray
Write-Host "Output: $OutputPath"                       -ForegroundColor Gray
Write-Host ""

# ======================================================================
#  PARSER 1: DSCParser (ConvertTo-DSCObject) — Primary
# ======================================================================
function ConvertFrom-DscScript {
    <#
    .SYNOPSIS
        Parses a .ps1 DSC configuration export using microsoft/DSCParser.
        Returns an array of [ordered] hashtables: @{ ResourceName; Props... }
    #>
    param([string]$Path)

    Write-Host "  Parsing with DSCParser: $(Split-Path $Path -Leaf)" -ForegroundColor Gray

    # ConvertTo-DSCObject returns an array of hashtables.
    # Each hashtable has 'ResourceName' as the first key, followed by all
    # properties defined in the DSC resource block.
    $dscObjects = ConvertTo-DSCObject -Path $Path -IncludeComments $false

    if (-not $dscObjects -or $dscObjects.Count -eq 0) {
        Write-Warning "DSCParser returned 0 resources from: $Path"
        return @()
    }

    $resources = [System.Collections.ArrayList]::new()

    foreach ($obj in $dscObjects) {
        $resourceType = $null
        $properties   = [ordered]@{}

        foreach ($key in $obj.Keys) {
            if ($key -eq 'ResourceName') {
                $resourceType = $obj[$key]
            }
            elseif ($key -in @('ResourceID', 'SourceInfo', 'DependsOn',
                               'ConfigurationName', 'ModuleName', 'ModuleVersion',
                               'PsDscRunAsCredential')) {
                # Skip DSC metadata properties — not useful in YAML audit output
                continue
            }
            else {
                $properties[$key] = Convert-PropertyValue -Value $obj[$key]
            }
        }

        if ($resourceType) {
            [void]$resources.Add(@{
                ResourceType = $resourceType
                Properties   = $properties
            })
        }
    }

    Write-Host "  Parsed $($resources.Count) resource instances" -ForegroundColor Green
    return $resources
}

function Convert-PropertyValue {
    <#
    .SYNOPSIS
        Recursively normalizes DSCParser output values for clean YAML serialization.
        Handles CIM instance hashtables, nested arrays, and type coercion.
    #>
    param($Value)

    if ($null -eq $Value) { return $null }

    # CIM instance returned as hashtable — recurse
    if ($Value -is [hashtable] -or $Value -is [System.Collections.Specialized.OrderedDictionary]) {
        $clean = [ordered]@{}
        foreach ($k in $Value.Keys) {
            if ($k -in @('CIMInstance', 'ResourceName', 'ResourceID', 'SourceInfo',
                         'ModuleName', 'ModuleVersion')) { continue }
            $clean[$k] = Convert-PropertyValue -Value $Value[$k]
        }
        return $clean
    }

    # Array — recurse each element
    if ($Value -is [array]) {
        return @($Value | ForEach-Object { Convert-PropertyValue -Value $_ })
    }

    # Boolean normalization
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) {
        if ($Value -eq '$true')  { return $true }
        if ($Value -eq '$false') { return $false }
    }

    # Return as-is (string, int, etc.)
    return $Value
}

# ======================================================================
#  PARSER 2: Regex MOF parser — Fallback
# ======================================================================
function ConvertFrom-MofFile {
    <#
    .SYNOPSIS
        Line-by-line regex parser for .mof files. Handles single-line properties,
        simple arrays, and booleans. Does NOT handle nested CIM instances or
        multi-line string values — use DSCParser for those.
    #>
    param([string]$MofContent)

    $resources        = [System.Collections.ArrayList]::new()
    $currentResource  = $null
    $currentProps     = [ordered]@{}
    $inArray          = $false
    $arrayName        = $null
    $arrayValues      = @()

    foreach ($line in ($MofContent -split "`n")) {
        $line = $line.Trim()

        # Start of a resource instance
        if ($line -match '^instance of (\S+) as \$(\S+)') {
            if ($currentResource) {
                if ($inArray -and $arrayName) {
                    $currentProps[$arrayName] = $arrayValues
                    $inArray = $false
                }
                [void]$resources.Add(@{
                    ResourceType = $currentResource
                    Properties   = $currentProps
                })
            }
            $currentResource = $Matches[1]
            $currentProps    = [ordered]@{}
            $inArray         = $false
            continue
        }

        # End of resource block
        if ($line -eq '};') {
            if ($currentResource) {
                if ($inArray -and $arrayName) {
                    $currentProps[$arrayName] = $arrayValues
                    $inArray = $false
                }
                [void]$resources.Add(@{
                    ResourceType = $currentResource
                    Properties   = $currentProps
                })
                $currentResource = $null
                $currentProps    = [ordered]@{}
            }
            continue
        }

        # Skip lines outside resource blocks
        if (-not $currentResource) { continue }

        # Skip DSC metadata properties
        if ($line -match '^\s*(ResourceID|SourceInfo|ModuleName|ModuleVersion|ConfigurationName)\s*=') {
            continue
        }

        # Single-line array: Key = { "val1", "val2" };
        if ($line -match '^(\w+)\s*=\s*\{(.+)\}\s*;$') {
            $propName  = $Matches[1]
            $propValue = ($Matches[2] -split ',') | ForEach-Object { $_.Trim().Trim('"').Trim() } | Where-Object { $_ }
            $currentProps[$propName] = @($propValue)
            continue
        }

        # Multi-line array start: Key = {
        if ($line -match '^(\w+)\s*=\s*\{\s*$') {
            $inArray     = $true
            $arrayName   = $Matches[1]
            $arrayValues = @()
            continue
        }

        # Multi-line array end
        if ($inArray -and $line -match '^\}\s*;$') {
            $currentProps[$arrayName] = $arrayValues
            $inArray   = $false
            $arrayName = $null
            continue
        }

        # Multi-line array element
        if ($inArray) {
            $val = $line.TrimEnd(',').Trim().Trim('"')
            if ($val) { $arrayValues += $val }
            continue
        }

        # Standard property: Key = Value;
        if ($line -match '^(\w+)\s*=\s*(.+);\s*$') {
            $propName  = $Matches[1]
            $propValue = $Matches[2].Trim()

            # Quoted string
            if ($propValue -match '^"(.*)"$') {
                $propValue = $Matches[1]
            }
            # Boolean
            elseif ($propValue -eq 'True' -or $propValue -eq 'False') {
                $propValue = ($propValue -eq 'True')
            }
            # Integer
            elseif ($propValue -match '^\d+$') {
                $propValue = [int]$propValue
            }

            $currentProps[$propName] = $propValue
        }
    }

    return $resources
}

# ======================================================================
#  YAML SERIALIZER
# ======================================================================
function ConvertTo-YamlString {
    <#
    .SYNOPSIS
        Converts a nested hashtable/array structure to YAML text.
        Handles ordered dictionaries, arrays of scalars, arrays of objects,
        booleans, nulls, and strings requiring quoting.
    #>
    param($Object, [int]$Indent = 0)

    $yaml = ""
    $pad  = "  " * $Indent

    if ($Object -is [hashtable] -or $Object -is [System.Collections.Specialized.OrderedDictionary]) {
        foreach ($key in $Object.Keys) {
            $value = $Object[$key]

            if ($null -eq $value) {
                $yaml += "${pad}${key}: null`n"
            }
            elseif ($value -is [bool]) {
                $yaml += "${pad}${key}: $($value.ToString().ToLower())`n"
            }
            elseif ($value -is [hashtable] -or $value -is [System.Collections.Specialized.OrderedDictionary]) {
                $yaml += "${pad}${key}:`n"
                $yaml += ConvertTo-YamlString -Object $value -Indent ($Indent + 1)
            }
            elseif ($value -is [array]) {
                $yaml += "${pad}${key}:`n"
                foreach ($item in $value) {
                    if ($item -is [hashtable] -or $item -is [System.Collections.Specialized.OrderedDictionary]) {
                        $yaml += "${pad}- `n"
                        $yaml += ConvertTo-YamlString -Object $item -Indent ($Indent + 1)
                    }
                    else {
                        $displayItem = Format-YamlScalar $item
                        $yaml += "${pad}- $displayItem`n"
                    }
                }
            }
            else {
                $yaml += "${pad}${key}: $(Format-YamlScalar $value)`n"
            }
        }
    }

    return $yaml
}

function Format-YamlScalar {
    param($Value)
    if ($null -eq $Value)  { return 'null' }
    if ($Value -is [bool]) { return $Value.ToString().ToLower() }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) { return $Value }
    $s = "$Value"
    # Quote strings containing YAML-special characters or that look like booleans/numbers
    if ($s -match '[\s:#\[\]{},&*?|>!%@`"''\\]' -or
        $s -match '^\s*$' -or
        $s -in @('true','false','yes','no','null','~') -or
        $s -match '^\d+(\.\d+)?$') {
        $escaped = $s -replace '"', '\"'
        return "`"$escaped`""
    }
    return $s
}

# ======================================================================
#  MAIN LOGIC
# ======================================================================
try {
    # Create output directory
    if (-not (Test-Path $OutputPath)) {
        New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
    }

    $allResources  = [System.Collections.ArrayList]::new()
    $parserUsed    = 'Unknown'
    $sourceFiles   = @()
    $totalParsed   = 0

    # ------------------------------------------------------------------
    #  PATH A: DSCParser on .ps1 files (preferred)
    # ------------------------------------------------------------------
    if ($PSCmdlet.ParameterSetName -eq 'DscScript') {
        # Validate input files exist
        foreach ($path in $DscScriptPath) {
            if (-not (Test-Path $path)) {
                throw "DSC script not found: $path"
            }
        }

        # Check DSCParser module availability
        $hasDscParser = $false
        try {
            if (-not (Get-Module -Name DSCParser -EA SilentlyContinue)) {
                Import-Module DSCParser -EA Stop
            }
            if (Get-Command ConvertTo-DSCObject -EA SilentlyContinue) {
                $hasDscParser = $true
                $dscParserVer = (Get-Module DSCParser).Version.ToString()
                Write-Host "Parser: DSCParser v$dscParserVer (microsoft/DSCParser)" -ForegroundColor Cyan
            }
        }
        catch {
            Write-Warning "DSCParser module not available: $($_.Exception.Message)"
        }

        if (-not $hasDscParser) {
            throw @(
                "DSCParser module is required for .ps1 parsing but was not found."
                "Install it with: Install-Module DSCParser -RequiredVersion 2.0.0.21"
                "Or use -MofPath to parse compiled .mof files instead."
            ) -join "`n"
        }

        $parserUsed = "DSCParser v$dscParserVer"
        foreach ($scriptPath in $DscScriptPath) {
            $sourceFiles += (Split-Path $scriptPath -Leaf)
            $parsed = ConvertFrom-DscScript -Path $scriptPath
            $totalParsed += $parsed.Count
            foreach ($r in $parsed) { [void]$allResources.Add($r) }
        }
    }

    # ------------------------------------------------------------------
    #  PATH B: Regex parser on .mof files (fallback)
    # ------------------------------------------------------------------
    else {
        if (-not (Test-Path $MofPath)) {
            throw "MOF directory not found: $MofPath"
        }

        $mofFiles = Get-ChildItem -Path $MofPath -Filter '*.mof' -EA SilentlyContinue
        if (-not $mofFiles) {
            throw "No .mof files found in: $MofPath"
        }

        $parserUsed = 'Regex (MOF fallback)'
        Write-Host "Parser: Regex MOF fallback (DSCParser not used)" -ForegroundColor Yellow
        Write-Host "  Tip: Pass -DscScriptPath with .ps1 exports for more reliable parsing" -ForegroundColor DarkYellow

        foreach ($mofFile in $mofFiles) {
            $sourceFiles += $mofFile.Name
            Write-Host "  Parsing: $($mofFile.Name)..." -ForegroundColor Gray
            $content = Get-Content $mofFile.FullName -Raw
            $parsed  = ConvertFrom-MofFile -MofContent $content
            $totalParsed += $parsed.Count
            foreach ($r in $parsed) { [void]$allResources.Add($r) }
            Write-Host "  Parsed $($parsed.Count) resource instances" -ForegroundColor Green
        }
    }

    if ($allResources.Count -eq 0) {
        Write-Warning "No DSC resources found in input files. YAML output will be empty."
    }

    # ------------------------------------------------------------------
    #  GROUP BY RESOURCE TYPE
    # ------------------------------------------------------------------
    $grouped = [ordered]@{}
    foreach ($resource in $allResources) {
        $type = $resource.ResourceType
        if (-not $grouped.Contains($type)) {
            $grouped[$type] = [System.Collections.ArrayList]::new()
        }
        [void]$grouped[$type].Add($resource.Properties)
    }

    $sortedTypes = $grouped.Keys | Sort-Object

    # ------------------------------------------------------------------
    #  WRITE YAML FILES
    # ------------------------------------------------------------------
    $yamlFilesWritten = 0
    $totalBytes       = 0

    if ($SingleFile) {
        # Single combined file per source (legacy behavior)
        $yamlData = [ordered]@{
            metadata = [ordered]@{
                generated      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
                parser         = $parserUsed
                sources        = $sourceFiles -join ', '
                resource_count = $allResources.Count
                resource_types = $sortedTypes.Count
            }
        }
        foreach ($type in $sortedTypes) {
            $yamlData[$type] = $grouped[$type]
        }

        $yamlContent = "---`n"
        $yamlContent += ConvertTo-YamlString -Object $yamlData

        $outFile = Join-Path $OutputPath 'M365Config.yaml'
        [System.IO.File]::WriteAllText($outFile, $yamlContent, [System.Text.UTF8Encoding]::new($false))
        $yamlFilesWritten++
        $totalBytes += (Get-Item $outFile).Length
        $size = [math]::Round((Get-Item $outFile).Length / 1KB, 2)
        Write-Host "  Created: M365Config.yaml ($size KB)" -ForegroundColor Green
    }
    else {
        # Per-resource-type files (default — GitOps friendly)
        foreach ($type in $sortedTypes) {
            $instances = $grouped[$type]

            $yamlData = [ordered]@{
                resource_type  = $type
                instance_count = $instances.Count
                generated      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
                parser         = $parserUsed
                instances      = @($instances)
            }

            $yamlContent = "---`n"
            $yamlContent += ConvertTo-YamlString -Object $yamlData

            $yamlFileName = "$type.yaml"
            $yamlFilePath = Join-Path $OutputPath $yamlFileName
            [System.IO.File]::WriteAllText($yamlFilePath, $yamlContent, [System.Text.UTF8Encoding]::new($false))
            $yamlFilesWritten++
            $fileSize = (Get-Item $yamlFilePath).Length
            $totalBytes += $fileSize

            $size = [math]::Round($fileSize / 1KB, 2)
            $instanceLabel = if ($instances.Count -eq 1) { '1 instance' } else { "$($instances.Count) instances" }
            Write-Host "  $yamlFileName ($instanceLabel, $size KB)" -ForegroundColor Green
        }
    }

    # ------------------------------------------------------------------
    #  SUMMARY FILE
    # ------------------------------------------------------------------
    $summaryData = [ordered]@{
        export_summary = [ordered]@{
            generated          = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
            parser             = $parserUsed
            source_files       = $sourceFiles
            total_resources    = $allResources.Count
            resource_types     = $sortedTypes.Count
            yaml_files_written = $yamlFilesWritten
            total_yaml_size_kb = [math]::Round($totalBytes / 1KB, 2)
            output_mode        = if ($SingleFile) { 'single-file' } else { 'per-resource-type' }
        }
        resource_type_summary = [ordered]@{}
    }
    foreach ($type in $sortedTypes) {
        $summaryData.resource_type_summary[$type] = $grouped[$type].Count
    }

    $summaryYaml = "---`n" + (ConvertTo-YamlString -Object $summaryData)
    $summaryPath = Join-Path $OutputPath '_summary.yaml'
    [System.IO.File]::WriteAllText($summaryPath, $summaryYaml, [System.Text.UTF8Encoding]::new($false))

    Write-Host ""
    Write-Host "Conversion complete." -ForegroundColor Green
    Write-Host "  Parser:         $parserUsed"
    Write-Host "  Resources:      $($allResources.Count) across $($sortedTypes.Count) types"
    Write-Host "  YAML files:     $yamlFilesWritten + _summary.yaml"
    Write-Host "  Total size:     $([math]::Round($totalBytes / 1KB, 2)) KB"

    # ------------------------------------------------------------------
    #  YAML VALIDATION
    # ------------------------------------------------------------------
    Write-Host ""
    Write-Host "Validating YAML output..." -ForegroundColor Yellow

    $hasYamlModule = $false
    try {
        if (-not (Get-Module -ListAvailable -Name powershell-yaml -EA SilentlyContinue)) {
            Install-Module -Name powershell-yaml -Scope CurrentUser -Force -EA Stop
        }
        Import-Module powershell-yaml -EA Stop
        $hasYamlModule = $true
    }
    catch {
        Write-Host "  powershell-yaml not available, using structural validation" -ForegroundColor DarkYellow
    }

    $yamlFiles    = Get-ChildItem -Path $OutputPath -Filter '*.yaml' -EA SilentlyContinue
    $validCount   = 0
    $invalidCount = 0

    foreach ($yf in $yamlFiles) {
        $content = Get-Content $yf.FullName -Raw -EA SilentlyContinue
        if (-not $content) { continue }

        $isValid  = $true
        $errorMsg = $null

        if ($hasYamlModule) {
            try {
                $null = ConvertFrom-Yaml -Yaml $content -EA Stop
            }
            catch {
                $isValid  = $false
                $errorMsg = $_.Exception.Message
            }
        }
        else {
            # Structural checks
            foreach ($line in ($content -split "`n")) {
                if ($line -match "`t") {
                    $isValid  = $false
                    $errorMsg = "Tab character found (YAML requires spaces)"
                    break
                }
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
        }
        else {
            $invalidCount++
            Write-Host "##vso[task.logissue type=warning;]YAML validation failed: $($yf.Name) - $errorMsg"
            Write-Host "  INVALID: $($yf.Name) - $errorMsg" -ForegroundColor Red
        }
    }

    Write-Host "Validation: $validCount valid, $invalidCount invalid of $($yamlFiles.Count) file(s)" -ForegroundColor $(if ($invalidCount -eq 0) { 'Green' } else { 'Yellow' })

}
catch {
    Write-Host "##vso[task.logissue type=error;]DSC to YAML conversion failed: $($_.Exception.Message)"
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    throw
}
