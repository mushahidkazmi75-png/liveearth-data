# Keeps the live camera catalog working without anyone typing video ids.
#
# THE PROMISES
#   1. It always finishes. A problem with one camera is written down and the run goes on with the next one.
#   2. A camera is only called dead when YouTube clearly ANSWERED that it is dead. When our own request fails, nothing changes.
#   3. A new video is saved only after it passed the checks: public, live now, may play inside other apps, not already used.
#   4. The new file is checked with the app's own rules before it replaces the old one. If it is not good, the old file stays.
#   5. A camera is never deleted. A dead one is hidden ("offline") and looked for again on every run.
#
# WHAT HAPPENS TO A CAMERA WHOSE VIDEO STOPPED
#   step 1  same camera, new id        its own channel is searched for the same title                 -> status "replaced"
#   step 2  same place, other stream   another stream whose title NAMES this place (and city/country) -> status "replaced", view "same-place"
#                                      The first stream is remembered in "original" and comes back when it is live again.
#   step 3  same city, other view      the dead camera is hidden and a SEPARATE camera is added with an honest name
#                                      ("Venice Live Cam", placed at the city centre, "standInFor" = the dead one). It leaves when the first is back.
#   none    "checking" (still shown) on the first miss, then "offline" (hidden) until something is found.
#   Steps 2 and 3 start when the camera would be hidden, not on the first miss.
#
# FILES   live_cams.json (what the phones download), cams_status.json (result of the last run), backup_pool.json (known spare streams),
#         refresh_state.json (search budget and small counters), channel_trust.txt (channels we know), place_centers.json (city centres).
#
# ASKING YOUTUBE
#   with a key ($env:YT_API_KEY): the official Data API. 10,000 units a day, and searches have their own limit of 100 a day.
#   without a key: reads public pages. For trying things by hand only: YouTube's rules do not allow programs to read its pages.
#
# By hand:  powershell -ExecutionPolicy Bypass -File refresh-cams.ps1 -DryRun        One camera: -Only times-square
# Exit code: 0 = saved (or dry run), 1 = nothing could be saved. Things the owner should look at are listed under "alerts" in cams_status.json.
param(
    [string]$Catalog = '',
    [string]$StatusFile = '',
    [string]$TrustFile = '',
    [string]$PoolFile = '',
    [string]$StateFile = '',
    [string]$CentersFile = '',
    [string]$ApiKey = $env:YT_API_KEY,
    [string]$Only = '',
    [int]$MaxMinutes = 20,
    [int]$SearchesPerRun = 15,
    [int]$SearchesPerDay = 90,
    [switch]$KnownChannelsOnly,        # never use a stream from a channel that is not in channel_trust.txt or in the catalog
    [switch]$DryRun,
    [scriptblock]$Http = $null         # only for the tests: answers instead of the internet
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not $Catalog) { $Catalog = Join-Path $PSScriptRoot 'live_cams.json' }
if (-not $StatusFile) { $StatusFile = Join-Path $PSScriptRoot 'cams_status.json' }
if (-not $TrustFile) { $TrustFile = Join-Path $PSScriptRoot 'channel_trust.txt' }
if (-not $PoolFile) { $PoolFile = Join-Path $PSScriptRoot 'backup_pool.json' }
if (-not $StateFile) { $StateFile = Join-Path $PSScriptRoot 'refresh_state.json' }
if (-not $CentersFile) { $CentersFile = Join-Path $PSScriptRoot 'place_centers.json' }

$useApi = [bool]$ApiKey
$startedAt = (Get-Date).ToUniversalTime()
$nowText = $startedAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
$MissesToHide = if ($useApi) { 2 } else { 3 }          # pages can answer differently in another country, so they need more proof
$HoursToHide = if ($useApi) { 3 } else { 40 }
$Kinds = @('Cities', 'Beaches', 'Peaks', 'Traffic', 'Airports', 'Nature')   # the app's CamKind
$utf8 = New-Object Text.UTF8Encoding($false)
$ordinal = [StringComparer]::Ordinal                    # video ids are case sensitive, PowerShell tables normally are not
$alerts = New-Object Collections.ArrayList
$notes = New-Object Collections.ArrayList

function Add-Alert($code, $text) { if (-not @($alerts | Where-Object { $_.code -eq $code }).Count) { [void]$alerts.Add([ordered]@{ code = $code; text = $text }); Write-Host "ALERT [$code] $text" } }
function Hide-Key($text) { if ($ApiKey) { return ([string]$text).Replace($ApiKey, '***') } else { return [string]$text } }
function Get-Iso($value) {
    # PowerShell 7 turns dates in JSON into DateTime by itself, 5.1 leaves them as text.
    if ($value -is [datetime]) { return $value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [string]$value
}
function Get-HoursSince($value) {
    $t = [datetime]::MinValue; $style = [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
    if ([datetime]::TryParse((Get-Iso $value), [Globalization.CultureInfo]::InvariantCulture, $style, [ref]$t)) { return ($startedAt - $t).TotalHours }
    return 1e6
}
function Read-Json($path) { return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF) | ConvertFrom-Json }
function Save-Text($path, $text) {
    # Written beside the file and then moved over it, so a half-written file is never left behind.
    [IO.File]::WriteAllText("$path.new", $text, $utf8)
    Move-Item -LiteralPath "$path.new" -Destination $path -Force
}
function Test-OutOfTime { return ((Get-Date).ToUniversalTime() - $startedAt).TotalMinutes -ge $MaxMinutes }

# ================= asking YouTube =================
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
function Invoke-Once($uri) {
    # @{ code; body }. code 0 = no answer at all.
    if ($Http) { return & $Http $uri }
    try {
        $headers = @{ 'Accept-Language' = 'en-US,en;q=0.9' }
        if ($uri -notmatch 'googleapis\.com') { $headers['Cookie'] = 'CONSENT=YES+1; SOCS=CAI'; Start-Sleep -Milliseconds 500 }
        $r = Invoke-WebRequest -Uri $uri -UserAgent $ua -UseBasicParsing -TimeoutSec 40 -Headers $headers
        return @{ code = [int]$r.StatusCode; body = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) }
    } catch {
        $code = 0; $body = ''
        try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        try { $body = [string]$_.ErrorDetails.Message } catch { }
        if (-not $body) { try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { } }
        return @{ code = $code; body = $body }
    }
}
function Invoke-Web($uri) {
    # Tries again when the internet or YouTube has a hiccup. A clear "no" (400, 401, 403, 404) is not asked twice.
    foreach ($wait in 2, 6, 0) {
        $r = Invoke-Once $uri
        if ($r.code -ne 0 -and $r.code -ne 429 -and $r.code -lt 500) { return $r }
        if ($wait -and -not $Http) { Start-Sleep -Seconds $wait }
    }
    return $r
}
$api = @{ down = $false; searchDown = $false; units = 0; searches = 0 }
function Invoke-Api($path) {
    # @{ ok; data; code }. After "quota used up" or "key refused" no more calls of that sort are made.
    $isSearch = $path.StartsWith('search?')
    if ($api.down -or ($isSearch -and $api.searchDown)) { return @{ ok = $false; data = $null; code = -1 } }
    if ($isSearch) { $api.searches++ } else { $api.units++ }
    $r = Invoke-Web "https://www.googleapis.com/youtube/v3/$path&key=$ApiKey"
    if ($r.code -eq 200) {
        try { $data = $r.body | ConvertFrom-Json; if ($null -ne $data -and $data.PSObject.Properties['items']) { return @{ ok = $true; data = $data; code = 200 } } } catch { }
        return @{ ok = $false; data = $null; code = 200 }       # an answer without a list is not an answer
    }
    $reason = ''; $message = "HTTP $($r.code)"
    try { $e = ($r.body | ConvertFrom-Json).error; $reason = [string]@($e.errors)[0].reason; $message = "$($e.code) $($e.message) [$reason]" } catch { }
    if ($r.code -eq 401 -or $r.code -eq 429 -or $reason -match 'quota|LimitExceeded|keyInvalid|keyExpired|accessNotConfigured|forbidden|ipRefererBlocked|badRequest' -or ($r.code -eq 403 -and -not $reason)) {
        if ($isSearch) { $api.searchDown = $true; Add-Alert 'search-refused' (Hide-Key "YouTube refused searching: $message. Dead cameras could only be looked for on their own channels.") }
        else { $api.down = $true; Add-Alert 'api-refused' (Hide-Key "YouTube refused the API key or the quota is used up: $message. Unchecked cameras were left as they were.") }
    }
    return @{ ok = $false; data = $null; code = $r.code }
}

