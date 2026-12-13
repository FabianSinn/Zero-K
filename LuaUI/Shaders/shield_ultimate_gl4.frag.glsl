#version 420 core
#extension GL_ARB_uniform_buffer_object : require
#extension GL_ARB_shading_language_420pack : require

// Zero-K GL4 Ultimate Hybrid Shield Fragment Shader (Issue #6163)
// Licensed under GNU GPL v2 or later.
// Incorporates GPL-compatible concepts from BAR's ShieldSphereColorGL4 (front-only body,
// depth contact outline, tangent-space RGB chromatic hex impacts, overlap dimming).

//__ENGINEUNIFORMBUFFERDEFS__
//__DEFINES__

#ifndef DEPTH_CLIP01
#define DEPTH_CLIP01 0
#endif

#define MAX_IMPACTS 6

uniform sampler2D mapDepthTex;
uniform sampler2D modelDepthTex;

uniform vec4 uShieldPosRadius;        // xyz = world center, w = radius
uniform vec4 uShieldState;            // x = charge (0..1), y = bootProgress (0..1), z = overlapScale, w = flags (1=recharging, 2=chicken, 4=highPower)
uniform vec4 uFeatureFlags;           // x = palette (0=Amber, 1=Violet, 2=Legacy), y = groundSeam (0/1), z = hexDissolve (0/1), w = lowChargeArcs (0/1)
uniform vec4 uImpacts[MAX_IMPACTS];   // xyz = unit impact dir (world space), w = age in seconds (< 0 inactive)
uniform float uImpactPower[MAX_IMPACTS];
uniform int uImpactCount;

in DataVS {
	vec3 v_objPos;
	vec3 v_worldPos;
	vec3 v_viewPos;
	vec3 v_viewNormal;
	noperspective vec2 v_screenUV;
	flat float v_cameraInside;
};

out vec4 fragColor;

const float PI = 3.14159265359;

// -----------------------------------------------------------------------------
// Noise & Procedural Triplanar Hex Helpers (Zero Pole Pinching!)
// -----------------------------------------------------------------------------
float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float hash31(vec3 p) {
	p = fract(p * vec3(0.1031, 0.1030, 0.0973));
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float noise3(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	vec3 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(mix(hash31(i), hash31(i + vec3(1.0, 0.0, 0.0)), u.x),
		    mix(hash31(i + vec3(0.0, 1.0, 0.0)), hash31(i + vec3(1.0, 1.0, 0.0)), u.x), u.y),
		mix(mix(hash31(i + vec3(0.0, 0.0, 1.0)), hash31(i + vec3(1.0, 0.0, 1.0)), u.x),
		    mix(hash31(i + vec3(0.0, 1.0, 1.0)), hash31(i + vec3(1.0, 1.0, 1.0)), u.x), u.y),
		u.z
	);
}

float fbm3(vec3 p) {
	float v = 0.0;
	float a = 0.5;
	for (int i = 0; i < 3; ++i) {
		v += a * noise3(p);
		p = p * 2.03 + vec3(13.7, -7.3, 5.1);
		a *= 0.5;
	}
	return v;
}

// Returns vec3(hexLine, cellFill, cellHash)
vec3 hex2D(vec2 p, float lineThick) {
	const vec2 r = vec2(1.0, 1.7320508);
	const vec2 h = r * 0.5;
	vec2 a = mod(p, r) - h;
	vec2 b = mod(p - h, r) - h;
	vec2 gv = (dot(a, a) < dot(b, b)) ? a : b;
	vec2 id = p - gv;
	vec2 ag = abs(gv);
	float edgeDist = 0.5 - max(ag.x * 0.5 + ag.y * 0.8660254, ag.x);
	float line = smoothstep(lineThick, lineThick * 0.18, edgeDist);
	float fill = smoothstep(lineThick * 0.5, lineThick * 1.8, edgeDist);
	float ch = hash21(floor(id * 10.0 + 0.5));
	return vec3(line, fill, ch);
}

vec3 triplanarHex(vec3 n, float scale, float lineThick) {
	vec3 w = pow(abs(n), vec3(8.0));
	w /= (w.x + w.y + w.z + 1e-5);
	vec3 hx = hex2D(n.yz * scale, lineThick);
	vec3 hy = hex2D(n.xz * scale, lineThick);
	vec3 hz = hex2D(n.xy * scale, lineThick);
	float ch = (w.y >= w.x && w.y >= w.z) ? hy.z : (w.x >= w.z ? hx.z : hz.z);
	return vec3(
		hx.x * w.x + hy.x * w.y + hz.x * w.z,
		hx.y * w.x + hy.y * w.y + hz.y * w.z,
		ch
	);
}

