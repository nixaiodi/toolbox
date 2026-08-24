#!/usr/bin/env python3
# md2html.py — 将《轻截图-产品设计文档.md》转为带侧边导航的阅读版 HTML（与调研报告同一视觉体系）
import re, html as H
from pathlib import Path

SRC = Path(__file__).parent / "轻截图-产品设计文档.md"
OUT = Path(__file__).parent / "轻截图-产品设计文档.html"

def inline(s: str) -> str:
    s = H.escape(s, quote=False)
    s = re.sub(r"`([^`]+)`", r"<code>\1</code>", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"(?<!\*)\*([^*\n]+)\*(?!\*)", r"<em>\1</em>", s)
    s = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r'<a href="\2">\1</a>', s)
    return s

def slug(t: str) -> str:
    t = re.sub(r"<[^>]+>", "", t)
    return "h-" + re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "-", t.lower()).strip("-")[:60]

CSS = open(Path(__file__).parent / "_style.css", encoding="utf-8").read()

lines = SRC.read_text(encoding="utf-8").splitlines()
out, toc, i = [], [], 0
in_code, code_buf, code_lang = False, [], ""
list_stack = []  # ('ul'|'ol', depth)

def close_lists(depth_target=0):
    global list_stack
    while len(list_stack) > depth_target:
        out.append(f"</{list_stack[-1][0]}>"); list_stack.pop()

while i < len(lines):
    ln = lines[i]
    if ln.startswith("```"):
        if not in_code:
            in_code, code_lang, code_buf = True, ln[3:].strip(), []
        else:
            in_code = False
            cls = f' class="language-{code_lang}"' if code_lang else ""
            out.append(f"<pre><code{cls}>{H.escape(chr(10).join(code_buf))}</code></pre>")
        i += 1; continue
    if in_code:
        code_buf.append(ln); i += 1; continue

    if not ln.strip():
        close_lists(); i += 1; continue
    m = re.match(r"^(#{1,4})\s+(.*)$", ln)
    if m:
        close_lists()
        lvl, txt = len(m.group(1)), inline(m.group(2))
        sid = slug(txt)
        if lvl <= 3:
            toc.append((lvl, txt, sid))
        out.append(f'<h{lvl} id="{sid}">{txt}</h{lvl}>')
        i += 1; continue
    if ln.strip() == "---":
        close_lists(); out.append("<hr>"); i += 1; continue
    if ln.lstrip().startswith("|") and i + 1 < len(lines) and re.match(r"^\s*\|[\s:|-]+\|\s*$", lines[i+1]):
        close_lists()
        rows = []
        while i < len(lines) and lines[i].lstrip().startswith("|"):
            rows.append([c.strip() for c in lines[i].strip().strip("|").split("|")]); i += 1
        head, body = rows[0], rows[2:]
        t = ["<table><tr>" + "".join(f"<th>{inline(c)}</th>" for c in head) + "</tr>"]
        for r in body:
            t.append("<tr>" + "".join(f"<td>{inline(c)}</td>" for c in r) + "</tr>")
        t.append("</table>"); out.append("".join(t)); continue
    if ln.startswith(">"):
        close_lists()
        buf = []
        while i < len(lines) and lines[i].startswith(">"):
            buf.append(lines[i].lstrip(">").strip()); i += 1
        out.append('<div class="note">' + inline(" ".join(b for b in buf if b)) + "</div>"); continue

    im = re.match(r"^(\s*)([-*]|\d+\.)\s+(.*)$", ln)
    if im:
        indent, marker, txt = len(im.group(1)), im.group(2), inline(im.group(3))
        kind = "ol" if marker[0].isdigit() else "ul"
        depth = 1 if indent >= 2 else 0
        want = len(list_stack)
        if want > depth:
            close_lists(depth)
        elif want < depth or (want == depth and list_stack and list_stack[-1][0] != kind):
            if want == depth: close_lists(depth - 1)
            out.append(f"<{kind}>"); list_stack.append((kind, depth))
        out.append(f"<li>{txt}</li>"); i += 1; continue

    close_lists(); out.append(f"<p>{inline(ln)}</p>"); i += 1

close_lists()

toc_html = ['<nav class="toc"><h4>目录</h4>']
for lvl, txt, sid in toc:
    cls = "" if lvl == 2 else "sub"
    toc_html.append(f'<a class="{cls}" href="#{sid}">{re.sub(r"<[^>]+>","",txt)}</a>')
toc_html.append("</nav>")

page = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>轻截图（FeatherSnap）产品设计文档</title>
<style>{CSS}</style>
</head>
<body>
<header class="hero">
  <div class="kicker">Product &amp; Technical Design · FeatherSnap</div>
  <h1>轻截图（FeatherSnap）产品设计文档</h1>
  <p>独立 macOS 截图应用 ｜ 核心理念：<b>极低能耗 × 功能完整</b>　v1.0 · 2026-08-22</p>
  <p>V1 功能集：区域/全屏/窗口截图 · 选区即工具栏 · 标注（箭头/矩形/文字/马赛克/数字）· 贴图 Pin · 历史记录 · 可配置热键</p>
  <div class="meta">
    <span class="pill">⚡ 能耗预算：空闲 CPU≈0、内存 ≤60MB、热键出图 ≤150ms</span>
    <span class="pill">🧩 按「可插拔引擎」设计：独立可用，亦可联动或整合进工具箱</span>
    <span class="pill">🧬 技术路线：Swift 原生 + ScreenCaptureKit + Carbon 热键 + 零轮询</span>
  </div>
</header>
<div class="layout">
{''.join(toc_html)}
<main>
{''.join(out)}
</main>
</div>
<button class="to-top" onclick="window.scrollTo({{top:0,behavior:'smooth'}})" title="回到顶部">↑</button>
</body>
</html>"""
OUT.write_text(page, encoding="utf-8")
print(f"OK -> {OUT} ({OUT.stat().st_size/1024:.1f} KB), TOC entries: {len(toc)}")
