// Zero-Node Example Web Surface 1: Live-editable procedural 3D WebGL scene.
// Driven by Elixir state (`scene.get` / `scene.update` + agent tool) over `window.helyx`.

import "./style.css";

interface SceneState {
  shape: "cube" | "octahedron";
  speed: number;
  color: string;
  label: string;
}

const DEFAULT_STATE: SceneState = {
  shape: "cube",
  speed: 1.0,
  color: "#5b8cff",
  label: "Helyx 3D Surface",
};

const VERT_SRC = `
attribute vec3 aPos;
uniform mat4 uMvp;
void main() {
  gl_Position = uMvp * vec4(aPos, 1.0);
}
`;

const FRAG_SRC = `
precision mediump float;
uniform vec4 uColor;
void main() {
  gl_FragColor = uColor;
}
`;

const CUBE_EDGES = new Float32Array([
  -1, -1, -1, 1, -1, -1, 1, -1, -1, 1, 1, -1, 1, 1, -1, -1, 1, -1, -1, 1, -1, -1, -1, -1,
  -1, -1, 1, 1, -1, 1, 1, -1, 1, 1, 1, 1, 1, 1, 1, -1, 1, 1, -1, 1, 1, -1, -1, 1,
  -1, -1, -1, -1, -1, 1, 1, -1, -1, 1, -1, 1, 1, 1, -1, 1, 1, 1, -1, 1, -1, -1, 1, 1,
]);

const OCTA_EDGES = new Float32Array([
  0, 1.3, 0, 1, 0, 0, 0, 1.3, 0, -1, 0, 0, 0, 1.3, 0, 0, 0, 1, 0, 1.3, 0, 0, 0, -1,
  0, -1.3, 0, 1, 0, 0, 0, -1.3, 0, -1, 0, 0, 0, -1.3, 0, 0, 0, 1, 0, -1.3, 0, 0, 0, -1,
  1, 0, 0, 0, 0, 1, 0, 0, 1, -1, 0, 0, -1, 0, 0, 0, 0, -1, 0, 0, -1, 1, 0, 0,
]);

function hexToRgba(hex: string): [number, number, number, number] {
  const m = /^#?([0-9a-f]{6})$/i.exec(hex.trim());
  if (!m) return [0.36, 0.55, 1.0, 1.0];
  const n = parseInt(m[1], 16);
  return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, 1.0];
}

function buildMvp(angleY: number, angleX: number, aspect: number): Float32Array {
  const cy = Math.cos(angleY);
  const sy = Math.sin(angleY);
  const cx = Math.cos(angleX);
  const sx = Math.sin(angleX);
  const fov = 1.0 / Math.tan(Math.PI / 6);
  const near = 0.1;
  const far = 50.0;
  const nf = 1 / (near - far);
  const z = -4.2;

  return new Float32Array([
    (fov / aspect) * cy, fov * sx * sy, -(far + near) * nf * (-cx * sy), -(-cx * sy),
    0, fov * cx, -(far + near) * nf * sx, -sx,
    (fov / aspect) * sy, -fov * sx * cy, -(far + near) * nf * (cx * cy), -(cx * cy),
    0, 0, (2 * far * near) * nf - (far + near) * nf * z, -z,
  ]);
}

function compileShader(gl: WebGLRenderingContext, type: number, src: string): WebGLShader | null {
  const sh = gl.createShader(type);
  if (!sh) return null;
  gl.shaderSource(sh, src);
  gl.compileShader(sh);
  if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
    gl.deleteShader(sh);
    return null;
  }
  return sh;
}