function New-Verdict([bool]$read, [string]$why) { return @{ read = $read; ok = ($why -eq 'live'); why = $why; gone = $false; channel = ''; author = ''; title = ''; started = '' } }
$verdicts = New-Object Collections.Hashtable($ordinal)
function Get-ApiVerdict($it) {
    $why = 'live'
    $rating = ''; try { $rating = [string]$it.contentDetails.contentRating.ytRating } catch { }
    $region = $null; try { $region = $it.contentDetails.regionRestriction } catch { }
    if ($it.status.privacyStatus -ne 'public') { $why = 'not public' }
    elseif ($it.snippet.liveBroadcastContent -ne 'live' -or $it.liveStreamingDetails.actualEndTime) { $why = 'not live now' }
    elseif ($it.status.embeddable -eq $false) { $why = 'embedding blocked' }
    elseif ($rating -eq 'ytAgeRestricted') { $why = 'age restricted' }
    $v = New-Verdict $true $why
    $v.gone = $why -eq 'not public'
    $v.channel = "https://www.youtube.com/channel/$($it.snippet.channelId)"; $v.author = [string]$it.snippet.channelTitle
    $v.title = [Net.WebUtility]::HtmlDecode([string]$it.snippet.title); $v.started = Get-Iso $it.liveStreamingDetails.actualStartTime
    $v.limited = [bool]($region -and ($region.PSObject.Properties['allowed'] -or @($region.blocked).Count -gt 20))
    return $v
}
function Read-Verdicts($ids) {
    # One call answers 50 videos. A video missing from the answer is asked once more before it counts as removed.
    $list = @($ids | Where-Object { $_ -and -not $verdicts.ContainsKey($_) } | Select-Object -Unique)
    foreach ($round in 1, 2) {
        $missing = @()
        for ($i = 0; $i -lt $list.Count; $i += 50) {
            $batch = @($list[$i..([Math]::Min($i + 49, $list.Count - 1))])
            $r = Invoke-Api ('videos?part=snippet,status,contentDetails,liveStreamingDetails&maxResults=50&id=' + ($batch -join ','))
            if (-not $r.ok) { foreach ($id in $batch) { $verdicts[$id] = New-Verdict $false 'no answer' }; continue }
            foreach ($it in @($r.data.items)) { if ($it -and $it.id) { try { $verdicts[[string]$it.id] = Get-ApiVerdict $it } catch { $verdicts[[string]$it.id] = New-Verdict $false 'answer not understood' } } }
            $missing += @($batch | Where-Object { -not $verdicts.ContainsKey($_) })
        }
        $list = $missing
        if (-not $list.Count) { return }
    }
    foreach ($id in $list) { $verdicts[$id] = New-Verdict $true 'removed'; $verdicts[$id].gone = $true }
}
function Get-JsonText($page, $pattern) {
    $m = [regex]::Match($page, $pattern + '"((?:[^"\\]|\\.)*)"')
    if (-not $m.Success) { return '' }
    try { return [string](('["' + $m.Groups[1].Value + '"]') | ConvertFrom-Json)[0] } catch { return '' }
}
function Get-Oembed($videoId) {
    # The very question the app asks before it shows a camera: $true, $false, or $null when there was no clear answer.
    $r = Invoke-Web ('https://www.youtube.com/oembed?format=json&url=' + [uri]::EscapeDataString("https://www.youtube.com/watch?v=$videoId"))
    if ($r.code -eq 200) { return $true }
    if (@(401, 403, 404) -contains $r.code) { return $false }
    return $null
}
function Read-PageVerdict($videoId) {
    $r = Invoke-Web "https://www.youtube.com/watch?v=$videoId"
    $h = [string]$r.body
    $play = [regex]::Match($h, '"playabilityStatus":\{"status":"(\w+)"').Groups[1].Value
    if ($r.code -ne 200 -or -not $play) { return New-Verdict $false 'no answer' }
    if ($play -eq 'LOGIN_REQUIRED') {
        # Either a private video or YouTube's "are you a robot" wall. Only the first one is about the camera.
        if ((Get-Oembed $videoId) -eq $false) { $v = New-Verdict $true 'not public'; $v.gone = $true; return $v }
        return New-Verdict $false 'sign-in wall'
    }
    $why = if ($play -eq 'ERROR') { 'removed' } elseif ($play -ne 'OK') { "not playable ($play)" } elseif ($h -notmatch '"isLiveNow":true') { 'not live now' } elseif ($h -match '"playableInEmbed":false') { 'embedding blocked' } else { 'live' }
    $v = New-Verdict $true $why
    $v.gone = $play -eq 'ERROR'
    $chan = [regex]::Match($h, '"externalChannelId":"(UC[\w-]{22})"').Groups[1].Value
    if ($chan) { $v.channel = "https://www.youtube.com/channel/$chan" }
    $at = $h.IndexOf('"videoDetails":{')
    if ($at -ge 0) { $part = $h.Substring($at, [Math]::Min(20000, $h.Length - $at)); $v.title = Get-JsonText $part '"title":'; $v.author = Get-JsonText $part '"author":' }
    return $v
}
function Get-Verdict($videoId) {
    if (-not $verdicts.ContainsKey($videoId)) { if ($useApi) { Read-Verdicts @($videoId) } else { $verdicts[$videoId] = Read-PageVerdict $videoId } }
    return $verdicts[$videoId]
}

