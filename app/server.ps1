param(
    [int]$Port = 8765,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
$script:V2S_VERSION = '1.1'
$AppDir = $PSScriptRoot
$Base = Split-Path -Parent $AppDir
$Work = Join-Path $Base 'work'
$FramesDir = Join-Path $Work 'frames'
$MediaDir = Join-Path $Work 'media'
$OutDir = Join-Path $Base 'output'
$TempDir = Join-Path $Base 'temp'
$PythonExe = Join-Path $Base 'runtime\python\python.exe'
$TranscribeScript = Join-Path $AppDir 'transcribe.py'
$ModelsRoot = Join-Path $Base 'models'

foreach ($d in @($Work, $FramesDir, $OutDir, $MediaDir, $TempDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

$script:FFMPEG = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
$script:FFPROBE = (Get-Command ffprobe -ErrorAction SilentlyContinue).Source
$script:Python = if (Test-Path -LiteralPath $PythonExe) { $PythonExe } else { $null }
$script:ModelPath = $null
if (Test-Path -LiteralPath $ModelsRoot) {
    foreach ($c in (Get-ChildItem -LiteralPath $ModelsRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        if (Test-Path -LiteralPath (Join-Path $c.FullName 'model.bin')) { $script:ModelPath = $c.FullName; break }
    }
}

$Inv = [Globalization.CultureInfo]::InvariantCulture

function Invoke-Exe {
    param([string]$Exe, [string[]]$Arguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2>&1
        return @($out | ForEach-Object { [string]$_ })
    }
    finally { $ErrorActionPreference = $old }
}

if (-not $script:FFMPEG) {
    Write-Host ''
    Write-Host '  [!] 没找到 ffmpeg，程序无法工作。' -ForegroundColor Red
    Write-Host '      去 https://www.gyan.dev/ffmpeg/builds/ 下载 essentials 版，' -ForegroundColor Yellow
    Write-Host '      解压后把 bin 目录加进系统 PATH，再双击启动。' -ForegroundColor Yellow
    Write-Host ''
    Read-Host '按回车退出'
    exit 1
}

function Send-Bytes($res, [byte[]]$bytes, [string]$ctype, [int]$code = 200) {
    $res.StatusCode = $code
    $res.ContentType = $ctype
    $res.Headers['Cache-Control'] = 'no-store'
    $res.ContentLength64 = $bytes.Length
    if ($bytes.Length -gt 0) { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
}

function Send-Json($res, $obj, [int]$code = 200) {
    $json = $obj | ConvertTo-Json -Depth 12 -Compress
    if ([string]::IsNullOrWhiteSpace($json)) { $json = '{}' }
    Send-Bytes $res ([Text.Encoding]::UTF8.GetBytes($json)) 'application/json; charset=utf-8' $code
}

function Send-FileItem($res, [string]$path, [string]$ctype) {
    if (-not (Test-Path -LiteralPath $path)) { Send-Bytes $res ([byte[]]@()) 'text/plain' 404; return }
    Send-Bytes $res ([IO.File]::ReadAllBytes($path)) $ctype 200
}

function Get-MediaInfo([string]$file) {
    $dur = 0.0
    $d = (Invoke-Exe $script:FFPROBE @('-v', 'error', '-show_entries', 'format=duration', '-of', 'csv=p=0', $file)) -join ''
    if ($d) {
        $tmp = 0.0
        if ([double]::TryParse(([string]$d).Trim(), [Globalization.NumberStyles]::Float, $Inv, [ref]$tmp)) { $dur = $tmp }
    }
    $w = 0; $h = 0
    $wh = (Invoke-Exe $script:FFPROBE @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height', '-of', 'csv=s=x:p=0', $file)) -join ''
    if ($wh -match '^(\d+)x(\d+)$') { $w = [int]$Matches[1]; $h = [int]$Matches[2] }
    $hasAudio = $false
    $a = (Invoke-Exe $script:FFPROBE @('-v', 'error', '-select_streams', 'a', '-show_entries', 'stream=index', '-of', 'csv=p=0', $file)) -join ''
    if ($a.Trim() -ne '') { $hasAudio = $true }
    return [pscustomobject]@{ duration = [math]::Round($dur, 3); width = $w; height = $h; hasAudio = $hasAudio }
}

function Get-SceneCuts([string]$file, [double]$threshold) {
    $th = $threshold.ToString('0.###', $Inv)
    $a = @('-hide_banner', '-nostdin', '-i', $file, '-filter:v', "select='gt(scene,$th)',showinfo", '-an', '-f', 'null', '-')
    $out = Invoke-Exe $script:FFMPEG $a
    $t = New-Object System.Collections.Generic.List[double]
    foreach ($ln in $out) {
        $m = [regex]::Match([string]$ln, 'pts_time:([0-9]+\.?[0-9]*)')
        if ($m.Success) {
            $tmp = 0.0
            if ([double]::TryParse($m.Groups[1].Value, [Globalization.NumberStyles]::Float, $Inv, [ref]$tmp)) { $t.Add($tmp) }
        }
    }
    return $t
}

function Parse-Srt([string]$file) {
    $raw = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
    $raw = $raw -replace "`r`n", "`n"
    $blocks = $raw -split "`n`n"
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($b in $blocks) {
        $ls = @($b -split "`n" | Where-Object { $_.Trim() -ne '' })
        if ($ls.Count -lt 2) { continue }
        $tl = $null
        foreach ($l in $ls) { if ($l -match '-->') { $tl = $l; break } }
        if (-not $tl) { continue }
        $m = [regex]::Match($tl, '(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)')
        if (-not $m.Success) { continue }
        $st = [double]$m.Groups[1].Value * 3600 + [double]$m.Groups[2].Value * 60 + [double]$m.Groups[3].Value + [double]('0.' + $m.Groups[4].Value)
        $en = [double]$m.Groups[5].Value * 3600 + [double]$m.Groups[6].Value * 60 + [double]$m.Groups[7].Value + [double]('0.' + $m.Groups[8].Value)
        $txt = @($ls | Where-Object { $_ -notmatch '-->' -and $_ -notmatch '^\s*\d+\s*$' })
        $items.Add([pscustomobject]@{ start = $st; end = $en; text = (($txt -join ' ').Trim()) })
    }
    return $items
}

function Find-Media([string]$id) {
    if ([string]::IsNullOrWhiteSpace($id)) { return $null }
    return Get-ChildItem -LiteralPath $MediaDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -eq $id } | Select-Object -First 1
}

function Invoke-Upload($req, $res) {
    $name = $req.QueryString['name']
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'upload' }
    try { $name = [Uri]::UnescapeDataString($name) } catch { }

    $ext = $req.QueryString['ext']
    if ([string]::IsNullOrWhiteSpace($ext)) { $ext = [IO.Path]::GetExtension($name) }
    $ext = ($ext -replace '[^A-Za-z0-9.]', '')
    if ([string]::IsNullOrWhiteSpace($ext) -or $ext -eq '.') { $ext = '.bin' }
    if (-not $ext.StartsWith('.')) { $ext = '.' + $ext }
    $id = [guid]::NewGuid().ToString('N').Substring(0, 10)
    $dest = Join-Path $MediaDir ($id + $ext)

    $fs = [IO.File]::Create($dest)
    try { $req.InputStream.CopyTo($fs) } finally { $fs.Close() }

    $fi = Get-Item -LiteralPath $dest
    $kind = if ($ext -match '^\.(srt|vtt|txt)$') { 'text' } else { 'video' }
    $resp = @{ ok = $true; id = $id; name = $name; ext = $ext; size = $fi.Length; kind = $kind }
    if ($kind -eq 'video') {
        $info = Get-MediaInfo $dest
        $resp.duration = $info.duration
        $resp.width = $info.width
        $resp.height = $info.height
        $resp.hasAudio = $info.hasAudio
    }
    Write-Host ("[上传] " + $name + "  " + [math]::Round($fi.Length / 1MB, 2) + " MB")
    Send-Json $res $resp
}

function Invoke-Analyze($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '找不到视频，请重新上传' } 404; return }

    $threshold = if ($null -ne $payload.threshold) { [double]$payload.threshold } else { 0.12 }
    if ($threshold -lt 0.02) { $threshold = 0.02 }
    if ($threshold -gt 0.9) { $threshold = 0.9 }

    $info = Get-MediaInfo $media.FullName
    if ($info.duration -le 0) { Send-Json $res @{ ok = $false; error = '无法读取视频时长' } 400; return }

    $mode = if ($payload.mode) { [string]$payload.mode } else { 'shot' }
    $segSec = if ($payload.segment) { [double]$payload.segment } else { 3.0 }
    if ($segSec -lt 1) { $segSec = 1 }
    if ($segSec -gt 30) { $segSec = 30 }

    Write-Host ("[分析] " + $media.Name + "  " + $info.duration + "s  模式 " + $mode + "  阈值 " + $threshold)
    $ranges = New-Object System.Collections.Generic.List[object]

    if ($mode -eq 'seq') {
        # 序列帧模式：不找切点，直接按固定秒数往后推
        $t = 0.0
        $guard = 0
        while ($t -lt ($info.duration - 0.05) -and $guard -lt 500) {
            $guard++
            $e = $t + $segSec
            if ($e -gt $info.duration) { $e = $info.duration }
            # 末尾不足 0.6 秒的碎片并进上一段
            if (($info.duration - $e) -lt 0.6 -and ($info.duration - $e) -gt 0) { $e = $info.duration }
            if (($e - $t) -gt 0.05) { $ranges.Add([pscustomobject]@{ start = $t; end = $e }) }
            $t = $e
        }
    }
    else {
        $cuts = Get-SceneCuts $media.FullName $threshold

        $clean = New-Object System.Collections.Generic.List[double]
        foreach ($c in $cuts) {
            if ($c -le 0.2) { continue }
            if ($c -ge ($info.duration - 0.15)) { continue }
            if ($clean.Count -gt 0 -and ($c - $clean[$clean.Count - 1]) -lt 0.25) { continue }
            $clean.Add($c)
        }

        $bounds = New-Object System.Collections.Generic.List[double]
        $bounds.Add(0.0)
        foreach ($c in $clean) { $bounds.Add($c) }
        $bounds.Add($info.duration)

        for ($i = 0; $i -lt $bounds.Count - 1; $i++) {
            $s = [double]$bounds[$i]; $e = [double]$bounds[$i + 1]
            if (($e - $s) -le 0.001) { continue }
            if ($ranges.Count -gt 0 -and ($e - $s) -lt 0.3) { $ranges[$ranges.Count - 1].end = $e }
            else { $ranges.Add([pscustomobject]@{ start = $s; end = $e }) }
        }
    }

    $srtItems = @()
    $srtFile = Find-Media $payload.srtId
    if ($srtFile) { try { $srtItems = @(Parse-Srt $srtFile.FullName) } catch { $srtItems = @() } }

    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $shots = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $ranges.Count; $i++) {
        $r = $ranges[$i]
        $dur = $r.end - $r.start
        $basename = 'shot_{0:d3}' -f ($i + 1)

        # 每个镜头抽三帧：开头 12%、中间 50%、结尾 88%，用来看动作变化
        $ratios = @(0.12, 0.50, 0.88)
        $tags = @('a', 'b', 'c')
        $frameUrls = New-Object System.Collections.Generic.List[string]
        for ($k = 0; $k -lt 3; $k++) {
            $t = $r.start + $dur * $ratios[$k]
            if ($t -le $r.start) { $t = $r.start + 0.03 }
            if ($t -ge $r.end) { $t = $r.end - 0.03 }
            if ($t -lt 0) { $t = 0 }
            $fname = $basename + '_' + $tags[$k] + '.jpg'
            $fpath = Join-Path $FramesDir $fname
            $ss = $t.ToString('0.000', $Inv)
            Invoke-Exe $script:FFMPEG @('-hide_banner', '-loglevel', 'error', '-nostdin', '-ss', $ss, '-i', $media.FullName, '-frames:v', '1', '-q:v', '3', '-y', $fpath) | Out-Null
            if (Test-Path -LiteralPath $fpath) {
                $frameUrls.Add('/frames/' + $fname + '?v=' + $stamp)
            }
        }

        $lines = @()
        if ($srtItems.Count -gt 0) {
            $lines = @($srtItems | Where-Object { $_.end -gt $r.start -and $_.start -lt $r.end } | ForEach-Object { $_.text } | Where-Object { $_ -ne '' })
        }

        $cover = if ($frameUrls.Count -ge 2) { $frameUrls[1] } elseif ($frameUrls.Count -ge 1) { $frameUrls[0] } else { '' }
        $shots.Add([pscustomobject]@{
                index  = $i + 1
                start  = [math]::Round($r.start, 2)
                end    = [math]::Round($r.end, 2)
                dur    = [math]::Round($dur, 2)
                frame  = $cover
                frames = $frameUrls.ToArray()
                lines  = $lines
            })
    }

    Send-Json $res @{
        ok = $true; name = $media.Name; duration = $info.duration
        width = $info.width; height = $info.height; hasAudio = $info.hasAudio
        mode = $mode; segment = $segSec
        threshold = $threshold; srtUsed = ($srtItems.Count -gt 0); srtCount = $srtItems.Count
        segments = @($srtItems)
        shots = $shots.ToArray()
    }
}

$script:WhisperPort = 8792
$script:WhisperProc = $null

function Test-Whisper([int]$Timeout = 3) {
    try {
        return Invoke-RestMethod -Uri "http://127.0.0.1:$($script:WhisperPort)/ping" -TimeoutSec $Timeout -ErrorAction Stop
    }
    catch { return $null }
}

function Stop-WhisperServer {
    try { Invoke-RestMethod -Uri "http://127.0.0.1:$($script:WhisperPort)/shutdown" -TimeoutSec 3 | Out-Null } catch { }
    if ($script:WhisperProc -and -not $script:WhisperProc.HasExited) {
        try { $script:WhisperProc.WaitForExit(5000) } catch { }
        try { if (-not $script:WhisperProc.HasExited) { $script:WhisperProc.Kill() } } catch { }
    }
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*whisper_server.py*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $script:WhisperProc = $null
}

function Start-WhisperServer {
    if (-not $script:Python -or -not $script:ModelPath) { return $false }

    $exist = Test-Whisper 2
    if ($exist -and $exist.ready) { return $true }

    Stop-VisionServer

    Write-Host '[转写] 启动语音服务并加载模型（首次约 15 秒）…'
    $errLog = Join-Path $TempDir 'whisper.err.log'
    try {
        $script:WhisperProc = Start-Process -FilePath $script:Python `
            -ArgumentList @((Join-Path $AppDir 'whisper_server.py'), '--model', $script:ModelPath, '--port', "$($script:WhisperPort)") `
            -WindowStyle Hidden -PassThru -RedirectStandardError $errLog
    }
    catch {
        Write-Host ('[转写] 语音服务启动失败: ' + $_.Exception.Message) -ForegroundColor Yellow
        return $false
    }

    for ($i = 0; $i -lt 100; $i++) {
        Start-Sleep -Milliseconds 1500
        if ($script:WhisperProc.HasExited) {
            $tail = if (Test-Path $errLog) { (Get-Content $errLog -Tail 3) -join ' ' } else { '' }
            Write-Host ('[转写] 语音服务异常退出。' + $tail) -ForegroundColor Yellow
            return $false
        }
        $p = Test-Whisper 2
        if ($p -and $p.ready) {
            Write-Host ('[转写] 模型就绪 ' + $p.device + ' / ' + $p.compute)
            return $true
        }
    }
    Write-Host '[转写] 模型加载超时' -ForegroundColor Yellow
    return $false
}

function Invoke-Transcribe($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    if (-not $script:Python) { Send-Json $res @{ ok = $false; error = '没有找到 Python 运行时，请确认 runtime\python 目录完整' } 500; return }
    if (-not $script:ModelPath) { Send-Json $res @{ ok = $false; error = '没有找到语音模型，请确认 models 目录里有 model.bin' } 500; return }

    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '找不到视频，请重新上传' } 404; return }

    $info = Get-MediaInfo $media.FullName
    if (-not $info.hasAudio) { Send-Json $res @{ ok = $false; error = '这条视频没有音轨，没法识别台词' } 400; return }

    $wav = Join-Path $TempDir ('audio_' + $payload.id + '.wav')
    Write-Host ("[转写] 抽取音频 " + $media.Name)
    Invoke-Exe $script:FFMPEG @('-hide_banner', '-loglevel', 'error', '-nostdin', '-y', '-i', $media.FullName, '-vn', '-ac', '1', '-ar', '16000', '-acodec', 'pcm_s16le', $wav) | Out-Null
    if (-not (Test-Path -LiteralPath $wav)) { Send-Json $res @{ ok = $false; error = '音频抽取失败' } 500; return }

    $payloadJson = @{
        audio    = $wav
        language = $(if ($payload.language) { [string]$payload.language } else { '' })
    } | ConvertTo-Json -Compress

    Write-Host ('[转写] 模型 ' + (Split-Path $script:ModelPath -Leaf))
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $model = $null

    if (Start-WhisperServer) {
        try {
            $model = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:WhisperPort)/transcribe" `
                -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payloadJson)) `
                -ContentType 'application/json; charset=utf-8' -TimeoutSec 1800
        }
        catch {
            Write-Host ('[转写] 服务调用失败: ' + $_.Exception.Message) -ForegroundColor Yellow
            $model = $null
        }
    }

    if (-not $model) {
        Write-Host '[转写] 改用独立进程模式'
        $outFile = Join-Path $TempDir ('tr_' + $payload.id + '.json')
        $errFile = Join-Path $TempDir ('tr_' + $payload.id + '.err')
        $pyArgs = @($TranscribeScript, $wav, '--model', $script:ModelPath)
        if ($payload.language) { $pyArgs += @('--language', [string]$payload.language) }
        Start-Process -FilePath $script:Python -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $outFile -RedirectStandardError $errFile | Out-Null
        $raw = if (Test-Path -LiteralPath $outFile) { [IO.File]::ReadAllText($outFile, [Text.Encoding]::UTF8).Trim() } else { '' }
        if ([string]::IsNullOrWhiteSpace($raw)) {
            Send-Json $res @{ ok = $false; error = '转写进程没有输出，请确认模型文件完整' } 500
            return
        }
        try { $model = $raw | ConvertFrom-Json }
        catch {
            Send-Json $res @{ ok = $false; error = ('无法解析转写结果：' + $raw.Substring(0, [Math]::Min(200, $raw.Length))) } 500
            return
        }
    }

    $sw.Stop()

    if (-not $model.ok) { Send-Json $res @{ ok = $false; error = $model.error } 500; return }

    Write-Host ("[转写] 完成，耗时 " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + "s，片段 " + @($model.segments).Count)
    Send-Json $res @{
        ok = $true
        language = $model.language
        languageProb = $model.language_prob
        device = $model.device
        modelName = (Split-Path $script:ModelPath -Leaf)
        elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        audioDuration = $model.duration
        segments = @($model.segments)
    }
}

# ---------- 说话人分离（谁在说这句台词） ----------
$script:DiarizeScript = Join-Path $AppDir 'diarize.py'
$script:DiarDir = Join-Path $Base 'models\diarization'
$script:DiarSegModel = Join-Path $script:DiarDir 'seg_model.onnx'
$script:DiarEmbedModel = Join-Path $script:DiarDir 'campplus.onnx'

function Invoke-Diarize($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    if (-not $script:Python) { Send-Json $res @{ ok = $false; error = '没有找到 Python 运行时' } 500; return }
    if (-not (Test-Path -LiteralPath $script:DiarSegModel) -or -not (Test-Path -LiteralPath $script:DiarEmbedModel)) {
        Send-Json $res @{ ok = $false; error = '说话人模型缺失，请确认 models\diarization 里有 seg_model.onnx 和 campplus.onnx' } 500
        return
    }

    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '找不到视频，请重新上传' } 404; return }

    $wav = Join-Path $TempDir ('audio_' + $payload.id + '.wav')
    if (-not (Test-Path -LiteralPath $wav)) {
        $info = Get-MediaInfo $media.FullName
        if (-not $info.hasAudio) { Send-Json $res @{ ok = $false; error = '这条视频没有音轨，分不出说话人' } 400; return }
        Invoke-Exe $script:FFMPEG @('-hide_banner', '-loglevel', 'error', '-nostdin', '-y', '-i', $media.FullName, '-vn', '-ac', '1', '-ar', '16000', '-acodec', 'pcm_s16le', $wav) | Out-Null
        if (-not (Test-Path -LiteralPath $wav)) { Send-Json $res @{ ok = $false; error = '音频抽取失败' } 500; return }
    }

    $segFile = Join-Path $TempDir ('diarseg_' + $payload.id + '.json')
    $parts = @()
    foreach ($s in @($payload.segments)) {
        if ($null -eq $s) { continue }
        $st = ([double]$s.start).ToString('0.###', $Inv)
        $en = ([double]$s.end).ToString('0.###', $Inv)
        $parts += ('{"start":' + $st + ',"end":' + $en + '}')
    }
    $segJson = '[' + ($parts -join ',') + ']'
    [IO.File]::WriteAllText($segFile, $segJson, (New-Object Text.UTF8Encoding($false)))

    $outFile = Join-Path $TempDir ('diar_' + $payload.id + '.json')
    $stdFile = Join-Path $TempDir ('diar_' + $payload.id + '.out')
    $errFile = Join-Path $TempDir ('diar_' + $payload.id + '.err')
    foreach ($f in @($outFile, $stdFile, $errFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }

    $pyArgs = @($script:DiarizeScript, '--wav', $wav, '--seg-model', $script:DiarSegModel,
        '--embed-model', $script:DiarEmbedModel, '--segments', $segFile, '--out', $outFile)
    if ($payload.clusters) { $pyArgs += @('--clusters', [string][int]$payload.clusters) }
    if ($payload.threshold) { $pyArgs += @('--threshold', ([double]$payload.threshold).ToString('0.##', $Inv)) }

    Write-Host '[说话人] 开始分离'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Start-Process -FilePath $script:Python -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null
    $sw.Stop()

    $raw = if (Test-Path -LiteralPath $outFile) { [IO.File]::ReadAllText($outFile, [Text.Encoding]::UTF8).Trim() } else { '' }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8).Trim() } else { '' }
        $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
        Send-Json $res @{ ok = $false; error = ('分离进程没有输出：' + $tail) } 500
        return
    }
    try { $model = $raw | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析分离结果' } 500; return }
    if (-not $model.ok) { Send-Json $res @{ ok = $false; error = $model.error } 500; return }

    $spk = @()
    foreach ($s in @($model.segments)) { $spk += [int]$s.speaker }
    Write-Host ('[说话人] 完成，' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + 's，人数 ' + $model.count)
    Send-Json $res @{
        ok = $true
        count = [int]$model.count
        turns = @($model.turns)
        speakers = $spk
        elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

# ---------- 配音（Spark-TTS）与人声提取（demucs） ----------
$script:TtsPython = 'D:\ComfyUI_1.3.7\.ext\python.exe'
$script:TtsScript = Join-Path $AppDir 'tts_server.py'
$script:TtsPort = 8794
$script:VoiceSepScript = Join-Path $AppDir 'vocalsep.py'
$script:VoicesDir = Join-Path $OutDir 'voices'
$script:VPreviewDir = Join-Path $Work 'voice_preview'
if (-not (Test-Path -LiteralPath $script:VPreviewDir)) { New-Item -ItemType Directory -Force -Path $script:VPreviewDir | Out-Null }
$script:DropScript = Join-Path $AppDir 'voicedrop.py'
$script:DropDir = Join-Path $Work 'drop'
if (-not (Test-Path -LiteralPath $script:DropDir)) { New-Item -ItemType Directory -Force -Path $script:DropDir | Out-Null }

function Test-TtsUp {
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/health" -TimeoutSec 2
        return $true
    } catch { return $false }
}

function Start-TtsServer {
    if (-not (Test-Path -LiteralPath $script:TtsPython)) { return '没找到 ComfyUI 的 Python，配音用不了' }
    if (Test-TtsUp) { return '' }
    $log = Join-Path $TempDir 'tts_server.log'
    $err = Join-Path $TempDir 'tts_server.err.log'
    Write-Host '[配音] 启动配音服务'
    Start-Process -FilePath $script:TtsPython -ArgumentList @($script:TtsScript, "$($script:TtsPort)") -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError $err | Out-Null
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-TtsUp) { return '' }
    }
    return '配音服务起不来，看看 temp\tts_server.err.log'
}

function Get-TtsError($err) {
    $msg = ''
    # pwsh 7：异常对象里直接带响应体
    try { $msg = [string]$err.ErrorDetails.Message } catch { }
    if (-not $msg) { try { $msg = [string]$err.Exception.Message } catch { } }
    # Windows PowerShell 5.1 的老路
    try {
        $resp = $err.Exception.Response
        if (-not $msg -and $resp -and $resp.GetResponseStream) {
            $sr = New-Object IO.StreamReader($resp.GetResponseStream())
            $msg = $sr.ReadToEnd(); $sr.Close()
        }
    } catch { }
    if ($msg) { try { $dj = $msg | ConvertFrom-Json; if ($dj.error) { $msg = [string]$dj.error } } catch { } }
    if (-not $msg) { $msg = '配音服务出错了' }
    return $msg
}

# 模型没加载就先拉起来，等它 ready 再往下走
function Wait-TtsReady([int]$maxSec = 180) {
    $h = $null
    try { $h = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/health" -TimeoutSec 5 } catch { return '配音服务连不上' }
    if ([bool]$h.ready) { return '' }
    if (-not [bool]$h.loading) {
        try { $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/load" -Method Post -Body '{}' -ContentType 'application/json' -TimeoutSec 10 } catch { }
    }
    $t0 = Get-Date
    while (((Get-Date) - $t0).TotalSeconds -lt $maxSec) {
        Start-Sleep -Milliseconds 800
        try { $h = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/health" -TimeoutSec 5 } catch { continue }
        if ([bool]$h.ready) { return '' }
        if ([string]$h.error) { return ('模型加载失败：' + [string]$h.error) }
    }
    return '模型加载超时了，再点一次「生成全部台词」（第一次加载慢，之后就快了）'
}

function Invoke-TtsStatus($req, $res) {
    if (-not (Test-TtsUp)) { Send-Json $res @{ ok = $true; up = $false; ready = $false; loading = $false; error = '' }; return }
    try {
        $h = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/health" -TimeoutSec 5
        Send-Json $res @{ ok = $true; up = $true; ready = [bool]$h.ready; loading = [bool]$h.loading; error = [string]$h.error }
    } catch {
        Send-Json $res @{ ok = $true; up = $false; ready = $false; loading = $false; error = '' }
    }
}

function Invoke-TtsLoad($req, $res) {
    $bad = Start-TtsServer
    if ($bad) { Send-Json $res @{ ok = $false; error = $bad } 500; return }
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/load" -Method Post -Body '{}' -ContentType 'application/json' -TimeoutSec 10
    } catch { }
    Send-Json $res @{ ok = $true; loading = $true }
}

function Invoke-Tts($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $bad = Start-TtsServer
    if ($bad) { Send-Json $res @{ ok = $false; error = $bad } 500; return }
    $bad = Wait-TtsReady
    if ($bad) { Send-Json $res @{ ok = $false; error = $bad; loading = $true } 503; return }

    $json = $payload | ConvertTo-Json -Compress -Depth 6
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/tts" -Method Post `
            -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 900
        Send-Json $res $r
    } catch {
        Send-Json $res @{ ok = $false; error = (Get-TtsError $_) } 500
    }
}

function Invoke-TtsAssemble($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $bad = Start-TtsServer
    if ($bad) { Send-Json $res @{ ok = $false; error = $bad } 500; return }

    $json = $payload | ConvertTo-Json -Compress -Depth 6
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/assemble" -Method Post `
            -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 300
        Send-Json $res $r
    } catch {
        Send-Json $res @{ ok = $false; error = (Get-TtsError $_) } 500
    }
}

function Invoke-TtsUnload($req, $res) {
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/unload" -Method Post -Body '{}' -ContentType 'application/json' -TimeoutSec 5
        Send-Json $res @{ ok = $true }
    } catch {
        Send-Json $res @{ ok = $true }
    }
}

# 把刚试听的那一句另存一份，名字带说话人和时间，免得下次试听把同名文件覆盖掉。
function Invoke-TtsKeep($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }
    $file = [string]$payload.file
    $name = [string]$payload.name
    if (-not $file) { Send-Json $res @{ ok = $false; error = '先点一下试听，再保存' } 400; return }
    if ($file -match '[\\/]' -or $file -match '\.\.') { Send-Json $res @{ ok = $false; error = '文件名不对' } 400; return }
    $dir = Join-Path $Base 'work\tts'
    $src = Join-Path $dir $file
    if (-not (Test-Path -LiteralPath $src)) { Send-Json $res @{ ok = $false; error = '这段试听已经不在了，重新点一次试听' } 404; return }
    $name = ($name -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $name) { $name = '试听_' + (Get-Date).ToString('HHmmss') }
    $target = Join-Path $dir ($name + '.wav')
    $i = 2
    while (Test-Path -LiteralPath $target) { $target = Join-Path $dir ($name + '_' + $i + '.wav'); $i++ }
    Copy-Item -LiteralPath $src -Destination $target -Force
    $len = (Get-Item -LiteralPath $target).Length
    Send-Json $res @{ ok = $true; name = [IO.Path]::GetFileNameWithoutExtension($target); path = $target; sec = [math]::Round(($len - 44) / 32000, 2) }
}

# 列出 work\tts 里拼好的整段配音，新的排前面，给「盖回视频」挑用
function Invoke-TtsList($req, $res) {
    $dir = Join-Path $Work 'tts'
    $items = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $dir) {
        Get-ChildItem -LiteralPath $dir -File -Filter '*.wav' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 40 | ForEach-Object {
                $items.Add(@{
                        name = $_.BaseName
                        file = $_.Name
                        mb   = [math]::Round($_.Length / 1MB, 2)
                        wt   = $_.LastWriteTime.ToString('MM-dd HH:mm')
                    })
            }
    }
    Send-Json $res @{ ok = $true; items = $items }
}

