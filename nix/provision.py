"""First-run BookOrbit setup, executed by bookorbit-provision.service."""

import http.client
from http.cookies import SimpleCookie
import ipaddress
import json
import os
from pathlib import Path
import pwd
import struct
import sys
import time


class ProvisionError(Exception):
    pass


def proc_endpoint(endpoint):
    # Linux prints each 32-bit word of the address in host byte order.
    address = ipaddress.ip_address(endpoint[0]).packed
    words = "".join(f"{word:08X}" for word, in struct.iter_unpack("=I", address))
    return f"{words}:{endpoint[1]:04X}"


class BookOrbit:
    def __init__(self):
        address = ipaddress.ip_address(os.environ["HOST"].strip() or "0.0.0.0")
        if address.is_unspecified:
            address = ipaddress.ip_address("127.0.0.1" if address.version == 4 else "::1")
        # Binding the client to the same address keeps credentials on the local host.
        self.connection = http.client.HTTPConnection(
            str(address), int(os.environ["PORT"]), timeout=60, source_address=(str(address), 0)
        )
        self.headers = {"Content-Type": "application/json"}
        self.cookies = SimpleCookie()

    def request(self, path, body=None, headers=None):
        method = "GET" if body is None else "POST"
        payload = None if body is None else json.dumps(body)
        self.connection.request(method, "/api/v1/" + path, payload, self.headers | (headers or {}))
        response = self.connection.getresponse()
        data = response.read()
        if response.status >= 300:
            raise ProvisionError(f"{method} {path} returned HTTP {response.status}")
        for cookie in response.headers.get_all("Set-Cookie", []):
            self.cookies.load(cookie)
        return json.loads(data) if data else None

    def needs_setup(self):
        deadline = time.monotonic() + 600
        while True:
            try:
                return self.request("auth/setup-status")["needsSetup"]
            except (OSError, http.client.HTTPException):
                self.connection.close()
                if time.monotonic() >= deadline:
                    raise ProvisionError("Timed out waiting for BookOrbit")
                time.sleep(1)

    def verify_server(self, user):
        # A different process can already own the port while BookOrbit is starting.
        # Verify the accepted socket's owner before sending secrets on this connection.
        sock = self.connection.sock
        if sock is None:
            raise ProvisionError("BookOrbit closed the setup connection")
        self.connection.auto_open = False
        server = proc_endpoint(sock.getpeername())
        client = proc_endpoint(sock.getsockname())
        uid = pwd.getpwnam(user).pw_uid
        table = "/proc/net/tcp6" if ":" in self.connection.host else "/proc/net/tcp"
        with open(table, encoding="ascii") as sockets:
            for line in sockets:
                fields = line.split()
                if fields[1] == server and fields[2] == client and int(fields[7]) == uid:
                    return
        raise ProvisionError("The setup connection does not belong to the BookOrbit service user")

    def authenticate(self, admin, fresh):
        password = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "admin-password").read_text(
            encoding="utf-8"
        ).rstrip("\r\n")
        if fresh:
            session = self.request("auth/setup", dict(admin, password=password), {
                "x-setup-token": os.environ["SETUP_BOOTSTRAP_TOKEN"],
            })
        else:
            session = self.request("auth/login", {"username": admin["username"], "password": password})
        if not session["user"]["isSuperuser"]:
            raise ProvisionError("Library provisioning requires the administrator account")
        self.headers["Authorization"] = "Bearer " + session["accessToken"]

    def logout(self):
        if "refresh_token" in self.cookies:
            cookie = self.cookies["refresh_token"].OutputString(attrs=[])
            self.request("auth/logout", {}, {"Cookie": cookie})
        self.connection.close()


def save_progress(path, progress):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(progress), encoding="utf-8")
    tmp.replace(path)


def provision(config):
    api = BookOrbit()
    state = Path(os.environ["STATE_DIRECTORY"]) / "progress.json"
    fresh = api.needs_setup()
    if not isinstance(fresh, bool):
        raise ProvisionError("Invalid response from the setup status endpoint")
    api.verify_server(config["user"])
    if fresh:
        # Record intent before the API commits so an interrupted setup can resume.
        progress = {"username": config["admin"]["username"], "libraries": []}
        save_progress(state, progress)
    elif not state.exists():
        print("Existing BookOrbit installation detected, skipping first-run setup.")
        return
    else:
        progress = json.loads(state.read_text(encoding="utf-8"))

    completed = set(progress["libraries"])
    pending = [item for item in config["libraries"] if item["name"].lower() not in completed]
    if not fresh and not pending:
        return
    if progress["username"] != config["admin"]["username"]:
        raise ProvisionError("Use the original administrator to add libraries")
    try:
        api.authenticate(config["admin"], fresh)
        existing = {item["name"].lower(): item for item in api.request("libraries")} if pending else {}
        for library in pending:
            name = library["name"].lower()
            if name in existing:
                current = existing[name]
                paths = {folder["path"] for folder in current["folders"]}
                if paths != set(library["folders"]) or current["readOnly"] != library["readOnly"]:
                    raise ProvisionError("An existing library has conflicting folders or read-only settings")
            else:
                api.request("libraries", library)
            progress["libraries"].append(name)
            save_progress(state, progress)
        print(f"BookOrbit setup complete, {len(pending)} library declarations processed.")
    finally:
        api.logout()


if __name__ == "__main__":
    try:
        provision(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8")))
    except ProvisionError as error:
        sys.exit(f"BookOrbit provisioning failed. {error}")
    except (OSError, ValueError, KeyError, http.client.HTTPException) as error:
        # HTTP errors and parsing exceptions can include credentials or response bodies.
        sys.exit(f"BookOrbit provisioning failed ({type(error).__name__}). Check the service and credentials.")
