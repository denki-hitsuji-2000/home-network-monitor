param(
    [Parameter(Mandatory = $true)]
    [string]$LanScanPath,
    [Parameter(Mandatory = $true)]
    [string]$NmapJsonPath,
    [string]$ConfigPath = "$PSScriptRoot\..\config\settings.json"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# --------------------------------------------------
# LanScan CSVの列名対応
#
# 実際のCSV列名が異なる場合は、
# 右側の文字列だけを変更する
# --------------------------------------------------
$lanColumns = @{
    Timestamp = "Timestamp"
    IpAddress = "IP"
    HostName  = "HostName"
    MacAddress = "MAC"
    Vendor    = "Vendor"
}

# --------------------------------------------------
# オブジェクトのプロパティ値を安全に取得する
#
# プロパティが存在しない場合、または空文字列の場合は
# $nullを返す
# --------------------------------------------------
function Get-ObjectPropertyValueOrNull {
    param(
        [AllowNull()]
        [object]$InputObject,
        [Parameter(Mandatory = $true)]
        [string]$PropertyName
    )

    if ($null -eq $InputObject) {
        return $null
    }

    $property = $InputObject.PSObject.Properties[$PropertyName]

    if ($null -eq $property) {
        return $null
    }

    $value = $property.Value

    if ($null -eq $value) {
        return $null
    }

    if ($value -is [string]) {
        if ([string]::IsNullOrWhiteSpace($value)) {
            return $null
        }

        return $value.Trim()
    }

    return $value
}

# --------------------------------------------------
# 複数の値から最初の有効値を返す
# --------------------------------------------------
function Get-FirstNonEmptyValue {
    param(
        [object[]]$Values
    )

    foreach ($value in $Values) {
        if ($null -eq $value) {
            continue
        }

        $text = [string]$value

        if (-not [string]::IsNullOrWhiteSpace($text)) {
            return $text.Trim()
        }
    }

    return $null
}

# --------------------------------------------------
# IPアドレスを正規化する
#
# 例：
# 入力されたIP文字列をIPAddressとして解析し、
# 標準形式の文字列へ変換する
# --------------------------------------------------
function ConvertTo-NormalizedIpAddress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    try {
        $ipAddress = [System.Net.IPAddress]::Parse($Value.Trim())
        return $ipAddress.ToString()
    }
    catch {
        throw "IPアドレスの形式が不正です: $Value"
    }
}

# --------------------------------------------------
# IPアドレスを並べ替えるためのキーを生成する
# --------------------------------------------------
function Get-IpSortKey {
    param(
        [Parameter(Mandatory = $true)]
        [string]$IpAddress
    )

    try {
        $bytes = [System.Net.IPAddress]::Parse($IpAddress).GetAddressBytes()
        $parts = foreach ($byte in $bytes) {
            $byte.ToString("D3")
        }

        return $parts -join "."
    }
    catch {
        return $IpAddress
    }
}

