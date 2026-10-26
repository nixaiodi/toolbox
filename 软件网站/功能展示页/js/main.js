// 工具箱 · 功能展示页 — 交互脚本
// 只做三件事：滚动揭示、tagline 逐词点亮、导航当前章节与移动端菜单。
// 无框架、无依赖、不监听未节流的 scroll。

(function () {
  'use strict';

  var reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  function ready(fn) {
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', fn, { once: true });
    } else {
      fn();
    }
  }

  /* ── 1. 滚动揭示 ───────────────────────────────────── */
  function initReveal() {
    var items = Array.prototype.slice.call(document.querySelectorAll('.reveal'));
    if (!items.length) return;

    if (reduceMotion || !('IntersectionObserver' in window)) {
      items.forEach(function (el) { el.classList.add('is-in'); });
      return;
    }

    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (!entry.isIntersecting) return;
        entry.target.classList.add('is-in');
        observer.unobserve(entry.target);
      });
    }, { rootMargin: '0px 0px -12% 0px', threshold: 0.12 });

    items.forEach(function (el) { observer.observe(el); });

    // 首屏已在视口里的立刻点亮，别等观察器第一次回调
    items.forEach(function (el) {
      var rect = el.getBoundingClientRect();
      if (rect.top < window.innerHeight && rect.bottom > 0) el.classList.add('is-in');
    });

    // 兜底：2.5 秒后仍未显示的一律显示，绝不留白块
    window.setTimeout(function () {
      items.forEach(function (el) { el.classList.add('is-in'); });
    }, 2500);
  }

  /* ── 2. tagline 逐词点亮 ───────────────────────────── */
  function initTagline() {
    var words = Array.prototype.slice.call(document.querySelectorAll('.tagline .tw'));
    if (!words.length) return;

    if (reduceMotion || !('IntersectionObserver' in window)) {
      words.forEach(function (w) { w.classList.add('is-lit'); });
      return;
    }

    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (!entry.isIntersecting) return;
        var line = entry.target.closest('.tagline__line');
        var siblings = line ? Array.prototype.slice.call(line.querySelectorAll('.tw')) : [];
        siblings.forEach(function (w, index) {
          w.style.transitionDelay = (index * 90) + 'ms';
          w.classList.add('is-lit');
        });
        observer.unobserve(entry.target);
      });
    }, { threshold: 0.4 });

    words.forEach(function (w) { observer.observe(w); });

    // 兜底：进入视口或超时后都要点亮，避免文字一直灰着
    window.setTimeout(function () {
      words.forEach(function (w) { w.classList.add('is-lit'); });
    }, 3000);
  }

  /* ── 3. 导航当前章节 ───────────────────────────────── */
  function initNavState() {
    var links = Array.prototype.slice.call(document.querySelectorAll('.nav__links a[data-nav]'));
    if (!links.length || !('IntersectionObserver' in window)) return;

    var map = {};
    var sections = [];
    links.forEach(function (link) {
      var id = link.getAttribute('href').replace('#', '');
      var section = document.getElementById(id);
      if (!section) return;
      map[id] = link;
      sections.push(section);
    });

    function setCurrent(id) {
      links.forEach(function (link) { link.classList.remove('is-current'); });
      if (map[id]) map[id].classList.add('is-current');
    }

    var observer = new IntersectionObserver(function (entries) {
      var visible = entries.filter(function (e) { return e.isIntersecting; });
      if (!visible.length) return;
      visible.sort(function (a, b) { return b.intersectionRatio - a.intersectionRatio; });
      setCurrent(visible[0].target.id);
    }, { rootMargin: '-40% 0px -50% 0px', threshold: [0, 0.25, 0.5] });

    sections.forEach(function (section) { observer.observe(section); });
  }

  /* ── 4. 移动端菜单 ─────────────────────────────────── */
  function initMenu() {
    var toggle = document.querySelector('.nav__toggle');
    var menu = document.getElementById('menu');
    if (!toggle || !menu) return;

    function setOpen(open) {
      toggle.setAttribute('aria-expanded', open ? 'true' : 'false');
      toggle.setAttribute('aria-label', open ? '关闭菜单' : '打开菜单');
      menu.classList.toggle('is-open', open);
      menu.setAttribute('aria-hidden', open ? 'false' : 'true');
      document.body.style.overflow = open ? 'hidden' : '';
    }

    toggle.addEventListener('click', function () {
      setOpen(toggle.getAttribute('aria-expanded') !== 'true');
    });

    menu.addEventListener('click', function (event) {
      if (event.target.closest('a')) setOpen(false);
    });

    document.addEventListener('keydown', function (event) {
      if (event.key === 'Escape' && toggle.getAttribute('aria-expanded') === 'true') {
        setOpen(false);
        toggle.focus();
      }
    });

    window.addEventListener('resize', function () {
      if (window.innerWidth > 1024) setOpen(false);
    });
  }

  /* ── 5. 演示台步进器 ───────────────────────────────── */
  var DEMOS = {
    shot: {
      interval: 2400,
      steps: [
        '按 <b>⌥A</b> 唤起截图，屏幕进入框选状态',
        '拖动鼠标，框出要截下来的那一块',
        '松手，选区定住，标注工具栏出现',
        '用箭头、文字、数字在选区里就地标注',
        '按 <b>⌥T</b> 把截图钉在屏幕上'
      ]
    },
    dock: {
      interval: 2200,
      steps: [
        '拖住窗口标题栏，往屏幕右缘拖',
        '拖到边缘，窗口贴着屏幕边',
        '松手，窗口收成一条彩色细线',
        '按住 <b>fn</b> 悬停细线，窗口预览出来',
        '单击细线，窗口呼出并锁定，线变灰',
        '双击灰线，彻底解除吸附'
      ]
    },
    mission: {
      interval: 2200,
      steps: [
        '在调度中心里，鼠标停在一个缩略图上',
        '左上角冒出红点，这一格已经在待命',
        '按 <b>⌘W</b>，这个窗口被关掉，其余缩略图立刻重排',
        '换个缩略图，按 <b>⌘Q</b> 连应用一起退出',
        '应用退出了，提示告诉你刚刚发生了什么',
        '空间 2 的窗口一个都没动'
      ]
    },
    clean: {
      interval: 2200,
      steps: [
        '打开清理模式，键盘输入被拦下来',
        '鼠标和触控板照常，可以放心擦',
        '同时按住 <b>⌘</b> 和 <b>L</b>',
        '三秒进度环走满',
        '解锁完成，键盘恢复'
      ]
    }
  };

  var controllers = [];

  function updateDemoVisibility() {
    var vh = window.innerHeight || 800;
    controllers.forEach(function (controller) {
      var rect = controller.scope.getBoundingClientRect();
      var visible = rect.top < vh * 0.75 && rect.bottom > vh * 0.25;
      controller.setVisible(visible);
    });
  }

  function initDemos() {
    var stages = document.querySelectorAll('[data-demo]');
    if (!stages.length) return;

    // 调试/深链：?step=3&still=1 可固定在某一步（例如用来截图核对）
    var params = new URLSearchParams(window.location.search);
    var forcedStep = parseInt(params.get('step'), 10);
    var still = params.get('still') === '1';

    if (still) {
      // 静态核对用：关掉过渡，直接落到最终状态（截图、逐帧比对时用）
      var freeze = document.createElement('style');
      freeze.textContent = '*, *::before, *::after { transition-duration: 0.001ms !important; animation-duration: 0.001ms !important; }';
      document.head.appendChild(freeze);
    }

    Array.prototype.forEach.call(stages, function (stage) {
      var key = stage.getAttribute('data-demo');
      var config = DEMOS[key];
      if (!config) return;

      var scope = stage.closest('.feature__stage') || stage.parentNode;
      var bar = scope.querySelector('.demo__bar');
      if (!bar) return;
      var caption = bar.querySelector('.demo__caption');
      var dots = bar.querySelector('.demo__dots');
      var index = 0;
      var timer = null;
      var hovered = false;
      var inView = false;

      config.steps.forEach(function (step, i) {
        var dot = document.createElement('button');
        dot.type = 'button';
        dot.className = 'demo__dot';
        dot.setAttribute('aria-label', '第 ' + (i + 1) + ' 步：' + step.replace(/<[^>]+>/g, ''));
        dot.addEventListener('click', function (event) {
          event.stopPropagation();
          show(i);
          if (!hovered) schedule();
        });
        dots.appendChild(dot);
      });

      var dotList = Array.prototype.slice.call(dots.children);

      function show(i) {
        index = i;
        var step = i + 1;
        stage.setAttribute('data-step', String(step));
        caption.innerHTML = config.steps[i];
        dotList.forEach(function (dot, di) {
          dot.classList.toggle('is-on', di === i);
        });
        // 阈值显隐：到达 show 步才出现，到达 hide 步就消失
        var marked = stage.querySelectorAll('[data-show], [data-hide]');
        Array.prototype.forEach.call(marked, function (el) {
          var show = parseInt(el.getAttribute('data-show'), 10);
          var hide = parseInt(el.getAttribute('data-hide'), 10);
          if (!isNaN(show)) el.classList.toggle('is-on', step >= show);
          if (!isNaN(hide)) el.classList.toggle('is-gone', step >= hide);
        });
      }

      function schedule() {
        window.clearTimeout(timer);
        if (hovered || !inView || reduceMotion || still) return;
        timer = window.setTimeout(function () {
          show((index + 1) % config.steps.length);
          schedule();
        }, config.interval);
      }

      function pause() { window.clearTimeout(timer); }
      function resume() { schedule(); }

      scope.addEventListener('mouseenter', function () { hovered = true; pause(); });
      scope.addEventListener('mouseleave', function () { hovered = false; resume(); });
      scope.addEventListener('focusin', function () { hovered = true; pause(); });
      scope.addEventListener('focusout', function () { hovered = false; resume(); });

      stage.addEventListener('click', function () {
        show((index + 1) % config.steps.length);
        // 鼠标还在台上时不恢复自动轮播，松开鼠标再继续
        if (!hovered) schedule();
      });

      stage.addEventListener('keydown', function (event) {
        if (event.key !== 'ArrowRight' && event.key !== 'ArrowLeft') return;
        event.preventDefault();
        var next = event.key === 'ArrowRight' ? index + 1 : index - 1;
        show((next + config.steps.length) % config.steps.length);
        if (!hovered) schedule();
      });

      show(0);
      if (!isNaN(forcedStep) && forcedStep >= 1 && forcedStep <= config.steps.length) {
        show(forcedStep - 1);
        pause();
        return;
      }
      if (reduceMotion || still) {
        // 减少动态：保留分步说明，但不做自动轮播
        pause();
        return;
      }

      // 只有滚到这一章才从第 1 步开始讲，离开视线就停下
      controllers.push({
        scope: scope,
        show: show,
        schedule: schedule,
        pause: pause,
        isVisible: function () { return inView; },
        setVisible: function (visible) {
          if (visible === inView) return;
          inView = visible;
          if (visible) {
            show(0);
            schedule();
          } else {
            pause();
          }
        }
      });
    });
  }

  ready(function () {
    initReveal();
    initTagline();
    initNavState();
    initMenu();
    initDemos();

    // 演示台只在进入视线时开播；滚动判断走 rAF 节流，不做逐帧重活
    var ticking = false;
    function onScroll() {
      if (ticking) return;
      ticking = true;
      window.requestAnimationFrame(function () {
        ticking = false;
        updateDemoVisibility();
      });
    }
    window.addEventListener('scroll', onScroll, { passive: true });
    window.addEventListener('resize', onScroll);
    // 兜底：刷新后停在页面中间、或滚动事件被吞时，靠这个低频检查照样能开播
    window.setInterval(updateDemoVisibility, 1000);
    updateDemoVisibility();
  });
})();
