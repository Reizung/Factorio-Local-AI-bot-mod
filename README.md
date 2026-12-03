# Factorio 2.1 AI Companion

Multiplayer-safe AI engineer companions for **Factorio 2.1** (`base` game only, no expansions) powered by a zero-dependency external Python 3 RCON bridge and Ollama tool-calling models.

Summon one or more named character companions (`Ada`, `Bob`, `Rex`, etc.) directly into your factory. Give orders in regular Factorio chat or let them plan, supply themselves, build factory blocks, fight biters, and coordinate deliveries as a team.

---
Caution: EXTREMELY work in progress, Working in Antigravity to solve all kinds of issues, bugs, template positioning, logic etc. This is basically only a tech demo at this point. Bots will listen, will follow, and will defend, my testing has been done with Gemma 4 12B model running localy. Your results may vary using other Models or cloud models.
## Key Features

- **Autonomous Modular Factory Building, Adaptive Mining Outposts & Routing:** Establish full mining outposts (`build_outpost` / `build_module="mining_outpost"`) directly on ore patches with adaptive rotation away from water/obstacles, optional smelting, output chests, perimeter turrets/walls, auto-saved landmarks, and automatic tier selection (`auto`: burner -> stone -> steel -> electric furnaces, fast/express belts, wooden/iron/steel chests). Also includes classic stamps (`burner_drill_furnace`, `electric_miner_row`, `smelting_column`, `assembler_line`, `steam_power_block`, with `output_chest=true`), `analyze_bom`, `resume_ghosts`, and A* grid routing (`connect_belts`, `extend_power`, `connect_pipes`).
- **Named Persistent Landmarks & Factorio Map Tag Sync:** Save named locations (`set_landmark`, `list_landmarks`, `delete_landmark`) or place normal Factorio map tags (`M` -> Add tag, e.g. `west_iron` or `def: south_gate`) — player map tags are synced automatically into `Landmarks:` on creation, rename, and deletion.
- **Manual-Mode Multi-Step Execution:** Even in `manual` mode, bots continue executing a player-ordered `Plan` step by step until completed and then wait quietly without initiating autonomous side projects.
- **Self-Sufficient Supply Gathering:** Bots scan and pull items dynamically from nearby chests, furnace/assembler outputs, transport belts, and ground drops (`scan_nearby_items`, `fetch_items`), load ore and fuel into furnaces (`smelt_items`), and refuel burners (`refuel_machines`) instead of stalling when inventory runs low.
- **Combat, Defense & Modded Weapon Discovery:** Auto-equip the best gear (`equip_gear`), gather drops (`pickup_items`), escort players (`guard_player`), patrol perimeters (`defend_area`), reflexively return fire/kite/heal with `raw-fish`, and inspect nearby chests dynamically so modded weapons/ammo/armor can be fetched and equipped by runtime prototype name.
- **Vehicles & Ride-Along:** Bots pathfind around obstacles, hop automatically into free passenger seats when you board a car, tank, or spidertron (`follow_player`), exit when you do, and even return fire from passenger seats while guarding you.
- **Multi-Bot Team Coordination:** Run multiple specialized bots (`builder`, `miner`, `logistics`, `defender`, `general`) sharing a logistics queue (`request_items`, `fulfill_request`, `list_requests`, `cancel_request`, `get_team_status`) and build zone reservations so teammates don't overwrite each other's builds.
- **Dual-Speed Reasoning, Dynamic Tools & Hybrid Models:** Keep chat commands snappy (`OLLAMA_CHAT_THINK=false`) while allowing deeper step-by-step reasoning and persistent working plans (`set_plan` / `update_plan_step` / `clear_plan`) during `[AUTONOMOUS]` and `[EVENT]` background turns (`OLLAMA_AUTONOMOUS_THINK=true`). Safe additive tool filtering (`DYNAMIC_TOOLS_ENABLED=true`) keeps prompt schemas focused per role without hiding cross-role tools when requested, and hybrid mode (`PLANNER_LLM_*`) lets you pair a fast chat model with a heavier planning model.
- **Distinct Role Colors, Map Ping Orders & Backpack Hygiene:** Every role spawns with a signature character color (`orange` builder, `blue` miner, `green` logistics, `red` defender, `cyan` general). Ping any location in Factorio (`Ctrl+Alt+Click` `[gps=x,y]`) to order bots to build, move, defend, fortify, or upgrade at that ping without saving a landmark first. Call `dump_excess` (or click **Dump Junk** in the HUD) to burn excess wood in furnaces/boilers and deposit junk strictly into **unfiltered** chests (never touching filtered chests, requester/buffer chests, or weapons/ammo/armor).
- **Area Upgrades, Landmark Patrols & Auto-Respawn:** Upgrade unlocked tiers across an area (`upgrade_area`: stone -> steel furnaces, yellow -> red/blue belts, assemblers, inserters, chests), send defenders on multi-landmark security rounds that repair walls and refill turrets (`patrol_landmarks`), and recover dropped equipment/armor safely from character corpses on auto-respawn (`recover_corpse`).
- **In-Game HUD, Visual Inventory & Live Spawning:** Click **AI Bots** in the top-left corner to open a collapsible panel where you can spawn new companions with custom names/roles/modes directly inside Factorio, preview each bot's top inventory items with 1-click **Give Me** / **Dump Junk** / stack transfer / **Respawn** buttons, watch HP/ammo/plans, or trigger **Come**, **Follow**, **Guard**, **Auto/Manual**, **Stop**, **Dismiss**, and **Stop All**. Bots also display live status lines overhead and place map chart tags for active tasks.
- **Fast-Path & Parallel Multi-Bot Workers:** Urgent orders (`@all stop`, `@Ada come here`, `follow me`, `guard me`, vehicle boarding, mode switches) execute in milliseconds via a deterministic fast-path without waiting on Ollama, while background LLM turns run concurrently per bot (`BRIDGE_MAX_WORKERS=4`) with role personalities (`ROLE_PERSONAS`) and cooldown-gated situational callouts.
- **100% Multiplayer & Save/Reload Safe:** All mutable mod state lives strictly inside Factorio's `storage` table with deterministic sorting and empty `on_load` — no desyncs, and other players only need the `.zip` mod file.

