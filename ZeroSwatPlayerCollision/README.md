# ZeroSwatPlayerCollision

A lightweight UE4SS Lua mod for **Ready or Not 1.6** that eliminates hard body/capsule and ballistic-shield collision between the **Player and SWAT AI** (as well as **SWAT AI ↔ SWAT AI**) so you never get body-blocked in doorways or tight corridors.

## What It Does
- Calls Unreal Engine 5's `CapsuleComponent:IgnoreActorWhenMoving(OtherPawn, true)` bidirectionally between:
  - Every `PlayerCharacter` ↔ every `SWATController` pawn
  - Every `SWATController` pawn ↔ every other `SWATController` pawn (configurable)
- Also ignores colliding child equipment attached to pawns (such as **ballistic shields** or any child actor blocking `ECC_Pawn`) while skipping non-colliding cosmetic attachments.
- **Zero collateral damage**: Unlike channel-level `.pak` edits, actor-pair movement ignores leave collision with suspects, civilians, walls, doors, grenades, bullets, and SWAT Unleashed contextual look-traces 100% intact.
- Uses an epoch-gated periodic game-thread scan (`RegisterLoadMapPostHook` + `ExecuteWithDelay` → `ExecuteInGameThread`) that cleanly survives map travel, retries, and late spawns.

## Requirements
- **Ready or Not** 1.6 (Unreal Engine 5.3)
- **UE4SS** 4.0.0
- Standalone — does **not** require SWAT Unleashed or any `.pak` mods (fully compatible with SWAT Unleashed 0.9.9.1).

## Installation
1. Copy the entire `ZeroSwatPlayerCollision` folder into your game's UE4SS `Mods` directory:
   ```text
   <Ready or Not>\ReadyOrNot\Binaries\Win64\ue4ss\Mods\ZeroSwatPlayerCollision\
   ```
2. Verify the folder contains:
   - `enabled.txt`
   - `Scripts\main.lua`
3. Start (or restart) the game. No edits to `mods.txt` are required.

## Configuration
Edit the top of `Scripts\main.lua`:
- `IGNORE_SWAT_TO_SWAT = true` — Set to `false` if you only want Player ↔ SWAT AI collision disabled while keeping SWAT AI ↔ SWAT AI collision enabled.
- `DIAGNOSTIC_LOG = true` — Logs a one-time per-map capsule/channel summary to `UE4SS.log`.

## Console Command
- `zspc.apply` — Clears cached pairs, immediately re-applies all movement ignores, and re-logs the diagnostic summary to `UE4SS.log`.
