#requires -Version 7
<#
trigger_daily.ps1
=================
PCのタスクスケジューラから、GitHub Actionsの日次実行（monitor.yml）を起動する。
GitHubの定時実行が遅れる・起動しないことへの対策。登録・解除は register_task.ps1。

起動のきっかけ（平日06:37・ログオン時・ロック解除時）が何回来ても、次の場合は何もしない。
  - 土日、または JST 06:35 より前
  - 今日の日次サマリーが送信済み（GitHub上の data/notify_state.json）
  - 直近2時間に実行があった（失敗していた場合に、通知を繰り返さないため）
起動した後は、送信記録が今日になるまで待つ（最大15分）。

タスクスケジューラの「失敗時の再起動」はスクリプトの異常終了には働かないため、再試行はここで行う。
起動に成功した後は起動し直さない（取得エラー通知が繰り返し届くのを避ける。次のログオン・ロック解除で再確認する）。

  pwsh -File scripts/trigger_daily.ps1              # 通常
  pwsh -File scripts/trigger_daily.ps1 -CheckOnly   # 判定だけ（起動しない。LINEも届かない）

認証はこのPCの gh のログインを使う。このスクリプトはトークンを扱わない。
#>
param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
$Repo = 'itbizmonky/BaseLine'
$Workflow = 'monitor.yml'
$Root = Split-Path $PSScriptRoot -Parent
$LogPath = Join-Path $Root 'Personal\trigger_daily.log'   # Git管理外

function Write-TriggerLog([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Write-Host $line   # Write-Output だと、呼び出し元の関数の戻り値に混ざる
    # フォルダは作らない。Personal/ がない環境では画面出力だけにする
    if (Test-Path (Split-Path $LogPath -Parent)) {
        $lines = @(if (Test-Path $LogPath) { Get-Content $LogPath -Tail 499 }) + $line
        Set-Content -Path $LogPath -Value $lines
    }
}

function Get-JstNow { [DateTime]::UtcNow.AddHours(9) }

# 送信記録の日付。記録ファイルがまだない場合は空文字。取得できない場合は例外
function Get-SentDay {
    $out = & gh api "repos/$Repo/contents/data/notify_state.json?ref=main" -H 'Accept: application/vnd.github.raw+json' 2>&1
    $text = ($out | Out-String)
    if ($LASTEXITCODE -ne 0) {
        if ($text -match 'HTTP 404') { return '' }
        throw "送信記録を取得できません: $($text.Trim())"
    }
    return [string]($text | ConvertFrom-Json).daily_summary
}

# 直近の実行の状況: 実行中・待機中があるか／直近2時間に起動されたものがあるか
function Get-RunStatus {
    $out = & gh run list --repo $Repo --workflow $Workflow --limit 5 --json 'status,createdAt' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "実行状況を取得できません: $(($out | Out-String).Trim())" }
    $runs = @($out | Out-String | ConvertFrom-Json)
    $since = [DateTime]::UtcNow.AddHours(-2)
    return [pscustomobject]@{
        Running = [bool]($runs | Where-Object { $_.status -ne 'completed' })
        Recent  = [bool]($runs | Where-Object { ([DateTime]$_.createdAt).ToUniversalTime() -gt $since })
    }
}

# ネットワークや GitHub の一時的な失敗に備えて繰り返す
function Invoke-WithRetry([scriptblock]$Action, [int]$Attempts, [int]$WaitSeconds) {
    for ($i = 1; $i -le $Attempts; $i++) {
        try { return & $Action }
        catch {
            Write-TriggerLog "失敗 ($i/$Attempts): $($_.Exception.Message)"
            if ($i -eq $Attempts) { throw }
            Start-Sleep -Seconds $WaitSeconds
        }
    }
}

try {
    $now = Get-JstNow
    if ($now.DayOfWeek -in 'Saturday', 'Sunday') { Write-TriggerLog '土日のため何もしません'; exit 0 }
    if ($now.TimeOfDay -lt [TimeSpan]'06:35') { Write-TriggerLog '06:35より前のため何もしません'; exit 0 }

    $settings = Get-Content (Join-Path $Root 'config\settings.json') -Raw | ConvertFrom-Json
    if ($settings.notification.enabled -eq $false) { Write-TriggerLog '通知がOFFのため何もしません'; exit 0 }

    $day = $now.AddHours(-6).ToString('yyyy-MM-dd')   # 日の区切りは notify_state.py と同じ JST 06:00

    # ログオン直後はネットワークが未接続のことがある（30秒おきに最大10回）
    $sent = Invoke-WithRetry { Get-SentDay } 10 30
    if ($sent -eq $day) { Write-TriggerLog "$day 分は送信済みのため何もしません"; exit 0 }

    $status = Invoke-WithRetry { Get-RunStatus } 3 30
    $running = $status.Running
    # 実行したのに送信記録がない（取得の全滅・送信失敗など）場合に、ロック解除のたびに起動して通知を繰り返さない
    if (-not $running -and $status.Recent) {
        Write-TriggerLog "$day 分は未送信ですが、直近2時間に実行があるため起動しません。GitHub Actionsの実行結果を確認してください"
        exit 0
    }
    if ($CheckOnly) {
        $plan = $running ? '実行中の処理の完了を待ちます' : 'ワークフローを起動します'
        Write-TriggerLog "[確認のみ] $day 分は未送信。通常の実行なら$plan（今回は何もしません）"
        exit 0
    }

    if ($running) {
        Write-TriggerLog "$day 分は未送信。実行中の処理があるため、起動せず完了を待ちます"
    }
    else {
        Invoke-WithRetry {
            $out = & gh workflow run $Workflow --repo $Repo --ref main -f dry_run=false -f source=auto 2>&1
            if ($LASTEXITCODE -ne 0) { throw "起動できません: $(($out | Out-String).Trim())" }
        } 3 600 | Out-Null
        Write-TriggerLog "$day 分のワークフローを起動しました"
    }

    $deadline = (Get-Date).AddMinutes(15)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 30
        try { if ((Get-SentDay) -eq $day) { Write-TriggerLog "$day 分の送信を確認しました"; exit 0 } }
        catch { Write-TriggerLog "確認に失敗（続けます）: $($_.Exception.Message)" }
    }
    Write-TriggerLog "$day 分の送信を15分以内に確認できませんでした。GitHub Actionsの実行結果を確認してください"
    exit 1
}
catch {
    Write-TriggerLog "異常終了: $($_.Exception.Message)"
    exit 1
}
