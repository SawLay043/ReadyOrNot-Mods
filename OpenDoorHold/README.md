# OpenDoorHold

A UE4SS Lua mod for **Ready or Not 1.6** + **SWAT Unleashed 0.9.9.1** that automatically halts clearing SWAT AI before they cross secondary open doorways and get shot in the fatal funnel.

## What It Does
- **Fatal-funnel protection with velocity lookahead**: Polls at 100 ms while clearing and projects moving officers ahead (`0.45 s`, capped at `130 cm`) so they start braking *before* stepping into an open doorway.
- **Direct approach & hallway side-door crossing**: Detects both direct approach toward an open doorway and walking past open side doors in hallways (even at 70°–90° angles), without triggering on doors behind the team.
- **Entry-door exclusion & latched entry state**: Tracks and excludes the entry doorway (plus nearby double/adjacent frames within `240 cm`) and arms once at least `min(2, #officers)` have entered (`>= 150 cm` past entry). Entry state is latched per clear session so U-turning around partition walls never un-arms the element.
- **Split-Sector Security on Gold**:
  - **1 open door**: Assigns the closer sub-element (`Red` or `Blue`) to **Cover** the open doorway, and drops the other sub-element into native **HOLD** (`GiveHoldCommand` with a clean SWAT Unleashed move-to-centroid fallback) so they rotate and scan open angles/balconies instead of staring at a wall.
  - **2+ open doors**: Assigns the closer sub-element to Cover Door 1 and the other sub-element to Cover Door 2 (with an optional 3rd-door split when 3+ officers are present).
  - **Single sub-element (`Red` or `Blue`)**: Issues full team-level Cover on Door 1 (plus closest-officer split on 2+ open doors).
- **Respects player overrides**: Fires at most once per clear session and latches triggered doors for `25 s` so follow-up Move / Clear / Fall In orders are never fought.

## Requirements
- **Ready or Not** 1.6 (Unreal Engine 5.3)
- **UE4SS** 4.0.0
- **SWAT Unleashed** 0.9.9.1 (`RonCommandNative` + `RonAIHooks`)

## Installation
1. Copy the entire `OpenDoorHold` folder into your game's UE4SS `Mods` directory:
   ```text
   <Ready or Not>\ReadyOrNot\Binaries\Win64\ue4ss\Mods\OpenDoorHold\
   ```
2. Verify the folder contains:
   - `enabled.txt`
   - `Scripts\main.lua`
   - `Scripts\SWATUnleashed.lua` (required by SWAT Unleashed SDK v1)
3. Start (or restart) the game. No edits to `mods.txt` are required.

## Console Commands
- `odh.toggle` — Enable or disable `OpenDoorHold` at runtime.
- `odh.probe` — Dumps nearby door states, `SWATController` active activities, and `SWATManager`/`SwatCommandWidget` reflection info to `UE4SS.log`.

## Known Limitations
- Detects Unreal `Door`, `DoorwayWithoutDoor`, and `BaseDoor` actors. Plain structural wall archways/openings that have no Door actor in the map cannot be detected automatically.