# 盖音轨的干活函数，返回结果对象，Dub 和 DubAuto 共用
function Invoke-DubCore($media, $audio, $off) {
    $dubDir = Join-Path $Work 'dub'
    if (-not (Test-Path -LiteralPath $dubDir)) { New-Item -ItemType Directory -Force -Path $dubDir | Out-Null }

    $stem = [IO.Path]::GetFileNameWithoutExtension($media.Name)
    $out = Join-Path $dubDir ($stem + '_新配音.mp4')
    $i = 2
    while (Test-Path -LiteralPath $out) { $out = Join-Path $dubDir ($stem + '_新配音_' + $i + '.mp4'); $i++ }

    $errLog = Join-Path $TempDir 'dub.err'
    if (Test-Path -LiteralPath $errLog) { Remove-Item -LiteralPath $errLog -Force -ErrorAction SilentlyContinue }

    if (-not [double]::IsNaN([double]$off) -and [math]::Abs([double]$off) -gt 0.005) {
        $ms = [int][math]::Round([math]::Abs([double]$off) * 1000)
        if ($off -gt 0) {
            $afFilter = 'adelay=' + $ms + '|' + $ms + ',apad'
        }
        else {
            $afFilter = 'atrim=start=' + ([math]::Abs([double]$off).ToString('0.###', $Inv)) + ',asetpts=PTS-STARTPTS,apad'
        }
    }
    else {
        $afFilter = 'apad'
    }

    & $script:FFMPEG -nostdin -v error -y -i $media.FullName -i $audio `
        -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 192k -af $afFilter -shortest -movflags +faststart $out 2>$errLog

    if (-not (Test-Path -LiteralPath $out)) {
        $msg = ''
        if (Test-Path -LiteralPath $errLog) { $msg = (((Get-Content -LiteralPath $errLog -Raw -ErrorAction SilentlyContinue) + '').Trim()) }
        if (-not $msg) { $msg = 'ffmpeg 没出文件，可能是这条视频的封装不认识' }
        return @{ ok = $false; error = ('盖音轨失败：' + $msg) }
    }

    $vi = Get-MediaInfo $media.FullName
    $ai = Get-MediaInfo $audio
    $fi = Get-Item -LiteralPath $out
    return @{
        ok = $true; name = $fi.Name; path = $out
        sizeMB = [math]::Round($fi.Length / 1MB, 2)
        videoSec = $vi.duration; audioSec = $ai.duration
        offset = [math]::Round([double]$off, 3)
        note = if ($ai.duration -gt $vi.duration + 0.3) { '配音比视频长，多出来的被截掉了' } elseif ($ai.duration -lt $vi.duration - 0.3) { '配音比视频短，后面补了静音' } else { '长度正好' }
    }
}

# 找个能跑 numpy + soundfile 的 python（ComfyUI 自带的最稳）
function Find-AlignPython {
    $cands = Get-ChildItem 'D:\' -Directory -Filter 'ComfyUI*' -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName '.ext\python.exe' }
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { return $c } }
    $fallback = Join-Path $Base 'runtime\python\python.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    return $null
}

# 懒人自动对齐：拿原视频音轨和新配音比能量包络，算出该挪多少秒，然后直接盖
function Invoke-DubAuto($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '先在上面选一条视频' } 400; return }

    $af = [string]$payload.audio
    if ([string]::IsNullOrWhiteSpace($af)) { Send-Json $res @{ ok = $false; error = '先挑一条配音' } 400; return }
    if ($af -match '[\\/]' -or $af -match '\.\.') { Send-Json $res @{ ok = $false; error = '音频文件名不对' } 400; return }
    if (-not $af.ToLower().EndsWith('.wav')) { $af = $af + '.wav' }
    $audio = Join-Path (Join-Path $Work 'tts') $af
    if (-not (Test-Path -LiteralPath $audio)) { Send-Json $res @{ ok = $false; error = ('没找到配音 ' + $af + '，重新拼一次整段') } 404; return }

    $py = Find-AlignPython
    if (-not $py) { Send-Json $res @{ ok = $false; error = '没找到能跑对齐脚本的 python' } 500; return }
    $alignScript = Join-Path $AppDir 'align.py'
    if (-not (Test-Path -LiteralPath $alignScript)) { Send-Json $res @{ ok = $false; error = '对齐脚本 align.py 不见了' } 500; return }

    $orig = Join-Path $TempDir 'align_orig.wav'
    & $script:FFMPEG -nostdin -v error -y -i $media.FullName -vn -ac 1 -ar 16000 -c:a pcm_s16le $orig 2>$null
    if (-not (Test-Path -LiteralPath $orig)) {
        Send-Json $res @{ ok = $false; error = '这条视频没有音轨，没法自动对齐，手动填个值吧' } 400
        return
    }

    $raw = & $py $alignScript $orig $audio 2>&1
    $line = @($raw) | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1
    $aj = $null
    try { $aj = $line | ConvertFrom-Json } catch { $aj = $null }
    if (-not $aj -or -not $aj.ok) {
        $msg = if ($aj -and $aj.error) { $aj.error } else { '算不出偏移' }
        Send-Json $res @{ ok = $false; error = ('自动对齐失败：' + $msg + '，手动填个值吧') } 500
        return
    }
    if ([double]$aj.score -lt 0.35) {
        Send-Json $res @{ ok = $false; error = ('对不上节奏（相似度只有 ' + $aj.score + '），可能台词改太多，手动填个值吧') } 400
        return
    }

    $r = Invoke-DubCore $media $audio ([double]$aj.offset)
    if (-not $r.ok) { Send-Json $res $r 500; return }
    $r.score = $aj.score
    $r.auto = $true
    if ([double]$aj.score -lt 0.6) { $r.note = [string]$r.note + '（相似度偏低，出片后自己核一眼节奏）' }
    Send-Json $res $r
}

# 把一条配音盖回原视频：画面原样拷不重编码，只换音轨，长度以视频为准
function Invoke-Dub($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '先在上面选一条视频' } 400; return }

    $af = [string]$payload.audio
    if ([string]::IsNullOrWhiteSpace($af)) { Send-Json $res @{ ok = $false; error = '先挑一条配音' } 400; return }
    if ($af -match '[\\/]' -or $af -match '\.\.') { Send-Json $res @{ ok = $false; error = '音频文件名不对' } 400; return }
    if (-not $af.ToLower().EndsWith('.wav')) { $af = $af + '.wav' }
    $audio = Join-Path (Join-Path $Work 'tts') $af
    if (-not (Test-Path -LiteralPath $audio)) { Send-Json $res @{ ok = $false; error = ('没找到配音 ' + $af + '，重新拼一次整段') } 404; return }

    $off = 0
    try { $off = [double]$payload.offset } catch { $off = 0 }
    $r = Invoke-DubCore $media $audio $off
    if (-not $r.ok) { Send-Json $res $r 500; return }
    Send-Json $res $r
}

# 一键卸载：画面 / 写作 / 语音 / TTS 全退出来，显存内存还给 ComfyUI
function Invoke-UnloadAll($req, $res) {
    $freed = New-Object System.Collections.Generic.List[string]
    $llama = @(Get-Process 'llama-server' -ErrorAction SilentlyContinue).Count
    $hadWhisper = [bool]($script:WhisperProc -and -not $script:WhisperProc.HasExited)
    $hadTts = $false
    try { $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/health" -TimeoutSec 1; $hadTts = $true } catch { }

    try { Stop-VisionServer } catch { }
    try { Stop-H3Server } catch { }
    try { Stop-WhisperServer } catch { }
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:TtsPort)/unload" -Method Post -Body '{}' -ContentType 'application/json' -TimeoutSec 3
    }
    catch { }

    if ($llama -gt 0) { $freed.Add('本地模型进程 ×' + $llama) }
    if ($hadWhisper) { $freed.Add('语音识别') }
    if ($hadTts) { $freed.Add('配音 TTS') }
    if ($llama -eq 0 -and -not $hadWhisper -and -not $hadTts) { $freed.Add('本来就没加载') }

    $left = @(Get-Process 'llama-server' -ErrorAction SilentlyContinue)
    if ($left.Count -gt 0) {
        $left | Stop-Process -Force -ErrorAction SilentlyContinue
        $freed.Add('清掉残留 ×' + $left.Count)
    }
    # 转写/分人的 python 是一次性任务，跑完自己退，这里不碰，免得把正在跑的那条掐断
    $script:H3RunningModel = ''
    $script:H3RunningCtx = 0
    Start-Sleep -Milliseconds 800
    $vram = ''
    try {
        $sn = & nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>$null | Select-Object -First 1
        if ($sn) { $vram = (($sn -replace '\s', '') -replace ',', '/') }
    }
    catch { }
    $txt = $freed -join ' / '
    $line = '[卸载] ' + $txt
    if ($vram) { $line += '，当前显存 ' + $vram + ' MiB' }
    Write-Host $line -ForegroundColor Cyan
    Send-Json $res @{ ok = $true; freed = @($freed); vram = $vram; msg = $txt }
}

function Invoke-VoiceRef($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    if (-not (Test-Path -LiteralPath $script:TtsPython)) { Send-Json $res @{ ok = $false; error = '没找到 ComfyUI 的 Python，提取不了人声' } 500; return }
    $media = Find-Media $payload.id
    if (-not $media) { Send-Json $res @{ ok = $false; error = '找不到视频，请重新上传' } 404; return }

    $name = if ($payload.name) { [string]$payload.name } else { '参考人声' }
    $name = ($name -replace '[\\/:*?"<>|]', '_')
    $preview = [bool]$payload.preview
    $spkTag = if ($null -ne $payload.speaker -and [int]$payload.speaker -ge 0) { 's' + [int]$payload.speaker } else { 'all' }
    $key = 'ref_' + (([string]$payload.id) -replace '[^A-Za-z0-9]', '') + '_' + $spkTag
    $outPath = ''
    if ($preview) {
        if (-not (Test-Path -LiteralPath $script:VPreviewDir)) { New-Item -ItemType Directory -Force -Path $script:VPreviewDir | Out-Null }
        $outPath = Join-Path $script:VPreviewDir ($key + '.wav')
    } else {
        if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
        $outPath = Join-Path $script:VoicesDir ($name + '.wav')
    }

    $pyArgs = @($script:VoiceSepScript, '--input', $media.FullName, '--out', $outPath)
    if ($payload.segments) {
        $segFile = Join-Path $TempDir ('vsep_' + $payload.id + '.json')
        $parts = @()
        foreach ($s in @($payload.segments)) {
            if ($null -eq $s) { continue }
            $st = ([double]$s.start).ToString('0.###', $Inv)
            $en = ([double]$s.end).ToString('0.###', $Inv)
            $sp = if ($null -ne $s.speaker) { [int]$s.speaker } else { 0 }
            $parts += ('{"start":' + $st + ',"end":' + $en + ',"speaker":' + $sp + '}')
        }
        [IO.File]::WriteAllText($segFile, ('[' + ($parts -join ',') + ']'), (New-Object Text.UTF8Encoding($false)))
        $pyArgs += @('--segments', $segFile)
        if ($null -ne $payload.speaker -and [int]$payload.speaker -ge 0) { $pyArgs += @('--speaker', [string][int]$payload.speaker) }
    }

    $stdFile = Join-Path $TempDir ('vsep_' + $payload.id + '.out')
    $errFile = Join-Path $TempDir ('vsep_' + $payload.id + '.err')
    foreach ($f in @($stdFile, $errFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }

    Write-Host '[人声] 开始提取'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Start-Process -FilePath $script:TtsPython -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null
    $sw.Stop()

    $raw = if (Test-Path -LiteralPath $stdFile) { [IO.File]::ReadAllText($stdFile, [Text.Encoding]::UTF8) } else { '' }
    $line = ''
    foreach ($l in ($raw -split "`r?`n")) { if ($l.Trim().StartsWith('{"ok"')) { $line = $l.Trim() } }
    if (-not $line) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
        $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
        Send-Json $res @{ ok = $false; error = ('提取失败：' + $tail) } 500
        return
    }
    try { $m = $line | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析提取结果' } 500; return }
    if ($m.ok) {
        Write-Host ('[人声] 完成 ' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + 's')
        $m | Add-Member -NotePropertyName preview -NotePropertyValue $preview -Force
        if ($preview) {
            $m | Add-Member -NotePropertyName key -NotePropertyValue $key -Force
            $m | Add-Member -NotePropertyName url -NotePropertyValue ('/vpreview/' + $key + '.wav') -Force
        } else {
            $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force
            $m | Add-Member -NotePropertyName url -NotePropertyValue ('/voices/' + [Uri]::EscapeDataString($name + '.wav')) -Force
        }
    }
    Send-Json $res $m
}

function Invoke-VoiceDrop($req, $res) {
    $name = $req.QueryString['name']
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'drop' }
    try { $name = [Uri]::UnescapeDataString($name) } catch { }
    $ext = $req.QueryString['ext']
    if ([string]::IsNullOrWhiteSpace($ext)) { $ext = [IO.Path]::GetExtension($name) }
    try { $ext = [Uri]::UnescapeDataString($ext) } catch { }
    $ext = ($ext -replace '[^A-Za-z0-9.]', '')
    if ([string]::IsNullOrWhiteSpace($ext) -or $ext -eq '.') { $ext = '.bin' }
    if (-not $ext.StartsWith('.')) { $ext = '.' + $ext }

    if (-not (Test-Path -LiteralPath $script:TtsPython)) { Send-Json $res @{ ok = $false; error = '没找到 ComfyUI 的 Python，跑不了人声分离' } 500; return }

    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $dir = Join-Path $script:DropDir $id
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $src = Join-Path $dir ('src' + $ext)

    $fs = [IO.File]::Create($src)
    try { $req.InputStream.CopyTo($fs) } finally { $fs.Close() }
    $size = (Get-Item -LiteralPath $src).Length
    if ($size -lt 4096) {
        Send-Json $res @{ ok = $false; error = '这个文件太小了，可能是空的' } 400
        return
    }
    if ($size -gt 1500MB) {
        Remove-Item -LiteralPath $src -Force -ErrorAction SilentlyContinue
        Send-Json $res @{ ok = $false; error = '文件太大了（超过 1.5 GB），先用剪辑软件截一段再拖' } 400
        return
    }

    # 顺手清掉旧的拖入缓存，只留最近 8 个
    try {
        $old = Get-ChildItem -LiteralPath $script:DropDir -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
        if ($old.Count -gt 8) { $old | Select-Object -Skip 8 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue } }
    } catch { }

    $stdFile = Join-Path $dir 'analyze.out'
    $errFile = Join-Path $dir 'analyze.err'
    $pyArgs = @($script:DropScript, 'analyze', '--input', $src, '--work', $dir)
    Write-Host ('[拖入] ' + [math]::Round($size / 1MB, 2) + ' MB · 开始分离人声')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Start-Process -FilePath $script:TtsPython -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null
    $sw.Stop()

    $raw = if (Test-Path -LiteralPath $stdFile) { [IO.File]::ReadAllText($stdFile, [Text.Encoding]::UTF8) } else { '' }
    $line = ''
    foreach ($l in ($raw -split "`r?`n")) { if ($l.Trim().StartsWith('{"ok"')) { $line = $l.Trim() } }
    if (-not $line) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
        $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
        Send-Json $res @{ ok = $false; error = ('处理失败：' + $tail) } 500
        return
    }
    try { $m = $line | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析分析结果' } 500; return }
    if ($m.ok) {
        $m | Add-Member -NotePropertyName id -NotePropertyValue $id -Force
        $m | Add-Member -NotePropertyName secs -NotePropertyValue ([math]::Round($sw.Elapsed.TotalSeconds, 1)) -Force
        Write-Host ('[拖入] 完成 ' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + 's · 候选 ' + @($m.segments).Count + ' 段')
    }
    Send-Json $res $m
}

function Invoke-VoiceCut($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $id = ([string]$payload.id) -replace '[^A-Za-z0-9]', ''
    if (-not $id) { Send-Json $res @{ ok = $false; error = '缺少任务编号' } 400; return }
    $dir = Join-Path $script:DropDir $id
    $voc = Join-Path $dir 'vocals.wav'
    if (-not (Test-Path -LiteralPath $voc)) { Send-Json $res @{ ok = $false; error = '这条音频已经清掉了，请重新拖一次' } 404; return }

    $preview = [bool]$payload.preview
    $name = if ($payload.name) { [string]$payload.name } else { '参考人声' }
    $name = ($name -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $name) { $name = '参考人声' }

    if ($preview) {
        $out = Join-Path $dir 'preview.wav'
        $url = '/drop/' + $id + '/preview.wav'
    } else {
        if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
        $n = 1
        $base = $name
        while (Test-Path -LiteralPath (Join-Path $script:VoicesDir ($name + '.wav'))) {
            $n++
            $name = $base + '_' + $n
        }
        $out = Join-Path $script:VoicesDir ($name + '.wav')
        $url = '/voices/' + [Uri]::EscapeDataString($name + '.wav')
    }

    $pyArgs = @($script:DropScript, 'cut', '--vocals', $voc, '--out', $out)
    if ($payload.parts) {
        $parts = @()
        foreach ($p in @($payload.parts)) {
            if ($null -eq $p) { continue }
            $parts += (([double]$p.start).ToString('0.###', $Inv) + '-' + ([double]$p.end).ToString('0.###', $Inv))
        }
        if ($parts.Count) { $pyArgs += @('--parts', ($parts -join ',')) }
    }
    $st = [double]($payload.start)
    $du = [double]($payload.dur)
    if ($du -le 0) { $du = 3.0 }
    if ($du -gt 15.0) { $du = 15.0 }
    if (-not $payload.parts) {
        $pyArgs += @('--start', $st.ToString('0.###', $Inv), '--dur', $du.ToString('0.###', $Inv))
    }

    $stdFile = Join-Path $dir 'cut.out'
    $errFile = Join-Path $dir 'cut.err'
    Start-Process -FilePath $script:TtsPython -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null

    $raw = if (Test-Path -LiteralPath $stdFile) { [IO.File]::ReadAllText($stdFile, [Text.Encoding]::UTF8) } else { '' }
    $line = ''
    foreach ($l in ($raw -split "`r?`n")) { if ($l.Trim().StartsWith('{"ok"')) { $line = $l.Trim() } }
    if (-not $line) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
        $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
        Send-Json $res @{ ok = $false; error = ('裁不出来：' + $tail) } 500
        return
    }
    try { $m = $line | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析裁切结果' } 500; return }
    if ($m.ok) {
        $m | Add-Member -NotePropertyName url -NotePropertyValue $url -Force
        $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force
        $m | Add-Member -NotePropertyName preview -NotePropertyValue $preview -Force
        if (-not $preview) { Write-Host ('[人声] 存好 ' + $name + '.wav  ' + $m.sec + 's') }
    }
    Send-Json $res $m
}

# 一键提取男声 / 女声：分离人声 → 按音高分性别 → 挑该性别的片段拼成 ≤14 秒参考
function Invoke-VoiceSex($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $sex = [string]$payload.sex
    if ($sex -ne 'male' -and $sex -ne 'female') { Send-Json $res @{ ok = $false; error = 'sex 要 male 或 female' } 400; return }
    $label = if ($sex -eq 'male') { '男声' } else { '女声' }

    $media = Find-Media ([string]$payload.id)
    if (-not $media) { Send-Json $res @{ ok = $false; error = '先导入视频或音频' } 400; return }
    if (-not (Test-Path -LiteralPath $script:TtsPython)) { Send-Json $res @{ ok = $false; error = '没找到 ComfyUI 的 Python，跑不了人声分离' } 500; return }

    $dir = Join-Path $script:DropDir ('sex_' + $media.BaseName)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $voc = Join-Path $dir 'vocals.wav'
    $cache = Join-Path $dir 'analyze.json'
    $info = $null

    if (Test-Path -LiteralPath $cache) {
        try { $info = [IO.File]::ReadAllText($cache, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $info = $null }
    }
    if ($null -eq $info -or -not (Test-Path -LiteralPath $voc)) {
        $stdFile = Join-Path $dir 'analyze.out'
        $errFile = Join-Path $dir 'analyze.err'
        $pyArgs = @($script:DropScript, 'analyze', '--input', $media.FullName, '--work', $dir)
        Write-Host ('[人声] ' + $label + '：分离中 ' + $media.Name)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Start-Process -FilePath $script:TtsPython -ArgumentList $pyArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null
        $sw.Stop()
        $raw = if (Test-Path -LiteralPath $stdFile) { [IO.File]::ReadAllText($stdFile, [Text.Encoding]::UTF8) } else { '' }
        $line = ''
        foreach ($l in ($raw -split "`r?`n")) { if ($l.Trim().StartsWith('{"ok"')) { $line = $l.Trim() } }
        if (-not $line) {
            $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
            $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
            Send-Json $res @{ ok = $false; error = ('分离失败：' + $tail) } 500
            return
        }
        try { $info = $line | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析分离结果' } 500; return }
        if (-not $info.ok) { Send-Json $res $info; return }
        try { [IO.File]::WriteAllText($cache, $line, (New-Object Text.UTF8Encoding($false))) } catch { }
        Write-Host ('[人声] 分离完 ' + [math]::Round($sw.Elapsed.TotalSeconds, 1) + 's · 候选 ' + @($info.segments).Count + ' 段')
    }

    $pool = @($info.segments) | Where-Object { $_ -and ([string]$_.gender) -eq $sex }
    if (-not $pool.Count) {
        $other = if ($sex -eq 'male') { '女声' } else { '男声' }
        Send-Json $res @{ ok = $false; error = ('这条里没听出' + $label + '，只有' + $other + '，或者声音太杂分不出来') } 400
        return
    }

    # 按打分从高到低挑，总长不超过 14 秒（cut 的上限是 15）
    $order = @($pool | Sort-Object -Property @{ Expression = { [double]$_.score } } -Descending)
    $use = @()
    $acc = 0.0
    foreach ($c in $order) {
        $d = [double]$c.dur
        if ($acc + $d -gt 14.0 -and $use.Count -ge 1) { continue }
        $use += $c
        $acc += $d
        if ($acc -ge 14.0) { break }
    }
    $use = @($use | Sort-Object -Property @{ Expression = { [double]$_.start } })

    $want = if ($payload.name) { ([string]$payload.name).Trim() } else { '' }
    if ($want) { $want = $label + '_' + $want } else { $want = $label + '参考' }
    $name = ($want -replace '[\\/:*?"<>|]', '_').Trim()
    if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }

    $preview = [bool]$payload.preview
    $key = 'sex_' + (($media.BaseName) -replace '[^A-Za-z0-9]', '') + '_' + $sex
    if ($preview) {
        if (-not (Test-Path -LiteralPath $script:VPreviewDir)) { New-Item -ItemType Directory -Force -Path $script:VPreviewDir | Out-Null }
        $out = Join-Path $script:VPreviewDir ($key + '.wav')
    } else {
        if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
        $base = $name
        $n = 1
        while (Test-Path -LiteralPath (Join-Path $script:VoicesDir ($name + '.wav'))) { $n++; $name = $base + '_' + $n }
        $out = Join-Path $script:VoicesDir ($name + '.wav')
    }

    $parts = @()
    foreach ($c in $use) { $parts += ((([double]$c.start).ToString('0.###', $Inv)) + '-' + (([double]$c.end).ToString('0.###', $Inv))) }
    $cutArgs = @($script:DropScript, 'cut', '--vocals', $voc, '--out', $out, '--parts', ($parts -join ','))
    $stdFile = Join-Path $dir ('cut_' + $sex + '.out')
    $errFile = Join-Path $dir ('cut_' + $sex + '.err')
    Start-Process -FilePath $script:TtsPython -ArgumentList $cutArgs -NoNewWindow -Wait -RedirectStandardOutput $stdFile -RedirectStandardError $errFile | Out-Null

    $raw2 = if (Test-Path -LiteralPath $stdFile) { [IO.File]::ReadAllText($stdFile, [Text.Encoding]::UTF8) } else { '' }
    $line2 = ''
    foreach ($l in ($raw2 -split "`r?`n")) { if ($l.Trim().StartsWith('{"ok"')) { $line2 = $l.Trim() } }
    if (-not $line2) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
        $tail = if ($err.Length -gt 300) { $err.Substring($err.Length - 300) } else { $err }
        Send-Json $res @{ ok = $false; error = ('裁不出来：' + $tail) } 500
        return
    }
    try { $m = $line2 | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '无法解析裁切结果' } 500; return }
    if ($m.ok) {
        $m | Add-Member -NotePropertyName sex -NotePropertyValue $sex -Force
        $m | Add-Member -NotePropertyName segs -NotePropertyValue $use.Count -Force
        $m | Add-Member -NotePropertyName preview -NotePropertyValue $preview -Force
        if ($preview) {
            $m | Add-Member -NotePropertyName key -NotePropertyValue $key -Force
            $m | Add-Member -NotePropertyName url -NotePropertyValue ('/vpreview/' + $key + '.wav') -Force
            Write-Host ('[人声] 试听件 ' + $label + '  ' + $m.sec + 's · ' + $use.Count + ' 段')
        } else {
            $m | Add-Member -NotePropertyName name -NotePropertyValue $name -Force
            $m | Add-Member -NotePropertyName url -NotePropertyValue ('/voices/' + [Uri]::EscapeDataString($name + '.wav')) -Force
            Write-Host ('[人声] 存好 ' + $name + '.wav  ' + $m.sec + 's · ' + $use.Count + ' 段')
        }
    }
    Send-Json $res $m
}

# 试听满意的再存进 output\voices
function Invoke-VoiceSave($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $key = ([string]$payload.key) -replace '[^A-Za-z0-9_]', ''
    if (-not $key) { Send-Json $res @{ ok = $false; error = '缺少试听编号，重新提取一次' } 400; return }
    $src = Join-Path $script:VPreviewDir ($key + '.wav')
    if (-not (Test-Path -LiteralPath $src)) { Send-Json $res @{ ok = $false; error = '这段试听已经过期，重新提取一次' } 404; return }

    $name = if ($payload.name) { ([string]$payload.name).Trim() } else { '参考人声' }
    $name = ($name -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $name) { $name = '参考人声' }
    if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
    if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
    $base = $name
    $n = 1
    while (Test-Path -LiteralPath (Join-Path $script:VoicesDir ($name + '.wav'))) { $n++; $name = $base + '_' + $n }
    $out = Join-Path $script:VoicesDir ($name + '.wav')
    Copy-Item -LiteralPath $src -Destination $out -Force

    $sec = 0.0
    try { $sec = [math]::Round(((Get-Item -LiteralPath $out).Length - 44) / 88200.0, 1) } catch { }
    Write-Host ('[人声] 存好 ' + $name + '.wav  ' + $sec + 's')
    Send-Json $res @{ ok = $true; name = $name; sec = $sec; path = $out; url = ('/voices/' + [Uri]::EscapeDataString($name + '.wav')) }
}

# 拖进来的音频直接转成参考人声：统一 44.1k 单声道 wav，最长取前 20 秒
function Invoke-VoiceImport($req, $res) {
    $name = $req.QueryString['name']
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'imported.wav' }
    try { $name = [Uri]::UnescapeDataString($name) } catch { }
    $ext = [IO.Path]::GetExtension($name)
    if ([string]::IsNullOrWhiteSpace($ext)) { $ext = '.wav' }
    $ext = ($ext -replace '[^A-Za-z0-9.]', '').ToLower()
    $base = [IO.Path]::GetFileNameWithoutExtension($name)
    $base = ($base -replace '[\\/:*?"<>|]', '_').Trim()
    if (-not $base) { $base = '导入人声' }
    if ($base.Length -gt 40) { $base = $base.Substring(0, 40) }

    $tmp = Join-Path $TempDir ('vimp_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + $ext)
    $fs = [IO.File]::Create($tmp)
    try { $req.InputStream.CopyTo($fs) } finally { $fs.Close() }
    $fi = Get-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    if (-not $fi -or $fi.Length -lt 2048) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Send-Json $res @{ ok = $false; error = '这个音频太小了，可能没内容' } 400
        return
    }
    if (-not $script:FFMPEG) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Send-Json $res @{ ok = $false; error = '没找到 ffmpeg，导不了声音' } 500
        return
    }

    if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
    $n = 1
    $pick = $base
    while (Test-Path -LiteralPath (Join-Path $script:VoicesDir ($pick + '.wav'))) { $n++; $pick = $base + '_' + $n }
    $out = Join-Path $script:VoicesDir ($pick + '.wav')

    $errFile = Join-Path $TempDir 'vimp.err'
    $nullFile = Join-Path $TempDir 'vimp.out'
    foreach ($f in @($errFile, $nullFile)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $tmp, '-vn', '-ac', '1', '-ar', '44100', '-acodec', 'pcm_s16le', '-t', '20', $out)
    try { Start-Process -FilePath $script:FFMPEG -ArgumentList $ffArgs -NoNewWindow -Wait -RedirectStandardOutput $nullFile -RedirectStandardError $errFile | Out-Null } catch { }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path -LiteralPath $out)) {
        $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) } else { '' }
        $tail = if ($err.Length -gt 200) { $err.Substring($err.Length - 200) } else { $err }
        Send-Json $res @{ ok = $false; error = ('这个音频解不开：' + $tail) } 500
        return
    }
    $sec = [math]::Round(((Get-Item -LiteralPath $out).Length - 44) / 88200.0, 1)
    Write-Host ('[人声] 导入 ' + $pick + '.wav  ' + $sec + 's')
    Send-Json $res @{ ok = $true; name = $pick; sec = $sec; url = ('/voices/' + [Uri]::EscapeDataString($pick + '.wav')) }
}

function Invoke-VoicesList($req, $res) {
    $items = @()
    if (Test-Path -LiteralPath $script:VoicesDir) {
        Get-ChildItem -LiteralPath $script:VoicesDir -Filter '*.wav' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            ForEach-Object { $items += @{ name = $_.BaseName; path = $_.FullName } }
    }
    Send-Json $res @{ ok = $true; items = $items }
}

$script:VisionPort = 8793
$script:VisionProc = $null
$script:LlamaExe = Join-Path $Base 'runtime\llama\llama-server.exe'
$script:LlmDir = 'D:\ComfyUI_1.3.7\models\LLM'

# ===== 自动发现模型：往下面这些目录里丢新的 .gguf，下拉列表会自动多一条 =====
# models\ 会递归扫；LlmDir 是 ComfyUI 的 LLM 目录；想加别的目录，往数组里加一行就行
$script:ModelScanDirs = @(
    (Join-Path $Base 'models'),
    $script:LlmDir
)
$script:ScanTime = [datetime]::MinValue
$script:ScanResult = @()
# 这些词出现在文件名里说明是配套件或图像模型，不当成对话模型
$script:ScanSkipWords = @('mmproj', 'vae', 'clip', 'text_encoder', 't5xxl', 'lora', 'control', 'ipadapter', 'esrgan', 'upscale', 'embedding', 'unet', 'diffusion')

function Get-AutoModels {
    if ($script:ScanResult -and ((Get-Date) - $script:ScanTime).TotalSeconds -lt 6) { return $script:ScanResult }
    $res = @()
    $seen = @{}
    foreach ($d in $script:ModelScanDirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $files = @(Get-ChildItem -LiteralPath $d -Recurse -File -Filter *.gguf -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) { continue }
        $mmprojs = @($files | Where-Object { $_.Name -like '*mmproj*' })
        foreach ($f in ($files | Where-Object { $_.Name -notlike '*mmproj*' })) {
            $low = $f.Name.ToLower()
            $skip = $false
            foreach ($w in $script:ScanSkipWords) { if ($low -like "*$w*") { $skip = $true; break } }
            if ($skip) { continue }
            if ($f.Length -lt 700MB) { continue }
            if ($seen.ContainsKey($f.FullName)) { continue }
            $seen[$f.FullName] = 1

            # 配视觉模块：同目录唯一就直接用，多个就挑文件名跟主模型最像的
            $mp = ''
            $same = @($mmprojs | Where-Object { $_.DirectoryName -eq $f.DirectoryName })
            if ($same.Count -eq 1) { $mp = $same[0].FullName }
            elseif ($same.Count -gt 1) {
                $best = -1
                $a = [IO.Path]::GetFileNameWithoutExtension($f.Name).ToLower()
                foreach ($c in $same) {
                    $b = [IO.Path]::GetFileNameWithoutExtension($c.Name).ToLower()
                    $n = 0; $lim = [Math]::Min($a.Length, $b.Length)
                    while ($n -lt $lim -and $a[$n] -eq $b[$n]) { $n++ }
                    if ($n -gt $best) { $best = $n; $mp = $c.FullName }
                }
            }

            $gb = [math]::Round($f.Length / 1GB, 1)
            $note = "自动发现：$($f.FullName)（$gb GB）。"
            if ($mp) { $note += '同目录有视觉模块，能识图。' } else { $note += '没有 mmproj，只能写字、不能识图。' }
            $note += '速度显存没实测过，先拿一小段试。'
            $id = 'auto_' + ($low -replace '\.gguf$', '' -replace '[^a-z0-9]+', '_')
            if ($id.Length -gt 48) { $id = $id.Substring(0, 48) }
            $nm = [IO.Path]::GetFileNameWithoutExtension($f.Name)
            if ($nm.Length -gt 30) { $nm = $nm.Substring(0, 30) + '…' }
            $res += [pscustomobject]@{
                id = $id
                name = $nm
                tag = '自动发现'
                fit = '◇ 自动发现（未实测）'
                note = $note
                model = $f.FullName
                mmproj = $mp
                think = $true; ctx = 12288; auto = $true
            }
        }
    }
    $script:ScanResult = $res
    $script:ScanTime = Get-Date
    return $res
}

function Get-VisionList {
    $list = @()
    foreach ($m in $script:VisionCatalog) { $list += $m }
    foreach ($a in (Get-AutoModels)) {
        if (-not $a.mmproj) { continue }
        if ($list | Where-Object { $_.model -eq $a.model }) { continue }
        $list += $a
    }
    return $list
}

function Get-H3List {
    $list = @()
    foreach ($m in $script:H3Catalog) { $list += $m }
    foreach ($a in (Get-AutoModels)) {
        if ($list | Where-Object { $_.model -eq $a.model }) { continue }
        $list += $a
    }
    return $list
}

# 画面模型清单。think = 该模型是思考型，请求时要关掉思考，否则 token 全花在自问自答上
$script:VisionCatalog = @(
    [pscustomobject]@{
        id = 'qwen25vl7b'; name = 'Qwen2.5-VL-7B'; tag = '最准'
        note = '默认。画面细节、景别、人物关系判断最准，每段 3-4 秒。8G 卡跑它时 ComfyUI 必须关掉。'
        model = (Join-Path $Base 'models\qwen-vl-7b\Qwen2.5-VL-7B-Q4_K_M.gguf')
        mmproj = (Join-Path $Base 'models\qwen-vl-7b\mmproj-Q8_0.gguf')
        think = $false
    },
    [pscustomobject]@{
        id = 'qwen35_4b'; name = 'Qwen3.5-4B'; tag = '快 · 准'
        note = '速度比 7B 快一截，准度接近。日常拆片首选，尤其片子长、段数多的时候。'
        model = (Join-Path $script:LlmDir 'Qwen3.5-4B-Q4_K_M.gguf')
        mmproj = (Join-Path $script:LlmDir 'Qwen3.5-4B-mmproj-BF16.gguf')
        think = $true
    },
    [pscustomobject]@{
        id = 'qwen35_4b_unc'; name = 'Qwen3.5-4B-Uncensored'; tag = '最快 · 放得开'
        note = '识别速度最快。对人物穿着、身体动作、亲密镜头的描写不回避，拍真人短剧/情感戏用它更放得开。准度略低于前两个。'
        model = (Join-Path $script:LlmDir 'Qwen3.5-4B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf')
        mmproj = (Join-Path $script:LlmDir 'mmproj-Qwen3.5-4B-Uncensored-HauhauCS-Aggressive-BF16.gguf')
        think = $true
    },
    [pscustomobject]@{
        id = 'gemma4_e4b'; name = 'Gemma-4-E4B'; tag = '最简短 · 吃显存'
        note = '输出最简短，适合只要一句话、不要形容词的场合。但权重本身就 5.9G，8G 卡跑完几乎没余量，容易和别的程序抢显存。'
        model = (Join-Path $script:LlmDir 'Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q4_K_P.gguf')
        mmproj = (Join-Path $script:LlmDir 'mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf')
        think = $true
    },
    [pscustomobject]@{
        id = 'ref2va9b'; name = 'Ref2VA-9B'; tag = '最准 · 很慢'
        note = '你本机 D:\下载\9B 那个：7.2G 权重 + 0.6G 视觉模块。画面判断最细，但一条镜头要 20-30 秒，一分钟的片子二三十段就得十几分钟，显存贴满 8G。只在成片要拿去交付时才用，用前先关 ComfyUI。'
        model = 'D:\下载\9B\app\ref2va-9b-Q6_K.gguf'
        mmproj = 'D:\下载\9B\app\mmproj-ref2va-9b-Q8_0.gguf'
        exe = 'D:\下载\9B\app\llama-server.exe'
        workdir = 'D:\下载\9B\app'
        think = $true; bare = $true
    }
)

$script:VisionModelId = 'qwen25vl7b'
$script:VisionModel = ''
$script:VisionMmproj = ''
$script:VisionThink = $false
$script:VisionExe = $script:LlamaExe
$script:VisionWorkDir = (Join-Path $Base 'runtime\llama')
$script:VisionBare = $false
$script:CfgFile = Join-Path $Base 'config.json'

function Get-VisionEntry([string]$id) {
    foreach ($m in (Get-VisionList)) { if ($m.id -eq $id) { return $m } }
    return $null
}

function Save-AppConfig {
    try {
        $o = @{ visionModel = $script:VisionModelId }
        [IO.File]::WriteAllText($script:CfgFile, ($o | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    }
    catch { }
}

function Resolve-VisionModel {
    $all = @(Get-VisionList)
    $e = $null
    foreach ($m in $all) { if ($m.id -eq $script:VisionModelId) { $e = $m; break } }
    if (-not $e) { $e = $all[0]; $script:VisionModelId = $e.id }
    if (-not ((Test-Path -LiteralPath $e.model) -and (Test-Path -LiteralPath $e.mmproj))) {
        foreach ($c in $all) {
            if ((Test-Path -LiteralPath $c.model) -and (Test-Path -LiteralPath $c.mmproj)) { $e = $c; $script:VisionModelId = $c.id; break }
        }
    }
    $script:VisionModel = $e.model
    $script:VisionMmproj = $e.mmproj
    $script:VisionThink = [bool]$e.think
    $script:VisionExe = if ($e.exe) { [string]$e.exe } else { $script:LlamaExe }
    $script:VisionWorkDir = if ($e.workdir) { [string]$e.workdir } else { (Join-Path $Base 'runtime\llama') }
    $script:VisionBare = [bool]$e.bare
    return $e
}

if (Test-Path -LiteralPath $script:CfgFile) {
    try {
        $cfg = Get-Content -LiteralPath $script:CfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.visionModel) { $script:VisionModelId = [string]$cfg.visionModel }
    }
    catch { }
}
[void](Resolve-VisionModel)

function Test-Vision([int]$Timeout = 3) {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:VisionPort)/health" -TimeoutSec $Timeout -ErrorAction Stop
        return ($r.status -eq 'ok')
    }
    catch { return $false }
}

function Stop-VisionServer {
    if ($script:VisionProc -and -not $script:VisionProc.HasExited) {
        try { $script:VisionProc.Kill(); $script:VisionProc.WaitForExit(3000) } catch { }
    }
    Get-Process 'llama-server' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $script:VisionProc = $null
}

function Start-VisionServer {
    $exe = if ($script:VisionExe) { $script:VisionExe } else { $script:LlamaExe }
    $wd = if ($script:VisionWorkDir) { $script:VisionWorkDir } else { (Join-Path $Base 'runtime\llama') }
    if (-not (Test-Path -LiteralPath $exe)) { return 'noexe' }
    if (-not (Test-Path -LiteralPath $script:VisionModel)) { return 'nomodel' }
    if (-not (Test-Path -LiteralPath $script:VisionMmproj)) { return 'nommproj' }

    if (Test-Vision 3) { return 'ok' }

    Stop-WhisperServer

    $outLog = Join-Path $TempDir 'vision.log'
    $errLog = Join-Path $TempDir 'vision.err.log'
    Write-Host '[画面] 启动视觉模型（首次加载约 15 秒，第一张图还要编译约 30 秒）…'
    $argList = @(
        '-m', $script:VisionModel,
        '--mmproj', $script:VisionMmproj,
        '--host', '127.0.0.1', '--port', "$($script:VisionPort)",
        '-ngl', '99', '-c', '4096', '-np', '1',
        '--no-warmup', '-t', '6'
    )
    if ($script:VisionBare) {
        $argList += @('-fa', 'on')
    }
    else {
        $argList += @('--image-min-tokens', '320', '--image-max-tokens', '640')
    }
    try {
        $script:VisionProc = Start-Process -FilePath $exe `
            -ArgumentList $argList `
            -WorkingDirectory $wd `
            -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    }
    catch {
        Write-Host ('[画面] 启动失败: ' + $_.Exception.Message) -ForegroundColor Yellow
        return 'startfail'
    }

    for ($i = 0; $i -lt 200; $i++) {
        Start-Sleep -Milliseconds 1500
        if ($script:VisionProc.HasExited) {
            $tail = if (Test-Path -LiteralPath $errLog) { (Get-Content -LiteralPath $errLog -Tail 4 -ErrorAction SilentlyContinue) -join ' | ' } else { '' }
            Write-Host ('[画面] 进程退出：' + $tail) -ForegroundColor Yellow
            return 'exit'
        }
        if (Test-Vision 2) {
            Write-Host '[画面] 模型就绪'
            return 'ok'
        }
    }
    return 'timeout'
}

