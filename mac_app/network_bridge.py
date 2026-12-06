import base64
from ipaddress import IPv4Address, IPv4Network
from queue import Empty, Queue
import socket
import ssl
from time import monotonic
from urllib.parse import urlsplit

import ifaddr
from requests import RequestException
from zeroconf import IPVersion, ServiceBrowser, ServiceStateChange, Zeroconf

from export_notes import MissingCredentials, connect_device, tr


DEVICE_SERVICES = ("_digitalpaper._tcp.local.", "_dp_fujitsu._tcp.local.", "_dp_readmoo._tcp.local.")


def local_ipv4_networks():
    return tuple(
        IPv4Network((ip.ip, ip.network_prefix), strict=False)
        for adapter in ifaddr.get_adapters()
        if not adapter.name.startswith(("lo", "tun", "utun", "tap"))
        for ip in adapter.ips
        if isinstance(ip.ip, str)
    )


def discover_devices(send):
    events = Queue()
    networks = local_ipv4_networks()
    reported = set()
    deadline = monotonic() + 6

    def collect(zeroconf, service_type, name, state_change):
        if state_change in (ServiceStateChange.Added, ServiceStateChange.Updated):
            events.put((service_type, name))

    with Zeroconf(ip_version=IPVersion.V4Only) as zeroconf:
        browser = ServiceBrowser(zeroconf, list(DEVICE_SERVICES), handlers=[collect])
        try:
            while (remaining := deadline - monotonic()) > 0:
                try:
                    service_type, name = events.get(timeout=remaining)
                except Empty:
                    break
                remaining = deadline - monotonic()
                if remaining <= 0:
                    break
                info = zeroconf.get_service_info(service_type, name, timeout=min(600, int(remaining * 1000)))
                if info is None:
                    continue
                addresses = map(IPv4Address, info.parsed_addresses(IPVersion.V4Only))
                usable = [address for address in addresses
                          if not (address.is_loopback or address.is_multicast or address.is_unspecified)]
                usable.sort(key=lambda address: (not any(address in network for network in networks), address))
                if not usable or usable[0] in reported:
                    continue
                address = usable[0]
                reported.add(address)
                label = name.removesuffix(f".{service_type}") or "Digital Paper"
                send("device", address=str(address), name=label)
        finally:
            browser.cancel()


def response_object(device, path):
    try:
        response = device._get_endpoint(path)
        response.raise_for_status()
        result = response.json()
        if isinstance(result, dict):
            return result
    except (RequestException, ValueError):
        pass
    return {}


def ssid_name(encoded):
    if not isinstance(encoded, str) or not encoded:
        return None
    try:
        return base64.b64decode(encoded, validate=True).decode("utf-8", errors="replace")
    except ValueError:
        return encoded


def network_entry(entry):
    if not isinstance(entry, dict) or not (name := ssid_name(entry.get("ssid"))):
        return None
    result = {"name": name}
    if isinstance(entry.get("security"), str):
        result["security"] = entry["security"]
    if entry.get("state") in ("connected", "connecting", "saved", "disabled", "none"):
        result["connected"] = entry["state"] == "connected"
    return result


def network_status(device, send):
    result = {"address": device.addr}
    firmware = response_object(device, "/system/status/firmware_version")
    for output, key in (("model", "model_name"), ("firmware", "value")):
        if isinstance(firmware.get(key), str):
            result[output] = firmware[key]

    enabled = response_object(device, "/system/configs/wifi").get("value")
    if enabled in ("on", "off"):
        result["wifiEnabled"] = enabled == "on"

    state = response_object(device, "/system/status/wifi_state")
    current_name = None
    if isinstance(state.get("state"), str):
        result["state"] = state["state"]
        if state["state"] in ("connecting", "connected"):
            current_name = ssid_name(state.get("ssid"))
            if state["state"] == "connected" and current_name is not None:
                result["connectedNetwork"] = current_name

    saved = response_object(device, "/system/configs/wifi_accesspoints").get("aplist")
    if isinstance(saved, list):
        networks = []
        for entry in saved:
            network = network_entry(entry)
            if network is None:
                continue
            if state.get("state") == "connected" and current_name is not None:
                security_matches = not state.get("security") or state["security"] == network.get("security")
                network["connected"] = network["name"] == current_name and security_matches
            elif enabled == "off" or state.get("state") in ("none", "saved", "disabled", "connecting"):
                network["connected"] = False
            networks.append(network)
        result["networks"] = networks

    pen = response_object(device, "/system/status/battery").get("pen")
    if isinstance(pen, str) and 1 <= len(pen) <= 3 and pen.isascii() and pen.isdecimal():
        pen = int(pen)
    if type(pen) is int and 0 <= pen <= 100:
        result["penBatteryLevel"] = pen

    send("network", **result)


