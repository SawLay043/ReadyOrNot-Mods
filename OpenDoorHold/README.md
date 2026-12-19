# OpenDoorHold

A UE4SS Lua mod for **Ready or Not 1.6** + **SWAT Unleashed 0.9.9.1** that automatically halts clearing SWAT AI before they cross secondary open doorways and get shot in the fatal funnel.

## What It Does
- **3-Mode Runtime Toggle (`F9` + UMG HUD Toast)**:
  - **`COVER`** (default): Gold 1-door Split-Sector Security (closer sub-element covers the open door, other sub-element enters native `HOLD`), Gold 2+-door split cover, and single sub-element team cover.
  - **`HOLD`**: Issues native **`HOLD`** (`GiveHoldCommand` with SWAT Unleashed move-to-centroid fallback) directly to the clearing element (`Gold`, `Red`, or `Blue`) whenever they approach an open doorway, so they halt cleanly and automatically rotate/scan open angles.
  - **`OFF`**: Disabled (native AI behavior).
- **Fatal-funnel protection with velocity lookahead**: Polls at 100 ms while clearing and projects moving officers ahead (`0.45 s`, capped at `130 cm`) so they start braking *before* stepping into an open doorway.
- **Direct approach & hallway side-door crossing**: Detects both direct approach toward an open doorway and walking past open side doors in hallways (even at 70°–90° angles), without triggering on doors behind the team.
- **Entry-door exclusion & latched entry state**: Tracks and excludes the entry doorway (plus nearby double/adjacent frames within `240 cm`) and arms once at least `min(2, #officers)` have entered (`>= 150 cm` past entry). Entry state is latched per clear session so U-turning around partition walls never un-arms the element.
- **Respects player overrides**: Fires at most once per clear session and latches triggered doors for `25 s` so follow-up Move / Clear / Fall In orders are never fought.

## Requirements
- **Ready or Not** 1.6 (Unreal Engine 5.3)
- **UE4SS** 4.0.0
- **SWAT Unleashed** 0.9.9.1 (`RonCommandNative` + `RonAIHooks`)

## Controls & Console Commands
- **`F9`** — Cycle mode (`OFF` → `COVER` → `HOLD` → `OFF`) with an on-screen top-right HUD toast (`OPEN DOOR HOLD: OFF / COVER / HOLD`, auto-hides after 2.5 s).
- **`odh.toggle`** — Toggle between `OFF` and the last active mode (`COVER` or `HOLD`).
- **`odh.mode [off|cover|hold]`** — Set the mode directly (or print the current mode when called with no argument).
- **`odh.probe`** — Dumps nearby door states, `SWATController` active activities, and `SWATManager`/`SwatCommandWidget` reflection info to `UE4SS.log`.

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

## Known Limitations
- Detects Unreal `Door`, `DoorwayWithoutDoor`, and `BaseDoor` actors. Plain structural wall archways/openings that have no Door actor in the map cannot be detected automatically.
