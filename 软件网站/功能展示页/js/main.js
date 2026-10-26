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

  ready(function () {
    initReveal();
    initTagline();
    initNavState();
    initMenu();
  });
})();
