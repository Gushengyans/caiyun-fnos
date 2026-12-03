/* 把「通知设置」注入到面板侧边栏，并在同一界面内展开设置（不跳转页面）。
 *
 * 为什么用注入而不是改前端：
 * 上游的 SPA 是预编译产物（压缩过的 JS），没有源码可改，也不该 fork。
 * 这里由 nginx 在 index.html 末尾插一个 <script>，运行时往 el-menu 里
 * 追加一个菜单项，样式复用 Element Plus 的 el-menu-item，视觉上与原生项一致。
 *
 * 交互：
 *   点「通知设置」，把面板原本的内容区（header + main）临时隐藏，在它原来的
 *   位置展开设置面板（iframe 装 /notify/?embed=1）。侧边栏始终可见。
 *   关闭 / Esc / 点其它菜单项 都会还原内容区，回到原来的页面，不会丢状态。
 *
 * 为什么不用 position:fixed + 量侧边栏宽度：
 *   量出来过 240 和 519 两个值（侧边栏有宽度过渡 / 首帧重排），浮层就会留缝。
 *   直接塞进侧边栏的父容器、用 flex:1 占满剩余宽度，完全不依赖测量。
 *
 * 稳健性：
 *   - SPA 路由切换会重渲染 -> MutationObserver 兜底重插菜单项、重新隐藏内容区
 *   - 登录页没有侧边栏 -> 直接跳过，不报错
 *   - 找不到布局结构 -> 退回 position:fixed 定位，仍然可用
 *   - 兜底入口始终可用：直接访问 /notify/
 */