# ================= comparing titles =================
$stopWords = 'live cam cams camera cameras webcam webcams livecam view views the and from with for 4k 2k uhd hd full now online stream streams streaming livestream webkamera camara camaras kamera vivo directo direto aovivo new video watch 24h hour hours powered earthcam skylinewebcams webcamtaxi explore org sound sounds music ambient relaxing bgm lofi jazz amp quot'.Split(' ')
$genericPlace = 'skyline panorama city centre center window hotel'.Split(' ')
$sides = 'north south east west left right'.Split(' ')
$audioOnly = '\baudio\b|\bradio only\b|\baudio only\b'
# Streams that are not a camera (or not a live one), however well the place fits.
$notCamera = '\b(audio|radio|news|headlines|clock|countdown|walk|walking|tour|drive|driving|drone|recorded|replay|rerun|timelapse|time lapse|compilation|best of|highlights|game|gameplay|simulator|gta|minecraft|roblox|lofi|lo-fi|asmr|podcast|trailer|movie|slideshow|scanner|bitcoin|crypto|trading|casino|sleep|study|meditation|virtual)\b'
$isCamera = '\b(live ?cams?|web ?cams?|cams?|cameras?|camaras?|camera ao vivo|kamera|webkamera|livecam)\b|\u30e9\u30a4\u30d6\u30ab\u30e1\u30e9|\u5373\u6642\u5f71\u50cf|\ub77c\uc774\ube0c'
$ownSpot = '\b(airport|aeropuerto|aeroporto|flughafen|runway|beach|playa|praia|strand|station|zoo|aquarium)\b'
$usStates = 'florida|california|texas|ohio|alabama|tennessee|virginia|illinois|new jersey|new york|hawaii|nevada|oregon|louisiana|michigan|massachusetts|pennsylvania|arizona|colorado|utah|alaska|wyoming|montana|maine|maryland|minnesota|wisconsin|washington|south carolina|north carolina|idaho|iowa|kansas|missouri'
$countryNames = @{ 'United States' = "usa|united states|$usStates"; 'United Kingdom' = 'uk|united kingdom|england|scotland|wales|great britain'; 'Netherlands' = 'netherlands|holland|nederland'; 'Czech Republic' = 'czech|czechia'
    'Italy' = 'italy|italia'; 'Spain' = 'spain|espana'; 'Germany' = 'germany|deutschland'; 'Switzerland' = 'switzerland|schweiz|suisse'; 'Brazil' = 'brazil|brasil'; 'South Korea' = 'korea'; 'Turkey' = 'turkey|turkiye'; 'Norway' = 'norway|norge' }

