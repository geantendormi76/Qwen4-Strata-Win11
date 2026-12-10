param(
  [int]$PromptTokens = 4000,
  [int]$GenTokens = 350,
  [int]$Reps = 2,
  [string]$Label = "run",
  [string]$Effort = "high"
)
$ErrorActionPreference = "Stop"
for ($rep = 1; $rep -le $Reps; $rep++) {
  $rand = -join ((1..6) | ForEach-Object { [char[]]"abcdefghijklmnopqrstuvwxyz0123456789" | Get-Random })
  $sb = [System.Text.StringBuilder]::new()
  [void]$sb.AppendLine("BENCH RUN SEED $rand $(Get-Date -Format o)")
  [void]$sb.AppendLine("下面是一段用于性能测试的代码清单，请统计其中 TODO 的数量并逐条说明原因。")
  $i = 0
  while (($sb.Length / 4) -lt $PromptTokens) {
    $i++
    [void]$sb.AppendLine("fn_$rand`_$i(x: u32, y: u32) -> u32 { let z = (x * $i + y) % 65521; // TODO: tune $rand`_$i 注释：这一行用于填充上下文长度，包含中文与英文混合内容，便于观察 prefill 吞吐。")
  }
  $body = @{
    model = "Local"
    messages = @(
      @{ role = "system"; content = "You are a benchmark bot. Answer briefly." },
      @{ role = "user"; content = $sb.ToString() + "`n`n请只回答：完成后输出一行 'DONE' 加上 TODO 总数。" }
    )
    max_tokens = $GenTokens
    temperature = 0
    stream = $false
    reasoning_effort = $Effort
  } | ConvertTo-Json -Depth 6 -Compress
  try {
    $r = Invoke-RestMethod -Uri "http://127.0.0.1:8080/v1/chat/completions" -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 900
  } catch { Write-Host "[$Label r$rep] FAILED: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
  $t = $r.timings
  $freeGB = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 2)
  $gpu = (& nvidia-smi --query-gpu=memory.free --format=csv,noheader)
  Write-Host ("[{0} r{1}] prefill {2} tok @ {3:N0} tok/s | decode {4} tok @ {5:N1} tok/s | draft {6}/{7} | freeRAM {8} GB | GPU free {9}" -f `
      $Label, $rep, $t.prompt_n, $t.prompt_per_second, $t.predicted_n, $t.predicted_per_second, `
      $t.draft_n_accepted, $t.draft_n, $freeGB, $gpu)
}
