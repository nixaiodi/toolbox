/**
 * 屏内功能演示 — 挂在 CSS MacBook Air 的 #screenDemo 上
 * 无 Three.js：同一台 Air，滚动/标签切换 01–07 动画
 * API: window.__laptop.setScene(id)  （与旧接口兼容）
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

const canvas = document.getElementById("screenDemo");
if (canvas) boot(canvas);

function boot(canvas) {
  const SW = canvas.width || 1600;
  const SH = canvas.height || 1000;
  const g = canvas.getContext("2d");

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

  function ease(x) {
    return x < 0.5 ? 2 * x * x : 1 - Math.pow(-2 * x + 2, 2) / 2;
  }

  function clearScreen(label) {
    const grad = g.createLinearGradient(0, 0, SW * 0.25, SH);
    grad.addColorStop(0, "#1b2638");
    grad.addColorStop(0.45, "#131c2c");
    grad.addColorStop(1, "#0c121c");
    g.fillStyle = grad;
    g.fillRect(0, 0, SW, SH);

    // menu bar
    g.fillStyle = "rgba(22,30,42,0.98)";
    g.fillRect(0, 0, SW, 36);
    g.fillStyle = "rgba(240,237,232,0.75)";
    g.font = "500 15px -apple-system, PingFang SC, sans-serif";
    g.fillText("●", 20, 24);
    g.fillText("工具箱", 44, 24);
    g.fillText("访达", 108, 24);
    g.textAlign = "right";
    g.fillText(label || "Toolbox", SW - 20, 24);
    g.textAlign = "left";

    const orb = g.createRadialGradient(SW * 0.55, SH * 0.48, 40, SW * 0.55, SH * 0.48, 520);
    orb.addColorStop(0, "rgba(90,200,250,0.12)");
    orb.addColorStop(1, "rgba(90,200,250,0)");
    g.fillStyle = orb;
    g.fillRect(0, 36, SW, SH - 36);
  }

  function drawWindow(x, y, w, h, title, accent, opts = {}) {
    g.save();
    g.fillStyle = "rgba(0,0,0,0.4)";
    rr(x + 6, y + 12, w, h, 14);
    g.fill();
    g.fillStyle = opts.dim ? "#10161e" : "#182030";
    rr(x, y, w, h, 14);
    g.fill();
    g.fillStyle = opts.dim ? "#141c26" : "#202a3a";
    rr(x, y, w, 44, 14);
    g.fill();
    g.fillRect(x, y + 30, w, 14);
    ["#ff5f57", "#febc2e", "#28c840"].forEach((c, i) => {
      g.fillStyle = c;
      g.beginPath();
      g.arc(x + 22 + i * 18, y + 22, 6, 0, Math.PI * 2);
      g.fill();
    });
    g.fillStyle = INK;
    g.font = "600 15px -apple-system, PingFang SC, sans-serif";
    g.fillText(title, x + 88, y + 28);
    g.fillStyle = accent;
    g.fillRect(x, y + 44, 5, h - 44);
    g.fillStyle = "rgba(240,237,232,0.1)";
    for (let i = 0; i < 4; i++) {
      rr(x + 30, y + 72 + i * 28, w * (0.52 - i * 0.08), 12, 4);
      g.fill();
    }
    g.restore();
  }

  function drawCaption(text) {
    g.fillStyle = "rgba(8,10,14,0.78)";
    rr(SW / 2 - 230, SH - 68, 460, 40, 20);
    g.fill();
    g.fillStyle = "rgba(240,237,232,0.78)";
    g.font = "500 15px ui-monospace, SF Mono, Menlo, monospace";
    g.textAlign = "center";
    g.fillText(text, SW / 2, SH - 43);
    g.textAlign = "left";
  }

  const scenes = {
    hero: (t) => scenes.edgedock(t),

    edgedock: (t) => {
      clearScreen("EdgeDock");
      const u = (t % 5.2) / 5.2;
      let winX = 240;
      let winW = 640;
      let magnet = 0;
      let stripA = 0;
      let gold = 0;
      let caption = "拖到左边缘 · 冰蓝磁吸";

      if (u < 0.28) {
        const k = u / 0.28;
        winX = 240 + (56 - 240) * ease(k);
        magnet = k > 0.35 ? Math.min(1, (k - 0.35) * 2) : 0;
        caption = "靠近感应区 · 磁吸线跟手";
      } else if (u < 0.42) {
        winX = 56;
        magnet = 1;
        caption = "贴边 5pt · 暖金呼吸";
        gold = 1;
      } else if (u < 0.55) {
        winX = 56;
        const k = (u - 0.42) / 0.13;
        winW = 640 * (1 - k);
        stripA = k;
        magnet = 1 - k;
        caption = "滑出屏幕 · 只留 8pt 边条";
      } else if (u < 0.78) {
        stripA = 1;
        caption = "悬停边条 · 彩色会话线";
      } else {
        const k = (u - 0.78) / 0.22;
        winW = 640 * ease(k);
        winX = 56 + (240 - 56) * ease(k);
        stripA = 1 - k;
        caption = "单击取回 · 平滑回位";
      }

      if (stripA > 0.01) {
        g.globalAlpha = stripA;
        g.fillStyle = "rgba(18,24,34,0.95)";
        rr(14, 100, 16, SH - 200, 8);
        g.fill();
        [ICE, VIOLET, GOLD].forEach((c, i) => {
          g.fillStyle = c;
          rr(16, 120 + i * 56, 12, 42, 5);
          g.fill();
        });
        g.globalAlpha = 1;
      }

      if (magnet > 0.02) {
        g.globalAlpha = magnet;
        g.fillStyle = gold > 0.5 ? GOLD : ICE;
        g.fillRect(44, 90, 4, SH - 180);
        g.globalAlpha = 1;
      }

      if (winW > 30) drawWindow(winX, 200, winW, 400, "Safari", ICE);
      if (u > 0.55 && u < 0.78) drawWindow(64, 240, 320, 180, "Safari · peek", ICE, { dim: true });
      drawCaption(caption);
    },

    arrange: (t) => {
      clearScreen("窗口排列");
      const u = (t % 4.5) / 4.5;
      let caption = "拖标题栏到屏幕顶部";
      let win = { x: 460, y: 340, w: 520, h: 330 };
      let bar = 0;
      let zone = null;

      if (u < 0.25) {
        win.y = 340 - 250 * ease(u / 0.25);
        caption = "触顶 · 展开 Snap 条";
      } else if (u < 0.45) {
        win.y = 90;
        bar = 1;
        caption = "左半 · 全屏 · 右半";
      } else if (u < 0.55) {
        win.y = 90;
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
        g.fillStyle = "rgba(90,200,250,0.1)";
        g.fillRect(0, 36, SW / 2, SH - 36);
      }

      if (bar > 0.05) {
        g.globalAlpha = bar;
        const bw = 540;
        const bx = SW / 2 - bw / 2;
        g.fillStyle = "rgba(18,24,34,0.96)";
        rr(bx, 52, bw, 50, 12);
        g.fill();
        ["½", "▣", "½"].forEach((lab, i) => {
          const hover = zone === "left" && i === 0;
          g.fillStyle = hover ? "rgba(90,200,250,0.28)" : "rgba(240,237,232,0.06)";
          rr(bx + 12 + i * 170, 58, 152, 38, 10);
          g.fill();
          g.fillStyle = hover ? ICE : DIM;
          g.font = "600 16px ui-monospace, SF Mono, monospace";
          g.textAlign = "center";
          g.fillText(lab, bx + 88 + i * 170, 83);
        });
        g.textAlign = "left";
        g.globalAlpha = 1;
      }

      drawWindow(win.x, win.y, win.w, win.h, "Notes", VIOLET);
      drawCaption(caption);
    },

    mission: (t) => {
      clearScreen("调度中心");
      g.fillStyle = "rgba(0,0,0,0.48)";
      g.fillRect(0, 36, SW, SH - 36);

      const thumbs = [
        { x: 100, y: 160, w: 420, h: 260, title: "Safari", accent: ICE },
        { x: 560, y: 140, w: 440, h: 280, title: "Xcode", accent: GOLD },
        { x: 1040, y: 170, w: 420, h: 260, title: "微信", accent: ROSE },
        { x: 340, y: 490, w: 400, h: 240, title: "备忘录", accent: VIOLET },
        { x: 800, y: 500, w: 400, h: 240, title: "终端", accent: GREEN },
      ];
      const u = (t % 5) / 5;
      const hoverIdx = u < 0.7 ? 1 : -1;

      thumbs.forEach((th, i) => {
        drawWindow(th.x, th.y, th.w, th.h, th.title, th.accent, { dim: hoverIdx !== i });
        if (hoverIdx === i) {
          g.fillStyle = "rgba(18,24,34,0.94)";
          rr(th.x + th.w / 2 - 58, th.y + th.h / 2 - 20, 116, 40, 20);
          g.fill();
          ["#ff5f57", "#febc2e", "#28c840"].forEach((c, j) => {
            g.fillStyle = c;
            g.beginPath();
            g.arc(th.x + th.w / 2 - 30 + j * 30, th.y + th.h / 2, 9, 0, Math.PI * 2);
            g.fill();
          });
        }
      });
      drawCaption(hoverIdx >= 0 ? "悬停缩略图 · 关闭 / 最小化 / 最大化" : "调度中心 · ⌘Q / ⌘W 直接操作");
    },

    capture: (t) => {
      clearScreen("截图");
      drawWindow(260, 190, 860, 500, "文档 — 轻截图并入", ICE);
      const u = (t % 5) / 5;
      let caption = "⌥A 区域截图 · 冻结帧选区";
      let sx = 360, sy = 260, sw = 520, sh = 320;
      let showBox = false, showTools = false, showMosaic = false;

      if (u < 0.35) {
        const k = u / 0.35;
        showBox = true;
        sw = 520 * ease(k);
        sh = 320 * ease(k);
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
        g.fillStyle = "rgba(90,200,250,0.08)";
        g.fillRect(sx, sy, sw, sh);
        g.fillStyle = "rgba(9,10,13,0.88)";
        rr(sx, sy - 34, 140, 28, 7);
        g.fill();
        g.fillStyle = ICE;
        g.font = "12px ui-monospace, SF Mono, monospace";
        g.fillText(`${Math.round(sw)}×${Math.round(sh)}`, sx + 10, sy - 15);
      }
      if (showTools) {
        g.fillStyle = "rgba(18,24,34,0.96)";
        rr(SW / 2 - 190, SH - 110, 380, 56, 14);
        g.fill();
        ["▭", "↗", "✎", "T", "▦", "⌫"].forEach((ic, i) => {
          g.fillStyle = i === 4 && showMosaic ? ICE : "rgba(240,237,232,0.75)";
          g.font = "20px -apple-system, sans-serif";
          g.textAlign = "center";
          g.fillText(ic, SW / 2 - 155 + i * 58, SH - 74);
        });
        g.textAlign = "left";
      }
      if (showMosaic) {
        g.fillStyle = "rgba(90,200,250,0.18)";
        for (let i = 0; i < 8; i++) g.fillRect(sx + 50 + i * 28, sy + 100, 22, 22);
      }
      drawCaption(caption);
    },

    clipboard: (t) => {
      clearScreen("剪切板 · ⌥V");
      drawWindow(70, 110, 580, 580, "工作区", VIOLET, { dim: true });
      const u = (t % 5) / 5;
      let panelX = 920;
      let caption = "⌥V 呼出剪切板历史";
      if (u < 0.2) {
        panelX = 920 + (720 - 920) * ease(u / 0.2);
        caption = "滑出面板";
      } else if (u < 0.65) {
        panelX = 720;
        caption = "分类 · 搜索 · 一键回贴";
      } else {
        panelX = 720;
        caption = "点击条目 · 粘贴到焦点窗口";
      }

      g.fillStyle = "rgba(18,24,34,0.97)";
      rr(panelX, 100, 520, 660, 18);
      g.fill();
      g.strokeStyle = "rgba(240,237,232,0.12)";
      g.stroke();
      g.fillStyle = INK;
      g.font = "600 18px -apple-system, PingFang SC, sans-serif";
      g.fillText("剪切板历史", panelX + 30, 142);
      g.fillStyle = "rgba(240,237,232,0.07)";
      rr(panelX + 30, 162, 460, 44, 12);
      g.fill();
      g.fillStyle = DIM;
      g.font = "14px -apple-system, sans-serif";
      g.fillText("搜索复制内容…", panelX + 48, 188);

      const items = [
        { c: ICE, t: "https://developer.apple.com/…", k: "链接" },
        { c: VIOLET, t: "IFNULL(SUM(物资库存…", k: "文本" },
        { c: GOLD, t: "138****8000", k: "文本" },
        { c: ROSE, t: "截图 2026-09-04 17:32", k: "图片" },
        { c: GREEN, t: "./build.sh run", k: "文本" },
      ];
      items.forEach((it, i) => {
        const y = 230 + i * 84;
        const active = u > 0.4 && i === 1;
        g.fillStyle = active ? "rgba(90,200,250,0.14)" : "rgba(240,237,232,0.04)";
        rr(panelX + 26, y, 468, 72, 14);
        g.fill();
        g.fillStyle = it.c;
        rr(panelX + 40, y + 22, 7, 28, 3);
        g.fill();
        g.fillStyle = INK;
        g.font = "15px -apple-system, PingFang SC, sans-serif";
        g.fillText(it.t, panelX + 62, y + 34);
        g.fillStyle = DIM;
        g.font = "12px ui-monospace, SF Mono, monospace";
        g.fillText(it.k, panelX + 62, y + 54);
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

      g.fillStyle = "rgba(10,12,16,0.92)";
      rr(280, 200, 1040, 400, 24);
      g.fill();
      for (let r = 0; r < 5; r++) {
        for (let c = 0; c < 14; c++) {
          g.fillStyle = `rgba(240,237,232,${0.1 * (1 - dim * 0.92)})`;
          rr(310 + c * 70, 230 + r * 66, 58, 52, 10);
          g.fill();
        }
      }
      g.fillStyle = `rgba(255,107,138,${0.14 * dim})`;
      g.fillRect(0, 36, SW, SH - 36);
      g.fillStyle = ROSE;
      g.font = "700 48px -apple-system, PingFang SC, sans-serif";
      g.textAlign = "center";
      g.fillText(dim > 0.5 ? "键盘已锁定" : "锁定中…", SW / 2, 690);
      g.font = "18px -apple-system, PingFang SC, sans-serif";
      g.fillStyle = DIM;
      g.fillText("长按 ⌘L 3 秒解锁", SW / 2, 728);
      if (hold > 0 && hold < 1) {
        g.strokeStyle = ROSE;
        g.lineWidth = 6;
        g.beginPath();
        g.arc(SW / 2, 810, 32, -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * hold);
        g.stroke();
      } else if (hold >= 1) {
        g.fillStyle = GREEN;
        g.font = "16px -apple-system, sans-serif";
        g.fillText("✓", SW / 2, 818);
      }
      g.textAlign = "left";
      drawCaption(caption);
    },

    scrollflip: (t) => {
      clearScreen("滚轮翻转");
      const u = (t % 4) / 4;
      const flipped = u > 0.35 && u < 0.8;
      let caption = flipped ? "鼠标滚轮：方向已翻转" : "鼠标滚轮：自然滚动";

      g.fillStyle = flipped ? GREEN : "rgba(240,237,232,0.15)";
      rr(SW / 2 - 44, 170, 88, 50, 25);
      g.fill();
      g.fillStyle = "#0a0c10";
      g.beginPath();
      g.arc(SW / 2 + (flipped ? 20 : -20), 195, 19, 0, Math.PI * 2);
      g.fill();
      g.fillStyle = INK;
      g.font = "600 22px -apple-system, PingFang SC, sans-serif";
      g.textAlign = "center";
      g.fillText("翻转鼠标滚轮", SW / 2, 265);
      g.fillStyle = DIM;
      g.font = "15px -apple-system, PingFang SC, sans-serif";
      g.fillText("触控板始终保持自然滚动", SW / 2, 296);

      g.strokeStyle = "rgba(240,237,232,0.22)";
      g.lineWidth = 2.5;
      g.strokeRect(400, 350, 150, 220, 18);
      g.fillStyle = "rgba(240,237,232,0.06)";
      rr(440, 390, 50, 64, 14);
      g.fill();
      const dir = flipped ? -1 : 1;
      g.fillStyle = ICE;
      const arrowY = 422 + Math.sin(t * 3) * 14 * dir;
      g.beginPath();
      g.moveTo(465, arrowY - 10);
      g.lineTo(475, arrowY + 8);
      g.lineTo(455, arrowY + 8);
      g.closePath();
      g.fill();
      g.fillStyle = DIM;
      g.font = "15px -apple-system, sans-serif";
      g.fillText("鼠标", 475, 610);

      g.strokeStyle = "rgba(240,237,232,0.22)";
      g.strokeRect(940, 370, 270, 170, 20);
      g.fillStyle = "rgba(90,200,250,0.1)";
      rr(965, 395, 220, 120, 14);
      g.fill();
      const tArrowY = 455 + Math.sin(t * 3) * 14;
      g.fillStyle = VIOLET;
      g.beginPath();
      g.moveTo(1075, tArrowY - 10);
      g.lineTo(1085, tArrowY + 8);
      g.lineTo(1065, tArrowY + 8);
      g.closePath();
      g.fill();
      g.fillStyle = DIM;
      g.fillText("触控板 · 始终自然", 1075, 580);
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

  function frame() {
    const t = (performance.now() - t0) / 1000;
    (scenes[sceneId] || scenes.edgedock)(t);
    requestAnimationFrame(frame);
  }

  setScene("edgedock");
  frame();

  window.__laptop = {
    setScene,
    getScene: () => sceneId,
  };
}
