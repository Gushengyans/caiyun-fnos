/* 把「通知设置」入口注入到面板侧边栏。
 *
 * 为什么用注入而不是改前端：
 * 上游的 SPA 是预编译产物（压缩过的 JS），没有源码可改，也不该 fork。
 * 这里由 nginx 在 index.html 末尾插一个 <script>，运行时往 el-menu 里
 * 追加一个菜单项，样式复用 Element Plus 的 el-menu-item，视觉上与原生项一致。
 *
 * 稳健性：
 *   - SPA 路由切换会重渲染，手动插入的节点可能被抹掉 -> MutationObserver 兜底重插
 *   - 登录页没有侧边栏 -> 直接跳过，不报错
 *   - 找不到菜单结构（上游改版）-> 静默放弃，不影响面板本身
 *   - 兜底入口始终可用：直接访问 /notify/
 */
(function () {
  "use strict";

  var ITEM_ID = "caiyun-notify-nav";
  var BELL_SVG =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">' +
    '<path fill="currentColor" d="M512 64a64 64 0 0 1 64 64v4.928a384.192 384.192 0 0 1 320 379.072V640l64 128v64H64v-64l64-128v-128.032A384.192 384.192 0 0 1 448 132.928V128a64 64 0 0 1 64-64zm0 896a128 128 0 0 1-128-128h256a128 128 0 0 1-128 128z"/>' +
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
      null
    );
  }

  function inject() {
    if (document.getElementById(ITEM_ID)) return true;
    var menu = findMenu();
    if (!menu) return false;
    // 沿用第一个菜单项的图标尺寸，避免大小不一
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

  // 首屏
  inject();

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
})();
