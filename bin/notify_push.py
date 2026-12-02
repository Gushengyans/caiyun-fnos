#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""统一的推送出口。shell 脚本和面板都调它，保证"发什么、发给谁"只有一处逻辑。

退出码：
  0 = 已发送
  2 = 未启用 / 没有可用渠道（调用方不应记成失败，也不要落盘兜底）
  1 = 发送失败（调用方应落盘，避免消息丢失）

用法：
  notify_push.py "标题" "正文"
  notify_push.py --event batch_summary "标题" "正文"   # 按事件开关判断
"""
import json
import os
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import importlib.util

_spec = importlib.util.spec_from_file_location(
    "notify_config", os.path.join(os.path.dirname(os.path.abspath(__file__)), "notify-config.py")
)
nc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(nc)


def _post_json(url, payload, timeout=15):
    req = urllib.request.Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def send_wxpusher(token, uids, title, body):
    raw = _post_json(
        "https://wxpusher.zjiecode.com/api/send/message",
        {
            "appToken": token,
            "content": title + "\n\n" + body,
            "summary": title[:99],
            "contentType": 1,
            "uids": [str(u) for u in uids if str(u)],
        },
    )
    data = json.loads(raw) if raw.strip().startswith("{") else {}
    if str(data.get("code")) == "1000":
        return True, "ok"
    return False, str(data.get("msg") or raw[:120])


def send_webhook(url, title, body):
    _post_json(url, {"title": title, "content": body, "text": title + "\n" + body})
    return True, "ok"


def main():
    args = sys.argv[1:]
    event = None
    if args and args[0] == "--event":
        event = args[1]
        args = args[2:]
    if len(args) < 2:
        print("usage: notify_push.py [--event NAME] <title> <body>", file=sys.stderr)
        return 2
    title, body = args[0], args[1]

    cfg = nc.ensure()
    if not cfg.get("enabled"):
        return 2
    if event and not cfg.get("events", {}).get(event, True):
        return 2

    ch = cfg.get("channel") or {}
    ctype = (ch.get("type") or "none").lower()

    try:
        if ctype == "wxpusher" and ch.get("appToken"):
            ok, detail = send_wxpusher(ch["appToken"], ch.get("uids") or [], title, body)
        elif ctype == "webhook" and ch.get("webhookUrl"):
            ok, detail = send_webhook(ch["webhookUrl"], title, body)
        else:
            return 2
    except urllib.error.URLError as e:
        print(f"网络错误: {e}", file=sys.stderr)
        return 1
    except Exception as e:  # noqa: BLE001
        print(f"发送异常: {e}", file=sys.stderr)
        return 1

    if ok:
        print("ok")
        return 0
    print(f"失败: {detail}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
