#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""自建中国移动云盘官方短信登录本地服务（100% 直连中国移动官方域名，零第三方中转）。

协议链路（参考 MIT 开源 yun139-sign-keeper SmsLogin.kt）：
  1. GET  https://mail.10086.cn/                                -> 获取 JSESSIONID
  2. POST https://mail.10086.cn/s?func=login:sendSmsCodeByScene -> RSA 加密手机号发送验证码
  3. POST https://mail.10086.cn/Login/Login.ashx                -> 校验短信码拿 sid / RMKEY
  4. POST https://smsrebuild1.mail.10086.cn/setting/s?func=umc:getArtifact -> 换 artifact
  5. POST https://user-njs.yun.139.com/user/thirdlogin          -> AES-192-CBC 请求 + 双层解密拿 authToken
  6. 返回 Basic base64("pc:<account>:<authToken>")，直接对接 caiyun 后端 CAIYUN_SMS_API_BASE_URL。
"""
import base64
import hashlib
import http.client
import json
import os
import re
import secrets
import ssl
import threading
import time
import urllib.parse
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Dict, List, Optional, Tuple

from cryptography.hazmat.primitives import padding as sym_padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

HOST = os.environ.get("HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT", "8090"))

SALT = "fetion.com.cn:"
KEY1 = bytes.fromhex("73634235495062495331515373756c734e7253306c673d3d")  # 24B AES-192-CBC
KEY2 = bytes.fromhex("7150714477323633586746674c337538")                  # 16B AES-128-ECB
RSA_N = int(
    "9ec3874c5b705b9aeaffc80684f94ce59dd13dd78dfddf856081dbe4999c7c13"
    "82a335ee4fc73ed1a9efc6d923ce0862c703659e606e84df0e61f4bbf3d62e1f"
    "fa917906c70bb39d962b0b8a574d58f1d135461c3dad16de55d21b7fbcd425ca"
    "ec50d73ef5e8e6e6f0d86a956c8b1c70c6ab2357727d7762e084e2097be633dc"
    "1805d52cf725eda28ae1969c98508d8657c1cdb108d62bd3f94191d3de8c7943"
    "2fa68d19afbfa4541492cf38c90e4bfa466740f00b5ca9159071b2d5b4fdfb55"
    "ba974e9865af5bb276fdedddab703f52f2240b861463f7622f5c22821271d46f"
    "4c89144e2128cd32f372503493a8f272e75ebe977b201c46dcd3aed0209c7635",
    16,
)
RSA_E = 0x10001
UA_EDGE = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36 Edg/141.0.0.0"
)

PHONE_RE = re.compile(r"^1[3-9]\d{9}$")
_SESSIONS: Dict[str, dict] = {}
_SESS_LOCK = threading.Lock()
_SSL_CTX = ssl.create_default_context()


def mask_phone(phone: str) -> str:
    return f"{phone[:3]}****{phone[-4:]}" if len(phone) >= 7 else phone


def sha1_hex(text: str) -> str:
    return hashlib.sha1(text.encode("utf-8")).hexdigest()


def rsa_encrypt(text: str) -> str:
    k = (RSA_N.bit_length() + 7) // 8
    msg = text.encode("utf-8")
    ps_len = k - len(msg) - 3
    if ps_len < 8:
        raise ValueError("RSA 明文过长")
    ps = bytearray()
    while len(ps) < ps_len:
        b = secrets.randbits(8)
        if b != 0:
            ps.append(b)
    em = bytes([0x00, 0x02]) + bytes(ps) + bytes([0x00]) + msg
    c = pow(int.from_bytes(em, "big"), RSA_E, RSA_N)
    return base64.b64encode(c.to_bytes(k, "big")).decode("ascii")


def aes_cbc_encrypt(plain: bytes, key: bytes, iv: bytes) -> bytes:
    padder = sym_padding.PKCS7(128).padder()
    padded = padder.update(plain) + padder.finalize()
    enc = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    return enc.update(padded) + enc.finalize()


def aes_cbc_decrypt(ct: bytes, key: bytes, iv: bytes) -> bytes:
    dec = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    padded = dec.update(ct) + dec.finalize()
    unpadder = sym_padding.PKCS7(128).unpadder()
    return unpadder.update(padded) + unpadder.finalize()


def aes_ecb_decrypt_unpad(ct: bytes, key: bytes) -> bytes:
    dec = Cipher(algorithms.AES(key), modes.ECB()).decryptor()
    padded = dec.update(ct) + dec.finalize()
    pad_len = padded[-1]
    if pad_len < 1 or pad_len > 16 or pad_len > len(padded):
        raise ValueError("thirdlogin 内层 padding 无效")
    return padded[:-pad_len]


def http_req(
    url: str,
    method: str = "GET",
    body: Optional[bytes] = None,
    headers: Optional[Dict[str, str]] = None,
    follow_redirects: bool = True,
    timeout: int = 25,
) -> Tuple[int, str, Dict[str, List[str]], str]:
    cur_url = url
    for _ in range(5):
        u = urllib.parse.urlparse(cur_url)
        conn_cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
        kwargs = {"timeout": timeout}
        if u.scheme == "https":
            kwargs["context"] = _SSL_CTX
        conn = conn_cls(u.hostname, u.port or (443 if u.scheme == "https" else 80), **kwargs)
        try:
            path = u.path or "/"
            if u.query:
                path += "?" + u.query
            hdrs = {k: v for k, v in (headers or {}).items() if k.lower() != "host"}
            conn.request(method, path, body=body, headers=hdrs)
            resp = conn.getresponse()
            raw = resp.read()
            hdr_map: Dict[str, List[str]] = {}
            for k, v in resp.getheaders():
                hdr_map.setdefault(k.lower(), []).append(v)
            loc = resp.getheader("Location") or ""
            code = resp.status
            if follow_redirects and code in (301, 302, 303, 307, 308) and loc:
                cur_url = urllib.parse.urljoin(cur_url, loc)
                if code == 303:
                    method = "GET"
                    body = None
                continue
            return code, raw.decode("utf-8", errors="replace"), hdr_map, loc
        finally:
            conn.close()
    raise RuntimeError("重定向次数过多")


def parse_set_cookies(hdrs: Dict[str, List[str]]) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for ck in hdrs.get("set-cookie", []):
        m = re.match(r"^\s*([^=;]+)=([^;]*)", ck)
        if m:
            out[m.group(1).strip()] = m.group(2).strip()
    return out


def get_mail_session() -> str:
    last_err = None
    for _ in range(3):
        try:
            code, _, hdrs, _ = http_req(
                "https://mail.10086.cn/",
                "GET",
                None,
                {
                    "User-Agent": UA_EDGE,
                    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    "Accept-Language": "zh-CN,zh;q=0.9",
                },
                follow_redirects=False,
            )
            if code not in (200, 301, 302):
                raise RuntimeError(f"HTTP {code}")
            cj = parse_set_cookies(hdrs)
            if not cj.get("JSESSIONID"):
                raise RuntimeError("首页未下发 JSESSIONID（可能被风控或接口变更）")
            return "; ".join(f"{k}={v}" for k, v in cj.items())
        except Exception as exc:
            last_err = exc
            time.sleep(1.5)
    raise RuntimeError(f"建立邮箱会话失败(已重试3次): {last_err}")


def send_sms_code(phone: str) -> None:
    enc_phone = rsa_encrypt(phone)
    cguid = int(time.time() * 1000)
    xml_body = (
        f'<object><string name="loginName">{enc_phone}</string>'
        f'<string name="fv">4</string><string name="clientId">1003</string>'
        f'<string name="eMode">1</string><string name="loginFailureUrl"></string>'
        f'<string name="loginSuccessUrl"></string><string name="verifyCode"></string>'
        f'<string name="version">1.0</string><string name="scene">5</string></object>'
    )
    sess = get_mail_session()
    _, body, _, _ = http_req(
        f"https://mail.10086.cn/s?func=login:sendSmsCodeByScene&cguid={cguid}",
        "POST",
        xml_body.encode("utf-8"),
        {
            "User-Agent": UA_EDGE,
            "Content-Type": "text/plain; charset=UTF-8",
            "Origin": "https://mail.10086.cn",
            "Referer": "https://mail.10086.cn/",
            "Accept": "*/*",
            "Cookie": sess,
        },
    )
    if any(tok in body for tok in ("S_OK", '"code":"0"', '"code":0', '"isSuccess":true')):
        return
    raise RuntimeError(f"发送验证码失败: {body[:160]}")


def sms_password_login(phone: str, sms_code: str) -> Tuple[str, str]:
    sess = get_mail_session()
    cguid = int(time.time() * 1000)
    password = sha1_hex(SALT + sms_code)
    u_param = base64.b64encode(phone.encode("utf-8")).decode("ascii")
    referer = (
        f"https://mail.10086.cn/default.html?&s=1&v=0&u={u_param}&m=1&ec=S035"
        f"&resource=indexLogin&clientid=1003&auto=on&cguid={cguid}&mtime=45"
    )
    form = (
        f"UserName={urllib.parse.quote(phone)}&passOld=&auto=on&Password={password}"
        f"&webIndexPagePwdLogin=1&pwdType=1&clientId=1003&authType=2"
    )
    code, body, hdrs, loc = http_req(
        "https://mail.10086.cn/Login/Login.ashx",
        "POST",
        form.encode("utf-8"),
        {
            "User-Agent": UA_EDGE,
            "Content-Type": "application/x-www-form-urlencoded",
            "Origin": "https://mail.10086.cn",
            "Referer": referer,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Cache-Control": "max-age=0",
            "Cookie": sess,
        },
        follow_redirects=False,
    )
    if code not in (200, 301, 302):
        raise RuntimeError(f"短信登录 HTTP {code}: {re.sub(r'\\s+', ' ', body)[:160]}")
    cj = parse_set_cookies(hdrs)
    m_ec = re.search(r"ec=([^&]+)", loc)
    if m_ec and m_ec.group(1) not in ("0", "S_OK"):
        ec = m_ec.group(1)
        if ec in ("S035", "S036", "1001", "1002"):
            raise RuntimeError(f"验证码错误或已过期(ec={ec})")
        raise RuntimeError(f"登录被风控拦截(ec={ec})")
    m_sid = re.search(r"sid=([^&]+)", loc)
    sid = m_sid.group(1) if m_sid else (cj.get("Os_SSo_Sid") or "")
    rmkey = cj.get("RMKEY") or ""
    if not sid:
        raise RuntimeError("验证码错误或登录失败：未获取到 sid")
    return sid, rmkey


def exchange_artifact(sid: str, rmkey: str) -> str:
    cguid = int(time.time() * 1000)
    url = (
        f"https://smsrebuild1.mail.10086.cn/setting/s?func=umc%3AgetArtifact"
        f"&sid={urllib.parse.quote(sid)}&cguid={cguid}"
    )
    _, body, _, _ = http_req(
        url,
        "POST",
        b"",
        {
            "Cookie": f"RMKEY={rmkey}",
            "Content-Type": "text/xml; charset=utf-8",
            "User-Agent": "okhttp/4.12.0",
        },
    )
    j = json.loads(body)
    art = ((j.get("var") or {}).get("artifact") or "").strip()
    if not art:
        raise RuntimeError(f"换 artifact 失败: code={j.get('code', '?')} {j.get('summary', body[:100])}")
    return art


def third_party_login(phone: str, artifact: str) -> str:
    body_obj = {
        "clientkey_decrypt": "l3TryM&Q+X7@dzwk)qP",
        "clienttype": "886",
        "cpid": "507",
        "dycpwd": artifact,
        "extInfo": {"ifOpenAccount": "0"},
        "loginMode": "0",
        "msisdn": phone,
        "pintype": "13",
        "secinfo": sha1_hex(SALT + artifact).upper(),
        "version": "20250901",
    }
    iv = secrets.token_bytes(16)
    enc = aes_cbc_encrypt(json.dumps(body_obj, separators=(",", ":")).encode("utf-8"), KEY1, iv)
    payload = base64.b64encode(iv + enc)

    _, body, _, _ = http_req(
        "https://user-njs.yun.139.com/user/thirdlogin",
        "POST",
        payload,
        {
            "hcy-cool-flag": "1",
            "x-huawei-channelSrc": "10246600",
            "x-MM-Source": "0",
            "x-UserAgent": "android|Pixel 7|android14|1.2.6|||1080x2400|10246600",
            "x-DeviceInfo": "4|127.0.0.1|5|1.2.6|Google|Pixel 7||02-00-00-00-00-00|android 14|1080x2400|android|||",
            "Content-Type": "text/plain;charset=UTF-8",
            "User-Agent": "okhttp/3.12.2",
        },
    )
    text = body.strip()
    if text.startswith("{"):
        layer1 = json.loads(text)
    else:
        raw = base64.b64decode(text)
        if len(raw) < 16:
            raise RuntimeError(f"thirdlogin 响应解析失败: {text[:80]}")
        r_plain = aes_cbc_decrypt(raw[16:], KEY1, raw[:16])
        layer1 = json.loads(r_plain.decode("utf-8"))

    hex_inner = (layer1.get("data") or "").strip()
    if not hex_inner:
        raise RuntimeError(f"thirdlogin 失败: {text[:80]}")
    inner_bytes = bytes.fromhex(hex_inner)
    if not inner_bytes or len(inner_bytes) % 16 != 0:
        raise RuntimeError("thirdlogin 内层密文长度无效")
    final_json = aes_ecb_decrypt_unpad(inner_bytes, KEY2).decode("utf-8")
    fj = json.loads(final_json)
    auth_token = (fj.get("authToken") or "").strip()
    account = (fj.get("account") or phone).strip()
    if not auth_token:
        raise RuntimeError(f"thirdlogin 缺少 authToken: {final_json[:80]}")
    plain_auth = f"pc:{account}:{auth_token}"
    return "Basic " + base64.b64encode(plain_auth.encode("utf-8")).decode("ascii")


def full_sms_login(phone: str, sms_code: str) -> str:
    sid, rmkey = sms_password_login(phone, sms_code)
    artifact = exchange_artifact(sid, rmkey)
    return third_party_login(phone, artifact)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _json(self, code: int, obj: dict):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/api/health":
            self._json(200, {"ok": True, "mode": "direct-10086-official"})
            return
        if path.startswith("/api/sms/status/"):
            phone = urllib.parse.unquote(path[len("/api/sms/status/"):]).strip()
            with _SESS_LOCK:
                sess = _SESSIONS.get(phone)
            if not sess:
                self._json(200, {"code": 1, "message": "未找到验证码会话"})
                return
            self._json(200, {"code": 0, "message": "ok", "data": sess})
            return
        self._json(404, {"code": 404, "message": "not found"})

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else "{}"
        try:
            body = json.loads(raw)
        except Exception:
            self._json(200, {"code": 1, "message": "JSON 格式错误"})
            return

        if path == "/api/sms/send":
            phone = str(body.get("phone", "")).strip()
            if not PHONE_RE.match(phone):
                self._json(200, {"code": 1, "message": "手机号格式不正确"})
                return
            try:
                send_sms_code(phone)
                tid = uuid.uuid4().hex
                now_iso = datetime.now(timezone.utc).isoformat()
                with _SESS_LOCK:
                    _SESSIONS[phone] = {"task_id": tid, "status": "completed", "created_at": now_iso}
                print(f"[sms-local] 发送验证码成功 phone={mask_phone(phone)}", flush=True)
                self._json(200, {"code": 0, "message": "验证码已发送", "data": {"task_id": tid, "status": "completed"}})
            except Exception as exc:
                print(f"[sms-local] 发送验证码失败 phone={mask_phone(phone)} err={exc}", flush=True)
                self._json(200, {"code": 1, "message": str(exc)})
            return

        if path == "/api/sms/verify":
            phone = str(body.get("phone", "")).strip()
            sms_code = str(body.get("code", "")).strip()
            if not PHONE_RE.match(phone) or not sms_code:
                self._json(200, {"code": 1, "message": "手机号或验证码不能为空"})
                return
            try:
                authorization = full_sms_login(phone, sms_code)
                print(f"[sms-local] 短信登录成功 phone={mask_phone(phone)}", flush=True)
                self._json(200, {"code": 0, "message": "登录成功", "data": {"authorization": authorization}})
            except Exception as exc:
                print(f"[sms-local] 短信登录失败 phone={mask_phone(phone)} err={exc}", flush=True)
                self._json(200, {"code": 1, "message": str(exc)})
            return

        self._json(404, {"code": 404, "message": "not found"})


if __name__ == "__main__":
    print(f"[sms-local] 中国移动官方直连短信登录服务启动于 {HOST}:{PORT}", flush=True)
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
PYEOF
