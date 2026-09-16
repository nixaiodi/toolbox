import * as THREE from "three";

/**
 * MacBook Air 共用展台（平视大屏版）
 * - 机身对齐真 Air 比例：窄边框 + 刘海 + 薄楔形底座
 * - 镜头固定平视屏幕，不开放旋转
 * - 屏幕占画面主体，CanvasTexture 播放全部功能动画
 * API: window.__laptop.setScene(id)
 */

const ICE = "#5ac8fa";
const GOLD = "#e5b84b";
const VIOLET = "#9b8cff";
const ROSE = "#ff6b8a";
const GREEN = "#30d158";
const INK = "#f0ede6";
const DIM = "rgba(240,237,230,0.45)";

const SCENE_META = {
  hero: { label: "01 / EdgeDock 边缘吸附" },
  edgedock: { label: "01 / EdgeDock 边缘吸附" },
  arrange: { label: "02 / 窗口排列" },
  mission: { label: "03 / 调度中心增强" },
  capture: { label: "04 / 截图标注" },
  clipboard: { label: "05 / 剪切板历史" },
  clean: { label: "06 / 清理模式" },
  scrollflip: { label: "07 / 滚轮方向翻转" },
};

const canvas = document.getElementById("laptop3d");
if (canvas) boot(canvas);