// -----------------------------------------------------------------------------
// Depth Buffer View-Space Reconstruction (matches Recoil's cameraProj)
// -----------------------------------------------------------------------------
float GetViewSpaceDepth(float depthSample) {
#if (DEPTH_CLIP01 == 1)
	float depthNDC = depthSample;
#else
	float depthNDC = depthSample * 2.0 - 1.0;
#endif
	return -cameraProj[3][2] / (cameraProj[2][2] + depthNDC);
}

// -----------------------------------------------------------------------------
// High-Chroma Perceptual Charge Palettes (Fixes Dull 50% Purple)
// -----------------------------------------------------------------------------
vec3 GetShieldChargeColor(float charge, int palette, bool isChicken) {
	charge = clamp(charge, 0.0, 1.0);
	if (isChicken) {
		return mix(vec3(0.78, 0.36, 0.06), vec3(0.18, 0.92, 0.22), charge);
	}
	if (palette == 2) {
		// Legacy linear RGB
		return mix(vec3(0.95, 0.12, 0.12), vec3(0.12, 0.16, 0.98), charge);
	} else if (palette == 1) {
		// Vivid Classic: Electric Cyan -> Royal Neon Violet -> Laser Crimson
		vec3 cFull = vec3(0.05, 0.72, 1.00);
		vec3 cMid  = vec3(0.68, 0.14, 1.00);
		vec3 cLow  = vec3(1.00, 0.08, 0.18);
		if (charge > 0.5) return mix(cMid, cFull, smoothstep(0.5, 1.0, charge));
		return mix(cLow, cMid, smoothstep(0.0, 0.5, charge));
	} else {
		// High-Contrast Sci-Fi (Default): Electric Cyan -> Solar Amber -> Laser Crimson
		vec3 cFull = vec3(0.05, 0.76, 1.00);
		vec3 cMid  = vec3(1.00, 0.54, 0.05);
		vec3 cLow  = vec3(1.00, 0.08, 0.10);
		if (charge > 0.5) return mix(cMid, cFull, pow(smoothstep(0.5, 1.0, charge), 0.85));
		return mix(cLow, cMid, smoothstep(0.0, 0.5, charge));
	}
}

// -----------------------------------------------------------------------------
// Tangent-Space Chromatic Aberration Hex Impact Burst (Zero Pole Distortion!)
// -----------------------------------------------------------------------------
vec3 EvalChromaticHexImpact(vec3 objN, vec3 impactDir, float age, float power, float hexFreq) {
	float cosAng = clamp(dot(objN, impactDir), -1.0, 1.0);
	float ang = acos(cosAng);
	float maxRad = 0.28 + age * 0.58;
	if (ang > maxRad) return vec3(0.0);

	float fade = (1.0 - smoothstep(0.18, 1.15, age)) * power;
	float falloff = smoothstep(maxRad, 0.0, ang);
	float centerFactor = pow(falloff, 3.0);

	vec3 up = (abs(impactDir.y) < 0.98) ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
	vec3 tx = normalize(cross(up, impactDir));
	vec3 ty = cross(impactDir, tx);
	float roll = 0.48 * PI * centerFactor;
	float cr = cos(roll), sr = sin(roll);
	vec2 localXY = vec2(dot(objN, tx), dot(objN, ty));
	vec2 rotXY = vec2(localXY.x * cr - localXY.y * sr, localXY.x * sr + localXY.y * cr);

	float waveR = age * 0.85;
	float dRing = abs(ang - waveR);
	float ringWave = exp(-dRing * dRing * 260.0) * fade;
	float ripple = sin(ang * 50.0 - age * 22.0) * 0.03 * falloff;
	vec2 uv = (rotXY + rotXY * ripple) * hexFreq;

	float ca = (0.16 * centerFactor + 0.09 * ringWave) * power;
	vec3 hR = hex2D(uv + vec2( ca,  ca * 0.6), 0.14);
	vec3 hG = hex2D(uv + vec2(-ca * 0.4, -ca * 0.8), 0.14);
	vec3 hB = hex2D(uv + vec2(-ca,  ca * 0.3), 0.14);

	float rVal = hR.x * 1.45 + (1.0 - hR.x) * hR.z * 0.35;
	float gVal = hG.x * 1.45 + (1.0 - hG.x) * hG.z * 0.35;
	float bVal = hB.x * 1.45 + (1.0 - hB.x) * hB.z * 0.35;

	float env = (falloff * 0.45 + ringWave * 1.75 + centerFactor * 1.45) * fade;
	float core = exp(-ang * ang * 90.0) * exp(-age * 2.5) * power;
	return vec3(rVal, gVal, bVal) * env + vec3(core * 1.45);
}

