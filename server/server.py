import argparse
import json
import os
import queue
import socket
import socketserver
import threading
import time
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


UDP_PORT = 38037
TCP_PORT = 38038
HTTP_PORT = 8037
MAGIC = b"DISCOVER_SERVER"
RESPONSE = b"SERVER_HERE"

IGNORE_DIRS = {
    ".git",
    ".idea",
    ".vscode",
    "__pycache__",
    "node_modules",
    "server",
}

IGNORE_PATHS = set()


class State:
    def __init__(self, project_dir: Path, udp_port: int, tcp_port: int, http_port: int):
        self.project_dir = project_dir.resolve()
        self.udp_port = udp_port
        self.tcp_port = tcp_port
        self.http_port = http_port
        self.ignore_paths = set(IGNORE_PATHS)
        self.clients = []
        self.clients_lock = threading.Lock()
        self.last_client_message = None
        self.commands = queue.Queue()
        self.running = True
        self.startup_errors = queue.Queue()


def log(*parts):
    print("[server]", *parts, flush=True)


def choose_project_dir() -> Path:
    try:
        import tkinter as tk
        from tkinter import filedialog

        root = tk.Tk()
        root.withdraw()
        selected = filedialog.askdirectory(title="Choose Love2D project folder")
        root.destroy()
        if selected:
            return Path(selected)
    except Exception as err:
        log("folder dialog unavailable:", err)

    typed = input("Project folder path: ").strip().strip('"')
    return Path(typed)


def local_ip() -> str:
    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        probe.connect(("8.8.8.8", 80))
        return probe.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        probe.close()


def normalize_rel_path(path: str) -> str:
    return path.strip().strip('"').strip("'").replace("\\", "/").strip("/")


def is_ignored(rel_path: str, state: State) -> bool:
    rel_path = normalize_rel_path(rel_path)
    parts = rel_path.split("/") if rel_path else []

    if any(part in IGNORE_DIRS for part in parts):
        return True

    for ignored in state.ignore_paths:
        if rel_path == ignored or rel_path.startswith(ignored + "/"):
            return True

    return False


def iter_project_files(state: State):
    project_dir = state.project_dir
    for root, dirs, files in os.walk(project_dir):
        root_path = Path(root)
        root_rel = root_path.relative_to(project_dir).as_posix()
        root_rel = "" if root_rel == "." else root_rel
        kept_dirs = []

        for dirname in dirs:
            child_rel = normalize_rel_path(f"{root_rel}/{dirname}" if root_rel else dirname)
            if not is_ignored(child_rel, state):
                kept_dirs.append(dirname)

        dirs[:] = kept_dirs

        for filename in files:
            full_path = root_path / filename
            rel_path = full_path.relative_to(project_dir).as_posix()
            if rel_path.startswith(".") or is_ignored(rel_path, state):
                continue
            yield rel_path


def build_manifest(state: State, entry: str):
    files = sorted(iter_project_files(state))
    if entry not in files:
        raise FileNotFoundError(f"entry file not found in project: {entry}")

    return {
        "files": files,
        "entry": entry,
        "baseUrl": f"http://{local_ip()}:{state.http_port}/",
    }


def send_line(client, line: str):
    client.sendall((line + "\n").encode("utf-8"))


def broadcast(state: State, line: str):
    dead = []
    sent = 0
    with state.clients_lock:
        for client in state.clients:
            try:
                send_line(client, line)
                sent += 1
            except OSError:
                dead.append(client)

        for client in dead:
            try:
                state.clients.remove(client)
            except ValueError:
                pass

    return sent


def send_push(state: State, entry: str):
    try:
        manifest = build_manifest(state, entry)
    except Exception as err:
        log("push failed:", err)
        return

    payload = json.dumps(manifest, ensure_ascii=False, separators=(",", ":"))
    sent = broadcast(state, f"push({payload})")
    log("push sent:", len(manifest["files"]), "files from", state.project_dir, "clients:", sent)
    if sent == 0:
        log("warning: no connected clients, nothing received the push")


def send_clear(state: State):
    sent = broadcast(state, "clear()")
    log("clear sent", "clients:", sent)
    if sent == 0:
        log("warning: no connected clients, nothing received clear")


def udp_discovery_server(state: State):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("", state.udp_port))
    except OSError as err:
        state.startup_errors.put(f"udp port {state.udp_port}: {err}")
        state.running = False
        sock.close()
        return

    sock.settimeout(1)
    log("udp discovery listening on", state.udp_port)

    while state.running:
        try:
            data, address = sock.recvfrom(1024)
        except socket.timeout:
            continue
        except OSError:
            break

        if data == MAGIC:
            sock.sendto(RESPONSE, address)
            log("discovery response to", address[0])

    sock.close()


class TcpHandler(socketserver.BaseRequestHandler):
    def setup(self):
        self.server.state.clients_lock.acquire()
        self.server.state.clients.append(self.request)
        self.server.state.clients_lock.release()
        log("tcp client connected:", self.client_address[0])

    def handle(self):
        file = self.request.makefile("r", encoding="utf-8", newline="\n")
        try:
            for line in file:
                line = line.rstrip("\n")
                if not line:
                    continue
                self.server.state.last_client_message = line
                log("client:", line)
        except OSError as err:
            log("client read error:", err)

    def finish(self):
        with self.server.state.clients_lock:
            try:
                self.server.state.clients.remove(self.request)
            except ValueError:
                pass
        log("tcp client disconnected:", self.client_address[0])


class TcpServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address, handler, state: State):
        self.state = state
        super().__init__(server_address, handler)


def tcp_server(state: State):
    try:
        server = TcpServer(("", state.tcp_port), TcpHandler, state)
    except OSError as err:
        state.startup_errors.put(f"tcp port {state.tcp_port}: {err}")
        state.running = False
        return

    with server:
        server.timeout = 1
        log("tcp control listening on", state.tcp_port)
        while state.running:
            server.handle_request()


class ProjectHttpHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, directory=None, **kwargs):
        super().__init__(*args, directory=directory, **kwargs)

    def log_message(self, fmt, *args):
        log("http:", fmt % args)

    def do_GET(self):
        log("http get:", self.path)
        super().do_GET()


def http_server(state: State):
    handler = lambda *args, **kwargs: ProjectHttpHandler(
        *args,
        directory=str(state.project_dir),
        **kwargs,
    )

    try:
        server = ThreadingHTTPServer(("", state.http_port), handler)
    except OSError as err:
        state.startup_errors.put(f"http port {state.http_port}: {err}")
        state.running = False
        return

    with server:
        server.timeout = 1
        log("http files listening on", state.http_port)
        while state.running:
            server.handle_request()


def print_status(state: State):
    with state.clients_lock:
        client_count = len(state.clients)
    log("status:", f"clients={client_count}", f"project={state.project_dir}")
    if state.last_client_message:
        log("last client:", state.last_client_message)
    else:
        log("last client: none")


def console_loop(state: State, default_entry: str):
    log("commands: push, clear, status, folder <path>, entry <file>, list, ignore <path>, unignore <path>, ignores, quit")
    entry = default_entry

    while state.running:
        while True:
            try:
                startup_error = state.startup_errors.get_nowait()
            except queue.Empty:
                break
            log("startup error:", startup_error)

        try:
            command = input("> ").strip()
        except (EOFError, KeyboardInterrupt):
            command = "quit"

        if not command:
            continue

        if command == "quit" or command == "exit":
            state.running = False
            break

        if command == "push":
            send_push(state, entry)
            continue

        if command == "clear":
            send_clear(state)
            continue

        if command == "status":
            print_status(state)
            continue

        if command == "list":
            files = list(iter_project_files(state))
            log("project:", state.project_dir)
            log("entry:", entry)
            log("files:", len(files))
            for file in files[:50]:
                print("  " + file)
            if len(files) > 50:
                print(f"  ... {len(files) - 50} more")
            continue

        if command == "ignores":
            log("default ignored dir names:", ", ".join(sorted(IGNORE_DIRS)))
            if state.ignore_paths:
                log("custom ignored paths:")
                for path in sorted(state.ignore_paths):
                    print("  " + path)
            else:
                log("custom ignored paths: none")
            continue

        if command.startswith("ignore "):
            path = normalize_rel_path(command[7:])
            if not path:
                log("ignore path is empty")
                continue
            state.ignore_paths.add(path)
            log("ignored:", path)
            continue

        if command.startswith("unignore "):
            path = normalize_rel_path(command[9:])
            state.ignore_paths.discard(path)
            log("unignored:", path)
            continue

        if command.startswith("entry "):
            entry = command[6:].strip().replace("\\", "/")
            log("entry set:", entry)
            continue

        if command.startswith("folder "):
            next_dir = Path(command[7:].strip().strip('"')).resolve()
            if not next_dir.is_dir():
                log("folder not found:", next_dir)
                continue
            state.project_dir = next_dir
            log("project folder set:", state.project_dir)
            continue

        log("unknown command:", command)


def parse_args():
    parser = argparse.ArgumentParser(description="Love2D mobile loader dev server")
    parser.add_argument("--project", "-p", help="folder to serve as the project")
    parser.add_argument("--entry", "-e", default="main.lua", help="project entry file")
    parser.add_argument("--udp-port", type=int, default=UDP_PORT, help="UDP discovery port")
    parser.add_argument("--tcp-port", type=int, default=TCP_PORT, help="TCP control port")
    parser.add_argument("--http-port", type=int, default=HTTP_PORT, help="HTTP file server port")
    parser.add_argument("--push", action="store_true", help="send push when a client connects manually from console startup")
    return parser.parse_args()


def main():
    args = parse_args()
    project_dir = Path(args.project).resolve() if args.project else choose_project_dir().resolve()

    if not project_dir.is_dir():
        log("project folder does not exist:", project_dir)
        return 1

    state = State(project_dir, args.udp_port, args.tcp_port, args.http_port)
    log("project folder:", state.project_dir)
    log("server ip:", local_ip())
    log("ports:", f"udp={state.udp_port}", f"tcp={state.tcp_port}", f"http={state.http_port}")

    threads = [
        threading.Thread(target=udp_discovery_server, args=(state,), daemon=True),
        threading.Thread(target=tcp_server, args=(state,), daemon=True),
        threading.Thread(target=http_server, args=(state,), daemon=True),
    ]

    for thread in threads:
        thread.start()

    time.sleep(0.3)
    while True:
        try:
            startup_error = state.startup_errors.get_nowait()
        except queue.Empty:
            break
        log("startup error:", startup_error)

    if not state.running:
        log("server failed to start. Try different ports, for example:")
        log("python server/server.py --udp-port 39037 --tcp-port 39038 --http-port 8037")
        return 1

    if args.push:
        time.sleep(0.5)
        send_push(state, args.entry)

    console_loop(state, args.entry)
    log("shutting down")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