try {
    # --------------------------------------------------
    # 入力ファイル確認
    # --------------------------------------------------
    if (-not (Test-Path -LiteralPath $LanScanPath -PathType Leaf)) {
        throw "LanScanのCSVファイルが存在しません: $LanScanPath"
    }

    if (-not (Test-Path -LiteralPath $NmapJsonPath -PathType Leaf)) {
        throw "NmapのJSONファイルが存在しません: $NmapJsonPath"
    }

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "設定ファイルが存在しません: $ConfigPath"
    }

    $resolvedLanScanPath = (Resolve-Path -LiteralPath $LanScanPath).Path
    $resolvedNmapJsonPath = (Resolve-Path -LiteralPath $NmapJsonPath).Path
    $resolvedConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
    
    # --------------------------------------------------
    # settings.json読込
    # --------------------------------------------------
    $config = Get-Content -LiteralPath $resolvedConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    
    # ルートディレクトリの設定
    $rootDir = $config.Paths.RootDirectory

    if ($config.Paths.PSObject.Properties.Name -notcontains "Merge") {
        throw "settings.jsonのPathsセクションにMergeセクションがありません。"
    }

    if ($config.Paths.Merge.PSObject.Properties.Name -notcontains "OutputDirectory") {
        throw "settings.jsonのPaths.MergeセクションにOutputDirectoryがありません。"
    }

    $outputDirectory = Join-Path -Path $rootDir -ChildPath ([string]$config.Paths.Merge.OutputDirectory)

    if ([string]::IsNullOrWhiteSpace($outputDirectory)) {
        throw "Merge.OutputDirectoryが空です。"
    }

    # --------------------------------------------------
    # 出力フォルダ作成
    # --------------------------------------------------
    if (-not (Test-Path -LiteralPath $outputDirectory -PathType Container)) {
        New-Item -Path $outputDirectory -ItemType Directory -Force | Out-Null
    }

    $resolvedOutputDirectory = (Resolve-Path -LiteralPath $outputDirectory).Path

    # --------------------------------------------------
    # LanScan CSV読込
    # --------------------------------------------------
    $lanScanRows = @(Import-Csv -LiteralPath $resolvedLanScanPath -Encoding UTF8)

    if ($lanScanRows.Count -eq 0) {
        throw "LanScanのCSVにデータがありません。"
    }

    # --------------------------------------------------
    # CSV列名確認
    # --------------------------------------------------
    $csvHeaders = @($lanScanRows[0].PSObject.Properties.Name)

    if ($csvHeaders -notcontains $lanColumns.IpAddress) {
        throw "LanScan CSVにIPアドレス列がありません。期待する列名: ", $lanColumns.IpAddress
    }

    $optionalColumns = @(
        $lanColumns.Timestamp,
        $lanColumns.HostName,
        $lanColumns.MacAddress,
        $lanColumns.Vendor
    )

    foreach ($columnName in $optionalColumns) {
        if ($csvHeaders -notcontains $columnName) {
            Write-Warning "LanScan CSVに列がありません: $columnName。この項目はnullとして処理します。"
        }
    }

    # --------------------------------------------------
    # Nmap JSON読込
    #
    # @()で囲み、ホストが1台の場合も配列として扱う
    # --------------------------------------------------
    $nmapData = Get-Content -LiteralPath $resolvedNmapJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json

    # JSON最上位が配列でも単一オブジェクトでも、
    # ホスト単位の配列へ展開する
    $nmapRows = @(
        foreach ($nmapItem in $nmapData) {
            $nmapItem
        }
    )

    if ($nmapRows.Count -eq 0) {
        throw "Nmap JSONにホストデータがありません。"
    }

    Write-Host "Nmap host count: $($nmapRows.Count)"

    # --------------------------------------------------
    # IPアドレスをキーにした機器マップ作成
    #
    # LanScanまたはNmapの片方だけに存在する機器も
    # 保存する
    # --------------------------------------------------
    $deviceMap = @{}

    # --------------------------------------------------
    # LanScan結果を登録
    # --------------------------------------------------
    $csvLineNumber = 1

    foreach ($lanScanRow in $lanScanRows) {
        $csvLineNumber++

        $ipText = Get-ObjectPropertyValueOrNull -InputObject $lanScanRow -PropertyName $lanColumns.IpAddress

        if ($null -eq $ipText) {
            throw "#LanScan CSVのIPアドレスが空です。行番号: $csvLineNumber"
        }

        $ipAddress = ConvertTo-NormalizedIpAddress -Value ([string]$ipText)

        if (-not $deviceMap.ContainsKey($ipAddress)) {
            $deviceMap[$ipAddress] = [PSCustomObject]@{
                IpAddress = $ipAddress
                LanScan   = $null
                Nmap      = $null
            }
        }

        $entry = $deviceMap[$ipAddress]

        if ($null -ne $entry.LanScan) {
            throw "LanScan CSVに同じIPアドレスが複数存在します: $ipAddress"
        }

        $entry.LanScan = $lanScanRow
    }

    # --------------------------------------------------
    # Nmap結果を登録
    # --------------------------------------------------
    $nmapRowNumber = 0

    foreach ($nmapRow in $nmapRows) {
        $nmapRowNumber++

        $ipText = Get-ObjectPropertyValueOrNull -InputObject $nmapRow -PropertyName "IpAddress"

        if ($null -eq $ipText) {
            throw "Nmap JSONホストデータにIpAddressがありません。ホスト番号: $nmapRowNumber"
        }

        $ipAddress = ConvertTo-NormalizedIpAddress -Value ([string]$ipText)

        if (-not $deviceMap.ContainsKey($ipAddress)) {
            $deviceMap[$ipAddress] = [PSCustomObject]@{
                IpAddress = $ipAddress
                LanScan   = $null
                Nmap      = $null
            }
        }

        $entry = $deviceMap[$ipAddress]

        if ($null -ne $entry.Nmap) {
            throw "Nmap JSONに同じIPアドレスが複数存在します: $ipAddress"
        }

        $entry.Nmap = $nmapRow
    }

    # --------------------------------------------------
    # IPアドレス順に並べ替える
    # --------------------------------------------------
    $mapEntries = @(
        foreach ($key in $deviceMap.Keys) {
            $deviceMap[$key]
        }
    )

    $mapEntries = @(
        $mapEntries |
        Sort-Object {
            Get-IpSortKey -IpAddress $_.IpAddress
        }
    )

    # --------------------------------------------------
    # 統合データ作成
    # --------------------------------------------------
    $deviceResults = [System.Collections.Generic.List[object]]::new()
    $bothCount = 0
    $lanScanOnlyCount = 0
    $nmapOnlyCount = 0

    foreach ($entry in $mapEntries) {
        $lanScan = $entry.LanScan
        $nmap = $entry.Nmap

        $foundByLanScan = $null -ne $lanScan
        $foundByNmap = $null -ne $nmap

        # ----------------------------------------------
        # 検出元別の件数
        # ----------------------------------------------
        if ($foundByLanScan -and $foundByNmap) {
            $bothCount++
        }
        elseif ($foundByLanScan) {
            $lanScanOnlyCount++
        }
        elseif ($foundByNmap) {
            $nmapOnlyCount++
        }

        # ----------------------------------------------
        # LanScan側の情報
        # ----------------------------------------------
        $lanScanTimestamp = Get-ObjectPropertyValueOrNull -InputObject $lanScan -PropertyName $lanColumns.Timestamp
        $lanScanHostName = Get-ObjectPropertyValueOrNull -InputObject $lanScan -PropertyName $lanColumns.HostName
        $lanScanMacAddress = Get-ObjectPropertyValueOrNull -InputObject $lanScan -PropertyName $lanColumns.MacAddress
        $lanScanVendor = Get-ObjectPropertyValueOrNull -InputObject $lanScan -PropertyName $lanColumns.Vendor
        
        # ----------------------------------------------
        # Nmap側の情報
        # ----------------------------------------------
        $nmapStatus = Get-ObjectPropertyValueOrNull -InputObject $nmap -PropertyName "Status"
        $nmapScanTime = Get-ObjectPropertyValueOrNull -InputObject $nmap -PropertyName "ScanTime"
        $nmapHostName = Get-ObjectPropertyValueOrNull -InputObject $nmap -PropertyName "HostName"
        $nmapMacAddress = Get-ObjectPropertyValueOrNull -InputObject $nmap -PropertyName "MacAddress"
        $nmapVendor = Get-ObjectPropertyValueOrNull -InputObject $nmap -PropertyName "Vendor"

        # ----------------------------------------------
        # ポート情報
        # ----------------------------------------------
        $ports = @()

        if ($null -ne $nmap) {
            $portsProperty = $nmap.PSObject.Properties["Ports"]

            if ($null -ne $portsProperty -and $null -ne $portsProperty.Value) {
                $ports = @($portsProperty.Value)
            }
        }

        # ----------------------------------------------
        # 優先値決定
        #
        # LanScanに値があればLanScanを優先し、
        # なければNmapの値を使用する
        # ----------------------------------------------
        $preferredHostName = Get-FirstNonEmptyValue -Values @($lanScanHostName, $nmapHostName)
        $preferredMacAddress = Get-FirstNonEmptyValue -Values @($lanScanMacAddress, $nmapMacAddress)
        $preferredVendor = Get-FirstNonEmptyValue -Values @($lanScanVendor, $nmapVendor)

        # ----------------------------------------------
        # 統合機器オブジェクト
        # ----------------------------------------------
        $deviceObject = [PSCustomObject]@{
            IpAddress = $entry.IpAddress

            FoundByLanScan = $foundByLanScan
            FoundByNmap    = $foundByNmap

            HostName   = $preferredHostName
            MacAddress = $preferredMacAddress
            Vendor     = $preferredVendor

            LanScanTimestamp  = $lanScanTimestamp
            LanScanHostName   = $lanScanHostName
            LanScanMacAddress = $lanScanMacAddress
            LanScanVendor     = $lanScanVendor

            NmapStatus     = $nmapStatus
            NmapScanTime   = $nmapScanTime
            NmapHostName   = $nmapHostName
            NmapMacAddress = $nmapMacAddress
            NmapVendor     = $nmapVendor

            Ports = $ports
        }

        $deviceResults.Add($deviceObject)
    }

    # --------------------------------------------------
    # 統合JSON全体のオブジェクト
    # --------------------------------------------------
    $mergeDocument = [PSCustomObject][ordered]@{
        SchemaVersion = 1
        GeneratedAt = [System.DateTimeOffset]::Now.ToString("o")
        Sources = [PSCustomObject][ordered]@{
            LanScan = $resolvedLanScanPath
            Nmap = $resolvedNmapJsonPath
        }

        Statistics = [PSCustomObject]@{
            TotalDevices = $deviceResults.Count
            FoundByBoth = $bothCount
            LanScanOnly = $lanScanOnlyCount
            NmapOnly = $nmapOnlyCount
        }

        Devices = $deviceResults.ToArray()
    }

    # --------------------------------------------------
    # JSONファイル名生成
    # --------------------------------------------------
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $outputPath = Join-Path $resolvedOutputDirectory "devices_$timestamp.json"

    # --------------------------------------------------
    # JSON変換
    # --------------------------------------------------
    $json = ConvertTo-Json -InputObject $mergeDocument -Depth 10

    # --------------------------------------------------
    # UTF-8 BOMなしで保存
    # --------------------------------------------------
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($outputPath, $json + [System.Environment]::NewLine, $utf8NoBom)

    # --------------------------------------------------
    # 完了表示
    # --------------------------------------------------
    Write-Host ""
    Write-Host "LanScan and Nmap merge completed."
    Write-Host "LanScan     : $resolvedLanScanPath"
    Write-Host "Nmap        : $resolvedNmapJsonPath"
    Write-Host "Output      : $outputPath"
    Write-Host "Total       : $($deviceResults.Count)"
    Write-Host "Both        : $bothCount"
    Write-Host "LanScan only:$lanScanOnlyCount"
    Write-Host "Nmap only   : $nmapOnlyCount"

    # 後の統括スクリプトから利用するため、
    # 出力ファイルのパスを返す
    Write-Output $outputPath
}
catch {
    Write-Error $_
    exit 1
}