function Invoke-VisionDescribe([string[]]$framePaths, [string]$span = '') {
    $n = $framePaths.Count

    if ($n -ge 3) {
        $ctx = if ($span) {
            "你看的是视频 $span 这一段的三帧，按时间顺序：第1张＝这段开头，第2张＝中间，第3张＝结尾。如果这期间画面换了场景或主体，要写清先是什么、后是什么。"
        } else {
            '你看的是同一个镜头的三帧，按时间顺序：第1张＝镜头开头，第2张＝中间，第3张＝结尾。'
        }
        $instruction = @"
$ctx
请说清这段时间里发生了什么变化。
严格只输出一个 JSON 对象，不要解释、不要代码块，字段如下：
{"shot":"景别，只能从 大远景/远景/全景/中景/近景/特写/大特写 里选一个；这期间景别有变化就写 如 中景→特写","subject":"画面主体是谁、在做什么，20字内；有几个人就写几个，前景被虚化的人也要算","action":"这段时间里发生了什么：人物动作怎么走、位置怎么移、什么出现或消失、表情怎么变，40字内","camera":"镜头运动，只能从 固定/推/拉/摇/移/跟/升降 里选一个，判断不了就写 固定","env":"场景环境，15字内","light":"光线与色调，有变化就写出来，20字内","mood":"情绪氛围，10字内","desc":"一句连贯的中文，把整个过程按时间顺序写成一句话，60字内。绝对不要写成“第1张…第2张…第3张…”这种罗列，也不要以“画面中”开头"}
看不清的动作不要编，写“看不清”。
"@
    }
    elseif ($n -eq 2) {
        $instruction = @'
你看的是同一个镜头的两帧，按时间顺序：第1张＝开头，第2张＝结尾。
严格只输出一个 JSON 对象，不要解释、不要代码块，字段如下：
{"shot":"景别，只能从 大远景/远景/全景/中景/近景/特写/大特写 里选一个","subject":"画面主体是谁、在做什么，20字内","action":"这两帧之间发生了什么变化，30字内","camera":"镜头运动，只能从 固定/推/拉/摇/移/跟/升降 里选一个，判断不了就写 固定","env":"场景环境，15字内","light":"光线与色调，15字内","mood":"情绪氛围，10字内","desc":"一句完整的中文，把动作过程写进去，50字内，不要以“画面中”开头"}
看不清的动作不要编，写“看不清”。
'@
    }
    else {
        $instruction = @'
你是影视分镜师。看这一帧画面，为分镜表填写描述。
严格只输出一个 JSON 对象，不要任何解释、不要代码块，字段如下：
{"shot":"景别，只能从 大远景/远景/全景/中景/近景/特写/大特写 里选一个","subject":"画面主体是谁、在做什么，20字内；有几个人就写几个，前景被虚化的人也要算进去","action":"这个瞬间在发生什么，20字内","camera":"判断不了就写 固定","env":"场景环境，15字内","light":"光线与色调，15字内","mood":"情绪氛围，10字内","desc":"一句完整的中文画面描述，40字内，要交代人物在画面的位置（左/中/右、前景/背景）和衣着，不要以“画面中”开头"}
看不清的动作不要编，就写“看不清动作”。
'@
    }

    $content = New-Object System.Collections.Generic.List[object]
    $content.Add(@{ type = 'text'; text = $instruction })
    $idx = 0
    foreach ($fp in $framePaths) {
        $idx++
        if (-not (Test-Path -LiteralPath $fp)) { continue }
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($fp))
        if ($n -gt 1) {
            $content.Add(@{ type = 'text'; text = ('第' + $idx + '张：') })
        }
        $content.Add(@{ type = 'image_url'; image_url = @{ url = ('data:image/jpeg;base64,' + $b64) } })
    }
    if ($idx -eq 0) { return $null }

    $payload = @{
        model       = 'qwen-vl'
        max_tokens  = 400
        temperature = 0.15
        messages    = @(@{ role = 'user'; content = $content.ToArray() })
    }
    if ($script:VisionThink) { $payload['chat_template_kwargs'] = @{ enable_thinking = $false } }
    $payload = $payload | ConvertTo-Json -Depth 10 -Compress

    $raw = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:VisionPort)/v1/chat/completions" `
        -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payload)) `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec 300

    $text = ''
    try { $text = $raw.choices[0].message.content } catch { }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }

    $clean = $text.Trim()
    $clean = $clean -replace '```json', '' -replace '```', ''
    $s = $clean.IndexOf('{'); $e = $clean.LastIndexOf('}')
    if ($s -ge 0 -and $e -gt $s) { $clean = $clean.Substring($s, $e - $s + 1) }

    $obj = $null
    try { $obj = $clean | ConvertFrom-Json } catch { }
    if (-not $obj) {
        return [pscustomobject]@{ shot = ''; subject = ''; action = ''; camera = ''; env = ''; light = ''; mood = ''; desc = ($text.Trim() -replace "`r|`n", ' ') }
    }

    return [pscustomobject]@{
        shot    = [string]$obj.shot
        subject = [string]$obj.subject
        action  = [string]$obj.action
        camera  = [string]$obj.camera
        env     = [string]$obj.env
        light   = [string]$obj.light
        mood    = [string]$obj.mood
        desc    = [string]$obj.desc
    }
}

function Invoke-Describe($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $payload = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $names = New-Object System.Collections.Generic.List[string]
    $rawList = @()
    if ($payload.frames) { $rawList = @($payload.frames) }
    elseif ($payload.frame) { $rawList = @($payload.frame) }

    foreach ($f in $rawList) {
        $raw = ([string]$f) -split '\?' | Select-Object -First 1
        $nm = [IO.Path]::GetFileName($raw)
        if (-not $nm) { continue }
        $nm = $nm -replace '[^\w\-.]', ''
        if (Test-Path -LiteralPath (Join-Path $FramesDir $nm)) { $names.Add($nm) }
        if ($names.Count -ge 3) { break }
    }
    if ($names.Count -eq 0) { Send-Json $res @{ ok = $false; error = '帧图不存在，请重新拆解' } 404; return }

    $framePaths = @($names | ForEach-Object { Join-Path $FramesDir $_ })
    $spanText = if ($payload.span) { [string]$payload.span } else { '' }

    $st = Start-VisionServer
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '视觉运行时没装好，请确认 runtime\llama 目录里有 llama-server.exe' }
            'nomodel' { '视觉模型文件缺失，请确认 models\qwen-vl-7b 目录完整' }
            'nommproj' { '视觉模型的图像模块缺失（mmproj 文件）' }
            'exit' { '视觉模型启动后立刻退出，多半是显存不够。先关掉 ComfyUI 再试' }
            'timeout' { '视觉模型加载超时，可能显存不足' }
            default { '视觉模型启动失败' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $d = Invoke-VisionDescribe $framePaths $spanText }
    catch {
        Send-Json $res @{ ok = $false; error = ('识别失败：' + $_.Exception.Message) } 500
        return
    }
    $sw.Stop()
    if (-not $d) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    Send-Json $res @{
        ok = $true; frame = $names[0]; frameCount = $framePaths.Count
        shot = $d.shot; subject = $d.subject; action = $d.action; camera = $d.camera
        env = $d.env; light = $d.light; mood = $d.mood; desc = $d.desc
        elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

function Invoke-ModelText([string]$promptText, [int]$maxTokens = 700) {
    $payload = @{
        model       = 'qwen-vl'
        max_tokens  = $maxTokens
        temperature = 0.3
        messages    = @(@{ role = 'user'; content = $promptText })
    }
    if ($script:VisionThink) { $payload['chat_template_kwargs'] = @{ enable_thinking = $false } }
    $payload = $payload | ConvertTo-Json -Depth 6 -Compress

    $raw = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:VisionPort)/v1/chat/completions" `
        -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($payload)) `
        -ContentType 'application/json; charset=utf-8' -TimeoutSec 300
    return [string]$raw.choices[0].message.content
}

function Invoke-SetVisionModel($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $e = Get-VisionEntry ([string]$p.id)
    if (-not $e) { Send-Json $res @{ ok = $false; error = '没有这个模型' } 400; return }
    if (-not ((Test-Path -LiteralPath $e.model) -and (Test-Path -LiteralPath $e.mmproj))) {
        Send-Json $res @{ ok = $false; error = ('模型文件缺失：' + (Split-Path $e.model -Leaf)) } 400
        return
    }

    $script:VisionModelId = $e.id
    [void](Resolve-VisionModel)
    Save-AppConfig
    Stop-VisionServer
    Write-Host ('[画面] 已切换模型：' + $e.name) -ForegroundColor Cyan
    Send-Json $res @{ ok = $true; id = $e.id; name = $e.name; note = $e.note }
}

function Invoke-ScriptOpt($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $s = $p.shot
    if (-not $s) { Send-Json $res @{ ok = $false; error = '缺少段落数据' } 400; return }

    $st = Start-VisionServer
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '视觉运行时没装好' }
            'nomodel' { '模型文件缺失' }
            'nommproj' { '模型的图像模块缺失' }
            'exit' { '模型启动后立刻退出，多半是显存不够' }
            'timeout' { '模型加载超时' }
            default { '模型没起来' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    $map = @{
        visual   = '画面具体化：补位置（画面左/右、前景/背景、离地标多远）、朝向、光线方向与软硬、材质；删掉「很有氛围」「科技感十足」「充满张力」这类空话'
        camera   = '镜头语言：景别选准、运镜要有动机，景别越紧动得越少；固定机位若无理由可改成有目的的推或移，但不要为了动而动'
        acting   = '表演细节：不写情绪写行为，写手在干嘛、眼睛先到还是头先转、呼吸和重心；一段里 2-3 次动作转换，能量不够就换个出口漏出来，不要整句删掉'
        rhythm   = '节奏与钩子：删掉原地打转、重复的句子，段尾留一个没做完的动作或悬念，让人想接着看下一段'
        dialogue = '台词口语化：只调措辞让它像人真会说的话，不改意思、不改信息、不加语气词'
    }
    $dirLines = @()
    foreach ($d in @($p.dirs)) {
        $k = [string]$d
        if ($map.ContainsKey($k)) { $dirLines += ('· ' + $map[$k]) }
    }
    if ($dirLines.Count -eq 0) { $dirLines += ('· ' + $map['visual']) }
    $dirText = $dirLines -join "`r`n"

    $levelText = switch ([string]$p.level) {
        'light' { '轻。只删空话、顺语序、修病句。一条新细节都不许加（不补光位、不补动作、不补位置、不补情绪），长度不超过原句。改错了比不改更糟。' }
        'heavy' { '重。允许整句重写，补足镜头语言和表演细节，可以比原文长一半。但不许新增原文没有的人、物、地点、颜色。' }
        default { '中。允许补 1-2 个具体细节（光线、手部动作、位置），允许拆长句，长度最多比原文多四成。' }
    }

    $shotName = if ($s.shot) { [string]$s.shot } else { '未标' }
    $camName = if ($s.camera) { [string]$s.camera } else { '固定' }
    $sceneT = if ($s.scene) { [string]$s.scene } else { '（空）' }
    $actT = if ($s.action) { [string]$s.action } else { '（空）' }
    $dlgT = if ($s.dialogue) { [string]$s.dialogue } else { '（无）' }

    $prompt = @"
你是影视分镜师兼导演。下面是一条视频里某一段的拆解记录，请把它改写成视频生成模型能直接执行的描述。

【原作】
景别：$shotName
运镜：$camName
画面：$sceneT
动作：$actT
台词：$dlgT

【这次要改的方向】
$dirText

【力度】
$levelText

【铁律，违反任何一条都算失败】
1. 不许新增画面里没有的人、物体、地点、颜色、文字
2. 不许删掉原有信息，不许改变谁在做什么
3. 台词一个字都不改，你也不用输出台词
4. 只写这一段里看得见的东西，不写上一段也不写下段
5. 写动词不写形容词，不写「很有氛围」「科技感十足」这类空话
6. 方位写 画面左、画面右、前景、背景，不写「在他左边」
7. 景别和运镜必须原样照抄上面的值，不许改。只有原值是「未标」「待定」或空的时候，才允许补一个
8. 要补的话，景别只能从 大远景、远景、全景、中景、近景、特写、大特写 里选一个；运镜只能从 固定、推、拉、摇、移、跟、升降 里选一个
9. 动作正向表述，不写「不要」「别」「不能」开头的句子
10. 一段里最多三个动作，按先后顺序写
11. 原句里的空话（很有氛围、科技感十足、充满张力、画面感很强）直接删掉，不要换成另一句空话

只输出一个 JSON 对象，不要解释、不要代码块：
{"shot":"景别","camera":"运镜","scene":"改写后的画面描述，40 到 70 字","action":"改写后的动作，25 到 40 字","note":"这一处改了什么，12 字以内"}
"@

    try { $text = Invoke-ModelText $prompt 500 } catch {
        Send-Json $res @{ ok = $false; error = ('模型调用失败：' + $_.Exception.Message) } 500
        return
    }
    if ([string]::IsNullOrWhiteSpace($text)) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    $clean = $text.Trim() -replace '```json', '' -replace '```', ''
    $a = $clean.IndexOf('{'); $b = $clean.LastIndexOf('}')
    if ($a -ge 0 -and $b -gt $a) { $clean = $clean.Substring($a, $b - $a + 1) }

    $obj = $null
    try { $obj = $clean | ConvertFrom-Json } catch { }
    if (-not $obj) {
        Send-Json $res @{ ok = $false; error = '模型返回不是合法格式，这段保留原样' } 500
        return
    }

    $newScene = [string]$obj.scene
    if ([string]::IsNullOrWhiteSpace($newScene)) { $newScene = $sceneT }
    $newAct = [string]$obj.action
    if ([string]::IsNullOrWhiteSpace($newAct)) { $newAct = $actT }

    # 景别/运镜锁定：原本有值就一律用原值，模型改的一律不采纳
    $lockShot = ($shotName -and $shotName -ne '未标' -and $shotName -ne '待定' -and $shotName -ne '景别待定')
    $finalShot = if ($lockShot) { $shotName } elseif ($obj.shot) { [string]$obj.shot } else { $shotName }
    $lockCam = ($camName -and $camName -ne '未标' -and $camName -ne '待定')
    $finalCam = if ($lockCam) { $camName } elseif ($obj.camera) { [string]$obj.camera } else { $camName }

    Send-Json $res @{
        ok = $true
        shot = $finalShot
        camera = $finalCam
        scene = $newScene.Trim()
        action = $newAct.Trim()
        note = if ($obj.note) { [string]$obj.note } else { '' }
    }
}

function Test-DupSentence([string]$a, [string]$b) {
    if (-not $a -or -not $b) { return $true }
    $an = $a.TrimEnd('。', '，', '、', '.', '!', '！')
    $bn = $b.TrimEnd('。', '，', '、', '.', '!', '！')
    if ($an -eq $bn) { return $true }
    $n = [Math]::Min(10, $an.Length)
    if ($n -ge 4 -and $bn.Contains($an.Substring(0, $n))) { return $true }
    $m = [Math]::Min(10, $bn.Length)
    if ($m -ge 4 -and $an.Contains($bn.Substring(0, $m))) { return $true }
    return $false
}

# ==================== H3 提示词工坊 ====================
# 把「资产图 + 声音参考 + 自由提示词」重写成 MiniMax H3 官方六段式提示词。
# 写作规范来自 Ref2VA 改写器内置的 VIDEO_PROMPT_WRITING_GUIDE_ref_en.md，已复制到 app\guides\h3_ref.md。
$script:H3Port = 8795
$script:H3Proc = $null
$script:H3ModelId = 'qwen35_4b'
$script:H3Model = ''
$script:H3Mmproj = ''
$script:H3Think = $false
$script:H3Exe = $script:LlamaExe
$script:H3WorkDir = Join-Path $Base 'runtime\llama'
$script:H3Bare = $false
$script:H3CtxUse = 12288
$script:H3RunningModel = ''
$script:H3RunningCtx = 0
$script:H3Guide = Join-Path $AppDir 'guides\h3_ref.md'
$script:H3RefDir = Join-Path $Work 'h3refs'
if (-not (Test-Path -LiteralPath $script:H3RefDir)) { [void](New-Item -ItemType Directory -Path $script:H3RefDir -Force) }

# h3fit = 在 8G 显存上写六段式提示词的适用程度；ctx = 这台机器上能开到的上下文
$script:H3Catalog = @(
    [pscustomobject]@{
        id = 'qwen35_4b'; name = 'Qwen3.5-4B'; fit = '★★★★ 推荐'
        note = '4.5G 权重，开 12288 上下文实测占 5.6G，8G 卡稳跑。六段结构完整，台词和镜头能落到具体段落。写 H3 提示词首选。'
        model = (Join-Path $script:LlmDir 'Qwen3.5-4B-Q4_K_M.gguf')
        mmproj = (Join-Path $script:LlmDir 'Qwen3.5-4B-mmproj-BF16.gguf')
        think = $true; ctx = 12288
    },
    [pscustomobject]@{
        id = 'ref2va9b'; name = 'Ref2VA-9B（你本机的）'; fit = '★★★★★ 质量 / ★★ 速度'
        note = 'D:\下载\9B 那个：7.2G 权重 + 0.6G 视觉模块，能识图。8G 卡显存贴满（实测 7.8G/8G），一段三百字约 22-31 秒，是 4B 的两倍多，不急着出稿就别选。写 H3 六段和打斗用词最准、细节最足，属于「偶尔用一次做高质量」；但更爱自己加东西（空镜塞人、编道具、写画幅），程序已经兜底清洗。用前先关 ComfyUI。'
        model = 'D:\下载\9B\app\ref2va-9b-Q6_K.gguf'
        mmproj = 'D:\下载\9B\app\mmproj-ref2va-9b-Q8_0.gguf'
        exe = 'D:\下载\9B\app\llama-server.exe'
        workdir = 'D:\下载\9B\app'
        think = $true; ctx = 12288; bare = $true
    },
    [pscustomobject]@{
        id = 'qwen35_4b_unc'; name = 'Qwen3.5-4B-Uncensored'; fit = '★★★☆ 可用'
        note = '同尺寸同显存，写作更放得开，古装、情感、亲密戏不会被过滤。结构没上面那个稳，偶尔会自作主张加旁白。'
        model = (Join-Path $script:LlmDir 'Qwen3.5-4B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf')
        mmproj = (Join-Path $script:LlmDir 'mmproj-Qwen3.5-4B-Uncensored-HauhauCS-Aggressive-BF16.gguf')
        think = $true; ctx = 12288
    },
    [pscustomobject]@{
        id = 'qwen25vl7b'; name = 'Qwen2.5-VL-7B'; fit = '★★☆ 勉强'
        note = '看画面、认人物关系最准，但 6.4G 权重只能开 8192 上下文。剧本长、参考图多的时候容易写到一半被截断。'
        model = (Join-Path $Base 'models\qwen-vl-7b\Qwen2.5-VL-7B-Q4_K_M.gguf')
        mmproj = (Join-Path $Base 'models\qwen-vl-7b\mmproj-Q8_0.gguf')
        think = $false; ctx = 8192
    },
    [pscustomobject]@{
        id = 'gemma4_e4b'; name = 'Gemma-4-E4B'; fit = '★★ 不推荐'
        note = '5.4G 权重，输出最短。只适合要骨架不要细节，写完整六段常断在中间。'
        model = (Join-Path $script:LlmDir 'Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-Q4_K_P.gguf')
        mmproj = (Join-Path $script:LlmDir 'mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf')
        think = $true; ctx = 8192
    }
)

function Get-H3Entry([string]$id) {
    foreach ($m in (Get-H3List)) { if ($m.id -eq $id) { return $m } }
    return $null
}

# 写作规范目录：两套，输出结构不一样，前端可以自己选
$script:GuideCatalog = @(
    [pscustomobject]@{
        id = 'official'; name = '官方六段式'; tag = '信息最全'
        note = '主体定义 / 摘要 / 保留分析 / 逐镜描述 / 环境声 / 配乐。每条例参考单独分析保留程度，适合先把片子想清楚再送去生成。'
        file = (Join-Path $AppDir 'guides\h3_ref.md')
        intro = 'Follow the guide below and return only its six sections in order, with plain-text headers on separate lines and no Markdown fences.'
        sections = @('subject_definitions', 'summary', 'retention_analysis', 'detailed_description', 'overall_soundscape', 'non_diegetic_music')
    },
    [pscustomobject]@{
        id = 'r2v10eros'; name = '10Eros 多参考（R2V 四段）'; tag = '最贴节点'
        note = '首行逐张声明参考用途和保留标记，然后 integrated_multimodal_description / overall_soundscape / non_diegetic_music。段落少、省 token，直接贴进 H3 节点就能跑。'
        file = (Join-Path $AppDir 'guides\h3_10eros_r2v.md')
        intro = 'Follow the guide below. Output exactly the R2V structure it defines: the first line is the per-reference role declaration with preservation markers, one clause per supplied reference (<Picture N>, <Video N>, <Audio N>) and no header on that line; then one blank line; then integrated_multimodal_description:, overall_soundscape:, non_diegetic_music:. Plain-text headers on separate lines, no Markdown fences, no extra sections. English body, dialogue kept in its original language.'
        sections = @('integrated_multimodal_description', 'overall_soundscape', 'non_diegetic_music')
    },
    [pscustomobject]@{
        id = 'chain'; name = '无限接龙（长镜分段）'; tag = '可直接粘节点'
        note = '切成若干段 5~15 秒的长镜，每段首行声明 + integrated_multimodal_description / overall_soundscape / non_diegetic_music，段间用独占一行的 --- 分隔。台词不跨段切，长台词自动拉长或按气口拆。'
        file = (Join-Path $AppDir 'guides\h3_chain.md')
        intro = 'Follow the guide below and produce the chained long-take script it defines: several segments, each starting with a one-line reference declaration, then integrated_multimodal_description:, overall_soundscape:, non_diegetic_music:, and consecutive segments separated by a line that contains only three hyphens. Plain text, no Markdown fences. English body, dialogue kept in its original language.'
        sections = @('integrated_multimodal_description', 'overall_soundscape', 'non_diegetic_music')
    }
    [pscustomobject]@{
        id = 'jm'; name = '即梦 Seedance（中文三段）'; tag = '出片直接粘'
        note = '正向 / 负面 / 参数三段，全中文。正向按主体・构图・光线・镜头・画质分行，多镜用【镜头1｜0-5秒】标记；负面分四层写词组；参数表带比例、帧率、单镜时长。打斗节奏按 0.5s / 1-1.5s 两档定。'
        file = (Join-Path $AppDir 'guides\jm_seedance.md')
        intro = '按下面的《即梦 Seedance 2.0 Mini 提示词规范》输出，全部用中文。输出正好三段：第一段是正向提示词，按 主体 / 构图 / 光线 / 镜头 / 画质 五行写，表情接在主体那一行末尾；第二段是负面提示词，分四层，每层一行；第三段是镜头/时长/帧率参数表。三段之间空一行，段前不要加说明文字，不要输出规范本身的条文，不要用代码块包起来。'
        sections = @()
    }
)
$script:GuideId = 'official'

function Get-GuideEntry([string]$id) {
    foreach ($g in $script:GuideCatalog) { if ($g.id -eq $id) { return $g } }
    return $script:GuideCatalog[0]
}

function Resolve-H3Model {
    $all = @(Get-H3List)
    $e = $null
    foreach ($m in $all) { if ($m.id -eq $script:H3ModelId) { $e = $m; break } }
    if (-not $e) { $e = $all[0]; $script:H3ModelId = $e.id }
    if (-not (Test-Path -LiteralPath $e.model)) {
        foreach ($c in $all) {
            if (Test-Path -LiteralPath $c.model) { $e = $c; $script:H3ModelId = $c.id; break }
        }
    }
    $script:H3Model = $e.model
    $script:H3Mmproj = $e.mmproj
    $script:H3Think = [bool]$e.think
    $script:H3CtxUse = [int]$e.ctx
    $script:H3Exe = if ($e.exe) { [string]$e.exe } else { $script:LlamaExe }
    $script:H3WorkDir = if ($e.workdir) { [string]$e.workdir } else { (Join-Path $Base 'runtime\llama') }
    $script:H3Bare = [bool]$e.bare
    return $e
}
[void](Resolve-H3Model)

function Test-H3([int]$Timeout = 3) {
    try {
        $r = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:H3Port)/health" -TimeoutSec $Timeout -ErrorAction Stop
        return ($r.status -eq 'ok')
    }
    catch { return $false }
}

function Stop-H3Server {
    if ($script:H3Proc -and -not $script:H3Proc.HasExited) {
        try { $script:H3Proc.Kill(); $script:H3Proc.WaitForExit(3000) } catch { }
    }
    $script:H3Proc = $null
    $script:H3RunningModel = ''
    $script:H3RunningCtx = 0
}

function Start-H3Server {
    if (-not (Test-Path -LiteralPath $script:H3Exe)) { return 'noexe' }
    if (-not (Test-Path -LiteralPath $script:H3Model)) { return 'nomodel' }
    if ($script:H3Mmproj -and -not (Test-Path -LiteralPath $script:H3Mmproj)) { return 'nommproj' }

    if ((Test-H3 3) -and $script:H3RunningModel -eq $script:H3ModelId -and $script:H3RunningCtx -eq $script:H3CtxUse) { return 'ok' }

    # 8G 显存一次只放得下一个模型，先把画面模型让出来
    Stop-VisionServer
    Stop-H3Server

    $outLog = Join-Path $TempDir 'h3.log'
    $errLog = Join-Path $TempDir 'h3.err.log'
    Write-Host '[H3] 正在加载写作模型（约 15 秒）…'
    $argList = @('-m', $script:H3Model)
    if ($script:H3Mmproj) { $argList += @('--mmproj', $script:H3Mmproj) }
    $argList += @(
        '--host', '127.0.0.1', '--port', "$($script:H3Port)",
        '-ngl', '99', '-c', "$($script:H3CtxUse)", '-np', '1',
        '-ctk', 'q8_0', '-ctv', 'q8_0',
        '--no-warmup', '-t', '6'
    )
    if ($script:H3Bare) {
        # 9B 自带较新的 llama-server：开 flash-attn、关掉 MTP 投机（8G 卡留不出显存给 draft）
        $argList += @('-fa', 'on')
    }
    else {
        $argList += @('--image-min-tokens', '320', '--image-max-tokens', '640')
    }
    try {
        $script:H3Proc = Start-Process -FilePath $script:H3Exe `
            -ArgumentList $argList `
            -WorkingDirectory $script:H3WorkDir `
            -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    }
    catch {
        Write-Host ('[H3] 启动失败: ' + $_.Exception.Message) -ForegroundColor Yellow
        return 'startfail'
    }

    for ($i = 0; $i -lt 200; $i++) {
        Start-Sleep -Milliseconds 1500
        if ($script:H3Proc.HasExited) {
            $tail = if (Test-Path -LiteralPath $errLog) { (Get-Content -LiteralPath $errLog -Tail 4 -ErrorAction SilentlyContinue) -join ' | ' } else { '' }
            Write-Host ('[H3] 进程退出：' + $tail) -ForegroundColor Yellow
            return 'exit'
        }
        if (Test-H3 2) {
            $script:H3RunningModel = $script:H3ModelId
            $script:H3RunningCtx = $script:H3CtxUse
            Write-Host '[H3] 写作模型就绪'
            return 'ok'
        }
    }
    return 'timeout'
}

