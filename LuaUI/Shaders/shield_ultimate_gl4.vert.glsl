#version 420 core
#extension GL_ARB_uniform_buffer_object : require
#extension GL_ARB_shading_language_420pack : require

// Zero-K GL4 Ultimate Hybrid Shield Vertex Shader (Issue #6163)
// Licensed under GNU GPL v2 or later.
// Rim/impact/depth concepts inspired by BAR's GPL ShieldSphereColorGL4 shader.

//__ENGINEUNIFORMBUFFERDEFS__
//__DEFINES__

layout (location = 0) in vec3 vertexPos; // unit sphere vertex position

uniform vec4 uShieldPosRadius;   // xyz = world center, w = radius
uniform vec4 uShieldState;       // x = charge (0..1), y = bootProgress (0..1), z = overlapScale (0..1), w = flags bitmask (1=recharging, 2=chicken, 4=highPower)

out DataVS {
	vec3 v_objPos;         // unit-sphere object-space normal/pos
	vec3 v_worldPos;       // world-space surface point
	vec3 v_viewPos;        // view-space surface point
	vec3 v_viewNormal;     // view-space normal
	noperspective vec2 v_screenUV;
	flat float v_cameraInside;
};

void main() {
	vec3 localDir = normalize(vertexPos);
	v_objPos = localDir;

	vec3 worldP = uShieldPosRadius.xyz + localDir * uShieldPosRadius.w;
	v_worldPos = worldP;

	vec4 viewP = cameraView * vec4(worldP, 1.0);
	v_viewPos = viewP.xyz;
	v_viewNormal = normalize(mat3(cameraView) * localDir);

	vec3 camPos = cameraViewInv[3].xyz;
	v_cameraInside = (distance(camPos, uShieldPosRadius.xyz) < uShieldPosRadius.w * 1.02) ? 1.0 : 0.0;

	gl_Position = cameraProj * viewP;
	v_screenUV = (gl_Position.xy / gl_Position.w) * 0.5 + 0.5;
}