---

## How It Works

```text
+-----------------------------------+
| Factorio 2.1 Dedicated Server     |
|  - ai-companion Lua mod (v1.5.0)  |
|  - Deterministic per-tick tasks   |
|  - 100% state in Lua `storage`    |
+-----------------+-----------------+
                  |  TCP RCON (JSON: /ai_cmd ...)
                  v
+-----------------+-----------------+
| Python 3 Bridge (`python3 -m bridge`, pure stdlib)
|  - Chat priority > [EVENT] > [AUTONOMOUS] loop
|  - Isolated per-bot memory & persistent plans
|  - Dual-speed `think` dispatch + tool schema validation
+-----------------+-----------------+
                  |  HTTP POST (/api/chat JSON)
                  v
+-----------------+-----------------+
| Local or Remote Ollama Server     |
|  - e.g. gemma4:12b, tool-capable  |
+-----------------------------------+
```

1. **In-Game Execution (`mod/`):** Factorio's mod sandbox cannot make direct network calls, so all in-world movement, pathfinding, entity placement, chest scanning, combat, and multi-tick task queues run deterministically inside the Lua mod and expose JSON commands over Factorio's RCON interface.
2. **External Brain (`bridge/`):** The external Python bridge polls RCON (`ai_poll_chat`, `ai_get_state`, `ai_get_factory_summary`, `ai_list_requests`) using only the Python 3 standard library. Direct player chat strictly preempts autonomous background ticks, casual player-to-player chatter without addressing a bot (`@Name` or `@all`) is ignored, and completed/blocked tasks trigger immediate `[EVENT]` replanning.
3. **Multiplayer Advantage:** Because Factorio uses deterministic lockstep simulation across peers, **every player joining your game must have the small Lua mod (`ai-companion_1.5.0.zip`) installed** in their `mods/` folder — however, **only the host/server runs Python, the bridge, and Ollama / the AI API**. Joining friends do not need Python, Ollama, GPUs, or API keys.

---

## AI Model & API Compatibility (Local & Non-Local)

