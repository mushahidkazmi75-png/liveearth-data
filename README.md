# liveearth-data

The live camera list of the Live Earth Map app: `live_cams.json`.
A GitHub Action (`.github/workflows/refresh-cams.yml`) checks every camera every four hours and keeps the video ids current.
`cams_status.json` shows the result of the last check. `backup_pool.json` holds spare streams, `refresh_state.json` the search counter.
City centres in `place_centers.json` come mostly from Natural Earth (public domain).
