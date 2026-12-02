#version 460 core

void main()
{
    uint vertex = uint(gl_VertexID);
    vec2 corner = vec2((vertex << 1u) & 2u, vertex & 2u);
    gl_Position = vec4(corner * 2.0 - 1.0, 0.0, 1.0);
}
