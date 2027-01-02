// Pure WebGL geometry and column-major MVP projection math for the 3D scene example.

export const CUBE_EDGES = new Float32Array([
  -1, -1, -1, 1, -1, -1, 1, -1, -1, 1, 1, -1, 1, 1, -1, -1, 1, -1, -1, 1, -1, -1, -1, -1,
  -1, -1, 1, 1, -1, 1, 1, -1, 1, 1, 1, 1, 1, 1, 1, -1, 1, 1, -1, 1, 1, -1, -1, 1,
  -1, -1, -1, -1, -1, 1, 1, -1, -1, 1, -1, 1, 1, 1, -1, 1, 1, 1, -1, 1, -1, -1, 1, 1,
]);

export const OCTA_EDGES = new Float32Array([
  0, 1.3, 0, 1, 0, 0, 0, 1.3, 0, -1, 0, 0, 0, 1.3, 0, 0, 0, 1, 0, 1.3, 0, 0, 0, -1,
  0, -1.3, 0, 1, 0, 0, 0, -1.3, 0, -1, 0, 0, 0, -1.3, 0, 0, 0, 1, 0, -1.3, 0, 0, 0, -1,
  1, 0, 0, 0, 0, 1, 0, 0, 1, -1, 0, 0, -1, 0, 0, 0, 0, -1, 0, 0, -1, 1, 0, 0,
]);

/** Column-major WebGL MVP matrix: Perspective * Translate(0, 0, -4.2) * RotX(angleX) * RotY(angleY). */
export function buildMvp(angleY: number, angleX: number, aspect: number): Float32Array {
  const cy = Math.cos(angleY);
  const sy = Math.sin(angleY);
  const cx = Math.cos(angleX);
  const sx = Math.sin(angleX);
  const safeAspect = Number.isFinite(aspect) && aspect > 0 ? aspect : 1;
  const f = 1.0 / Math.tan(Math.PI / 6);
  const near = 0.1;
  const far = 50.0;
  const nf = 1.0 / (near - far);
  const pz = (far + near) * nf;
  const pw = 2.0 * far * near * nf;
  const tz = -4.2;

  // R = RotX(angleX) * RotY(angleY)
  const r00 = cy;
  const r02 = sy;
  const r10 = sx * sy;
  const r11 = cx;
  const r12 = -sx * cy;
  const r20 = -cx * sy;
  const r21 = sx;
  const r22 = cx * cy;

  // Column-major P * (T(0,0,tz) * R)
  return new Float32Array([
    (f / safeAspect) * r00, f * r10, pz * r20, -r20,
    0, f * r11, pz * r21, -r21,
    (f / safeAspect) * r02, f * r12, pz * r22, -r22,
    0, 0, pz * tz + pw, -tz,
  ]);
}
