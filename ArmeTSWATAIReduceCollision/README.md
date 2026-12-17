# ArmeTSWATAIReduceCollision (Patched)

Patched Ready or Not 1.6 `.pak` mod (`pakchunk9999-Mods_ArmeTSWATAIReduceCollision_P.pak`).

## Changes
- Patched `CyberneticsSwat_V2.uexp` (`CollisionCylinder`, `Export[2]`) to add `FResponseChannel { Channel = Pawn, Response = ECR_Ignore (0) }` to `ResponseArray` (in addition to `CapsuleRadius = 12.0`, `CapsuleHalfHeight = 90.0`).
- Eliminates SWAT AI <-> SWAT AI capsule blocking collision.
- For Player <-> SWAT AI zero collision (without disabling Player <-> Suspect/Civilian collision), pair with the `ZeroSwatPlayerCollision` UE4SS Lua mod.

## Install
Copy `pakchunk9999-Mods_ArmeTSWATAIReduceCollision_P.pak` to:
`<Ready or Not>\ReadyOrNot\Content\Paks\`
