import base64
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import ssl
import stat
import sys
from tempfile import NamedTemporaryFile
from urllib.parse import urlsplit

from Crypto.Util.asn1 import DerObjectId, DerSequence
from dptrp1 import dptrp1
from requests import RequestException
from requests.adapters import HTTPAdapter
from requests.exceptions import ConnectionError, SSLError, Timeout

from export_notes import new_device


WIFI_ACCESS_POINTS = "/system/configs/wifi_accesspoints"
REGISTER_WIFI = "/system/controls/wifi_accesspoints/register"
CERTIFICATES = "/system/configs/certificates"
DEVICE_CERTIFICATE_NAME = "digitalpaper.local"
MAX_CERTIFICATE_BYTES = 1024 * 1024


class PinnedDeviceAdapter(HTTPAdapter):
    def __init__(self, fingerprint):
        self.fingerprint = fingerprint
        super().__init__(max_retries=0)

    def init_poolmanager(self, connections, maxsize, block=False, **kwargs):
        # urllib3 checks the exact peer certificate during TLS, before sending HTTP.
        super().init_poolmanager(
            connections, maxsize, block=block, assert_fingerprint=self.fingerprint, **kwargs
        )


def trust_path():
    return Path.home() / ".config" / "dpt" / "paperdesk-network.json"


class DeviceVerificationRequired(ValueError):
    pass


def read_network_trust(address):
    try:
        credentials = json.loads(trust_path().read_text())
        if (address is None or credentials["address"] == address) and re.fullmatch(r"[a-f0-9]{64}", credentials["fingerprint"]):
            if all(isinstance(credentials[field], str) and credentials[field] for field in ("client_id", "key")):
                return credentials
    except (OSError, KeyError, TypeError, ValueError):
        pass
    return None


def has_network_trust(address):
    if not address:
        return False
    return read_network_trust(address) is not None


def trusted_fingerprint(device, certificate):
    target = urlsplit(device.base_url)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
    context.load_verify_locations(cadata=certificate)
    with socket.create_connection((target.hostname, target.port), timeout=8) as connection:
        with context.wrap_socket(connection, server_hostname=DEVICE_CERTIFICATE_NAME) as verified:
            return hashlib.sha256(verified.getpeercert(binary_form=True)).hexdigest()


def secure_session(device, fingerprint):
    device.session.close()
    device.session.trust_env = False
    device.session.verify = False  # Exact PIN-authenticated certificate pin replaces the public CA store.
    device.session.mount("https://", PinnedDeviceAdapter(fingerprint))
    device.session.send = partial(device.session.send, allow_redirects=False)


def verify_response(response, action, expected):
    if response.status_code != expected:
        try:
            code = str(response.json().get("error_code", ""))
        except (ValueError, AttributeError):
            code = ""
        detail = f"，设备错误码 {code}" if re.fullmatch(r"[0-9]{1,8}", code) else ""
        raise ValueError(f"{action}失败（HTTP {response.status_code}{detail}）。")
    return response


def trust_device(address, send):
    device = new_device(address)
    device.session.trust_env = False
    device.session.send = partial(device.session.send, allow_redirects=False)

    def read_pin(_prompt):
        send("pin")
        pin = sys.stdin.readline().strip()
        if not pin.isascii() or not pin.isdigit():
            raise ValueError("请输入电子纸显示的数字 PIN。")
        return pin

    def check_registration(response, **_kwargs):
        if not 200 <= response.status_code < 300:
            raise ValueError(f"电子纸拒绝安全配对（HTTP {response.status_code}）。")

    device.session.hooks["response"].append(check_registration)
    dptrp1.input = read_pin
    try:
        credentials = device.register()
    except (RequestException, KeyError) as error:
        raise ValueError("安全配对失败。请检查连接，然后使用电子纸上新显示的 PIN。") from error
    finally:
        del dptrp1.input

    if not credentials:
        raise ValueError("电子纸未通过 PIN 验证。请使用屏幕上新显示的 PIN 重试。")
    certificate, key, client_id = credentials
    try:
        fingerprint = trusted_fingerprint(device, certificate)
    except (OSError, ValueError) as error:
        raise ValueError("无法用 PIN 配对得到的证书验证电子纸。请确认地址后重试安全配对。") from error

    secure_session(device, fingerprint)
    try:
        device.authenticate(client_id, key.encode())
    except (RequestException, KeyError) as error:
        raise ValueError("电子纸未接受新的网络配置配对。") from error
    finally:
        device.session.close()

    target = trust_path()
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with NamedTemporaryFile(mode="w", dir=target.parent, delete=False) as temporary:
        staged = Path(temporary.name)
        try:
            json.dump({
                "address": address,
                "fingerprint": fingerprint,
                "client_id": client_id,
                "key": key,
            }, temporary)
            os.fchmod(temporary.fileno(), 0o600)
            temporary.close()
            staged.replace(target)
        finally:
            staged.unlink(missing_ok=True)