function Get-Norm($text) {
    # Lower case, no accents, web codes such as &amp; read back.
    $t = [Net.WebUtility]::HtmlDecode([Net.WebUtility]::HtmlDecode([string]$text)).Normalize([Text.NormalizationForm]::FormD)
    $t = [regex]::Replace($t, '\p{Mn}+', '').Normalize([Text.NormalizationForm]::FormC).ToLowerInvariant()
    return $t.Replace([string][char]0xF8, 'o').Replace([string][char]0x131, 'i').Replace([string][char]0x142, 'l')
}
$titleCache = New-Object Collections.Hashtable($ordinal)
function Get-TitleParts($text) {
    # @{ words; marks; norm }. marks = numbers and compass sides, which tell two cameras of one place apart ("Soi 11" and "Soi 19").
    $key = [string]$text
    if ($titleCache.ContainsKey($key)) { return $titleCache[$key] }
    $n = Get-Norm $key
    $clean = [regex]::Replace($n, '\d{1,4}[./-]\d{1,2}[./-]\d{2,4}|\d+\u6708\d+\u65e5|\b24\s?[/x]\s?7\b|\b\d{3,4}p\b|\b\d+k\b|\b(19|20)\d\d\b|\b(24|360)\b|\b24h\b', ' ')
    $clean = [regex]::Replace($clean, '\*\*.*?\*\*', ' ')      # **a notice** put into the title for some days
    $words = New-Object Collections.Generic.List[string]; $marks = New-Object Collections.Generic.List[string]
    foreach ($w in [regex]::Split($clean, '[^\p{L}\p{N}]+')) {
        if (-not $w) { continue }
        if ($w -match '^\d+$') { $marks.Add($w); continue }
        if ($sides -contains $w) { $marks.Add($w); continue }
        if ($w -match '[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af\u0e00-\u0e7f]') { for ($i = 0; $i -lt $w.Length - 1; $i++) { $words.Add($w.Substring($i, 2)) }; continue }   # no spaces between words there
        if ($w.Length -ge 3 -and $stopWords -notcontains $w) { $words.Add($w) }
    }
    $parts = @{ words = @($words | Select-Object -Unique); marks = (@($marks | Sort-Object -Unique) -join ' '); norm = ' ' + [regex]::Replace($n, '[^\p{L}\p{N}]+', ' ').Trim() + ' ' }
    $titleCache[$key] = $parts
    return $parts
}
function Test-HasAll($norm, $words) { foreach ($w in @($words)) { if ($norm -notmatch "(?<![a-z])$([regex]::Escape($w))(?![a-z])") { return $false } }; return $true }
function Get-PlaceWords($text) { return @([regex]::Split((Get-Norm $text), '[^\p{L}\p{N}]+') | Where-Object { $_.Length -ge 3 -and $stopWords -notcontains $_ } | Select-Object -Unique) }
function Get-CamPlace($cam) {
    $city = @(Get-PlaceWords $cam['city'])
    $name = @(Get-PlaceWords $cam['name'] | Where-Object { $genericPlace -notcontains $_ })
    if (-not $name.Count) { $name = $city }
    $names = if ($countryNames.ContainsKey([string]$cam['country'])) { $countryNames[[string]$cam['country']] } else { [regex]::Escape((Get-Norm $cam['country'])) }
    return @{ name = $name; city = $city; country = "\b($names)\b"; onlyCity = -not @($name | Where-Object { $city -notcontains $_ }).Count }
}
function Test-SameCamera($cam, $title) {
    # Same channel is given. The title must be nearly the remembered one, still name the place, and carry the same numbers and compass sides.
    $theirs = Get-TitleParts $title
    if ($theirs.norm -match $audioOnly) { return 0 }
    $place = Get-CamPlace $cam; $best = 0
    foreach ($old in @($cam['anchorTitle'], $cam['title']) | Where-Object { $_ } | Select-Object -Unique) {
        $mine = Get-TitleParts $old
        if (-not $mine.words.Count -or $mine.marks -ne $theirs.marks) { continue }
        $own = @(@($place.name) + @($place.city) | Select-Object -Unique | Where-Object { Test-HasAll $mine.norm @($_) })
        if (-not (Test-HasAll $theirs.norm $own)) { continue }
        # The old title never said what we call it ("Frankfurt" for the airport): then a longer title may be another view, so only the very same words will do.
        if (@($place.name | Where-Object { $own -notcontains $_ }).Count -and (@($mine.words | Sort-Object) -join ' ') -ne (@($theirs.words | Sort-Object) -join ' ')) { continue }
        $hits = @($mine.words | Where-Object { $theirs.words -contains $_ }).Count
        # Both ways: extra words such as "Beach side" in the new title mean another view.
        $score = [Math]::Min($hits / $mine.words.Count, ($hits + 2) / [Math]::Max(1, $theirs.words.Count))
        if ($score -gt $best) { $best = $score }
    }
    return $best
}
function Get-PlaceMatch($cam, $title, $sameChannel) {
    # "place" = the title names this very place, "city" = only its city, '' = neither (or not sure: then it is not used).
    $t = Get-TitleParts $title; $norm = $t.norm
    if ($norm -match $notCamera) { return '' }
    if (-not $sameChannel -and $norm -notmatch $isCamera) { return '' }
    $place = Get-CamPlace $cam
    $country = $norm -match $place.country
    if ([string]$cam['country'] -ne 'United States' -and $norm -match "\b($usStates)\b") { return '' }     # Panama City, Florida
    $hasCity = $place.city.Count -and (Test-HasAll $norm $place.city)
    foreach ($other in $allCities) {                                                                        # "Bangkok, Phuket, Tokyo live": a mix, not a camera
        if ($other.key -ne (($place.city) -join ' ') -and (Test-HasAll $norm $other.words) -and -not (Test-HasAll (' ' + (Get-Norm "$($cam['name']) $($cam['city']) $($cam['country'])") + ' ') $other.words)) { return '' }
    }
    $hasName = Test-HasAll $norm $place.name
    if ($hasName -and $sameChannel) { return 'place' }
    if ($hasName -and $place.onlyCity -and $country) { return 'place' }
    if ($hasName -and -not $place.onlyCity -and ($hasCity -or $country)) { return 'place' }
    # An airport, beach or station has its own spot: calling it "Tokyo Live Cam" at the city centre would be wrong.
    if ($hasCity -and ($country -or $sameChannel) -and $norm -notmatch $ownSpot) { return 'city' }
    return ''
}

