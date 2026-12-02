#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""notify.json 的读写与默认值（通知配置的唯一真相）。

面板（notify-admin）改配置、shell 脚本读配置，都走这个文件，避免两边各写一份默认值。

用法：
  notify-config.py env        # 输出 shell 可 eval 的变量
  notify-config.py get        # 输出完整 JSON（含脱敏后的渠道信息）
  notify-config.py ensure     # 不存在则创建，并迁移旧版 wxpusher.json
"""
import json
import os
import secrets
import sys
import time

VAR_DIR = os.environ.get("CAIYUN_VAR_DIR") or os.environ.get("VAR_DIR") or "."
CONF = os.path.join(VAR_DIR, "notify.json")
LEGACY_WXPUSHER = os.path.join(VAR_DIR, "wxpusher.json")
LEGACY_WEBHOOK = os.path.join(VAR_DIR, "webhook.url")

DEFAULTS = {
    "version": 1,
    "enabled": True,
    "channel": {
        "type": "wxpusher",          # wxpusher | webhook | none
        "appToken": "",
        "uids": [],
        "webhookUrl": "",
    },
    "events": {
        "batch_summary": True,       # 每日跑批结束汇总
        "autotune": True,            # 连败任务自动下架
        "anomaly": True,             # 跑很久却无任务记录等异常
    },
    "batch": {
        "idle_seconds": 180,         # 所有账号静默多久后合并推送
        "skip_task_types": ["migu_noon", "migu_night"],
        "lookback_hours": 12,
    },
    "autotune": {
        "enabled": True,
        "consecutive_days": 3,
    },
    "secret": "",
}


def _merge(base, patch):
    out = dict(base)
    for k, v in (patch or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge(out[k], v)
        else:
            out[k] = v
    return out


# 读取状态：ok / missing / unreadable / invalid
# 之所以要区分"不存在"和"读不到"：面板（root）写出的 notify.json 是 600，
# 非 root 进程读不到时如果当成"不存在"去重建，就会把 root 写的配置
# 覆盖回默认值——踩过一次（静默期设置被抹回 180，会话密钥也被换掉）。
READ_STATE = {"state": "ok"}


def load_raw():
    READ_STATE["state"] = "ok"
    if not os.path.exists(CONF):
        READ_STATE["state"] = "missing"
        return {}
    try:
        with open(CONF, encoding="utf-8") as f:
            return json.load(f)
    except PermissionError:
        READ_STATE["state"] = "unreadable"
        return {}
    except Exception:
        READ_STATE["state"] = "invalid"
        return {}


def load():
    cfg = _merge(DEFAULTS, load_raw())
    if not cfg.get("secret"):
        cfg["secret"] = secrets.token_hex(32)
    return cfg


def _migrate_legacy(cfg):
    """老版本把凭据放在 wxpusher.json / webhook.url，这里一次性搬进 notify.json。"""
    changed = False
    ch = cfg["channel"]
    if not ch.get("appToken") and os.path.exists(LEGACY_WXPUSHER):
        try:
            with open(LEGACY_WXPUSHER, encoding="utf-8") as f:
                d = json.load(f)
            tok = d.get("appToken") or d.get("token") or ""
            uids = d.get("uids") or []
            if isinstance(uids, str):
                uids = [uids]
            if tok:
                ch.update({"type": "wxpusher", "appToken": tok, "uids": [str(u) for u in uids]})
                changed = True
        except Exception:
            pass
    if not ch.get("webhookUrl") and os.path.exists(LEGACY_WEBHOOK):
        try:
            url = open(LEGACY_WEBHOOK, encoding="utf-8").read().strip().splitlines()[0]
            if url:
                ch["webhookUrl"] = url
                changed = True
        except Exception:
            pass
    return changed


def save(cfg):
    tmp = CONF + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, CONF)


def ensure():
    cfg = load()
    state = READ_STATE["state"]
    if state == "unreadable":
        # 读不到就绝不动它，也不假装知道配置；由调用方决定怎么提示
        return cfg
    if state == "invalid":
        # 文件损坏：留个备份再从默认值重建，别静默丢配置
        try:
            os.replace(CONF, CONF + ".invalid-" + time.strftime("%Y%m%d-%H%M%S"))
        except Exception:
            pass
        save(cfg)
        return cfg
    changed = _migrate_legacy(cfg)
    if state == "missing" or changed:
        save(cfg)
    return cfg


def _onoff(v):
    return "1" if v else "0"


def cmd_env():
    cfg = ensure()
    ch = cfg["channel"]
    ev = cfg["events"]
    bat = cfg["batch"]
    at = cfg["autotune"]
    uid_str = ",".join(str(u) for u in (ch.get("uids") or []))
    skip = ",".join(bat.get("skip_task_types") or [])
    print(f'N_ENABLED={_onoff(cfg.get("enabled"))}')
    print(f'N_CHANNEL={ch.get("type") or "none"}')
    print(f'N_APPTOKEN={ch.get("appToken") or ""}')
    print(f'N_UIDS={uid_str}')
    print(f'N_WEBHOOK={ch.get("webhookUrl") or ""}')
    print(f'N_EV_BATCH={_onoff(ev.get("batch_summary"))}')
    print(f'N_EV_AUTOTUNE={_onoff(ev.get("autotune"))}')
    print(f'N_EV_ANOMALY={_onoff(ev.get("anomaly"))}')
    print(f'N_IDLE={int(bat.get("idle_seconds") or 180)}')
    print(f'N_LOOKBACK={int(bat.get("lookback_hours") or 12)}')
    print(f'N_SKIP={skip}')
    print(f'N_AT_ENABLED={_onoff(at.get("enabled"))}')
    print(f'N_AT_DAYS={int(at.get("consecutive_days") or 3)}')
    print(f'N_STATE={READ_STATE["state"]}')


def cmd_get():
    cfg = ensure()
    out = json.loads(json.dumps(cfg))
    tok = out["channel"].get("appToken") or ""
    # 只回显尾部，避免面板把完整 token 摊在页面上
    out["channel"]["appTokenMasked"] = ("*" * max(0, len(tok) - 4) + tok[-4:]) if tok else ""
    out["channel"]["appToken"] = "" if tok else ""
    return out


def main():
    action = sys.argv[1] if len(sys.argv) > 1 else "env"
    if action == "env":
        cmd_env()
    elif action == "get":
        print(json.dumps(cmd_get(), ensure_ascii=False))
    elif action == "ensure":
        ensure()
        print("ok")
    else:
        print("usage: notify-config.py [env|get|ensure]", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
