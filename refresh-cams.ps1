# Keeps the live camera catalog correct without anyone typing video ids.
#
# EVERY camera is judged by its OWN video, with three questions: playable? live right now? may be shown inside other apps?
#   all yes                          -> status "ok"          (failStreak back to 0)
#   not yet                          -> status "checking"    (still shown; the stream may just be between shows; failStreak +1)
#   not yet, three nights in a row   -> status "offline"     (the app hides it)
#   page unreadable (no internet, YouTube busy)  -> status "unverified": NOTHING changes, no night is counted
# When a video fails, the script tries to find the SAME camera under a new video id (a restarted stream gets a new id):
#   1. it searches the camera's own channel for the camera's name, and also reads the channel's list of live streams;
#   2. it scores each stream's title against the camera's remembered title (how many of the camera's distinctive words it contains);
#   3. the best match is taken only when it is clearly the same camera (see the thresholds below) AND passes the three questions;
#      then the old id is kept as "previousVideoId" and the status is "replaced".
# Two ways of asking YouTube:
#   - with an API key ($env:YT_API_KEY or -ApiKey): YouTube's official Data API. Preferred: it answers the same from any country,
#     and it is the way YouTube allows automated access. Free quota is 10,000 units a day; a night costs about 5 + 100 per replacement search.
#   - without a key: reads the public video and channel pages. Works, but YouTube may answer differently from another country
#     (a stream blocked in the USA looks "unplayable" to GitHub's computers), which is why three nights must fail before hiding.
# Every camera also gets a "trust" tier from tools/channel_trust.txt (official / operator / community). Community channels (re-streams and
# individuals) are only replaced on a perfect title match.
#
# Run by hand:        powershell -ExecutionPolicy Bypass -File tools\refresh-cams.ps1
# Try without saving: ... -DryRun        One camera only: ... -Only times-square
# On GitHub (free, nightly): see tools/github/refresh-cams.yml. Works in Windows PowerShell 5.1 and PowerShell 7.
param(
    [string]$Catalog = (Join-Path (Split-Path $PSScriptRoot -Parent) 'app\src\main\assets\live_cams.json'),
    [string]$StatusFile = '',
    [string]$TrustFile = (Join-Path $PSScriptRoot 'channel_trust.txt'),
    [string]$ApiKey = $env:YT_API_KEY,
    [string]$Only = '',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
if (-not $StatusFile) { $StatusFile = Join-Path $PSScriptRoot 'cams_status.json' }
$HideAfterNights = 3
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
$stop = @('earthcam', 'earthcamtv', 'live', 'cam', 'cams', 'camera', 'webcam', 'view', 'views', 'the', 'and', 'from', 'with', 'hotel', 'streaming', 'stream', 'livestream', '4k', 'hd', 'full', 'now', 'online', 'webkamera')
$useApi = [bool]$ApiKey

# ---- trust tiers ----
$trust = @{}
if (Test-Path $TrustFile) {
    foreach ($line in Get-Content $TrustFile -Encoding UTF8) {
        if (-not $line -or $line.StartsWith('#')) { continue }
        $cut = $line.IndexOf('|'); if ($cut -gt 0) { $trust[$line.Substring($cut + 1).Trim()] = $line.Substring(0, $cut).Trim() }   # the channel name may itself contain a bar
    }
}
function Get-Trust($source) { if ($trust.ContainsKey([string]$source)) { return $trust[[string]$source] } else { return 'community' } }

# ---- asking YouTube ----
function Get-Text($uri) {
    Start-Sleep -Milliseconds 700
    try {
        $r = Invoke-WebRequest -Uri $uri -UserAgent $ua -UseBasicParsing -TimeoutSec 40 -Headers @{ 'Accept-Language' = 'en-US,en;q=0.9'; 'Cookie' = 'CONSENT=YES+1; SOCS=CAI' }
        return [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
    } catch { return $null }
}
function Get-Api($path) {
    # The answer of a Data API address as an object, or $null (quota used up, key refused, no internet).
    Start-Sleep -Milliseconds 200
    try {
        $r = Invoke-WebRequest -Uri ("https://www.googleapis.com/youtube/v3/$path&key=$ApiKey") -UseBasicParsing -TimeoutSec 40
        return [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
    } catch {
        # Say WHY Google refused (once). Google's message never contains the key.
        if (-not $script:apiErrorShown) {
            $script:apiErrorShown = $true
            $why = $_.Exception.Message
            try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() | ConvertFrom-Json; $why = "$($body.error.code) $($body.error.status): $($body.error.message)  [reason: $($body.error.errors[0].reason)]" } catch { }
            Write-Host "YOUTUBE API REFUSED THE REQUEST -> $why"
        }
        return $null
    }
}
function New-Verdict($read, $play, $live, $embeddable, $channel, $author, $title) {
    $why = if (-not $read) { 'page unreadable' } elseif ($play -ne 'OK') { "playability $play" } elseif (-not $live) { 'not live now' } elseif (-not $embeddable) { 'embedding blocked' } else { 'live' }
    return @{ read = $read; ok = ($why -eq 'live'); why = $why; channel = $channel; author = $author; title = $title }
}
function Test-VideoPage($videoId) {
    $h = Get-Text "https://www.youtube.com/watch?v=$videoId"
    if (-not $h -or $h -notmatch 'playabilityStatus') { return New-Verdict $false '' $false $false '' '' '' }
    $play = [regex]::Match($h, '"playabilityStatus":\{"status":"(\w+)"').Groups[1].Value
    # LOGIN_REQUIRED is YouTube's "sign in to prove you are not a robot" wall, shown to data-centre computers such as GitHub's. It says nothing about the
    # camera, so it counts as UNREADABLE (nothing changes), never as a failed night.
    if ($play -eq 'LOGIN_REQUIRED') { return New-Verdict $false '' $false $false '' '' '' }
    $live = [regex]::Match($h, '"isLiveNow":(true|false)').Groups[1].Value -eq 'true'
    $emb = [regex]::Match($h, '"playableInEmbed":(true|false)').Groups[1].Value -ne 'false'
    $chan = [regex]::Match($h, '"externalChannelId":"(UC[\w-]{22})"').Groups[1].Value
    $author = [regex]::Unescape([regex]::Match($h, '"videoDetails":\{.*?"author":"(.*?)"').Groups[1].Value)
    $title = [regex]::Unescape([regex]::Match($h, '"videoDetails":\{.*?"title":"(.*?)"').Groups[1].Value)
    return New-Verdict $true $play $live $emb $(if ($chan) { "https://www.youtube.com/channel/$chan" } else { '' }) $author $title
}
$apiVerdicts = @{}
function Load-ApiVerdicts($ids) {
    # One call answers 50 videos. A video the API does not return is deleted or private.
    $list = @($ids | Select-Object -Unique)
    for ($i = 0; $i -lt $list.Count; $i += 50) {
        $batch = $list[$i..([Math]::Min($i + 49, $list.Count - 1))]
        $r = Get-Api ("videos?part=snippet,status&id=" + ($batch -join ','))
        if (-not $r) { foreach ($id in $batch) { $apiVerdicts[$id] = New-Verdict $false '' $false $false '' '' '' }; continue }
        $seen = @{}
        foreach ($it in $r.items) {
            $seen[$it.id] = 1
            $isPublic = $it.status.privacyStatus -eq 'public'
            $apiVerdicts[$it.id] = New-Verdict $true $(if ($isPublic) { 'OK' } else { 'PRIVATE' }) ($it.snippet.liveBroadcastContent -eq 'live') ($it.status.embeddable -ne $false) "https://www.youtube.com/channel/$($it.snippet.channelId)" $it.snippet.channelTitle $it.snippet.title
        }
        foreach ($id in $batch) { if (-not $seen.ContainsKey($id)) { $apiVerdicts[$id] = New-Verdict $true 'REMOVED' $false $false '' '' '' } }
    }
}
function Test-Video($videoId) {
    if ($useApi) { if (-not $apiVerdicts.ContainsKey($videoId)) { Load-ApiVerdicts @($videoId) }; return $apiVerdicts[$videoId] }
    return Test-VideoPage $videoId
}

# ---- finding the same camera under a new id ----
function Get-Words($text) {
    $clean = ([string]$text).ToLowerInvariant() -replace '[^\p{L}\p{N}]+', ' '
    return @($clean.Split(' ', [StringSplitOptions]::RemoveEmptyEntries) | Where-Object { $_.Length -ge 3 -and $stop -notcontains $_ } | Select-Object -Unique)
}
$streamCache = @{}
function Get-ChannelCandidates($channelUrl, $title) {
    # Streams of the channel that might be this camera: @(@{ id; title }).
    $found = @{}
    $words = @(Get-Words $title | Select-Object -First 4)
    $query = $words -join ' '
    if ($useApi) {
        $channelId = $channelUrl.Substring($channelUrl.LastIndexOf('/') + 1)
        $r = Get-Api ("search?part=snippet&type=video&eventType=live&maxResults=10&channelId=$channelId&q=" + [uri]::EscapeDataString($query))
        if ($r) { foreach ($it in $r.items) { $found[$it.id.videoId] = [string]$it.snippet.title } }
    } else {
        # (a) the channel's own search for the camera's name: finds it however many streams the channel has
        if ($query) {
            $h = Get-Text ($channelUrl.TrimEnd('/') + '/search?query=' + [uri]::EscapeDataString($query))
            if ($h) {
                foreach ($chunk in ($h -split '"videoRenderer":\{"videoId":"' | Select-Object -Skip 1)) {
                    $t = [regex]::Unescape([regex]::Match($chunk, '"title":\{"runs":\[\{"text":"(.*?)"\}').Groups[1].Value)
                    if ($t) { $found[$chunk.Substring(0, 11)] = $t }
                }
            }
        }
        # (b) the channel's list of live streams (only its first page, but cheap and read once per channel)
        if (-not $streamCache.ContainsKey($channelUrl)) {
            $h = Get-Text ($channelUrl.TrimEnd('/') + '/streams'); $items = @()
            if ($h -and $h -match 'ytInitialData') {
                foreach ($chunk in ($h -split '"lockupViewModel":\{' | Select-Object -Skip 1)) {
                    $m = [regex]::Match($chunk, '"contentId":"([\w-]{11})","contentType":"LOCKUP_CONTENT_TYPE_VIDEO"')
                    if (-not $m.Success) { continue }
                    if ($chunk.Substring(0, [Math]::Min($chunk.Length, 12000)) -notmatch '"text":"LIVE"|BADGE_STYLE_TYPE_LIVE_NOW') { continue }
                    $items += @{ id = $m.Groups[1].Value; title = [regex]::Unescape([regex]::Match($chunk, '"title":\{"content":"(.*?)"').Groups[1].Value) }
                }
            }
            $streamCache[$channelUrl] = $items
        }
        foreach ($s in $streamCache[$channelUrl]) { $found[$s.id] = $s.title }
    }
    return @($found.Keys | ForEach-Object { @{ id = $_; title = $found[$_] } })
}
function Find-Replacement($cam, $tier) {
    # A new video id for this camera that is clearly the same camera and passes the three questions, or $null.
    if (-not $cam['channel'] -or -not $cam['title']) { return $null }
    $mine = Get-Words $cam['title']
    if ($mine.Count -eq 0) { return $null }
    $scored = @(Get-ChannelCandidates $cam['channel'] $cam['title'] | Where-Object { $_.id -ne $cam['videoId'] } | ForEach-Object {
        $theirs = Get-Words $_.title
        $hit = @($mine | Where-Object { $theirs -contains $_ }).Count
        [pscustomobject]@{ id = $_.id; title = $_.title; hits = $hit; score = $hit / $mine.Count }
    } | Sort-Object score -Descending)
    $needScore = if ($tier -eq 'community') { 0.99 } else { 0.6 }
    $needHits = if ($tier -eq 'community') { 1 } else { 2 }
    $tried = 0
    foreach ($c in $scored) {
        $next = $scored | Where-Object { $_.id -ne $c.id } | Select-Object -First 1
        $clear = $c.score -ge $needScore -and $c.hits -ge $needHits -and (-not $next -or ($c.score - $next.score) -ge 0.2 -or $c.score -ge 0.99)
        if (-not $clear) { break }
        if (++$tried -gt 3) { break }
        if ($useApi) { Load-ApiVerdicts @($c.id) }
        if ((Test-Video $c.id).ok) { return $c }
    }
    return $null
}

# ---- the run ----
$root = Get-Content $Catalog -Raw -Encoding UTF8 | ConvertFrom-Json
$cams = [object[]]$root.cams
if ($useApi) { Load-ApiVerdicts @($cams | ForEach-Object { $_.videoId }) }
Write-Host ("Mode: {0}. Cameras: {1}." -f $(if ($useApi) { 'YouTube Data API' } else { 'public pages (no API key)' }), $cams.Count)
$counts = @{ ok = 0; replaced = 0; checking = 0; unverified = 0; offline = 0 }
$notes = @(); $result = @(); $nowText = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
foreach ($cam in $cams) {
    if ($Only -and $cam.id -ne $Only) { $result += $cam; continue }
    $e = [ordered]@{}
    foreach ($p in $cam.PSObject.Properties) { $e[$p.Name] = $p.Value }
    $tier = Get-Trust $e['source']
    $streak = [int]$(if ($e['failStreak']) { $e['failStreak'] } else { 0 })
    $now = Test-Video $e['videoId']
    if ($now.read -and $now.channel -and -not $e['channel']) { $e['channel'] = $now.channel }
    if ($now.read -and $now.title -and ($now.ok -or -not $e['title'])) { $e['title'] = $now.title }

    if (-not $now.read) {
        $status = 'unverified'
    } elseif ($now.ok) {
        $status = 'ok'; $streak = 0; $e['lastOkAt'] = $nowText
    } else {
        $found = Find-Replacement $e $tier
        if ($found) {
            $notes += "REPLACED  $($e['name']): $($e['videoId']) -> $($found.id)   ('$($found.title)')"
            $e['previousVideoId'] = $e['videoId']; $e['videoId'] = $found.id; $e['title'] = $found.title
            $status = 'replaced'; $streak = 0; $e['lastOkAt'] = $nowText
        } else {
            $streak = if ($useApi -and $now.why -match 'REMOVED|PRIVATE') { $HideAfterNights } else { $streak + 1 }
            $status = if ($streak -ge $HideAfterNights) { 'offline' } else { 'checking' }
            $notes += "$($status.ToUpper().PadRight(9)) $($e['name']): $($e['videoId'])  ($($now.why)); night $streak of $HideAfterNights, no verified replacement"
        }
    }
    $counts[$status]++
    $e['trust'] = $tier; $e['status'] = $status; $e['failStreak'] = $streak; $e['checkedAt'] = $nowText
    $result += [pscustomobject]$e
    Write-Host ("{0,-11} {1,-32} {2}  {3}" -f $status.ToUpper(), $e['name'].Substring(0, [Math]::Min(32, $e['name'].Length)), $e['videoId'], $now.why)
}

$version = [int]([Math]::Floor(((Get-Date).ToUniversalTime() - [datetime]'2024-01-01').TotalMinutes))
if ($version -le [int]$root.version) { $version = [int]$root.version + 1 }
$report = [ordered]@{ checkedAt = $nowText; version = $version; mode = $(if ($useApi) { 'api' } else { 'pages' }); total = @($result).Count
    ok = $counts['ok']; replaced = $counts['replaced']; checking = $counts['checking']; unverified = $counts['unverified']; offline = $counts['offline'] }
Write-Host ''
Write-Host ("Done. ok {0}, replaced {1}, checking {2}, unverified {3}, offline {4}." -f $counts['ok'], $counts['replaced'], $counts['checking'], $counts['unverified'], $counts['offline'])
$notes | ForEach-Object { Write-Host $_ }
if ($DryRun) { Write-Host '(dry run: nothing saved)'; return }
# If most pages could not be read, YouTube changed its pages, blocked this computer, or the API quota ran out: the answers are worthless.
# Save NOTHING and stop with an error, so GitHub emails the owner instead of quietly publishing a catalog nobody checked.
if (@($result).Count -ge 10 -and $counts['unverified'] -ge (@($result).Count / 2)) {
    Write-Host 'STOPPED: more than half of the cameras could not be checked. Nothing was saved.'
    exit 1
}
$utf8 = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText($Catalog, ([ordered]@{ version = $version; cams = @($result) } | ConvertTo-Json -Depth 6), $utf8)
[IO.File]::WriteAllText($StatusFile, ($report | ConvertTo-Json), $utf8)
