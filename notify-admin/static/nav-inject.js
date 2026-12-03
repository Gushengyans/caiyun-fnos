/* 把「通知设置」入口注入到面板侧边栏。
 *
 * 为什么用注入而不是改前端：
 * 上游的 SPA 是预编译产物（压缩过的 JS），没有源码可改，也不该 fork。
 * 这里由 nginx 在 index.html 末尾插一个 <script>，运行时往 el-menu 里
 * 追加一个菜单项，样式复用 Element Plus 的 el-menu-item，视觉上与原生项一致。
 *
 * 稳健性：
 *   - SPA 路由切换会重渲染，手动插入的节点可能被抹掉 -> MutationObserver + 定时兜底重插
 *   - 登录页没有侧边栏 -> 直接跳过，不报错
 *   - 找不到菜单结构（上游改版）-> 静默放弃，不影响面板本身
 *   - 兜底入口始终可用：直接访问 /notify/
 */
(function () {
  "use strict";

  var ITEM_ID = "caiyun-notify-nav";
  // 线框铃铛：和面板其它菜单项的图标风格（细线）保持一致，实心铃会显得比别的重
  var BELL_SVG =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" ' +
    'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' +
    '<path d="M18 8a6 6 0 1 0-12 0c0 7-3 9-3 9h18s-3-2-3-9"/>' +
    '<path d="M13.73 21a2 2 0 0 1-3.46 0"/>' +
    "</svg>";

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
      window.location.href = "/notify/";
    });
    return li;
  }

  function findMenu() {
    return (
      document.querySelector("aside.sidebar ul.el-menu.sidebar-menu") ||
      document.querySelector("aside.sidebar ul.el-menu") ||
      document.querySelector("ul.el-menu.sidebar-menu") ||
      // 侧边栏结构变化时的最后兜底：任意 el-menu
      document.querySelector("ul.el-menu") ||
      null
    );
  }

  function inject() {
    var existing = document.getElementById(ITEM_ID);
    var menu = findMenu();
    if (!menu) return false;
    // 已经挂上去且没被摘掉 -> 什么都不做
    if (existing && existing.parentNode === menu) return true;
    if (existing && existing.parentNode) existing.parentNode.removeChild(existing);

    var item = buildItem();
    // 沿用第一个菜单项的图标尺寸，避免大小不一
    var firstIcon = menu.querySelector(".el-menu-item .el-icon");
    if (firstIcon) {
      item.querySelector(".el-icon").style.fontSize = firstIcon.style.fontSize || "";
      item.querySelector("svg").style.width = "1em";
      item.querySelector("svg").style.height = "1em";
    }
    menu.appendChild(item);
    return true;
  }

  // 首屏 + 若干次兜底重试（SPA 首帧渲染有延迟，只试一次容易错过）
  inject();
  [120, 400, 900, 1600, 2600].forEach(function (ms) {
    setTimeout(inject, ms);
  });

  // 路由切换 / 重新渲染后兜底重插（只观察 childList，开销很小）
  try {
    var pending = false;
    var mo = new MutationObserver(function () {
      if (pending) return;
      pending = true;
      requestAnimationFrame(function () {
        pending = false;
        inject();
      });
    });
    mo.observe(document.body, { childList: true, subtree: true });
  } catch (e) {
    /* 老浏览器忽略 */
  }

  // 前进/后退不会触发 childList 变化，单独补一刀
  window.addEventListener("popstate", function () {
    setTimeout(inject, 50);
  });
  window.addEventListener("hashchange", function () {
    setTimeout(inject, 50);
  });
})();