# ================= finding streams =================
$channelCache = New-Object Collections.Hashtable($ordinal)
function Get-ChannelId($url) { return [regex]::Match([string]$url, 'UC[\w-]{22}').Value }
function Test-MaySearch { return $useApi -and -not $api.down -and -not $api.searchDown -and $api.searches -lt $SearchesPerRun -and ($state.searches + $api.searches) -lt $SearchesPerDay }
function Get-SearchItems($data) {
    # A search result can come without a video id (this is what crashed the script on 20 December). Such a line is skipped.
    $list = @()
    foreach ($it in @($data.items)) {
        $id = ''; try { $id = [string]$it.id.videoId } catch { }
        if ($id -cmatch '^[\w-]{11}$') { $list += @{ id = $id; title = [Net.WebUtility]::HtmlDecode([string]$it.snippet.title); source = [string]$it.snippet.channelTitle } }
    }
    return $list
}
function Get-ChannelStreams($channelUrl, $query, [bool]$deep) {
    # The channel's streams, as @{ id; title }. First its newest uploads (1 unit), and only when "deep" a real search.
    $channelId = Get-ChannelId $channelUrl
    if (-not $channelId) { return @() }
    if ($useApi) {
        $key = "$channelId|$deep"
        if (-not $channelCache.ContainsKey($key)) {
            $list = @()
            if (-not $deep) {
                $r = Invoke-Api ('playlistItems?part=contentDetails&maxResults=50&playlistId=UU' + $channelId.Substring(2))
                if ($r.ok) { foreach ($it in @($r.data.items)) { $id = ''; try { $id = [string]$it.contentDetails.videoId } catch { }; if ($id -cmatch '^[\w-]{11}$') { $list += @{ id = $id } } } }
            } elseif (Test-MaySearch) {
                $r = Invoke-Api "search?part=snippet&type=video&eventType=live&maxResults=50&channelId=$channelId"
                if ($r.ok) { $list = @(Get-SearchItems $r.data) }
            } else { return @() }
            if ($list.Count) { Read-Verdicts @($list | ForEach-Object { $_.id }) }
            $channelCache[$key] = @($list | Where-Object { $verdicts.ContainsKey($_.id) -and $verdicts[$_.id].ok } | ForEach-Object { @{ id = $_.id; title = $verdicts[$_.id].title } })
        }
        return $channelCache[$key]
    }
    $url = "https://www.youtube.com/channel/$channelId"
    if (-not $deep) {
        if (-not $channelCache.ContainsKey($channelId)) {
            $list = @(); $h = [string](Invoke-Web "$url/streams").body
            foreach ($chunk in ($h -split '"lockupViewModel":\{' | Select-Object -Skip 1)) {
                $m = [regex]::Match($chunk, '"contentId":"([\w-]{11})","contentType":"LOCKUP_CONTENT_TYPE_VIDEO"')
                if (-not $m.Success -or $chunk.Substring(0, [Math]::Min($chunk.Length, 12000)) -notmatch '"text":"LIVE"|BADGE_STYLE_TYPE_LIVE_NOW') { continue }
                $list += @{ id = $m.Groups[1].Value; title = Get-JsonText $chunk '"title":\{"content":' }
            }
            $channelCache[$channelId] = $list
        }
        return $channelCache[$channelId]
    }
    $list = @(); $h = [string](Invoke-Web "$url/search?query=$([uri]::EscapeDataString($query))").body
    foreach ($chunk in ($h -split '"videoRenderer":\{"videoId":"' | Select-Object -Skip 1)) {
        if ($chunk.Length -gt 11) { $list += @{ id = $chunk.Substring(0, 11); title = Get-JsonText $chunk '"title":\{"runs":\[\{"text":' } }
    }
    return $list
}
function Test-Usable($id, $title) {
    # The last gate before a video is saved. $null when it may not be used, otherwise its verdict.
    if ($id -cnotmatch '^[\w-]{11}$' -or $used.Contains($id)) { return $null }
    $v = Get-Verdict $id
    if (-not $v.ok -or $v.limited) { return $null }
    if ((Get-Oembed $id) -eq $false) { return $null }
    return $v
}
function Find-SameCamera($cam) {
    # The same camera under a new id, on its own channel.
    if (-not $cam['channel']) { return $null }
    $words = (@((Get-TitleParts $(if ($cam['anchorTitle']) { $cam['anchorTitle'] } else { $cam['title'] })).words) | Select-Object -First 4) -join ' '
    $need = if ((Get-Trust $cam['source']) -eq 'community') { 0.9 } else { 0.6 }
    foreach ($deep in $false, $true) {
        $scored = @(Get-ChannelStreams $cam['channel'] $words $deep | Where-Object { $_ -and $_.id -cne $cam['videoId'] -and $_.title } |
            ForEach-Object { [pscustomobject]@{ id = $_.id; title = $_.title; score = (Test-SameCamera $cam $_.title) } } | Where-Object { $_.score -ge $need } | Sort-Object score -Descending)
        foreach ($c in ($scored | Select-Object -First 3)) {
            $v = Test-Usable $c.id $c.title
            # The title is judged again from the video's own answer, and it must really belong to this channel.
            if ($v -and (-not $v.channel -or (Get-ChannelId $v.channel) -ceq (Get-ChannelId $cam['channel'])) -and (Test-SameCamera $cam $v.title) -ge $need) { return @{ id = $c.id; verdict = $v } }
        }
    }
    return $null
}
$channelAge = New-Object Collections.Hashtable($ordinal)
function Test-ChannelIsFit($v) {
    # Channels in our own lists are fine. A stranger must be an established channel whose stream has been running for a day.
    if ($trust.ContainsKey([string]$v.author) -or $knownSources.ContainsKey([string]$v.author)) { return $true }
    if ($KnownChannelsOnly -or -not $useApi) { return $false }
    $hours = Get-HoursSince $v.started
    if (-not $v.started -or $hours -lt 24 -or $hours -gt 9e5) { return $false }
    $id = Get-ChannelId $v.channel
    if (-not $channelAge.ContainsKey($id)) {
        $fit = $false; $r = Invoke-Api "channels?part=snippet,statistics&id=$id"
        if ($r.ok -and @($r.data.items).Count) { $c = @($r.data.items)[0]; $age = Get-HoursSince $c.snippet.publishedAt; $fit = $age -gt 4300 -and $age -lt 9e5 -and [long]$c.statistics.subscriberCount -ge 1000 }
        $channelAge[$id] = $fit
    }
    return $channelAge[$id]
}
function Add-ToPool($items) {
    foreach ($s in @($items)) {
        if (-not $s -or -not $s.id -or $pool.Contains($s.id) -or $pool.Count -ge 800) { continue }
        $pool[$s.id] = [ordered]@{ videoId = $s.id; title = $s.title; source = $s.source; addedAt = $nowText; lastLiveAt = $nowText }
    }
}
function Search-Place($cam) {
    # Other people's live streams of the same place go into the pool of spare streams.
    if (-not (Test-MaySearch)) { return }
    $q = [uri]::EscapeDataString("$($cam['name']) $($cam['city']) live cam")
    $r = Invoke-Api "search?part=snippet&type=video&eventType=live&videoEmbeddable=true&videoSyndicated=true&safeSearch=strict&maxResults=25&q=$q"
    if (-not $r.ok) { return }
    $state.placeSearched[[string]$cam['id']] = $nowText
    $list = @(Get-SearchItems $r.data)
    if ($list.Count) { Read-Verdicts @($list | ForEach-Object { $_.id }) }
    Add-ToPool @($list | Where-Object { $verdicts[$_.id].ok -and (Get-PlaceMatch $cam $_.title $false) })
}
function Find-FromPool($cam, $want) {
    # A spare stream that shows the same place ("place") or the same city ("city"). Known channels first.
    $own = Get-ChannelId $cam['channel']; $options = @()
    $list = @($pool.Values) + @(Get-ChannelStreams $cam['channel'] '' $false | Where-Object { $_ } | ForEach-Object { @{ videoId = $_.id; title = $_.title; source = $cam['source'] } })
    foreach ($s in $list) {
        if ($used.Contains([string]$s.videoId)) { continue }
        if ((Get-PlaceMatch $cam $s.title ($s.source -eq $cam['source'])) -ne $want) { continue }
        $rank = switch (Get-Trust $s.source) { 'official' { 0 } 'operator' { 1 } default { if ($knownSources.ContainsKey([string]$s.source)) { 2 } else { 3 } } }
        $options += [pscustomobject]@{ id = $s.videoId; title = $s.title; rank = $rank }
    }
    foreach ($o in ($options | Sort-Object rank | Select-Object -First 5)) {
        $v = Test-Usable $o.id $o.title
        if (-not $v) { continue }
        $same = $own -and (Get-ChannelId $v.channel) -ceq $own
        if ((Get-PlaceMatch $cam $v.title $same) -eq $want -and ($same -or (Test-ChannelIsFit $v))) { return @{ id = $o.id; verdict = $v } }
    }
    return $null
}