function Resolve-H3Asset([string]$n) {
    if ([string]::IsNullOrWhiteSpace($n)) { return $null }
    $n = [IO.Path]::GetFileName($n)
    if (-not $n) { return $null }
    foreach ($d in @($script:H3RefDir, $FramesDir, $MediaDir)) {
        $p = Join-Path $d $n
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

# 兜底清洗：4B 偶尔会写出根本没提供的参考标签，不处理会让下游 H3 直接报「素材未提供」
# 中文角色称呼转成英文指代，避免 4B 在正文里把男女写反
function Get-WhoEnglish([string]$w) {
    if ([string]::IsNullOrWhiteSpace($w)) { return '' }
    if ($w -match '女主|女一|女孩子|女人|妈妈|姐姐|妹妹') { return 'the woman' }
    if ($w -match '男主|男一|男孩子|男人|爸爸|哥哥|弟弟') { return 'the man' }
    if ($w -match '女配|女二') { return 'the supporting woman' }
    if ($w -match '男配|男二') { return 'the supporting man' }
    return ''
}

function Clear-PhantomRefs([string]$text, [int]$nImg, [int]$nVid, [int]$nAud, [string[]]$sections) {
    if ($nImg -gt 0 -and $nVid -gt 0 -and $nAud -gt 0) { return $text }
    $pat = @()
    if ($nImg -eq 0) { $pat += '<Picture \d+>' }
    if ($nVid -eq 0) { $pat += '<Video \d+>' }
    if ($nAud -eq 0) { $pat += '<Audio \d+>' }
    if ($pat.Count -eq 0) { return $text }
    $rx = [regex]::new(($pat -join '|'))
    if (-not $sections -or $sections.Count -eq 0) { $sections = @('subject_definitions', 'summary', 'retention_analysis', 'detailed_description', 'overall_soundscape', 'non_diegetic_music') }
    $namePat = ($sections | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $headRx = [regex]::new('^\s*(' + $namePat + ')\s*:?\s*$', 'IgnoreCase')

    $out = New-Object System.Collections.Generic.List[string]
    $cur = ''
    foreach ($ln in ($text -split "`r?`n")) {
        $hm = $headRx.Match($ln)
        if ($hm.Success) {
            $cur = $hm.Groups[1].Value.ToLower()
            $out.Add($ln)
            continue
        }
        if (-not $rx.IsMatch($ln)) { $out.Add($ln); continue }

        # 列表类段落一行一条，整行丢掉；叙述段落按句丢，保住上下文
        if ($cur -eq 'subject_definitions' -or $cur -eq 'retention_analysis') { continue }

        $keep = @()
        foreach ($sent in [regex]::Split($ln, '(?<=[。！？])\s*|(?<=[.!?])\s+')) {
            $s2 = $sent.Trim()
            if (-not $s2) { continue }
            if ($rx.IsMatch($s2)) { continue }
            $keep += $s2
        }
        if ($keep.Count) {
            $cn = ($keep -join '') -match '[\u3400-\u9fff]'
            $out.Add($(if ($cn) { $keep -join '' } else { $keep -join ' ' }))
        }
    }
    return ($out -join "`n")
}

function Format-Tc([double]$s) {
    if ($s -lt 0) { $s = 0 }
    $ts = [TimeSpan]::FromSeconds($s)
    return ('00:' + $ts.Seconds.ToString('00') + '.' + $ts.Milliseconds.ToString('000'))
}

function Split-DialogueLine([string]$line, [int]$caps) {
    # 先按标点切，能凑满一段就在标点处断，绝不从句中间劈
    $pieces = [regex]::Split($line, '(?<=[，。！？；、,.!?;—…])')
    $out = New-Object System.Collections.Generic.List[string]
    $cur = ''
    foreach ($p in $pieces) {
        if (-not $p) { continue }
        if ($cur -and (($cur.Length + $p.Length) -gt $caps)) { $out.Add($cur); $cur = $p }
        else { $cur = $cur + $p }
    }
    if ($cur) { $out.Add($cur) }
    # 整句没有标点的，只能按字数硬切
    $fin = New-Object System.Collections.Generic.List[string]
    foreach ($c in $out) {
        if ($c.Length -le $caps) { $fin.Add($c); continue }
        $i = 0
        while ($i -lt $c.Length) {
            $take = [Math]::Min($caps, $c.Length - $i)
            $fin.Add($c.Substring($i, $take)); $i += $take
        }
    }
    return $fin.ToArray()
}

function Get-DialogueFit([string]$text, [double]$ps, [int]$maxLines = 14) {
    # 4.5 字/秒是硬上限，按它算每段能装多少字
    $caps = [int][Math]::Floor($ps * 4.5)
    $res = @()
    $seen = @{}
    $n = 0
    foreach ($m in [regex]::Matches($text, '[「“"]([^」”"\r\n]{2,160})[」”"]')) {
        $line = $m.Groups[1].Value.Trim()
        if (-not $line) { continue }
        if ($seen.ContainsKey($line)) { continue }
        $seen[$line] = 1
        $n++
        if ($n -gt $maxLines) { break }
        $len = $line.Length
        $need = [Math]::Round($len / 4.5, 1)
        $fits = ($len -le $caps)
        $parts = @()
        if (-not $fits) { $parts = @(Split-DialogueLine $line $caps) }
        $res += [pscustomobject]@{
            line = $line; chars = $len; need = $need; fits = $fits; parts = $parts
            latest = [Math]::Max(0, [Math]::Round($ps - $need - 0.3, 1))
        }
    }
    return $res
}

function Test-BeatSimilar([string]$a, [string]$b) {
    # 用二元组重合度判重，模型很容易把同一个动作排成好几段
    $ga = @{}; $gb = @{}
    if ($a.Length -lt 4 -or $b.Length -lt 4) { return ($a -eq $b) }
    for ($i = 0; $i -lt $a.Length - 1; $i++) { $ga[$a.Substring($i, 2)] = 1 }
    for ($i = 0; $i -lt $b.Length - 1; $i++) { $gb[$b.Substring($i, 2)] = 1 }
    $inter = 0
    foreach ($k in $ga.Keys) { if ($gb.ContainsKey($k)) { $inter++ } }
    $union = $ga.Count + $gb.Count - $inter
    if ($union -le 0) { return $true }
    return (($inter / $union) -gt 0.45)
}

function Format-ChainText([string]$text) {
    # 字段名单独占行，各段之间空一行，粘进节点才不会连成一片
    $t = [regex]::Replace($text, 'integrated_multimodal_description\s*:\s*(?=\[Shot)', "integrated_multimodal_description:`n")
    # 内容被模型写到下一行的，先并回字段名后面
    $t = [regex]::Replace($t, '(?m)^(overall_soundscape|non_diegetic_music)\s*:\s*\r?\n\s*(?=\S)', '$1: ')
    $lines = $t -split "`r?`n"
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($ln in $lines) {
        $s = $ln.Trim()
        if (($s -match '^(overall_soundscape|non_diegetic_music)\s*:') -and $out.Count -gt 0 -and $out[$out.Count - 1].Trim() -ne '') {
            $out.Add('')
        }
        $out.Add($ln)
    }
    return ((($out -join "`n") -replace "(`n){3,}", "`n`n").Trim())
}

function Repair-ChainSeparators([string]$text) {
    # 段间必须是独占一行的 ---，模型经常漏写或写成 markdown 分割线，这里统一补齐
    $t = $text.Replace('<<SEG>>', ' ')
    $t = [regex]::Replace($t, '(?m)^[ \t]*```[a-zA-Z0-9]*[ \t]*$', '')
    $lines = $t -split "`r?`n"
    $out = New-Object System.Collections.Generic.List[string]
    $seenMusic = $false
    foreach ($ln in $lines) {
        $trim = $ln.Trim()
        if ($trim -eq '---') {
            if ($seenMusic) { $out.Add(''); $out.Add('---'); $out.Add(''); $seenMusic = $false }
            continue
        }
        if ($trim -match '^non_diegetic_music\s*:') { $seenMusic = $true; $out.Add($ln); continue }
        if ($seenMusic -and $trim -ne '') {
            $out.Add(''); $out.Add('---'); $out.Add('')
            $seenMusic = $false
        }
        $out.Add($ln)
    }
    while ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -eq '') { $out.RemoveAt($out.Count - 1) }
    if ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -eq '---') { $out.RemoveAt($out.Count - 1) }
    return (((($out -join "`n") -replace "(`n){3,}", "`n`n")).Trim())
}

function Invoke-H3Chat([string]$sysText, $userContent, [int]$maxTok, [double]$temp = 0.55) {
    $payload = @{
        model = 'h3'; max_tokens = $maxTok; temperature = $temp; top_p = 0.9; top_k = 40
        repeat_penalty = 1.12; repeat_last_n = 256
        messages = @(
            @{ role = 'system'; content = $sysText },
            @{ role = 'user'; content = $userContent }
        )
    }
    if ($script:H3Think) { $payload['chat_template_kwargs'] = @{ enable_thinking = $false } }
    $body = $payload | ConvertTo-Json -Depth 12 -Compress
    $raw = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:H3Port)/v1/chat/completions" -Method Post `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 900
    $txt = ''
    try { $txt = [string]$raw.choices[0].message.content } catch { }
    $pt = 0; $ct = 0
    try { $pt = [int]$raw.usage.prompt_tokens; $ct = [int]$raw.usage.completion_tokens } catch { }
    return [pscustomobject]@{ text = $txt.Trim(); prompt = $pt; completion = $ct }
}

function Get-H3FallbackPlan([string]$text, [int]$n) {
    # 规划失败时的兜底：按句子均分成 n 份，台词从原文里抽出来
    $sents = @([regex]::Split($text, '(?<=[。！？\r\n])') | Where-Object { $_.Trim() })
    if ($sents.Count -eq 0) { $sents = @($text) }
    $res = @()
    $per = [Math]::Max(1, [int][Math]::Ceiling($sents.Count / [Math]::Max(1, $n)))
    $i = 0
    for ($k = 0; $k -lt $n; $k++) {
        $chunk = @()
        for ($j = 0; $j -lt $per -and $i -lt $sents.Count; $j++) { $chunk += $sents[$i]; $i++ }
        $raw = ($chunk -join '').Trim()
        $dl = @()
        foreach ($m in [regex]::Matches($raw, '[「“"]([^」”"]{2,160})[」”"]')) { $dl += $m.Groups[1].Value.Trim() }
        $beat = if ($raw) { $raw } else { 'continue the same action without new dialogue' }
        $res += [pscustomobject]@{
            beat = $beat
            dialogue = $(if ($dl.Count -gt 0) { ($dl -join ' / ') } else { 'NONE' })
            secs = 0
            speaker = ''
        }
    }
    return $res
}

function Invoke-H3ChainRun($guide, [string]$gintro, [string]$orig, [double]$ps, [int]$nSeg, [double]$duration,
    $invLines, $charMap, $imagePaths, $audioItems, [int]$nImg, [int]$nVid, [int]$nAud, [string[]]$sections, [int]$maxTokPiece) {

    $caps = [int][Math]::Floor($ps * 4.5)
    $invText = if ($invLines.Count -gt 0) { "Reference inventory:`n" + ($invLines -join "`n") + "`n" } else { "Reference inventory: none. No image, video or audio references were supplied.`n" }
    $charText = ''
    if ($charMap.Count -gt 0) { $charText = 'Character naming: ' + ($charMap -join '; ') + '. Keep each character the same sex and identity from the first segment to the last.`n' }

    $planSys = "You are a storyboard planner for a chained long take. You split a script into a fixed number of consecutive segments and reply with nothing but the plan lines."
    $planUser = "Split the script into exactly $nSeg consecutive segments.`n" +
        "Each segment runs about $ps seconds and can hold at most about $caps Chinese characters of spoken dialogue.`n" +
        "Reply with exactly $nSeg lines and nothing else. Each line has five fields separated by a pipe, in this order: segment number | what visibly happens in Chinese, one short sentence | the dialogue spoken here, copied verbatim from the script, or NONE | how many seconds | who speaks it, the character name exactly as written in the script, or NONE `n" +
        "Rules: segment 1 must contain the earliest spoken line of the script, so the chain can anchor the voice. Keep every dialogue line whole inside one segment. If a line is longer than $caps characters, split it at a comma into two parts on consecutive segments and put the later part in field 3 of the later line prefixed with continuation:. Never invent dialogue or plot. Each beat must show a new visual event, and no two lines may describe the same action or the same body part; if the script does not hold enough distinct events, reply with fewer lines instead of repeating.`n" +
        "Script:`n" + $orig

    $plan = @()
    try {
        $pr = Invoke-H3Chat -sysText $planSys -userContent $planUser -maxTok ([Math]::Min(1200, 160 + $nSeg * 100)) -temp 0.3
        $dbg = ($pr.text -replace "`r?`n", ' / ')
        if ($dbg.Length -gt 320) { $dbg = $dbg.Substring(0, 320) }
        Write-Host ('[H3] 规划原文: ' + $dbg) -ForegroundColor DarkGray
        foreach ($ln in ($pr.text -split "`r?`n")) {
            $s = $ln.Trim()
            $s = ($ln.Trim() -replace '^\s*[*\-]\s*', '')
            if ($s -match '^\s*(\d+)\s*[\.\|、:：]') {
                $s = ($s -replace '^\s*(\d+)\s*[\.\|、:：]\s*', '')
                $f = $s -split '\|'
                if ($f.Count -ge 2) {
                    $b = $f[0].Trim()
                    $d = $f[1].Trim().Trim('「', '」', '“', '”', '"', ' ', "`t")
                    if ($d -eq 'NONE' -or $d -eq '无') { $d = 'NONE' }
                    $sec = 0.0
                    try { if ($f.Count -ge 3) { $sec = [double](($f[2] -replace '[^0-9\.]', '')) } } catch { }
                    $spo = ''
                    if ($f.Count -ge 4) { $spo = $f[3].Trim() }
                    if ($b) { $plan += [pscustomobject]@{ beat = $b; dialogue = $(if ($d) { $d } else { 'NONE' }); secs = $sec; speaker = $spo } }
                }
            }
        }
    }
    catch { }
    if ($plan.Count -lt $nSeg) {
        Write-Host ('[H3] 规划只拿到 ' + $plan.Count + '/' + $nSeg + ' 段，改为按句子均分兜底') -ForegroundColor Yellow
        $plan = @(Get-H3FallbackPlan -text $orig -n $nSeg)
    }
    elseif ($plan.Count -gt $nSeg) { $plan = @($plan[0..($nSeg - 1)]) }

    # 规划里如果还把超长台词塞在一段里，这里按容量强制切开，多出来的段由台词决定
    $fixed = @()
    foreach ($pp in $plan) {
        $d = [string]$pp.dialogue
        if ($d -and $d -ne 'NONE' -and $d.Length -gt $caps) {
            $chunks = @(Split-DialogueLine $d $caps)
            for ($q = 0; $q -lt $chunks.Count; $q++) {
                $b = if ($q -eq 0) { [string]$pp.beat } else { 'the same beat carries on, the line continues in the same shot' }
                $fixed += [pscustomobject]@{ beat = $b; dialogue = $chunks[$q]; secs = 0; speaker = [string]$pp.speaker }
            }
        }
        else { $fixed += $pp }
    }
    if ($fixed.Count -ne $plan.Count) {
        Write-Host ('[H3] 台词超容，规划由 ' + $plan.Count + ' 段扩为 ' + $fixed.Count + ' 段') -ForegroundColor Yellow
        $plan = $fixed
        $per = [Math]::Round($duration / $plan.Count, 1)
        if ($per -lt 5) { $per = 5 }
        if ($per -gt 15) { $per = 15 }
        for ($q = 0; $q -lt $plan.Count; $q++) { $plan[$q].secs = $per }
    }

    # 去重：同一个动作被排成好几段的，只留第一段
    $uniq = @()
    foreach ($pp in $plan) {
        $hasD2 = ([string]$pp.dialogue) -and ([string]$pp.dialogue -ne 'NONE')
        $dup = $false
        if (-not $hasD2) {
            foreach ($qq in $uniq) {
                if (Test-BeatSimilar ([string]$pp.beat) ([string]$qq.beat)) { $dup = $true; break }
            }
        }
        if (-not $dup) { $uniq += $pp }
        else { Write-Host ('[H3] 合并重复节拍：' + $pp.beat) -ForegroundColor DarkGray }
    }
    if ($uniq.Count -gt 0 -and $uniq.Count -lt $plan.Count) {
        Write-Host ('[H3] 规划由 ' + $plan.Count + ' 段去重为 ' + $uniq.Count + ' 段')
        $plan = $uniq
    }

    $planLines = @()
    for ($k = 0; $k -lt $plan.Count; $k++) {
        $hasD = ([string]$plan[$k].dialogue) -and ([string]$plan[$k].dialogue -ne 'NONE')
        $planLines += (($k + 1).ToString() + '. ' + $plan[$k].beat + '    [' + $(if ($hasD) { '本段有台词' } else { '本段无台词' }) + ']')
    }
    $planText = ($planLines -join "`n")

    # 首行自己拼，模型经常把身份参考改判成场景参考
    $declFull = ''
    $declShort = ''
    if ($invLines.Count -gt 0) {
        $declFull = ((($invLines | ForEach-Object { ([string]$_).TrimStart('-', ' ').TrimEnd('.') }) -join '. ') + '.')
        $shorts = @()
        foreach ($l in $invLines) {
            $s = [string]$l
            if ($s -notmatch '^-\s*<Picture (\d+)>') { continue }
            $ip = $Matches[1]
            if ($s -match 'identity reference') { $shorts += ('`<Picture ' + $ip + '>` keeps the same face, hair and outfit') }
            elseif ($s -match 'scene reference') { $shorts += ('`<Picture ' + $ip + '>` keeps the same set and lighting') }
            elseif ($s -match 'style reference') { $shorts += ('`<Picture ' + $ip + '>` keeps the same visual style') }
            elseif ($s -match 'outfit reference') { $shorts += ('`<Picture ' + $ip + '>` keeps the same outfit') }
            else { $shorts += ('`<Picture ' + $ip + '>` stays the same') }
        }
        $declShort = ($shorts -join '; ')
        if ($nAud -gt 0) { $declShort = $declShort + '; voice stays <Audio 1>' }
        $declShort = $declShort.Trim(';', ' ') + '.'
    }

    $writeSys = "You write one segment of a chained long take for reference-conditioned video generation. " +
    "Output only that single segment: one reference declaration line, a blank line, then integrated_multimodal_description:, overall_soundscape:, non_diegetic_music:. " +
    "Never output a --- separator, never number the segment, never add commentary before or after.`n`n" + $gintro + "`n`n" + $guide

    $parts = @()
    $prevTail = ''
    $totP = 0; $totC = 0
    $spkMap = @{}
    $spkNext = 1
    for ($k = 0; $k -lt $plan.Count; $k++) {
        $now = $plan[$k]
        $secs = if ($now.secs -ge 4 -and $now.secs -le 15) { $now.secs } else { $ps }
        $latest = Format-Tc ([Math]::Max(0.5, $secs - 0.5))
        $idx = $k + 1
        $hasDlg = ($now.dialogue -and $now.dialogue -ne 'NONE')
        $spk = ''
        if ($hasDlg) {
            $nm = [string]$now.speaker
            if (-not $nm -or $nm -eq 'NONE') { $nm = 'S1' }
            if (-not $spkMap.ContainsKey($nm)) { $spkMap[$nm] = ('S' + $spkNext); $spkNext++ }
            $spk = $spkMap[$nm]
        }
        $u = 'You are writing segment ' + $idx + ' of ' + $plan.Count + ' in one continuous long take. Total duration ' + $duration + " seconds.`n" + $invText + $charText
        $u += "Whole script, for context only:`n" + $orig + "`n"
        $u += "Story plan, one line per segment:`n" + $planText + "`n"
        if ($prevTail) { $u += "Where the previous segment stopped, so you can continue from that exact state. Do not copy or paraphrase these sentences, only continue the action:`n" + $prevTail + "`n" }
        $u += 'This segment must show: ' + $now.beat + "`n"
        if ($hasDlg) {
            $u += 'This segment has one spoken line. Do not write the words yourself: where the character speaks, put exactly the placeholder [LINE] as the dialogue element, like this: At 00:02.400 (' + $spk + ') says, [LINE]. The real sentence is inserted later, verbatim.`n'
        }
        else { $u += "This segment has no dialogue. Write No dialogue in this shot inside it.`n" }
        $u += 'This segment lasts about ' + ([Math]::Round($secs, 1)) + ' seconds. Every timecode restarts at 00:00.000 and the last one must be no later than ' + $latest + ".`n"
        $u += "Write your own sound design for this segment. Do not paste the previous segment's soundscape or music wording.`n"
        if ($idx -eq 1) {
            $u += "This is the first segment: write the full declaration, one clause per supplied reference, and make sure it carries one clean single-speaker line so the chain can anchor the voice.`n"
        }
        else {
            $u += "This is not the first segment: open with one short line that keeps every reference anchored, the way the guide shows for later segments.`n"
        }
        $u += "Write it as one continuous shot, so every shot marker is [Shot 1]. Stay affirmative, never write no, not, without or avoid. Never write cut or cut to. Never repeat the previous segment's action."

        if ($idx -eq 1 -and $imagePaths.Count -gt 0) {
            $content = New-Object System.Collections.Generic.List[object]
            $content.Add(@{ type = 'text'; text = $u })
            $bi = 0
            foreach ($pth in @($imagePaths)) {
                if (-not $pth) { continue }
                $bi++
                $ext = [IO.Path]::GetExtension($pth).ToLower()
                $mime = if ($ext -eq '.png') { 'image/png' } elseif ($ext -eq '.webp') { 'image/webp' } else { 'image/jpeg' }
                $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($pth))
                $content.Add(@{ type = 'text'; text = ('图片' + $bi + ' / reference image ' + $bi + ': <Picture ' + $bi + '>.') })
                $content.Add(@{ type = 'image_url'; image_url = @{ url = ('data:' + $mime + ';base64,' + $b64) } })
            }
            $userPayload = $content.ToArray()
        }
        else { $userPayload = $u }

        try {
            $r = Invoke-H3Chat -sysText $writeSys -userContent $userPayload -maxTok $maxTokPiece -temp 0.62
        }
        catch {
            Write-Host ('[H3] 第 ' + $idx + ' 段失败：' + $_.Exception.Message) -ForegroundColor Red
            throw
        }
        $piece = $r.text
        # 模型偶尔用 <br> 代替换行，先统一成真换行
        $piece = [regex]::Replace($piece, '(?i)<br\s*/?>', "`n")
        $piece = [regex]::Replace($piece, '(?i)</?(div|p|span)[^>]*>', '')
        $piece = [regex]::Replace($piece, '(?m)^\s*```[a-zA-Z0-9]*\s*$', '')
        $piece = [regex]::Replace($piece, '(?m)^\s*---+\s*$', '')
        $piece = Clear-PhantomRefs $piece $nImg $nVid $nAud $sections
        # 模型偶尔漏掉字段名，先补上，后面才好定位段落
        if ($piece -notmatch 'integrated_multimodal_description\s*:') {
            $sj = $piece.IndexOf('[Shot')
            if ($sj -ge 0) { $piece = $piece.Substring(0, $sj).TrimEnd() + "`n`nintegrated_multimodal_description:`n" + $piece.Substring($sj) }
            else { $piece = "integrated_multimodal_description:`n" + $piece.Trim() }
        }
        # 只保留第一个完整段落：模型偶尔会在一段里反复吐同样的镜头，后面全砍掉
        $mi = $piece.IndexOf('integrated_multimodal_description')
        if ($mi -ge 0) {
            $tail = $piece.Substring($mi)
            $m2 = [regex]::Match($tail, '(?ms)^non_diegetic_music\s*:.+?(\r?\n\s*\r?\n|\z)')
            if ($m2.Success) {
                $piece = $piece.Substring(0, $mi) + $tail.Substring(0, ($m2.Index + $m2.Length))
            }
            # 首行统一用我们自己拼的声明，避免它把身份参考改判成场景
            $body = $piece.Substring($mi)
            $decl = if ($idx -eq 1) { $declFull } else { $declShort }
            if ($decl) { $piece = $decl + "`n`n" + $body }
            else { $piece = $body }
        }
        # 接龙一段就是一镜，编号统一成 [Shot 1]
        $piece = [regex]::Replace($piece, '\[Shot\s*\d+\]', '[Shot 1]')
        # 台词用占位符填回去，保证一字不差；模型没写占位符就补一句
        if ($hasDlg) {
            $dline = '<d>[zh] ' + $now.dialogue + '</d>'
            if ($piece.Contains('[LINE]')) {
                $piece = $piece.Replace('[LINE]', $dline)
                $piece = [regex]::Replace($piece, '<d>(?!\[zh\] ' + [regex]::Escape($now.dialogue) + ')[\s\S]*?</d>', '')
            }
            else {
                $dm = [regex]::Matches($piece, '<d>[\s\S]*?</d>')
                if ($dm.Count -gt 0) {
                    # 模型自己写了台词，就地换成我们的原句，多出来的全删
                    for ($z = $dm.Count - 1; $z -ge 0; $z--) {
                        $mm = $dm[$z]
                        $rep = if ($z -eq 0) { $dline } else { '' }
                        $piece = $piece.Remove($mm.Index, $mm.Length).Insert($mm.Index, $rep)
                    }
                }
                else {
                    $tc = Format-Tc ([Math]::Max(0.8, [Math]::Round($secs * 0.55, 1)))
                    $sent = 'At ' + $tc + ' (' + $spk + ') says, ' + $dline + '.'
                    $k2 = $piece.IndexOf('overall_soundscape')
                    if ($k2 -ge 0) { $piece = $piece.Substring(0, $k2).TrimEnd() + ' ' + $sent + "`n`n" + $piece.Substring($k2) }
                    else { $piece = $piece.TrimEnd() + ' ' + $sent }
                }
            }
            $piece = ($piece -replace "\s+,", ',') -replace "(`n){3,}", "`n`n"
        }
        else {
            # 本段没有台词，模型有时会写一句 (无对白) 塞在 <d> 里，必须清掉
            $piece = [regex]::Replace($piece, '\s*At\s+00:\d\d\.\d{3}\s*\(S\d\)\s*says,\s*<d>[\s\S]*?</d>\.?', '')
            $piece = [regex]::Replace($piece, '\s*\(S\d\)\s*says,\s*<d>[\s\S]*?</d>\.?', '')
            $piece = [regex]::Replace($piece, '<d>[\s\S]*?</d>', '')
            if ($piece -notmatch 'No dialogue in this shot') {
                $k2 = $piece.IndexOf('overall_soundscape')
                $sent = ' No dialogue in this shot.'
                if ($k2 -ge 0) { $piece = $piece.Substring(0, $k2).TrimEnd() + $sent + "`n`n" + $piece.Substring($k2) }
                else { $piece = $piece.TrimEnd() + $sent }
            }
            $piece = ($piece -replace "(`n){3,}", "`n`n").Trim()
        }
        $piece = ($piece -replace "(`n){3,}", "`n`n").Trim()
        if (-not $piece) { continue }
        $parts += $piece
        $totP += $r.prompt; $totC += $r.completion
        $prevTail = if ($piece.Length -gt 300) { $piece.Substring($piece.Length - 300) } else { $piece }
        Write-Host ('[H3] 第 ' + $idx + '/' + $plan.Count + ' 段写完，' + $piece.Length + ' 字符') -ForegroundColor DarkGray
    }

    $text = ($parts -join "`n`n---`n`n")
    $text = Format-ChainText $text
    $text = Repair-ChainSeparators $text
    $text = Format-ChainText $text
    return [pscustomobject]@{
        text = $text; prompt = $totP; completion = $totC
        seconds = 0; images = $nImg; segments = $parts.Count
    }
}

