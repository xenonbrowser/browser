// Self-hosted, zero-dependency WebGL 3D iPhone Duo viewer for xenonbrowser.com.
// Renders extruded beveled titanium halves, cylindrical hinge barrel, inner split-view
// OLED screen, outer cover screen, rear dual-camera plateau, and spring-damped folding.
(() => {
  const stage = document.querySelector(".duo-stage");
  const canvas = stage && stage.querySelector(".duo3d-canvas");
  if (!stage || !canvas) return;

  const gl = canvas.getContext("webgl", { alpha: true, antialias: true, premultipliedAlpha: true });
  if (!gl) return;

  // --- Minimal 4x4 matrix math (column-major) ---
  const m4 = {
    ident() { return new Float32Array([1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1]); },
    mul(a, b) {
      const o = new Float32Array(16);
      for (let c = 0; c < 4; c++) {
        for (let r = 0; r < 4; r++) {
          o[c*4+r] = a[r]*b[c*4] + a[4+r]*b[c*4+1] + a[8+r]*b[c*4+2] + a[12+r]*b[c*4+3];
        }
      }
      return o;
    },
    persp(fovY, aspect, near, far) {
      const f = 1 / Math.tan(fovY / 2), nf = 1 / (near - far);
      return new Float32Array([
        f / aspect, 0, 0, 0,
        0, f, 0, 0,
        0, 0, (far + near) * nf, -1,
        0, 0, 2 * far * near * nf, 0,
      ]);
    },
    trans(x, y, z) { return new Float32Array([1,0,0,0, 0,1,0,0, 0,0,1,0, x,y,z,1]); },
    rotX(a) {
      const c = Math.cos(a), s = Math.sin(a);
      return new Float32Array([1,0,0,0, 0,c,s,0, 0,-s,c,0, 0,0,0,1]);
    },
    rotY(a) {
      const c = Math.cos(a), s = Math.sin(a);
      return new Float32Array([c,0,-s,0, 0,1,0,0, s,0,c,0, 0,0,0,1]);
    },
    normalMat3(m) {
      // Upper 3x3 inverse-transpose (for rigid rotations+translations, upper 3x3 is orthonormal).
      return new Float32Array([m[0],m[1],m[2], m[4],m[5],m[6], m[8],m[9],m[10]]);
    },
  };

  // --- Shaders ---
  const VS = `
    attribute vec3 aPos;
    attribute vec3 aNorm;
    attribute vec2 aUV;
    uniform mat4 uMVP;
    uniform mat4 uModel;
    uniform mat3 uNormMat;
    varying vec3 vNorm;
    varying vec3 vWorld;
    varying vec2 vUV;
    void main() {
      vec4 w = uModel * vec4(aPos, 1.0);
      vWorld = w.xyz;
      vNorm = normalize(uNormMat * aNorm);
      vUV = aUV;
      gl_Position = uMVP * vec4(aPos, 1.0);
    }
  `;

  const FS = `
    precision mediump float;
    varying vec3 vNorm;
    varying vec3 vWorld;
    varying vec2 vUV;
    uniform vec3 uCamPos;
    uniform vec3 uColor;
    uniform float uMetal;
    uniform float uRough;
    uniform float uUseTex;
    uniform float uCreaseAO;
    uniform float uCreaseSide; // -1 for left inner, +1 for right inner, 0 otherwise
    uniform sampler2D uTex;

    void main() {
      vec3 N = normalize(vNorm);
      vec3 V = normalize(uCamPos - vWorld);

      // Neutral studio reflections for realistic mirror-polished Night Sky titanium (no blue color cast).
      vec3 L1 = normalize(vec3(1.6, 2.5, 3.4));   // crisp neutral-white key
      vec3 L2 = normalize(vec3(-2.4, 1.4, 2.0));  // soft silver-white rim
      vec3 L3 = normalize(vec3(0.4, -2.0, 1.8));  // subtle cool under-fill

      float d1 = max(dot(N, L1), 0.0);
      float d2 = max(dot(N, L2), 0.0);
      float d3 = max(dot(N, L3), 0.0);

      vec3 H1 = normalize(L1 + V);
      vec3 H2 = normalize(L2 + V);
      float shininess = mix(140.0, 26.0, uRough);
      float s1 = pow(max(dot(N, H1), 0.0), shininess);
      float s2 = pow(max(dot(N, H2), 0.0), shininess * 0.65);
      float fresnel = pow(1.0 - max(dot(N, V), 0.0), 3.6);

      if (uUseTex > 0.5) {
        vec3 tex = texture2D(uTex, vUV).rgb;
        float distCrease = uCreaseSide < -0.5 ? (0.5 - vUV.x) * 2.0
                         : uCreaseSide >  0.5 ? (vUV.x - 0.5) * 2.0
                         : 1.0;
        float ao = 1.0 - uCreaseAO * smoothstep(0.28, 0.0, max(distCrease, 0.0)) * 0.48;
        float glassSpec = s1 * 0.11 + s2 * 0.05 + fresnel * 0.09;
        vec3 col = tex * ao + vec3(0.92, 0.95, 1.0) * glassSpec;
        gl_FragColor = vec4(col, 1.0);
        return;
      }

      vec3 base = uColor;
      vec3 ambient = base * vec3(0.36, 0.37, 0.40);
      vec3 diffuse = base * (d1 * vec3(0.98, 0.98, 1.0) * 0.85
                           + d2 * vec3(0.86, 0.90, 0.96) * 0.36
                           + d3 * vec3(0.75, 0.78, 0.86) * 0.18);
      vec3 specCol = mix(vec3(0.94, 0.95, 0.98), base * 0.45 + vec3(0.62, 0.64, 0.68), uMetal);
      vec3 spec = specCol * (s1 * (0.55 + 0.65 * uMetal) + s2 * (0.30 + 0.40 * uMetal));
      vec3 rim = vec3(0.78, 0.82, 0.90) * fresnel * (0.14 + 0.48 * uMetal);

      gl_FragColor = vec4(ambient + diffuse + spec + rim, 1.0);
    }
  `;

  function compile(type, src) {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    return sh;
  }
  function link() {
    const prog = gl.createProgram();
    const shaders = [compile(gl.VERTEX_SHADER, VS), compile(gl.FRAGMENT_SHADER, FS)];
    if (!shaders.every((sh) => gl.getShaderParameter(sh, gl.COMPILE_STATUS))) return null;
    shaders.forEach((sh) => gl.attachShader(prog, sh));
    gl.linkProgram(prog);
    return gl.getProgramParameter(prog, gl.LINK_STATUS) ? prog : null;
  }

  const locate = (prog) => ({
    aPos: gl.getAttribLocation(prog, "aPos"),
    aNorm: gl.getAttribLocation(prog, "aNorm"),
    aUV: gl.getAttribLocation(prog, "aUV"),
    uMVP: gl.getUniformLocation(prog, "uMVP"),
    uModel: gl.getUniformLocation(prog, "uModel"),
    uNormMat: gl.getUniformLocation(prog, "uNormMat"),
    uCamPos: gl.getUniformLocation(prog, "uCamPos"),
    uColor: gl.getUniformLocation(prog, "uColor"),
    uMetal: gl.getUniformLocation(prog, "uMetal"),
    uRough: gl.getUniformLocation(prog, "uRough"),
    uUseTex: gl.getUniformLocation(prog, "uUseTex"),
    uCreaseAO: gl.getUniformLocation(prog, "uCreaseAO"),
    uCreaseSide: gl.getUniformLocation(prog, "uCreaseSide"),
    uTex: gl.getUniformLocation(prog, "uTex"),
  });

  // --- Geometry builders ---
  function roundedRect(x0, x1, y0, y1, rTL, rTR, rBR, rBL, segs = 12) {
    const pts = [];
    const arc = (cx, cy, r, a0, a1) => {
      for (let i = 0; i <= segs; i++) {
        const a = a0 + (a1 - a0) * (i / segs);
        pts.push([cx + Math.cos(a) * r, cy + Math.sin(a) * r]);
      }
    };
    arc(x1 - rTR, y1 - rTR, rTR, 0, Math.PI / 2);
    arc(x0 + rTL, y1 - rTL, rTL, Math.PI / 2, Math.PI);
    arc(x0 + rBL, y0 + rBL, rBL, Math.PI, Math.PI * 1.5);
    arc(x1 - rBR, y0 + rBR, rBR, Math.PI * 1.5, Math.PI * 2);
    return pts;
  }

  // Meshes keep their data, so a restored context can upload them again.
  const meshes = [];
  function makeMesh(pos, norm, uv, idx) {
    const mesh = {
      pos: new Float32Array(pos), norm: new Float32Array(norm), uv: new Float32Array(uv), idx: new Uint16Array(idx),
      count: idx.length,
    };
    meshes.push(mesh);
    return mesh;
  }
  function upload(mesh) {
    const buffer = (target, data) => {
      const b = gl.createBuffer();
      gl.bindBuffer(target, b);
      gl.bufferData(target, data, gl.STATIC_DRAW);
      return b;
    };
    mesh.pb = buffer(gl.ARRAY_BUFFER, mesh.pos);
    mesh.nb = buffer(gl.ARRAY_BUFFER, mesh.norm);
    mesh.ub = buffer(gl.ARRAY_BUFFER, mesh.uv);
    mesh.ib = buffer(gl.ELEMENT_ARRAY_BUFFER, mesh.idx);
  }

  // Flat textured or solid rounded plate at fixed Z, facing +Z (flip=false) or -Z (flip=true).
  function buildRoundedPlate(x0, x1, y0, y1, rTL, rTR, rBR, rBL, z, flip, uvFn) {
    const ring = roundedRect(x0, x1, y0, y1, rTL, rTR, rBR, rBL, 12);
    const cx = (x0 + x1) * 0.5, cy = (y0 + y1) * 0.5;
    const nz = flip ? -1 : 1;
    const pos = [cx, cy, z], norm = [0, 0, nz];
    const cuv = uvFn ? uvFn(cx, cy) : [0.5, 0.5];
    const uv = [cuv[0], cuv[1]];
    for (const [x, y] of ring) {
      pos.push(x, y, z);
      norm.push(0, 0, nz);
      const u = uvFn ? uvFn(x, y) : [0.5, 0.5];
      uv.push(u[0], u[1]);
    }
    const idx = [];
    const n = ring.length;
    for (let i = 0; i < n; i++) {
      const a = 1 + i, b = 1 + ((i + 1) % n);
      if (flip) idx.push(0, b, a);
      else idx.push(0, a, b);
    }
    return makeMesh(pos, norm, uv, idx);
  }

  // Extruded chamfered titanium perimeter shell from z = -T to z = 0.
  function buildChassis(x0, x1, y0, y1, rTL, rTR, rBR, rBL, T, bevel) {
    const outer = roundedRect(x0, x1, y0, y1, rTL, rTR, rBR, rBL, 12);
    const inset = roundedRect(
      x0 + bevel, x1 - bevel, y0 + bevel, y1 - bevel,
      Math.max(0.005, rTL - bevel), Math.max(0.005, rTR - bevel),
      Math.max(0.005, rBR - bevel), Math.max(0.005, rBL - bevel), 12
    );
    const n = outer.length;
    // 4 rings: front-inner (z=0), front-outer (z=-bevel), back-outer (z=-T+bevel), back-inner (z=-T)
    const rings = [
      { pts: inset, z: 0, nz: 0.72, nr: 0.69 },
      { pts: outer, z: -bevel, nz: 0.25, nr: 0.97 },
      { pts: outer, z: -T + bevel, nz: -0.25, nr: 0.97 },
      { pts: inset, z: -T, nz: -0.72, nr: 0.69 },
    ];
    const pos = [], norm = [], uv = [], idx = [];
    // Compute 2D outward normal per perimeter vertex.
    const n2 = [];
    for (let i = 0; i < n; i++) {
      const prev = outer[(i - 1 + n) % n];
      const next = outer[(i + 1) % n];
      const dx = next[0] - prev[0], dy = next[1] - prev[1];
      const len = Math.hypot(dx, dy) || 1;
      n2.push([dy / len, -dx / len]); // CCW ring -> outward right-hand normal
    }
    for (const r of rings) {
      for (let i = 0; i < n; i++) {
        pos.push(r.pts[i][0], r.pts[i][1], r.z);
        norm.push(n2[i][0] * r.nr, n2[i][1] * r.nr, r.nz);
        uv.push(i / n, 0);
      }
    }
    for (let s = 0; s < rings.length - 1; s++) {
      const o0 = s * n, o1 = (s + 1) * n;
      for (let i = 0; i < n; i++) {
        const j = (i + 1) % n;
        idx.push(o0 + i, o1 + i, o1 + j, o0 + i, o1 + j, o0 + j);
      }
    }
    return makeMesh(pos, norm, uv, idx);
  }

  // Cylindrical hinge spine along Y at (cx, 0, cz).
  function buildCylinder(cx, cz, radius, h, segs = 20) {
    const pos = [], norm = [], uv = [], idx = [];
    const y0 = -h * 0.5, y1 = h * 0.5;
    for (let i = 0; i <= segs; i++) {
      const a = (i / segs) * Math.PI * 2;
      const nx = Math.cos(a), nz = Math.sin(a);
      pos.push(cx + nx * radius, y0, cz + nz * radius);
      norm.push(nx, 0, nz);
      uv.push(i / segs, 0);
      pos.push(cx + nx * radius, y1, cz + nz * radius);
      norm.push(nx, 0, nz);
      uv.push(i / segs, 1);
    }
    for (let i = 0; i < segs; i++) {
      const b = i * 2;
      idx.push(b, b + 2, b + 3, b, b + 3, b + 1);
    }
    // End caps
    const cap = (y, ny) => {
      const cIdx = pos.length / 3;
      pos.push(cx, y, cz); norm.push(0, ny, 0); uv.push(0.5, 0.5);
      for (let i = 0; i <= segs; i++) {
        const a = (i / segs) * Math.PI * 2;
        pos.push(cx + Math.cos(a) * radius, y, cz + Math.sin(a) * radius);
        norm.push(0, ny, 0); uv.push(0.5, 0.5);
      }
      for (let i = 0; i < segs; i++) {
        if (ny > 0) idx.push(cIdx, cIdx + 1 + i + 1, cIdx + 1 + i);
        else idx.push(cIdx, cIdx + 1 + i, cIdx + 1 + i + 1);
      }
    };
    cap(y1, 1);
    cap(y0, -1);
    return makeMesh(pos, norm, uv, idx);
  }

  // Disc / lens facing -Z at (cx, cy, z).
  function buildDisc(cx, cy, z, r, flip = true, segs = 24) {
    const nz = flip ? -1 : 1;
    const pos = [cx, cy, z], norm = [0, 0, nz], uv = [0.5, 0.5], idx = [];
    for (let i = 0; i <= segs; i++) {
      const a = (i / segs) * Math.PI * 2;
      pos.push(cx + Math.cos(a) * r, cy + Math.sin(a) * r, z);
      norm.push(0, 0, nz); uv.push(0.5, 0.5);
    }
    for (let i = 0; i < segs; i++) {
      if (flip) idx.push(0, 1 + i + 1, 1 + i);
      else idx.push(0, 1 + i, 1 + i + 1);
    }
    return makeMesh(pos, norm, uv, idx);
  }

  // --- Device Dimensions (real iPhone Duo: ultra-thin 5.2mm flat titanium halves, asymmetric hinge/outer corners) ---
  const W = 0.96, H = 1.36, T = 0.048, B = 0.006;
  const rOuter = 0.155, rHinge = 0.012;
  const bez = 0.036;

  // Left half: x in [-W, 0], straight hinge at x=0, generous curved outer corners at x=-W.
  const leftChassis = buildChassis(-W, 0, -H/2, H/2, rOuter, rHinge, rHinge, rOuter, T, B);
  const leftBezelFront = buildRoundedPlate(-W + B, 0, -H/2 + B, H/2 - B, rOuter - B, rHinge * 0.5, rHinge * 0.5, rOuter - B, 0.0005, false);
  const leftScreenInner = buildRoundedPlate(
    -W + bez, 0, -H/2 + bez, H/2 - bez,
    rOuter - bez, 0.002, 0.002, rOuter - bez,
    0.002, false,
    (x, y) => [0.5 * (x - (-W + bez)) / (W - bez), 1 - (y - (-H/2 + bez)) / (H - 2 * bez)]
  );
  // Outer cover display on the back (-Z) of the left half (faces forward when folded closed).
  const leftBezelOuter = buildRoundedPlate(-W + B, 0, -H/2 + B, H/2 - B, rOuter - B, rHinge * 0.5, rHinge * 0.5, rOuter - B, -T - 0.0005, true);
  const outerHingeBez = 0.018;
  const leftScreenOuter = buildRoundedPlate(
    -W + bez, -outerHingeBez, -H/2 + bez, H/2 - bez,
    rOuter - bez, 0.010, 0.010, rOuter - bez,
    -T - 0.002, true,
    (x, y) => [(-outerHingeBez - x) / (W - bez - outerHingeBez), 1 - (y - (-H/2 + bez)) / (H - 2 * bez)]
  );
  // Front-facing punch-hole camera cutout in the top-right corner of the outer cover screen
  // (concentric with the outer top-right corner, matching the real iPhone Duo cover display).
  const outerScreenW = W - bez - outerHingeBez;
  const outerScreenH = H - 2 * bez;
  const outerCamX = (-W + bez) + outerScreenW * 0.103;
  const outerCamY = (H/2 - bez) - outerScreenH * 0.0705;
  const outerCamHole = buildDisc(outerCamX, outerCamY, -T - 0.0034, 0.025, true, 28);
  const outerCamLens = buildDisc(outerCamX, outerCamY, -T - 0.0044, 0.011, true, 24);

  // Right half: x in [0, W], straight hinge at x=0, generous curved outer corners at x=+W.
  const rightChassis = buildChassis(0, W, -H/2, H/2, rHinge, rOuter, rOuter, rHinge, T, B);
  const rightBezelFront = buildRoundedPlate(0, W - B, -H/2 + B, H/2 - B, rHinge * 0.5, rOuter - B, rOuter - B, rHinge * 0.5, 0.0005, false);
  const rightScreenInner = buildRoundedPlate(
    0, W - bez, -H/2 + bez, H/2 - bez,
    0.002, rOuter - bez, rOuter - bez, 0.002,
    0.002, false,
    (x, y) => [0.5 + 0.5 * (x / (W - bez)), 1 - (y - (-H/2 + bez)) / (H - 2 * bez)]
  );

  // Rear Night Sky glass + horizontal Air-style pill camera plateau (side-by-side dual 48MP lenses + flash + mic).
  const rightBackGlass = buildRoundedPlate(B, W - B, -H/2 + B, H/2 - B, rHinge * 0.5, rOuter - B, rOuter - B, rHinge * 0.5, -T - 0.0005, true);
  const platX0 = 0.09, platX1 = W - 0.09, platY0 = H/2 - 0.305, platY1 = H/2 - 0.075;
  const platR = (platY1 - platY0) * 0.48;
  const platH = 0.022;
  const camPlateauRim = buildChassis(platX0, platX1, platY0, platY1, platR, platR, platR, platR, platH, 0.005);
  const camPlateauFace = buildRoundedPlate(platX0 + 0.005, platX1 - 0.005, platY0 + 0.005, platY1 - 0.005, platR - 0.005, platR - 0.005, platR - 0.005, platR - 0.005, -T - platH - 0.0005, true);
  const platCY = (platY0 + platY1) * 0.5;
  // Side-by-side dual lenses toward the outer (+X, left when viewing back) side of the horizontal pill, flash & mic toward hinge.
  const lens1X = platX1 - 0.125, lens2X = platX1 - 0.325;
  const lens1Ring = buildDisc(lens1X, platCY, -T - platH - 0.002, 0.078, true);
  const lens1Glass = buildDisc(lens1X, platCY, -T - platH - 0.004, 0.056, true);
  const lens2Ring = buildDisc(lens2X, platCY, -T - platH - 0.002, 0.078, true);
  const lens2Glass = buildDisc(lens2X, platCY, -T - platH - 0.004, 0.056, true);
  const flashDot = buildDisc(platX0 + 0.145, platCY + 0.028, -T - platH - 0.002, 0.026, true);
  const micDot = buildDisc(platX0 + 0.145, platCY - 0.036, -T - platH - 0.002, 0.011, true);

  // Authentic iPhone Duo button placement:
  // - Volume Down / Volume Up on the TOP edge of the right half
  // - Touch ID Side button on the upper-right edge
  // - Flush Camera Control button on the lower-right edge
  const volDownBtn = buildChassis(0.32, 0.48, H/2 - 0.003, H/2 + 0.011, 0.004, 0.004, 0.004, 0.004, 0.018, 0.003);
  const volUpBtn = buildChassis(0.53, 0.69, H/2 - 0.003, H/2 + 0.011, 0.004, 0.004, 0.004, 0.004, 0.018, 0.003);
  const touchIdBtn = buildChassis(W - 0.003, W + 0.009, 0.16, 0.36, 0.004, 0.004, 0.004, 0.004, 0.022, 0.003);
  const camCtrlBtn = buildChassis(W - 0.002, W + 0.004, -0.34, -0.17, 0.004, 0.004, 0.004, 0.004, 0.020, 0.002);
  const hingeBarrel = buildCylinder(0, -T * 0.56, T * 0.48, H - 0.04, 22);

  // --- Textures (automatically adapts to prefers-color-scheme) ---
  function makeTexture() {
    const t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([12, 18, 42, 255]));
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    return t;
  }
  let loc, texInner, texOuter;
  let near = false; // The screens load once the stage comes near the viewport.
  let textureRequest = 0;
  const darkMQ = window.matchMedia("(prefers-color-scheme: dark)");

  function loadImage(tex, url, request) {
    const img = new Image();
    img.decoding = "async";
    img.onload = () => {
      // A newer theme or a restored context has asked for its own screens since.
      if (request !== textureRequest) return;
      gl.bindTexture(gl.TEXTURE_2D, tex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, img);
      needsDraw = true;
      schedule();
    };
    img.src = url;
  }
  function loadThemeTextures() {
    if (!near || !loc) return;
    const suffix = darkMQ.matches ? "dark" : "light";
    const request = ++textureRequest;
    loadImage(texInner, `/shots/duo-split-${suffix}.webp`, request);
    loadImage(texOuter, `/shots/duo-page-${suffix}.webp`, request);
  }
  if (darkMQ.addEventListener) darkMQ.addEventListener("change", loadThemeTextures);

  // --- Open / Closed posture & critically-damped fold animation ---
  // Progress p: 0 = Open (180 deg), 1 = Closed (0 deg).
  // Runs on real elapsed seconds so 60Hz and 120Hz ProMotion screens animate identically.
  let poseName = "open";
  let p = 0;
  let targetP = 0;
  let velP = 0;
  let lastTime = 0;
  let needsDraw = true;
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");

  const buttons = [...stage.querySelectorAll("[data-duo-pose]")];
  const thumb = stage.querySelector(".duo3d-thumb");
  function setPose(name) {
    if (name !== "open" && name !== "closed") return;
    poseName = name;
    targetP = name === "closed" ? 1 : 0;
    buttons.forEach((btn, i) => {
      const active = btn.dataset.duoPose === name;
      btn.setAttribute("aria-pressed", active ? "true" : "false");
      if (active && thumb) thumb.style.setProperty("--idx", String(i));
    });
    if (reducedMotion.matches) {
      p = targetP;
      velP = 0;
    }
    lastTime = 0;
    needsDraw = true;
    schedule();
  }
  buttons.forEach((btn) => btn.addEventListener("click", () => setPose(btn.dataset.duoPose)));
  canvas.addEventListener("click", () => setPose(poseName === "open" ? "closed" : "open"));

  // --- Draw helper ---
  function drawMesh(mesh, model, vp, opts) {
    const mvp = m4.mul(vp, model);
    gl.uniformMatrix4fv(loc.uMVP, false, mvp);
    gl.uniformMatrix4fv(loc.uModel, false, model);
    gl.uniformMatrix3fv(loc.uNormMat, false, m4.normalMat3(model));
    gl.uniform3fv(loc.uColor, opts.color || [0.5, 0.55, 0.65]);
    gl.uniform1f(loc.uMetal, opts.metal ?? 0.5);
    gl.uniform1f(loc.uRough, opts.rough ?? 0.3);
    gl.uniform1f(loc.uUseTex, opts.tex ? 1 : 0);
    gl.uniform1f(loc.uCreaseAO, opts.creaseAO || 0);
    gl.uniform1f(loc.uCreaseSide, opts.creaseSide || 0);
    if (opts.tex) {
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, opts.tex);
      gl.uniform1i(loc.uTex, 0);
    }
    gl.bindBuffer(gl.ARRAY_BUFFER, mesh.pb);
    gl.enableVertexAttribArray(loc.aPos);
    gl.vertexAttribPointer(loc.aPos, 3, gl.FLOAT, false, 0, 0);
    gl.bindBuffer(gl.ARRAY_BUFFER, mesh.nb);
    gl.enableVertexAttribArray(loc.aNorm);
    gl.vertexAttribPointer(loc.aNorm, 3, gl.FLOAT, false, 0, 0);
    gl.bindBuffer(gl.ARRAY_BUFFER, mesh.ub);
    gl.enableVertexAttribArray(loc.aUV);
    gl.vertexAttribPointer(loc.aUV, 2, gl.FLOAT, false, 0, 0);
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, mesh.ib);
    gl.drawElements(gl.TRIANGLES, mesh.count, gl.UNSIGNED_SHORT, 0);
  }

  function resize() {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const w = Math.max(1, Math.round(canvas.clientWidth * dpr));
    const h = Math.max(1, Math.round(canvas.clientHeight * dpr));
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
      needsDraw = true;
    }
    gl.viewport(0, 0, w, h);
  }

  let rafId = 0;
  function render(now) {
    rafId = 0;
    resize();

    const dt = lastTime ? Math.min((now - lastTime) / 1000, 0.05) : 1 / 60;
    lastTime = now || performance.now();

    // Critically damped spring (zero overshoot so halves never clip) running on real dt.
    if (reducedMotion.matches) {
      p = targetP;
      velP = 0;
    } else {
      const omega = 6.8;
      const accel = omega * omega * (targetP - p) - 2 * omega * velP;
      velP += accel * dt;
      p += velP * dt;
      if (p <= 0) { p = 0; if (velP < 0) velP = 0; }
      if (p >= 1) { p = 1; if (velP > 0) velP = 0; }
    }

    const moving = Math.abs(targetP - p) > 0.0005 || Math.abs(velP) > 0.0005;
    if (!moving) {
      p = targetP;
      velP = 0;
      lastTime = 0;
    }

    // Choreographed camera arc: tilts smoothly through a 3/4 book angle mid-fold to show off
    // the hinge, flat titanium thickness, and sweeping screen, then settles cleanly into hero framing.
    const arc = Math.sin(p * Math.PI);
    const fold = (1 - p) * Math.PI;
    const yaw = (-0.08 * (1 - p) + -0.16 * p) - 0.36 * arc;
    const pitch = (0.045 * (1 - p) + 0.055 * p) + 0.13 * arc;
    const zoom = (3.10 * (1 - p) + 2.70 * p) + 0.22 * arc;

    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.enable(gl.DEPTH_TEST);
    gl.depthFunc(gl.LEQUAL);

    const aspect = canvas.width / Math.max(1, canvas.height);
    // Keep the full unfolded Duo comfortably framed on narrow portrait phones too.
    const fit = aspect < 1.25 ? (1.25 / aspect) * 0.92 : 1.0;
    const camZ = zoom * fit;
    const proj = m4.persp(0.62, aspect, 0.1, 30);
    const view = m4.trans(0, 0, -camZ);
    const vp = m4.mul(proj, view);
    gl.uniform3fv(loc.uCamPos, [0, 0, camZ]);

    // Fold progress: 0 = open (180deg), 1 = closed (0deg).
    const closedFrac = p;
    // Left wing swings forward from 0 -> +PI around the hinge (x=0).
    // Center the whole device horizontally as it folds: unfolded center=0, folded center=+W/2 -> shift by -W/2 * closedFrac.
    const centerShift = -W * 0.5 * closedFrac;
    const root = m4.mul(
      m4.mul(m4.rotX(pitch), m4.rotY(yaw)),
      m4.trans(centerShift, 0, closedFrac * T * 0.5)
    );

    // Subtle crease gap widens slightly at closed to prevent z-contact between inner OLED sheets.
    const leftAngle = Math.PI - fold; // 0 (open) -> PI (folded over right half)
    const leftModel = m4.mul(root, m4.mul(m4.trans(0, 0, closedFrac * 0.005), m4.rotY(leftAngle)));
    const rightModel = m4.mul(root, m4.trans(0, 0, -closedFrac * 0.005));

    // Night Sky colorway: mirror-polished dark graphite titanium + deep muted charcoal rear glass.
    const titanium = { color: [0.16, 0.17, 0.20], metal: 0.96, rough: 0.14 };
    const oledBezel = { color: [0.022, 0.024, 0.030], metal: 0.12, rough: 0.18 };
    const backGlass = { color: [0.075, 0.082, 0.105], metal: 0.35, rough: 0.24 };
    const plateauMat = { color: [0.06, 0.066, 0.086], metal: 0.52, rough: 0.18 };
    const camRing = { color: [0.24, 0.26, 0.30], metal: 0.96, rough: 0.14 };
    const lensGlass = { color: [0.015, 0.018, 0.028], metal: 0.9, rough: 0.06 };
    const flashMat = { color: [0.94, 0.92, 0.84], metal: 0.18, rough: 0.25 };
    const micMat = { color: [0.02, 0.02, 0.025], metal: 0.1, rough: 0.5 };
    const camCtrlMat = { color: [0.06, 0.065, 0.08], metal: 0.72, rough: 0.12 };

    // Hinge barrel bridges the stacked spine cleanly when folded while staying recessed behind the unfolded screen.
    const hingeModel = m4.mul(root, m4.trans(-closedFrac * 0.010, 0, closedFrac * T * 0.56));
    drawMesh(hingeBarrel, hingeModel, vp, titanium);

    // Right half (inner right split pane + Night Sky rear glass + horizontal camera plateau + top volume & side Touch ID / Camera Control).
    drawMesh(rightChassis, rightModel, vp, titanium);
    drawMesh(rightBezelFront, rightModel, vp, oledBezel);
    drawMesh(rightScreenInner, rightModel, vp, { tex: texInner, creaseAO: closedFrac, creaseSide: 1 });
    drawMesh(rightBackGlass, rightModel, vp, backGlass);
    drawMesh(camPlateauRim, m4.mul(rightModel, m4.trans(0, 0, -T)), vp, plateauMat);
    drawMesh(camPlateauFace, rightModel, vp, plateauMat);
    drawMesh(lens1Ring, rightModel, vp, camRing);
    drawMesh(lens1Glass, rightModel, vp, lensGlass);
    drawMesh(lens2Ring, rightModel, vp, camRing);
    drawMesh(lens2Glass, rightModel, vp, lensGlass);
    drawMesh(flashDot, rightModel, vp, flashMat);
    drawMesh(micDot, rightModel, vp, micMat);
    drawMesh(volDownBtn, m4.mul(rightModel, m4.trans(0, 0, -T * 0.32)), vp, titanium);
    drawMesh(volUpBtn, m4.mul(rightModel, m4.trans(0, 0, -T * 0.32)), vp, titanium);
    drawMesh(touchIdBtn, m4.mul(rightModel, m4.trans(0, 0, -T * 0.28)), vp, titanium);
    drawMesh(camCtrlBtn, m4.mul(rightModel, m4.trans(0, 0, -T * 0.30)), vp, camCtrlMat);

    // Left half (inner left split pane + outer cover display + front punch-hole camera on its back face).
    const frontCutoutMat = { color: [0.008, 0.009, 0.012], metal: 0.08, rough: 0.16 };
    const frontLensMat = { color: [0.032, 0.044, 0.082], metal: 0.94, rough: 0.05 };
    drawMesh(leftChassis, leftModel, vp, titanium);
    drawMesh(leftBezelFront, leftModel, vp, oledBezel);
    drawMesh(leftScreenInner, leftModel, vp, { tex: texInner, creaseAO: closedFrac, creaseSide: -1 });
    drawMesh(leftBezelOuter, leftModel, vp, oledBezel);
    drawMesh(leftScreenOuter, leftModel, vp, { tex: texOuter });
    drawMesh(outerCamHole, leftModel, vp, frontCutoutMat);
    drawMesh(outerCamLens, leftModel, vp, frontLensMat);

    needsDraw = false;
    if (moving) schedule();
  }

  function schedule() {
    if (loc && !rafId) rafId = requestAnimationFrame(render);
  }

  // Everything the context owns, made at the start and again after the browser restores a lost context. Without it the
  // stage keeps its static picture.
  function start() {
    const prog = link();
    if (!prog) return;
    gl.useProgram(prog);
    loc = locate(prog);
    meshes.forEach(upload);
    texInner = makeTexture();
    texOuter = makeTexture();
    stage.classList.add("has-webgl");
    loadThemeTextures();
    schedule();
  }
  // Mobile Safari drops contexts in background tabs. Preventing the default lets the browser restore this one.
  canvas.addEventListener("webglcontextlost", (event) => {
    event.preventDefault();
    stage.classList.remove("has-webgl");
    cancelAnimationFrame(rafId);
    rafId = 0;
    lastTime = 0;
    loc = null;
    textureRequest++;
  });
  canvas.addEventListener("webglcontextrestored", start);
  window.addEventListener("resize", () => { needsDraw = true; schedule(); });
  new IntersectionObserver((entries, observer) => {
    if (!entries.some((entry) => entry.isIntersecting)) return;
    observer.disconnect();
    near = true;
    loadThemeTextures();
  }, { rootMargin: "600px 0px" }).observe(stage);
  setPose("open");
  start();
})();
