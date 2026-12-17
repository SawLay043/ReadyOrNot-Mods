# TightDoorCover

A UE4SS Lua mod for **Ready or Not 1.6** + **SWAT Unleashed 0.9.9.1** that adds a tight-space doorway pie/cover hotkey — working on **any** door or open doorway even when SWAT is stacked on both sides or when native `SCAN...` is greyed out due to tight corridor space.

## What It Does
- Aims your currently selected SWAT element (`Red`, `Blue`, or `Gold`) **through** the doorway you are looking at by projecting a cover point `260 cm` beyond the doorway along your look direction.
- Resolves the target doorway via Ready or Not's native contextual door hit (`bLookingAtDoor` + `SwatCommandWidget.ContextualData1`) with a same-floor look-alignment fallback (`<= 600 cm`, `dot >= 0.70`) so it works on **already-open** doorways even when your crosshair looks straight through the opening.
- Uses SWAT Unleashed SDK v1's safe `SWU.issue("cover", ...)` dispatch (reads the active team from `SwatCommandWidget`, defaulting to `gold`).

## Requirements
- **Ready or Not** 1.6 (Unreal Engine 5.3)
- **UE4SS** 4.0.0
- **SWAT Unleashed** 0.9.9.1 (`RonCommandNative` + `RonAIHooks`)

## Controls
- **`F7`** — Issue **Temporary Cover** (`mode = "temporary"`) through the doorway you are looking at.
- **`Shift + F7`** — Issue **Persistent Cover** (`mode = "persistent"`) through the doorway you are looking at.
- **Console command**: `tdc.cover [temporary|persistent]` (defaults to `temporary`).
- **Changing the hotkey**: Edit `Key.F7` near the bottom of `Scripts\main.lua` (`RegisterKeyBind(Key.F7, ...)`).

## Installation
1. Copy the entire `TightDoorCover` folder into your game's UE4SS `Mods` directory:
   ```text
   <Ready or Not>\ReadyOrNot\Binaries\Win64\ue4ss\Mods\TightDoorCover\
   ```
2. Verify the folder contains:
   - `enabled.txt`
   - `Scripts\main.lua`
   - `Scripts\SWATUnleashed.lua` (required by SWAT Unleashed SDK v1)
3. Start (or restart) the game. No edits to `mods.txt` are required.