def connect_trusted_device(address, *, reuse_device_identity=False):
    credentials = read_network_trust(None if reuse_device_identity else address)
    if credentials is None:
        raise DeviceVerificationRequired("请先用电子纸屏幕上的 PIN 验证设备。")

    device = new_device(address)
    secure_session(device, credentials["fingerprint"])
    try:
        device.authenticate(credentials["client_id"], credentials["key"].encode())
    except SSLError as error:
        device.session.close()
        if "fingerprints did not match" in str(error).lower():
            raise DeviceVerificationRequired("电子纸证书与安全配对记录不匹配。请确认地址，再验证设备。") from error
        raise ValueError("无法建立电子纸的安全连接。请唤醒设备并检查连接。") from error
    except (RequestException, KeyError) as error:
        device.session.close()
        raise ValueError("无法建立已验证的设备连接。请唤醒电子纸并确认地址与配对状态。") from error
    return device


def profile_text(request, key):
    value = request.get(key, "")
    if not isinstance(value, str) or "\x00" in value:
        raise ValueError("网络设置包含无效文本。")
    return value


def certificate_payload(value, kind):
    path = Path(value)
    suffixes = (".pem", ".cer", ".crt") if kind == "ca" else (".p12", ".pfx")
    label = "学校或单位提供的 CA 证书" if kind == "ca" else "PKCS#12 客户端证书"
    if not path.is_absolute() or path.suffix.lower() not in suffixes:
        raise ValueError(f"请选择{label}。")
    try:
        if not stat.S_ISREG(path.stat().st_mode):
            raise ValueError(f"请选择{label}文件。")
        with path.open("rb") as file:
            content = file.read(MAX_CERTIFICATE_BYTES + 1)
    except OSError as error:
        raise ValueError(f"无法读取{label}文件。") from error

    if not 0 < len(content) <= MAX_CERTIFICATE_BYTES:
        raise ValueError(f"{label}文件必须小于或等于 1 MB。")
    try:
        if kind == "ca":
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            if content.lstrip().startswith(b"-----BEGIN"):
                pem = content.decode("ascii").strip()
                if not re.fullmatch(r"-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----", pem):
                    raise ValueError("CA 证书文件应只包含一张证书")
                content = ssl.PEM_cert_to_DER_cert(pem)
            context.load_verify_locations(cadata=content)
            if not context.get_ca_certs():
                raise ValueError("没有根或中间 CA 证书")
        else:
            outer = DerSequence().decode(content, nr_elements=(2, 3))
            content_type = DerObjectId().decode(DerSequence().decode(outer[1])[0]).value
            if outer[0] != 3 or content_type not in ("1.2.840.113549.1.7.1", "1.2.840.113549.1.7.2"):
                raise ValueError("无效的 PKCS#12 结构")
    except (SSLError, ssl.SSLError, ValueError, TypeError, IndexError) as error:
        raise ValueError(f"这份文件无法识别为{label}。") from error

    digest = hashlib.sha256(content).hexdigest()[:24]
    return {
        "name": f"PaperDesk-{kind}-{digest}",
        "file": base64.b64encode(content).decode("ascii"),
        "filename": path.with_suffix(".cer").name if kind == "ca" else path.name,
    }


