// Playable self-hosted Xenon Ion Zapper mini-game for xenonbrowser.com 404 and 500 pages.
// Zero cookies, zero storage, zero network requests.
(() => {
  const initGame = (root) => {
  const canvas = root.querySelector("canvas");
  if (!canvas) return;
  const ctx = canvas.getContext("2d");
  if (!ctx) return;

  const mode = root.dataset.errorGame === "500" ? "500" : "404";
  const primaryVal = root.querySelector("[data-game-primary]");
  const secondaryVal = root.querySelector("[data-game-secondary]");
  const bestVal = root.querySelector("[data-game-best]");
  const status = root.querySelector("[role=status]");
  const resetBtn = root.querySelector("[data-game-reset]");
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

  const LABELS_404 = [
    { text: "COOKIE WALL", color: "#ff9ec4", glow: "rgb(255 132 184 / 0.35)" },
    { text: "TRACKER.JS", color: "#ffb88c", glow: "rgb(255 168 112 / 0.35)" },
    { text: "AD PIXEL", color: "#c2a8ff", glow: "rgb(164 132 255 / 0.35)" },
    { text: "POPUP", color: "#ffd88a", glow: "rgb(255 204 102 / 0.35)" },
    { text: "404", color: "#99d4ff", glow: "rgb(112 196 255 / 0.35)" },
    { text: "BEACON", color: "#ff9eb2", glow: "rgb(255 130 158 / 0.35)" },
  ];

  const LABELS_500 = [
    { text: "500", color: "#ff9b8c", glow: "rgb(255 128 108 / 0.38)" },
    { text: "502", color: "#ffb88c", glow: "rgb(255 166 112 / 0.35)" },
    { text: "503", color: "#ffd68a", glow: "rgb(255 202 104 / 0.35)" },
    { text: "504", color: "#c2a8ff", glow: "rgb(164 132 255 / 0.35)" },
    { text: "TIMEOUT", color: "#ff9ec4", glow: "rgb(255 132 184 / 0.35)" },
    { text: "OVERHEAT", color: "#ff8c9e", glow: "rgb(255 112 136 / 0.38)" },
  ];

  const XE_BONUS = { text: "Xe-54", color: "#e6f8ff", glow: "rgb(122 224 255 / 0.7)", bonus: true };
  const palette = mode === "500" ? LABELS_500 : LABELS_404;

  let width = 640;
  let height = 300;
  let dpr = 1;
  let onScreen = false;
  let played = false;
  let rafId = 0;
  let lastTime = 0;
  let elapsed = 0;

  let score = 0;
  let streak = 0;
  let best = 0;
  let heat = 500; // cools down from 500 -> 200 in 500 mode
  let cycles = 0;
  let celebration = 0;
  let hasFired = false;
  let spawnCount = 0;
  let spawnTimer = 0;
  let recoil = 0;
  let shake = 0;
  let firing = false;
  let fireCooldown = 0;

  const aim = { x: 320, y: 120, angle: -Math.PI / 2, active: false };
  const keys = { left: false, right: false };

  let targets = [];
  let bolts = [];
  let beams = [];
  let particles = [];
  let rings = [];
  let popups = [];
  let stars = [];

  function emitterPos() {
    return { x: width * 0.5, y: height - 42 };
  }

  function seedStars() {
    const count = Math.max(26, Math.round((width * height) / 7200));
    stars = Array.from({ length: count }, () => ({
      x: Math.random() * width,
      y: Math.random() * height,
      r: 0.6 + Math.random() * 1.4,
      a: 0.18 + Math.random() * 0.52,
      p: Math.random() * Math.PI * 2,
      violet: Math.random() < 0.25,
    }));
  }

  function resize() {
    const rect = canvas.getBoundingClientRect();
    if (!rect.width || !rect.height) return;
    width = Math.round(rect.width);
    height = Math.round(rect.height);
    dpr = Math.min(window.devicePixelRatio || 1, 2);
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    if (!aim.active) {
      aim.x = width * 0.5;
      aim.y = height * 0.38;
    }
    seedStars();
  }

  function updateHud() {
    if (mode === "500") {
      if (primaryVal) primaryVal.textContent = heat <= 200 ? "200 OK" : String(Math.round(heat));
      if (secondaryVal) secondaryVal.textContent = String(score);
      if (bestVal) bestVal.textContent = String(cycles);
    } else {
      if (primaryVal) primaryVal.textContent = String(score);
      if (secondaryVal) secondaryVal.textContent = `${streak}x`;
      if (bestVal) bestVal.textContent = String(best);
    }
  }

  function measureTarget(label) {
    ctx.font = '600 11px ui-monospace, SFMono-Regular, Menlo, monospace';
    const textW = ctx.measureText(label.text).width;
    const w = label.bonus ? 54 : Math.max(66, Math.ceil(textW + 24));
    const h = label.bonus ? 54 : 30;
    return { w, h };
  }

  function spawnTarget(initial = false, laneIndex = 0, laneCount = 1) {
    spawnCount += 1;
    const isBonus = !initial && spawnCount % 8 === 0;
    const spec = isBonus
      ? XE_BONUS
      : initial
        ? palette[laneIndex % palette.length]
        : palette[Math.floor(Math.random() * palette.length)];
    const { w, h } = measureTarget(spec);
    const fromLeft = initial ? laneIndex % 2 === 0 : Math.random() < 0.5;
    const speedScale = reducedMotion.matches ? 0.35 : 1;
    const baseSpeed = (isBonus ? 58 : 34 + Math.random() * 34) * speedScale;
    const yMin = 30 + h * 0.5;
    const yMax = Math.max(yMin + 24, height - 104);
    let x;
    let y;
    if (initial) {
      if (width < 480) {
        // Stagger across distinct vertical rows on compact screens so chips never touch.
        const cols = [0.3, 0.7, 0.36];
        x = Math.max(w * 0.5 + 12, Math.min(width - w * 0.5 - 12, width * cols[laneIndex % cols.length]));
        const band = (yMax - yMin) / Math.max(1, laneCount);
        y = yMin + band * (laneIndex + 0.5);
      } else {
        const span = Math.max(40, width - 120);
        const stepX = span / Math.max(1, laneCount);
        x = 60 + stepX * (laneIndex + 0.5) + (Math.random() - 0.5) * Math.min(24, stepX * 0.22);
        const band = (yMax - yMin) / Math.max(1, laneCount);
        const row = (laneIndex * 2) % Math.max(1, laneCount);
        y = yMin + band * (row + 0.5);
      }
    } else {
      x = fromLeft ? -w * 0.6 : width + w * 0.6;
      y = yMin + Math.random() * (yMax - yMin);
    }
    const vx = (fromLeft ? 1 : -1) * baseSpeed;
    const vy = (Math.random() - 0.5) * 14 * speedScale;

    targets.push({
      x,
      y,
      w,
      h,
      vx,
      vy,
      bobPhase: Math.random() * Math.PI * 2,
      bobAmp: reducedMotion.matches ? 0 : (isBonus ? 10 : 6 + Math.random() * 6),
      spec,
      born: elapsed,
    });
  }

  function burstParticles(x, y, color, count) {
    const n = reducedMotion.matches ? Math.min(6, count) : count;
    for (let i = 0; i < n; i++) {
      const a = (Math.PI * 2 * i) / n + (Math.random() - 0.5) * 0.45;
      const sp = (48 + Math.random() * 140) * (reducedMotion.matches ? 0.45 : 1);
      particles.push({
        x,
        y,
        vx: Math.cos(a) * sp,
        vy: Math.sin(a) * sp,
        r: 1.5 + Math.random() * 2.4,
        life: 0.42 + Math.random() * 0.34,
        maxLife: 0.76,
        color: i % 3 === 0 ? "#e8f8ff" : color,
      });
    }
  }

  function addPopup(x, y, text, color = "#ccebff") {
    popups.push({ x, y, text, color, life: 0.85, maxLife: 0.85 });
  }

  function hitTarget(target, index, fromNova = false) {
    targets.splice(index, 1);
    score += 1;
    streak += 1;
    if (score > best) best = score;

    const { x, spec } = target;
    const y = targetDisplayY(target);
    burstParticles(x, y, spec.color, spec.bonus ? 26 : 15);
    rings.push({ x, y, r: 8, maxR: spec.bonus ? Math.max(width, height) * 0.55 : 46, life: spec.bonus ? 0.65 : 0.36, maxLife: spec.bonus ? 0.65 : 0.36, color: spec.color });

    if (!reducedMotion.matches) {
      shake = Math.min(7, shake + (spec.bonus ? 5.5 : 2.2));
    }

    if (mode === "500") {
      if (heat > 200) {
        const drop = spec.bonus ? 60 : 25;
        heat = Math.max(200, heat - drop);
        addPopup(x, y - 6, spec.bonus ? "Xe-54 -60°" : `-${drop}°`, spec.color);
        if (heat === 200) {
          cycles += 1;
          celebration = 2.4;
          status.textContent = "Core cooled to 200 OK";
          const e = emitterPos();
          rings.push({ x: e.x, y: e.y, r: 16, maxR: Math.max(width, height) * 0.75, life: 0.8, maxLife: 0.8, color: "#99d4ff" });
          burstParticles(width * 0.5, height * 0.45, "#99d4ff", 32);
        }
      } else {
        addPopup(x, y - 6, "+1", spec.color);
      }
    } else {
      const label = spec.bonus ? "Xe-54 NOVA!" : streak >= 3 ? `${streak}x` : "+1";
      addPopup(x, y - 6, label, spec.color);
      if (score % 10 === 0) status.textContent = `${score} trackers blocked`;
    }

    // Xe-54 bonus orb triggers a plasma shockwave clearing all other targets on screen.
    if (spec.bonus && !fromNova) {
      for (let i = targets.length - 1; i >= 0; i--) {
        hitTarget(targets[i], i, true);
      }
    }
    updateHud();
  }

  function reheat() {
    heat = 500;
    status.textContent = "";
  }

  // Targets bob around their path. Drawing and hit testing share where they appear.
  function targetDisplayY(t) {
    return t.y + Math.sin(elapsed * 2.2 + t.bobPhase) * t.bobAmp;
  }

  function findTargetAt(x, y, pad = 14) {
    for (let i = targets.length - 1; i >= 0; i--) {
      const t = targets[i];
      const displayY = targetDisplayY(t);
      if (
        x >= t.x - t.w * 0.5 - pad &&
        x <= t.x + t.w * 0.5 + pad &&
        y >= displayY - t.h * 0.5 - pad &&
        y <= displayY + t.h * 0.5 + pad
      ) {
        return i;
      }
    }
    return -1;
  }

  function fireAt(tx, ty) {
    hasFired = true;
    if (mode === "500" && heat <= 200 && celebration <= 0) {
      reheat();
    }
    const e = emitterPos();
    const dx = tx - e.x;
    const dy = ty - e.y;
    const dist = Math.hypot(dx, dy) || 1;
    aim.x = tx;
    aim.y = ty;
    aim.angle = Math.atan2(dy, dx);
    aim.active = true;
    recoil = 1;

    // Direct tap/click on a target fires an instant precision ion beam for snappy touch feel.
    const directIdx = findTargetAt(tx, ty, 16);
    if (directIdx !== -1) {
      const t = targets[directIdx];
      beams.push({ x1: e.x, y1: e.y, x2: t.x, y2: targetDisplayY(t), life: 0.22, maxLife: 0.22 });
      hitTarget(t, directIdx);
      return;
    }

    // Otherwise fire a fast plasma bolt along the aimed vector.
    const speed = 640;
    bolts.push({
      x: e.x + (dx / dist) * 18,
      y: e.y + (dy / dist) * 18,
      vx: (dx / dist) * speed,
      vy: (dy / dist) * speed,
      life: 1.2,
    });
  }

  function resetGame() {
    score = 0;
    streak = 0;
    reheat();
    cycles = 0;
    celebration = 0;
    spawnCount = 0;
    targets = [];
    bolts = [];
    beams = [];
    particles = [];
    rings = [];
    popups = [];
    const initialCount = width < 480 ? 3 : 4;
    for (let i = 0; i < initialCount; i++) spawnTarget(true, i, initialCount);
    updateHud();
  }

  function pointerCoords(event) {
    const rect = canvas.getBoundingClientRect();
    return {
      x: event.clientX - rect.left,
      y: event.clientY - rect.top,
    };
  }

  canvas.addEventListener("pointerdown", (event) => {
    const p = pointerCoords(event);
    firing = true;
    fireCooldown = 0.17;
    fireAt(p.x, p.y);
    play();
  });
  canvas.addEventListener("pointermove", (event) => {
    const p = pointerCoords(event);
    const e = emitterPos();
    aim.x = p.x;
    aim.y = p.y;
    aim.angle = Math.atan2(p.y - e.y, p.x - e.x);
    aim.active = true;
  });
  window.addEventListener("pointerup", () => { firing = false; });
  window.addEventListener("pointercancel", () => { firing = false; });
  canvas.addEventListener("pointerleave", () => { firing = false; });

  canvas.addEventListener("keydown", (event) => {
    if (event.key === "ArrowLeft" || event.key === "a") {
      keys.left = true;
      event.preventDefault();
    } else if (event.key === "ArrowRight" || event.key === "d") {
      keys.right = true;
      event.preventDefault();
    } else if (event.key === " " || event.key === "Enter") {
      event.preventDefault();
      const e = emitterPos();
      fireAt(e.x + Math.cos(aim.angle) * 220, e.y + Math.sin(aim.angle) * 220);
    } else {
      return;
    }
    play();
  });
  canvas.addEventListener("keyup", (event) => {
    if (event.key === "ArrowLeft" || event.key === "a") keys.left = false;
    if (event.key === "ArrowRight" || event.key === "d") keys.right = false;
  });

  if (resetBtn) {
    resetBtn.addEventListener("click", () => {
      resetGame();
      render();
      canvas.focus({ preventScroll: true });
    });
  }

  function drawRoundedRect(x, y, w, h, r) {
    ctx.beginPath();
    ctx.roundRect(x, y, w, h, r);
  }

  function drawEmitter(x, y) {
    ctx.save();
    ctx.translate(x, y);

    // Subtle aim reticle ray while active
    const glow = ctx.createRadialGradient(0, 0, 2, 0, 0, 34);
    glow.addColorStop(0, "rgb(142 224 255 / 0.42)");
    glow.addColorStop(0.55, "rgb(139 107 255 / 0.16)");
    glow.addColorStop(1, "rgb(139 107 255 / 0)");
    ctx.fillStyle = glow;
    ctx.beginPath();
    ctx.arc(0, 0, 34, 0, Math.PI * 2);
    ctx.fill();

    // Rotate emitter toward pointer; recoil slightly on fire
    const kick = reducedMotion.matches ? 0 : recoil * 4;
    ctx.rotate(aim.angle + Math.PI / 2);
    ctx.translate(0, kick);

    // Sculpted 4-pointed faceted Xenon X emitter
    const arm = 16;
    const pinch = 4.2;
    ctx.beginPath();
    ctx.moveTo(0, -arm);
    ctx.quadraticCurveTo(pinch * 0.4, -pinch, arm * 0.82, 0);
    ctx.quadraticCurveTo(pinch, pinch * 0.4, 0, arm * 0.72);
    ctx.quadraticCurveTo(-pinch, pinch * 0.4, -arm * 0.82, 0);
    ctx.quadraticCurveTo(-pinch * 0.4, -pinch, 0, -arm);
    ctx.closePath();

    const grad = ctx.createLinearGradient(0, -arm, 0, arm);
    grad.addColorStop(0, "#ffffff");
    grad.addColorStop(0.55, "#a6dcff");
    grad.addColorStop(1, "#629ef5");
    ctx.fillStyle = grad;
    ctx.shadowColor = "rgb(112 208 255 / 0.75)";
    ctx.shadowBlur = 14;
    ctx.fill();

    // Forward muzzle glint
    ctx.shadowBlur = 0;
    ctx.fillStyle = "#ffffff";
    ctx.beginPath();
    ctx.arc(0, -arm - 2, 2.2, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  }

  function drawTarget(t) {
    ctx.save();
    ctx.translate(t.x, targetDisplayY(t));

    if (t.spec.bonus) {
      // Glowing Element 54 (Xe) orb
      const r = t.w * 0.44;
      const g = ctx.createRadialGradient(0, 0, 3, 0, 0, r * 1.45);
      g.addColorStop(0, "rgb(186 242 255 / 0.55)");
      g.addColorStop(0.55, "rgb(114 198 255 / 0.22)");
      g.addColorStop(1, "rgb(114 198 255 / 0)");
      ctx.fillStyle = g;
      ctx.beginPath();
      ctx.arc(0, 0, r * 1.45, 0, Math.PI * 2);
      ctx.fill();

      ctx.fillStyle = "rgb(14 34 86 / 0.84)";
      ctx.strokeStyle = "rgb(176 234 255 / 0.85)";
      ctx.lineWidth = 1.5;
      ctx.beginPath();
      ctx.arc(0, 0, r, 0, Math.PI * 2);
      ctx.fill();
      ctx.stroke();

      ctx.fillStyle = "#ffffff";
      ctx.font = '600 11px Unbounded, system-ui, sans-serif';
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText("Xe", 0, -3);
      ctx.fillStyle = "#99d4ff";
      ctx.font = '600 8px ui-monospace, SFMono-Regular, Menlo, monospace';
      ctx.fillText("54", 0, 10);
      ctx.restore();
      return;
    }

    // Translucent glass chip target
    ctx.shadowColor = t.spec.glow;
    ctx.shadowBlur = 14;
    drawRoundedRect(-t.w * 0.5, -t.h * 0.5, t.w, t.h, 999);
    ctx.fillStyle = "rgb(14 26 68 / 0.82)";
    ctx.fill();
    ctx.shadowBlur = 0;
    ctx.strokeStyle = t.spec.color;
    ctx.globalAlpha = 0.72;
    ctx.lineWidth = 1.2;
    ctx.stroke();

    ctx.globalAlpha = 1;
    ctx.fillStyle = t.spec.color;
    ctx.font = '600 11px ui-monospace, SFMono-Regular, Menlo, monospace';
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(t.spec.text, 0, 0.5);
    ctx.restore();
  }

  function step(dt) {
    elapsed += dt;
    recoil = Math.max(0, recoil - dt * 6.5);
    shake = Math.max(0, shake - dt * 18);

    if (celebration > 0) {
      celebration = Math.max(0, celebration - dt);
      if (celebration === 0 && mode === "500" && heat <= 200) {
        reheat();
        updateHud();
      }
    }

    if (keys.left) aim.angle = Math.max(-Math.PI + 0.2, aim.angle - dt * 2.4);
    if (keys.right) aim.angle = Math.min(-0.2, aim.angle + dt * 2.4);

    if (firing) {
      fireCooldown -= dt;
      if (fireCooldown <= 0) {
        fireCooldown = 0.17;
        fireAt(aim.x, aim.y);
      }
    }

    // Keep 4-6 targets drifting in the starfield.
    const maxTargets = width < 480 ? 4 : 6;
    spawnTimer -= dt;
    if (targets.length < maxTargets && spawnTimer <= 0) {
      spawnTarget(false);
      spawnTimer = 0.55 + Math.random() * 0.65;
    }

    // Move targets
    for (let i = targets.length - 1; i >= 0; i--) {
      const t = targets[i];
      t.x += t.vx * dt;
      t.y += t.vy * dt;
      if (t.y < 24 + t.h * 0.5 || t.y > height - 74) t.vy *= -1;
      if ((t.vx > 0 && t.x > width + t.w) || (t.vx < 0 && t.x < -t.w)) {
        targets.splice(i, 1);
        if (hasFired && streak > 0) {
          streak = 0;
          updateHud();
        }
      }
    }

    // Move plasma bolts & test collisions
    for (let i = bolts.length - 1; i >= 0; i--) {
      const b = bolts[i];
      b.x += b.vx * dt;
      b.y += b.vy * dt;
      b.life -= dt;
      const hitIdx = findTargetAt(b.x, b.y, 10);
      if (hitIdx !== -1) {
        bolts.splice(i, 1);
        hitTarget(targets[hitIdx], hitIdx);
        continue;
      }
      if (b.life <= 0 || b.x < -20 || b.x > width + 20 || b.y < -20 || b.y > height + 20) {
        bolts.splice(i, 1);
      }
    }

    for (let i = beams.length - 1; i >= 0; i--) {
      beams[i].life -= dt;
      if (beams[i].life <= 0) beams.splice(i, 1);
    }

    // Drag of 0.94 per frame at 60 frames a second, whatever the display's rate.
    const drag = Math.pow(0.94, dt * 60);
    for (let i = particles.length - 1; i >= 0; i--) {
      const p = particles[i];
      p.x += p.vx * dt;
      p.y += p.vy * dt;
      p.vx *= drag;
      p.vy *= drag;
      p.life -= dt;
      if (p.life <= 0) particles.splice(i, 1);
    }

    for (let i = rings.length - 1; i >= 0; i--) {
      const r = rings[i];
      r.life -= dt;
      const progress = 1 - r.life / r.maxLife;
      r.r = 8 + (r.maxR - 8) * (1 - Math.pow(1 - progress, 3));
      if (r.life <= 0) rings.splice(i, 1);
    }

    for (let i = popups.length - 1; i >= 0; i--) {
      const p = popups[i];
      p.y -= 28 * dt;
      p.life -= dt;
      if (p.life <= 0) popups.splice(i, 1);
    }
  }

  function render() {
    ctx.clearRect(0, 0, width, height);

    ctx.save();
    if (shake > 0.1) {
      ctx.translate((Math.random() - 0.5) * shake, (Math.random() - 0.5) * shake);
    }

    // Subtle internal starfield shimmer
    for (const s of stars) {
      const twinkle = reducedMotion.matches ? 1 : 0.72 + 0.28 * Math.sin(elapsed * 1.6 + s.p);
      ctx.fillStyle = s.violet ? `rgb(176 148 255 / ${s.a * twinkle})` : `rgb(216 240 255 / ${s.a * twinkle})`;
      ctx.beginPath();
      ctx.arc(s.x, s.y, s.r, 0, Math.PI * 2);
      ctx.fill();
    }

    // Shockwave rings
    for (const r of rings) {
      const alpha = Math.max(0, r.life / r.maxLife) * 0.65;
      ctx.save();
      ctx.strokeStyle = r.color;
      ctx.globalAlpha = alpha;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(r.x, r.y, r.r, 0, Math.PI * 2);
      ctx.stroke();
      ctx.restore();
    }

    // Instant ion beams
    for (const b of beams) {
      const alpha = Math.max(0, b.life / b.maxLife);
      ctx.save();
      ctx.lineCap = "round";
      ctx.strokeStyle = `rgb(112 208 255 / ${alpha * 0.5})`;
      ctx.lineWidth = 7;
      ctx.beginPath();
      ctx.moveTo(b.x1, b.y1);
      ctx.lineTo(b.x2, b.y2);
      ctx.stroke();

      ctx.strokeStyle = `rgb(236 250 255 / ${alpha})`;
      ctx.lineWidth = 2.2;
      ctx.beginPath();
      ctx.moveTo(b.x1, b.y1);
      ctx.lineTo(b.x2, b.y2);
      ctx.stroke();
      ctx.restore();
    }

    // Flying plasma bolts
    for (const b of bolts) {
      ctx.save();
      ctx.strokeStyle = "#ccebff";
      ctx.shadowColor = "rgb(112 208 255 / 0.85)";
      ctx.shadowBlur = 10;
      ctx.lineCap = "round";
      ctx.lineWidth = 3;
      ctx.beginPath();
      ctx.moveTo(b.x, b.y);
      ctx.lineTo(b.x - b.vx * 0.025, b.y - b.vy * 0.025);
      ctx.stroke();
      ctx.restore();
    }

    // Targets
    for (const t of targets) drawTarget(t);

    // Particles
    for (const p of particles) {
      const alpha = Math.max(0, p.life / p.maxLife);
      ctx.save();
      ctx.globalAlpha = alpha;
      ctx.fillStyle = p.color;
      ctx.beginPath();
      ctx.arc(p.x, p.y, p.r, 0, Math.PI * 2);
      ctx.fill();
      ctx.restore();
    }

    // Floating score pops
    for (const p of popups) {
      const alpha = Math.max(0, p.life / p.maxLife);
      ctx.save();
      ctx.globalAlpha = alpha;
      ctx.fillStyle = p.color;
      ctx.font = '600 12px Unbounded, system-ui, sans-serif';
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(p.text, p.x, p.y);
      ctx.restore();
    }

    // Emitter
    const e = emitterPos();
    drawEmitter(e.x, e.y);

    // Subtle first-shot cue before interaction
    if (!hasFired) {
      ctx.save();
      ctx.fillStyle = "rgb(181 196 228 / 0.72)";
      const cueSize = width < 420 ? 11 : 12;
      ctx.font = `500 ${cueSize}px system-ui, -apple-system, BlinkMacSystemFont, sans-serif`;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      const cue = mode === "500"
        ? (width < 420 ? "Tap glitches to cool core to 200 OK" : "Tap or click glitches to cool the core to 200 OK")
        : (width < 420 ? "Tap to zap stray trackers" : "Tap or click to zap stray trackers");
      ctx.fillText(cue, width * 0.5, height - 13);
      ctx.restore();
    }

    // 500 -> 200 OK celebration overlay
    if (celebration > 0) {
      const alpha = Math.min(1, celebration * 1.4);
      ctx.save();
      ctx.globalAlpha = alpha;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillStyle = "#e8f8ff";
      ctx.shadowColor = "rgb(104 206 255 / 0.85)";
      ctx.shadowBlur = 20;
      ctx.font = '600 28px Unbounded, system-ui, sans-serif';
      ctx.fillText("200 OK", width * 0.5, height * 0.44);
      ctx.shadowBlur = 0;
      ctx.fillStyle = "#b5c4e4";
      ctx.font = '500 13px system-ui, -apple-system, sans-serif';
      ctx.fillText("At least in here.", width * 0.5, height * 0.44 + 28);
      ctx.restore();
    }

    ctx.restore();
  }

  function frame(now) {
    const dt = lastTime ? Math.min(0.05, (now - lastTime) / 1000) : 0.016;
    lastTime = now;
    step(dt);
    render();
    rafId = requestAnimationFrame(frame);
  }

  // Runs only where someone can see it, and under Reduce Motion only once they play.
  function updateLoop() {
    const run = onScreen && !document.hidden && (played || !reducedMotion.matches);
    if (run === Boolean(rafId)) return;
    cancelAnimationFrame(rafId);
    lastTime = 0;
    rafId = run ? requestAnimationFrame(frame) : 0;
  }

  function play() {
    played = true;
    updateLoop();
  }

  document.addEventListener("visibilitychange", updateLoop);
  reducedMotion.addEventListener("change", updateLoop);
  new IntersectionObserver((entries) => {
    onScreen = entries.at(-1).isIntersecting;
    updateLoop();
  }).observe(canvas);

  // Sizing the canvas clears it, so draw even while the loop is stopped. Until someone plays, the targets are placed
  // again too: Safari can run this script before the page has its layout.
  new ResizeObserver(() => {
    resize();
    if (!played) resetGame();
    render();
  }).observe(canvas);
  resize();
  resetGame();
  render();
  };

  document.querySelectorAll("[data-error-game]").forEach(initGame);
})();