# 按官方规范组装 system / user。逻辑对齐 post_vllm.py 的 build_messages。
function Test-H3ShotCoverage([string]$text, [double]$dur) {
    # 4B 常只写到一半就收尾，末镜连结束时间都不给，粘进 H3 后半段就是空的
    $r = [pscustomobject]@{ shots = 0; lastEnd = -1.0; hasEnd = $false; lastTc = '0.0'; ok = $true }
    if ([string]::IsNullOrWhiteSpace($text)) { return $r }
    $r.shots = ([regex]::Matches($text, '\[Shot\s*\d+\]')).Count
    $anyEnd = $false
    foreach ($m in [regex]::Matches($text, '(\d{1,2}):(\d{2})\.(\d{3})(?:\s*(?:to|–|—|-|until)\s*(\d{1,2}):(\d{2})\.(\d{3}))?')) {
        $s = [int]$m.Groups[1].Value * 60 + [int]$m.Groups[2].Value + [double]('0.' + $m.Groups[3].Value)
        if ($m.Groups[4].Success) {
            $e = [int]$m.Groups[4].Value * 60 + [int]$m.Groups[5].Value + [double]('0.' + $m.Groups[6].Value)
            $anyEnd = $true
            if ($e -gt $r.lastEnd) { $r.lastEnd = $e }
        }
        elseif ($s -gt $r.lastEnd) { $r.lastEnd = $s }
    }
    $r.hasEnd = $anyEnd
    if ($r.shots -le 0) { $r.shots = ([regex]::Matches($text, '\bAt\s+\d{1,2}:\d{2}\.\d{3}')).Count }
    $r.lastTc = $r.lastEnd.ToString('0.0')
    $r | Add-Member -NotePropertyName avg -NotePropertyValue $(if ($r.shots -gt 0) { [math]::Round($r.lastEnd / $r.shots, 1) } else { 0 }) -Force
    # 一分多钟的长片按 85% 卡，短片留一点余量
    $need = $dur * 0.85
    if ($dur -lt 6) { $need = $dur - 0.6 }
    $r.ok = ($anyEnd -and $r.lastEnd -ge $need)
    # 一秒钟一个镜头也算废：H3 单镜短于 2 秒基本只剩噪声
    if ($r.shots -ge 3 -and $r.avg -lt 1.8) { $r.ok = $false }
    return $r
}

function Invoke-H3Rewrite([string]$orig, $imagePaths, $videoPaths, $audioItems, [double]$dur, [int]$maxTok,
    [string]$guideId = 'official', $imageRoles = @(), $imageWhos = @(), [double]$perShot = 5.0) {
    $g = Get-GuideEntry $guideId
    if (-not (Test-Path -LiteralPath $g.file)) { throw ('缺少写作规范文件：' + $g.file) }
    $guide = Get-Content -LiteralPath $g.file -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($guide)) { throw ('写作规范文件是空的：' + $g.file) }

    $sys = "You enhance prompts for reference-conditioned video and audio generation (Ref2VA). " +
    "Infer reference roles from the user's prompt and supplied media. " +
    "Preserve intent and explicit constraints while adding relevant visual and sound details. " +
    $g.intro + "`n`n" + $guide

    # 标签换成人话，对齐模型训练时的分布
    $t = [string]$orig
    $isCn = $t -match '[\u3400-\u9fff]'
    $wSub = if ($isCn) { '主体' } else { 'subject ' }
    $wPic = if ($isCn) { '图片' } else { 'image ' }
    $wVid = if ($isCn) { '视频' } else { 'video ' }
    $wAud = if ($isCn) { '音频' } else { 'audio ' }
    $t = $t -replace '<Figure (\d+)>', ($wPic + '$1')
    for ($i = 1; $i -le 20; $i++) {
        $t = $t -replace ('<Subject ' + $i + '>'), ($wSub + $i)
        $t = $t -replace ('<Picture ' + $i + '>'), ($wPic + $i)
        $t = $t -replace ('<Video ' + $i + '>'), ($wVid + $i)
        $t = $t -replace ('<Audio ' + $i + '>'), ($wAud + $i)
    }

    # @($null) 在 PowerShell 里 Count 是 1，必须先把空项滤掉
    $audioItems = @($audioItems | Where-Object { $_ })
    $imagePaths = @($imagePaths | Where-Object { $_ })
    $videoPaths = @($videoPaths | Where-Object { $_ })
    $nImg = $imagePaths.Count
    $nVid = $videoPaths.Count
    $nAud = $audioItems.Count

    # 接龙是一整条长镜切段，口径跟单条视频完全不同
    $isChain = ($guideId -eq 'chain')
    $ps = 5.0
    $nSeg = 1
    if ($isChain) {
        $ps = [double]$perShot
        if ($ps -lt 5) { $ps = 5 }
        if ($ps -gt 15) { $ps = 15 }
        $nSeg = [int][Math]::Ceiling($dur / $ps)
        if ($nSeg -lt 1) { $nSeg = 1 }
        if ($nSeg -gt 30) { $nSeg = 30; $ps = [math]::Round($dur / $nSeg, 2) }
    }

    $head = if ($isChain) {
        'Target total duration: ' + $dur.ToString('0.000000', $Inv) + " seconds, delivered as one chained long take.`n" +
        ('Segment plan: ' + $nSeg + ' segments of about ' + $ps.ToString('0.0', $Inv) + ' seconds each, adding up to the total duration. A single segment may run up to 15 seconds when the content needs it; the last one may be shorter but never below 4.`n')
    }
    else { 'Target video duration: ' + $dur.ToString('0.000000', $Inv) + " seconds.`n" }

    if ($nImg -gt 0) { $head += "Inspect the reference images labeled <Picture N> and use them according to the user's instructions.`n" }
    if ($nVid -gt 0) { $head += "Video frames are sparse samples of their labeled <Video N>; timestamps refer to source time, not target cuts.`n" }
    if ($nAud -gt 0) { $head += "The user has also provided reference audio, but you do not know its actual content and should not guess. Enhance the prompt according to the user's instructions.`n" }
    if ($isChain) {
        $head += "This is a chained long take, not an edited sequence. Output several consecutive segments, each one an independent inference with its own reference declaration line at the very top, its own timecodes restarting at 00:00.000, and its own integrated_multimodal_description / overall_soundscape / non_diegetic_music fields. Separate consecutive segments with a line that contains only --- and nothing else, with one blank line before it and one after it. Do not add --- after the last segment.`n"
        $head += "Continuity: one continuous take. The same scene, the same light, the same camera height and the same lens from the first segment to the last. The last frame of one segment is the first frame of the next: whatever action was unfinished must continue exactly where it stopped. Never write cut, cut to, cross to, transition to or any change of shot. To change shot size, move the camera with a phrase such as the camera pulls back slowly to a wide shot.`n"
        $head += "Segmentation rules, in priority order. First, dialogue must stay whole. Second, a beat must finish. Third, respect the planned seconds. A segment boundary may only fall after a finished line, on a completed action, on an emotional turn, or on an independent physical event. It must never fall in the middle of a spoken line, and never on a hard jump in shot size.`n"
        $head += "The planned segment count is a ceiling, not a quota. If the original prompt holds fewer distinct beats than that, output fewer segments and stretch the existing ones instead, up to 15 seconds each. Every segment must advance the story beyond the previous one. Never fill a segment by repeating or rewording the previous segment's action, expression or framing: if two segments would read almost the same, merge them.`n"
        $head += "Stay affirmative. H3 runs at CFG 1 with no negative branch, so no, not, without, avoid and never carry no effect and leak into the render. Write what is happening instead: for a refused gesture write she keeps her hand at her side, not she does not reach for the umbrella.`n"
        $head += "When a segment carries no dialogue, still write the sentence No dialogue in this shot inside that segment.`n"
        $head += "Dialogue rules, highest priority. A line fits a segment only if its length is at most 4.5 characters per second of that segment, counting every pause or dash as 0.8 seconds. If a line does not fit the planned seconds, first lengthen that segment, up to 15 seconds. Only if it still does not fit, split the line at a natural pause (full stop, question mark, exclamation, dash or comma) so the earlier segment ends on a finished utterance and the later one begins with a finished utterance; never cut mid-phrase and never leave half a sentence on either side. Keep every line verbatim from the original prompt, character for character, never add or drop words. Mark speakers as (S1), (S2) and keep the same number for the same character throughout. The first segment must carry one clean single-speaker line, because the chain anchors its voice reference on it: if the original opens without dialogue, move the earliest single-speaker line into the first segment. When a segment has no dialogue in the original, write No dialogue in this shot.`n"
        $head += "Follow the dialogue fit check above line by line. Where it says a line was pre-cut, the whole original line must never appear inside one segment: the earlier part closes its segment and the next part opens the following segment, both verbatim and both complete. Where it gives a latest start time, start the line at or before it so the line finishes inside the segment.`n"
    }
    else {
        $head += "Choose shots that best express the original intent. Allocate shot durations and cut timing within the target duration according to content and pacing. Respect explicit shot requests, reference constraints and the guide's transition rules.`n"
    }
    # 参考素材列成清单写死，否则 4B 会自己编出并不存在的 <Video N>
    # 用户指定了用途的，直接把首行该写的英文给它，省得模型瞎猜谁是谁
    $invLines = @()
    $imgIdx = 0
    foreach ($p in $imagePaths) {
        $imgIdx++
        $rl = ''
        if ($imageRoles -and $imageRoles.Count -ge $imgIdx) { $rl = [string]$imageRoles[$imgIdx - 1] }
        $who = ''
        if ($imageWhos -and $imageWhos.Count -ge $imgIdx) { $who = [string]$imageWhos[$imgIdx - 1] }
        $phrase = switch ($rl) {
            'identity' { 'is the identity reference' }
            'style' { 'is the visual style reference only' }
            'scene' { 'is the scene reference: this environment and its lighting' }
            'outfit' { 'is the outfit reference only, do not copy the face' }
            'motion' { 'is the motion and camera reference only' }
            default { '' }
        }
        if ($rl -eq 'identity') {
            if ($who) { $phrase += (' for ' + $who) }
            $phrase += ': face, hairstyle and outfit must stay consistent'
        }
        elseif ($who) { $phrase += (' (for ' + $who + ')') }
        if ($phrase) { $invLines += ('- <Picture ' + $imgIdx + '> ' + $phrase) }
        else { $invLines += ('- <Picture ' + $imgIdx + '>: role not specified by the user, infer it from the original prompt') }
    }
    if ($nVid -gt 0) { $invLines += ('- Videos: ' + $nVid + ' supplied, labeled <Video 1>' + $(if ($nVid -gt 1) { ' to <Video ' + $nVid + '>' } else { '' }) + ', motion and camera reference only') }
    $audIdx = 0
    foreach ($a in $audioItems) {
        $audIdx++
        $who = ''
        if ($a -and $a.who) { $who = [string]$a.who }
        $line = '- <Audio ' + $audIdx + '>: voice-timbre reference only, never copy the signal'
        if ($who) { $line += (', it belongs to ' + $who) }
        $invLines += $line
    }
    if ($invLines.Count -eq 0) {
        $head += "Reference inventory: none. No image, video or audio references were supplied.`n"
        if ($isChain) { $head += "Since no media is supplied, open every segment with a plain style declaration such as No reference images. Style: realistic, handheld point-of-view. Do not emit a single <Picture N>, <Video N> or <Audio N> label anywhere.`n" }
        else { $head += "Since no media is supplied, subject_definitions must contain only <Subject N> entries. Do not emit a single <Picture N>, <Video N> or <Audio N> label anywhere.`n" }
    }
    else { $head += ("Reference inventory:`n" + ($invLines -join "`n") + "`n") }
    $head += "This inventory is complete. Never introduce a <Video N>, <Picture N> or <Audio N> that is not listed above. Do not call the task video editing unless a reference video is supplied. Reference audio is spoken in the same language as the original prompt.`n"
    if ($invLines.Count -gt 0) {
        $head += "Use the roles written in the inventory exactly as given: do not re-assign a reference to another role, do not downgrade an identity reference to a style reference, even if the picture itself looks different from the scene being described. The user's assignment always wins.`n"
    }
    # 角色男女对应，防止正文里出现「穿裙子的男人」这种
    $charMap = @()
    $seenWho = @{}
    foreach ($w in $imageWhos) {
        if ([string]::IsNullOrWhiteSpace($w) -or $seenWho.ContainsKey($w)) { continue }
        $seenWho[$w] = 1
        $en = Get-WhoEnglish ([string]$w)
        if ($en) { $charMap += ([string]$w + ' = ' + $en) }
    }
    if ($charMap.Count -gt 0) {
        $head += ('Character naming: ' + ($charMap -join '; ') + '. Keep each character the same sex and identity from the first shot to the last, never swap them.`n')
    }

    # 接龙走另一条路：先规划再逐段写，一次只让模型专心写一段
    if ($isChain) {
        $csw = [Diagnostics.Stopwatch]::StartNew()
        $cr = Invoke-H3ChainRun -guide $guide -gintro $g.intro -orig $t -ps $ps -nSeg $nSeg -duration $dur `
            -invLines $invLines -charMap $charMap -imagePaths $imagePaths -audioItems $audioItems `
            -nImg $nImg -nVid $nVid -nAud $nAud -sections $g.sections -maxTokPiece 700
        $csw.Stop()
        $cr.seconds = [math]::Round($csw.Elapsed.TotalSeconds, 1)
        return $cr
    }
    # 4B 会自己编台词，这条必须写死
    if ($isChain) {
        $head += "Hard constraints: Do not invent any dialogue, narration or voice-over that is absent from the original prompt. Never change which character speaks a line. Every timecode is single-point, restarts at 00:00.000 in each segment, and the last one in a segment must stay at or below that segment's length minus 0.5 seconds: for a 5 second segment the latest allowed timecode is 00:04.500, for 6 seconds 00:05.500, for 8 seconds 00:07.500.`n"
    }
    else {
        $head += "Hard constraints: Do not invent any dialogue, narration or voice-over that is absent from the original prompt. If a shot has no dialogue in the original prompt, keep it free of speech and let only ambient sound play. Never change which character speaks a line.`n"
        # 4B 两个极端：只给三镜不给结束时间，或者切成一秒一镜，两头都得卡住
        $minShots = [Math]::Max(2, [int][Math]::Floor($dur / 6))
        $maxShots = [Math]::Max($minShots + 1, [int][Math]::Ceiling($dur / 2.5))
        $mm = [int][Math]::Floor($dur / 60)
        $ssv = $dur - $mm * 60
        $durTc = ('{0:00}:{1:00.000}' -f $mm, $ssv)
        $head += ("Shot timing, hard rules: write between " + $minShots + " and " + $maxShots + " shots, and let each shot run 2.5 to 6 seconds. Every shot line opens with both timecodes, in exactly this form: [Shot 2] At 00:03.600 to 00:07.200, ... The first shot starts at 00:00.000. Each shot starts exactly where the previous one ended, with no gap and no overlap. The last shot ends exactly at " + $durTc + ", which is the total duration. Never write a shot with a start time but no end time, never stop before the total duration is covered, and never slice the duration into one-second shots.`n")
        Write-Host ('[H3] 镜头时间规则：' + $minShots + '-' + $maxShots + ' 镜，每镜 2.5-6 秒，末镜收在 ' + $durTc) -ForegroundColor DarkGray
        $head += "Do not add actions or beats that the original prompt does not have. Stop at the last action it describes: you may split and pace that action across shots, but never append an aftermath, a walk-away, a follow-up threat or a new ending. When the original ends on a blow or a hold, the final shot still holds that same position.`n"
    }
    # 台词装不装得下，先自己算好，直接把超长台词在气口处切开、插上段落标记
    if ($isChain) {
        $fit = @(Get-DialogueFit -text $orig -ps $ps)
        $caps = [int][Math]::Floor($ps * 4.5)
        $cut = 0
        $listed = @()
        foreach ($d in $fit) {
            if ($d.fits) {
                $listed += ('- "' + $d.line + '" is ' + $d.chars + ' characters, about ' + $d.need + ' seconds: one segment is enough, start it no later than ' + (Format-Tc $d.latest) + '.')
                continue
            }
            if ($d.parts.Count -le 1) { continue }
            $pieces = @()
            for ($k = 0; $k -lt $d.parts.Count; $k++) {
                $pieces += ('part ' + ($k + 1) + ' "' + $d.parts[$k] + '" (' + $d.parts[$k].Length + ' characters)')
            }
            $listed += ('- "' + $d.line + '" is ' + $d.chars + ' characters, about ' + $d.need + ' seconds, while one ' + $ps + '-second segment holds only about ' + $caps + ' characters. It has been pre-cut at a natural pause into ' + ($pieces -join ' | ') + ', and a <<SEG>> marker now sits between the parts.')
            if ($t.Contains($d.line)) {
                $t = $t.Replace($d.line, ($d.parts -join ' <<SEG>> '))
                $cut++
            }
        }
        if ($listed.Count -gt 0) {
            $head += "Dialogue fit check, computed from the original prompt. Treat it as hard data:`n" + ($listed -join "`n") + "`n"
        }
        if ($cut -gt 0) {
            $head += ('The original prompt has been pre-cut for you: ' + $cut + ' segment boundary is already marked with <<SEG>>. End the current segment immediately before each <<SEG>> and start the next segment with the words right after it. Never delete, move or write out the marker itself, and never merge the two sides back into one segment. The split is final because a single segment physically cannot hold that many characters.`n')
            Write-Host ('[H3] 已在 ' + $cut + ' 处台词气口预切段，每段容量约 ' + $caps + ' 字') -ForegroundColor DarkGray
        }
        if ($fit.Count -gt 0) { Write-Host ('[H3] 台词体检 ' + $fit.Count + ' 句，超长 ' + $cut + ' 句') -ForegroundColor DarkGray }
    }
    $head += "Original prompt:`n" + $t + "`n"
    # 末尾再提醒一次：模型对最后一句的服从度最高
    $allowed = @()
    if ($nImg -gt 0) { $allowed += ('<Picture 1..' + $nImg + '>') }
    if ($nVid -gt 0) { $allowed += ('<Video 1..' + $nVid + '>') }
    if ($nAud -gt 0) { $allowed += ('<Audio 1..' + $nAud + '>') }
    if ($allowed.Count -eq 0) { $head += "`nFinal reminder: no reference media exists, so use <Subject N> only and never write <Picture N>, <Video N> or <Audio N>.`n" }
    else { $head += ("`nFinal reminder: the only reference labels that exist are " + ($allowed -join ', ') + ". Never write any other <Picture N>, <Video N> or <Audio N>.`n") }

    $content = New-Object System.Collections.Generic.List[object]
    $content.Add(@{ type = 'text'; text = $head })

    $i = 0
    foreach ($p in @($imagePaths)) {
        if (-not $p) { continue }
        $i++
        $ext = [IO.Path]::GetExtension($p).ToLower()
        $mime = if ($ext -eq '.png') { 'image/png' } elseif ($ext -eq '.webp') { 'image/webp' } else { 'image/jpeg' }
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($p))
        $content.Add(@{ type = 'text'; text = ('图片' + $i + ' / reference image ' + $i + ': <Picture ' + $i + '>.') })
        $content.Add(@{ type = 'image_url'; image_url = @{ url = ('data:' + $mime + ';base64,' + $b64) } })
    }

    $j = 0
    foreach ($v in @($videoPaths)) {
        if (-not $v) { continue }
        $j++
        $info = Get-MediaInfo $v
        $vdur = [double]$info.duration
        $content.Add(@{ type = 'text'; text = ('<Video ' + $j + '> duration: ' + $vdur.ToString('0.000000', $Inv) + 's. Frames follow in source order.') })
        $n = 8
        for ($k = 0; $k -lt $n; $k++) {
            $ts = if ($n -gt 1) { [math]::Round(([math]::Max(0, $vdur - 0.1)) * $k / ($n - 1), 3) } else { 0 }
            $out = Join-Path $script:H3RefDir ('vref' + $j + '_' + $k + '.jpg')
            try {
                & $script:FFMPEG -nostdin -v error -ss "$ts" -i $v -frames:v 1 -vf 'scale=512:-2' -y $out 2>$null
            }
            catch { }
            if (Test-Path -LiteralPath $out) {
                $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($out))
                $content.Add(@{ type = 'text'; text = ('<Video ' + $j + '> frame near source time ' + $ts.ToString('0.000000', $Inv) + 's.') })
                $content.Add(@{ type = 'image_url'; image_url = @{ url = ('data:image/jpeg;base64,' + $b64) } })
            }
        }
    }

    $m = 0
    foreach ($a in @($audioItems)) {
        $m++
        $txt = '音频' + $m + ' / reference audio ' + $m + ': <Audio ' + $m + '>.'
        $txt += ' Use it only as a voice-timbre reference for the character who speaks in the original prompt. Never copy this audio as the finished soundtrack, never stretch it over several shots, and never guess what it says.'
        $desc = ''
        if ($a -and $a.desc) { $desc = [string]$a.desc }
        if ($desc) { $txt += ' 这个声音的特点：' + $desc }
        $content.Add(@{ type = 'text'; text = $txt })
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sendReq = {
        param([string]$headText)
        $content[0] = @{ type = 'text'; text = $headText }
        $pl = @{
            model       = 'h3'
            max_tokens  = $maxTok
            temperature = 0.7
            top_p       = 0.8
            top_k       = 20
            messages    = @(
                @{ role = 'system'; content = $sys },
                @{ role = 'user'; content = $content.ToArray() }
            )
        }
        if ($script:H3Think) { $pl['chat_template_kwargs'] = @{ enable_thinking = $false } }
        $bd = $pl | ConvertTo-Json -Depth 12 -Compress
        Invoke-RestMethod -Uri "http://127.0.0.1:$($script:H3Port)/v1/chat/completions" `
            -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($bd)) `
            -ContentType 'application/json; charset=utf-8' -TimeoutSec 900
    }
    $raw = . $sendReq $head

    $text = ''
    try { $text = [string]$raw.choices[0].message.content } catch { }
    $text = $text.Trim()

    # 末镜没结束时间、或者没覆盖到总时长，粘进 H3 后半段就是空的，重写一次
    if (-not $isChain -and $dur -ge 4) {
        $cov = Test-H3ShotCoverage $text $dur
        if ($cov.shots -ge 1 -and (-not $cov.ok)) {
            $why = if ($cov.shots -ge 3 -and $cov.avg -lt 1.8) { '切成了一秒一镜，' + $cov.shots + ' 个镜头平均每镜只有 ' + $cov.avg + 's' }
                   elseif (-not $cov.hasEnd) { '末镜连结束时间都没给' }
                   else { '末镜只排到 ' + $cov.lastTc + 's' }
            Write-Host ('[H3] 镜头不合格：' + $why + '（总长 ' + $dur + 's），重写一次') -ForegroundColor Yellow
            $fix = "`nYour previous answer failed the shot timing check: " + $why + ", while the total duration is " + $dur.ToString('0.0') + "s. Rewrite the whole answer with the same content but fix the pacing: use " + $minShots + " to " + $maxShots + " shots, each running 2.5 to 6 seconds, open every shot with both timecodes, make them contiguous, and end the last shot exactly at " + $durTc + ".`n"
            try {
                $raw2 = . $sendReq ($head + $fix)
                $t2 = [string]$raw2.choices[0].message.content
                if ($t2) {
                    $cov2 = Test-H3ShotCoverage $t2 $dur
                    if ($cov2.lastEnd -gt $cov.lastEnd -or ($cov2.hasEnd -and -not $cov.hasEnd)) {
                        $raw = $raw2; $text = $t2.Trim()
                        Write-Host ('[H3] 重写后覆盖到 ' + $cov2.lastTc + 's') -ForegroundColor DarkGray
                    }
                }
            } catch { Write-Host ('[H3] 重写失败：' + $_.Exception.Message) -ForegroundColor Yellow }
        }
    }

    $cleanText = Clear-PhantomRefs $text $nImg $nVid $nAud $g.sections
    $sw.Stop()
    # 原稿没写盔甲，模型爱自己给反派生一身 armor，直接换成 clothing
    if (-not $isChain -and $orig -notmatch '甲|盔|armo') {
        $b4 = $cleanText
        $cleanText = [regex]::Replace($cleanText, '\barmou?r\b', 'clothing', 'IgnoreCase')
        if ($cleanText -ne $b4) { Write-Host '[H3] 已把模型自造的 armor 改成 clothing' -ForegroundColor DarkYellow }
    }
    if ($cleanText.Trim() -ne $text) { Write-Host '[H3] 已清掉模型虚构的参考标签' -ForegroundColor Yellow }

    if ($isChain) {
        $before = $cleanText
        $cleanText = Repair-ChainSeparators $cleanText
        $cnt = ([regex]::Matches($cleanText, '(?m)^integrated_multimodal_description')).Count
        Write-Host ('[H3] 接龙分段 ' + $cnt + ' 段（计划 ' + $nSeg + ' 段，每段约 ' + $ps + ' 秒）') -ForegroundColor DarkGray
        if ($cnt -lt $nSeg) { Write-Host '[H3] 实际段数比计划少，模型把内容并段了' -ForegroundColor Yellow }
    }

    # R2V 的首行是硬结构，模型经常会重排或降级角色，直接用我们自己的声明覆盖
    if ($guideId -eq 'r2v10eros' -and $invLines.Count -gt 0) {
        $decl = (($invLines | ForEach-Object { ([string]$_).TrimStart('-', ' ').TrimEnd('.') }) -join '. ') + '.'
        $k = $cleanText.IndexOf('integrated_multimodal_description')
        if ($k -ge 0) { $cleanText = $decl + "`n`n" + $cleanText.Substring($k) }
        else { $cleanText = $decl + "`n`n" + $cleanText }
        Write-Host '[H3] 首行已按素材清单重写' -ForegroundColor DarkGray
    }
    $pt = 0; $ct = 0
    try { $pt = [int]$raw.usage.prompt_tokens; $ct = [int]$raw.usage.completion_tokens } catch { }
    return [pscustomobject]@{
        text   = $cleanText.Trim()
        prompt = $pt
        completion = $ct
        seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        images = $i
    }
}

function Invoke-H3Models($req, $res) {
    $list = @()
    foreach ($m in (Get-H3List)) {
        $ok = (Test-Path -LiteralPath $m.model) -and ((-not $m.mmproj) -or (Test-Path -LiteralPath $m.mmproj))
        $list += [pscustomobject]@{
            id = $m.id; name = $m.name; fit = $m.fit; note = $m.note
            ctx = $m.ctx; ready = $ok; current = ($m.id -eq $script:H3ModelId)
        }
    }
    $guides = @()
    foreach ($g in $script:GuideCatalog) {
        $guides += [pscustomobject]@{
            id = $g.id; name = $g.name; tag = $g.tag; note = $g.note
            ready = [bool](Test-Path -LiteralPath $g.file); current = ($g.id -eq $script:GuideId)
        }
    }
    Send-Json $res @{ ok = $true; models = $list; guides = $guides; guide = $script:GuideId }
}

function Invoke-SetH3Model($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $e = Get-H3Entry ([string]$p.id)
    if (-not $e) { Send-Json $res @{ ok = $false; error = '没有这个模型' } 400; return }
    if (-not ((Test-Path -LiteralPath $e.model) -and ((-not $e.mmproj) -or (Test-Path -LiteralPath $e.mmproj)))) {
        Send-Json $res @{ ok = $false; error = ('模型文件缺失：' + (Split-Path $e.model -Leaf)) } 400
        return
    }
    $script:H3ModelId = $e.id
    [void](Resolve-H3Model)
    Stop-H3Server
    Write-Host ('[H3] 已切换模型：' + $e.name + '（' + $e.fit + '）') -ForegroundColor Cyan
    Send-Json $res @{ ok = $true; id = $e.id; name = $e.name; fit = $e.fit; ctx = $e.ctx }
}

function Invoke-H3Upload($req, $res) {
    $name = $req.QueryString['name']
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'ref' }
    try { $name = [Uri]::UnescapeDataString($name) } catch { }
    $ext = [IO.Path]::GetExtension($name).ToLower()
    $ext = ($ext -replace '[^a-z0-9.]', '')
    if ([string]::IsNullOrWhiteSpace($ext) -or $ext -eq '.') {
        $ct = [string]$req.ContentType
        $ext = if ($ct -like '*png*') { '.png' }
        elseif ($ct -like '*webp*') { '.webp' }
        elseif ($ct -like '*mp4*') { '.mp4' }
        elseif ($ct -like '*quicktime*') { '.mov' }
        elseif ($ct -like '*webm*') { '.webm' }
        else { '.jpg' }
    }
    $safe = [guid]::NewGuid().ToString('N').Substring(0, 10)
    $dest = Join-Path $script:H3RefDir ($safe + $ext)
    $fs = [IO.File]::Create($dest)
    try { $req.InputStream.CopyTo($fs) } finally { $fs.Close() }
    $fi = Get-Item -LiteralPath $dest
    Write-Host ('[H3] 参考素材 ' + $name + ' ' + [math]::Round($fi.Length / 1KB, 0) + 'KB')
    Send-Json $res @{ ok = $true; file = ($safe + $ext); name = $name; size = $fi.Length }
}

# ---------- 资产图提示词（反推 / 潦草扩写） ----------
$script:ImgRefDir = Join-Path $Work 'imgrefs'
if (-not (Test-Path -LiteralPath $script:ImgRefDir)) { New-Item -ItemType Directory -Force -Path $script:ImgRefDir | Out-Null }
Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue

function Get-ImagePayload([string]$path, [int]$max = 1024) {
    $img = $null
    try { $img = [System.Drawing.Image]::FromFile($path) } catch { return $null }
    try {
        $w = $img.Width; $h = $img.Height
        $scale = [Math]::Min(1.0, $max / [double]([Math]::Max($w, $h)))
        $nw = [Math]::Max(1, [int]($w * $scale))
        $nh = [Math]::Max(1, [int]($h * $scale))
        $bmp = New-Object System.Drawing.Bitmap($nw, $nh)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.DrawImage($img, 0, 0, $nw, $nh)
        $g.Dispose()
        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Jpeg)
        $bmp.Dispose()
        $b64 = [Convert]::ToBase64String($ms.ToArray())
        $ms.Dispose()
        $a = $w; $b = $h
        while ($b -ne 0) { $t = $a % $b; $a = $b; $b = $t }
        $gcd = [Math]::Max(1, $a)
        return [pscustomobject]@{
            b64 = $b64; w = $w; h = $h
            ratio = ('' + [int]($w / $gcd) + ':' + [int]($h / $gcd))
        }
    }
    finally { if ($img) { $img.Dispose() } }
}