# ================= one camera =================
function Get-Trust($source) { if ($trust.ContainsKey([string]$source)) { return $trust[[string]$source] } else { return 'community' } }
function Set-Video($e, $found, $why) {
    [void]$notes.Add("$why  $($e['name']): $($e['videoId']) -> $($found.id)  ('$($found.verdict.title)', $($found.verdict.author))")
    [void]$used.Remove([string]$e['videoId']); [void]$used.Add($found.id)
    $e['previousVideoId'] = $e['videoId']; $e['videoId'] = $found.id
    if ($found.verdict.title) { $e['title'] = $found.verdict.title }
    $e['status'] = 'replaced'; $e['failStreak'] = 0; $e['lastOkAt'] = $nowText; $e.Remove('failingSince')
}
function Update-Camera($e) {
    # Changes $e in place. Returns a new stand-in camera, or nothing.
    $v = Get-Verdict $e['videoId']
    $wasHidden = $e['status'] -eq 'offline'
    if (-not $v.read) { if (-not $wasHidden) { $e['status'] = 'unverified' }; return }     # no answer: nothing is decided, a hidden camera stays hidden

    if ($v.channel -and -not $e['channel']) { $e['channel'] = $v.channel }
    if ($v.ok -and $v.title -and (Get-Norm $v.title) -match $audioOnly) { $v = New-Verdict $true 'sound only, no camera picture' }
    if ($v.ok) {
        if ($v.title) { $e['title'] = $v.title }
        $e['status'] = 'ok'; $e['failStreak'] = 0; $e['lastOkAt'] = $nowText; $e.Remove('failingSince')
        if ($e['original']) {
            # We show another stream of this place. Is the first one back?
            $first = [ordered]@{ name = $e['name']; city = $e['city']; country = $e['country']; videoId = $e['videoId'] }
            foreach ($k in 'channel', 'source', 'title', 'anchorTitle') { $first[$k] = $e['original'].$k }
            $back = Find-SameCamera $first
            if ($back) { foreach ($k in 'channel', 'source', 'anchorTitle') { $e[$k] = $first[$k] }; $e.Remove('original'); $e.Remove('view'); Set-Video $e $back 'BACK' }
        }
        return
    }

    $found = Find-SameCamera $e
    if ($found) { Set-Video $e $found 'REPLACED'; return }
    if ($suspicious -and -not $wasHidden) { $e['status'] = 'unverified'; return }         # too many at once to believe it: see the safety stop

    $e['failStreak'] = [int]$e['failStreak'] + 1
    if (-not $e['failingSince']) { $e['failingSince'] = if ($e['failStreak'] -gt 1 -and $e['lastOkAt']) { $e['lastOkAt'] } else { $nowText } }
    $hide = $wasHidden -or $v.gone -or ($e['failStreak'] -ge $MissesToHide -and (Get-HoursSince $e['failingSince']) -ge $HoursToHide)
    if (-not $hide) { $e['status'] = 'checking'; [void]$notes.Add("CHECKING  $($e['name']): $($e['videoId'])  ($($v.why))"); return }

    if (-not $e['standInFor']) {
        $spare = Find-FromPool $e 'place'
        if (-not $spare -and (Get-HoursSince $state.placeSearched[[string]$e['id']]) -ge 23) { Search-Place $e; $spare = Find-FromPool $e 'place' }
        if ($spare) {
            if (-not $e['original']) { $e['original'] = [pscustomobject]@{ videoId = $e['videoId']; channel = $e['channel']; source = $e['source']; title = $e['title']; anchorTitle = $e['anchorTitle'] } }
            Set-Video $e $spare 'SAME PLACE'
            $e['channel'] = $spare.verdict.channel; $e['source'] = $spare.verdict.author; $e['anchorTitle'] = $spare.verdict.title; $e['view'] = 'same-place'
            return
        }
    }
    $e['status'] = 'offline'
    [void]$notes.Add("OFFLINE   $($e['name']): $($e['videoId'])  ($($v.why)), miss $($e['failStreak'])")
    if ($e['standInFor'] -or $e['kind'] -eq 'Nature' -or $standInOf.ContainsKey([string]$e['id'])) { return }
    $centre = $centers["$($e['city'])|$($e['country'])"]
    if (-not $centre) { return }
    $spare = Find-FromPool $e 'city'
    if (-not $spare) { return }
    [void]$used.Add($spare.id)
    $name = "$($e['city']) Live Cam"
    if ($names.ContainsKey($name)) { $name = "$($e['city']) Live Cam 2"; if ($names.ContainsKey($name)) { [void]$used.Remove($spare.id); return } }
    $names[$name] = 1
    [void]$notes.Add("STAND-IN  $($e['name']) is off, added '$name': $($spare.id)  ('$($spare.verdict.title)', $($spare.verdict.author))")
    return [ordered]@{ id = "$($e['id'])-standin"; name = $name; city = $e['city']; country = $e['country']; kind = 'Cities'; lat = $centre[0]; lng = $centre[1]; videoId = $spare.id
        source = $spare.verdict.author; channel = $spare.verdict.channel; title = $spare.verdict.title; status = 'ok'; checkedAt = $nowText; lastOkAt = $nowText; trust = (Get-Trust $spare.verdict.author)
        failStreak = 0; anchorTitle = $spare.verdict.title; standInFor = $e['id']; approximateLocation = $true }
}

# ================= checking the file with the app's own rules =================
function Test-Catalog($text, $oldVersion, $oldIds) {
    # '' when good, otherwise what is wrong. Mirrors CamCatalog.parse in the app.
    try { $root = $text | ConvertFrom-Json } catch { return 'it is not JSON' }
    $version = $root.version -as [int]
    if ($null -eq $version -or $version -le $oldVersion) { return "version $($root.version) is not higher than $oldVersion" }
    $ids = @{}; $videos = New-Object Collections.Hashtable($ordinal); $shown = 0
    foreach ($c in @($root.cams)) {
        foreach ($k in 'id', 'name', 'city', 'country', 'kind', 'videoId') { if (-not ([string]$c.$k).Trim()) { return "camera '$($c.id)' has no $k" } }
        if ($ids.ContainsKey([string]$c.id)) { return "two cameras are called $($c.id)" }
        $ids[[string]$c.id] = 1
        if ($Kinds -notcontains $c.kind) { return "$($c.id): unknown kind $($c.kind)" }
        $lat = $c.lat -as [double]; $lng = $c.lng -as [double]
        if ($null -eq $lat -or $null -eq $lng -or [Math]::Abs($lat) -gt 90 -or [Math]::Abs($lng) -gt 180) { return "$($c.id): bad position" }
        if ([string]$c.videoId -cnotmatch '^[\w-]{11}$') { return "$($c.id): bad video id" }
        if ($c.status -ne 'offline') { $shown++; if ($videos.ContainsKey([string]$c.videoId)) { return "$($c.id) and $($videos[[string]$c.videoId]) show the same video" }; $videos[[string]$c.videoId] = $c.id }
    }
    foreach ($id in $oldIds) { if (-not $ids.ContainsKey([string]$id)) { return "camera $id got lost" } }
    if ($shown -eq 0) { return 'no camera would be shown' }
    return ''
}

