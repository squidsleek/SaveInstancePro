# SaveInstance Pro

Client-surface export for a Roblox session, built on top of the
[roblox-executor-mcp](https://github.com/notpoiu/roblox-executor-mcp) local bridge.

One run produces four things that actually line up with each other:

| Stage | What it does | Where it lands |
| --- | --- | --- |
| sources | Waits for the bridge decompiler map to finish, records the archive URL | bridge memory + `archiveUrl` in manifest |
| traffic | Bounded outgoing remote capture: method, remote, call rate, argument shapes, calling script | manifest `traffic` |
| scan | One pass over the DataModel: parts, bounds, remotes, scripts, assets | manifest `inventory` |
| dump | `saveinstance()` with a real option set, output verified by file diff | executor workspace |

`saveinstance()` alone hands you a black-box `.rbxm`. This hands you the `.rbxm`
plus a machine-readable map of what is inside it and which module talks to which
remote.

## Requirements

- An executor with `request` or `game:HttpGet`, `writefile`, `listfiles`
- The MCP bridge running locally on `http://localhost:16384`
- A Roblox session connected through the bridge connector

## Load

```lua
local SIP = loadstring(game:HttpGet("https://raw.githubusercontent.com/USER/REPO/main/SaveInstancePro.lua"))()
SIP.run()
```

Or paste the whole file — the module returns itself, so `SIP` is whatever you assign it to.

## Commands

```lua
SIP.run()                             -- sources + scan + dump (no traffic capture)
SIP.run("full")                       -- include scripts in the dump
SIP.run("deep")                       -- include decompile inside saveinstance
SIP.run("traffic", { trafficWindow = 30 })
SIP.sourcesOnly()                     -- just the decompiled tree summary
SIP.trafficOnly(15)                   -- just a 15s capture window
SIP.Bridge.pullArchive = true         -- pull the zip into the executor workspace
SIP.Bridge.url = "10.0.0.4:16384"     -- cross-machine bridge
```

Presets: `map` (default), `full`, `deep`, `scripts`, `assets`, `traffic`.

## Output

- `sip_<place>_<placeId>_scripts.zip` — only with `pullArchive`; normally the zip
  stays on the machine running the bridge
- `sip_<place>_<placeId>.report.json` — the manifest
- console summary — one block, counts and paths

Manifest shape:

```
game        name, placeId, gameId, jobId, creator, players
sources     clientId, count, totalBytes, largest[], archiveUrl
traffic     window, totalCalls, remotes, list[] { name, class, path, method,
            calls, perSecond, origin, originScript, args[] }
inventory   scanned, classes[], services[], parts{total,anchored,meshes,bounds},
            remotes{count,list[]}, scripts{byClass,readable},
            assets{references,unique,byKind,ids[],external[]}
dump        ok, elapsedMs, files[], verified, preset
diff        assetsAdded/Removed, remotesAdded/Removed (vs the previous run in-process)
```

## What the traffic stage does and does not do

It installs exactly one `__namecall` wrapper, records outgoing `FireServer` /
`InvokeServer` / `FireAllClients` calls during a fixed window, then stops
recording. The wrapper always forwards to the original function first, so game
behaviour is unchanged. Argument capture is shape-only: numbers, short strings,
`Instance` paths, table sizes, everything else as a `typeof` name. Strings 16
chars or longer with no whitespace are redacted, since remote arguments can
carry session material.

It does not block, mutate, or replay calls. It does not intercept incoming
events or `RemoteFunction` returns. There is no auto-replay path by design.

## Notes

- The hook stays installed after the run and becomes a pass-through. Restoring a
  metatable mid-session is riskier than leaving a no-op wrapper.
- `Cobalt` (the spy shipped with the bridge) is unusable here: its release URL
  404s upstream, so the bridge's `ensure-remote-spy` fails. This script carries
  its own capture instead of depending on it.
- Everything talks to `127.0.0.1` only.

## Tested

Against a live session (Frieren Battlegrounds, 2026-12-10):

- scan: 78,839 instances, 276 classes, 21,787 parts, 61 remotes, 2,220 unique asset ids
- sources: 248 scripts, 9.9 MB decompiled, 0 empty
- traffic: `WorldStream:FireServer` at 19 calls / 8s, origin resolved to `VoxelClient`