| Backend / Setup | Out-of-the-Box Support | Notes |
| --- | --- | --- |
| **Local Ollama** (`http://localhost:11434/api/chat`) | Yes (Default) | Works immediately with any tool-capable Ollama model (`gemma4:12b`, etc.) by setting `OLLAMA_MODEL`. |
| **Remote / LAN / Cloud-Hosted Ollama** | Yes (via `.env`) | Point `OLLAMA_URL=http://<host>:11434/api/chat` (no code changes needed; `OllamaClient` sends standard `/api/chat` JSON requests). |
| **OpenAI-Compatible APIs** (OpenAI, Gemini OpenAI-compat, OpenRouter, LM Studio, vLLM) | Yes (`LLM_BACKEND=openai`) | Set `LLM_BACKEND=openai`, `OPENAI_BASE_URL`, `OPENAI_API_KEY`, and `OPENAI_MODEL` (optional `OPENAI_REASONING_EFFORT`) — implemented in pure stdlib via `bridge/openai_compat.py`. |
| **Hybrid Dual-Model Mode** | Yes (`PLANNER_LLM_*`) | Pair a fast local chat model (e.g., Ollama for `self.llm`) with a stronger remote or larger planner model (`PLANNER_LLM_BACKEND`, `PLANNER_LLM_URL`, `PLANNER_LLM_MODEL`, `PLANNER_LLM_API_KEY`) for `[AUTONOMOUS]` and `[EVENT]` turns. |

*(Offline testing is also built in via `python3 -m bridge --mock-llm`, no LLM server required.)*

---

## Repository Structure

- [`mod/`](mod/) — Factorio 2.1 Lua mod (`ai-companion` v1.5.0) and in-game automated test scenario (`mod/scenarios/test-suite/`).
- [`bridge/`](bridge/) — Pure Python 3 stdlib RCON + Ollama/OpenAI-compat bridge (`agent.py`, `fast_path.py`, `config.py`, `memory.py`, `ollama.py`, `openai_compat.py`, `rcon.py`, `tools.py`, `mock_llm.py`).
- [`scripts/start_local_server.py`](scripts/start_local_server.py) — Helper script to launch Factorio 2.1 as a local dedicated server with RCON enabled.
- [`scripts/package_release.py`](scripts/package_release.py) — Builds and verifies release archives (`dist/ai-companion_1.5.0.zip` & `dist/factorio-ai-companion-1.5.0-complete.zip`).
- [`scripts/run_tests.py`](scripts/run_tests.py) — Headless Factorio 2.1 test pipeline (prototype checks, Lua scenario suite, RCON + Save/Reload, and 4-bot UPS benchmark).
- [`tests/`](tests/) — Python `pytest` unit test suite.
- [`INSTRUCTIONS.txt`](INSTRUCTIONS.txt) — Plain-text standalone setup & command cheat sheet included in the release bundle.

---

## Setup & Usage Instructions

### Prerequisites

1. **Factorio 2.1** (base game only; e.g., via Steam or standalone).
2. **Python 3.10+** (standard library only — zero external `pip install` packages required).
3. **Ollama** running locally or reachable on your network with a tool-capable model, for example:
   ```sh
   ollama pull gemma4:12b
   ```

### Step A — Install the Mod in Factorio

Copy `ai-companion_1.5.0.zip` (from Releases or built via `scripts/package_release.py`), **without unzipping it**, into Factorio's `mods` directory (or symlink `mod/` as `ai-companion` for development):

- **Linux:** `~/.factorio/mods/`
- **Windows:** `%APPDATA%\Factorio\mods\`
- **macOS:** `~/Library/Application Support/factorio/mods/`

Enable **`base`** and **`ai-companion`** in Factorio's Mods menu.

### Step B — Configure `.env`

```sh
cp .env.example .env
```

Review the key settings in `.env`:

```env
RCON_HOST=127.0.0.1
RCON_PORT=27015
RCON_PASSWORD=testpass

OLLAMA_URL=http://localhost:11434/api/chat
OLLAMA_MODEL=gemma4:12b
OLLAMA_THINK=false
OLLAMA_CHAT_THINK=false
OLLAMA_AUTONOMOUS_THINK=true
OLLAMA_AUTONOMOUS_NUM_PREDICT=1536
OLLAMA_NUM_CTX=8192
OLLAMA_KEEP_ALIVE=30m
OLLAMA_TIMEOUT=60