# ================= the run =================
try { $root = Read-Json $Catalog; $lines = @($root.cams | Where-Object { $_ }); if (-not $lines.Count) { throw 'it has no cameras' } }
catch { Write-Host "STOPPED: $Catalog cannot be read: $($_.Exception.Message). Nothing was changed."; exit 1 }

$trust = @{}
if (Test-Path $TrustFile) { foreach ($line in [IO.File]::ReadAllLines($TrustFile, [Text.Encoding]::UTF8)) { $cut = $line.IndexOf('|'); if ($cut -gt 0 -and -not $line.StartsWith('#')) { $trust[$line.Substring($cut + 1).Trim()] = $line.Substring(0, $cut).Trim() } } }
$centers = @{}
try { foreach ($p in (Read-Json $CentersFile).PSObject.Properties) { $centers[$p.Name] = @($p.Value) } } catch { Add-Alert 'helper-file' "place_centers.json could not be read: no stand-in cameras this time." }
$pool = New-Object Collections.Specialized.OrderedDictionary($ordinal)
if (Test-Path $PoolFile) { try { foreach ($s in @((Read-Json $PoolFile).streams)) { if ($s.videoId) { $pool[[string]$s.videoId] = [ordered]@{ videoId = [string]$s.videoId; title = [string]$s.title; source = [string]$s.source; addedAt = Get-Iso $s.addedAt; lastLiveAt = Get-Iso $s.lastLiveAt } } } } catch { Add-Alert 'helper-file' 'backup_pool.json could not be read: started with an empty pool.' } }
# The search limit is counted per day in California, like YouTube does (UTC-8, good enough in summer).
$quotaDay = 'day ' + $startedAt.AddHours(-8).ToString('yyyy-MM-dd')      # with a word in front, so PowerShell 7 does not read it as a date
$state = @{ day = $quotaDay; searches = 0; suspiciousRuns = 0; placeSearched = @{}; okRuns = @{} }
if (Test-Path $StateFile) {
    try {
        $s = Read-Json $StateFile
        if ([string]$s.day -eq $quotaDay) { $state.searches = [int]$s.searches }
        $state.suspiciousRuns = [int]$s.suspiciousRuns
        foreach ($p in $s.placeSearched.PSObject.Properties) { $state.placeSearched[$p.Name] = Get-Iso $p.Value }
        foreach ($p in $s.okRuns.PSObject.Properties) { $state.okRuns[$p.Name] = [int]$p.Value }
    } catch { Write-Host 'refresh_state.json could not be read: starting fresh.' }
}

$cams = @(); $used = New-Object 'Collections.Generic.HashSet[string]' ($ordinal); $names = @{}; $standInOf = @{}; $knownSources = @{}
$allCities = @{}
foreach ($line in $lines) {
    $e = [ordered]@{}
    foreach ($p in $line.PSObject.Properties) { $e[$p.Name] = if ($p.Value -is [datetime]) { Get-Iso $p.Value } else { $p.Value } }
    $e['title'] = [Net.WebUtility]::HtmlDecode([string]$e['title'])
    if (-not $e['anchorTitle'] -and $e['title']) { $e['anchorTitle'] = $e['title'] }         # the title we chose the camera by; it does not follow later changes
    $cams += $e
    [void]$used.Add([string]$e['videoId']); $names[[string]$e['name']] = 1; $knownSources[[string]$e['source']] = 1
    if ($e['standInFor']) { $standInOf[[string]$e['standInFor']] = $e['id'] }
    $w = @(Get-PlaceWords $e['city']); if ($w.Count) { $allCities[($w -join ' ')] = $w }
}
$allCities = @($allCities.Keys | ForEach-Object { @{ key = $_; words = $allCities[$_] } })
$shownBefore = @($cams | Where-Object { $_['status'] -ne 'offline' }).Count
Write-Host ("Mode: {0}. Cameras: {1}, shown {2}. Spare streams: {3}." -f $(if ($useApi) { 'YouTube Data API' } else { 'public pages (no API key)' }), $cams.Count, $shownBefore, $pool.Count)

$todo = @($cams | Where-Object { -not $Only -or $_['id'] -eq $Only })
if ($useApi) { Read-Verdicts @(@($todo | ForEach-Object { [string]$_['videoId'] }) + @($pool.Keys)) }
else { foreach ($e in $todo) { if (Test-OutOfTime) { $verdicts[[string]$e['videoId']] = New-Verdict $false 'out of time' } else { [void](Get-Verdict ([string]$e['videoId'])) } } }

# SAFETY STOP: when very many cameras that worked last time look dead at once, the answer is probably wrong, not the cameras.
# They are left as they are. Only when three runs in a row say the same is it believed.
$wereUp = @($todo | Where-Object { @('ok', 'replaced') -contains $_['status'] })
$downNow = @($wereUp | Where-Object { $v = $verdicts[[string]$_['videoId']]; $v -and $v.read -and -not $v.ok }).Count
$suspicious = $false
if ($wereUp.Count -ge 10 -and $downNow -ge 0.3 * $wereUp.Count) {
    $state.suspiciousRuns++
    $suspicious = $state.suspiciousRuns -lt 3
    Add-Alert 'mass-death' "$downNow of $($wereUp.Count) working cameras look dead at once (run $($state.suspiciousRuns) of 3 before this is believed)."
} else { $state.suspiciousRuns = 0 }

