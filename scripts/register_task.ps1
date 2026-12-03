#requires -Version 7
<#
register_task.ps1
=================
trigger_daily.ps1 をタスクスケジューラに登録・解除する。登録するのは1件（BaseLine-DailyTrigger）だけ。

  pwsh -File scripts/register_task.ps1 -Preview      # 登録内容の表示（何も変更しない）
  pwsh -File scripts/register_task.ps1               # 登録（同名があれば上書き）
  pwsh -File scripts/register_task.ps1 -Unregister   # 解除

- きっかけ: 平日06:37／ログオン時／ロック解除時。逃した時刻は、次に実行できるときに実行する
- 「ログオン中のみ実行」（パスワードは保存しない）。権限は通常のユーザー
- スリープからの自動復帰はしない（Windowsの電源設定は変えない）
- このフォルダを移動した場合は、登録し直すこと（タスクは絶対パスを参照する）
#>
param([switch]$Preview, [switch]$Unregister)

$ErrorActionPreference = 'Stop'
$TaskName = 'BaseLine-DailyTrigger'

if ($Unregister) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output "解除しました: $TaskName"
    return
}

$root = Split-Path $PSScriptRoot -Parent
$script = Join-Path $PSScriptRoot 'trigger_daily.ps1'
$pwsh = (Get-Command pwsh).Source
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

$action = New-ScheduledTaskAction -Execute $pwsh -WorkingDirectory $root `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -File `"$script`""

$weekly = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday, Tuesday, Wednesday, Thursday, Friday -At '06:37'
$logon = New-ScheduledTaskTrigger -AtLogOn -User $user
$unlockClass = Get-CimClass -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ClassName 'MSFT_TaskSessionStateChangeTrigger'
$unlock = New-CimInstance -CimClass $unlockClass -ClientOnly -Property @{ StateChange = [uint32]8; UserId = $user; Enabled = $true }   # 8 = ロック解除

$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

if ($Preview) {
    Write-Output "タスク名   : $TaskName"
    Write-Output "実行       : $($action.Execute) $($action.Arguments)"
    Write-Output "開始フォルダ: $($action.WorkingDirectory)"
    Write-Output "きっかけ   : 平日06:37／ログオン時／ロック解除時（ユーザー $user）"
    Write-Output "条件       : ログオン中のみ・通常権限・逃した時刻は後で実行・多重起動しない・上限1時間"
    Write-Output '（確認のみ。何も登録していません）'
    return
}

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($weekly, $logon, $unlock) `
    -Principal $principal -Settings $settings -Force `
    -Description 'BaseLine: GitHub Actionsの日次実行をPCから起動する（scripts/trigger_daily.ps1）' | Out-Null
Write-Output "登録しました: $TaskName"