def scan_networks(device, send):
    response = device._post_endpoint("/system/controls/wifi_accesspoints/scan")
    if response.status_code == 403:
        raise ValueError(tr(
            "设备暂时无法扫描。请确认电子纸已打开 Wi‑Fi。",
            "The device cannot scan right now. Make sure Wi-Fi is enabled on the Digital Paper.",
        ))
    if response.status_code in (404, 405):
        raise ValueError(tr(
            "当前设备固件未提供附近 Wi‑Fi 扫描接口。",
            "The current firmware does not support scanning for nearby Wi-Fi networks.",
        ))
    if response.status_code == 503:
        raise ValueError(tr(
            "电子纸正在处理另一项操作，请稍后再扫描。",
            "The Digital Paper is busy with another operation. Try scanning again in a moment.",
        ))
    response.raise_for_status()
    body = response.json()
    if not isinstance(body, dict) or not isinstance(body.get("aplist"), list):
        raise ValueError(tr("电子纸返回了无法识别的 Wi‑Fi 扫描结果。", "The Digital Paper returned unrecognized Wi-Fi scan results."))

    networks = {}
    for entry in body["aplist"]:
        network = network_entry(entry)
        if network is None:
            continue
        key = (network["name"], network.get("security"))
        if key not in networks or network.get("connected"):
            networks[key] = network
    send("scan", networks=list(networks.values()))


def diagnose(address, send):
    try:
        target = urlsplit(f"//{address or ''}")
        if not target.hostname or target.username is not None or target.path or target.query or target.fragment:
            raise ValueError
        host, port = target.hostname, target.port or 8443
    except ValueError:
        send("diagnostic", check="tcp", ok=False, message=tr(
            "请输入设备的 IP 地址或主机名。",
            "Enter the device IP address or hostname.",
        ))
        return

    try:
        connection = socket.create_connection((host, port), timeout=3)
    except socket.gaierror:
        send("diagnostic", check="tcp", ok=False, message=tr(
            "无法解析设备地址。请在电子纸上确认当前 IP。",
            "Could not resolve the device address. Check the current IP on the Digital Paper.",
        ))
        return
    except OSError:
        send("diagnostic", check="tcp", ok=False,
             message=tr(
                 f"无法访问设备端口 {port}。请唤醒电子纸，并确认 Mac 和电子纸处于可互访的局域网。",
                 f"Device port {port} is unreachable. Wake the Digital Paper and make sure it and your Mac can reach each other over the local network.",
             ))
        return

    send("diagnostic", check="tcp", ok=True, message=tr(f"设备端口 {port} 可以访问。", f"Device port {port} is reachable."))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    # This read-only check reports whether the transport handshakes, not the peer identity.
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    with connection:
        try:
            with context.wrap_socket(connection, server_hostname=host) as secure:
                version = secure.version()
        except OSError:
            send("diagnostic", check="tls", ok=False,
                 message=tr(
                     "电子纸的 HTTPS 握手失败。请核对设备地址及代理或 VPN 的局域网路由。",
                     "The HTTPS handshake with the Digital Paper failed. Check the device address and local network routing for any proxy or VPN.",
                 ))
            return

    send("diagnostic", check="tls", ok=True, message=tr(
        f"HTTPS 握手成功（{version}）。",
        f"HTTPS handshake succeeded ({version}).",
    ))

    try:
        device = connect_device(address, timeout=(3, 4))
        if not device.ping():
            raise ValueError
    except MissingCredentials:
        send("diagnostic", check="pairing", ok=False, message=tr(
            "本机缺少配对凭据。请用电子纸显示的 PIN 完成首次配对。",
            "This Mac has no pairing credentials. Pair it using the PIN shown on the Digital Paper.",
        ))
    except (RequestException, KeyError, OSError, ValueError):
        send("diagnostic", check="pairing", ok=False, message=tr(
            "电子纸未通过配对验证。请核对当前连接的是已配对的设备。",
            "Pairing verification failed. Make sure you are connecting to the paired Digital Paper.",
        ))
    else:
        send("diagnostic", check="pairing", ok=True, message=tr(
            "电子纸已通过配对验证。",
            "The Digital Paper passed pairing verification.",
        ))