void main() {
	float tSec = (timeInfo.x + timeInfo.w) / 30.0;
	float charge = uShieldState.x;
	float bootProgress = uShieldState.y;
	float overlapScale = uShieldState.z;
	int flags = int(uShieldState.w + 0.5);
	bool isRecharging = (flags & 1) != 0;
	bool isChicken    = (flags & 2) != 0;

	int palette       = int(uFeatureFlags.x + 0.5);
	bool doGroundSeam = uFeatureFlags.y > 0.5;
	bool doDissolve   = uFeatureFlags.z > 0.5;
	bool doCritArcs   = uFeatureFlags.w > 0.5;

	bool cameraInside = v_cameraInside > 0.5;
	bool fullPath = gl_FrontFacing || cameraInside;

	vec3 objN = normalize(v_objPos);
	vec3 viewDir = normalize(-v_viewPos);
	vec3 faceN = gl_FrontFacing ? normalize(v_viewNormal) : -normalize(v_viewNormal);
	float ndotv = clamp(abs(dot(faceN, viewDir)), 0.0, 1.0);

	float rimBand  = pow(1.0 - ndotv, 3.4);
	float razorRim = pow(1.0 - ndotv, 5.2);
	float centerClear = smoothstep(0.18, 0.78, 1.0 - ndotv);

	// Adaptive hex scale so huge Aegis and small Thug shields have crisp hexes
	float hexScale = clamp(uShieldPosRadius.w * 0.045, 7.0, 18.0);
	vec3 hx = triplanarHex(objN, hexScale, 0.058);
	float crackle = fbm3(objN * 24.0 + vec3(0.0, -tSec * 2.2, 0.0));
	float rimCrackle = mix(0.65, 1.35, crackle);

	// --- Upgrade 1: Hex-Dissolve Boot-Up / Shatter Wipe ----------------------
	float dissolveMask = 1.0;
	float dissolveEdge = 0.0;
	if (doDissolve && bootProgress < 0.995) {
		float h = clamp(objN.y * 0.55 + 0.52, 0.0, 1.0);
		float cellH = h + (hx.z - 0.5) * 0.16;
		dissolveMask = 1.0 - smoothstep(bootProgress - 0.04, bootProgress + 0.02, cellH);
		float dEdge = abs(cellH - bootProgress);
		dissolveEdge = exp(-dEdge * dEdge * 400.0) * (0.65 + 1.35 * hx.x);
		if (dissolveMask < 0.005 && dissolveEdge < 0.01) {
			discard;
		}
	}

	// --- Depth-Buffer Terrain & Unit Contact Seam ----------------------------
	float contact = 0.0;
	float tightGroundHex = 0.0;
	if (doGroundSeam) {
		float dMap = textureLod(mapDepthTex, v_screenUV, 0.0).r;
		float dMod = textureLod(modelDepthTex, v_screenUV, 0.0).r;
		float minDepth = min(dMap, dMod);
		float sceneViewZ = GetViewSpaceDepth(minDepth);
		// View-space Z is negative in front of camera; compute world-elmo distance to surface behind shield
		float depthDiff = abs(v_viewPos.z - sceneViewZ);
		// Scale contact width softly with shield radius (elmos)
		float contactWidth = max(14.0, uShieldPosRadius.w * 0.085);
		contact = exp(-depthDiff / (contactWidth * 0.45)) * rimCrackle;
		tightGroundHex = exp(-depthDiff / (contactWidth * 1.15)) * hx.x * rimCrackle;
	}

	// --- Upgrade 2: Critical (<20%) Instability Dropouts & Sparse Arcs -------
	float instabMask = 1.0;
	float arcBolt = 0.0;
	if (doCritArcs && charge < 0.22) {
		float sev = smoothstep(0.22, 0.05, charge);
		float cellFlick = fract(hx.z * 7.3 + floor(tSec * 9.0) * 0.37);
		if (cellFlick < sev * 0.26) {
			instabMask = 0.22;
		}
		// Tuned thinner/sparser in center so units remain razor clear even at 12% charge!
		float nArc = fbm3(objN * 8.5 + vec3(tSec * 1.6, -tSec * 2.4, 0.5));
		float ridge = pow(1.0 - abs(nArc * 2.0 - 1.0), 15.0);
		float rimWeight = mix(0.45, 1.25, rimBand);
		arcBolt = ridge * sev * 3.2 * rimWeight;
	}

	vec3 baseCol = GetShieldChargeColor(charge, palette, isChicken);

	// --- Chromatic RGB Hex Impacts (3D Tangent-Space, Zero Pole Pinch) -------
	vec3 impactRGB = vec3(0.0);
	for (int i = 0; i < MAX_IMPACTS; ++i) {
		if (i >= uImpactCount) break;
		float age = uImpacts[i].w;
		if (age >= 0.0 && age < 1.25) {
			vec3 burst = EvalChromaticHexImpact(objN, normalize(uImpacts[i].xyz), age, uImpactPower[i], 14.0);
			impactRGB += burst * mix(baseCol, vec3(1.0), 0.55) + burst * 0.30;
		}
	}

	// --- Back-Face Fast Path: Ground Seam + Honest Faint Rim + Impacts -------
	// Eliminates back-face body haze so units underneath stay 100% sharp!
	if (!fullPath) {
		float cMask = clamp(contact, 0.0, 1.4) * dissolveMask;
		float honestRim = razorRim * 0.22 * smoothstep(0.05, 0.65, objN.y) * dissolveMask;
		vec3 backGlow = mix(baseCol, vec3(0.88, 0.98, 1.0), 0.35) * (cMask * 0.65)
		              + baseCol * honestRim
		              + impactRGB * 0.22 * dissolveMask
		              + mix(baseCol, vec3(1.0), 0.72) * (dissolveEdge * 0.70);
		float backAlpha = clamp((cMask * 0.38 + honestRim * 0.35 + length(impactRGB) * 0.14 + dissolveEdge * 0.45) * overlapScale, 0.0, 0.55);
		if (backAlpha < 0.004) discard;
		fragColor = vec4(backGlow * overlapScale, backAlpha);
		return;
	}

	// --- Front-Face Ultimate Hybrid (#4) -------------------------------------
	// Bottom-fade keeps units near ground completely unobstructed!
	float bottomFade = smoothstep(-0.14, 0.52, objN.y);
	float sweepFreq = (doCritArcs && isRecharging) ? 15.0 : 10.0;
	float sweepRaw = 0.5 + 0.5 * sin(objN.y * sweepFreq - tSec * 2.4);
	float sweep = pow(sweepRaw, (doCritArcs && isRecharging) ? 3.5 : 5.0);
	float rechargeBoost = (doCritArcs && isRecharging) ? 1.50 : 1.0;

	float idleRim = rimBand * (0.45 + 0.75 * sweep * rechargeBoost) * rimCrackle * (0.30 + 0.70 * bottomFade);
	float hexRim = hx.x * (rimBand * 1.20 + 0.04 * centerClear) * bottomFade;
	float chargedCell = hx.y * smoothstep(0.76, 0.96, hx.z) * rimBand * bottomFade * 1.05;

	// Chromatic rim edge dispersion (keeps saturated hue at extreme silhouette!)
	float chromaMask = pow(rimBand, 1.8);
	vec3 chromaTint = clamp(vec3(baseCol.r * 0.78, baseCol.g * 1.15 + 0.08, baseCol.b * 1.25 + 0.12), 0.0, 1.0);

	float groundCore = pow(clamp(contact, 0.0, 1.25), 1.35) * 1.55;

	vec3 glow = vec3(0.0);
	glow += mix(baseCol, chromaTint, chromaMask) * ((idleRim * 1.05 + razorRim * 1.55 * (0.35 + 0.65 * bottomFade)) * instabMask);
	glow += mix(baseCol, vec3(0.88, 0.98, 1.0), 0.25) * ((hexRim * 1.05 + chargedCell) * instabMask);
	glow += mix(baseCol, vec3(0.92, 0.99, 1.0), 0.48) * ((groundCore + tightGroundHex * 0.70) * instabMask);
	glow += impactRGB * 1.30;
	glow *= dissolveMask;

	// Add hex-dissolve leading scanline & critical arcs
	glow += mix(baseCol, vec3(0.96, 0.99, 1.0), 0.72) * (dissolveEdge * 2.1);
	glow += mix(baseCol, vec3(1.0, 0.92, 0.85), 0.65) * arcBolt;

	// Soft chroma-preserving luma cap so rims stay vivid instead of clipping white
	float lum = dot(glow, vec3(0.2126, 0.7152, 0.0722));
	if (lum > 1.1) {
		glow *= (1.1 + 0.45 * tanh((lum - 1.1) / 0.9)) / lum;
	}

	float alpha = clamp(
		(rimBand * 0.34 * (0.35 + 0.65 * bottomFade)
		 + razorRim * 0.38
		 + hexRim * 0.28
		 + groundCore * 0.42
		 + length(impactRGB) * 0.28
		 + dissolveEdge * 0.60
		 + arcBolt * 0.25) * overlapScale * instabMask,
		0.0, 0.72
	);

	if (alpha < 0.004) discard;
	fragColor = vec4(glow * overlapScale, alpha);
}