function Get-ColorPalette([string]$path, [int]$top = 3) {
    $img = $null
    try { $img = [System.Drawing.Image]::FromFile($path) } catch { return @() }
    $bmp = $null
    try {
        $n = 48
        $bmp = New-Object System.Drawing.Bitmap($n, $n)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.DrawImage($img, 0, 0, $n, $n)
        $g.Dispose()
        $bucket = @{}
        $total = 0
        for ($y = 0; $y -lt $n; $y++) {
            for ($x = 0; $x -lt $n; $x++) {
                $c = $bmp.GetPixel($x, $y)
                $key = ('{0}_{1}_{2}' -f [int]($c.R / 40), [int]($c.G / 40), [int]($c.B / 40))
                if (-not $bucket.ContainsKey($key)) { $bucket[$key] = @{ n = 0; r = 0; g = 0; b = 0 } }
                $b2 = $bucket[$key]
                $b2.n++; $b2.r += $c.R; $b2.g += $c.G; $b2.b += $c.B
                $total++
            }
        }
        $sorted = $bucket.Values | Sort-Object { -$_.n }
        $picked = @()
        foreach ($b2 in $sorted) {
            $r = [int]($b2.r / $b2.n); $gg = [int]($b2.g / $b2.n); $bb = [int]($b2.b / $b2.n)
            $far = $true
            foreach ($pk in $picked) {
                $dr = $r - $pk.r; $dg = $gg - $pk.g; $db = $bb - $pk.b
                if ([Math]::Sqrt($dr * $dr + $dg * $dg + $db * $db) -lt 55) { $far = $false; break }
            }
            if (-not $far) { continue }
            $picked += [pscustomobject]@{
                r = $r; g = $gg; b = $bb
                hex = ('#{0:X2}{1:X2}{2:X2}' -f $r, $gg, $bb)
                w = 0; pct = 0
            }
            if ($picked.Count -ge $top) { break }
        }
        # 第二遍：把所有色块（含没被选中的近似色）并入最近的选中色，占比才准
        foreach ($b2 in $bucket.Values) {
            $r = [int]($b2.r / $b2.n); $gg = [int]($b2.g / $b2.n); $bb = [int]($b2.b / $b2.n)
            $bi = 0; $bd = 1e9
            for ($i = 0; $i -lt $picked.Count; $i++) {
                $dr = $r - $picked[$i].r; $dg = $gg - $picked[$i].g; $db = $bb - $picked[$i].b
                $dd = $dr * $dr + $dg * $dg + $db * $db
                if ($dd -lt $bd) { $bd = $dd; $bi = $i }
            }
            if ($picked.Count) { $picked[$bi].w += $b2.n }
        }
        foreach ($pk in $picked) { $pk.pct = [int][Math]::Round(100.0 * $pk.w / $total) }
        return ($picked | Where-Object { $_.pct -ge 3 })
    }
    catch { return @() }
    finally { if ($bmp) { $bmp.Dispose() }; if ($img) { $img.Dispose() } }
}

function Format-RatioHint([int]$w, [int]$h) {
    if ($w -le 0 -or $h -le 0) { return '' }
    $v = $w / [double]$h
    $pairs = @('21:9', '2.39:1', '2:1', '16:9', '3:2', '4:3', '1:1', '4:5', '3:4', '2:3', '9:16')
    $best = ''; $bd = 99.0
    foreach ($p in $pairs) {
        $ab = $p.Split(':')
        $x = [int]$ab[0] / [double]([int]$ab[1])
        $d = [Math]::Abs([Math]::Log($v / $x))
        if ($d -lt $bd) { $bd = $d; $best = $p }
    }
    return $best
}

function Compose-ImgPromptFromDims($d) {
    $bits = New-Object 'System.Collections.Generic.List[string]'
    $framing = @()
    if ($d.shot) { $framing += ([string]$d.shot).Trim().TrimEnd('。', '，', '；') }
    if ($d.angle) { $framing += ([string]$d.angle).Trim().TrimEnd('。', '，', '；') }
    if ($framing.Count) { $bits.Add(($framing -join '，')) }
    $compTxt = ([string]$d.composition).Trim().TrimEnd('。', '；')
    # 主体已经占 60% 以上（或写着"大部分""占满"），就别再说"留白较多"，两句打架
    $bigSubj = (($d.shot -match '(\d{2,3})\s*%') -and ([int]$Matches[1] -ge 60)) -or ($d.shot -match '大部分|大半|占满|几乎占满')
    if ($bigSubj) {
        $compTxt = $compTxt -replace '[，,]?\s*[^，。；]*留白[^，。；]*', ''
    }
    $subjTxt = ([string]$d.subject).Trim().TrimEnd('。', '；')
    # 同一句里"表情紧张…表情严肃"只留第一个
    $ex = [regex]::Matches($subjTxt, '表情[^，。；]{1,8}')
    if ($ex.Count -gt 1) {
        for ($i = $ex.Count - 1; $i -ge 1; $i--) { $subjTxt = $subjTxt.Remove($ex[$i].Index, $ex[$i].Length) }
    }
    $sceneTxt = ([string]$d.scene).Trim().TrimEnd('。', '；')
    foreach ($v in @($compTxt, $subjTxt, $sceneTxt)) {
        if ($v) { $bits.Add($v) }
    }
    $fg = ([string]$d.foreground).Trim().TrimEnd('。', '；')
    if ($fg -and $fg -notmatch '^(无|没有|无前景|none|None)$') {
        $bits.Add('前景' + $fg + '，虚到只剩轮廓，压出空间层次')
    }
    if ($d.light) {
        # 光那句里混进"方向为仰拍"这种机位词，读着是病句，剔掉
        $lt = ([string]$d.light).Trim().TrimEnd('。', '；')
        $lt = $lt -replace '[，,]?\s*方向为(?:仰拍|俯拍|平视|顶拍|正拍|侧拍)[^，。；]*', ''
        $lt = $lt.Replace('方向为', '来自')
        $lt = $lt -replace '^(?:仰拍|俯拍|平视)[，,]', ''
        if ($lt) { $bits.Add($lt) }
    }
    $pal = @($d.palette) | Where-Object { $_ } | ForEach-Object { (([string]$_).Trim().TrimEnd('。', '；') -replace '\s*｜\s*', '，') -replace '，\s+', '，' }
    if ($d.paletteNote) { $bits.Add([string]$d.paletteNote) }
    elseif ($pal.Count) { $bits.Add('配色上，' + ($pal -join '；')) }
    if ($d.texture) { $bits.Add(([string]$d.texture).Trim().TrimEnd('。', '；')) }
    if ($d.style) {
        $st = ([string]$d.style).Trim().TrimEnd('。', '；')
        # 风格句说"暖色调为主"，可实测主色是青绿暗调，按取色结果把冷暖掰回来
        if ($pal.Count) {
            $hm = [regex]::Match([string]$pal[0], '#([0-9A-Fa-f]{6})')
            if ($hm.Success) {
                $hex = $hm.Groups[1].Value
                $rr = [Convert]::ToInt32($hex.Substring(0, 2), 16)
                $bb = [Convert]::ToInt32($hex.Substring(4, 2), 16)
                if (($bb - $rr) -ge 20) {
                    $st = $st.Replace('暖色调', '冷色调').Replace('色调偏暖', '色调偏冷').Replace('暖调', '冷调')
                }
                elseif (($rr - $bb) -ge 20) {
                    $st = $st.Replace('冷色调', '暖色调').Replace('色调偏冷', '色调偏暖').Replace('冷调', '暖调')
                }
            }
        }
        $bits.Add('整体是' + $st)
    }
    if ($bits.Count -eq 0) { return '' }
    $txt = ($bits -join '。') + '。'
    $txt = $txt -replace '，，+', '，' -replace '。，', '。' -replace '，。', '。' -replace '。。+', '。'
    # 去掉完全重复的短句，避免"表情严肃…表情严肃"这种车轱辘话
    $seen = @{}
    $out = New-Object 'System.Collections.Generic.List[string]'
    foreach ($cl in ($txt -split '。')) {
        if ([string]::IsNullOrWhiteSpace($cl)) { continue }
        $keepParts = @()
        foreach ($seg in ($cl -split '，')) {
            $s2 = $seg.Trim()
            if (-not $s2) { continue }
            $key = $s2.TrimEnd('。', '，')
            if ($key.Length -ge 4 -and $seen.ContainsKey($key)) { continue }
            if ($key.Length -ge 4) { $seen[$key] = 1 }
            $keepParts += $s2
        }
        if ($keepParts.Count) { $out.Add(($keepParts -join '，')) }
    }
    $res = (($out -join '。') + '。')
    # 全篇只留一个"表情X"（保留主体段里的那个），避免"表情丰富…表情痛苦"
    $exm = [regex]::Matches($res, '表情[^，。；]{1,8}')
    if ($exm.Count -gt 1) {
        for ($i = $exm.Count - 2; $i -ge 0; $i--) { $res = $res.Remove($exm[$i].Index, $exm[$i].Length) }
    }
    $res = $res -replace '，，+', '，' -replace '。，', '。' -replace '，。', '。'
    return $res
}

function Invoke-VisionImageReverse([string]$path) {
    $p = Get-ImagePayload $path 1024
    if (-not $p) { return $null }
    $instruction = @'
你是电影摄影指导兼图像拆解师。看这张图，只输出一个 JSON 对象，不要解释、不要代码块、不要多余文字。每个字段都必须填，不能空。
{"style":"媒介与写实程度（摄影/电影剧照/插画/3D）、清晰度、颗粒、色彩科学，30字内","shot":"景别：特写/近景/中景/全景/空景，主体占画面多大比例，20字内","angle":"机位与透视：平视/仰拍/俯拍、正侧背、离主体远近，20字内","composition":"画面结构：主体落在哪个位置、前中后景如何分层、留白在哪，35字内","subject":"主体是谁或是什么、几个、朝向、姿态、服装与材质、表情或动作，50字内；没有人就写物品","scene":"背景与环境：具体是什么、有哪些能辨认的物件、纵深和虚化程度，40字内","foreground":"前景里挡在镜头前或飘着的东西：花瓣、纸片、灰尘、雨雪、水汽、玻璃反光、掠过的路人，逐个写是什么、在画面哪个位置、虚到什么程度，40字内；确实一件都没有才写 无","light":"主光方向与软硬、明暗比、补光与轮廓光、高光落在哪，40字内","color":"主色、辅色、背景色分别是什么、各在画面哪个位置，30字内","palette":["#色值｜用在哪｜占比"],"texture":"质感：颗粒、镜头脏点、材质触感、锐度，25字内","tip":"最容易被生图模型画错的一点，25字内","prompt":"200-300字的中文成品提示词"}
铁律：
一、只写画面里看得见、或有光学依据能推出来的东西。背景虚成一片色就写"背景是一块偏青的暗面"，绝对不许编造街景、房间、地点、天气、时间。
二、前景里飘着的、挡在镜头前的东西必须写进 foreground，这是画面氛围的关键，漏了就不像。看到主体脸前、画面边缘、角落里有模糊的浅色或深色团块压着画面，那就是前景飘落物或遮挡物，要写出来（花瓣、纸片、灰烬、雨雪、水汽、玻璃反光）。
三、每条信息只写一次。同一个人的表情、同一件衣服、同一个颜色，前文写过就不再重复。
四、只说正面描述，不写"不要""没有"（foreground 的空值除外）。
五、不写 8k、超清、大师之作、杰作、获奖作品；不写"如图""参考这张"。
六、焦距光圈只能写"约 50mm 的透视感""浅景深"这类推测说法。
七、prompt 要成段散文，主语明确、有动作有光；顺序是 景别机位 → 主体 → 环境 → 前景 → 光的方向软硬 → 材质触感 → 主色辅色点缀各占多少分别在哪。
'@
    $content = @(
        @{ type = 'text'; text = $instruction },
        @{ type = 'image_url'; image_url = @{ url = ('data:image/jpeg;base64,' + $p.b64) } }
    )
    $payload = @{
        model = 'qwen-vl'; max_tokens = 1100; temperature = 0.2
        messages = @(@{ role = 'user'; content = $content })
    }
    if ($script:VisionThink) { $payload['chat_template_kwargs'] = @{ enable_thinking = $false } }
    $body = $payload | ConvertTo-Json -Depth 12 -Compress
    $raw = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:VisionPort)/v1/chat/completions" -Method Post `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 600
    $text = ''
    try { $text = [string]$raw.choices[0].message.content } catch { }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $clean = $text -replace '```json', '' -replace '```', ''
    $s = $clean.IndexOf('{'); $e = $clean.LastIndexOf('}')
    if ($s -ge 0 -and $e -gt $s) { $clean = $clean.Substring($s, $e - $s + 1) }
    $obj = $null
    try { $obj = $clean | ConvertFrom-Json } catch { }
    if (-not $obj) {
        return [pscustomobject]@{ style = ''; color = ''; composition = ''; scene = ''; subject = ''
            shot = ''; angle = ''; foreground = ''; texture = ''; lens = ''
            light = ''; palette = @(); prompt = ($text.Trim()); tip = '' }
    }
    return $obj
}

function Invoke-ImgUpload($req, $res) {
    $name = $req.QueryString['name']
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'img' }
    try { $name = [Uri]::UnescapeDataString($name) } catch { }
    $ext = [IO.Path]::GetExtension($name).ToLower()
    $ext = ($ext -replace '[^a-z0-9.]', '')
    if ([string]::IsNullOrWhiteSpace($ext) -or $ext -eq '.') {
        $ct = [string]$req.ContentType
        $ext = if ($ct -like '*png*') { '.png' } elseif ($ct -like '*webp*') { '.webp' } else { '.jpg' }
    }
    $safe = [guid]::NewGuid().ToString('N').Substring(0, 10)
    $dest = Join-Path $script:ImgRefDir ($safe + $ext)
    $fs = [IO.File]::Create($dest)
    try { $req.InputStream.CopyTo($fs) } finally { $fs.Close() }
    $fi = Get-Item -LiteralPath $dest
    if ($fi.Length -lt 1024) { Send-Json $res @{ ok = $false; error = '图片好像没传上来' } 400; return }
    Write-Host ('[资产图] 收到 ' + $name + '  ' + [math]::Round($fi.Length / 1KB, 0) + 'KB')
    # 只留最近 20 张
    try {
        $old = Get-ChildItem -LiteralPath $script:ImgRefDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
        if ($old.Count -gt 20) { $old | Select-Object -Skip 20 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } }
    } catch { }
    Send-Json $res @{ ok = $true; file = ($safe + $ext); url = ('/imgrefs/' + $safe + $ext); size = $fi.Length }
}

function Invoke-ImgReverse($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $fn = ([string]$p.file) -replace '[^\w\-.]', ''
    if (-not $fn) { Send-Json $res @{ ok = $false; error = '先拖一张图进来' } 400; return }
    $path = Join-Path $script:ImgRefDir $fn
    if (-not (Test-Path -LiteralPath $path)) { Send-Json $res @{ ok = $false; error = '图片不在了，重新拖一张' } 404; return }

    $st = Start-VisionServer
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '视觉运行时没装好，请确认 runtime\llama 目录里有 llama-server.exe' }
            'nomodel' { '视觉模型文件缺失，请确认 models\qwen-vl-7b 目录完整' }
            'nommproj' { '视觉模型的图像模块缺失（mmproj 文件）' }
            'exit' { '视觉模型启动后立刻退出，多半是显存不够。先关掉 ComfyUI 再试' }
            'timeout' { '视觉模型加载超时，可能显存不足' }
            default { '视觉模型启动失败' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    Write-Host '[资产图] 开始反推'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $d = Invoke-VisionImageReverse $path }
    catch { Send-Json $res @{ ok = $false; error = ('反推失败：' + $_.Exception.Message) } 500; return }
    $sw.Stop()
    if (-not $d) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    $ratio = ''
    try {
        $pm = Get-ImagePayload $path 512
        if ($pm) { $ratio = Format-RatioHint $pm.w $pm.h }
    } catch { }

    $final = ''
    $pal = @()
    $note = ''
    try {
        $sampled = @(Get-ColorPalette $path 3)
        if ($sampled.Count) {
            $pal = @($sampled | ForEach-Object { $_.hex + '｜约 ' + $_.pct + '%' })
            $nm = @('主色', '次色', '点缀色')
            $segs = @()
            for ($i = 0; $i -lt $sampled.Count; $i++) {
                $segs += ($nm[[Math]::Min($i, 2)] + ' ' + $sampled[$i].hex + ' 约占 ' + $sampled[$i].pct + '%')
            }
            $note = '配色上，' + ($segs -join '、') + '（自原图实测取色）'
        }
    } catch { }
    if (-not $pal.Count) { $pal = @($d.palette) }
    $dd = [pscustomobject]@{
        style = $d.style; shot = $d.shot; angle = $d.angle; composition = $d.composition
        subject = $d.subject; scene = $d.scene; foreground = $d.foreground
        light = $d.light; color = $d.color; texture = $d.texture
        palette = $pal; paletteNote = $note
    }
    try { $final = Compose-ImgPromptFromDims $dd } catch { }
    $mp = ([string]$d.prompt).Trim()
    if ($final.Length -lt 160) { $final = if ($mp) { $mp } else { $final } }

    Send-Json $res @{
        ok = $true; file = $fn
        style = [string]$d.style; color = [string]$d.color; composition = [string]$d.composition
        scene = [string]$d.scene; subject = [string]$d.subject
        shot = [string]$d.shot; angle = [string]$d.angle
        foreground = [string]$d.foreground; texture = [string]$d.texture; lens = [string]$d.lens
        light = [string]$d.light; tip = [string]$d.tip
        palette = @($pal); prompt = $final; ratio = $ratio
        elapsed = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}

function Get-ImgKindRule([string]$kind) {
    switch ($kind) {
        'character' { '这是一张人物定妆照：半身或七分身，人物正对镜头略偏 10 度，自然站姿、重心落在一条腿上，中性或极轻表情；背景用简洁真实的墙面或环境虚化到只剩色块；皮肤要有真实毛孔、细小绒毛和轻微肤色不均，眼白带一点细微血丝，头发有碎发，不出现塑料感和平滑磨皮。' }
        'sheet' { '这是一张角色三视图设定表：中性中灰无缝背景（约 #8A8A8A，亮度五成出头），左侧纵向排三张头肩特写（正面、四分之三侧、正侧），右侧是正面/侧面/背面三个全身像，三个全身头顶齐平、脚底齐平、身高一致、间距均匀；人物零动作、零手势、中性表情、嘴唇自然闭合，背面那张背对镜头不回头；柔和均匀的影棚光，几乎没有硬阴影，画面里不出现任何文字、编号、刻度。画幅按 3:2 横版给。' }
        'grid' { '这是一张 3x3 九宫格角色设定表：细白色等分格线，九格背景都是同一块中性中灰，每格都是同一个人；第一行全身正面、四分之三身、正侧面，第二行头肩特写正面、头向左转 15 度、头向右转 15 度，第三行中性、一个微表情、一个带很小动作的表演；九格的脸、发型、服装、光向完全一致；表情用可拍摄的生理描述写（下颌收紧、下巴抬起、眼睛眯起），不写愤怒、傲慢这类抽象词。画幅按 3:4 竖版给。' }
        'prop' { '这是一张道具/产品图：单件物体居中或略偏，占画面六成左右，微距或等效 50-85mm 的透视，浅景深把背景压成柔和色块；物体材质写到位（金属拉丝的方向、玻璃的折射与边缘高光、织物的纹理与起球、皮革的磨痕与油光）；桌面或台面有真实的接触阴影；布光走大面积柔光箱加一侧轮廓光，高光落在材质转折处。' }
        'scene' { '这是一张场景资产图（空景）：广角、高机位、三分之四俯视，一次把整个空间交代清楚——动线、主要家具或标志物各自在画面哪一块、纵深怎么走；光向写死（主光从哪来、影子投向哪边、色温偏冷还是偏暖）；画面干净，前景和中景完全没有人，只在最远端留三四个很小、背影、重度虚化的人影，看不清脸；画面里不出现文字和标识。画幅按 16:9 给。' }
        default { '' }
    }
}

function Normalize-ImgText([string]$t, [string]$src) {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 占比一律写成百分号：9B 会写"六十 percent""百分之三十"，生图模型读不懂
    $t = $t -replace '(\d{1,3})\s*(?:percent|％|%)', '约 $1%'
    $t = $t -replace '约\s*约', '约'
    $t = $t -replace '百分之\s*(\d{1,3})', '约 $1%'
    $t = $t -replace '百分之(十|二十|三十|四十|五十|六十|七十|八十|九十)', '约 $1%'
    foreach ($p in @(@('二十', 20), @('三十', 30), @('四十', 40), @('五十', 50), @('六十', 60), @('七十', 70), @('八十', 80), @('九十', 90), @('十', 10))) {
        $t = $t -replace ($p[0] + '\s*(?:percent|%)'), ('约 ' + $p[1] + '%')
        $t = $t -replace ('约\s*' + $p[0] + '\s*%'), ('约 ' + $p[1] + '%')
    }
    foreach ($p in @(@('一', 10), @('二', 20), @('三', 30), @('四', 40), @('五', 50), @('六', 60), @('七', 70), @('八', 80), @('九', 90))) {
        $t = $t -replace ($p[0] + '成'), ('约 ' + $p[1] + '%')
    }
    $t = $t -replace '约\s*约\s*', '约 '
    $t = $t -replace '约\s*(\d{1,3})\s*%', '约 $1%'
    $t = $t -replace '约\s*约', '约'
    # 画幅不进正文（画幅由参数框决定）
    $t = $t -replace '，?\s*画面呈比例\s*，?', '，'
    $t = $t -replace '(宽幅|竖幅|横幅)?\s*(十六比九|九比十六|十六比十|四比五|三比四|二比三|一比一|二点三九比一|2\.39:1|21:9|16:9|9:16|4:5|3:4|2:3|1:1)\s*的?', ''
    # 用户明说空镜/没人，模型还是塞人，按段删掉
    if ($src -match '没人|无人|空无一人|空镜|空景|没有行人|看不到人') {
        $keepSeg = @()
        foreach ($seg in ($t -split '，')) {
            if ($seg -match '人影|人物|男子|女子|行人|路人|背影|一个人|三个人|几个人|路人甲') { continue }
            $keepSeg += $seg
        }
        $t = ($keepSeg -join '，')
    }
    return $t
}

function Invoke-ImgPrompt($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $mode = if ($p.mode) { [string]$p.mode } else { 'expand' }
    $src = [string]$p.text
    if ([string]::IsNullOrWhiteSpace($src)) { Send-Json $res @{ ok = $false; error = '先写点东西' } 400; return }
    if ($src.Length -gt 4000) { $src = $src.Substring(0, 4000) }

    $kind = if ($p.kind) { [string]$p.kind } else { 'general' }
    $level = if ($p.level) { [string]$p.level } else { 'medium' }
    $dirs = @()
    if ($p.dirs) { $dirs = @($p.dirs | ForEach-Object { [string]$_ } | Where-Object { $_ }) }

    $st = Start-H3Server
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '写作模型运行时没装好，请确认 runtime\llama 目录里有 llama-server.exe' }
            'nomodel' { '写作模型文件缺失，请到提示词面板换一个模型' }
            'nommproj' { '写作模型的图像模块缺失（mmproj 文件）' }
            'exit' { '写作模型启动后立刻退出，多半是显存不够。先关掉 ComfyUI 再试' }
            'timeout' { '写作模型加载超时，可能显存不足' }
            default { '写作模型启动失败' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    if ($mode -eq 'english') {
        $sys = '你是资深图像提示词翻译。把用户给的中文生图提示词翻成一段自然的英文提示词，直接能粘给 Midjourney、SD、Seedream 这类模型。只输出英文正文一段，不要解释、不要标题、不要引号。保留原有的主体数量、位置、光向、材质、色板占比，不增加原文没有的内容，不写 --ar 之类的参数。'
        $user = $src
    }
    else {
        $dirText = if ($dirs.Count) { ($dirs -join '、') } else { '（没指定，按你判断补最缺的）' }
        $kindRule = Get-ImgKindRule $kind
        $lv = switch ($level) { 'light' { '轻：尽量保留原稿的措辞和意思，只把空词换成能拍出来的具体描述，字数别涨太多。' } 'heavy' { '重：可以整段重写，只要主体、数量、位置、动作不变，质量优先。' } default { '中：保留原稿骨架，把光、材质、色彩补足，删掉互相打架的词。' } }
        $head = '你是商业摄影和概念美术的提示词指导。用户要拿这段提示词去第三方生图模型出资产图，要求成片有真实的质感和氛围，不要 AI 塑料味。'
        $rules = @'
硬规则（违反任何一条都算写坏）：
1 只输出提示词正文一段，不要标题、不要解释、不要 markdown、不要 emoji、不要说"我改了什么"。
2 全部写正面描述，不写"不要""避免""无"这类否定。
3 用有主语有动作的散文，不要逗号堆词。同一个信息只写一次：表情、服装、颜色写过了就不再换个词说第二遍。
4 光必须写清方向、软硬、明暗比（例如 侧上方四十五度硬光、两档衰减、右侧留一道冷色轮廓光）。
5 材质必须写到触感（磨砂、湿润、起毛、拉丝金属、指纹、浮灰、裂纹里的暗色）。
6 给三色色板并写占比，占比一律用百分数写"约 60%"，绝对不许写成"六成""六十成"。三色各自要说清出现在画面哪一块。
7 主体数量、朝向、在画面里的位置（左三分之一、居中、右前景）写死；画面没人就不要加人。
8 只扩充用户勾选的方向。没勾的维度一句带过就行，不要擅自展开成大段。
9 不新增用户没提过的东西：道具、配饰、眼镜、纹身、伤疤、职业线索、天气、地点全部不许编；用户说水泥走廊就只能写水泥走廊，不许自己加街景、房间、镜子。
10 不写画幅比例、不写 8k、超高清、大师之作、杰作、最佳质量、HDR。
11 总长严格 300 到 360 个汉字，写到 360 就收住；超过 380 字算不合格，必须删短。
12 最后一句收在镜头质感和颗粒上。
13 用户明确给的情绪、性格、状态、职业动作必须保留并往强里写：说"凶"就要有压迫感的凶，不许改成"中性""平静""克制"。用户说的道具名称原样沿用，说短刀就是短刀，不许换成匕首、长刀、剑。
14 景别和镜头只能有一个，且不能互相打架：写了全身/站姿全身，就不要写微距、特写、面部大特写；写了微距就不要写全身站立。主体句和镜头句对不上就算写坏。
15 除非用户要求脏、战损、伤痕、旧化，人物脸只写干净的皮肤质感；毛孔、血丝、痘、油光、汗毛这些减分细节一律不写。
'@
        $sys = $head + "`n" + $rules
        if ($kindRule) { $sys += "`n本类型专项要求：" + $kindRule }
        $user = ''
        if ($mode -eq 'refine') {
            $user += "下面是一段已经成稿的提示词，请在保留主体、数量、位置、动作不变的前提下升级它。`n`n原稿：`n" + $src + "`n`n"
        }
        else {
            $user += "下面是我随手写的一句想法，请写成专业提示词。`n`n我的原话：`n" + $src + "`n`n"
        }
        $user += '要补强的方面：' + $dirText + "`n力度：" + $lv + "`n只输出成品提示词正文。"
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $r = Invoke-H3Chat $sys $user 900 0.62 }
    catch { Send-Json $res @{ ok = $false; error = ('生成失败：' + $_.Exception.Message) } 500; return }
    $sw.Stop()
    $txt = [string]$r.text
    $txt = $txt -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
    $txt = $txt.Trim()
    if (-not $txt) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    if ($mode -ne 'english') { $txt = $txt -replace '汗毛', '' -replace '的间', '间' }
    $txt = Normalize-ImgText $txt $src

    # 模型偶尔写超长，在句号处收一下，保证能直接粘给生图模型
    if ($txt.Length -gt 400) {
        $cut = $txt.LastIndexOf('。', [Math]::Min($txt.Length - 1, 380))
        if ($cut -ge 200) { $txt = $txt.Substring(0, $cut + 1) }
    }

    # 英文模式偶尔夹带中文（"镀ing"这种），发现就再修一遍
    if ($mode -eq 'english' -and $txt -match '[\u4e00-\u9fff]') {
        Write-Host '[资产图] 英文稿里混了中文，再修一次' -ForegroundColor DarkGray
        try {
            $fixSys = '你是英文学术润色。下面这段英文图像提示词里混进了中文词，把每个中文词换成对应英文，读起来要像母语者写的，句式和其余内容一律不动。只输出修好的完整英文段落，不要解释。'
            $r2 = Invoke-H3Chat $fixSys $txt 900 0.2
            $t2 = ([string]$r2.text) -replace '```', ''
            $t2 = $t2.Trim()
            if ($t2 -and $t2 -notmatch '[\u4e00-\u9fff]') {
                $txt = $t2
                if ($r2.prompt -or $r2.completion) { $r = [pscustomobject]@{ text = $txt; prompt = ($r.prompt + $r2.prompt); completion = ($r.completion + $r2.completion) } }
            }
        } catch { }
    }

    $ratioHint = ''
    switch ($kind) {
        'sheet' { $ratioHint = '3:2' }
        'grid' { $ratioHint = '3:4' }
        'character' { $ratioHint = '4:5' }
        'prop' { $ratioHint = '4:3' }
        'scene' { $ratioHint = '16:9' }
    }

    Send-Json $res @{
        ok = $true; text = $txt; mode = $mode; kind = $kind
        model = $script:H3ModelId; seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        promptTokens = $r.prompt; completionTokens = $r.completion
        ratio = $ratioHint
    }
}

