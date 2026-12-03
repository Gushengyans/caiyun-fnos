/* 通知设置面板前端。全部逻辑走同源 /notify/api/*，不使用内联脚本（CSP 限制）。 */
(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };
  var state = { config: null };

  function toast(text, isErr) {
    var t = $("toast");
    t.textContent = text;
    t.className = "toast" + (isErr ? " err" : "");
    clearTimeout(t._timer);
    t._timer = setTimeout(function () { t.className = "toast hide"; }, 2600);
  }

  function api(method, path, body) {
    var opt = { method: method, credentials: "same-origin", headers: {} };
    if (body !== undefined) {
      opt.headers["Content-Type"] = "application/json";
      opt.body = JSON.stringify(body);
    }
    return fetch(path, opt).then(function (r) {
      return r.json().catch(function () { return { ok: false, error: "响应解析失败" }; })
        .then(function (data) { return { status: r.status, data: data }; });
    });
  }

  function showLogin() {
    $("login").classList.remove("hide");
    $("app").classList.add("hide");
    setTimeout(function () { $("lg-pass").focus(); }, 50);
  }

  function showApp() {
    $("login").classList.add("hide");
    $("app").classList.remove("hide");
  }

  // ---------- 登录 ----------
  function doLogin() {
    var btn = $("lg-btn");
    var user = $("lg-user").value.trim() || "admin";
    var pass = $("lg-pass").value;
    if (!pass) { $("lg-msg").textContent = "请输入密码"; return; }
    btn.disabled = true; btn.textContent = "登录中…"; $("lg-msg").textContent = "";
    api("POST", "api/login", { username: user, password: pass }).then(function (r) {
      btn.disabled = false; btn.textContent = "登录";
      if (r.status === 200 && r.data.ok) {
        $("lg-pass").value = "";
        load();
      } else {
        $("lg-msg").textContent = r.data.error || "登录失败";
      }
    }).catch(function () {
      btn.disabled = false; btn.textContent = "登录";
      $("lg-msg").textContent = "网络错误，请重试";
    });
  }

  // ---------- 渲染 ----------
  function fill(cfg) {
    state.config = cfg;
    var ch = cfg.channel || {};
    $("enabled").checked = !!cfg.enabled;
    $("ch-type").value = ch.type || "wxpusher";
    $("ch-token").value = "";
    $("ch-token").placeholder = ch.appTokenMasked ? ("已配置 " + ch.appTokenMasked + "（留空不修改）") : "AT_xxxxxxxx";
    $("ch-uids").value = (ch.uids || []).join(",");
    $("ch-webhook").value = ch.webhookUrl || "";

    var ev = cfg.events || {};
    $("ev-batch").checked = !!ev.batch_summary;
    $("ev-autotune").checked = !!ev.autotune;
    $("ev-anomaly").checked = !!ev.anomaly;

    var bat = cfg.batch || {};
    $("bat-idle").value = bat.idle_seconds || 180;
    $("bat-lookback").value = bat.lookback_hours || 12;
    $("bat-skip").value = (bat.skip_task_types || []).join(",");

    var at = cfg.autotune || {};
    $("at-enabled").checked = !!at.enabled;
    $("at-days").value = at.consecutive_days || 3;

    syncChannelBox();
  }

  function syncChannelBox() {
    var t = $("ch-type").value;
    $("wx-box").classList.toggle("hide", t !== "wxpusher");
    $("wh-box").classList.toggle("hide", t !== "webhook");
  }

  function collect() {
    var ids = $("ch-uids").value.split(/[,，]/).map(function (s) { return s.trim(); })
      .filter(function (s) { return s; });
    var skip = $("bat-skip").value.split(/[,，]/).map(function (s) { return s.trim(); })
      .filter(function (s) { return s; });
    var body = {
      enabled: $("enabled").checked,
      channel: {
        type: $("ch-type").value,
        uids: ids,
        webhookUrl: $("ch-webhook").value.trim()
      },
      events: {
        batch_summary: $("ev-batch").checked,
        autotune: $("ev-autotune").checked,
        anomaly: $("ev-anomaly").checked
      },
      batch: {
        idle_seconds: parseInt($("bat-idle").value, 10) || 180,
        lookback_hours: parseInt($("bat-lookback").value, 10) || 12,
        skip_task_types: skip
      },
      autotune: {
        enabled: $("at-enabled").checked,
        consecutive_days: parseInt($("at-days").value, 10) || 3
      }
    };
    var tok = $("ch-token").value.trim();
    if (tok) { body.channel.appToken = tok; }  // 留空=不修改
    return body;
  }

  function renderWarnings(list) {
    var b = $("banner");
    if (list && list.length) {
      b.textContent = "⚠ " + list.join("；");
      b.classList.remove("hide");
    } else {
      b.classList.add("hide");
    }
  }

  function load() {
    api("GET", "api/config").then(function (r) {
      if (r.status === 401) { showLogin(); return; }
      if (!r.data.ok) { showLogin(); return; }
      showApp();
      fill(r.data.config);
      renderWarnings(r.data.warnings);
      $("who").textContent = r.data.logged_in_as ? ("已登录：" + r.data.logged_in_as) : "";
      $("recent").textContent = (r.data.recent || []).join("\n") || "（暂无记录）";
      $("undelivered").textContent = r.data.undelivered
        ? ("有 " + r.data.undelivered + " 条推送发送失败，已落盘到 state/undelivered.log")
        : "";
    }).catch(function () { showLogin(); });
  }

  // ---------- 动作 ----------
  function save() {
    var btn = $("save-btn");
    btn.disabled = true; btn.textContent = "保存中…";
    api("POST", "api/config", collect()).then(function (r) {
      btn.disabled = false; btn.textContent = "保存设置";
      if (r.data.ok) {
        toast("已保存，下一轮任务自动生效");
        renderWarnings(r.data.warnings);
        load();
      } else {
        toast(r.data.error || "保存失败", true);
      }
    }).catch(function () {
      btn.disabled = false; btn.textContent = "保存设置";
      toast("网络错误", true);
    });
  }

  function testPush() {
    var btn = $("test-btn");
    btn.disabled = true; btn.textContent = "发送中…";
    // 先保存再测试，否则测的是旧配置
    api("POST", "api/config", collect()).then(function () {
      return api("POST", "api/test", { text: "来自通知设置面板的测试消息。" });
    }).then(function (r) {
      btn.disabled = false; btn.textContent = "发送测试消息";
      if (r.data.ok) { toast(r.data.message || "已发送"); }
      else { toast(r.data.error || "发送失败", true); }
    }).catch(function () {
      btn.disabled = false; btn.textContent = "发送测试消息";
      toast("网络错误", true);
    });
  }

  // ---------- 事件绑定 ----------
  $("lg-btn").addEventListener("click", doLogin);
  $("lg-pass").addEventListener("keydown", function (e) { if (e.key === "Enter") { doLogin(); } });
  $("lg-user").addEventListener("keydown", function (e) { if (e.key === "Enter") { $("lg-pass").focus(); } });
  $("save-btn").addEventListener("click", save);
  $("test-btn").addEventListener("click", testPush);
  $("ch-type").addEventListener("change", syncChannelBox);
  $("reload-btn").addEventListener("click", load);
  $("logout").addEventListener("click", function () {
    api("POST", "api/logout", {}).then(function () { showLogin(); });
  });

  // 返回主面板（/notify/ 是独立页面，没有侧边栏，必须给一条明确出口）
  // 回面板必须带一个面板从未缓存过的参数：浏览器可能还留着「注入脚本之前」
  // 的旧 index.html（当时没有任何缓存头，会按启发式新鲜度反复复用），
  // 直接跳 / 会命中旧副本 -> 侧边栏少了「通知设置」，看着像要按 F5 才出来。
  // /?__v=8 这份文档是 no-store 的，拿到之后一直是新的。
  function backToPanel() { window.location.href = "/?__v=8"; }
  // 被主面板用 iframe 嵌进来时（?embed=1）：外层已经有标题和关闭按钮，
  // 这里再把顶栏和「返回面板」露出来就重复了。
  var embedded =
    window.self !== window.top || /[?&]embed=1(&|$)/.test(window.location.search);
  if (embedded) document.body.classList.add("embed");

  var backBtn = $("back");
  if (backBtn) backBtn.addEventListener("click", backToPanel);
  var backLogin = $("back-login");
  if (backLogin) backLogin.addEventListener("click", backToPanel);

  load();
})();