(function () {
  "use strict";

  var ITEM_ID = "caiyun-notify-nav";
  var MODAL_ID = "caiyun-notify-modal";
  var EMBED_URL = "/notify/?embed=1";
  var VERSION = "inline-4";

  window.__caiyunNav = { version: VERSION, mode: null };

  // 线框铃铛：和面板其它菜单项的图标风格（细线）保持一致
  var BELL_SVG =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" ' +
    'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' +
    '<path d="M18 8a6 6 0 1 0-12 0c0 7-3 9-3 9h18s-3-2-3-9"/>' +
    '<path d="M13.73 21a2 2 0 0 1-3.46 0"/>' +
    "</svg>";

  /* ---------------- 布局：把设置面板塞进面板自己的内容区 ---------------- */

  var LAYOUT = { content: null, prevDisplay: "" };

  function findAside() {
    return (
      document.querySelector(".el-aside.sidebar") ||
      document.querySelector("aside.sidebar") ||
      null
    );
  }

  // 侧边栏所在容器里，除侧边栏和我们的浮层之外的第一个子节点 = 原来的内容区
  function contentOf(host, aside) {
    var kids = host.children;
    for (var i = 0; i < kids.length; i++) {
      var c = kids[i];
      if (c === aside || c.id === MODAL_ID) continue;
      return c;
    }
    return null;
  }

  function hideContent() {
    var aside = findAside();
    if (!aside || !aside.parentElement) return false;
    var content = contentOf(aside.parentElement, aside);
    if (!content) return false;
    if (LAYOUT.content !== content) {
      LAYOUT.content = content;
      LAYOUT.prevDisplay = content.style.display;
    }
    content.style.display = "none";
    return true;
  }

  function showContent() {
    var c = LAYOUT.content;
    if (c && c.parentNode) c.style.display = LAYOUT.prevDisplay || "";
    LAYOUT.content = null;
  }

  /* ---------------- 其它菜单项的高亮 ---------------- */

  // 打开设置时把原页面当前菜单的 is-active 摘掉，不然「首页」和「通知设置」
  // 会同时高亮，看起来像两个都选中了。关掉时原样还回去。
  var CLEARED = [];

  function clearOtherActive() {
    var items = document.querySelectorAll("aside .el-menu-item");
    for (var i = 0; i < items.length; i++) {
      var el = items[i];
      if (el.id === ITEM_ID) continue;
      if (el.classList && el.classList.contains("is-active")) {
        el.classList.remove("is-active");
        if (CLEARED.indexOf(el) === -1) CLEARED.push(el);
      }
    }
  }

  function restoreOtherActive() {
    for (var i = 0; i < CLEARED.length; i++) {
      var el = CLEARED[i];
      if (el && el.classList) el.classList.add("is-active");
    }
    CLEARED = [];
  }

  /* ---------------- 浮层 ---------------- */

  function mkButton(label) {
    var b = document.createElement("button");
    b.type = "button";
    b.textContent = label;
    b.style.cssText =
      "cursor:pointer;border-radius:6px;padding:5px 12px;font-size:13px;line-height:20px;" +
      "font-family:inherit;border:1px solid #409eff;background:#409eff;color:#fff;transition:.15s;";
    b.addEventListener("mouseenter", function () {
      b.style.opacity = "0.85";
    });
    b.addEventListener("mouseleave", function () {
      b.style.opacity = "1";
    });
    return b;
  }

  function closeOverlay() {
    var m = document.getElementById(MODAL_ID);
    if (m && m.parentNode) m.parentNode.removeChild(m);
    showContent();
    document.removeEventListener("keydown", onKey);
    var it = document.getElementById(ITEM_ID);
    if (it) it.classList.remove("is-active");
    window.__caiyunNav.mode = null;
    restoreOtherActive();
  }

  function onKey(e) {
    if (e.key === "Escape" || e.keyCode === 27) closeOverlay();
  }

  function overlayLeft() {
    var aside = findAside();
    if (!aside) return 0;
    var r = aside.getBoundingClientRect();
    // 侧边栏收起 / 移动端抽屉时宽度为 0，浮层就整屏覆盖
    return r.width > 40 ? Math.round(r.right) : 0;
  }

  function buildBox() {
    var box = document.createElement("div");
    box.id = MODAL_ID;
    box.setAttribute("role", "dialog");
    box.setAttribute("aria-label", "通知设置");

    var head = document.createElement("div");
    head.style.cssText =
      "flex:0 0 auto;display:flex;align-items:center;gap:12px;height:52px;padding:0 18px;" +
      "background:#fff;border-bottom:1px solid #e5e9f0;font-family:inherit;";

    var title = document.createElement("span");
    title.textContent = "通知设置";
    title.style.cssText = "font-weight:600;font-size:15px;color:#1f2d3d;";

    var tip = document.createElement("span");
    tip.textContent = "改完点「保存设置」即时生效";
    tip.style.cssText = "font-size:12px;color:#909399;";

    var spacer = document.createElement("div");
    spacer.style.cssText = "flex:1 1 auto;";

    var openNew = document.createElement("a");
    openNew.href = "/notify/";
    openNew.target = "_blank";
    openNew.rel = "noopener";
    openNew.textContent = "新窗口打开";
    openNew.style.cssText =
      "font-size:13px;color:#409eff;text-decoration:none;padding:5px 8px;border-radius:6px;";
    openNew.addEventListener("mouseenter", function () {
      openNew.style.background = "#ecf5ff";
    });
    openNew.addEventListener("mouseleave", function () {
      openNew.style.background = "transparent";
    });

    var close = mkButton("✕ 关闭");
    close.title = "关闭（Esc）";
    close.addEventListener("click", closeOverlay);

    head.appendChild(title);
    head.appendChild(tip);
    head.appendChild(spacer);
    head.appendChild(openNew);
    head.appendChild(close);

    var frame = document.createElement("iframe");
    frame.src = EMBED_URL;
    frame.title = "通知设置";
    frame.style.cssText =
      "flex:1 1 auto;width:100%;border:0;display:block;background:#fff;";

    box.appendChild(head);
    box.appendChild(frame);
    return box;
  }

  function openOverlay() {
    if (document.getElementById(MODAL_ID)) return;

    var box = buildBox();
    var aside = findAside();
    var host = aside && aside.parentElement;

    if (host) {
      // 主路径：占住内容区的位置，随布局自适应，不做任何像素测量
      box.style.cssText =
        "flex:1 1 auto;min-width:0;min-height:0;display:flex;flex-direction:column;" +
        "background:#f2f5f9;overflow:hidden;";
      hideContent();
      host.appendChild(box);
      window.__caiyunNav.mode = "flex";
    } else {
      // 兜底：结构不认识了就退回固定定位，仍然能打开
      box.style.cssText =
        "position:fixed;top:0;right:0;bottom:0;left:" + overlayLeft() + "px;z-index:2001;" +
        "display:flex;flex-direction:column;background:#f2f5f9;overflow:hidden;" +
        "box-shadow:-10px 0 28px rgba(0,0,0,.10);";
      document.body.appendChild(box);
      window.__caiyunNav.mode = "fixed";
    }

    var it = document.getElementById(ITEM_ID);
    if (it) it.classList.add("is-active");

    clearOtherActive();
    document.addEventListener("keydown", onKey);
  }

  function toggleOverlay() {
    if (document.getElementById(MODAL_ID)) closeOverlay();
    else openOverlay();
  }

  /* ---------------- 侧边栏菜单项 ---------------- */

  function buildItem() {
    var li = document.createElement("li");
    li.id = ITEM_ID;
    li.className = "el-menu-item";
    li.setAttribute("role", "menuitem");
    li.setAttribute("tabindex", "-1");
    li.style.cursor = "pointer";
    li.innerHTML =
      '<i class="el-icon" style="display:inline-flex">' + BELL_SVG + "</i>" +
      "<span>通知设置</span>";
    li.addEventListener("click", function (e) {
      e.preventDefault();
      e.stopPropagation();
      toggleOverlay();
    });
    return li;
  }

  function findMenu() {
    return (
      document.querySelector("aside.sidebar ul.el-menu.sidebar-menu") ||
      document.querySelector("aside.sidebar ul.el-menu") ||
      document.querySelector("ul.el-menu.sidebar-menu") ||
      document.querySelector("ul.el-menu") ||
      null
    );
  }

  function inject() {
    var existing = document.getElementById(ITEM_ID);
    var menu = findMenu();
    if (!menu) return false;
    if (existing && existing.parentNode === menu) return true;
    if (existing && existing.parentNode) existing.parentNode.removeChild(existing);

    var item = buildItem();
    var firstIcon = menu.querySelector(".el-menu-item .el-icon");
    if (firstIcon) {
      item.querySelector(".el-icon").style.fontSize = firstIcon.style.fontSize || "";
      item.querySelector("svg").style.width = "1em";
      item.querySelector("svg").style.height = "1em";
    }
    menu.appendChild(item);
    return true;
  }

  /* ---------------- 启动 ---------------- */

  // 每次重渲染后：补回菜单项；浮层开着就把新渲染出来的内容区重新藏起来
  function tick() {
    inject();
    if (document.getElementById(MODAL_ID)) {
      hideContent();
      clearOtherActive();
    }
  }

  tick();
  [120, 400, 900, 1600, 2600].forEach(function (ms) {
    setTimeout(tick, ms);
  });

  try {
    var pending = false;
    var mo = new MutationObserver(function () {
      if (pending) return;
      pending = true;
      requestAnimationFrame(function () {
        pending = false;
        tick();
      });
    });
    mo.observe(document.body, { childList: true, subtree: true });
  } catch (e) {
    /* 老浏览器忽略 */
  }

  // 点了别的菜单 = 想离开设置，顺手收起浮层
  document.addEventListener(
    "click",
    function (e) {
      if (!document.getElementById(MODAL_ID)) return;
      var t = e.target;
      if (t && t.closest && t.closest("#" + ITEM_ID)) return;
      var menuItem = t && t.closest ? t.closest("aside .el-menu-item, aside .el-menu a") : null;
      if (menuItem) closeOverlay();
    },
    true
  );

  window.addEventListener("popstate", function () {
    setTimeout(tick, 50);
  });
  window.addEventListener("hashchange", function () {
    setTimeout(tick, 50);
  });
})();
