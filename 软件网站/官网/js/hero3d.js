import * as THREE from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";

/**
 * 官网 Hero 3D 展台 — EdgeDock 微缩台
 * 色值对齐 DESIGN.md：void/panel/ice/gold/violet/rose
 */

const C = {
  void: 0x090a0d,
  panel: 0x12151c,
  panel2: 0x181c26,
  desk: 0x0d1016,
  ink: 0xf0ede6,
  ice: 0x5ac8fa,
  gold: 0xe5b84b,
  violet: 0x9b8cff,
  rose: 0xff6b8a,
  chrome: 0x2a303c,
  bezel: 0x1a1e28,
};

const canvas = document.getElementById("hero3d");
if (!canvas) {
  // hero3d canvas not on this page
} else {
  boot(canvas);
}

function boot(canvas) {
  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const renderer = new THREE.WebGLRenderer({
    canvas,
    antialias: true,
    alpha: true,
    powerPreference: "high-performance",
  });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.ACESFilmicToneMapping;
  renderer.toneMappingExposure = 1.05;

  const scene = new THREE.Scene();
  scene.fog = new THREE.FogExp2(C.void, 0.045);

  const camera = new THREE.PerspectiveCamera(34, 1, 0.1, 80);
  camera.position.set(1.35, 0.85, 2.85);

  const controls = new OrbitControls(camera, canvas);
  controls.enableDamping = true;
  controls.dampingFactor = 0.06;
  controls.enablePan = false;
  controls.minDistance = 2.2;
  controls.maxDistance = 5.5;
  controls.minPolarAngle = 0.55;
  controls.maxPolarAngle = 1.35;
  controls.target.set(0, 0.15, 0);
  controls.update();

  // lights — brighter studio for dark scene
  scene.add(new THREE.AmbientLight(0x8a9ab0, 0.85));
  const key = new THREE.DirectionalLight(0xffffff, 2.2);
  key.position.set(2.5, 4.5, 3.5);
  scene.add(key);
  const fill = new THREE.DirectionalLight(C.ice, 0.75);
  fill.position.set(-3.5, 1.2, 2.5);
  scene.add(fill);
  const rim = new THREE.DirectionalLight(C.gold, 0.55);
  rim.position.set(-1.2, 1.8, -3.5);
  scene.add(rim);
  const front = new THREE.DirectionalLight(0xdde8ff, 0.4);
  front.position.set(0.2, 0.6, 4);
  scene.add(front);

  // ── materials ──
  const matBody = new THREE.MeshStandardMaterial({
    color: C.bezel,
    metalness: 0.7,
    roughness: 0.35,
  });
  const matStand = new THREE.MeshStandardMaterial({
    color: C.chrome,
    metalness: 0.9,
    roughness: 0.25,
  });
  const matBase = new THREE.MeshStandardMaterial({
    color: C.panel,
    metalness: 0.6,
    roughness: 0.4,
  });
  const matDesk = new THREE.MeshStandardMaterial({
    color: C.desk,
    metalness: 0.1,
    roughness: 0.9,
  });

  function winMaterial(colorHex, emissive = 0.35) {
    return new THREE.MeshStandardMaterial({
      color: 0x1a2030,
      metalness: 0.2,
      roughness: 0.55,
      emissive: colorHex,
      emissiveIntensity: emissive,
    });
  }

  // ── monitor group ──
  const rig = new THREE.Group();
  scene.add(rig);

  // display outer
  const bezel = new THREE.Mesh(new THREE.BoxGeometry(2.4, 1.5, 0.08), matBody);
  bezel.position.y = 0.55;
  rig.add(bezel);

  // screen plane (desktop)
  const screenMat = new THREE.MeshStandardMaterial({
    color: 0x121820,
    metalness: 0.25,
    roughness: 0.65,
    emissive: 0x0e1a28,
    emissiveIntensity: 1.1,
  });
  const screen = new THREE.Mesh(new THREE.PlaneGeometry(2.2, 1.32), screenMat);
  screen.position.set(0, 0.55, 0.045);
  rig.add(screen);

  // menu bar strip
  const menuBar = new THREE.Mesh(
    new THREE.PlaneGeometry(2.2, 0.06),
    new THREE.MeshStandardMaterial({
      color: 0x1c2230,
      emissive: 0x152030,
      emissiveIntensity: 0.4,
      metalness: 0.2,
      roughness: 0.6,
    })
  );
  menuBar.position.set(0, 1.18, 0.046);
  rig.add(menuBar);

  // stand
  const neck = new THREE.Mesh(new THREE.BoxGeometry(0.18, 0.45, 0.12), matStand);
  neck.position.set(0, -0.35, 0);
  rig.add(neck);
  const foot = new THREE.Mesh(new THREE.CylinderGeometry(0.42, 0.48, 0.05, 48), matBase);
  foot.position.set(0, -0.58, 0.05);
  rig.add(foot);

  // soft glow disc under monitor
  const glow = new THREE.Mesh(
    new THREE.CircleGeometry(1.2, 48),
    new THREE.MeshBasicMaterial({
      color: C.ice,
      transparent: true,
      opacity: 0.06,
      depthWrite: false,
    })
  );
  glow.rotation.x = -Math.PI / 2;
  glow.position.y = -0.61;
  rig.add(glow);

  // desk plane
  const desk = new THREE.Mesh(new THREE.CircleGeometry(3.5, 64), matDesk);
  desk.rotation.x = -Math.PI / 2;
  desk.position.y = -0.62;
  scene.add(desk);

  // ── windows on screen (2D cards in 3D space, slightly in front of screen) ──
  const Z = 0.055;
  const WIN_W = 0.78;
  const WIN_H = 0.52;

  function makeWindow(name, accent, x, y, w = WIN_W, h = WIN_H) {
    const g = new THREE.Group();
    const body = new THREE.Mesh(
      new THREE.BoxGeometry(w, h, 0.03),
      new THREE.MeshStandardMaterial({
        color: 0x1a2230,
        metalness: 0.12,
        roughness: 0.55,
        emissive: 0x0a1018,
        emissiveIntensity: 0.4,
      })
    );
    g.add(body);

    // title bar
    const bar = new THREE.Mesh(
      new THREE.PlaneGeometry(w, 0.08),
      new THREE.MeshStandardMaterial({
        color: 0x252e40,
        emissive: accent,
        emissiveIntensity: 0.28,
        metalness: 0.15,
        roughness: 0.45,
      })
    );
    bar.position.set(0, h / 2 - 0.045, 0.017);
    g.add(bar);

    // accent stripe (session color)
    const stripe = new THREE.Mesh(
      new THREE.PlaneGeometry(0.05, h - 0.12),
      new THREE.MeshStandardMaterial({
        color: accent,
        emissive: accent,
        emissiveIntensity: 1.2,
      })
    );
    stripe.position.set(-w / 2 + 0.035, -0.02, 0.017);
    g.add(stripe);

    // content skeleton lines
    for (let i = 0; i < 3; i++) {
      const line = new THREE.Mesh(
        new THREE.PlaneGeometry(w * (0.58 - i * 0.12), 0.03),
        new THREE.MeshStandardMaterial({
          color: 0x3a4860,
          emissive: 0x243044,
          emissiveIntensity: 0.7,
        })
      );
      line.position.set(-w * 0.02, 0.1 - i * 0.09, 0.017);
      g.add(line);
    }

    g.position.set(x, y, Z);
    g.userData = {
      name,
      accent,
      home: new THREE.Vector3(x, y, Z),
      docked: false,
      pin: 0,
    };
    return g;
  }

  const winSafari = makeWindow("Safari", C.ice, 0.2, 0.52);
  const winNotes = makeWindow("备忘录", C.violet, -0.5, 0.28, 0.6, 0.42);
  const winTerm = makeWindow("终端", C.gold, 0.55, 0.18, 0.52, 0.36);
  const windows = [winSafari, winNotes, winTerm];
  windows.forEach((w) => rig.add(w));

  // ── EdgeDock left strip (on screen left edge) ──
  const stripMat = new THREE.MeshStandardMaterial({
    color: C.panel2,
    emissive: C.ice,
    emissiveIntensity: 0.15,
    metalness: 0.4,
    roughness: 0.4,
  });
  const strip = new THREE.Mesh(new THREE.BoxGeometry(0.04, 1.15, 0.03), stripMat);
  strip.position.set(-1.08, 0.55, Z + 0.01);
  rig.add(strip);

  // colored session segments on strip
  const segs = [];
  [C.ice, C.violet, C.gold].forEach((col, i) => {
    const seg = new THREE.Mesh(
      new THREE.PlaneGeometry(0.03, 0.14),
      new THREE.MeshStandardMaterial({
        color: col,
        emissive: col,
        emissiveIntensity: 0.85,
        transparent: true,
        opacity: 0,
      })
    );
    seg.position.set(-1.08, 0.95 - i * 0.2, Z + 0.03);
    rig.add(seg);
    segs.push(seg);
  });

  // magnet line (appears near edge)
  const magnet = new THREE.Mesh(
    new THREE.PlaneGeometry(0.02, 1.1),
    new THREE.MeshBasicMaterial({
      color: C.ice,
      transparent: true,
      opacity: 0,
      depthWrite: false,
    })
  );
  magnet.position.set(-0.95, 0.55, Z + 0.02);
  rig.add(magnet);

  // docked thin cards (collapsed windows at edge)
  const dockedCards = windows.map((w, i) => {
    const card = new THREE.Mesh(
      new THREE.BoxGeometry(0.03, 0.22, 0.02),
      new THREE.MeshStandardMaterial({
        color: 0x121820,
        emissive: w.userData.accent,
        emissiveIntensity: 0.55,
        transparent: true,
        opacity: 0,
      })
    );
    card.position.set(-1.08, 0.95 - i * 0.22, Z + 0.02);
    rig.add(card);
    return card;
  });

  // ── animation state machine ──
  // phases: approach → magnet → dock → hold → restore → idle
  const clock = new THREE.Clock();
  let phase = "approach";
  let phaseT = 0;
  let activeIdx = 0;
  let autoRotate = !reduced;
  let userTouched = false;

  controls.addEventListener("start", () => {
    userTouched = true;
    autoRotate = false;
  });

  const captionEl = document.getElementById("hero3dCaption");
  const CAPTIONS = {
    approach: "窗口靠左 · 冰蓝磁吸跟手",
    magnet: "进入 60pt 感应区 · 磁吸线亮起",
    dock: "贴边 · 滑出成 8pt 边条",
    hold: "悬停边条 · 彩色会话线",
    restore: "单击取回 · 平滑回位",
  };

  function setCaption(key) {
    if (captionEl && CAPTIONS[key]) captionEl.textContent = CAPTIONS[key];
  }

  function easeInOut(t) {
    return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
  }

  function resetWindow(w) {
    w.visible = true;
    w.scale.set(1, 1, 1);
    w.position.copy(w.userData.home);
    w.userData.docked = false;
  }

  function tickAnim(dt) {
    phaseT += dt;
    const win = windows[activeIdx];
    const card = dockedCards[activeIdx];
    const home = win.userData.home;
    const dockX = -1.08;
    const approachX = -0.85;

    if (phase === "approach") {
      const t = Math.min(1, phaseT / 1.4);
      win.position.x = THREE.MathUtils.lerp(home.x, approachX, easeInOut(t));
      win.position.y = home.y;
      win.scale.set(1, 1, 1);
      win.visible = true;
      card.material.opacity = 0;
      magnet.material.opacity = t > 0.3 ? (t - 0.3) * 0.9 : 0;
      stripMat.emissiveIntensity = 0.15 + t * 0.35;
      if (t >= 1) {
        phase = "magnet";
        phaseT = 0;
        setCaption(phase);
      }
    } else if (phase === "magnet") {
      const t = Math.min(1, phaseT / 0.7);
      win.position.x = THREE.MathUtils.lerp(approachX, dockX + 0.12, easeInOut(t));
      magnet.material.opacity = 0.9 * (1 - t * 0.3);
      stripMat.emissiveIntensity = 0.5 + Math.sin(phaseT * 8) * 0.15;
      if (t >= 1) {
        phase = "dock";
        phaseT = 0;
        setCaption(phase);
      }
    } else if (phase === "dock") {
      const t = Math.min(1, phaseT / 0.55);
      // collapse window into docked card
      win.scale.set(Math.max(0.04, 1 - t), 1 - t * 0.7, 1);
      win.position.x = THREE.MathUtils.lerp(dockX + 0.12, dockX, t);
      card.material.opacity = t;
      magnet.material.opacity = Math.max(0, 0.7 * (1 - t * 2));
      if (t >= 1) {
        win.visible = false;
        win.userData.docked = true;
        phase = "hold";
        phaseT = 0;
        setCaption(phase);
      }
    } else if (phase === "hold") {
      const t = Math.min(1, phaseT / 1.6);
      // reveal session segments one by one
      segs.forEach((s, i) => {
        s.material.opacity = THREE.MathUtils.lerp(s.material.opacity, i <= activeIdx ? 0.95 : 0, 0.08);
      });
      dockedCards.forEach((c, i) => {
        c.material.opacity = i === activeIdx ? 0.95 : i < activeIdx ? 0.7 : 0;
      });
      // gold breathe on strip
      stripMat.emissive.setHex(C.gold);
      stripMat.emissiveIntensity = 0.25 + Math.sin(phaseT * 4) * 0.12;
      if (t >= 1) {
        phase = "restore";
        phaseT = 0;
        setCaption(phase);
      }
    } else if (phase === "restore") {
      const t = Math.min(1, phaseT / 0.9);
      win.visible = true;
      win.scale.set(THREE.MathUtils.lerp(0.04, 1, easeInOut(t)), THREE.MathUtils.lerp(0.3, 1, easeInOut(t)), 1);
      win.position.x = THREE.MathUtils.lerp(dockX, home.x, easeInOut(t));
      win.position.y = home.y;
      card.material.opacity = 1 - t;
      stripMat.emissive.setHex(C.ice);
      if (t >= 1) {
        win.scale.set(1, 1, 1);
        win.position.copy(home);
        win.userData.docked = false;
        activeIdx = (activeIdx + 1) % windows.length;
        if (activeIdx === 0) {
          segs.forEach((s) => (s.material.opacity = 0));
          dockedCards.forEach((c) => (c.material.opacity = 0));
        }
        phase = "approach";
        phaseT = 0;
        setCaption(phase);
      }
    }
  }

  // resize
  function resize() {
    const w = canvas.clientWidth || canvas.parentElement?.clientWidth || 600;
    const h = canvas.clientHeight || 420;
    if (canvas.width !== Math.floor(w * renderer.getPixelRatio()) || canvas.height !== Math.floor(h * renderer.getPixelRatio())) {
      renderer.setSize(w, h, false);
      camera.aspect = w / h;
      camera.updateProjectionMatrix();
    }
  }

  setCaption("approach");

  function frame() {
    const dt = Math.min(clock.getDelta(), 0.05);
    resize();

    if (!reduced) {
      if (autoRotate && !userTouched) {
        rig.rotation.y += dt * 0.12;
      }
      // gentle float
      rig.position.y = Math.sin(clock.elapsedTime * 0.9) * 0.03;
      tickAnim(dt);
    } else {
      // static product pose
      rig.rotation.y = -0.35;
      tickAnim(0.016);
    }

    controls.update();
    renderer.render(scene, camera);
    requestAnimationFrame(frame);
  }

  resize();
  frame();

  // expose for debugging
  window.__hero3d = { scene, camera, rig, windows, controls, resetPhase: () => {
    phase = "approach";
    phaseT = 0;
    activeIdx = 0;
    windows.forEach(resetWindow);
    segs.forEach((s) => (s.material.opacity = 0));
    dockedCards.forEach((c) => (c.material.opacity = 0));
    setCaption("approach");
  }};

  // freeze pose for screenshots — all three windows visible
  if (new URLSearchParams(location.search).has("still")) {
    autoRotate = false;
    userTouched = true;
    rig.rotation.y = -0.18;
    rig.rotation.x = 0.08;
    camera.position.set(0.55, 0.4, 3.45);
    controls.target.set(0, 0.2, 0);
    controls.update();
    // reset animation so no window is docked
    phase = "approach";
    phaseT = -0.01; // hold first frame of approach
    activeIdx = 0;
    windows.forEach(resetWindow);
  }
}
