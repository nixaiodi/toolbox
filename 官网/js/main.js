/* 工具箱官网 — 动效引擎 v2
   弹簧曲线 + 可交互 EdgeDock + 全功能编排 */

(() => {
  "use strict";

  const reduceMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const clamp = (v, a, b) => Math.min(b, Math.max(a, v));

  /* ---------- premium easings ---------- */
  const E = {
    expo: "cubic-bezier(0.16, 1, 0.3, 1)",
    quint: "cubic-bezier(0.22, 1, 0.36, 1)",
    inOut: "cubic-bezier(0.83, 0, 0.17, 1)",
    spring: "cubic-bezier(0.34, 1.45, 0.64, 1)",
    soft: "cubic-bezier(0.34, 1.2, 0.64, 1)",
    pull: "cubic-bezier(0.2, 0.9, 0.2, 1)",
  };

  /* ---------- scroll chrome ---------- */
  const progress = $("#progress");
  const spineFill = $("#spineFill");
  const nav = $("#nav");
  let lastY = 0;

  function onScroll() {
    const max = document.documentElement.scrollHeight - innerHeight;
    const p = max > 0 ? scrollY / max : 0;
    if (progress) progress.style.width = `${p * 100}%`;
    if (spineFill) spineFill.style.height = `${p * 100}%`;
    if (nav) {
      if (scrollY > 140 && scrollY > lastY + 4) nav.classList.add("is-hidden");
      else if (scrollY < lastY - 4 || scrollY <= 80) nav.classList.remove("is-hidden");
    }
    lastY = scrollY;
  }
  addEventListener("scroll", onScroll, { passive: true });
  onScroll();

  // active nav
  const navLinks = $$(".nav-links a");
  $$("section[id]").forEach((s) => {
    const io = new IntersectionObserver(
      (entries) => {
        entries.forEach((en) => {
          if (!en.isIntersecting) return;
          navLinks.forEach((a) => a.classList.toggle("is-active", a.getAttribute("href") === `#${s.id}`));
        });
      },
      { rootMargin: "-40% 0px -50% 0px" }
    );
    io.observe(s);
  });

  // section reveal with sibling stagger via CSS
  new IntersectionObserver(
    (entries) => {
      entries.forEach((en) => {
        if (en.isIntersecting) en.target.classList.add("is-in");
      });
    },
    { threshold: 0.15 }
  );
  const revealIO = new IntersectionObserver(
    (entries) => {
      entries.forEach((en) => {
        if (en.isIntersecting) en.target.classList.add("is-in");
      });
    },
    { threshold: 0.15 }
  );
  $$(".feature, .quality, .download").forEach((el) => revealIO.observe(el));
  requestAnimationFrame(() => $("#hero")?.classList.add("is-in"));

  // clock
  const clock = $("#heroClock");
  if (clock) {
    const tick = () => {
      const d = new Date();
      clock.textContent = `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
    };
    tick();
    setInterval(tick, 30000);
  }

  /* ---------- demo scheduler ---------- */
  const demos = new Map();
  const running = new Map();

  function registerDemo(id, factory) {
    demos.set(id, factory);
  }
  function stopDemo(id) {
    const r = running.get(id);
    if (!r) return;
    r.alive = false;
    running.delete(id);
  }
  async function playDemo(id) {
    stopDemo(id);
    const factory = demos.get(id);
    if (!factory) return;
    const ctx = { alive: true };
    running.set(id, ctx);
    try {
      await factory(ctx);
    } catch (e) {
      if (ctx.alive) console.warn(id, e);
    }
  }

  const demoObs = new IntersectionObserver(
    (entries) => {
      entries.forEach((en) => {
        const id = en.target.dataset.feature || en.target.id;
        if (en.isIntersecting) playDemo(id);
        else stopDemo(id);
      });
    },
    { threshold: 0.32 }
  );
  $$("[data-feature]").forEach((el) => demoObs.observe(el));

  const heroObs = new IntersectionObserver(
    (entries) => {
      entries.forEach((en) => {
        if (en.isIntersecting) playDemo("hero");
        else stopDemo("hero");
      });
    },
    { threshold: 0.28 }
  );
  const heroEl = $("#hero");
  if (heroEl) heroObs.observe(heroEl);

  $$(".replay").forEach((btn) => {
    btn.addEventListener("click", () => {
      btn.classList.add("is-pulse");
      setTimeout(() => btn.classList.remove("is-pulse"), 400);
      playDemo(btn.dataset.replay);
    });
  });

  /* ---------- helpers ---------- */
  function setCaption(el, text) {
    if (!el || el.textContent === text) return;
    el.textContent = text;
    el.classList.remove("cap-flip");
    void el.offsetWidth;
    el.classList.add("cap-flip");
  }

  function showCursor(cursor, xPct, yPct) {
    if (!cursor) return;
    cursor.classList.add("is-on");
    cursor.style.left = `${xPct}%`;
    cursor.style.top = `${yPct}%`;
  }
  function hideCursor(cursor) {
    cursor?.classList.remove("is-on");
  }
  function moveCursor(cursor, xPct, yPct, ms = 600) {
    if (!cursor) return;
    cursor.classList.add("is-on");
    cursor.style.transition = `left ${ms}ms ${E.expo}, top ${ms}ms ${E.expo}, opacity 0.2s`;
    cursor.style.left = `${xPct}%`;
    cursor.style.top = `${yPct}%`;
  }

  function anim(el, keyframes, opts) {
    if (!el || reduceMotion) return Promise.resolve();
    const a = el.animate(keyframes, { fill: "forwards", ...opts });
    return a.finished.catch(() => {});
  }

  function tween(from, to, ms, easeFn) {
    return new Promise((resolve) => {
      if (reduceMotion) {
        resolve(to);
        return;
      }
      const t0 = performance.now();
      const step = (t) => {
        const p = clamp((t - t0) / ms, 0, 1);
        const e = easeFn ? easeFn(p) : 1 - Math.pow(1 - p, 4);
        const v = from + (to - from) * e;
        if (p < 1) requestAnimationFrame(step);
        else resolve(to);
      };
      requestAnimationFrame(step);
    });
  }

  /* ============================================================
     INTERACTIVE EDGE DOCK — shared engine
     真拖拽：靠近左缘冰蓝磁吸 → 贴边暖金 → 松手吸附成线
     ============================================================ */
  function makeEdgeDock(opts) {
    const {
      screen,
      desk,
      win,
      winBar,
      title,
      magnet,
      strip,
      list,
      peek,
      lock,
      cursor,
      caption,
      home = { left: 38, top: 22, width: 48 },
      edge = "left",
      hintText,
    } = opts;

    let docked = false;
    let dragging = false;
    let pinned = false;
    let idleTimer = null;
    let userActive = false;
    let autoRunning = false;
    let raf = 0;

    const DESK_PAD = 2; // %
    const SENSE = 16; // % 感应区（对应 60pt 观感）
    const READY = 6; // % 贴边就绪（对应 5pt）
    const DOCK_OUT = edge === "left" ? -42 : 98;

    function deskRect() {
      return desk.getBoundingClientRect();
    }

    function place(left, top, width, transition = "") {
      win.style.transition = transition;
      win.style.left = `${left}%`;
      win.style.top = `${top}%`;
      if (width != null) win.style.width = `${width}%`;
    }

    function markUser() {
      userActive = true;
      autoRunning = false;
      clearTimeout(idleTimer);
      idleTimer = setTimeout(() => {
        userActive = false;
      }, 10000);
    }

    async function waitUntilIdle(ctx) {
      while (ctx.alive && (userActive || dragging)) {
        await wait(200);
      }
    }

    /** auto-demo sleep; aborts as soon as user takes over */
    async function autoWait(ms, ctx) {
      const t0 = performance.now();
      while (ctx.alive && performance.now() - t0 < ms) {
        if (userActive || dragging) return false;
        await wait(50);
      }
      return ctx.alive && !userActive && !dragging;
    }

    function clearMagnet() {
      magnet?.classList.remove("is-on", "is-ready", "is-pull");
    }

    function hidePanels() {
      list && (list.hidden = true);
      peek && (peek.hidden = true);
      strip?.classList.remove("is-hit");
    }

    function dockWindow(fromPull = false) {
      docked = true;
      clearMagnet();
      hidePanels();
      const dist = Math.abs(parseFloat(win.style.left || home.left) - DOCK_OUT);
      const dur = clamp(320 + dist * 4, 380, 620);
      place(DOCK_OUT, home.top, home.width, `left ${dur}ms ${E.expo}, opacity 280ms ease, width 320ms ${E.expo}, filter 300ms ease`);
      win.style.opacity = "0.01";
      win.style.filter = "none";
      win.style.pointerEvents = "none";
      strip?.classList.add("is-on");
      if (title) title.textContent = "已吸附";
      hideCursor(cursor);
      if (caption) {
        setCaption(caption, fromPull ? "磁吸捕获 · 已收成边条" : "松手 · 吸附成线");
      }
    }

    function undock() {
      docked = false;
      hidePanels();
      place(home.left, home.top, home.width, `left 520ms ${E.spring}, opacity 320ms ease, width 400ms ${E.soft}`);
      win.style.opacity = "1";
      win.style.pointerEvents = "auto";
      strip?.classList.remove("is-on");
      if (title) title.textContent = "已取回";
      if (caption) setCaption(caption, "单击 · 窗口平滑回位");
    }

    // ---- drag (real interaction) ----
    function onPointerDown(e) {
      if (docked) return;
      if (!winBar.contains(e.target) && e.target !== win) return;
      e.preventDefault();
      markUser();
      autoRunning = false;
      dragging = true;
      win.setPointerCapture?.(e.pointerId);
      win.style.transition = "none";
      win.style.filter = "drop-shadow(0 18px 36px rgba(0,0,0,0.45))";
      win.style.zIndex = "6";
      const r = deskRect();
      const wr = win.getBoundingClientRect();
      const grabX = e.clientX - wr.left;
      const grabY = e.clientY - wr.top;
      hideCursor(cursor);
      if (caption) setCaption(caption, "拖动窗口 · 靠近左缘吸附");

      const move = (ev) => {
        if (!dragging) return;
        const x = ev.clientX - r.left - grabX;
        const y = ev.clientY - r.top - grabY;
        const leftPct = (x / r.width) * 100;
        const topPct = (y / r.height) * 100;
        const clampedLeft = clamp(leftPct, -10, 88);
        const clampedTop = clamp(topPct, 8, 70);
        place(clampedLeft, clampedTop, home.width);

        // magnetic feel
        const dist = clampedLeft; // distance from left edge in %
        if (dist < READY) {
          magnet?.classList.add("is-on", "is-ready", "is-pull");
          // physical pull toward edge
          const pull = (READY - dist) * 0.35;
          place(clampedLeft - pull, clampedTop, home.width);
          if (title) title.textContent = "贴边就绪 · 松手吸附";
          if (caption) setCaption(caption, "贴边 5pt · 暖金呼吸");
        } else if (dist < SENSE) {
          magnet?.classList.add("is-on", "is-pull");
          magnet?.classList.remove("is-ready");
          const pull = (SENSE - dist) * 0.08;
          place(clampedLeft - pull, clampedTop, home.width);
          if (title) title.textContent = "磁吸中…";
          if (caption) setCaption(caption, "冰蓝磁吸跟手 · 60pt 感应区");
        } else {
          clearMagnet();
          if (title) title.textContent = "拖到左边缘";
          if (caption) setCaption(caption, "拖动窗口 · 靠近左缘吸附");
        }
      };

      const up = () => {
        if (!dragging) return;
        dragging = false;
        document.removeEventListener("pointermove", move);
        document.removeEventListener("pointerup", up);
        document.removeEventListener("pointercancel", up);
        win.releasePointerCapture?.(e.pointerId);
        win.style.filter = "";
        win.style.zIndex = "4";
        const left = parseFloat(win.style.left || home.left);
        if (left < READY + 2) {
          dockWindow(true);
        } else {
          clearMagnet();
          place(left, home.top, home.width, `left 380ms ${E.soft}, top 380ms ${E.soft}`);
          if (title) title.textContent = "拖到左边缘";
          if (caption) setCaption(caption, "拖动窗口 · 靠近左缘吸附");
        }
        markUser();
      };

      document.addEventListener("pointermove", move);
      document.addEventListener("pointerup", up);
      document.addEventListener("pointercancel", up);
    }

    // pause auto when pointer is inside the stage
    screen?.addEventListener("pointerenter", () => {
      markUser();
    });
    screen?.addEventListener("pointerdown", () => {
      markUser();
      autoRunning = false;
    });

    winBar?.addEventListener("pointerdown", onPointerDown);

    // strip interactions — 列表只在悬停边条/列表时出现
    strip?.addEventListener("mouseenter", () => {
      if (!docked || autoRunning) return;
      markUser();
      strip.classList.add("is-hit");
      list && (list.hidden = false);
      if (caption) setCaption(caption, "悬停边条 · 彩色会话线");
    });
    const tryHidePanels = () => {
      if (autoRunning || !docked) {
        if (!docked) hidePanels();
        return;
      }
      setTimeout(() => {
        if (autoRunning) return;
        if (!docked) {
          hidePanels();
          return;
        }
        if (!list?.matches(":hover") && !peek?.matches(":hover") && !strip.matches(":hover")) {
          hidePanels();
        }
      }, 160);
    };
    strip?.addEventListener("mouseleave", tryHidePanels);
    list?.addEventListener("mouseleave", tryHidePanels);

    list?.addEventListener("mouseover", (e) => {
      const item = e.target.closest(".edge-item");
      if (!item) return;
      markUser();
      $$(".edge-item", list).forEach((i) => i.classList.toggle("is-active", i === item));
      peek && (peek.hidden = false);
      if (caption) setCaption(caption, "悬停线条 · peek 预览");
    });

    const restoreFromList = () => {
      if (pinned) {
        if (caption) setCaption(caption, "已钉住 · ⌃⌥ 解除后取回");
        lock?.animate(
          [
            { transform: "translateX(-50%) scale(1)" },
            { transform: "translateX(-50%) scale(1.06)" },
            { transform: "translateX(-50%) scale(1)" },
          ],
          { duration: 360, easing: E.spring }
        );
        return;
      }
      markUser();
      hidePanels();
      undock();
    };
    list?.addEventListener("click", (e) => {
      e.stopPropagation();
      restoreFromList();
    });
    strip?.addEventListener("click", (e) => {
      e.stopPropagation();
      markUser();
      if (!docked) {
        const left = parseFloat(win.style.left || home.left);
        if (left < READY + 4) dockWindow(true);
        return;
      }
      // 直接取回，不先闪列表
      restoreFromList();
    });

    // pin toggle via keyboard on screen focus
    screen?.addEventListener("keydown", (e) => {
      if (e.ctrlKey && e.altKey) {
        e.preventDefault();
        pinned = !pinned;
        lock && (lock.hidden = !pinned);
        if (caption) setCaption(caption, pinned ? "⌃⌥ 钉住 · 防误触" : "已解除钉住");
      }
    });

    // ---- auto demo (when user idle) ----
    async function autoLoop(ctx) {
      if (userActive || dragging) return;
      autoRunning = true;
      pinned = false;
      lock && (lock.hidden = true);
      list && (list.hidden = true);
      peek && (peek.hidden = true);
      clearMagnet();
      strip?.classList.remove("is-on", "is-hit");
      place(home.left, home.top, home.width);
      win.style.opacity = "1";
      win.style.pointerEvents = "auto";
      if (title) title.textContent = "拖到左边缘";
      setCaption(caption, "拖向左缘 · 可亲手拖拽试试");
      hideCursor(cursor);
      if (!(await autoWait(700, ctx))) return;

      moveCursor(cursor, home.left + 8, home.top + 4, 220);
      if (!(await autoWait(280, ctx))) return;

      setCaption(caption, "进入感应区 · 冰蓝磁吸跟手");
      moveCursor(cursor, 8, 48, 900);
      magnet?.classList.add("is-on", "is-pull");
      place(4, home.top, home.width, `left 900ms ${E.pull}, top 900ms ${E.pull}`);
      if (!(await autoWait(920, ctx))) return;

      setCaption(caption, "贴边 5pt · 暖金呼吸就绪");
      magnet?.classList.add("is-ready");
      place(DESK_PAD, home.top, home.width, `left 360ms ${E.quint}`);
      if (!(await autoWait(480, ctx))) return;

      dockWindow(true);
      hideCursor(cursor);
      if (!(await autoWait(900, ctx))) return;

      setCaption(caption, "悬停边条 · 展开会话线");
      showCursor(cursor, 4, 48);
      strip?.classList.add("is-hit");
      if (!(await autoWait(320, ctx))) return;
      list && (list.hidden = false);
      if (!(await autoWait(720, ctx))) return;

      setCaption(caption, "悬停线条 · peek 滑出预览");
      peek && (peek.hidden = false);
      $$(".edge-item", list || []).forEach((i, idx) => i.classList.toggle("is-active", idx === 0));
      if (!(await autoWait(950, ctx))) return;

      setCaption(caption, "⌃⌥ 钉住 · 防误触");
      peek && (peek.hidden = true);
      list && (list.hidden = true);
      lock && (lock.hidden = false);
      pinned = true;
      if (!(await autoWait(900, ctx))) return;

      setCaption(caption, "再按解除 · 单击取回");
      pinned = false;
      lock && (lock.hidden = true);
      undock();
      hideCursor(cursor);
      await autoWait(1500, ctx);
      autoRunning = false;
    }

    return { autoLoop, waitUntilIdle, isBusy: () => dragging || userActive };
  }

  /* ============================================================
     HERO — interactive EdgeDock (right edge feel via left dock)
     ============================================================ */
  registerDemo("hero", async (ctx) => {
    const win = $("#heroWin");
    if (!win) return;
    const dock = makeEdgeDock({
      screen: $("#heroScreen"),
      desk: win.parentElement,
      win,
      winBar: $(".win-bar", win),
      title: $(".win-title", win),
      magnet: $("#heroMagnet"),
      strip: $("#heroStrip"),
      list: $("#heroList"),
      peek: $("#heroPeek"),
      lock: null,
      cursor: $("#heroCursor"),
      caption: $("#heroCaption"),
      home: { left: 18, top: 22, width: 46 },
    });
    while (ctx.alive) {
      await dock.waitUntilIdle(ctx);
      if (!ctx.alive) break;
      await dock.autoLoop(ctx);
      if (!ctx.alive) break;
      await wait(600);
    }
  });

  /* ============================================================
     01 EDGE DOCK — interactive
     ============================================================ */
  registerDemo("edgedock", async (ctx) => {
    const win = $("#dockWin");
    if (!win) return;
    const dock = makeEdgeDock({
      screen: $("#dockScreen"),
      desk: win.parentElement,
      win,
      winBar: $(".win-bar", win),
      title: $("#dockWinTitle"),
      magnet: $("#dockMagnet"),
      strip: $("#dockStrip"),
      list: $("#dockList"),
      peek: $("#dockPeek"),
      lock: $("#dockLock"),
      cursor: $("#dockCursor"),
      caption: $("#dockCaption"),
      home: { left: 38, top: 22, width: 48 },
    });
    while (ctx.alive) {
      await dock.waitUntilIdle(ctx);
      if (!ctx.alive) break;
      await dock.autoLoop(ctx);
      if (!ctx.alive) break;
      await wait(700);
    }
  });

  /* ============================================================
     02 ARRANGE — spring snap
     ============================================================ */
  registerDemo("arrange", async (ctx) => {
    const win = $("#arrangeWin");
    const bar = $("#snapBar");
    const zone = $("#zoneHl");
    const cursor = $("#arrangeCursor");
    const caption = $("#arrangeCaption");
    if (!win || !bar) return;

    const segs = $$(".snap-seg", bar);

    const clear = () => {
      win.classList.remove("to-left", "to-right", "to-full", "to-orig", "is-lift");
      zone?.classList.remove("left", "right", "full");
      segs.forEach((s) => s.classList.remove("is-hot"));
    };

    const sequence = [
      { zone: "left", cls: "to-left", cap: "悬停左段 · 放大 0.22s" },
      { zone: "full", cls: "to-full", cap: "全屏落位 · 弹簧收束" },
      { zone: "right", cls: "to-right", cap: "右半屏 · 松手生效" },
      { zone: null, cls: "to-orig", cap: "120s 内同区再 Snap · 撤销" },
    ];

    while (ctx.alive) {
      clear();
      bar.classList.remove("is-on");
      setCaption(caption, "拖标题栏到屏幕顶部 1/50");
      moveCursor(cursor, 45, 55, 100);
      await wait(520);
      if (!ctx.alive) break;

      win.classList.add("is-lift");
      moveCursor(cursor, 48, 6, 780);
      win.style.transition = `left 780ms ${E.pull}, top 780ms ${E.pull}, width 500ms ${E.soft}, height 500ms ${E.soft}`;
      win.style.top = "12%";
      await wait(800);
      if (!ctx.alive) break;

      bar.classList.add("is-on");
      // bar spring in via CSS
      setCaption(caption, "三段 Snap 条弹出 · 440×24");
      await wait(720);

      for (const step of sequence) {
        if (!ctx.alive) break;
        setCaption(caption, step.cap);
        // cursor slides to segment
        const cx = step.zone === "left" ? 38 : step.zone === "full" ? 48 : step.zone === "right" ? 58 : 48;
        moveCursor(cursor, cx, 10, 280);
        segs.forEach((s) => s.classList.toggle("is-hot", s.dataset.zone === step.zone));
        await wait(380);
        zone?.classList.remove("left", "right", "full");
        if (step.zone) zone?.classList.add(step.zone);
        win.classList.remove("to-left", "to-right", "to-full", "to-orig");
        win.classList.add(step.cls);
        // slight overshoot pulse on settle
        anim(
          win,
          [
            { transform: "scale(1.012)" },
            { transform: "scale(1)" },
          ],
          { duration: 420, easing: E.spring }
        );
        await wait(1050);
      }

      if (!ctx.alive) break;
      bar.classList.remove("is-on");
      win.classList.remove("is-lift");
      hideCursor(cursor);
      setCaption(caption, "访达窗口会忽略并轻提示");
      await wait(1200);
    }
  });

  /* ============================================================
     03 MISSION CONTROL
     ============================================================ */
  registerDemo("mission", async (ctx) => {
    const screen = $("#mcScreen");
    const thumbs = $$(".mc-thumb", screen);
    const cursor = $("#mcCursor");
    const caption = $("#mcCaption");
    const kbd = $("#mcKbd");
    if (!thumbs.length) return;

    const focusThumb = (el) => {
      thumbs.forEach((t) => t.classList.remove("is-focus", "is-closing"));
      el?.classList.add("is-focus");
    };

    while (ctx.alive) {
      screen?.classList.remove("is-live");
      thumbs.forEach((t) => {
        t.classList.remove("is-focus", "is-closing");
        t.style.transform = "";
      });
      if (kbd) kbd.hidden = true;
      setCaption(caption, "进入调度中心 · 缩略图网格");
      hideCursor(cursor);
      await wait(30);
      screen?.classList.add("is-live");
      await wait(980);
      if (!ctx.alive) break;

      const target = thumbs[1] || thumbs[0];
      moveCursor(cursor, 62, 42, 420);
      await wait(420);
      focusThumb(target);
      setCaption(caption, "悬停缩略图 · 交通灯胶囊浮现");
      await wait(1100);
      if (!ctx.alive) break;

      // click close button
      const closeBtn = $(".tl.close", target);
      if (closeBtn) moveCursor(cursor, 58, 28, 280);
      setCaption(caption, "点击关闭 · 或 ⌘Q / ⌘W");
      if (kbd) kbd.hidden = false;
      await wait(480);
      anim(
        closeBtn || target,
        [{ transform: "scale(1)" }, { transform: "scale(0.75)" }, { transform: "scale(1)" }],
        { duration: 280, easing: E.spring }
      );
      target.classList.add("is-closing");
      await wait(480);
      if (!ctx.alive) break;

      const next = thumbs[2] || thumbs[0];
      focusThumb(next);
      setCaption(caption, "移向下一窗 · 同样可操作");
      moveCursor(cursor, 35, 72, 520);
      await wait(900);
      if (!ctx.alive) break;

      setCaption(caption, "最大化胶囊 · 瞬间填满");
      next.style.transition = `transform 420ms ${E.spring}`;
      next.style.transform = "scale(1.1)";
      await wait(500);
      next.style.transform = "";
      await wait(850);

      if (kbd) kbd.hidden = true;
      hideCursor(cursor);
      await wait(600);
    }
  });

  /* ============================================================
     04 CAPTURE
     ============================================================ */
  registerDemo("capture", async (ctx) => {
    const march = $("#capMarch");
    const size = $("#capSize");
    const toolbar = $("#capToolbar");
    const anno = $("#capAnno");
    const pin = $("#capPin");
    const history = $("#capHistory");
    const cursor = $("#capCursor");
    const caption = $("#capCaption");
    if (!march || !anno) return;

    const tools = $$(".tool", toolbar);

    const clearAnno = () => {
      anno.innerHTML = "";
    };

    while (ctx.alive) {
      march.classList.remove("is-on");
      march.style.width = "0px";
      march.style.height = "0px";
      if (size) size.textContent = "0 × 0";
      if (toolbar) toolbar.hidden = true;
      if (pin) pin.hidden = true;
      if (history) history.hidden = true;
      clearAnno();
      tools.forEach((t) => t.classList.toggle("is-on", t.dataset.tool === "rect"));
      hideCursor(cursor);
      setCaption(caption, "⌥A · 冻结帧进入选区");
      await wait(720);
      if (!ctx.alive) break;

      // veil flash
      anim(
        march,
        [{ opacity: 0 }, { opacity: 1 }],
        { duration: 180, easing: "ease-out" }
      );

      setCaption(caption, "拖出区域选框");
      march.classList.add("is-on");
      showCursor(cursor, 22, 28);
      moveCursor(cursor, 22, 28, 120);
      await wait(200);
      moveCursor(cursor, 62, 58, 850);
      march.style.transition = `width 850ms ${E.pull}, height 850ms ${E.pull}`;
      march.style.width = "48%";
      march.style.height = "42%";
      if (size) size.textContent = "720 × 480";
      await wait(920);
      if (!ctx.alive) break;

      // selection settle
      anim(
        march,
        [{ transform: "scale(1.01)" }, { transform: "scale(1)" }],
        { duration: 280, easing: E.spring }
      );

      setCaption(caption, "工具栏弹出 · 标注即刻可用");
      if (toolbar) toolbar.hidden = false;
      await wait(900);
      if (!ctx.alive) break;

      // tools stagger highlight
      const flashTool = async (name) => {
        tools.forEach((t) => t.classList.toggle("is-on", t.dataset.tool === name));
        const el = tools.find((t) => t.dataset.tool === name);
        anim(el, [{ transform: "scale(0.85)" }, { transform: "scale(1.12)" }, { transform: "scale(1)" }], {
          duration: 360,
          easing: E.spring,
        });
      };

      /** 用真实路径长度描边，保证闭合图形画满一圈 */
      const strokeIn = (el, ms = 850) => {
        el.classList.add("draw");
        anno.appendChild(el);
        let len = 800;
        try {
          len = el.getTotalLength() || 800;
        } catch (_) {}
        el.style.strokeDasharray = String(len);
        el.style.strokeDashoffset = String(len);
        if (reduceMotion) {
          el.style.strokeDashoffset = "0";
          return Promise.resolve();
        }
        return new Promise((resolve) => {
          const done = () => {
            el.style.strokeDashoffset = "0";
            resolve();
          };
          try {
            const a = el.animate(
              [{ strokeDashoffset: `${len}` }, { strokeDashoffset: "0" }],
              { duration: ms, easing: "cubic-bezier(0.16,1,0.3,1)", fill: "forwards" }
            );
            a.finished.then(done).catch(done);
          } catch (_) {
            // fallback: direct transition
            el.style.transition = `stroke-dashoffset ${ms}ms cubic-bezier(0.16,1,0.3,1)`;
            requestAnimationFrame(() => {
              el.style.strokeDashoffset = "0";
            });
            setTimeout(done, ms + 30);
          }
        });
      };

      setCaption(caption, "矩形标注 · 描边绘制");
      await flashTool("rect");
      // 用 path 画圆角矩形，getTotalLength 最可靠
      const rect = document.createElementNS("http://www.w3.org/2000/svg", "path");
      rect.setAttribute(
        "d",
        "M46 30 H234 A6 6 0 0 1 240 36 V144 A6 6 0 0 1 234 150 H46 A6 6 0 0 1 40 144 V36 A6 6 0 0 1 46 30 Z"
      );
      rect.setAttribute("fill", "none");
      rect.setAttribute("stroke", "#ff6b8a");
      rect.setAttribute("stroke-width", "2.5");
      rect.setAttribute("stroke-linejoin", "round");
      await strokeIn(rect, 900);
      await wait(200);
      if (!ctx.alive) break;

      setCaption(caption, "箭头指向重点");
      await flashTool("arrow");
      const arrow = document.createElementNS("http://www.w3.org/2000/svg", "path");
      arrow.setAttribute("d", "M280 180 L200 120");
      arrow.setAttribute("stroke", "#5ac8fa");
      arrow.setAttribute("stroke-width", "2.5");
      arrow.setAttribute("fill", "none");
      arrow.setAttribute("stroke-linecap", "round");
      const head = document.createElementNS("http://www.w3.org/2000/svg", "path");
      head.setAttribute("d", "M200 120 L214 124 M200 120 L208 136");
      head.setAttribute("stroke", "#5ac8fa");
      head.setAttribute("stroke-width", "2.5");
      head.setAttribute("fill", "none");
      head.setAttribute("stroke-linecap", "round");
      await strokeIn(arrow, 550);
      await strokeIn(head, 350);
      await wait(300);
      if (!ctx.alive) break;
      if (!ctx.alive) break;

      setCaption(caption, "序号批注");
      await flashTool("num");
      const t1 = document.createElementNS("http://www.w3.org/2000/svg", "text");
      t1.setAttribute("x", "48");
      t1.setAttribute("y", "24");
      t1.setAttribute("class", "badge-num");
      t1.textContent = "1";
      anno.appendChild(t1);
      requestAnimationFrame(() => t1.classList.add("is-on"));
      await wait(680);
      if (!ctx.alive) break;

      setCaption(caption, "马赛克遮住敏感区");
      await flashTool("mosaic");
      const mosaic = document.createElementNS("http://www.w3.org/2000/svg", "rect");
      mosaic.setAttribute("x", "90");
      mosaic.setAttribute("y", "55");
      mosaic.setAttribute("width", "90");
      mosaic.setAttribute("height", "40");
      mosaic.setAttribute("fill", "rgba(90,200,250,0.15)");
      mosaic.setAttribute("stroke", "rgba(90,200,250,0.4)");
      mosaic.classList.add("mosaic-in");
      anno.appendChild(mosaic);
      await wait(820);
      if (!ctx.alive) break;

      setCaption(caption, "⌥T 贴图 · 钉在桌面对照");
      await flashTool("pin");
      if (pin) pin.hidden = false;
      await wait(1000);
      if (!ctx.alive) break;

      setCaption(caption, "历史库 · 按需保留与清理");
      if (history) history.hidden = false;
      await wait(1200);
    }
  });

  /* ============================================================
     05 CLIPBOARD
     ============================================================ */
  registerDemo("clipboard", async (ctx) => {
    const panel = $("#clipPanel");
    const filters = $("#clipFilters");
    const list = $("#clipList");
    const ghost = $("#pasteGhost");
    const slot = $("#pasteSlot");
    const cursor = $("#clipCursor");
    const caption = $("#clipCaption");
    const hot = $("#clipHot");
    if (!panel || !list) return;

    const items = $$(".clip-item", list);
    const chips = $$(".chip", filters);

    const select = (type) => {
      items.forEach((it) => {
        const on = type === "all" || it.dataset.type === type;
        it.classList.toggle("is-hide", !on);
      });
    };

    while (ctx.alive) {
      panel.classList.remove("is-on");
      if (ghost) ghost.hidden = true;
      hot?.classList.remove("is-off");
      chips.forEach((c) => c.classList.toggle("is-on", c.dataset.f === "all"));
      items.forEach((it, i) => it.classList.toggle("is-sel", i === 0));
      select("all");
      const pasted = slot?.querySelector(".pasted");
      pasted?.remove();
      const caret = slot?.querySelector(".caret");
      if (!caret) {
        const c = document.createElement("span");
        c.className = "caret";
        slot?.appendChild(c);
      }
      hideCursor(cursor);
      setCaption(caption, "⌥V · 全局呼出面板");
      await wait(820);
      if (!ctx.alive) break;

      showCursor(cursor, 70, 40);
      hot?.classList.add("is-off");
      panel.classList.add("is-on");
      // stagger items
      items.forEach((it, i) => {
        it.style.animation = `clip-in 0.45s ${E.expo} ${0.05 * i}s backwards`;
      });
      setCaption(caption, "面板弹出 · 条目错落入场");
      await wait(920);
      if (!ctx.alive) break;

      setCaption(caption, "筛选 · 图片");
      chips.forEach((c) => c.classList.toggle("is-on", c.dataset.f === "image"));
      select("image");
      moveCursor(cursor, 78, 38, 350);
      await wait(900);
      if (!ctx.alive) break;

      setCaption(caption, "筛选 · 全部");
      chips.forEach((c) => c.classList.toggle("is-on", c.dataset.f === "all"));
      select("all");
      await wait(700);
      if (!ctx.alive) break;

      setCaption(caption, "↑↓ 选择 · 来源与时间可见");
      items.forEach((it) => it.classList.remove("is-sel"));
      items[2]?.classList.add("is-sel");
      moveCursor(cursor, 72, 58, 400);
      await wait(700);
      if (!ctx.alive) break;

      items.forEach((it) => it.classList.remove("is-sel"));
      items[0]?.classList.add("is-sel");
      setCaption(caption, "↩ 点击 · 写回剪贴板并粘贴");
      await wait(400);
      if (!ctx.alive) break;

      if (ghost) {
        ghost.hidden = false;
        ghost.textContent = items[0]?.dataset.paste || "已粘贴";
        ghost.style.left = "70%";
        ghost.style.top = "40%";
        ghost.style.opacity = "1";
        ghost.style.transition = `left 620ms ${E.expo}, top 620ms ${E.expo}, opacity 280ms ease 380ms, transform 620ms ${E.expo}`;
        ghost.style.transform = "scale(1)";
        await wait(20);
        ghost.style.left = "22%";
        ghost.style.top = "52%";
        ghost.style.opacity = "0";
        ghost.style.transform = "scale(0.92)";
        await wait(640);
        ghost.hidden = true;
        ghost.style.opacity = "1";
        ghost.style.transform = "";
      }

      if (slot && !slot.querySelector(".pasted")) {
        const p = document.createElement("span");
        p.className = "pasted";
        p.textContent = items[0]?.dataset.paste || "Q3 目标已对齐…";
        slot.prepend(p);
        slot.querySelector(".caret")?.remove();
        anim(p, [{ opacity: 0, transform: "translateY(4px)" }, { opacity: 1, transform: "none" }], {
          duration: 360,
          easing: E.expo,
        });
      }

      setCaption(caption, "已粘贴到文档");
      await wait(1400);
    }
  });

  /* ============================================================
     06 CLEAN
     ============================================================ */
  registerDemo("clean", async (ctx) => {
    const kb = $("#kb");
    const hud = $("#cleanHud");
    const ring = $("#ringFill");
    const pill = $("#lockPill");
    const pillText = $("#lockText");
    const holdBtn = $("#holdBtn");
    const holdLabel = $("#holdLabel");
    const caption = $("#cleanCaption");
    if (!kb) return;

    let holdTimer = null;
    let holding = false;
    let unlocked = false;
    const CIRC = 327;

    const setRing = (p) => {
      if (ring) ring.style.strokeDashoffset = String(CIRC * (1 - p));
    };

    const lockAll = () => {
      unlocked = false;
      kb.classList.add("is-locked");
      kb.classList.remove("is-unlocking");
      pill?.classList.remove("is-unlocked");
      if (pillText) pillText.textContent = "键盘已锁定 · 触控板不受影响";
      if (holdLabel) holdLabel.textContent = "按住 · 模拟 ⌘L";
      hud?.classList.remove("is-on");
      setRing(0);
      // keys dim cascade
      $$(".key", kb).forEach((k, i) => {
        k.style.transitionDelay = `${i * 12}ms`;
      });
    };

    const startHold = () => {
      if (unlocked) return;
      holding = true;
      holdBtn?.classList.add("is-holding");
      hud?.classList.add("is-on");
      kb?.classList.add("is-unlocking");
      setCaption(caption, "长按 ⌘L · 进度环计时 3s");
      const t0 = performance.now();
      const tick = (t) => {
        if (!holding || !ctx.alive) return;
        const p = clamp((t - t0) / 3000, 0, 1);
        setRing(p);
        if (p >= 1) {
          unlocked = true;
          holding = false;
          holdBtn?.classList.remove("is-holding");
          kb?.classList.remove("is-locked", "is-unlocking");
          pill?.classList.add("is-unlocked");
          if (pillText) pillText.textContent = "已解锁 · 键盘恢复";
          if (holdLabel) holdLabel.textContent = "已解锁";
          setCaption(caption, "进度环转满 · 键盘恢复");
          anim(hud, [{ transform: "translateX(-50%) scale(1)" }, { transform: "translateX(-50%) scale(1.08)" }, { transform: "translateX(-50%) scale(1)" }], {
            duration: 420,
            easing: E.spring,
          });
        } else {
          holdTimer = requestAnimationFrame(tick);
        }
      };
      holdTimer = requestAnimationFrame(tick);
    };

    const endHold = () => {
      if (!holding) return;
      holding = false;
      holdBtn?.classList.remove("is-holding");
      kb?.classList.remove("is-unlocking");
      if (holdTimer) cancelAnimationFrame(holdTimer);
      if (!unlocked) {
        setRing(0);
        hud?.classList.remove("is-on");
        setCaption(caption, "中途松手 · 进度作废");
      }
    };

    holdBtn?.addEventListener("pointerdown", (e) => {
      e.preventDefault();
      startHold();
    });
    addEventListener("pointerup", endHold);
    holdBtn?.addEventListener("pointerleave", endHold);

    while (ctx.alive) {
      lockAll();
      setCaption(caption, "开启清理模式 · 全键盘拦截");
      await wait(1200);
      if (!ctx.alive) break;

      if (!unlocked) {
        setCaption(caption, "自动演示 · 长按 ⌘L 三秒");
        holding = true;
        holdBtn?.classList.add("is-holding");
        hud?.classList.add("is-on");
        kb?.classList.add("is-unlocking");
        const t0 = performance.now();
        await new Promise((resolve) => {
          const tick = (t) => {
            if (!ctx.alive) {
              holding = false;
              resolve();
              return;
            }
            const p = clamp((t - t0) / 3000, 0, 1);
            setRing(p);
            if (p >= 1) {
              unlocked = true;
              holding = false;
              holdBtn?.classList.remove("is-holding");
              kb?.classList.remove("is-locked", "is-unlocking");
              pill?.classList.add("is-unlocked");
              if (pillText) pillText.textContent = "已解锁 · 键盘恢复";
              if (holdLabel) holdLabel.textContent = "已解锁";
              setCaption(caption, "进度环转满 · 解锁完成");
              resolve();
            } else {
              requestAnimationFrame(tick);
            }
          };
          requestAnimationFrame(tick);
        });
      }

      await wait(1800);
      unlocked = false;
      if (holdLabel) holdLabel.textContent = "按住 · 模拟 ⌘L";
    }
  });

  /* ============================================================
     07 SCROLL FLIP
     ============================================================ */
  registerDemo("scrollflip", async (ctx) => {
    const toggle = $("#flipToggle");
    const state = $("#flipState");
    const ball = $("#wheelBall");
    const arrUp = $("#arrUp");
    const arrDown = $("#arrDown");
    const caption = $("#flipCaption");
    if (!toggle) return;

    let flipped = false;
    let lastUser = 0;

    const apply = () => {
      toggle.setAttribute("aria-pressed", flipped ? "true" : "false");
      if (state) state.textContent = flipped ? "已反转" : "原始方向";
      setCaption(
        caption,
        flipped ? "鼠标方向已反转 · 触控板仍自然" : "开启后鼠标方向反转 · 触控板不受影响"
      );
      arrUp?.classList.toggle("is-active", flipped);
      arrDown?.classList.toggle("is-active", !flipped);
      document.querySelector(".pad-glyph")?.classList.toggle("is-flipped", flipped);
      anim(toggle, [{ transform: "scale(0.97)" }, { transform: "scale(1.02)" }, { transform: "scale(1)" }], {
        duration: 380,
        easing: E.spring,
      });
    };

    toggle.onclick = () => {
      flipped = !flipped;
      lastUser = Date.now();
      apply();
    };

    apply();

    while (ctx.alive) {
      if (ball && !reduceMotion) {
        const dir = flipped ? 1 : -1;
        ball.animate(
          [
            { transform: "translateY(0px)" },
            { transform: `translateY(${10 * dir}px)` },
            { transform: "translateY(0px)" },
          ],
          { duration: 900, easing: E.expo }
        );
      }
      await wait(1600);
      if (!ctx.alive) break;
      if (Date.now() - lastUser > 2500) {
        flipped = !flipped;
        apply();
      }
      await wait(1800);
    }
  });

  /* ---------- quality counters ---------- */
  const qObs = new IntersectionObserver(
    (entries) => {
      entries.forEach((en) => {
        if (!en.isIntersecting) return;
        const el = en.target;
        const target = Number(el.dataset.count || el.textContent.replace(/\D/g, "") || 0);
        if (reduceMotion) {
          el.textContent = String(target);
          return;
        }
        const t0 = performance.now();
        const dur = 1000;
        const step = (t) => {
          const p = clamp((t - t0) / dur, 0, 1);
          const eased = 1 - Math.pow(1 - p, 4);
          el.textContent = String(Math.round(target * eased));
          if (p < 1) requestAnimationFrame(step);
        };
        requestAnimationFrame(step);
        qObs.unobserve(el);
      });
    },
    { threshold: 0.4 }
  );
  $$("[data-count]").forEach((el) => qObs.observe(el));

  /* ---------- download ---------- */
  const dlBtn = $("#dlBtn");
  dlBtn?.addEventListener("click", (e) => {
    e.preventDefault();
    const old = dlBtn.textContent;
    dlBtn.textContent = "请从项目构建 · ./build.sh";
    dlBtn.style.opacity = "0.85";
    setTimeout(() => {
      dlBtn.textContent = old;
      dlBtn.style.opacity = "1";
    }, 2200);
  });

  /* ---------- stage hover lift ---------- */
  $$(".screen").forEach((scr) => {
    scr.addEventListener("pointermove", (e) => {
      if (reduceMotion) return;
      const r = scr.getBoundingClientRect();
      const x = (e.clientX - r.left) / r.width - 0.5;
      const y = (e.clientY - r.top) / r.height - 0.5;
      scr.style.setProperty("--tilt-x", `${(-y * 2.5).toFixed(2)}deg`);
      scr.style.setProperty("--tilt-y", `${(x * 3).toFixed(2)}deg`);
    });
    scr.addEventListener("pointerleave", () => {
      scr.style.setProperty("--tilt-x", "0deg");
      scr.style.setProperty("--tilt-y", "0deg");
    });
  });
})();
