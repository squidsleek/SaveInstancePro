# SaveInstance Pro

Client-surface export for a Roblox session, built on top of the
[roblox-executor-mcp](https://github.com/notpoiu/roblox-executor-mcp) local bridge.

One run produces four things that line up with each other:

| Stage | What it does | Where it lands |
| --- | --- | --- |
| sources | Waits for the bridge decompiler map, records the archive URL | bridge memory + `archiveUrl` in manifest |
| traffic | Bounded outgoing remote capture: method, remote, rate, argument shapes, calling script | manifest `traffic` |
| scan | One pass over the DataModel: parts, bounds, remotes, scripts, assets | manifest `inventory` |
| dump | Provider chain: native `saveinstance()` first, upstream serializer second, output verified by file diff | executor workspace |

`saveinstance()` alone hands you a black-box `.rbxm`. This hands you the `.rbxm`
plus a machine-readable map of what is inside it and which module talks to which
remote.

## Requirements

- An executor with `writefile`, `readfile`, `listfiles` and `request` / `HttpGet`
- The MCP bridge running locally on `http://localhost:16384`
- A Roblox session connected through the bridge connector

`saveinstance()` is *not* required. The dump stage falls back to the
UniversalSynSaveInstance serializer only when `SIP.Saver.allowUssi = true` and
the executor ships no saver of its own (Nexomia exposes `decompile`,
`getinstances` and `getnilinstances`, but no saver). That fallback is **off by
default**: it needs patches for modern `Content` properties, it stalls the client
thread, and on a 78k-instance place it hard-crashes the Roblox client. Leave it
off unless you accept that risk on a smaller place.

## Load

```lua
local SIP = loadstring(game:HttpGet("https://raw.githubusercontent.com/squidsleek/SaveInstancePro/main/SaveInstancePro.lua"))()
SIP.run()
```

Or paste the whole file — the module returns itself, so `SIP` is whatever you assign it to.

## Commands

```lua
SIP.run()                             -- sources + scan + dump (no traffic capture)
SIP.run("full")                       -- include scripts in the dump
SIP.run("deep")                       -- include decompile inside saveinstance
SIP.run("nilinstances")               -- + nil instances, players kept
SIP.run("traffic", { trafficWindow = 30 })
SIP.sourcesOnly()                     -- just the decompiled tree summary
SIP.trafficOnly(15)                   -- just a 15s capture window
SIP.capabilities()                    -- what this executor can actually do
SIP.localSources({ maxScripts = 100 })-- executor-side decompile fallback
SIP.dumpPayload(SIP.Presets.deep)     -- inspect the exact saveinstance payload
SIP.Bridge.pullArchive = true         -- pull the zip into the executor workspace
SIP.Bridge.url = "10.0.0.4:16384"     -- cross-machine bridge
```

Presets: `map` (default), `full`, `deep`, `scripts`, `assets`, `nilinstances`, `traffic`.

## Dump options

`SIP.Dump` holds the defaults; every key is passed straight to the serializer and
can be overridden per run.

| Key | Default | Effect |
| --- | --- | --- |
| `Mode` | `full` | `full` keeps the hierarchy; `optimized` flattens |
| `noscripts` | `false` | Drop script instances |
| `nonscripts` | `false` | Keep only scripts |
| `scriptcache` | `true` | Reuse already-fetched sources |
| `decompile` | `false` | Decompile inside the dump |
| `DecompileTimeout` | `10` | Seconds before a decompile is cancelled |
| `IgnoreNotArchivable` | `true` | Save instances with `Archivable = false` |
| `IgnoreDefaultProperties` | `true` | Skip properties still at class defaults |
| `IgnoreSpecialProperties` | `false` | Keep terrain and MeshPart sizes intact |
| `RemovePlayerCharacters` | `true` | Drop player characters |
| `SavePlayers` | `false` | Keep the Players subtree |
| `NilInstances` | `false` | Include `getnilinstances()` output |
| `IsolateLocalPlayer` | `false` | LocalPlayer children into their own folder |
| `IsolateStarterPlayer` | `false` | Same for StarterPlayer |
| `SaveNonCreatable` | `false` | Non-serializable classes as folders |
| `IgnoreList` | `{}` | Instances, classes or `{Class = {Name}}` pairs |
| `DecompileIgnore` | `{}` | Classes to leave compiled |
| `ExtraInstances` | `{}` | Save these plus the place |

`saveinstance()` always receives `ignore = { CoreGui, CorePackages }` on top of
whatever you pass.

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
dump        ok, callOk, source, elapsedMs, files[], verified, preset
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

## Where the pieces came from

Built from scratch here, with two deliberate borrowings:

- **UniversalSynSaveInstance** (`rbxlx/UniversalSynSaveInstance`, MPL-2.0) — its
  option contract is what `SIP.Dump` mirrors, and its notes on terrain,
  oversized MeshParts and non-archivable instances are why those defaults are
  set the way they are. Its 66 KB serializer and its remote loadstrings are not
  vendored; the saver chain loads it at runtime if nothing local exists.
- **Cobalt** — its release URL 404s upstream, so the bridge's `ensure-remote-spy`
  fails. The capture hook here is self-contained instead of depending on it.

## Notes

- The hook stays installed after the run and becomes a pass-through. Restoring a
  metatable mid-session is riskier than leaving a no-op wrapper.
- `SIP.localSources()` calls `decompile()` inline, which can stall a large place
  long enough for the bridge heartbeat to drop. It is opt-in for that reason.
- Everything talks to `127.0.0.1` only.

## Tested

Against a live session (Frieren Battlegrounds, 2026-12-10):

- scan: 78,839 instances, 276 classes, 21,787 parts, 61 remotes, 2,220 unique asset ids
- sources: 248 scripts, 9.9 MB decompiled, 0 empty
- traffic: `WorldStream:FireServer` at 19 calls / 8s, origin resolved to `VoxelClient`
- capabilities: `saveinstance` absent, `decompile` / `getinstances` / `getnilinstances` present

Known crash (fixed in v1.5.1):

- v1.5.0 shipped with `SIP.Saver.allowUssi = true`. On 2026-12-20 `SIP.run()` on
  the same 78k-instance place invoked the USSI serializer and hard-crashed the
  Roblox client (Crashpad dump, 1.84 GB used) about 42 seconds after connect.
- v1.5.1 sets `allowUssi = false` by default and prints a `[SIP] <stage>` line
  before every stage so any future failure names the stage that died.
