# Monitor en vivo de ventiladores (sensor real de Acer). Cierra la ventana para salir.
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""; exit
}
$host.UI.RawUI.WindowTitle = "MONITOR VENTILADORES"
$i = Get-CimInstance -Namespace root\wmi -ClassName AcerGamingFunction -ErrorAction SilentlyContinue
if (-not $i) {
  Write-Host "No se encontro el sensor de Acer (root\wmi AcerGamingFunction). Instala o repara PredatorSense." -ForegroundColor Red
  try { Read-Host "`nPresiona Enter para cerrar" | Out-Null } catch {}
  exit 1
}
function Get-S($x) { $o = [uint64](Invoke-CimMethod -InputObject $i -MethodName GetGamingSysInfo -Arguments @{gmInput=[uint32]$x}).gmOutput; [int](($o -shr 8) -band 0xFFFF) }
Write-Host "Normal en 'Max': CPU ~5357 rpm, GPU ~4615 rpm fijos.`n" -ForegroundColor Cyan
while ($true) {
  $c = Get-S 0x0201; $g = Get-S 0x0601; $t = Get-S 0x0101
  $col = if ($c -lt 5000 -or $g -lt 4200) { 'Red' } else { 'Green' }
  Write-Host ("{0}   Vent CPU {1,5} rpm   Vent GPU {2,5} rpm   CPU {3} C" -f (Get-Date -f HH:mm:ss), $c, $g, $t) -ForegroundColor $col
  Start-Sleep -Milliseconds 700
}