# 多图组合 → 专业提示词（图1脸 + 图2衣服 + 图3场景 这类）
function Invoke-MultiPrompt($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $desc = [string]$p.desc
    if ([string]::IsNullOrWhiteSpace($desc)) { Send-Json $res @{ ok = $false; error = '先写一句你要怎么组合这些图' } 400; return }
    if ($desc.Length -gt 2000) { $desc = $desc.Substring(0, 2000) }
    $n = 1
    try { if ($p.count) { $n = [int]$p.count } } catch { }
    if ($n -lt 1) { $n = 1 }
    if ($n -gt 9) { $n = 9 }
    $level = if ($p.level) { [string]$p.level } else { 'medium' }

    $st = Start-H3Server
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '写作模型运行时没装好，请确认 runtime\llama 目录里有 llama-server.exe' }
            'nomodel' { '写作模型文件缺失，请到提示词面板换一个模型' }
            'nommproj' { '写作模型的图像模块缺失（mmproj 文件）' }
            'exit' { '写作模型启动后立刻退出，多半是显存不够。先关掉 ComfyUI 再试' }
            'timeout' { '写作模型加载超时，可能显存不足' }
            default { '写作模型启动失败' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    $settings = @'
你是 AI 漫剧剧组的资产图提示词指导。产出的提示词要能直接喂给主流生图和图生图平台：本地 Qwen-Image（千问）、GPT 系列图像模型、即梦 / Seedream、Midjourney、SD 等，所以只写平台无关的自然语言。
用户会拖进若干张参考图（编号 图1…图9），用大白话说怎么组合，例如"图1的脸配图2的身体""图1穿着图2的衣服""图1图2的人物在图3的场景里喝咖啡"。
你要把这句话写成一段专业提示词，并写清每张图负责什么。

只输出两段，两段之间空一行，不要标题、不要 markdown 符号、不要 emoji、不要解释你做了什么。

第一段 提示词正文：300 到 380 个汉字，一段连续的散文，不换行。
1 开头用"面部特征来自图1""身形与体态沿图2""服装取自图3"这种句式把来源绑死；用户没提到的图不要硬塞。
2 光说来源不够：每张图带来的关键特征必须再用文字落实一遍（发色、脸型、布料质感、房间陈设），这样只支持单图的平台也能照着出。
3 主体数量、朝向、站姿坐姿、在画面里的位置写死；谁和谁什么关系、手在做什么、视线看哪里写清。
4 光写方向、软硬和明暗比；材质写到触感；最后给三色色板并写占比，占比用"约 60%"这种百分数，禁止写"六成""大半"。
5 只写正面描述，不出现"不要""避免""没有"；不新增用户没提的道具、配饰、纹身、天气、地点。
6 景别只给一个，并且和主体句对得上；全身就写全身，别又写面部大特写。
7 不写任何平台参数：--ar、--v、<lora:>、步数、CFG 一律不出现；也不写 8k、超清、杰作、大师之作、HDR。

第二段 参考图用法：每张用到的图一行，格式"图N：提供什么 → 多图平台怎么挂（当底图 / 当参考图 / 只取局部）"。最后单独加一行"只支持单图的平台：用图X，其余特征按正文文字走"，X 选信息量最大的那张，一般是有脸的那张。
'@

    $lv = switch ($level) {
        'light' { '轻：保留用户原话的措辞和意图，只把含糊的地方写实。' }
        'heavy' { '重：可以按你的判断重写，只要主体身份和组合关系不变。' }
        default { '中：按用户原意补足光、材质、色板，删掉互相打架的词。' }
    }

    $dirs = @()
    if ($p.dirs) { $dirs = @($p.dirs | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
    $dirText = if ($dirs.Count) { ($dirs -join '、') } else { '（没指定，按你判断补最缺的）' }

    $user = "我上传了 $n 张参考图。我的需求：`n$desc`n`n要补强的方面：$dirText`n" + $lv
    $prev = [string]$p.prev
    if ($prev -and $prev.Trim()) {
        if ($prev.Length -gt 1200) { $prev = $prev.Substring(0, 1200) }
        $user += "`n`n上一版提示词（在它基础上改，保住图和图的绑定关系，别整体重写）：`n" + $prev
    }
    $user += "`n只输出那两段。"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $r = Invoke-H3Chat $settings $user 1200 0.6 }
    catch { Send-Json $res @{ ok = $false; error = ('生成失败：' + $_.Exception.Message) } 500; return }
    $sw.Stop()

    $txt = [string]$r.text
    $txt = $txt -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
    $txt = $txt.Trim()
    if (-not $txt) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    # 模型爱写"约占四成"，统一换成百分数
    $pct = @{ '一' = 10; '二' = 20; '三' = 30; '四' = 40; '五' = 50; '六' = 60; '七' = 70; '八' = 80; '九' = 90 }
    foreach ($k in $pct.Keys) {
        $v = [string]$pct[$k]
        $txt = $txt -replace ('约占' + $k + '成'), ('约占 ' + $v + '%')
        $txt = $txt -replace ($k + '成'), ($v + '%')
    }

    # 模型爱把"图2：…"挤在同一行，拆成一行一张
    $txt = $txt -replace '；\s*图\s*(\d+)\s*[：:]', "`n图`$1："
    $txt = $txt -replace '(?<!\n)\s*只支持单图的平台', "`n只支持单图的平台"

    Send-Json $res @{
        ok = $true; text = $txt; count = $n
        model = $script:H3ModelId; seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        promptTokens = $r.prompt; completionTokens = $r.completion
    }
}

function Invoke-H3Prompt($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $prompt = [string]$p.prompt
    if ([string]::IsNullOrWhiteSpace($prompt)) { Send-Json $res @{ ok = $false; error = '先写点东西，或者点「用当前剧本」把拆解结果填进来' } 400; return }

    $dur = 10.0
    try { if ($p.duration) { $dur = [double]$p.duration } } catch { }
    if ($dur -le 0 -or $dur -gt 3600) { Send-Json $res @{ ok = $false; error = '时长要填 0 到 3600 之间的秒数' } 400; return }

    $maxTok = 3000
    try { if ($p.maxTokens) { $maxTok = [Math]::Min(6000, [Math]::Max(600, [int]$p.maxTokens)) } } catch { }

    # 每段秒数（只有接龙模式用），默认 5 秒
    $perShot = 5.0
    try { if ($p.perShot) { $perShot = [double]$p.perShot } } catch { }
    if ($perShot -lt 3) { $perShot = 3 }
    if ($perShot -gt 15) { $perShot = 15 }

    # 规范二选一：official 六段式 / r2v10eros 四段式
    $guideId = [string]$p.guide
    if ([string]::IsNullOrWhiteSpace($guideId)) { $guideId = $script:GuideId }
    $gEntry = Get-GuideEntry $guideId
    if (-not (Test-Path -LiteralPath $gEntry.file)) {
        Send-Json $res @{ ok = $false; error = ('写作规范文件缺失：' + (Split-Path $gEntry.file -Leaf)) } 500
        return
    }

    $imgPaths = New-Object System.Collections.Generic.List[string]
    $imgRoles = New-Object System.Collections.Generic.List[string]
    $imgWhos = New-Object System.Collections.Generic.List[string]
    $roleList = @()
    if ($p.imageRoles) { $roleList = @($p.imageRoles) }
    $whoList = @()
    if ($p.imageWhos) { $whoList = @($p.imageWhos) }
    $ri = 0
    foreach ($f in @($p.images)) {
        if (-not $f) { continue }
        $rl = ''
        if ($ri -lt $roleList.Count) { $rl = [string]$roleList[$ri] }
        $wh = ''
        if ($ri -lt $whoList.Count) { $wh = [string]$whoList[$ri] }
        $ri++
        $r = Resolve-H3Asset ([string]$f)
        if ($r) { $imgPaths.Add($r); $imgRoles.Add($rl); $imgWhos.Add($wh) }
        else { Write-Host ('[H3] 参考图找不到，已跳过：' + [string]$f) -ForegroundColor Yellow }
    }
    $vidPaths = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($p.videos)) {
        if (-not $f) { continue }
        $r = Resolve-H3Asset ([string]$f)
        if ($r) { $vidPaths.Add($r) } else { Write-Host ('[H3] 参考视频找不到，已跳过：' + [string]$f) -ForegroundColor Yellow }
    }

    # 上下文粗算：规范本身的量三套不一样（官方英文约 4.8k，R2V 约 3k，接龙约 3.2k），每张图约 420，再留输出空间
    $baseTok = if ($guideId -eq 'r2v10eros') { 4000 } elseif ($guideId -eq 'chain') { 3600 } elseif ($guideId -eq 'jm') { 4000 } else { 4800 }
    # 接龙要出 N 段，输出量按段数放大：每段约 200 token
    if ($guideId -eq 'chain') {
        $psv = [Math]::Max(5.0, $perShot)
        $nEst = [int][Math]::Ceiling($dur / $psv)
        if ($nEst -lt 1) { $nEst = 1 }
        $needTok = 240 + $nEst * 200
        if ($maxTok -lt $needTok) { $maxTok = [Math]::Min(6000, $needTok) }
        Write-Host ('[H3] 接龙：总长 ' + $dur + 's，每段 ' + $perShot + 's，约 ' + $nEst + ' 段，输出预算 ' + $maxTok + ' token')
    }
    $est = $baseTok + ($imgPaths.Count + $vidPaths.Count * 8) * 420 + [int]($prompt.Length * 0.8)
    if ($est + $maxTok -gt $script:H3CtxUse - 256) {
        $maxTok = [Math]::Max(600, $script:H3CtxUse - 256 - $est)
        Write-Host ('[H3] 素材偏多，输出长度收紧到 ' + $maxTok + ' token')
    }

    $st = Start-H3Server
    if ($st -ne 'ok') {
        $msg = switch ($st) {
            'noexe' { '运行时缺 llama-server.exe，请确认 runtime\llama 目录完整' }
            'nomodel' { 'H3 写作模型文件缺失，请检查 models\LLM 目录' }
            'nommproj' { '模型缺图像模块（mmproj 文件）' }
            'exit' { '模型启动后立刻退出，基本是显存不够。先关掉 ComfyUI 再试' }
            'timeout' { '模型加载超时，可能显存不足' }
            default { '模型没起来' }
        }
        Send-Json $res @{ ok = $false; error = $msg } 500
        return
    }

    try {
        # 必须用命名参数：位置传数组会被 PowerShell 拆成多个参数，后面全部错位
        $r = Invoke-H3Rewrite -orig $prompt -imagePaths $imgPaths.ToArray() -videoPaths $vidPaths.ToArray() `
            -audioItems @($p.audios) -dur $dur -maxTok $maxTok -guideId $guideId `
            -imageRoles $imgRoles.ToArray() -imageWhos $imgWhos.ToArray() -perShot $perShot
        $segCount = 0
        if ($guideId -eq 'chain') { $segCount = ([regex]::Matches($r.text, '(?m)^integrated_multimodal_description')).Count }
        Send-Json $res @{
            ok = $true; text = $r.text; seconds = $r.seconds
            promptTokens = $r.prompt; completionTokens = $r.completion
            images = $r.images; model = $script:H3ModelId; guide = $guideId
            perShot = $perShot; segments = $segCount
        }
    }
    catch {
        Send-Json $res @{ ok = $false; error = ('改写失败：' + $_.Exception.Message) } 500
    }
}

function Invoke-PromptBuild($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $shots = @($p.shots)
    if ($shots.Count -eq 0) { Send-Json $res @{ ok = $false; error = '还没有拆解结果' } 400; return }

    $format = if ($p.format) { [string]$p.format } else { 'plain' }
    $polish = [bool]$p.polish
    $w = 0; $h = 0; $dur = 0.0
    try { $w = [int]$p.meta.width; $h = [int]$p.meta.height; $dur = [double]$p.meta.duration } catch { }
    $orient = if ($w -ge $h) { '横屏' } else { '竖屏' }

    if ($polish) {
        $st = Start-VisionServer
        if ($st -ne 'ok') {
            Send-Json $res @{ ok = $false; error = '润色需要用视觉模型，点一次「描述画面」把模型叫起来再试' } 500
            return
        }
    }

    $items = New-Object System.Collections.Generic.List[object]
    foreach ($s in $shots) {
        $scene = [string]$s.scene
        $action = [string]$s.action
        $dn = ''
        if ($s.dialogue) { $dn = [string]$s.dialogue }

        if ($polish -and $scene) {
            $q = "把下面这句画面描述改写成给视频生成模型看的提示词句子。规则：只准用原句里已有的信息，不许新增人物、道具、地点、颜色；不许堆砌形容词；不许解释；句子不要以画面中三个字开头。只输出改写后的一句话，30到60字。原句：" + $scene
            try {
                $r = Invoke-ModelText $q 220
                $r = ($r -replace "`r|`n", ' ').Trim()
                if ($r.Length -ge 8) { $scene = $r }
            }
            catch { }
        }

        $items.Add([pscustomobject]@{
                index  = [int]$s.index
                start  = [double]$s.start
                end    = [double]$s.end
                dur    = [double]$s.dur
                shot   = [string]$s.shot
                camera = [string]$s.camera
                scene  = $scene
                action = $action
                line   = $dn
            })
    }

    $sb = New-Object System.Text.StringBuilder
    $fmt1 = '0.0'

    if ($format -eq 'h3') {
        [void]$sb.AppendLine("$orient $($w)x$($h)，总长 $([math]::Round($dur,1)) 秒。")
        [void]$sb.AppendLine('')
        foreach ($it in $items) {
            $a = $it.start.ToString($fmt1, $Inv)
            $b = $it.end.ToString($fmt1, $Inv)
            $cam = if ($it.camera -and $it.camera -ne '固定') { $it.camera } else { '固定机位' }
            $shotName = ($it.shot -replace '→', '转')
            $sceneT = $it.scene.TrimEnd('。', '，', '.', '!', '！')
            $actT = $it.action.TrimEnd('。', '，', '.', '!', '！')
            $seg = "第$($it.index)段（$a-$b 秒），$shotName，$cam：$sceneT"
            if (-not (Test-DupSentence $actT $sceneT)) { $seg += "；$actT" }
            $seg += '。'
            [void]$sb.AppendLine($seg)
        }
    }
    elseif ($format -eq 'seedance') {
        [void]$sb.AppendLine("｜$orient $($w)x$($h)｜共 $($items.Count) 镜｜总长 $([math]::Round($dur,1))s｜")
        [void]$sb.AppendLine('')
        foreach ($it in $items) {
            $cam = if ($it.camera) { $it.camera } else { '固定' }
            $sceneT = $it.scene.TrimEnd('。', '，', '.', '!', '！')
            $actT = $it.action.TrimEnd('。', '，', '.', '!', '！')
            $line = "镜头$($it.index) | $($it.dur.ToString($fmt1, $Inv))s | $($it.shot -replace '→', '转') | $cam | $sceneT"
            if (-not (Test-DupSentence $actT $sceneT)) { $line += " | $actT" }
            if ($it.line) { $line += " | 台词：$($it.line)" }
            [void]$sb.AppendLine($line)
        }
    }
    else {
        [void]$sb.AppendLine("整体：$orient $($w)x$($h)，总长 $([math]::Round($dur,1)) 秒，共 $($items.Count) 段。")
        [void]$sb.AppendLine('')
        foreach ($it in $items) {
            $a = $it.start.ToString($fmt1, $Inv)
            $b = $it.end.ToString($fmt1, $Inv)
            $cam = if ($it.camera) { $it.camera } else { '固定' }
            [void]$sb.AppendLine("第$($it.index)段  $a-$b 秒｜$($it.shot -replace '→', '转')·$cam")
            [void]$sb.AppendLine("画面：$($it.scene)")
            if (-not (Test-DupSentence $it.action $it.scene)) { [void]$sb.AppendLine("变化：$($it.action)") }
            if ($it.line) { [void]$sb.AppendLine("台词：$($it.line)") }
            [void]$sb.AppendLine('')
        }
    }

    Send-Json $res @{
        ok      = $true
        text    = $sb.ToString().TrimEnd()
        format  = $format
        polished = $polish
        count   = $items.Count
    }
}

function Invoke-H3ToCn($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $src = [string]$p.text
    if ([string]::IsNullOrWhiteSpace($src)) { Send-Json $res @{ ok = $false; error = '先生成一版，或者把稿子粘进来' } 400; return }
    if ($src.Length -gt 12000) { $src = $src.Substring(0, 12000) }

    $st = Start-H3Server
    if ($st -ne 'ok') { Send-Json $res @{ ok = $false; error = '写作模型起不来，先确认显存够' } 500; return }

    $sys = @'
你是 MiniMax H3 提示词的中文改写手。把用户给的稿子（可能是英文 H3 提示词、即梦稿、分镜稿或半成品）改写成 H3 官方六段式，正文用中文，段落标题保持英文原样。

输出正好这六段，每段标题单独一行、标题后跟冒号，段落之间空一行，不要 markdown 代码块，不要任何解释：
subject_definitions:
summary:
retention_analysis:
detailed_description:
overall_soundscape:
non_diegetic_music:

铁规则：
1 只改写，不新增情节。镜头数量、先后顺序、时长、台词一个字都不能变，台词保持原来的语言。
2 <Picture N>、<Video N>、<Audio N>、<Subject N> 这些参考编号原样保留，不许增删，也不许编出稿子里没有的编号。
3 全部用正面描述。H3 跑 CFG 1，没有负面分支，写"不要""避免""没有"等于没写，改成"手一直垂在身侧"这种正面说法。
4 detailed_description 里每个镜头都要写全：时间码、景别（起点→落点）、运镜（机位＋方式＋速度＋方向）、动作、反馈（位移／环境反应／代价）。相邻镜头的景别必须有落差。
5 说话人统一标 (S1)、(S2)，同一个人全篇同一个编号。
6 overall_soundscape 写画面内的环境声与拟音（脚步、衣料、金属、风、水），non_diegetic_music 写配乐，两段不许互相重复，也不许复述画面动作。
7 不写画幅比例、分辨率、帧率、模型名、采样参数、负面清单。
8 中文要具体、能拍出来，不写"氛围感""大片感""震撼"这种空词。
9 retention_analysis 写的不是平台数据，是"参考素材里哪些特征必须保留、保留到什么程度"（脸型、发型、服装颜色与纹样、光位、道具做旧程度）。没有参考图时，写主体、服装、场景的固定特征怎么在镜头之间保持一致，别写观众留存、完播这类词。
10 时间码照原稿的字面写：原稿写 4-7 秒就写 4-7 秒，不许读成"四个到七个秒"。summary 里不要复述一遍所有时间码，只说几镜、总长、怎么起承转合。
11 运镜只写一种动作。写了机位固定就别再写推进、跟拍、摇移；写了缓慢推进就不要再说机位不动。
12 正文除六个段落标题外必须是中文。不许出现整段英文，也不许写"Summary of the scene:"这种英文导语，标题冒号后面直接写中文。
13 summary 只概括 detailed_description 已经写到的内容，不许新增原稿没有的收尾动作；原稿的关键收尾（例如把刀架在脖子上）必须落到 detailed_description 的最后一镜。
14 最后一镜的开始时间必须早于总时长。原稿没写总时长时，总时长按最后一镜的结束时间算，不许自己编一个比最后一镜还短的时长。
15 原稿没提配乐，non_diegetic_music 就只写"无（N/A）"四个字。不许自己加鼓点、弦乐、低频压迫感这类配乐描述；原稿写了配乐才照原意写。
16 retention_analysis 只写原稿或参考图里确实出现过的特征。原稿没提服装颜色、面料、光位、做旧程度，就写"以上述主体与场景为准，跨镜保持一致"，不许编具体颜色、光源方位和材质工艺。
'@

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $r = Invoke-H3Chat $sys $src 4200 0.35 }
    catch { Send-Json $res @{ ok = $false; error = ('改写失败：' + $_.Exception.Message) } 500; return }
    $sw.Stop()

    $txt = ([string]$r.text) -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
    $txt = $txt.Trim()
    if (-not $txt) { Send-Json $res @{ ok = $false; error = '模型没有返回内容' } 500; return }

    # 4B 在英文段落标题的语境里很容易整篇写成英文，检测到就强制翻一遍中文
    $cjk = ([regex]::Matches($txt, '[\u4e00-\u9fff]')).Count
    $lat = ([regex]::Matches($txt, '[A-Za-z]')).Count
    $langFixed = $false
    if ($cjk -lt 300 -and $lat -gt 700) {
        Write-Host '[H3-中文] 模型写成了英文，强制再翻一遍' -ForegroundColor DarkYellow
        try {
            $fixSys = '你是中英翻译。下面是一份 H3 六段式提示词，把每个段落标题下面的正文全部译成中文。六个英文段落标题（subject_definitions、summary、retention_analysis、detailed_description、overall_soundscape、non_diegetic_music）原样保留，标题后面直接跟中文。时间码、<Subject N> <Picture N> <Audio N> 这类编号、数字、英文专名原样保留。不增删内容、不改镜头顺序、不加解释，只输出六段。'
            $r2 = Invoke-H3Chat $fixSys $txt 4200 0.2
            $t2 = ([string]$r2.text) -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
            $t2 = $t2.Trim()
            $cjk2 = ([regex]::Matches($t2, '[\u4e00-\u9fff]')).Count
            if ($t2 -and $cjk2 -gt ($cjk + 200)) {
                $txt = $t2
                $langFixed = $true
            }
        } catch { }
    }

    $secs = @('subject_definitions', 'summary', 'retention_analysis', 'detailed_description', 'overall_soundscape', 'non_diegetic_music')
    $got = 0
    foreach ($s in $secs) { if ($txt -match ('(?m)^\s*' + [regex]::Escape($s))) { $got++ } }

    Send-Json $res @{
        ok = $true; text = $txt; sections = $got; cnFixed = $langFixed
        seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        promptTokens = $r.prompt; completionTokens = $r.completion
    }
}

function Get-FightTech([string]$style) {
    $lines = switch ($style) {
        'xianxia' { @(
            '底模    01_PRISM_画质第一_int8（19.5G，内存 ≥32G 靠换页，慢但画质第一）'
            '加速 LoRA 不挂。PRISM 不是蒸馏版，叠加速 LoRA 会过曝发灰'
            '采样器  res_multistep（20 步档官方推荐）'
            '步数    20 = 调度器 19 + SigmaRefiner 1'
            '分辨率  768×1344 竖屏，megapixels 1.05'
            '其余    sol-attn tau 1.20 / 0.20→1.00 / min_tokens 12288；SigmaShift video 10 / audio 3'
        ) }
        'anime' { @(
            '底模    02_DaSiWaV3_运镜氛围_int8（19.5G，运镜最灵）'
            '加速 LoRA 不挂，它自带蒸馏，再叠只会发灰'
            '采样器  euler（3-4 步极速档就用它，别改）'
            '步数    4 = 调度器 3 + SigmaRefiner 1'
            '分辨率  576×1024 竖屏，megapixels 0.6'
        ) }
        'gun' { @(
            '底模    05_Singularity_w4a8（11.0G）'
            '加速 LoRA Pika 8步 ref2va 版，强度 1.0'
            '采样器  res_multistep'
            '步数    8 = 7 + 1'
            '分辨率  576×1024；爆炸段把 megapixels 降到 0.5，不然火星子糊成一片'
            '其余    sol-attn tau 1.20；SigmaShift 10 / 3'
        ) }
        default { @(
            '底模    05_Singularity_w4a8（11.0G，8G 卡跑得动，打斗首选）'
            '加速 LoRA Pika 8步 ref2va 版，强度 1.0；别挂 fl2v_turbo，那是另一分支，挂了会废'
            '采样器  res_multistep（8 步档官方推荐；只有 3-4 步极速档才用 euler）'
            '步数    8 = 调度器 7 + SigmaRefiner 1（少填 1 步一定动作糊）'
            '分辨率  576×1024 竖屏，megapixels 0.6，短边 ≥384（256 必崩）'
            '其余    sol-attn tau 1.20 / 0.20→1.00 / min_tokens 12288；SigmaShift video 10 / audio 3'
        ) }
    }
    $cloud = @(
        '云端对照：Seedance 2.0 Mini → 9:16·720×1280·24fps·单镜 4-6 秒·参考图模式·音频关；'
        '2.0 Mini 容易回到正面列阵，正文开头写「0 秒已在高速交战，无站立展示」；'
        '2.0 Pro 删开场空间展示，首镜从攻击已进入一米开始；2.5 明写「正常速度，不用慢动作」；'
        'H3 走六段式或接龙，台词按 4.5 字/秒算容量'
    )
    return ($lines -join "`n") + "`n" + ($cloud -join "`n")
}

function Fix-WeaponName([string]$t, [string]$src) {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 原稿说短刀，模型爱自己换成长刀/匕首/剑，甚至编出"备用匕首"，按原稿统一回来
    $cands = @('短刀', '长刀', '弯刀', '砍刀', '钢刀', '匕首', '短剑', '长剑', '铁剑', '长枪', '铁棍', '长棍', '双刀')
    $keep = ''
    foreach ($c in $cands) { if ($src -like ('*' + $c + '*')) { $keep = $c; break } }
    if (-not $keep) { return $t }
    foreach ($c in $cands) { if ($c -ne $keep) { $t = $t.Replace($c, $keep) } }
    if ($keep -notlike '*剑*') {
        $unit = $keep.Substring($keep.Length - 1)
        foreach ($suf in @('尖', '刃', '身', '锋', '柄', '势', '光', '影', '气', '招')) { $t = $t.Replace('剑' + $suf, $unit + $suf) }
        $t = $t.Replace('刀剑', $keep)
    }
    else {
        foreach ($suf in @('尖', '刃', '身', '锋', '柄', '势', '光', '影', '气', '招')) { $t = $t.Replace('刀' + $suf, '剑' + $suf) }
    }
    $t = $t.Replace('备用的' + $keep, $keep).Replace('备用' + $keep, $keep)
    return $t
}

function Get-WeaponBinding([string]$src) {
    # 原稿写"男主用剑，反派用铁棍"这种双武器，全局统一会把两边武器写混，得先认出谁拿什么
    $r = [pscustomobject]@{ multi = $false; a = ''; b = '' }
    if ([string]::IsNullOrWhiteSpace($src)) { return $r }
    $roleRx = '(男主|女主|主角|反派|对手|打手|头目|敌人|对方)'
    $verbRx = '(用|拿|握|持|提|拎|挥|扛|使|举)'
    $wpRx = '(剑|刀|棍|枪|斧|锤|鞭|戟|棒)'
    $map = @{}
    foreach ($m in [regex]::Matches($src, $roleRx + '[^，。；！？\r\n]{0,10}?' + $verbRx + '[^，。；！？\r\n]{0,6}?' + $wpRx)) {
        $role = $m.Groups[1].Value
        $w = $m.Groups[3].Value
        $side = if ($role -match '男主|女主|主角') { 'a' } else { 'b' }
        if (-not $map.ContainsKey($side)) { $map[$side] = $w }
    }
    if ($map.ContainsKey('a') -and $map.ContainsKey('b') -and $map['a'] -ne $map['b']) {
        $r.multi = $true; $r.a = [string]$map['a']; $r.b = [string]$map['b']
    }
    return $r
}

function Fix-WeaponWord([string]$t, [string]$uA, [string]$uB) {
    # 模型爱自造"铁剑""钢棍""长剑"这类量词前缀，原稿没写就退回干净的名字
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    $keep = @()
    if ($uA) { $keep += $uA }
    if ($uB) { $keep += $uB }
    foreach ($u in @('剑', '刀', '棍', '枪')) {
        foreach ($pre in @('铁', '钢', '木', '长', '短', '铜', '竹', '硬')) {
            $w = $pre + $u
            if ($keep -contains $w) { continue }
            $t = $t.Replace($w, $u)
        }
        $t = $t.Replace($u + '梢', $u + '尖')
    }
    return $t
}

function Fix-FightPunct([string]$t) {
    # 4B 常把一拍写到一半就没句号，逐拍收口，读着不断气
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    $out = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ln in ($t -split "`r?`n")) {
        $s = $ln
        if ($s -match '^\s*\d+(\.\d+)?\s*[-–—]' -and $s -notmatch '[。！？；」）)]\s*$') {
            $s = $s.TrimEnd('，', '、', ' ', '；') + '。'
        }
        $out.Add($s)
    }
    return ($out -join "`n")
}

function Fix-WeaponMulti([string]$t, [string]$src) {
    # 双武器只改"紧贴角色词"的明显错配，宁可少改也不制造新错
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    $b = Get-WeaponBinding $src
    if (-not $b.multi) { return $t }
    $uA = [string]$b.a
    $uB = [string]$b.b
    $roleRx = '(男主|女主|主角|反派|对手|打手|头目|敌人|对方)'
    $wpRx = '(剑|刀|棍|枪|斧|锤|鞭|戟|棒)'
    $partRx = '(面颊|脸颊|脸|胸|肩|背|腰|腹|手腕|手臂|手肘|头|颈|喉|膝|腿|脚|眼|额|下巴|虎口|指节|嘴角)'
    $lines = @($t -split "`r?`n")
    $lastBeat = -1
    for ($li = 0; $li -lt $lines.Count; $li++) { if ($lines[$li] -match '^\s*\d+(\.\d+)?\s*[-–—]') { $lastBeat = $li } }
    $fixed = 0
    $out = New-Object 'System.Collections.Generic.List[string]'
    for ($li = 0; $li -lt $lines.Count; $li++) {
        $s = [string]$lines[$li]
        if ([string]::IsNullOrWhiteSpace($s)) { $out.Add($s); continue }
        $roles = New-Object 'System.Collections.Generic.List[object]'
        foreach ($m in [regex]::Matches($s, $roleRx)) {
            $side = if ($m.Groups[1].Value -match '男主|女主|主角') { 'A' } else { 'B' }
            # "擦过反派面颊"：角色词前面紧挨打击动词，说明他是挨打那方
            $head = $s.Substring([Math]::Max(0, $m.Index - 3), [Math]::Min(3, $m.Index))
            $hitPart = ($head -match '(擦过|砸中|击中|扫过|打在|砸在|刺中|挑中|劈中|撞上|磕在|划过|扫中|蹭过)$')
            $roles.Add([pscustomobject]@{ i = $m.Index; side = $side; part = $hitPart })
        }
        if ($roles.Count -eq 0) { $out.Add($s); continue }
        $wps = New-Object 'System.Collections.Generic.List[object]'
        foreach ($m in [regex]::Matches($s, $wpRx)) { $wps.Add([pscustomobject]@{ i = $m.Index; w = $m.Groups[1].Value }) }
        $holdIdx = -1
        $hm = [regex]::Match($s, '(反派|对手|打手|敌人|对方)(持|握|举|拎|提)')
        if ($hm.Success) { $holdIdx = $hm.Index }
        for ($k = $wps.Count - 1; $k -ge 0; $k--) {
            $wp = $wps[$k]
            $front = $null; $fd = 999
            $back = $null; $bd = 999
            foreach ($r2 in $roles) {
                if ($r2.i -lt $wp.i) { $d = $wp.i - $r2.i; if ($d -lt $fd) { $fd = $d; $front = $r2 } }
                elseif ($r2.i -gt $wp.i) { $d = $r2.i - $wp.i; if ($d -lt $bd) { $bd = $d; $back = $r2 } }
            }
            # 汉语动作句主语在前：前向角色词优先，前向没有或太远才看后向
            if ($front -and $fd -le 14) { $side = $front.side }
            elseif ($holdIdx -ge 0 -and $wp.i -lt $holdIdx) {
                # "棍尖挑扫反派持棍右手"：句首省略主语，主语默认是主角，反派那把已经明写了
                $side = 'A'
            }
            elseif ($back -and $bd -le 14) {
                $side = if ($back.part) { if ($back.side -eq 'A') { 'B' } else { 'A' } } else { $back.side }
            }
            else { $side = $null }
            # 收尾拍架在颈侧的只能是主角的武器
            if ($li -eq $lastBeat -and $s -match '颈|喉' -and $s -notmatch '反派.{0,12}(刺|架|抵|按|压|制)') { $side = 'A' }
            if (-not $side) { continue }
            $want = if ($side -eq 'A') { $uA } else { $uB }
            if ($wp.w -eq $want) { continue }
            $s = $s.Substring(0, $wp.i) + $want + $s.Substring($wp.i + 1)
            $fixed++
        }
        $out.Add($s)
    }
    if ($fixed -gt 0) { Write-Host ('[打斗] 修正武器错配 ' + $fixed + ' 处') -ForegroundColor DarkGray }
    return (Fix-WeaponWord ($out -join "`n") $uA $uB)
}

function Fix-Brackets([string]$t) {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 4B 写（景别，运镜，动作）常常漏一个括号或补一个，逐行配平，免得整段读着别扭
    $out = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ln in ($t -split "`r?`n")) {
        $s = $ln
        foreach ($pair in @(@('（', '）'), @('(', ')'))) {
            $op = [regex]::Escape($pair[0]); $cl = [regex]::Escape($pair[1])
            $n1 = ([regex]::Matches($s, $op)).Count
            $n2 = ([regex]::Matches($s, $cl)).Count
            if ($n1 -gt $n2) { $s = $s + ($pair[1] * ($n1 - $n2)) }
            elseif ($n2 -gt $n1) {
                for ($i = 0; $i -lt ($n2 - $n1); $i++) {
                    $k = $s.LastIndexOf($pair[1])
                    if ($k -ge 0) { $s = $s.Remove($k, 1) }
                }
            }
        }
        $out.Add($s)
    }
    return ($out -join "`n")
}

function Scrub-FightText([string]$t, [string]$src, [string]$style = 'real') {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 原稿没写的装备/血腥，模型特别爱自己加，只能程序兜一层
    $maybe = @('护甲', '甲片', '铠甲', '盔甲', '面具', '面罩', '披风', '头盔', '刀鞘', '剑鞘', '断剑', '断棍',
        '面甲', '胸甲', '护肩', '护膝', '护腕', '护具', '装甲', '钢盔', '铁甲', '皮甲', '肩甲', '臂甲', '腿甲', '战术背心', '崩甲',
        '入鞘', '归鞘', '刀套', '夕阳', '落日', '警笛', '月亮', '眼白', '眼球',
        '护臂', '护腿', '皮肉', '骨折', '断骨', '骨裂', '翻肉', '肉翻', '护心镜', '骨',
        '盾', '白沫', '刺穿', '捅穿', '贯穿', '金属外壳', '外壳', '甲胄', '甲衣', '鳞甲', '肉',
        '护颈', '护脚', '护胸', '护手', '护目',
        '血', '尸体', '断肢', '肌肉', '肉块', '筋骨', '白骨', '伤口', '内脏', '断手', '断臂', '白筋', '蓝筋', '筋络')
    if ($style -ne 'gun') { $maybe += @('枪', '枪管', '弹匣', '子弹') }
    $bad = @()
    foreach ($w in $maybe) { if ($src -notlike ('*' + $w + '*')) { $bad += $w } }
    $always = @('慢动作', '升格', '子弹时间', '定帧', '时间静止', '慢闪', '慢放', '慢速', '抽帧')
    $bad += $always
    $out = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ln in ($t -split "`r?`n")) {
        $hit = $false
        foreach ($w in $bad) { if ($ln.Contains($w)) { $hit = $true; break } }
        if (-not $hit) { $out.Add($ln); continue }
        $keep = @()
        foreach ($seg in ($ln -split '，')) {
            $drop = $false
            foreach ($w in $bad) { if ($seg.Contains($w)) { $drop = $true; break } }
            if (-not $drop) { $keep += $seg }
        }
        # 带时间码的行不能整行删，少一拍等于断片；但删到只剩碎片也不行
        $isBeat = $ln -match '^\s*\d+(\.\d+)?\s*[-–—]'
        if ($keep.Count) {
            $body = ($keep -join '，')
            $rest = $body -replace '^\s*\d+(?:\.\d+)?\s*[-–—]\s*\d+(?:\.\d+)?\s*(?:s|秒)?[，,]?\s*', ''
            if ($rest.Trim().Length -ge 8) { $out.Add($body) }
            elseif (-not $isBeat) { $out.Add($body) }
            # 拍了时间码却只剩碎片：整拍丢掉，后面那拍的时间码会前移补位
        }
        elseif ($isBeat) { $out.Add($ln) }
    }
    return ($out -join "`n")
}