FAST_PATH_ENABLED=true
BRIDGE_MAX_WORKERS=4
CALLOUT_COOLDOWN=120.0

BOT_SPAWNS=Ada:builder,Bob:miner,Rex:defender
```

- **Reasoning tuning:** Keep `OLLAMA_CHAT_THINK=false` and `OLLAMA_AUTONOMOUS_THINK=true` for fast chat replies + deeper autonomous planning. For maximum reasoning on every turn, set `OLLAMA_THINK=true`, `OLLAMA_CHAT_THINK=true`, `OLLAMA_AUTONOMOUS_THINK=true`, `OLLAMA_AUTONOMOUS_NUM_PREDICT=0`, and increase `OLLAMA_TIMEOUT=120`.
- **Responsiveness:** `FAST_PATH_ENABLED=true` handles urgent commands (`stop`, `come here`, `follow me`, `guard me`, vehicles, modes) locally without waiting for Ollama; `BRIDGE_MAX_WORKERS=4` runs multi-bot LLM turns concurrently.
- **Spawning multiple bots:** Define comma-separated `Name:role` pairs in `BOT_SPAWNS`, pass `--spawn Name:role` on the CLI, or click **AI Bots → + Spawn** directly in the in-game HUD while playing (the bridge auto-discovers newly spawned bots on the next poll).
- **Available bot roles:** `builder`, `miner`, `logistics`, `defender`, `general`.

### Step C — Start a Local Dedicated Server (Required for RCON)

Factorio only opens its RCON TCP listener in `--start-server` mode (not via GUI Singleplayer or Host Game). Open **Terminal 1** in the repository root and run:

```sh
python3 scripts/start_local_server.py
```

To host an existing save instead of generating a new map:

```sh
python3 scripts/start_local_server.py --save ~/.factorio/saves/your-world.zip
```

### Step D — Start the AI Bridge

Open **Terminal 2** in the repository root and run:

```sh
python3 -m bridge
```

*(Or pass bots/options explicitly on the command line: `python3 -m bridge --spawn Ada:builder --spawn Cara:logistics --spawn Rex:defender`)*

### Step E — Join from Factorio and Play

1. Launch Factorio normally (e.g., from Steam).
2. Open **Multiplayer → Connect to address**.
3. Connect to `127.0.0.1` (default game port `34197`).
4. Open chat (`TAB` / `ENTER`) and talk to your bots!

---

## Chat Commands & Examples

Bots ignore casual player chat between humans. Address a bot by name or `@Name` (or `@all` for every active bot):

### Movement & Vehicles
- `@Ada come here` — Walks/paths to your current position.
- `@Ada follow me` — Follows you and automatically boards free passenger seats when you drive cars, tanks, or spidertrons (exiting when you do).
- `@Ada enter vehicle` / `@Ada exit vehicle` — Boards or exits nearby vehicles on command.

### Autonomous Factory Building & Mining Outposts
- `@Ada [gps=45,-12] establish a mining outpost with smelting, chests, and turrets` — Plans an adaptive terrain-aware outpost on the ore patch (`build_outpost`), auto-picks unlocked tech tiers (`burner`/`stone`/`steel`/`electric`), places output chests & perimeter defenses, and saves a landmark automatically.
- `@Ada build module smelting_column 2` — Plans, clears trees/rocks, and builds a smelting column (supports `output_chest=true` and `tier=auto`); automatically fetches/smelts/mines/crafts missing materials when `auto_supply` is enabled.
- `@Ada build module electric_miner_row 3` / `steam_power_block 1` / `assembler_line 2 recipe=iron-gear-wheel`
- `@Ada finish blueprints here` — Scans nearby player-placed blueprint ghosts and finishes building them.
- `@Ada what is missing here` — Inspects the missing bill of materials (`analyze_bom`) around your position.

### Materials, Chests, Belts & Furnaces
- `@Ada scan chests` — Lists available items across nearby chests, belts, machines, and ground drops.
- `@Ada fetch 20 iron-plate` — Pulls needed items automatically from chests, furnace/assembler outputs, transport belts, and ground drops.
- `@Ada smelt 10 copper-plate` — Loads ore and fuel into furnaces and collects finished plates.
- `@Ada refuel machines` — Top-ups coal/wood/solid-fuel in nearby burner machines.

### Combat, Defense & Modded Weapons
*(Drop weapons/ammo/armor with `Z`, or place them in a chest beside you)*
- `@Rex pickup items` — Loots nearby ground items and automatically equips the best weapon, matching ammo, and armor.
- `Rex, check the chest next to me for a weapon and use it` — Dynamically inspects nearby chests via `scan_nearby_items` (supports modded item prototype names), fetches weapon + ammo, and switches to it.
- `@Rex switch to shotgun` — Switches active weapon.
- `@Rex guard me` / `@Rex defend the area` — Escorts you (including shooting from vehicle passenger seats) or holds a perimeter zone.
- All active bots automatically return fire at nearby enemies, kite out of melee range, and eat `raw-fish` below 65% health.

### Routing, Maintenance, Upgrades, Pings, Research & Landmarks
- `@Ada [gps=45,-12] build smelting_column 2 here` — Any chat ping (`Ctrl+Alt+Click` on map/ground) gives bots `PingPos` / `anchor="ping"` directly.
- `@Ada dump junk` — Burns excess wood in furnaces/boilers and deposits excess wood/stone/ore into the nearest **strictly unfiltered** chest (never touches filtered/requester/buffer chests).
- `@Ada upgrade base` — Fast-replaces unlocked tiers nearby (`stone-furnace` → `steel-furnace`, belts, assemblers, inserters, chests).
- `@Ada save landmark armory` / `@Ada list landmarks` — Saves or lists persistent named base coordinates (`Landmarks:` context).
- `@Ada connect belts from iron_mine to main_smelters` — Routes a transport belt line avoiding water, cliffs, and buildings (`extend power`, `connect pipes` also supported).
- `@Ada repair base` — Repairs damaged structures (`repair-pack`) and rebuilds lost structures tracked on destruction.
- `@Rex fortify gate_north` / `@Rex patrol landmarks` — Places loaded gun turrets or walks security rounds between landmarks, repairing walls and refilling turrets along the route.
- `@Ada research logistics` / `@Ada supply labs` — Queues technology research and loads science packs into labs.

### Multi-Bot Team Coordination
- `@Ada request 20 iron-plate` — Posts a supply request to the shared team queue.
- `@Cara fulfill request` — Logistics bot picks up the requested items and delivers them to Ada.
- `@Ada team status` — Reports active bots, open/claimed requests, and reserved build zones.

### Modes & Emergency Stop
- `@all stop` — Immediately halts all bots (cancels movement, mining, construction, queues, and firing).
- `@Ada autonomous` / `@Ada manual` — Toggles idle autonomous planning on or off.

---

## Troubleshooting (FAQ)

- **`ConnectionRefusedError: [Errno 111]` when starting the bridge:** Factorio must be launched via `python3 scripts/start_local_server.py` (headless `--start-server` mode), then joined via Multiplayer (`127.0.0.1`), because GUI Singleplayer/Host Game does not open RCON.
- **Do multiplayer friends need this mod, Python, or Ollama?** Every connecting friend needs the small Lua mod (`ai-companion_1.5.0.zip`) in their `mods/` folder, because Factorio simulates the mod deterministically on all peers. However, **only the host/server** needs Python, `python3 -m bridge`, and Ollama / API keys.
- **How do I keep a bot strictly on manual chat orders?** Send `@Ada manual` in chat (or click **Manual** in the HUD) to disable autonomous background planning.

---

## Packaging & Automated Tests

Build and verify standalone release zips (`dist/ai-companion_1.5.0.zip` and `dist/factorio-ai-companion-1.5.0-complete.zip`):

```sh
python3 scripts/package_release.py --verify
```

Run Python unit tests and the full headless Factorio 2.1 integration test pipeline (prototype validation, 23-stage in-game Lua scenario, RCON + `--mock-llm` + `/server-save` & reload, and 1000-tick 4-bot UPS benchmark):

```sh
pytest -v tests/test_bridge.py
python3 scripts/run_tests.py --steps 1,2,3,4
```