function mountScene(): void {
  const root = document.getElementById("root");
  if (!root) return;

  let sceneState: SceneState = { ...DEFAULT_STATE };
  let angle = 0;

  root.innerHTML = `
    <div class="scene-shell">
      <header class="scene-bar">
        <div class="scene-title" id="scene-label"></div>
        <div class="scene-controls">
          <button type="button" id="btn-shape">Toggle Shape</button>
          <button type="button" id="btn-faster">Faster</button>
          <button type="button" id="btn-chat">Ask Agent</button>
        </div>
      </header>
      <canvas class="scene-canvas" id="scene-canvas"></canvas>
    </div>
  `;

  const labelEl = document.getElementById("scene-label") as HTMLDivElement;
  const canvas = document.getElementById("scene-canvas") as HTMLCanvasElement;
  const btnShape = document.getElementById("btn-shape") as HTMLButtonElement;
  const btnFaster = document.getElementById("btn-faster") as HTMLButtonElement;
  const btnChat = document.getElementById("btn-chat") as HTMLButtonElement;

  const gl = canvas.getContext("webgl");
  let program: WebGLProgram | null = null;
  let buffer: WebGLBuffer | null = null;
  let posLoc = -1;
  let mvpLoc: WebGLUniformLocation | null = null;
  let colorLoc: WebGLUniformLocation | null = null;

  if (gl) {
    const vs = compileShader(gl, gl.VERTEX_SHADER, VERT_SRC);
    const fs = compileShader(gl, gl.FRAGMENT_SHADER, FRAG_SRC);
    if (vs && fs) {
      program = gl.createProgram();
      if (program) {
        gl.attachShader(program, vs);
        gl.attachShader(program, fs);
        gl.linkProgram(program);
        posLoc = gl.getAttribLocation(program, "aPos");
        mvpLoc = gl.getUniformLocation(program, "uMvp");
        colorLoc = gl.getUniformLocation(program, "uColor");
        buffer = gl.createBuffer();
      }
    }
  }

  function updateHud(): void {
    labelEl.textContent = `${sceneState.label} · ${sceneState.shape} (${sceneState.speed.toFixed(1)}x)`;
  }

  async function refresh(): Promise<void> {
    try {
      const next = await window.helyx.invoke<Partial<SceneState>>("scene.get");
      sceneState = {
        shape: next.shape === "octahedron" ? "octahedron" : "cube",
        speed: typeof next.speed === "number" && Number.isFinite(next.speed) ? next.speed : 1.0,
        color: typeof next.color === "string" ? next.color : DEFAULT_STATE.color,
        label: typeof next.label === "string" ? next.label : DEFAULT_STATE.label,
      };
      updateHud();
    } catch {
      updateHud();
    }
  }

  btnShape.onclick = async () => {
    const nextShape = sceneState.shape === "cube" ? "octahedron" : "cube";
    await window.helyx.invoke("scene.update", { shape: nextShape });
    window.helyx.toast(`Switched shape to ${nextShape}`);
  };

  btnFaster.onclick = async () => {
    const nextSpeed = sceneState.speed >= 3 ? 0.5 : Number((sceneState.speed + 0.5).toFixed(1));
    await window.helyx.invoke("scene.update", { speed: nextSpeed });
  };

  btnChat.onclick = () => {
    window.helyx.openChat({
      prompt: `Change the 3D scene color and speed (currently ${sceneState.shape} at ${sceneState.speed}x).`,
    });
  };

  window.helyx.onChange("app.scene", () => {
    void refresh();
  });

  function drawFrame(): void {
    const width = Math.max(1, canvas.clientWidth);
    const height = Math.max(1, canvas.clientHeight);
    if (canvas.width !== width || canvas.height !== height) {
      canvas.width = width;
      canvas.height = height;
    }

    angle += 0.015 * sceneState.speed;

    if (gl && program && buffer && posLoc >= 0) {
      const dark = window.helyx.theme.scheme === "dark";
      gl.viewport(0, 0, width, height);
      gl.clearColor(dark ? 0.08 : 0.96, dark ? 0.09 : 0.97, dark ? 0.11 : 0.98, 1);
      gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
      gl.useProgram(program);
      const verts = sceneState.shape === "octahedron" ? OCTA_EDGES : CUBE_EDGES;
      gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
      gl.bufferData(gl.ARRAY_BUFFER, verts, gl.STATIC_DRAW);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(posLoc, 3, gl.FLOAT, false, 0, 0);
      gl.uniformMatrix4fv(mvpLoc, false, buildMvp(angle, 0.5, width / height));
      const [r, g, b, a] = hexToRgba(sceneState.color);
      gl.uniform4f(colorLoc, r, g, b, a);
      gl.drawArrays(gl.LINES, 0, verts.length / 3);
    }

    requestAnimationFrame(drawFrame);
  }

  updateHud();
  void refresh();
  requestAnimationFrame(drawFrame);
}

mountScene();