$new = @{}; $errors = 0; $late = 0
foreach ($e in $todo) {
    $before = [ordered]@{}; foreach ($k in @($e.Keys)) { $before[$k] = $e[$k] }
    try {
        if (Test-OutOfTime) { $late++; continue }
        $extra = Update-Camera $e
        $e['trust'] = Get-Trust $e['source']
        if ($verdicts[[string]$before['videoId']].read) { $e['checkedAt'] = $nowText }
        if ($extra) { $new[[string]$e['id']] = $extra }
    } catch {
        # One camera went wrong: put it back exactly as it was and go on.
        $errors++
        foreach ($k in @($e.Keys)) { $e.Remove($k) }; foreach ($k in $before.Keys) { $e[$k] = $before[$k] }
        [void]$notes.Add((Hide-Key "ERROR     $($e['name']): $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber)); left as it was"))
    }
    Write-Host ("{0,-11} {1,-34} {2}  {3}" -f ([string]$e['status']).ToUpper(), ([string]$e['name']).Substring(0, [Math]::Min(34, ([string]$e['name']).Length)), $e['videoId'], $verdicts[[string]$before['videoId']].why)
}
if ($errors) { Add-Alert 'script-error' "$errors camera(s) caused an error inside the script and were left as they were (see the log)." }
if ($late) { Add-Alert 'out-of-time' "$late camera(s) were not reached within $MaxMinutes minutes." }

# Spend what is left of today's searches on spare streams, for the cameras that were looked up longest ago.
try {
    if (-not $Only) {
        foreach ($e in ($cams | Where-Object { -not $_['standInFor'] } | Sort-Object { [string]$state.placeSearched[[string]$_['id']] })) {
            if ((Test-OutOfTime) -or -not (Test-MaySearch) -or (Get-HoursSince $state.placeSearched[[string]$e['id']]) -lt 48) { break }
            Search-Place $e
        }
    }
    foreach ($id in @($pool.Keys)) {
        $v = $verdicts[$id]
        if ($v -and $v.ok) { $pool[$id].lastLiveAt = $nowText; if ($v.title) { $pool[$id].title = $v.title }; if ($v.author) { $pool[$id].source = $v.author } }
        elseif ($v -and $v.read -and ($v.gone -or (Get-HoursSince $pool[$id].lastLiveAt) -gt 336)) { $pool.Remove($id) }       # two weeks without a picture
    }
} catch { Add-Alert 'script-error' (Hide-Key "The pool of spare streams could not be updated: $($_.Exception.Message)") }

# Put the list together. A stand-in stands right behind its camera, and leaves when that one was fine three runs in a row (or when it died itself).
$result = New-Object Collections.ArrayList
$byId = @{}; foreach ($e in $cams) { $byId[[string]$e['id']] = $e }
foreach ($e in $cams) {
    $for = [string]$e['standInFor']
    if ($for) {
        $first = $byId[$for]
        $n = if ($first -and @('ok', 'replaced') -contains $first['status']) { [int]$state.okRuns[$for] + 1 } else { 0 }
        $state.okRuns[$for] = $n
        if ($n -ge 3 -or $e['status'] -eq 'offline' -or -not $first) { [void]$notes.Add("STAND-IN  $($e['name']) removed"); $state.okRuns.Remove($for); continue }
    }
    [void]$result.Add($e)
    if ($new.ContainsKey([string]$e['id'])) { [void]$result.Add($new[[string]$e['id']]) }
}

$count = @{ ok = 0; replaced = 0; checking = 0; unverified = 0; offline = 0 }
foreach ($e in $result) { $s = [string]$e['status']; if ($count.ContainsKey($s)) { $count[$s]++ } }
$curated = @($result | Where-Object { -not $_['standInFor'] }).Count
$shown = $result.Count - $count.offline
if ($count.unverified -ge 0.5 * $result.Count) { Add-Alert 'mostly-unread' "$($count.unverified) of $($result.Count) cameras could not be checked. They were left as they were." }
if ($shown -lt 0.9 * $curated) { Add-Alert 'catalog-shrinking' "Only $shown cameras are shown, the catalog is meant to have $curated. New cameras should be chosen for the ones that stay offline." }

$oldVersion = [int]$root.version
$version = [Math]::Max($oldVersion + 1, [int][Math]::Floor(($startedAt - [datetime]'2024-01-01').TotalMinutes))
$stateOut = [ordered]@{ day = $quotaDay; searches = $state.searches + $api.searches; suspiciousRuns = $state.suspiciousRuns; placeSearched = $state.placeSearched; okRuns = $state.okRuns }
$json = [ordered]@{ version = $version; cams = @($result) } | ConvertTo-Json -Depth 8
$oldIds = @($cams | Where-Object { -not $_['standInFor'] } | ForEach-Object { $_['id'] })
$bad = Test-Catalog $json $oldVersion $oldIds
if ($bad) { Add-Alert 'not-saved' "The new catalog did not pass its check ($bad). The old one stays." }

Write-Host ''
Write-Host ("Done. Shown {0} (before {1}) of {2}. ok {3}, replaced {4}, checking {5}, unverified {6}, offline {7}. Stand-ins {8}. API: {9} units, {10} searches." -f $shown, $shownBefore, $result.Count, $count.ok, $count.replaced, $count.checking, $count.unverified, $count.offline, ($result.Count - $curated), $api.units, $api.searches)
$notes | ForEach-Object { Write-Host $_ }
if ($DryRun) { Write-Host '(dry run: nothing saved)'; exit 0 }

$report = [ordered]@{ checkedAt = $nowText; version = $(if ($bad) { $oldVersion } else { $version }); mode = $(if ($useApi) { 'api' } else { 'pages' }); total = $result.Count; shown = $shown
    ok = $count.ok; replaced = $count.replaced; checking = $count.checking; unverified = $count.unverified; offline = $count.offline; standIns = $result.Count - $curated
    spareStreams = $pool.Count; apiUnits = $api.units; searches = $api.searches; alerts = @($alerts); changes = @($notes) }
try {
    if (-not $bad) { Save-Text $Catalog $json }
    Save-Text $PoolFile ([ordered]@{ streams = @($pool.Values) } | ConvertTo-Json -Depth 4)
    Save-Text $StateFile ($stateOut | ConvertTo-Json -Depth 4)
    Save-Text $StatusFile ($report | ConvertTo-Json -Depth 5)
} catch { Write-Host (Hide-Key "STOPPED while saving: $($_.Exception.Message)"); exit 1 }
if ($bad) { exit 1 }
exit 0