function Fix-RoleWord([string]$t, [string]$src) {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 原稿写"女主"，模型爱自己加一个"男主"，按原稿统一
    if ($src -like '*女主*' -and $src -notlike '*男主*') { $t = $t.Replace('男主', '女主') }
    elseif ($src -like '*男主*' -and $src -notlike '*女主*') { $t = $t.Replace('女主', '男主') }
    # 模型常把"女主持刀"断成"女持"+"刀"，补回主语（"女主持刀"本身不能被再改一次）
    $t = $t -replace '女持(?!主)', '女主'
    $t = $t -replace '男持(?!主)', '男主'
    return $t
}

function Fix-FightBeats([string]$t, $beats) {
    if ([string]::IsNullOrWhiteSpace($t) -or -not $beats -or $beats.Count -eq 0) { return $t }
    $starts = @()
    foreach ($b in $beats) {
        $m = [regex]::Match([string]$b, '^(\d+(?:\.\d+)?)')
        if ($m.Success) { $starts += [double]$m.Groups[1].Value } else { $starts += -1.0 }
    }
    $out = New-Object 'System.Collections.Generic.List[string]'
    $ptr = 0
    $lastBeat = -1
    $lastEnd = -1.0
    foreach ($ln in ($t -split "`r?`n")) {
        $s = $ln.Trim()
        if (-not $s) { $out.Add($ln); continue }
        $m = [regex]::Match($s, '^(\d+(?:\.\d+)?)\s*[-–—]\s*(\d+(?:\.\d+)?)')
        if ($m.Success) {
            $v = [double]$m.Groups[1].Value
            $vEnd = [double]$m.Groups[2].Value
            for ($i = $ptr; $i -lt $starts.Count; $i++) {
                if ([Math]::Abs($starts[$i] - $v) -lt 0.25) { $ptr = $i + 1; break }
            }
            # 上一拍之后有空洞（模型跳拍或整拍被清洗掉），把这一拍往前挪，时间轴不许留空
            if ($lastEnd -ge 0 -and ($v - $lastEnd) -gt 0.6 -and ($v - $lastEnd) -lt 4.0) {
                $s = $s -replace '^(\d+(?:\.\d+)?)\s*[-–—]\s*(\d+(?:\.\d+)?)', ($lastEnd.ToString('0.0') + '-' + $vEnd.ToString('0.0'))
            }
            $lastEnd = $vEnd
            $out.Add($s)
            $lastBeat = $out.Count - 1
            continue
        }
        # 没有时间码的正文行，按拍表补上，保证一拍不丢
        $looksBeat = ($s -match '景别|运镜|动作|反馈') -and ($s -notmatch '^[【\[]|^思路|^正文|^改动')
        if ($looksBeat -and $ptr -lt $beats.Count) {
            $out.Add(([string]$beats[$ptr] + $s))
            $ptr++
            $lastBeat = $out.Count - 1
        }
        elseif ($lastBeat -ge 0 -and $s -notmatch '^[【\[]|^思路|^正文|^改动|^拍表|^---|^——|^[①②③④⑤⑥]') {
            # 半截句（上一拍的续写），并回上一拍，别单独成行
            $prev = $out[$lastBeat].TrimEnd('，', '。', '；')
            $out[$lastBeat] = $prev + '，' + $s
        }
        else { $out.Add($s) }
    }
    return ($out -join "`n")
}

function Fix-FightEnding([string]$t, [string]$src) {
    if ([string]::IsNullOrWhiteSpace($t)) { return $t }
    # 原稿的收尾是把刀架在脖子上，模型常改成"脱手坠地"或"转身走开"，末拍补回来
    if ($src -notmatch '架.{0,8}(脖子|颈)') { return $t }
    $lines = $t -split "`r?`n"
    $last = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*\d+(\.\d+)?\s*[-–—]') { $last = $i } }
    if ($last -lt 0) { return $t }
    if ($lines[$last] -match '架|脖颈|颈侧') { return $t }
    $lines[$last] = $lines[$last].TrimEnd('。', '，', '；') + '，短刀停在对方颈侧不动，胜负定住。'
    return ($lines -join "`n")
}

function Invoke-FightPlan($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }

    $src = [string]$p.text
    if ([string]::IsNullOrWhiteSpace($src)) { Send-Json $res @{ ok = $false; error = '先把打斗剧本贴进来' } 400; return }
    if ($src.Length -gt 4000) { $src = $src.Substring(0, 4000) }

    $style = if ($p.style) { [string]$p.style } else { 'real' }
    $mood = if ($p.mood) { [string]$p.mood } else { '冷峻肃杀' }
    $level = if ($p.level) { [string]$p.level } else { 'medium' }
    $dirs = @()
    if ($p.dirs) { $dirs = @($p.dirs | ForEach-Object { [string]$_ } | Where-Object { $_ }) }

    $dur = 15.0
    try { if ($p.seconds) { $dur = [double]$p.seconds } } catch { }
    if ($dur -le 2 -or $dur -gt 120) { Send-Json $res @{ ok = $false; error = '时长填 2 到 120 秒' } 400; return }

    $st = Start-H3Server
    if ($st -ne 'ok') { Send-Json $res @{ ok = $false; error = '写作模型起不来，先关掉 ComfyUI 腾显存' } 500; return }

    $styleName = switch ($style) {
        'xianxia' { '仙侠玄幻、法术大招、漫剧' }
        'anime' { '日漫格斗、少年漫对拼' }
        'cyb' { '赛博朋克近战、霓虹冷光、机械义体' }
        'hk' { '港式刀战、雨夜窄巷、短兵相接' }
        'gun' { '枪战爆裂、枪械与爆炸、警匪' }
        default { '写实武打、拳拳到肉、警匪格斗' }
    }
    $tier = if ($style -eq 'xianxia' -or $style -eq 'anime') { 'B 档玄幻炫酷' } else { 'A 档写实打击感' }
    $beat = if ($tier -like 'B*') { '1 到 1.5 秒一拍，蓄势敢慢、爆发才快' } else { '0.5 秒一拍，一拍一件事' }
    $dirText = if ($dirs.Count) { ($dirs -join '、') } else { '按你判断挑最缺的三项' }
    # 双武器场景把"谁拿什么"写成硬锁，模型最爱把剑棍写混
    $wbindObj = Get-WeaponBinding $src
    $wbind = ''
    if ($wbindObj.multi) {
        $wbind = '武器锁（最高优先级）：主角全程只用「' + $wbindObj.a + '」，对手全程只用「' + $wbindObj.b +
            '」。不许把两边的武器写混，不许给任何一方换武器，不许出现第三种武器；写"武器脱手、被格开、停住"时也要挂在正确的人身上。' + "`n"
        Write-Host ('[打斗] 双武器：主角 ' + $wbindObj.a + ' / 对手 ' + $wbindObj.b) -ForegroundColor DarkGray
    }
    $lv = switch ($level) {
        'light' { '轻：只动措辞与节奏标注，剧情台词一律不改' }
        'heavy' { '重：可以重排分镜与动作设计，人物、剧情结果、台词不许变' }
        default { '中：保留原稿骨架，重写拍点与反馈，删掉拍不出来的比喻' }
    }

    $sys = @'
你是武指兼分镜师，专门把打斗剧本改写成能直接喂给视频模型的时间码稿。你只为"拍得出来、打得有力"服务，不做文学修饰。

核心法则（每条都要落到稿子里）：
1 力度靠三笔账：每次命中同时写位移（后滑／踉跄／单膝点地）＋环境（碎石、护甲崩块、玻璃炸裂）＋代价（武器脱手、呼吸乱）。删掉所有光效还看得出谁吃了痛，才算过关。
2 速度靠运镜与节拍：镜头跟攻击方向和受力方向走，相邻拍换机位；cut 压到 2 到 3 秒；气势靠参照物掠过和景别跨度，不靠堆"更快"。
3 实体锁：拳脚、刀剑、枪械写清材质形态（刀刃的中脊棱线、枪管的磨痕），光效只贴刃口一层薄辉，禁纯光带、禁能量体吞没手。
4 景别是独立槽位：每拍必写，写"起点→落点"；相邻两拍景别必须有落差，切感来自景别差，不靠转场词。
5 招式不许只写名字，每式必须附轨迹形状＋身体动作，例如"虚招·佯攻上段，实际撩下段，剑尖从右下扫到左肩"。
6 空间要有调度：打出场地边缘、借柱绕行、跌下半层再跃回，不能原地对拼。
7 收尾给败势，但要跟原稿的收尾一致：原稿是"架刀、按住、锁住"这类控制动作，最后一拍就写刀刃停在颈侧不动、对方无力、谁单膝跪地，武器不许脱手；原稿是"打飞、打退"才写脱手旋转坠地、靠墙滑落。别把"架着刀"和"刀脱手"写在同一拍里。

禁令（写进稿子时直接避开，不要罗列成清单）：慢镜僵持、定帧、静止对峙、两人身体重叠穿插、武器粘在一起、只拍两把武器交叠的特写、血腥（血喷、断肢）、画面内文字。

写法硬约束：
一 必须覆盖全时长，按下面给的拍表逐行写，一拍一行，时间码原样照抄，不许改、不许增行、不许少行。
二 每拍一行写 55 到 80 个汉字，按 景别 → 运镜 → 动作 → 反馈 的顺序四样写全。只写一句结果（"碎石崩飞，单膝跪地"）算不合格。
三 只写画面看得见、声音听得见的。气味、痛感、心理活动、"仿佛""似乎"这类一律不写。
四 只写原稿里有的东西。物件只允许三类：原稿写到的、场上本来就有的（地面、墙、门、柱、台阶、积水、垃圾），以及人身上的衣服。盔甲、护甲、头盔、面具、披风、刀鞘、盾牌、箱子、车、动物一律不许自己加。
五 不写血、伤口细节、尸体、断肢、刺穿、白沫。倒地就写姿态、喘息、撑地的手；受击写位移、撞击、脱手。
六 全篇不超过 1200 字。

输出恰好这个结构，不要开场白、不要解释、不要 markdown：
【方案X｜侧重：这里写侧重】
思路：一句话说清这一版跟原稿最大的不同
正文：
（照拍表，每行一个时间码开头）
改动：①… ②… ③…
'@

    $focuses = @(
        @{ n = '力度优先'; f = '把每一击都写成账：位移、环境反应、代价三样齐全，删掉光效也看得出谁吃了痛；接触体的材质写死。' }
        @{ n = '节奏优先'; f = '重排拍长与景别：相邻拍必换机位、景别必须有落差，运镜跟攻击方向走，把拖沓的段落压掉。' }
        @{ n = '空间与收尾'; f = '加空间调度与胜负定格：打出场地边缘、借障碍绕行、层级上升或下降，最后一拍写死败势。' }
    )

    # 拍表由程序给定，模型只填内容：4B 自己排时间码会写到四五秒就收尾
    $nBeat = if ($tier -like 'B*') { [int][Math]::Round($dur / 1.5) } else { [int][Math]::Round($dur / 1.2) }
    if ($nBeat -lt 6) { $nBeat = 6 }
    if ($nBeat -gt 14) { $nBeat = 14 }
    $stepS = $dur / $nBeat
    $beatRows = @()
    for ($bi = 0; $bi -lt $nBeat; $bi++) {
        $s1 = [math]::Round($bi * $stepS, 1)
        $s2 = if ($bi -eq $nBeat - 1) { $dur } else { [math]::Round(($bi + 1) * $stepS, 1) }
        $beatRows += ($s1.ToString('0.0') + '-' + $s2.ToString('0.0') + 's，')
    }
    $beatTable = ($beatRows -join "`n")

    $plans = @()
    $tot = [Diagnostics.Stopwatch]::StartNew()
    $idx = 0
    foreach ($fo in $focuses) {
        $idx++
        Write-Host ('[打斗] 写方案 ' + $idx + '：' + $fo.n) -ForegroundColor DarkGray
        $user = '这是要改的打斗剧本：' + "`n" + $src + "`n`n" +
            $wbind +
            '题材：' + $styleName + '；风格档：' + $tier + '；情绪氛围：' + $mood + "`n" +
            '目标总时长：' + $dur.ToString('0.0') + ' 秒；节拍：' + $beat + "`n" +
            '这一版侧重：' + $fo.n + "`n" +
            '这一版的抓手：' + $fo.f + "`n" +
            '还要补强的方面：' + $dirText + '；力度：' + $lv + "`n`n" +
            '拍表（共 ' + $nBeat + ' 拍，时间码固定，逐行照抄，每行后面补「景别（起点→落点），运镜（机位＋方式＋速度＋方向），动作（轨迹＋身体），反馈（位移／环境／代价）」）：' + "`n" +
            $beatTable + "`n`n" +
            '方案编号就写 方案' + $idx + '。只输出这一份方案。'
        try {
            $r = Invoke-H3Chat $sys $user 1600 0.65
            $t = ([string]$r.text) -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
            $t = $t.Trim()
            # 模型常写到四五秒就收尾，检查有没有覆盖到目标时长，没到就追一次
            $reach = 0.0
            foreach ($m in [regex]::Matches($t, '(\d+(?:\.\d+)?)\s*[-–—]\s*(\d+(?:\.\d+)?)\s*(?:s|秒)')) {
                $v = [double]$m.Groups[2].Value
                if ($v -gt $reach) { $reach = $v }
            }
            if ($t -and $reach -lt ($dur * 0.9)) {
                Write-Host ('[打斗] 方案 ' + $idx + ' 只写到 ' + $reach + 's / ' + $dur + 's，补写一次') -ForegroundColor Yellow
                $user2 = $user + "`n`n你上一版只写到 " + $reach.ToString('0.0') + " 秒就停了，不合格。重新写一版：时间码必须从 0.0 秒连续写到 " + $dur.ToString('0.0') + " 秒，最后一拍结束时间正好是 " + $dur.ToString('0.0') + " 秒，拍数按 10 到 14 拍分配。"
                $r2 = Invoke-H3Chat $sys $user2 1600 0.65
                $t2 = ([string]$r2.text) -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
                $t2 = $t2.Trim()
                if ($t2) {
                    $reach2 = 0.0
                    foreach ($m in [regex]::Matches($t2, '(\d+(?:\.\d+)?)\s*[-–—]\s*(\d+(?:\.\d+)?)\s*(?:s|秒)')) {
                        $v = [double]$m.Groups[2].Value
                        if ($v -gt $reach2) { $reach2 = $v }
                    }
                    if ($reach2 -gt $reach) { $t = $t2 }
                }
            }
            # 反过来也要防：模型把每拍压成一句结果，字数太薄就重写一次，取厚的那版
            $minLen = [int]($dur * 32)
            $thin = 0
            $thinStart = 0
            if ($t) {
                foreach ($ln in ($t -split "`r?`n")) {
                    if ($ln -match '^\s*\d+(\.\d+)?\s*[-–—]' -and $ln.Length -lt 46) {
                        $thin++
                        if (-not $thinStart) { $thinStart = 1 }
                    }
                }
            }
            if ($t -and (($t.Length -lt $minLen) -or ($thin -ge 3))) {
                Write-Host ('[打斗] 方案 ' + $idx + ' 只有 ' + $t.Length + ' 字、薄拍 ' + $thin + ' 条，重写一次') -ForegroundColor Yellow
                $user3 = $user + "`n`n你上一版每拍只写了一句结果，信息量不够。重写一版：每拍都要写全 景别（起点→落点）、运镜（机位＋方式＋速度）、动作（轨迹＋身体）、反馈（位移／环境／代价）四样，每拍 55 到 80 字，宁可长也别只剩一句。"
                $r3 = Invoke-H3Chat $sys $user3 1600 0.6
                $t3 = ([string]$r3.text) -replace '(?m)^```[a-z]*\s*$', '' -replace '```', ''
                $t3 = $t3.Trim()
                if ($t3 -and $t3.Length -gt $t.Length) { $t = $t3 }
            }
            if ($t) {
                $t = Scrub-FightText $t $src $style
                $t = Fix-FightBeats $t $beatRows
                if ($wbindObj.multi) { $t = Fix-WeaponMulti $t $src } else { $t = Fix-WeaponName $t $src }
                $t = Fix-RoleWord $t $src
                $t = Fix-Brackets $t
                $t = Fix-FightEnding $t $src
                $t = Fix-FightPunct $t
                $plans += [pscustomobject]@{ name = $fo.n; text = $t }
            }
        } catch {
            Write-Host ('[打斗] 方案 ' + $idx + ' 失败：' + $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    $tot.Stop()

    if ($plans.Count -eq 0) { Send-Json $res @{ ok = $false; error = '一个方案都没写出来，模型可能超时了' } 500; return }

    Send-Json $res @{
        ok = $true
        plans = $plans
        tech = (Get-FightTech $style)
        style = $style; tier = $tier; mood = $mood
        seconds = [math]::Round($tot.Elapsed.TotalSeconds, 1)
    }
}

# ---------- 会话历史：刷新、关窗口、重启都不丢 ----------
$script:SessionDir = Join-Path $Work 'sessions'
if (-not (Test-Path -LiteralPath $script:SessionDir)) { New-Item -ItemType Directory -Force -Path $script:SessionDir | Out-Null }

function Get-SessionEntry($file) {
    try {
        $j = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        $shots = @($j.shots)
        $segs = @($j.segments)
        $tm = ''
        if ($j.t) {
            try { $tm = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$j.t)).ToLocalTime().ToString('MM-dd HH:mm') } catch { $tm = '' }
        }
        return [pscustomobject]@{
            id    = [IO.Path]::GetFileNameWithoutExtension($file)
            name  = [string]$j.name
            t     = [long]$j.t
            time  = $tm
            shots = $shots.Count
            lines = $segs.Count
            dur   = [double]$j.duration
            cover = $(if ($shots.Count -gt 0) { [string]$shots[0].frame } else { '' })
        }
    } catch {
        return $null
    }
}

function Get-SessionList {
    $out = @()
    $files = Get-ChildItem -LiteralPath $script:SessionDir -Filter *.json -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending
    foreach ($f in $files) {
        $it = Get-SessionEntry $f.FullName
        if ($it) { $out += $it }
        if ($out.Count -ge 10) { break }
    }
    return $out
}

function Invoke-SessionSave($req, $res) {
    $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
    $body = $reader.ReadToEnd(); $reader.Close()
    if (-not $body.Trim()) { Send-Json $res @{ ok = $false; error = '没有内容' } 400; return }
    try { $p = $body | ConvertFrom-Json } catch { Send-Json $res @{ ok = $false; error = '请求格式错误' } 400; return }
    if ((@($p.shots).Count -eq 0) -and (@($p.segments).Count -eq 0)) {
        Send-Json $res @{ ok = $false; error = '还没有结果可存' } 400; return
    }
    $id = [string]$p.id
    if (-not $id -or ($id -notmatch '^[A-Za-z0-9\-_]+$')) {
        $id = [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '-' + (Get-Random -Minimum 100 -Maximum 999)
    }
    $file = Join-Path $script:SessionDir ($id + '.json')
    $enc = New-Object Text.UTF8Encoding($false)
    $inner = $body.TrimStart()
    if ($inner.StartsWith('{')) { $inner = $inner.Substring(1).TrimStart() }
    [IO.File]::WriteAllText($file, ('{"id":"' + $id + '",' + $inner), $enc)
    $old = Get-ChildItem -LiteralPath $script:SessionDir -Filter *.json -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 10
    foreach ($f in $old) { try { Remove-Item -LiteralPath $f.FullName -Force } catch { } }
    Send-Json $res @{ ok = $true; id = $id }
}

function Invoke-SessionGet($req, $res) {
    $id = [string]$req.QueryString['id']
    if (-not $id -or ($id -notmatch '^[A-Za-z0-9\-_]+$')) { Send-Json $res @{ ok = $false; error = '缺 id' } 400; return }
    $file = Join-Path $script:SessionDir ($id + '.json')
    if (-not (Test-Path -LiteralPath $file)) { Send-Json $res @{ ok = $false; error = '这条记录不在了' } 404; return }
    $txt = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8).TrimStart()
    if ($txt.StartsWith('{')) { $txt = $txt.Substring(1).TrimStart() }
    $txt = '{"ok":true,' + $txt
    $raw = [Text.Encoding]::UTF8.GetBytes($txt)
    $res.ContentType = 'application/json; charset=utf-8'
    $res.ContentLength64 = $raw.Length
    try { $res.OutputStream.Write($raw, 0, $raw.Length) } catch { }
}

function Invoke-SessionDelete($req, $res) {
    $id = [string]$req.QueryString['id']
    if (-not $id -or ($id -notmatch '^[A-Za-z0-9\-_]+$')) { Send-Json $res @{ ok = $false; error = '缺 id' } 400; return }
    $file = Join-Path $script:SessionDir ($id + '.json')
    if (Test-Path -LiteralPath $file) { try { Remove-Item -LiteralPath $file -Force } catch { } }
    Send-Json $res @{ ok = $true }
}

function Invoke-Request($ctx) {
    $req = $ctx.Request
    $res = $ctx.Response
    try {
        $path = $req.Url.AbsolutePath
        switch ($path) {
            '/' { Send-FileItem $res (Join-Path $AppDir 'index.html') 'text/html; charset=utf-8' }
            '/index.html' { Send-FileItem $res (Join-Path $AppDir 'index.html') 'text/html; charset=utf-8' }
            '/api/ping' {
                $curV = Get-VisionEntry $script:VisionModelId
                Send-Json $res @{
                    ok = $true; ffmpeg = $script:FFMPEG
                    version = $script:V2S_VERSION
                    python = [bool]$script:Python
                    model = if ($script:ModelPath) { Split-Path $script:ModelPath -Leaf } else { $null }
                    modelPath = $script:ModelPath
                    vision = [bool]((Test-Path -LiteralPath $script:LlamaExe) -and (Test-Path -LiteralPath $script:VisionModel))
                    visionModel = $script:VisionModelId
                    visionModelName = if ($curV) { $curV.name } else { $null }
                    base = $Base
                }
            }
            '/api/models' {
                $arr = @()
                foreach ($m in (Get-VisionList)) {
                    $arr += @{
                        id = $m.id; name = $m.name; tag = $m.tag; note = $m.note
                        exists = [bool]((Test-Path -LiteralPath $m.model) -and (Test-Path -LiteralPath $m.mmproj))
                    }
                }
                Send-Json $res @{ ok = $true; current = $script:VisionModelId; models = $arr }
            }
            '/api/vision-model' { Invoke-SetVisionModel $req $res }
            '/api/unload-all' { Invoke-UnloadAll $req $res }
            '/api/script-opt' { Invoke-ScriptOpt $req $res }
            '/api/upload' { Invoke-Upload $req $res }
            '/api/analyze' { Invoke-Analyze $req $res }
            '/api/transcribe' { Invoke-Transcribe $req $res }
            '/api/diarize' { Invoke-Diarize $req $res }
            '/api/tts' { Invoke-Tts $req $res }
            '/api/tts-assemble' { Invoke-TtsAssemble $req $res }
            '/api/tts-keep' { Invoke-TtsKeep $req $res }
            '/api/tts-list' { Invoke-TtsList $req $res }
            '/api/dub' { Invoke-Dub $req $res }
            '/api/dub-auto' { Invoke-DubAuto $req $res }
            '/api/tts-status' { Invoke-TtsStatus $req $res }
            '/api/tts-load' { Invoke-TtsLoad $req $res }
            '/api/tts-unload' { Invoke-TtsUnload $req $res }
            '/api/voice-ref' { Invoke-VoiceRef $req $res }
            '/api/voice-drop' { Invoke-VoiceDrop $req $res }
            '/api/voice-sex' { Invoke-VoiceSex $req $res }
            '/api/voice-save' { Invoke-VoiceSave $req $res }
            '/api/voice-import' { Invoke-VoiceImport $req $res }
            '/api/voice-cut' { Invoke-VoiceCut $req $res }
            '/api/voices-list' { Invoke-VoicesList $req $res }
            '/api/describe' { Invoke-Describe $req $res }
            '/api/prompt' { Invoke-PromptBuild $req $res }
            '/api/h3-models' { Invoke-H3Models $req $res }
            '/api/h3-model' { Invoke-SetH3Model $req $res }
            '/api/h3-upload' { Invoke-H3Upload $req $res }
            '/api/img-upload' { Invoke-ImgUpload $req $res }
            '/api/img-reverse' { Invoke-ImgReverse $req $res }
            '/api/img-prompt' { Invoke-ImgPrompt $req $res }
            '/api/multi-prompt' { Invoke-MultiPrompt $req $res }
            '/api/h3' { Invoke-H3Prompt $req $res }
            '/api/h3-cn' { Invoke-H3ToCn $req $res }
            '/api/fight-plan' { Invoke-FightPlan $req $res }
            '/api/session' { Invoke-SessionSave $req $res }
            '/api/sessions' { Send-Json $res @{ ok = $true; items = @(Get-SessionList) } }
            '/api/session-get' { Invoke-SessionGet $req $res }
            '/api/session-del' { Invoke-SessionDelete $req $res }
            '/api/h3-stop' {
                Stop-H3Server
                Send-Json $res @{ ok = $true }
            }
            '/api/vision-stop' {
                $k = $false
                if ($script:VisionProc -and -not $script:VisionProc.HasExited) { try { $script:VisionProc.Kill(); $k = $true } catch { } }
                Get-Process 'llama-server' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                Send-Json $res @{ ok = $true; killed = $k }
            }
            '/api/open-output' { Start-Process 'explorer.exe' $OutDir; Send-Json $res @{ ok = $true; path = $OutDir } }
            '/api/open-voices' {
                if (-not (Test-Path -LiteralPath $script:VoicesDir)) { New-Item -ItemType Directory -Force -Path $script:VoicesDir | Out-Null }
                Start-Process 'explorer.exe' $script:VoicesDir
                Send-Json $res @{ ok = $true; path = $script:VoicesDir }
            }
            '/api/open-tts' {
                $d = Join-Path $Base 'work\tts'
                if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
                Start-Process 'explorer.exe' $d
                Send-Json $res @{ ok = $true; path = $d }
            }
            '/api/open-dub' {
                $d = Join-Path $Base 'work\dub'
                if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
                Start-Process 'explorer.exe' $d
                Send-Json $res @{ ok = $true; path = $d }
            }
            default {
                if ($path -match '^/frames/([\w\-.]+)$') {
                    Send-FileItem $res (Join-Path $FramesDir $Matches[1]) 'image/jpeg'
                } elseif ($path -match '^/h3refs/([\w\-.]+)$') {
                    $fn = $Matches[1]
                    $ext = [IO.Path]::GetExtension($fn).ToLower()
                    $ct = if ($ext -eq '.png') { 'image/png' } elseif ($ext -eq '.webp') { 'image/webp' } else { 'image/jpeg' }
                    Send-FileItem $res (Join-Path $script:H3RefDir $fn) $ct
                } elseif ($path -match '^/voices/([^/]+)$') {
                    $fn = [Uri]::UnescapeDataString($Matches[1])
                    if ($fn -match '\.\.' -or $fn -match '^[\\/]') {
                        Send-Bytes $res ([Text.Encoding]::UTF8.GetBytes('Bad Request')) 'text/plain' 400
                    } else {
                        Send-FileItem $res (Join-Path $script:VoicesDir $fn) 'audio/wav'
                    }
                } elseif ($path -match '^/vpreview/([A-Za-z0-9_]+)\.wav$') {
                    Send-FileItem $res (Join-Path $script:VPreviewDir ($Matches[1] + '.wav')) 'audio/wav'
                } elseif ($path -match '^/drop/([A-Za-z0-9]+)/(preview\.wav)$') {
                    Send-FileItem $res (Join-Path (Join-Path $script:DropDir $Matches[1]) 'preview.wav') 'audio/wav'
                } elseif ($path -match '^/imgrefs/([\w\-.]+)$') {
                    $fn = $Matches[1]
                    $ext = [IO.Path]::GetExtension($fn).ToLower()
                    $ct = if ($ext -eq '.png') { 'image/png' } elseif ($ext -eq '.webp') { 'image/webp' } else { 'image/jpeg' }
                    Send-FileItem $res (Join-Path $script:ImgRefDir $fn) $ct
                } elseif ($path -match '^/tts/([^/]+)$') {
                    $fn = [Uri]::UnescapeDataString($Matches[1])
                    if ($fn -match '\.\.' -or $fn -match '^[\\/]') {
                        Send-Bytes $res ([Text.Encoding]::UTF8.GetBytes('Bad Request')) 'text/plain' 400
                    } else {
                        Send-FileItem $res (Join-Path (Join-Path $Base 'work\tts') $fn) 'audio/wav'
                    }
                } else {
                    Send-Bytes $res ([Text.Encoding]::UTF8.GetBytes('Not Found')) 'text/plain' 404
                }
            }
        }
    }
    catch {
        try { Send-Json $res @{ ok = $false; error = $_.Exception.Message } 500 } catch { }
    }
    finally {
        try { $res.OutputStream.Close() } catch { }
    }
}

$listener = $null
$started = $false
for ($p = $Port; $p -lt ($Port + 20); $p++) {
    try {
        $l = [System.Net.HttpListener]::new()
        $l.Prefixes.Add("http://localhost:$p/")
        $l.Start()
        $listener = $l; $Port = $p; $started = $true
        break
    }
    catch { if ($l) { try { $l.Close() } catch { } } }
}

if (-not $started) {
    Write-Host '[!] 端口被占用，无法启动。' -ForegroundColor Red
    Read-Host '按回车退出'
    exit 1
}

$url = "http://localhost:$Port/"
Write-Host ''
Write-Host '  视频拆剧本工具 已启动' -ForegroundColor Green
Write-Host "  地址: $url"
Write-Host "  工作目录: $Base"
Write-Host "  Python: $(if ($script:Python) { '已就绪' } else { '未找到（语音识别不可用）' })"
Write-Host "  语音模型: $(if ($script:ModelPath) { Split-Path $script:ModelPath -Leaf } else { '未找到' })"
Write-Host ''
Write-Host '  关掉这个黑窗口就退出程序。' -ForegroundColor DarkGray
Write-Host ''

if (-not $NoBrowser) { Start-Process $url }

while ($listener.IsListening) {
    try { $ctx = $listener.GetContext() } catch { break }
    Invoke-Request $ctx
}

try { $listener.Stop(); $listener.Close() } catch { }

try { Invoke-RestMethod -Uri "http://127.0.0.1:$($script:WhisperPort)/shutdown" -TimeoutSec 3 | Out-Null } catch { }
if ($script:WhisperProc -and -not $script:WhisperProc.HasExited) {
    try { $script:WhisperProc.WaitForExit(4000) } catch { }
    try { if (-not $script:WhisperProc.HasExited) { $script:WhisperProc.Kill() } } catch { }
}

if ($script:VisionProc -and -not $script:VisionProc.HasExited) {
    try { $script:VisionProc.WaitForExit(3000) } catch { }
    try { if (-not $script:VisionProc.HasExited) { $script:VisionProc.Kill() } } catch { }
}
