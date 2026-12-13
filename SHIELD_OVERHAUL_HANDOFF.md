# Zero-K GL4 Ultimate Hybrid Shields — Windows Testing & Tuning Handoff

> **Note:** Delete this temporary handoff file (`SHIELD_OVERHAUL_HANDOFF.md`) before opening the upstream PR against `ZeroK-RTS/Zero-K#6163`.

## Branch & Files

Branch: `feat/gl4-ultimate-shields` on `https://github.com/FabianSinn/Zero-K`

| File | Role |
|---|---|
| `LuaUI/Widgets/gfx_shields_gl4.lua` | Main GL4 shield widget (`Shields GL4 (Ultimate Hybrid)`). Builds a VBO/VAO unit sphere (zero `gl.CallList`, zero geometry shaders), tracks active shields & impacts, computes `overlapScale` dimming for stacked shields, exposes `Settings/Graphics/Shields (GL4)` toggles, and hooks into `WG.lightsgl4` + `WG.distortionsgl4`. |
| `LuaUI/Shaders/shield_ultimate_gl4.vert.glsl` | GL4 `#version 420 core` vertex shader using Recoil engine uniform buffers (`cameraView`, `cameraProj`, `cameraViewInv`). |
| `LuaUI/Shaders/shield_ultimate_gl4.frag.glsl` | GL4 `#version 420 core` fragment shader: front-face-only body, bottom-faded triplanar object-space hexes (zero pole distortion), depth-buffer ground/unit contact seam, crackling Fresnel rim + upward scanlines, 3D tangent-space RGB chromatic-aberration hex impact bursts, hex-dissolve boot/shatter wipe, critical (<22%) sparse arcs & dropouts, and 3 charge color palettes. |
| `LuaRules/Gadgets/lups_shield.lua` | Minimal unsynced bridge: forwards `AddShieldHitData` to LuaUI (`ShieldImpactGL4`) regardless of LUPS quality level, and suppresses legacy LUPS shield particles when `ShieldGL4SuppressLups()` is active (seamless fallback to legacy LUPS if the GL4 widget is disabled). |

## Windows Local Setup & Live Testing

1. **Pull the branch** into your Zero-K data `games/` folder as a `.sdd` directory (or junction/symlink it):
   ```powershell
   git clone -b feat/gl4-ultimate-shields https://github.com/FabianSinn/Zero-K.git "C:\path\to\Zero-K\games\zk.sdd"
   ```
   *(If you already have a `zk.sdd` clone, just add the remote `https://github.com/FabianSinn/Zero-K.git`, fetch, and checkout `feat/gl4-ultimate-shields`.)*
2. **Launch a local skirmish** in Zero-K selecting the `zk.sdd` dev mod (any hilly map with varied terrain like Red Comet or TitanDuel is great for testing ground contact seams).
3. **Open the in-game console** (`Enter`) and spawn a shield test range:
   ```
   /cheat
   /give 1 staticshield
   /give 6 shieldshield
   /give 4 shieldfelon
   /give 4 cloakarty 1
   /give 6 shieldraid 1
   ```
4. **Check `infolog.txt`** (in your Zero-K data directory) for any `[Shields GL4]` messages or GLSL compiler errors/warnings.
5. **Fast hot-reload loop:** After editing `shield_ultimate_gl4.vert.glsl`, `shield_ultimate_gl4.frag.glsl`, or `gfx_shields_gl4.lua`, simply type `/luaui reload` in-game — no need to restart Zero-K.

## Live Visual Verification & Tuning Checklist

Verify and tune the following in-game (taking before/after screenshots with the widget toggled on/off in `F11` -> `Shields GL4 (Ultimate Hybrid)`):

- [ ] **Shader compile & depth seam alignment:** Confirm `mapDepthTex` (`$map_gbuffer_zvaltex`) and `modelDepthTex` (`$model_gbuffer_zvaltex`) produce a crisp glowing seam where shields intersect hills, flat ground, and units/buildings. If the seam is missing or offset, verify `DEPTH_CLIP01` and `GetViewSpaceDepth` in `shield_ultimate_gl4.frag.glsl` against `LuaUI/Shaders/deferred_lights_gl4.frag.glsl`.
- [ ] **Unit readability under shields:** Confirm units standing inside a shield (`shieldshield`, `staticshield`) remain completely clear and legible (tune `bottomFade` range `smoothstep(-0.14, 0.52, objN.y)` if needed).
- [ ] **Stacked shields (Issue #6163 requirement):** Stack 5+ `shieldshield` / `staticshield` units. Confirm interior surfaces remain visible ("visuals must not lie") while `overlapScale` prevents neon opacity blowout.
- [ ] **Impact bursts, deferred lights & refraction:** Let enemy `cloakarty` / `shieldraid` shoot the shields. Verify:
  - 3D chromatic hex bursts appear at the exact hit point (including top and back of the sphere, zero pole pinching).
  - `WG.lightsgl4.AddPointLight` flashes colored light onto nearby terrain and units.
  - `WG.distortionsgl4.AddDistortion` adds a subtle radial refraction pulse without washing out the screen.
- [ ] **Boot-up / collapse hex-dissolve:** Toggle a shield off/on or drain it to 0% and watch it reboot hex-cell by hex-cell.
- [ ] **Critical (<22%) instability & recharge pulse:** Drain a shield below 22% to inspect sparse arcs/dropouts, and watch linked shields recharge with the faster scanline pulse.
- [ ] **Camera inside shield:** Zoom the camera inside a large `staticshield` dome and confirm `v_cameraInside` renders cleanly without clipping artifacts.
- [ ] **Performance:** Spawn 40+ `shieldshield` units and check FPS (`Alt+B` / `/debug`). If draw calls become noticeable, consider instancing the sphere VBO using `modules/graphics/instancevbotable.lua`.
- [ ] **Clean fallback:** Disable `Shields GL4 (Ultimate Hybrid)` in `F11` and confirm legacy LUPS shields automatically reappear within ~1 second.