function boot(canvas) {
  const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const frameEl = canvas.closest(".laptop-frame") || canvas.parentElement;

  /* ── renderer ── */
  const renderer = new THREE.WebGLRenderer({
    canvas,
    antialias: true,
    alpha: true,
    powerPreference: "high-performance",
  });
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.ACESFilmicToneMapping;
  renderer.toneMappingExposure = 1.05;

  const scene = new THREE.Scene();

  /* ── fixed frontal camera (eye-level on the screen) ── */
  // Distance set so the lid nearly fills the frame; no OrbitControls.
  const camera = new THREE.PerspectiveCamera(28, 1, 0.05, 20);
  camera.position.set(0, 0.42, 2.55);
  camera.lookAt(0, 0.42, 0);

  /* ── lights: soft studio, keep metal calm ── */
  scene.add(new THREE.AmbientLight(0xb0b8c4, 0.95));
  const key = new THREE.DirectionalLight(0xffffff, 2.0);
  key.position.set(2.2, 3.5, 4);
  scene.add(key);
  const fill = new THREE.DirectionalLight(0x9ec4e0, 0.55);
  fill.position.set(-3, 1.2, 2.5);
  scene.add(fill);
  const rim = new THREE.DirectionalLight(0xd0d6e0, 0.35);
  rim.position.set(0.5, 1.5, -3);
  scene.add(rim);

  /* ── screen texture canvas ── */
  const SW = 1600;
  const SH = 1000; // 16:10, matches Air panel ratio
  const scr = document.createElement("canvas");
  scr.width = SW;
  scr.height = SH;
  const g = scr.getContext("2d");
  const tex = new THREE.CanvasTexture(scr);
  tex.colorSpace = THREE.SRGBColorSpace;
  tex.anisotropy = renderer.capabilities.getMaxAnisotropy();

  /* ── materials ── */
  const matAlu = new THREE.MeshStandardMaterial({
    color: 0x6a7280,
    metalness: 0.72,
    roughness: 0.4,
  });
  const matAluEdge = new THREE.MeshStandardMaterial({
    color: 0x2a3038,
    metalness: 0.7,
    roughness: 0.45,
  });
  const matDeck = new THREE.MeshStandardMaterial({
    color: 0x1a2028,
    metalness: 0.5,
    roughness: 0.55,
  });
  const matKey = new THREE.MeshStandardMaterial({
    color: 0x0e1218,
    metalness: 0.2,
    roughness: 0.7,
  });
  const matBezel = new THREE.MeshStandardMaterial({
    color: 0x0a0c10,
    metalness: 0.1,
    roughness: 0.8,
  });

  function roundedShape(w, h, r) {
    const s = new THREE.Shape();
    const x = -w / 2;
    const y = -h / 2;
    s.moveTo(x + r, y);
    s.lineTo(x + w - r, y);
    s.quadraticCurveTo(x + w, y, x + w, y + r);
    s.lineTo(x + w, y + h - r);
    s.quadraticCurveTo(x + w, y + h, x + w - r, y + h);
    s.lineTo(x + r, y + h);
    s.quadraticCurveTo(x, y + h, x, y + h - r);
    s.lineTo(x, y + r);
    s.quadraticCurveTo(x, y, x + r, y);
    return s;
  }

  /* ── MacBook Air assembly (true-ish 13" proportions) ──
     Units: lid outer width = 1.0
     Air 13.6" ≈ 30.41 × 21.24 × 1.13 cm
     Lid height ≈ 0.65, thickness ≈ 0.028
     Screen area ≈ 16:10.4 with very thin bezels + notch
  */
  const rig = new THREE.Group();
  scene.add(rig);

  // ----- LID (simple boxes — reliable normals, easy to read) -----
  const LID_W = 1.05;
  const LID_H = 0.68;
  const LID_T = 0.026;
  const BEZEL_X = 0.03;
  const BEZEL_TOP = 0.034;
  const BEZEL_BOT = 0.044;

  const lidGroup = new THREE.Group();
  lidGroup.position.set(0, 0.01, -0.02);
  lidGroup.rotation.x = 0.03;
  rig.add(lidGroup);

  // aluminum lid shell
  const lidShell = new THREE.Mesh(
    new THREE.BoxGeometry(LID_W, LID_H, LID_T),
    matAlu
  );
  lidShell.position.set(0, LID_H / 2, 0);
  lidGroup.add(lidShell);

  // thin dark inner face (bezel plate)
  const bezelMesh = new THREE.Mesh(
    new THREE.BoxGeometry(LID_W - 0.01, LID_H - 0.01, 0.008),
    matBezel
  );
  bezelMesh.position.set(0, LID_H / 2, LID_T / 2 + 0.001);
  lidGroup.add(bezelMesh);

  // ACTIVE SCREEN
  const SCR_W = LID_W - BEZEL_X * 2;
  const SCR_H = LID_H - BEZEL_TOP - BEZEL_BOT;
  const screenMat = new THREE.MeshBasicMaterial({ map: tex, toneMapped: false });
  const screen = new THREE.Mesh(new THREE.PlaneGeometry(SCR_W, SCR_H), screenMat);
  const scrCY = BEZEL_BOT + SCR_H / 2;
  screen.position.set(0, scrCY, LID_T / 2 + 0.006);
  lidGroup.add(screen);

  // soft screen bloom (helps the panel read as a real display)
  const bloom = new THREE.Mesh(
    new THREE.PlaneGeometry(SCR_W * 1.04, SCR_H * 1.04),
    new THREE.MeshBasicMaterial({
      color: 0x5ac8fa,
      transparent: true,
      opacity: 0.07,
      depthWrite: false,
    })
  );
  bloom.position.set(0, scrCY, LID_T / 2 + 0.005);
  lidGroup.add(bloom);

  // notch
  const notch = new THREE.Mesh(
    new THREE.PlaneGeometry(0.2, 0.024),
    new THREE.MeshBasicMaterial({ color: 0x050608 })
  );
  notch.position.set(0, LID_H - BEZEL_TOP * 0.45, LID_T / 2 + 0.008);
  lidGroup.add(notch);

  // camera dot
  const camDot = new THREE.Mesh(
    new THREE.CircleGeometry(0.0055, 12),
    new THREE.MeshBasicMaterial({ color: 0x1a222c })
  );
  camDot.position.set(0.022, LID_H - 0.018, LID_T / 2 + 0.008);
  lidGroup.add(camDot);

  // ----- BASE (thin wedge, only a sliver visible from front) -----
  const BASE_W = 1.05;
  const BASE_D = 0.7;
  const BASE_H = 0.042;

  const base = new THREE.Mesh(
    new THREE.BoxGeometry(BASE_W, BASE_H, BASE_D),
    matAlu
  );
  base.position.set(0, -BASE_H / 2 + 0.004, BASE_D * 0.22);
  rig.add(base);

  // front lip (Air taper cue)
  const lip = new THREE.Mesh(
    new THREE.BoxGeometry(BASE_W, 0.012, 0.03),
    matAluEdge
  );
  lip.position.set(0, -0.008, BASE_D * 0.18 + BASE_D / 2 - 0.01);
  rig.add(lip);

  // keyboard deck (dark inset)
  const deck = new THREE.Mesh(
    new THREE.PlaneGeometry(0.86, 0.42),
    matDeck
  );
  deck.rotation.x = -Math.PI / 2;
  deck.position.set(0, 0.012, 0.12);
  rig.add(deck);

  // key grid — compact, modern Air spacing
  const keyGeo = new THREE.BoxGeometry(0.048, 0.008, 0.042);
  for (let r = 0; r < 5; r++) {
    for (let c = 0; c < 14; c++) {
      const k = new THREE.Mesh(keyGeo, matKey);
      k.position.set(-0.33 + c * 0.051, 0.016, -0.02 + r * 0.05);
      rig.add(k);
    }
  }

  // trackpad
  const pad = new THREE.Mesh(
    new THREE.PlaneGeometry(0.48, 0.3),
    new THREE.MeshStandardMaterial({ color: 0x161b22, metalness: 0.4, roughness: 0.45 })
  );
  pad.rotation.x = -Math.PI / 2;
  pad.position.set(0, 0.014, 0.38);
  rig.add(pad);

  // hinge bar
  const hinge = new THREE.Mesh(
    new THREE.CylinderGeometry(0.012, 0.012, 0.88, 16),
    matAluEdge
  );
  hinge.rotation.z = Math.PI / 2;
  hinge.position.set(0, 0.01, 0.0);
  rig.add(hinge);

  // soft under-glow
  const glow = new THREE.Mesh(
    new THREE.CircleGeometry(1.1, 48),
    new THREE.MeshBasicMaterial({
      color: 0x5ac8fa,
      transparent: true,
      opacity: 0.04,
      depthWrite: false,
    })
  );
  glow.rotation.x = -Math.PI / 2;
  glow.position.y = -0.04;
  rig.add(glow);

  // Position entire rig so screen center sits at camera look-at height
  // Screen center in lid-local: y = scrCY ≈ 0.042 + SCR_H/2
  // After lid tilt + rig position, put that at world y ≈ 0.42
  const screenWorldY = 0.01 + scrCY; // approx without tilt
  rig.position.y = 0.42 - screenWorldY - 0.02;
  // push lid/base so screen is centered horizontally and fills frame
  rig.position.z = 0.05;

  /* ── 2D scene painters (same feature set as before) ── */
  let sceneId = "edgedock";
  let t0 = performance.now();

  function rr(x, y, w, h, r) {
    g.beginPath();
    g.moveTo(x + r, y);
    g.arcTo(x + w, y, x + w, y + h, r);
    g.arcTo(x + w, y + h, x, y + h, r);
    g.arcTo(x, y + h, x, y, r);
    g.arcTo(x, y, x + w, y, r);
    g.closePath();
  }

  function clearScreen(label) {
    // visible desktop — not pure black
    const grad = g.createLinearGradient(0, 0, SW * 0.3, SH);
    grad.addColorStop(0, "#1a2434");
    grad.addColorStop(0.5, "#121a28");
    grad.addColorStop(1, "#0c121c");
    g.fillStyle = grad;
    g.fillRect(0, 0, SW, SH);

    // menu bar
    g.fillStyle = "rgba(22,30,42,0.98)";
    g.fillRect(0, 0, SW, 36);
    g.fillStyle = "rgba(240,237,230,0.7)";
    g.font = "500 15px -apple-system, PingFang SC, sans-serif";
    g.fillText("●", 20, 24);
    g.fillText("工具箱", 44, 24);
    g.fillText("访达", 108, 24);
    g.textAlign = "right";
    g.fillText(label || "Toolbox", SW - 20, 24);
    g.textAlign = "left";

    // soft wallpaper orb
    const orb = g.createRadialGradient(SW * 0.55, SH * 0.5, 40, SW * 0.55, SH * 0.5, 480);
    orb.addColorStop(0, "rgba(90,200,250,0.1)");
    orb.addColorStop(1, "rgba(90,200,250,0)");
    g.fillStyle = orb;
    g.fillRect(0, 36, SW, SH - 36);
  }

  function drawWindow(x, y, w, h, title, accent, opts = {}) {
    g.save();
    g.fillStyle = "rgba(0,0,0,0.35)";
    rr(x + 5, y + 10, w, h, 14);
    g.fill();
    g.fillStyle = opts.dim ? "#0e1218" : "#151b26";
    rr(x, y, w, h, 14);
    g.fill();
    g.fillStyle = opts.dim ? "#121820" : "#1c2432";
    rr(x, y, w, 42, 14);
    g.fill();
    g.fillRect(x, y + 28, w, 14);
    ["#ff5f57", "#febc2e", "#28c840"].forEach((c, i) => {
      g.fillStyle = c;
      g.beginPath();
      g.arc(x + 20 + i * 18, y + 21, 6, 0, Math.PI * 2);
      g.fill();
    });
    g.fillStyle = INK;
    g.font = "600 15px -apple-system, PingFang SC, sans-serif";
    g.fillText(title, x + 84, y + 27);
    g.fillStyle = accent;
    g.fillRect(x, y + 42, 5, h - 42);
    g.fillStyle = "rgba(240,237,230,0.08)";
    for (let i = 0; i < 4; i++) {
      rr(x + 28, y + 70 + i * 26, w * (0.55 - i * 0.08), 12, 4);
      g.fill();
    }
    g.restore();
  }

  function drawCaption(text) {
    g.fillStyle = "rgba(9,10,13,0.75)";
    rr(SW / 2 - 220, SH - 64, 440, 38, 19);
    g.fill();
    g.fillStyle = "rgba(240,237,230,0.75)";
    g.font = "500 15px ui-monospace, SF Mono, Menlo, monospace";
    g.textAlign = "center";
    g.fillText(text, SW / 2, SH - 40);
    g.textAlign = "left";
  }

  function ease(x) {
    return x < 0.5 ? 2 * x * x : 1 - Math.pow(-2 * x + 2, 2) / 2;
  }

  const scenes = {
    hero: (t) => scenes.edgedock(t),

    edgedock: (t) => {
      clearScreen("EdgeDock");
      const cycle = 5.2;
      const u = (t % cycle) / cycle;
      let winX = 220;
      let winW = 620;
      let magnet = 0;
      let stripA = 0;
      let gold = 0;
      let caption = "拖到左边缘 · 冰蓝磁吸";

      if (u < 0.28) {
        const k = u / 0.28;
        winX = 220 + (48 - 220) * ease(k);
        magnet = k > 0.35 ? Math.min(1, (k - 0.35) * 2) : 0;
        caption = "靠近感应区 · 磁吸线跟手";
      } else if (u < 0.42) {
        winX = 48;
        magnet = 1;
        caption = "贴边 5pt · 暖金呼吸";
        gold = 1;
      } else if (u < 0.55) {
        winX = 48;
        const k = (u - 0.42) / 0.13;
        winW = 620 * (1 - k);
        stripA = k;
        magnet = 1 - k;
        caption = "滑出屏幕 · 只留 8pt 边条";
      } else if (u < 0.78) {
        stripA = 1;
        caption = "悬停边条 · 彩色会话线";
      } else {
        const k = (u - 0.78) / 0.22;
        winW = 620 * ease(k);
        winX = 48 + (220 - 48) * ease(k);
        stripA = 1 - k;
        caption = "单击取回 · 平滑回位";
      }

      if (stripA > 0.01) {
        g.globalAlpha = stripA;
        g.fillStyle = "rgba(18,24,34,0.95)";
        rr(12, 100, 16, SH - 200, 8);
        g.fill();
        [ICE, VIOLET, GOLD].forEach((c, i) => {
          g.fillStyle = c;
          rr(14, 120 + i * 56, 12, 42, 5);
          g.fill();
        });
        g.globalAlpha = 1;
      }

      if (magnet > 0.02) {
        g.globalAlpha = magnet;
        g.fillStyle = gold > 0.5 ? GOLD : ICE;
        g.fillRect(40, 90, 4, SH - 180);
        g.globalAlpha = 1;
      }

      if (winW > 30) drawWindow(winX, 180, winW, 400, "Safari", ICE);
      if (u > 0.55 && u < 0.78) drawWindow(58, 230, 320, 180, "Safari · peek", ICE, { dim: true });
      drawCaption(caption);
    },

    arrange: (t) => {
      clearScreen("窗口排列");
      const cycle = 4.5;
      const u = (t % cycle) / cycle;
      let caption = "拖标题栏到屏幕顶部";
      let win = { x: 440, y: 320, w: 500, h: 320 };
      let bar = 0;
      let zone = null;

      if (u < 0.25) {
        const k = u / 0.25;
        win.y = 320 - 240 * ease(k);
        caption = "触顶 · 展开 Snap 条";
      } else if (u < 0.45) {
        win.y = 80;
        bar = 1;
        caption = "左半 · 全屏 · 右半";
      } else if (u < 0.55) {
        win.y = 80;
        bar = 1;
        zone = "left";
        caption = "悬停左半 · 放大 0.22s";
      } else if (u < 0.75) {
        bar = Math.max(0, 1 - (u - 0.55) * 8);
        win = { x: 0, y: 36, w: SW / 2, h: SH - 36 };
        zone = "left";
        caption = "落位左半屏";
      } else {
        win = { x: 0, y: 36, w: SW / 2, h: SH - 36 };
        caption = "120s 同区再 Snap 可撤销";
      }

      if (zone === "left" && u >= 0.45 && u < 0.75) {
        g.fillStyle = "rgba(90,200,250,0.08)";
        g.fillRect(0, 36, SW / 2, SH - 36);
      }

      if (bar > 0.05) {
        g.globalAlpha = bar;
        const bw = 520;
        const bx = SW / 2 - bw / 2;
        g.fillStyle = "rgba(18,24,34,0.95)";
        rr(bx, 50, bw, 48, 12);
        g.fill();
        ["½", "▣", "½"].forEach((lab, i) => {
          const hover = zone === "left" && i === 0;
          g.fillStyle = hover ? "rgba(90,200,250,0.25)" : "rgba(240,237,230,0.06)";
          rr(bx + 10 + i * 164, 56, 148, 36, 10);
          g.fill();
          g.fillStyle = hover ? ICE : DIM;
          g.font = "600 16px ui-monospace, SF Mono, monospace";
          g.textAlign = "center";
          g.fillText(lab, bx + 84 + i * 164, 80);
        });
        g.textAlign = "left";
        g.globalAlpha = 1;
      }

      drawWindow(win.x, win.y, win.w, win.h, "Notes", VIOLET);
      drawCaption(caption);
    },

    mission: (t) => {
      clearScreen("调度中心");
      g.fillStyle = "rgba(0,0,0,0.45)";
      g.fillRect(0, 36, SW, SH - 36);

      const thumbs = [
        { x: 90, y: 150, w: 400, h: 250, title: "Safari", accent: ICE },
        { x: 540, y: 130, w: 420, h: 270, title: "Xcode", accent: GOLD },
        { x: 1010, y: 160, w: 400, h: 250, title: "微信", accent: ROSE },
        { x: 320, y: 470, w: 380, h: 230, title: "备忘录", accent: VIOLET },
        { x: 780, y: 480, w: 380, h: 230, title: "终端", accent: GREEN },
      ];
      const u = (t % 5) / 5;
      const hoverIdx = u < 0.7 ? 1 : -1;

      thumbs.forEach((th, i) => {
        drawWindow(th.x, th.y, th.w, th.h, th.title, th.accent, { dim: hoverIdx !== i });
        if (hoverIdx === i) {
          g.fillStyle = "rgba(18,24,34,0.92)";
          rr(th.x + th.w / 2 - 56, th.y + th.h / 2 - 18, 112, 36, 18);
          g.fill();
          ["#ff5f57", "#febc2e", "#28c840"].forEach((c, j) => {
            g.fillStyle = c;
            g.beginPath();
            g.arc(th.x + th.w / 2 - 28 + j * 28, th.y + th.h / 2, 8, 0, Math.PI * 2);
            g.fill();
          });
        }
      });
      drawCaption(hoverIdx >= 0 ? "悬停缩略图 · 关闭 / 最小化 / 最大化" : "调度中心 · ⌘Q / ⌘W 直接操作");
    },

    capture: (t) => {
      clearScreen("截图");
      drawWindow(240, 180, 840, 480, "文档 — 轻截图并入", ICE);
      const u = (t % 5) / 5;
      let caption = "⌥A 区域截图 · 冻结帧选区";
      let sx = 340, sy = 250, sw = 500, sh = 300;
      let showBox = false, showTools = false, showMosaic = false;

      if (u < 0.35) {
        const k = u / 0.35;
        showBox = true;
        sw = 500 * ease(k);
        sh = 300 * ease(k);
        caption = "拖拽选区 · 实时尺寸";
      } else if (u < 0.55) {
        showBox = showTools = true;
        caption = "标注：矩形 / 箭头 / 画笔 / 文字";
      } else if (u < 0.75) {
        showBox = showTools = showMosaic = true;
        caption = "马赛克 · 像素橡皮擦";
      } else {
        showBox = showTools = true;
        caption = "完成 · 进入截图历史";
      }

      if (showBox) {
        g.strokeStyle = ICE;
        g.lineWidth = 2.5;
        g.setLineDash([8, 5]);
        g.strokeRect(sx, sy, sw, sh);
        g.setLineDash([]);
        g.fillStyle = "rgba(90,200,250,0.06)";
        g.fillRect(sx, sy, sw, sh);
        g.fillStyle = "rgba(9,10,13,0.85)";
        rr(sx, sy - 32, 130, 26, 7);
        g.fill();
        g.fillStyle = ICE;
        g.font = "12px ui-monospace, SF Mono, monospace";
        g.fillText(`${Math.round(sw)}×${Math.round(sh)}`, sx + 10, sy - 14);
      }
      if (showTools) {
        g.fillStyle = "rgba(18,24,34,0.95)";
        rr(SW / 2 - 180, SH - 100, 360, 52, 14);
        g.fill();
        ["▭", "↗", "✎", "T", "▦", "⌫"].forEach((ic, i) => {
          g.fillStyle = i === 4 && showMosaic ? ICE : "rgba(240,237,230,0.7)";
          g.font = "20px -apple-system, sans-serif";
          g.textAlign = "center";
          g.fillText(ic, SW / 2 - 150 + i * 56, SH - 66);
        });
        g.textAlign = "left";
      }
      if (showMosaic) {
        g.fillStyle = "rgba(90,200,250,0.15)";
        for (let i = 0; i < 8; i++) g.fillRect(sx + 50 + i * 28, sy + 90, 22, 22);
      }
      drawCaption(caption);
    },

    clipboard: (t) => {
      clearScreen("剪切板 · ⌥V");
      drawWindow(60, 100, 560, 560, "工作区", VIOLET, { dim: true });
      const u = (t % 5) / 5;
      let panelX = 900;
      let caption = "⌥V 呼出剪切板历史";
      if (u < 0.2) {
        panelX = 900 + (700 - 900) * ease(u / 0.2);
        caption = "滑出面板";
      } else if (u < 0.65) {
        panelX = 700;
        caption = "分类 · 搜索 · 一键回贴";
      } else {
        panelX = 700;
        caption = "点击条目 · 粘贴到焦点窗口";
      }

      g.fillStyle = "rgba(18,24,34,0.96)";
      rr(panelX, 90, 500, 640, 18);
      g.fill();
      g.strokeStyle = "rgba(240,237,230,0.1)";
      g.stroke();
      g.fillStyle = INK;
      g.font = "600 18px -apple-system, PingFang SC, sans-serif";
      g.fillText("剪切板历史", panelX + 28, 130);
      g.fillStyle = "rgba(240,237,230,0.06)";
      rr(panelX + 28, 150, 444, 42, 12);
      g.fill();
      g.fillStyle = DIM;
      g.font = "14px -apple-system, sans-serif";
      g.fillText("搜索复制内容…", panelX + 46, 176);

      const items = [
        { c: ICE, t: "https://developer.apple.com/…", k: "链接" },
        { c: VIOLET, t: "IFNULL(SUM(物资库存…", k: "文本" },
        { c: GOLD, t: "138****8000", k: "文本" },
        { c: ROSE, t: "截图 2026-09-04 17:32", k: "图片" },
        { c: GREEN, t: "./build.sh run", k: "文本" },
      ];
      items.forEach((it, i) => {
        const y = 220 + i * 80;
        const active = u > 0.4 && i === 1;
        g.fillStyle = active ? "rgba(90,200,250,0.12)" : "rgba(240,237,230,0.03)";
        rr(panelX + 24, y, 452, 68, 14);
        g.fill();
        g.fillStyle = it.c;
        rr(panelX + 38, y + 20, 7, 28, 3);
        g.fill();
        g.fillStyle = INK;
        g.font = "15px -apple-system, PingFang SC, sans-serif";
        g.fillText(it.t, panelX + 60, y + 32);
        g.fillStyle = DIM;
        g.font = "12px ui-monospace, SF Mono, monospace";
        g.fillText(it.k, panelX + 60, y + 52);
      });
      drawCaption(caption);
    },

    clean: (t) => {
      clearScreen("清理模式");
      const u = (t % 6) / 6;
      let caption = "一键锁定全键盘 · 安心擦拭";
      let dim = 0, hold = 0;
      if (u < 0.2) {
        dim = ease(u / 0.2);
        caption = "锁定键盘 · 触控板不受影响";
      } else if (u < 0.7) {
        dim = 1;
        hold = (u - 0.2) / 0.5;
        caption = "长按 ⌘L 解锁";
      } else {
        dim = 1 - ease((u - 0.7) / 0.3);
        hold = 1;
        caption = "已解锁 · 恢复输入";
      }

      g.fillStyle = "rgba(10,12,16,0.9)";
      rr(260, 180, 1080, 420, 24);
      g.fill();
      for (let r = 0; r < 5; r++) {
        for (let c = 0; c < 14; c++) {
          g.fillStyle = `rgba(240,237,230,${0.08 * (1 - dim * 0.9)})`;
          rr(290 + c * 72, 220 + r * 70, 60, 56, 10);
          g.fill();
        }
      }
      g.fillStyle = `rgba(255,107,138,${0.12 * dim})`;
      g.fillRect(0, 36, SW, SH - 36);
      g.fillStyle = ROSE;
      g.font = "700 48px -apple-system, PingFang SC, sans-serif";
      g.textAlign = "center";
      g.fillText(dim > 0.5 ? "键盘已锁定" : "锁定中…", SW / 2, 680);
      g.font = "18px -apple-system, PingFang SC, sans-serif";
      g.fillStyle = DIM;
      g.fillText("长按 ⌘L 3 秒解锁", SW / 2, 720);
      if (hold > 0 && hold < 1) {
        g.strokeStyle = ROSE;
        g.lineWidth = 6;
        g.beginPath();
        g.arc(SW / 2, 800, 32, -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * hold);
        g.stroke();
      } else if (hold >= 1) {
        g.fillStyle = GREEN;
        g.font = "16px -apple-system, sans-serif";
        g.fillText("✓", SW / 2, 808);
      }
      g.textAlign = "left";
      drawCaption(caption);
    },

    scrollflip: (t) => {
      clearScreen("滚轮翻转");
      const u = (t % 4) / 4;
      const flipped = u > 0.35 && u < 0.8;
      let caption = flipped ? "鼠标滚轮：方向已翻转" : "鼠标滚轮：自然滚动";

      g.fillStyle = flipped ? GREEN : "rgba(240,237,230,0.15)";
      rr(SW / 2 - 42, 160, 84, 48, 24);
      g.fill();
      g.fillStyle = "#0a0c10";
      g.beginPath();
      g.arc(SW / 2 + (flipped ? 18 : -18), 184, 18, 0, Math.PI * 2);
      g.fill();
      g.fillStyle = INK;
      g.font = "600 22px -apple-system, PingFang SC, sans-serif";
      g.textAlign = "center";
      g.fillText("翻转鼠标滚轮", SW / 2, 250);
      g.fillStyle = DIM;
      g.font = "15px -apple-system, PingFang SC, sans-serif";
      g.fillText("触控板始终保持自然滚动", SW / 2, 282);

      g.strokeStyle = "rgba(240,237,230,0.2)";
      g.lineWidth = 2.5;
      g.strokeRect(380, 340, 140, 210, 18);
      g.fillStyle = "rgba(240,237,230,0.06)";
      rr(420, 380, 48, 60, 14);
      g.fill();
      const dir = flipped ? -1 : 1;
      g.fillStyle = ICE;
      const arrowY = 410 + Math.sin(t * 3) * 14 * dir;
      g.beginPath();
      g.moveTo(444, arrowY - 10);
      g.lineTo(454, arrowY + 8);
      g.lineTo(434, arrowY + 8);
      g.closePath();
      g.fill();
      g.fillStyle = DIM;
      g.font = "15px -apple-system, sans-serif";
      g.fillText("鼠标", 450, 590);

      g.strokeStyle = "rgba(240,237,230,0.2)";
      g.strokeRect(920, 360, 260, 160, 20);
      g.fillStyle = "rgba(90,200,250,0.1)";
      rr(945, 385, 210, 110, 14);
      g.fill();
      const tArrowY = 440 + Math.sin(t * 3) * 14;
      g.fillStyle = VIOLET;
      g.beginPath();
      g.moveTo(1050, tArrowY - 10);
      g.lineTo(1060, tArrowY + 8);
      g.lineTo(1040, tArrowY + 8);
      g.closePath();
      g.fill();
      g.fillStyle = DIM;
      g.fillText("触控板 · 始终自然", 1050, 560);
      g.textAlign = "left";
      drawCaption(caption);
    },
  };

  function setScene(id) {
    if (!scenes[id]) id = "edgedock";
    sceneId = id;
    t0 = performance.now();
    const meta = SCENE_META[id] || SCENE_META.edgedock;
    const labelEl = document.getElementById("laptopSceneLabel");
    if (labelEl) labelEl.textContent = meta.label;
    document.querySelectorAll("[data-scene-btn]").forEach((btn) => {
      btn.classList.toggle("is-active", btn.dataset.sceneBtn === id);
    });
  }

  /* scroll → scene */
  const featureEls = document.querySelectorAll("[data-feature]");
  if (featureEls.length && "IntersectionObserver" in window) {
    const io = new IntersectionObserver(
      (entries) => {
        const visible = entries
          .filter((e) => e.isIntersecting)
          .sort((a, b) => b.intersectionRatio - a.intersectionRatio);
        if (visible[0]) setScene(visible[0].target.dataset.feature);
      },
      { threshold: [0.35, 0.55], rootMargin: "-10% 0px -25% 0px" }
    );
    featureEls.forEach((el) => io.observe(el));
  }

  document.querySelectorAll("[data-scene-btn]").forEach((btn) => {
    btn.addEventListener("click", () => {
      setScene(btn.dataset.sceneBtn);
      const target = document.getElementById(btn.dataset.sceneBtn);
      if (target) target.scrollIntoView({ behavior: "smooth", block: "start" });
    });
  });

  function resize() {
    const w = canvas.clientWidth || frameEl?.clientWidth || 600;
    const h = canvas.clientHeight || 420;
    const pw = Math.floor(w * renderer.getPixelRatio());
    const ph = Math.floor(h * renderer.getPixelRatio());
    if (canvas.width !== pw || canvas.height !== ph) {
      renderer.setSize(w, h, false);
      camera.aspect = w / h;
      camera.updateProjectionMatrix();
      fitScreen();
    }
  }

  /**
   * Fit the full lid (bezel included) so it reads as a real Air,
   * while the screen still dominates the frame.
   */
  function fitScreen() {
    const aspect = camera.aspect;
    // frame the lid, not just the panel — leave ~8% margin
    const targetH = LID_H * 1.08;
    const targetW = LID_W * 1.06;
    const vFov = (camera.fov * Math.PI) / 180;
    const distH = targetH / (2 * Math.tan(vFov / 2));
    const hFov = 2 * Math.atan(Math.tan(vFov / 2) * aspect);
    const distW = targetW / (2 * Math.tan(hFov / 2));
    const dist = Math.max(distH, distW);
    // look at screen center, slightly biased down so a hint of deck shows
    const lookY = 0.48;
    camera.position.set(0, lookY, dist);
    camera.lookAt(0, lookY - 0.01, 0);
    const scrCenterLocalY = 0.01 + scrCY;
    rig.position.y = lookY - scrCenterLocalY + 0.01;
  }

  const clock = new THREE.Clock();
  setScene("edgedock");
  resize();
  fitScreen();

  function frame() {
    const dt = Math.min(clock.getDelta(), 0.05);
    resize();

    const t = (performance.now() - t0) / 1000;
    (scenes[sceneId] || scenes.edgedock)(t);
    tex.needsUpdate = true;

    if (!reduced) {
      // still pose — no spin, no drift that accumulates
    }

    renderer.render(scene, camera);
    requestAnimationFrame(frame);
  }

  frame();

  window.__laptop = {
    setScene,
    getScene: () => sceneId,
    camera,
    rig,
  };
}