def build_profile(request):
    if not isinstance(request, dict):
        raise ValueError("找不到网络设置。")
    ssid = profile_text(request, "ssid")
    mode = profile_text(request, "security")
    if not 1 <= len(ssid.encode("utf-8")) <= 32 or not ssid.strip():
        raise ValueError("网络名称须包含 1 到 32 个 UTF‑8 字节。")
    if mode not in ("nonsec", "psk", "peap", "tls"):
        raise ValueError("请选择支持的 Wi‑Fi 安全方式。")

    profile = {
        "ssid": base64.b64encode(ssid.encode("utf-8")).decode("ascii"),
        "security": "eap" if mode in ("peap", "tls") else mode,
        "dhcp": "true",
        "proxy": "false",
    }
    certificates = {}
    if mode == "psk":
        password = profile_text(request, "password")
        if not (8 <= len(password.encode("utf-8")) <= 63 or re.fullmatch(r"[0-9a-fA-F]{64}", password)):
            raise ValueError("WPA2 密码须为 8 到 63 个 UTF‑8 字节，或 64 位十六进制密钥。")
        profile["passwd"] = password
    elif mode in ("peap", "tls"):
        identity = profile_text(request, "identity").strip()
        password = profile_text(request, "password") if mode == "peap" else ""
        if not identity or (mode == "peap" and not password):
            raise ValueError("请输入网络账户所需的身份信息。")
        certificates["ca"] = certificate_payload(profile_text(request, "caPath"), "ca")
        if mode == "tls":
            client = certificate_payload(profile_text(request, "clientPath"), "client")
            client["password"] = profile_text(request, "clientPassword")
            certificates["client"] = client
        profile.update(
            passwd=password,
            eap=mode,
            eap_phase2="mschapv2" if mode == "peap" else "none",
            eap_id=identity,
            eap_anid=profile_text(request, "anonymousIdentity"),
            eap_cacert=certificates["ca"]["name"],
            eap_cert=certificates.get("client", {}).get("name", ""),
        )
    return profile, certificates


def configure_profile(address, request):
    profile, certificates = build_profile(request)
    device = connect_trusted_device(address)
    uploaded = False
    try:
        saved = verify_response(device._get_endpoint(WIFI_ACCESS_POINTS), "读取已保存网络", 200).json()
        for network in saved["aplist"]:
            if network.get("ssid") == profile["ssid"] and network.get("security") == profile["security"]:
                raise ValueError("电子纸已保存同名且使用相同认证方式的网络。请选择设备上的现有网络。")

        pending = []
        for kind, payload in certificates.items():
            endpoint = f"{CERTIFICATES}/{kind}"
            installed = verify_response(device._get_endpoint(endpoint), "读取设备证书", 200).json()
            if payload["name"] not in installed["cert"]:
                pending.append((endpoint, payload))

        for endpoint, payload in pending:
            try:
                response = device._post_endpoint(endpoint, data=payload)
            except SSLError:
                raise
            except (ConnectionError, Timeout) as error:
                raise ValueError("证书写入结果待确认。请重新连接电子纸后查看配置。") from error
            verify_response(response, "写入网络证书", 204)
            uploaded = True

        try:
            response = device._put_endpoint(REGISTER_WIFI, data=profile)
        except SSLError:
            raise
        except (ConnectionError, Timeout) as error:
            raise ValueError("Wi‑Fi 写入结果待确认。请先在电子纸上查看连接状态后再操作。") from error
        verify_response(response, "保存并连接 Wi‑Fi", 204)
    except SSLError as error:
        raise ValueError("电子纸 TLS 验证失败。请核对设备地址和安全配对状态。") from error
    except ValueError as error:
        if uploaded:
            raise ValueError(f"{error} 电子纸已保存本次上传成功的网络证书。") from error
        raise
    finally:
        device.session.close()
