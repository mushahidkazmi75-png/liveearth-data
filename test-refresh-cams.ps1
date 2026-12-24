# Tests for refresh-cams.ps1 with an invented YouTube: no internet, no key, a few seconds.
# Run:  powershell -ExecutionPolicy Bypass -File test-refresh-cams.ps1      (or pwsh ./test-refresh-cams.ps1)
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'refresh-cams.ps1'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('cams-test-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $dir | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
$script:passed = 0; $script:failed = 0
function Check($what, $good) { if ($good) { $script:passed++; Write-Host "  pass  $what" } else { $script:failed++; Write-Host "  FAIL  $what" } }
function Ago($hours) { (Get-Date).ToUniversalTime().AddHours(-$hours).ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Vid($text) { return $text.PadRight(11, '_') }
function Chan($text) { return 'UC' + $text.PadRight(22, 'x') }

function New-Yt { $global:yt = @{ videos = New-Object Collections.Hashtable([StringComparer]::Ordinal); uploads = @{}; channelSearch = @{}; placeSearch = @(); mode = ''; oembed = @{}; subs = 50000; calls = New-Object Collections.ArrayList } }
function Add-Video($id, $title, $chan, $author, $live = 'live', $privacy = 'public', $embed = $true, $started = (Ago 100)) {
    $yt.videos[$id] = @{ id = $id; snippet = @{ title = $title; channelId = $chan; channelTitle = $author; liveBroadcastContent = $live }; status = @{ privacyStatus = $privacy; embeddable = $embed }
        contentDetails = @{ contentRating = @{} }; liveStreamingDetails = @{ actualStartTime = $started } }
}
$fake = {
    param($uri)
    [void]$yt.calls.Add($uri)
    function Answer($items) { return @{ code = 200; body = (@{ items = @($items) } | ConvertTo-Json -Depth 8) } }
    if ($yt.mode -eq 'nonet') { return @{ code = 0; body = '' } }
    if ($uri -match '/oembed\?') { $id = [uri]::UnescapeDataString($uri) -replace '.*v=', ''; return @{ code = $(if ($yt.oembed.ContainsKey($id)) { $yt.oembed[$id] } else { 200 }); body = '{}' } }
    $quota = @{ code = 403; body = '{"error":{"code":403,"message":"quota key=SECRETKEY","errors":[{"reason":"quotaExceeded"}]}}' }
    if ($uri -match '/search\?') {
        if ($yt.mode -eq 'searchquota') { return $quota }
        if ($uri -match 'channelId=([\w-]+)') { return Answer $yt.channelSearch[$Matches[1]] }
        return Answer $yt.placeSearch
    }
    if ($yt.mode -eq 'quota') { return $quota }
    if ($yt.mode -eq 'garbage') { return @{ code = 200; body = '<html>busy</html>' } }
    if ($uri -match '/videos\?.*&id=([^&]+)') { if ($yt.mode -eq 'empty') { return @{ code = 200; body = '{"items":[]}' } }; return Answer @($Matches[1].Split(',') | Where-Object { $yt.videos.ContainsKey($_) } | ForEach-Object { $yt.videos[$_] }) }
    if ($uri -match 'playlistId=UU([\w-]+)') { return Answer @($yt.uploads['UC' + $Matches[1]] | Where-Object { $_ } | ForEach-Object { @{ contentDetails = @{ videoId = $_ } } }) }
    if ($uri -match '/channels\?') { return Answer @(@{ snippet = @{ publishedAt = '2020-01-01T00:00:00Z' }; statistics = @{ subscriberCount = "$($yt.subs)" } }) }
    return @{ code = 404; body = '' }
}
function Cam($id, $name, $city, $country, $title, $more = @{}) {
    $c = [ordered]@{ id = $id; name = $name; city = $city; country = $country; kind = 'Cities'; lat = 10.5; lng = 20; videoId = (Vid "v-$id"); source = "Src $id"; channel = 'https://www.youtube.com/channel/' + (Chan $id); title = $title; status = 'ok'; checkedAt = (Ago 24); lastOkAt = (Ago 24); trust = 'operator'; failStreak = 0 }
    foreach ($k in $more.Keys) { $c[$k] = $more[$k] }
    return $c
}
function Setup {
    # Twelve healthy cameras. Tests then break one or more of them.
    New-Yt; Get-ChildItem $dir | Remove-Item -Force
    $script:cams = @((Cam 'venice' 'Venice' 'Venice' 'Italy' 'Venice Italy Grand Canal Live Webcam'), (Cam 'square' 'Dam Square' 'Amsterdam' 'Netherlands' 'Amsterdam Dam Square Live Cam'))
    foreach ($i in 1..10) { $w = [string][char](96 + $i) * 5; $script:cams += (Cam "c$i" "Plaza $w" "Town$w" 'Japan' "Plaza $w Town$w Live Cam") }
    foreach ($c in $cams) { Add-Video $c.videoId $c.title (Chan $c.id) $c.source }
}
function Stop-Cam($id, $live = 'none') { $yt.videos[(Vid "v-$id")].snippet.liveBroadcastContent = $live }
function Run([hashtable]$more = @{}) {
    $f = Join-Path $dir 'live_cams.json'
    if ($cams) { [IO.File]::WriteAllText($f, (@{ version = 100; cams = $cams } | ConvertTo-Json -Depth 6), $utf8) }
    [IO.File]::WriteAllText((Join-Path $dir 'channel_trust.txt'), "official|Src venice`noperator|Good Cams", $utf8)
    [IO.File]::WriteAllText((Join-Path $dir 'place_centers.json'), '{"Venice|Italy":[45.4,12.3],"Amsterdam|Netherlands":[52.37,4.9]}', $utf8)
    $a = @{ Catalog = $f; StatusFile = "$dir/cams_status.json"; TrustFile = "$dir/channel_trust.txt"; PoolFile = "$dir/backup_pool.json"; StateFile = "$dir/refresh_state.json"; CentersFile = "$dir/place_centers.json"; ApiKey = 'SECRETKEY'; Http = $fake }
    foreach ($k in $more.Keys) { $a[$k] = $more[$k] }
    $script:log = (& $script @a 6>&1 | Out-String); $script:code = $LASTEXITCODE
    $script:after = [IO.File]::ReadAllText($f) | ConvertFrom-Json
    $script:status = if (Test-Path "$dir/cams_status.json") { [IO.File]::ReadAllText("$dir/cams_status.json") | ConvertFrom-Json } else { $null }
    $script:cams = $null      # the next Run continues from the saved file, like the next night
}
function Get-Cam($id) { return @($after.cams | Where-Object { $_.id -eq $id })[0] }
function Has-Alert($code) { return @($status.alerts | Where-Object { $_.code -eq $code }).Count -gt 0 }

try {
    Write-Host '1. the crash of 20 December: a search result without a video id'
    Setup; Stop-Cam 'venice'
    Add-Video 'newvenice01' 'Venice Italy Grand Canal Live Webcam' (Chan 'venice') 'Src venice'
    $yt.channelSearch[(Chan 'venice')] = @(@{ id = @{ kind = 'youtube#channel'; channelId = 'x' }; snippet = @{ title = 'no id' } }, @{ snippet = @{ title = 'no id at all' } }, @{ id = @{ videoId = 'newvenice01' }; snippet = @{ title = 'Venice Italy Grand Canal Live Webcam' } })
    Run; Check 'finishes and saves' ($code -eq 0 -and $after.version -gt 100)
    Check 'takes the good result' ((Get-Cam 'venice').videoId -ceq 'newvenice01' -and (Get-Cam 'venice').status -eq 'replaced' -and (Get-Cam 'venice').previousVideoId -ceq (Vid 'v-venice'))
    Check 'names and position untouched' ((Get-Cam 'venice').name -eq 'Venice' -and (Get-Cam 'venice').lat -eq 10.5)

    Write-Host '2. a healthy night'
    Setup; Run; Check 'all ok, nothing lost' ($status.ok -eq 12 -and $after.cams.Count -eq 12 -and $code -eq 0)

    Write-Host '3. a replacement that is not playable is never saved'
    foreach ($case in @(@('ended', 'none', 'public', $true, 200), @('private', 'live', 'private', $true, 200), @('no embedding', 'live', 'public', $false, 200), @('blocked by oEmbed', 'live', 'public', $true, 401))) {
        Setup; Stop-Cam 'venice'; $yt.uploads[(Chan 'venice')] = @('newvenice01')
        Add-Video 'newvenice01' 'Venice Italy Grand Canal Live Webcam' (Chan 'venice') 'Src venice' $case[1] $case[2] $case[3]; $yt.oembed['newvenice01'] = $case[4]
        Run; Check "$($case[0]): kept old id, status checking" ((Get-Cam 'venice').videoId -ceq (Vid 'v-venice') -and (Get-Cam 'venice').status -eq 'checking')
    }

    Write-Host '4. another view, another number, or sound only on the same channel is not the same camera'
    foreach ($t in 'Venice Italy Rialto Bridge Hotel Terrace Sunset Panorama', 'Venice Italy Grand Canal North Live Webcam', 'Venice Italy Grand Canal Live Webcam 2', 'Venice Italy Grand Canal Live (Audio)') {
        Setup; Stop-Cam 'venice'; $yt.uploads[(Chan 'venice')] = @('newvenice01'); Add-Video 'newvenice01' $t (Chan 'venice') 'Src venice'
        Run; Check "refused: $t" ((Get-Cam 'venice').status -eq 'checking')
    }
    Setup; Stop-Cam 'venice'; $yt.uploads[(Chan 'venice')] = @('newvenice01'); Add-Video 'newvenice01' 'Venice Italy Grand Canal Live Webcam 24.12.2026' (Chan 'venice') 'Src venice'
    Run; Check 'a new date in the title is fine' ((Get-Cam 'venice').status -eq 'replaced')

    Setup; $cams[0].name = 'Venice Airport'; Stop-Cam 'venice'; $yt.uploads[(Chan 'venice')] = @('newvenice01'); Add-Video 'newvenice01' 'Venice Italy Grand Canal Live Webcam Rialto' (Chan 'venice') 'Src venice'
    Run; Check 'the old title never named the airport: a longer title is refused' ((Get-Cam 'venice').status -eq 'checking')

    Write-Host '5. hiding takes two misses and three hours; a removed video hides at once'
    Setup; Stop-Cam 'square'; Run; Check 'first miss still shown' ((Get-Cam 'square').status -eq 'checking')
    Run; Check 'second miss minutes later still shown' ((Get-Cam 'square').status -eq 'checking')
    $j = [IO.File]::ReadAllText("$dir/live_cams.json") | ConvertFrom-Json; (@($j.cams | Where-Object { $_.id -eq 'square' })[0]).failingSince = Ago 4
    [IO.File]::WriteAllText("$dir/live_cams.json", ($j | ConvertTo-Json -Depth 6), $utf8)
    Run; Check 'hidden after three hours' ((Get-Cam 'square').status -eq 'offline')
    Stop-Cam 'square' 'live'; Run; Check 'comes back by itself' ((Get-Cam 'square').status -eq 'ok' -and -not (Get-Cam 'square').failingSince)
    Setup; $yt.videos.Remove((Vid 'v-square')); Run; Check 'removed video hidden at once' ((Get-Cam 'square').status -eq 'offline')

    Write-Host '6. same place on another channel'
    Setup; $yt.videos.Remove((Vid 'v-square')); $yt.placeSearch = @(@{ snippet = @{ title = 'broken' } }, @{ id = @{ videoId = 'damsquare22' }; snippet = @{ title = 'Dam Square Amsterdam webcam'; channelTitle = 'Good Cams' } })
    Add-Video 'damsquare22' 'Dam Square Amsterdam webcam' (Chan 'good') 'Good Cams'
    Run; $c = Get-Cam 'square'; Check 'connected, credited to the new channel' ($c.videoId -ceq 'damsquare22' -and $c.source -eq 'Good Cams' -and $c.view -eq 'same-place' -and $c.original.source -eq 'Src square')
    Add-Video 'squareback1' 'Amsterdam Dam Square Live Cam' (Chan 'square') 'Src square'; $yt.uploads[(Chan 'square')] = @('squareback1')
    Run; $c = Get-Cam 'square'; Check 'the first camera returns' ($c.videoId -ceq 'squareback1' -and $c.source -eq 'Src square' -and -not $c.original)

    Write-Host '7. other view of the same city: a separate, honestly named camera'
    Setup; $yt.videos.Remove((Vid 'v-square')); $yt.placeSearch = @(@{ id = @{ videoId = 'amscanal222' }; snippet = @{ title = 'Amsterdam Netherlands canal live cam'; channelTitle = 'Good Cams' } })
    Add-Video 'amscanal222' 'Amsterdam Netherlands canal live cam' (Chan 'good') 'Good Cams'
    Run; $s = Get-Cam 'square-standin'
    # the place search only keeps streams that name the place or the city
    Check 'dead one hidden, stand-in shown' ((Get-Cam 'square').status -eq 'offline' -and $s.name -eq 'Amsterdam Live Cam' -and $s.lat -eq 52.37 -and $s.videoId -ceq 'amscanal222')
    Check 'number shown did not drop' ($status.shown -eq 12)
    Add-Video (Vid 'v-square') 'Amsterdam Dam Square Live Cam' (Chan 'square') 'Src square'
    Run; Run; Check 'stand-in stays for two good runs' ([bool](Get-Cam 'square-standin'))
    Run; Check 'and leaves after the third' (-not (Get-Cam 'square-standin') -and (Get-Cam 'square').status -eq 'ok')

    Write-Host '8. a stream of a different place, or not a camera, is never used'
    foreach ($t in 'Rotterdam Netherlands live cam', 'Dam Square Amsterdam walking tour live', 'Amsterdam and Townaaaaa Japan live cams', 'Dam Square live cam', 'Amsterdam news live cam Netherlands', 'Amsterdam Airport Netherlands live cam') {
        Setup; $yt.videos.Remove((Vid 'v-square')); $yt.placeSearch = @(@{ id = @{ videoId = 'wrongone222' }; snippet = @{ title = $t; channelTitle = 'Good Cams' } }); Add-Video 'wrongone222' $t (Chan 'good') 'Good Cams'
        Run; Check "refused: $t" ((Get-Cam 'square').status -eq 'offline' -and $after.cams.Count -eq 12)
    }
    Setup; $yt.videos.Remove((Vid 'v-venice')); $yt.placeSearch = @(@{ id = @{ videoId = 'wrongone222' }; snippet = @{ title = 'Venice Beach California live cam'; channelTitle = 'Good Cams' } }); Add-Video 'wrongone222' 'Venice Beach California live cam' (Chan 'good') 'Good Cams'
    Run; Check 'refused: Venice Beach, California for Venice, Italy' ((Get-Cam 'venice').status -eq 'offline' -and $after.cams.Count -eq 12)

    Write-Host '9. strangers'
    foreach ($case in @(@('small channel', 100, 100, $false), @('stream only an hour old', 50000, 1, $false), @('established channel', 50000, 100, $true))) {
        Setup; $yt.videos.Remove((Vid 'v-square')); $yt.subs = $case[1]; $yt.placeSearch = @(@{ id = @{ videoId = 'stranger222' }; snippet = @{ title = 'Dam Square Amsterdam webcam'; channelTitle = 'Unknown Person' } })
        Add-Video 'stranger222' 'Dam Square Amsterdam webcam' (Chan 'unknown') 'Unknown Person' 'live' 'public' $true (Ago $case[2])
        Run; Check "$($case[0]) -> used: $($case[3])" (((Get-Cam 'square').videoId -ceq 'stranger222') -eq $case[3])
    }

    Write-Host '10. our own request fails: nobody is marked dead'
    foreach ($m in 'nonet', 'quota', 'garbage') {
        Setup; $cams[2].status = 'offline'; $yt.mode = $m; Run
        Check "$m`: saved, 11 unverified, hidden one stays hidden, alert" ($code -eq 0 -and $status.unverified -eq 11 -and $status.offline -eq 1 -and (Has-Alert 'mostly-unread') -and @($after.cams | Where-Object { $_.failStreak -gt 0 }).Count -eq 0)
        Check "$m`: the key is not in the log or files" ($log -notmatch 'SECRETKEY' -and [IO.File]::ReadAllText("$dir/cams_status.json") -notmatch 'SECRETKEY')
    }
    Setup; Stop-Cam 'venice'; $yt.mode = 'searchquota'; Run; Check 'only searching refused: the rest is still checked' ($status.ok -eq 11 -and (Get-Cam 'venice').status -eq 'checking' -and (Has-Alert 'search-refused'))
    Check 'searching stops after the first refusal' (@($yt.calls | Where-Object { $_ -match '/search\?' }).Count -eq 1)

    Write-Host '11. safety stop: everything looks dead at once'
    Setup; $yt.mode = 'empty'; Run; Check 'not believed the first time' ($status.offline -eq 0 -and $status.unverified -eq 12 -and (Has-Alert 'mass-death'))
    Setup; foreach ($i in 1..6) { Stop-Cam "c$i" }; Run; Check 'half dead: not believed, others still ok' ($status.unverified -eq 6 -and $status.ok -eq 6)

    Write-Host '12. an error inside one camera'
    Setup; $cams[3].failStreak = 'not a number'; Stop-Cam 'c2'; Run; Check 'left as it was, others done, alert' ($code -eq 0 -and $status.ok -eq 12 -and (Has-Alert 'script-error') -and (Get-Cam 'c2').status -eq 'ok')

    Write-Host '13. broken files'
    Setup; $cams[3].kind = 'Spaceships'; Run; Check 'a catalog the app cannot read is not saved' ($code -eq 1 -and $after.version -eq 100 -and (Has-Alert 'not-saved'))
    Setup; [IO.File]::WriteAllText("$dir/backup_pool.json", '{oops'); [IO.File]::WriteAllText("$dir/refresh_state.json", 'oops'); Run; Check 'damaged helper files do not stop it' ($code -eq 0 -and $status.ok -eq 12)
    Setup; [IO.File]::WriteAllText("$dir/live_cams.json", '{"version":5,"cams":[')
    & $script -Catalog "$dir/live_cams.json" -ApiKey 'K' -Http $fake 6>$null; Check 'damaged catalog: stops, touches nothing' ($LASTEXITCODE -eq 1 -and [IO.File]::ReadAllText("$dir/live_cams.json") -eq '{"version":5,"cams":[')

    Write-Host '14. limits'
    Setup; Run @{ SearchesPerRun = 5 }; Check 'searches per run' (@($yt.calls | Where-Object { $_ -match '/search\?' }).Count -eq 5)
    Setup; Run @{ SearchesPerDay = 3 }; Run @{ SearchesPerDay = 3 }; Check 'searches per day, over two runs' (@($yt.calls | Where-Object { $_ -match '/search\?' }).Count -eq 3)
    Setup; $old = [IO.File]::Exists("$dir/live_cams.json"); Run @{ DryRun = $true }; Check 'dry run saves nothing' ($after.version -eq 100 -and -not $status)
    Setup; Run @{ MaxMinutes = 0 }; Check 'out of time: still saves' ($code -eq 0 -and $after.cams.Count -eq 12 -and (Has-Alert 'out-of-time'))
    Setup; Stop-Cam 'c1'; Stop-Cam 'c2'; $cams[3].channel = $cams[2].channel; $cams[3].title = $cams[2].title; $cams[3].name = $cams[2].name; $cams[3].city = $cams[2].city
    $yt.uploads[(Chan 'c1')] = @('sharedvid01'); Add-Video 'sharedvid01' $cams[2].title (Chan 'c1') 'Src c1'; Run
    Check 'one video is never given to two cameras' (@($after.cams | Where-Object { $_.videoId -ceq 'sharedvid01' }).Count -eq 1)
} finally { Remove-Item $dir -Recurse -Force }
Write-Host ''; Write-Host "$passed passed, $failed failed (PowerShell $($PSVersionTable.PSVersion))"
if ($failed) { exit 1 }; exit 0
