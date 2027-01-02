# Command line

`vital` reports on your Mac as text or JSON. It never quits an app, deletes user files, or changes system settings, so it is safe to hand to scripts and AI agents.

## Install

| How you installed Vital | Command line |
|---|---|
| Homebrew | `vital` is linked automatically |
| npm | `npm install -g vital-mac` |
| DMG | `sudo ln -s /Applications/Vital.app/Contents/MacOS/Vital /usr/local/bin/vital` |

Any other name works too, but the binary must be started as `vital` (lowercase) or with a command as its first argument, which is what tells it to answer in the terminal instead of opening the menu bar app.

## Commands

```
vital status [--json]
vital budget [--json]
vital agents [--json]
vital ports [--json]
vital clutter [--stale 7d] [--json]
vital run [--slots N] [--timeout S] -- <cmd>
vital skill [install [--force] | print]
vital apps [--by cpu|memory|power|disk] [-n 10] [--processes] [--json]
vital history [cpu|memory|heat|down|up] [--range 1h] [--json]
vital help | version
```

`status`, `budget`, `agents` and `apps` take a live reading, which needs about a second. They work whether or not the menu bar app is running.

`budget` prints a compact pre-flight headroom summary (RAM pressure, swap, thermals, battery, and `recommendedParallelism`) so coding agents can throttle heavy parallel builds or subagents on low-RAM Macs.

`agents` lists active coding agents (Claude Code, Codex, Cursor, T3 Code, Gemini CLI, Aider, etc.), local AI runtimes (Ollama, MLX, vLLM, LM Studio, ComfyUI), standalone MCP servers, and detached leftover background helpers.

`ports` lists listening local TCP ports for your user with their owning process and working directory, using `libproc` directly.

`clutter` audits rebuildable developer caches and stale Git worktrees (read-only) under consented non-TCC developer roots (`~/Developer`, `~/Projects`, `~/Code`, `~/.claude/worktrees`, etc., configurable in `~/.config/vital/config.json`).

`run` gates a heavy build or test command behind a zero-daemon kernel `flock` slot in `~/Library/Application Support/Vital/run-slots/`, respecting live memory/thermal budget and `exec`ing directly so the kernel releases the slot on exit.

`skill install` writes a lightweight `SKILL.md` into detected coding-agent skill directories (`~/.claude/skills/vital`, `~/.codex/skills/vital`) without overwriting existing files unless `--force` is passed.

`apps` groups every helper process under its app, so "Google Chrome" is one row with its process count. CPU is a share of the whole Mac. `--processes` adds each app's processes (JSON only).

`history` reads the 24 hour record the menu bar app keeps in `~/Library/Application Support/Vital/history-24h.json`: one-minute averages of CPU, memory, heat and network. It has gaps while the Mac sleeps or Vital is not running. `--range` accepts 5m up to 24h, such as `90m` or `6h`.

## JSON

`--json` prints one object. `schema` is its version and changes only when a field is removed or changes meaning. A missing field means the value is not available on this Mac (no battery, no temperature sensor).

Units are in the name: `...Bytes`, `...BytesPerSecond`, `...Celsius`, `...Percent`.

```json
{
  "schema": 1,
  "summary": { "level": "good", "title": "Your Mac is running well" },
  "cpu": { "percent": 18.6, "cores": 8 },
  "memory": { "percent": 75.3, "usedBytes": 6442450944, "totalBytes": 8589934592, "pressure": "elevated" },
  "heat": { "state": "nominal", "hottestCelsius": 42, "fans": [{ "index": 0, "rpm": 0 }] },
  "notResponding": []
}
```

## For AI agents

Tell your agent to run `vital budget --json` before spawning parallel work, wrap heavy builds in `vital run -- <cmd>`, and use `vital status --json` or `vital agents --json` when something is slow. Exit status is 0 on success, 1 on failure and 2 for a usage error; errors go to standard error. Aside from `vital skill install` (which writes `SKILL.md`) and `vital run` (which executes the command you pass), nothing here writes to disk or changes the system.
