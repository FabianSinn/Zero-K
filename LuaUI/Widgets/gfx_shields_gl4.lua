--------------------------------------------------------------------------------
-- Zero-K GL4 Ultimate Hybrid Shields Widget (Issue #6163)
-- Renders modern GL4 shields with depth-buffer ground seams, bottom-faded
-- triplanar hexes, BAR-inspired crackling Fresnel rims, RGB chromatic hex
-- impact bursts, hex-dissolve boot/shatter wipes, critical-charge arcs,
-- dynamic deferred impact lights, and screen-space impact refraction.
--------------------------------------------------------------------------------

function widget:GetInfo()
	return {
		name    = "Shields GL4 (Ultimate Hybrid)",
		desc    = "Modern GL4 shield renderer with ground seams, 3D chromatic hex impacts, hex-dissolve, and deferred light/refraction hooks (Issue #6163)",
		author  = "FabianSinn",
		date    = "2026-12-12",
		license = "GNU GPL, v2 or later",
		layer   = -20,
		enabled = true,
		depends = {'gl4'},
	}
end

--------------------------------------------------------------------------------
-- Localized Spring / GL APIs
--------------------------------------------------------------------------------
local spGetAllUnits          = Spring.GetAllUnits
local spGetUnitDefID         = Spring.GetUnitDefID
local spGetUnitPosition      = Spring.GetUnitPosition
local spGetUnitShieldState   = Spring.GetUnitShieldState
local spGetUnitRulesParam    = Spring.GetUnitRulesParam
local spGetUnitIsDead        = Spring.GetUnitIsDead
local spValidUnitID          = Spring.ValidUnitID
local spIsSphereInView       = Spring.IsSphereInView
local spGetGameFrame         = Spring.GetGameFrame
local spGetFrameTimeOffset   = Spring.GetFrameTimeOffset
local spGetCameraPosition    = Spring.GetCameraPosition
local spEcho                 = Spring.Echo

local glUseShader            = gl.UseShader
local glUniform              = gl.Uniform
local glUniformInt           = gl.UniformInt
local glTexture              = gl.Texture
local glDepthTest            = gl.DepthTest
local glDepthMask            = gl.DepthMask
local glBlending             = gl.Blending
local glCulling              = gl.Culling
local glGetVBO               = gl.GetVBO
local glGetVAO               = gl.GetVAO

local mathMax   = math.max
local mathMin   = math.min
local mathSqrt  = math.sqrt
local mathSin   = math.sin
local mathCos   = math.cos
local PI        = math.pi

--------------------------------------------------------------------------------
-- In-Game Settings Menu (Settings -> Graphics -> Shields GL4)
--------------------------------------------------------------------------------
local cfgPalette          = 0     -- 0=Amber Sci-Fi, 1=Vivid Violet Classic, 2=Legacy RGB
local cfgGroundSeam       = true
local cfgHexDissolve      = true
local cfgCriticalArcs     = true
local cfgDeferredLights   = true
local cfgImpactRefraction = true

local paletteMap = { amber = 0, violet = 1, legacy = 2 }

options_path = 'Settings/Graphics/Shields (GL4)'
options_order = {
	'palette',
	'groundSeam',
	'hexDissolve',
	'criticalArcs',
	'deferredLights',
	'impactRefraction',
}

options = {
	palette = {
		name = 'Charge Color Palette',
		type = 'radioButton',
		value = 'amber',
		items = {
			{ key = 'amber',  name = 'High-Contrast Sci-Fi (Cyan -> Amber -> Red)', desc = 'High-chroma cyan at full charge, vivid solar amber at 50%, crimson when critical.' },
			{ key = 'violet', name = 'Vivid Classic (Cyan -> Neon Violet -> Red)',  desc = 'Classic blue-to-red mental model with vibrant neon violet at 50%.' },
			{ key = 'legacy', name = 'Legacy Linear RGB',                           desc = 'Original 2018 linear RGB interpolation.' },
		},
		OnChange = function(self)
			cfgPalette = paletteMap[self.value] or 0
		end,
	},
	groundSeam = {
		name = 'Ground & Unit Contact Seam',
		desc = 'Highlights where shields intersect terrain slopes and structures via depth buffer.',
		type = 'bool',
		value = true,
		OnChange = function(self) cfgGroundSeam = self.value end,
	},
	hexDissolve = {
		name = 'Hex-Dissolve Boot / Shatter Wipe',
		desc = 'Animates shields booting up and collapsing hex-cell by hex-cell.',
		type = 'bool',
		value = true,
		OnChange = function(self) cfgHexDissolve = self.value end,
	},
	criticalArcs = {
		name = 'Critical Charge Arcs & Recharge Pulse',
		desc = 'Shows electrical arcs/dropouts below 22% charge and faster scanlines while recharging.',
		type = 'bool',
		value = true,
		OnChange = function(self) cfgCriticalArcs = self.value end,
	},
	deferredLights = {
		name = 'Deferred Impact Flash Lights',
		desc = 'Spawns dynamic colored point lights on terrain/units when projectiles hit a shield.',
		type = 'bool',
		value = true,
		OnChange = function(self) cfgDeferredLights = self.value end,
	},
	impactRefraction = {
		name = 'Impact Screen Refraction',
		desc = 'Triggers subtle radial background distortion on heavy shield impacts.',
		type = 'bool',
		value = true,
		OnChange = function(self) cfgImpactRefraction = self.value end,
	},
}

--------------------------------------------------------------------------------
-- Shield UnitDef Cache
--------------------------------------------------------------------------------
local shieldUnitDefInfo = {}
for unitDefID = 1, #UnitDefs do
	local ud = UnitDefs[unitDefID]
	local cp = ud and ud.customParams
	if cp and cp.shield_radius then
		local radius = tonumber(cp.shield_radius)
		if radius and radius > 0 then
			local isChicken = (string.find(ud.name, "chicken_") ~= nil) or (cp.shield_fxs_type == "chicken")
			shieldUnitDefInfo[unitDefID] = {
				radius     = radius,
				capacity   = tonumber(cp.shield_power) or 1000,
				emitHeight = tonumber(cp.shield_emit_height) or 0,
				emitOffset = tonumber(cp.shield_emit_offset) or 0,
				isChicken  = isChicken,
				highPower  = (tonumber(cp.shield_power) or 0) > 10000,
			}
		end
	end
end

--------------------------------------------------------------------------------
-- Runtime State
--------------------------------------------------------------------------------
local MAX_IMPACTS = 6
local IMPACT_DURATION_SEC = 1.2

local shields = {} -- [unitID] = { def, bootProgress, lastCharge, impacts = { {dx,dy,dz,spawnFrame,power}, ... } }
local shieldShader
local sphereVAO
local sphereVertexVBO
local sphereIndexVBO
local sphereIndexCount = 0

local locPosRadius, locState, locFeatures, locImpactCount
local locImpacts = {}
local locImpactPower = {}

--------------------------------------------------------------------------------
-- Procedural Unit Sphere Mesh (VBO/VAO — Zero gl.CallList!)
--------------------------------------------------------------------------------
local function BuildUnitSphereVAO(latSegs, lonSegs)
	local verts = {}
	local indices = {}

	for y = 0, latSegs do
		local v = y / latSegs
		local phi = v * PI
		local sinPhi = mathSin(phi)
		local cosPhi = mathCos(phi)
		for x = 0, lonSegs do
			local u = x / lonSegs
			local theta = u * PI * 2.0
			verts[#verts + 1] = sinPhi * mathCos(theta)
			verts[#verts + 1] = cosPhi
			verts[#verts + 1] = sinPhi * mathSin(theta)
		end
	end

	local stride = lonSegs + 1
	for y = 0, latSegs - 1 do
		for x = 0, lonSegs - 1 do
			local i0 = y * stride + x
			local i1 = i0 + 1
			local i2 = i0 + stride
			local i3 = i2 + 1
			indices[#indices + 1] = i0
			indices[#indices + 1] = i2
			indices[#indices + 1] = i1
			indices[#indices + 1] = i1
			indices[#indices + 1] = i2
			indices[#indices + 1] = i3
		end
	end

	local vbo = glGetVBO(GL.ARRAY_BUFFER, false)
	if not vbo then return nil end
	vbo:Define(#verts / 3, {
		{ id = 0, name = "vertexPos", size = 3 },
	})
	vbo:Upload(verts)

	local ibo = glGetVBO(GL.ELEMENT_ARRAY_BUFFER, false)
	if not ibo then
		vbo:Delete()
		return nil
	end
	ibo:Define(#indices)
	ibo:Upload(indices)

	local vao = glGetVAO()
	if not vao then
		vbo:Delete()
		ibo:Delete()
		return nil
	end
	vao:AttachVertexBuffer(vbo)
	vao:AttachIndexBuffer(ibo)

	return vao, vbo, ibo, #indices
end

--------------------------------------------------------------------------------
-- Helper: Charge Color on CPU (for Deferred Impact Flash Lights)
--------------------------------------------------------------------------------
local function GetChargeRGB(charge, isChicken)
	if isChicken then
		return 0.25, 0.90, 0.25
	end
	if cfgPalette == 1 then -- Violet Classic
		if charge > 0.5 then
			local t = (charge - 0.5) * 2.0
			return 0.68 + (0.05 - 0.68) * t, 0.14 + (0.72 - 0.14) * t, 1.0
		else
			local t = charge * 2.0
			return 1.0 + (0.68 - 1.0) * t, 0.08 + (0.14 - 0.08) * t, 0.18 + (1.0 - 0.18) * t
		end
	elseif cfgPalette == 2 then -- Legacy RGB
		return 0.95 - 0.83 * charge, 0.14, 0.12 + 0.86 * charge
	else -- High-Contrast Sci-Fi Amber
		if charge > 0.5 then
			local t = (charge - 0.5) * 2.0
			return 1.0 + (0.05 - 1.0) * t, 0.54 + (0.76 - 0.54) * t, 0.05 + (1.0 - 0.05) * t
		else
			local t = charge * 2.0
			return 1.0, 0.08 + (0.54 - 0.08) * t, 0.10 + (0.05 - 0.10) * t
		end
	end
end

--------------------------------------------------------------------------------
-- Shield Impact Callback (invoked by LuaRules/Gadgets/lups_shield.lua)
--------------------------------------------------------------------------------
local function OnShieldImpactGL4(unitID, hitX, hitY, hitZ, damage, capacity)
	local s = shields[unitID]
	if not s then return end
	local ux, uy, uz = spGetUnitPosition(unitID)
	if not ux then return end

	local cx = ux
	local cy = uy + s.def.emitHeight
	local cz = uz + s.def.emitOffset
	local dx, dy, dz = hitX - cx, hitY - cy, hitZ - cz
	local len = mathSqrt(dx * dx + dy * dy + dz * dz)
	if len < 1e-4 then
		dx, dy, dz = 0, 1, 0
	else
		dx, dy, dz = dx / len, dy / len, dz / len
	end

	local ratio = mathMax(0.05, mathMin(1.5, (damage or 50) / mathMax(1, capacity or s.def.capacity) * 4.5))
	local power = mathMax(0.55, mathMin(1.45, 0.65 + ratio * 0.75))
	local frame = spGetGameFrame()

	local impList = s.impacts
	if #impList >= MAX_IMPACTS then
		table.remove(impList, 1)
	end
	impList[#impList + 1] = {
		dx = dx, dy = dy, dz = dz,
		spawnFrame = frame,
		power = power,
	}

	-- Compute exact 3D hit point on shield shell for deferred light + refraction
	local wx = cx + dx * s.def.radius
	local wy = cy + dy * s.def.radius
	local wz = cz + dz * s.def.radius

	local _, curCharge = spGetUnitShieldState(unitID)
	local maxCap = s.def.capacity * (spGetUnitRulesParam(unitID, "totalShieldMaxMult") or 1)
	local frac = mathMax(0, mathMin(1, (curCharge or 0) / mathMax(1, maxCap)))
	local lr, lg, lb = GetChargeRGB(frac, s.def.isChicken)

	-- Upgrade 4: Dynamic Deferred Impact Flash Light
	if cfgDeferredLights and WG.lightsgl4 and WG.lightsgl4.AddPointLight then
		local lightRad = mathMax(120, mathMin(380, s.def.radius * 0.95))
		pcall(
			WG.lightsgl4.AddPointLight,
			nil, nil, nil, nil,
			wx, wy, wz, lightRad,
			lr, lg, lb, 0.85 * power,
			0, 0, 0, 0,
			0.55, 0.85, 0.15, 0,
			frame, 14, 2, 0
		)
	end

	-- Upgrade 5: Brief Impact Screen Refraction Pulse (via Distortion GL4)
	if cfgImpactRefraction and WG.distortionsgl4 and WG.distortionsgl4.AddDistortion and WG.distortionsgl4.GetDistortionVBO then
		local vbo = WG.distortionsgl4.GetDistortionVBO("point")
		if vbo then
			local distRad = mathMax(45, mathMin(140, s.def.radius * 0.36 * power))
			local params = {
				wx, wy, wz, distRad,
				0, 0, 0, 0,
				0.35 * power, 0.35 * power, 0, 1,
				0, 0, 0, 0,
				frame, 12, 2, 0,
			}
			pcall(WG.distortionsgl4.AddDistortion, nil, nil, nil, vbo, params, false)
		end
	end
end

-- Signals to LuaRules/Gadgets/lups_shield.lua that GL4 shields are active
local function ShieldGL4SuppressLups()
	return true
end

--------------------------------------------------------------------------------
-- Unit Tracking
--------------------------------------------------------------------------------
local function TrackUnit(unitID, unitDefID)
	local info = shieldUnitDefInfo[unitDefID]
	if not info then return end
	local enabled, charge = spGetUnitShieldState(unitID)
	shields[unitID] = {
		def = info,
		bootProgress = (enabled and (charge or 0) > 1) and 1.0 or 0.0,
		lastCharge = charge or 0,
		impacts = {},
	}
end

function widget:UnitCreated(unitID, unitDefID)
	TrackUnit(unitID, unitDefID)
end

function widget:UnitEnteredLos(unitID)
	if not shields[unitID] then
		local udid = spGetUnitDefID(unitID)
		if udid then TrackUnit(unitID, udid) end
	end
end

function widget:UnitDestroyed(unitID)
	shields[unitID] = nil
end

function widget:UnitLeftLos(unitID)
	shields[unitID] = nil
end

--------------------------------------------------------------------------------
-- Initialization & Cleanup
--------------------------------------------------------------------------------
function widget:Initialize()
	if not gl.LuaShader then
		spEcho("[Shields GL4] gl.LuaShader unavailable, disabling widget (falling back to LUPS shields).")
		widgetHandler:RemoveWidget(self)
		return
	end

	local vsCode = VFS.LoadFile("LuaUI/Shaders/shield_ultimate_gl4.vert.glsl")
	local fsCode = VFS.LoadFile("LuaUI/Shaders/shield_ultimate_gl4.frag.glsl")
	if not vsCode or not fsCode then
		spEcho("[Shields GL4] Failed to load shader files from LuaUI/Shaders/.")
		widgetHandler:RemoveWidget(self)
		return
	end

	local depthClip01 = (Engine and Engine.FeatureSupport and Engine.FeatureSupport.depthClip01) and 1 or 0
	local shaderConfig = {
		DEPTH_CLIP01 = depthClip01,
	}
	local engineUniformBufferDefs = gl.LuaShader.GetEngineUniformBufferDefs()
	local shaderDefines = gl.LuaShader.CreateShaderDefinesString(shaderConfig)

	vsCode = vsCode
		:gsub("//__ENGINEUNIFORMBUFFERDEFS__", engineUniformBufferDefs)
		:gsub("//__DEFINES__", shaderDefines)
	fsCode = fsCode
		:gsub("//__ENGINEUNIFORMBUFFERDEFS__", engineUniformBufferDefs)
		:gsub("//__DEFINES__", shaderDefines)

	shieldShader = gl.LuaShader({
		vertex = vsCode,
		fragment = fsCode,
		uniformInt = {
			mapDepthTex   = 0,
			modelDepthTex = 1,
		},
	}, "ShieldsGL4Ultimate")

	if not shieldShader or not shieldShader:Initialize() then
		spEcho("[Shields GL4] Shader compile/link failed, falling back to LUPS shields.")
		widgetHandler:RemoveWidget(self)
		return
	end

	sphereVAO, sphereVertexVBO, sphereIndexVBO, sphereIndexCount = BuildUnitSphereVAO(24, 36)
	if not sphereVAO then
		spEcho("[Shields GL4] Failed to allocate sphere VBO/VAO.")
		widgetHandler:RemoveWidget(self)
		return
	end

	locPosRadius   = shieldShader:GetUniformLocation("uShieldPosRadius")
	locState       = shieldShader:GetUniformLocation("uShieldState")
	locFeatures    = shieldShader:GetUniformLocation("uFeatureFlags")
	locImpactCount = shieldShader:GetUniformLocation("uImpactCount")
	for i = 0, MAX_IMPACTS - 1 do
		locImpacts[i + 1]     = shieldShader:GetUniformLocation("uImpacts[" .. i .. "]")
		locImpactPower[i + 1] = shieldShader:GetUniformLocation("uImpactPower[" .. i .. "]")
	end

	widgetHandler:RegisterGlobal("ShieldImpactGL4", OnShieldImpactGL4)
	widgetHandler:RegisterGlobal("ShieldGL4SuppressLups", ShieldGL4SuppressLups)

	local allUnits = spGetAllUnits()
	for i = 1, #allUnits do
		local uid = allUnits[i]
		local udid = spGetUnitDefID(uid)
		if udid then TrackUnit(uid, udid) end
	end
end

function widget:Shutdown()
	widgetHandler:DeregisterGlobal("ShieldImpactGL4")
	widgetHandler:DeregisterGlobal("ShieldGL4SuppressLups")
	if shieldShader then
		shieldShader:Finalize()
		shieldShader = nil
	end
	if sphereVAO then sphereVAO:Delete(); sphereVAO = nil end
	if sphereVertexVBO then sphereVertexVBO:Delete(); sphereVertexVBO = nil end
	if sphereIndexVBO then sphereIndexVBO:Delete(); sphereIndexVBO = nil end
end

--------------------------------------------------------------------------------
-- Render Pass (DrawWorld)
--------------------------------------------------------------------------------
local visibleList = {}

function widget:DrawWorld()
	if not shieldShader or not sphereVAO then return end

	local frame = spGetGameFrame()
	local fTime = frame + spGetFrameTimeOffset()
	local camX, camY, camZ = spGetCameraPosition()

	-- 1) Collect visible shields & update bootProgress + impact expiry
	local count = 0
	for unitID, s in pairs(shields) do
		if (not spValidUnitID(unitID)) or spGetUnitIsDead(unitID) then
			shields[unitID] = nil
		else
			local ux, uy, uz = spGetUnitPosition(unitID)
			if ux then
				local cx = ux
				local cy = uy + s.def.emitHeight
				local cz = uz + s.def.emitOffset
				local rad = s.def.radius

				local enabled, charge = spGetUnitShieldState(unitID)
				charge = charge or 0
				local maxCap = s.def.capacity * (spGetUnitRulesParam(unitID, "totalShieldMaxMult") or 1)
				local frac = mathMax(0, mathMin(1, charge / mathMax(1, maxCap)))
				local isActive = enabled and (charge > 1)

				-- Smooth Hex-Dissolve boot-up / collapse wipe
				local targetBoot = isActive and 1.0 or 0.0
				local speed = isActive and 0.055 or 0.09
				if s.bootProgress < targetBoot then
					s.bootProgress = mathMin(1.0, s.bootProgress + speed)
				elseif s.bootProgress > targetBoot then
					s.bootProgress = mathMax(0.0, s.bootProgress - speed)
				end

				local recharging = (charge > s.lastCharge + 0.05) and (frac < 0.99)
				s.lastCharge = charge

				if s.bootProgress > 0.005 and spIsSphereInView(cx, cy, cz, rad) then
					-- Prune expired impacts
					local impList = s.impacts
					for i = #impList, 1, -1 do
						if (fTime - impList[i].spawnFrame) / 30.0 > IMPACT_DURATION_SEC then
							table.remove(impList, i)
						end
					end

					local ddx, ddy, ddz = cx - camX, cy - camY, cz - camZ
					local camDistSq = ddx * ddx + ddy * ddy + ddz * ddz

					count = count + 1
					visibleList[count] = {
						s = s, cx = cx, cy = cy, cz = cz, rad = rad,
						frac = frac, recharging = recharging,
						camDistSq = camDistSq, overlapScale = 1.0,
					}
				end
			end
		end
	end

	if count == 0 then return end
	for i = count + 1, #visibleList do visibleList[i] = nil end

	-- 2) Sort back-to-front + compute overlapScale dimming for stacked shields!
	table.sort(visibleList, function(a, b) return a.camDistSq > b.camDistSq end)
	for i = 1, count do
		local a = visibleList[i]
		local overlaps = 0
		for j = 1, count do
			if i ~= j then
				local b = visibleList[j]
				local dx, dy, dz = a.cx - b.cx, a.cy - b.cy, a.cz - b.cz
				local rSum = a.rad + b.rad
				if (dx * dx + dy * dy + dz * dz) < (rSum * rSum * 0.85) then
					overlaps = overlaps + 1
				end
			end
		end
		if overlaps > 0 then
			-- Smoothly dim alpha/glow when stacked while preserving crisp individual borders
			a.overlapScale = mathMax(0.45, 1.0 / (1.0 + overlaps * 0.16))
		end
	end

	-- 3) Bind depth textures & draw all visible shields (back-face then front-face)
	glDepthTest(GL.LEQUAL)
	glDepthMask(false)
	glBlending(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA)

	glTexture(0, "$map_gbuffer_zvaltex")
	glTexture(1, "$model_gbuffer_zvaltex")

	shieldShader:Activate()
	glUniform(locFeatures,
		cfgPalette,
		cfgGroundSeam and 1.0 or 0.0,
		cfgHexDissolve and 1.0 or 0.0,
		cfgCriticalArcs and 1.0 or 0.0
	)

	for i = 1, count do
		local item = visibleList[i]
		local s = item.s
		local flags = (item.recharging and 1 or 0) + (s.def.isChicken and 2 or 0) + (s.def.highPower and 4 or 0)

		glUniform(locPosRadius, item.cx, item.cy, item.cz, item.rad)
		glUniform(locState, item.frac, s.bootProgress, item.overlapScale, flags)

		local impList = s.impacts
		local nImp = mathMin(#impList, MAX_IMPACTS)
		glUniformInt(locImpactCount, nImp)
		for k = 1, nImp do
			local imp = impList[k]
			local ageSec = (fTime - imp.spawnFrame) / 30.0
			glUniform(locImpacts[k], imp.dx, imp.dy, imp.dz, ageSec)
			glUniform(locImpactPower[k], imp.power)
		end

		-- Pass 1: Back faces (ground contact seam + faint honest interior boundary)
		glCulling(GL.FRONT)
		sphereVAO:DrawElements(GL.TRIANGLES, sphereIndexCount)

		-- Pass 2: Front faces (BAR crackle rim + bottom-fade hex + chromatic hex impacts)
		glCulling(GL.BACK)
		sphereVAO:DrawElements(GL.TRIANGLES, sphereIndexCount)
	end

	shieldShader:Deactivate()
	glCulling(false)
	glTexture(0, false)
	glTexture(1, false)
	glDepthMask(true)
end
