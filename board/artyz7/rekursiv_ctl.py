#!/usr/bin/env python3
"""CMCU-compatible single-string command driver & stateless MCP server for
Rekursiv (Smalltalk-80) running on the Digilent Arty Z7-20 over UART.

Supports:
  1. CLI mode (local on pop-os.local OR over SSH from Mac Studio):
       ./rekursiv_ctl.py --commands "warp 320 240\nclick 320 240\ntype '3 + 4'"
       ./rekursiv_ctl.py --ssh pop-os.local --commands "move 200 150\nrightclick 200 150"
       echo "warp 300 200" | ./rekursiv_ctl.py --ssh pop-os.local
  2. Stateless HTTP/SSE MCP server mode (same 2026-07-28 protocol & single
     `command(commands: str)` tool as CMCU):
       ./rekursiv_ctl.py --mcp --port 8765 [--ssh pop-os.local]

Vocabulary (CMCU command language, 640x480 coordinate space, 0,0 top-left):
  Pointer (Smalltalk-80 3-button mouse: left=Red/130, middle=Yellow/129, right=Blue/128):
    click X Y [MS]          left (Red) click; optional hold duration (e.g. 200ms)
    doubleclick X Y         double left click
    tripleclick X Y         triple left click
    middleclick X Y [MS]    middle (Yellow) click (Smalltalk pane/edit menu!)
    rightclick X Y [MS]     right (Blue) click (Smalltalk window/frame menu!)
    click / doubleclick / tripleclick / middleclick / rightclick   (where pointer is)
    move X Y                smooth animated move
    moveby DX DY            relative animated move
    warp X Y                instant warp to absolute X, Y
    drag X1 Y1 X2 Y2        left-button drag from (X1,Y1) to (X2,Y2)
    dragwarp X Y            instant warp while button is held
    mousedown [X Y] / mouseup [X Y]   left button down/up
    middledown [X Y] / middleup [X Y]
    rightdown [X Y] / rightup [X Y]
  Keyboard (US physical keycodes matching rekursiv-emulator/src/window.rs):
    type TEXT               type ASCII string (auto-shifts uppercase/symbols)
    key NAME                single keystroke (Return, Tab, BackSpace, Escape, Shift_L, ...)
    keydown NAME / keyup NAME
    chord MOD NAME          e.g. `chord Control_L d` (DoIt) or `chord Control_L p` (PrintIt)
    scancode N [MS]         raw Smalltalk keycode 0..255 (decimal or 0x hex)
    scancodedown N / scancodeup N
  Timing & Status:
    sleep DURATION          e.g. `sleep 500ms` or `sleep 1.5`
    status                  query live PL status, served page count, cursor X/Y
"""

from __future__ import annotations

import argparse
import json
import math
import os
import select
import shlex
import subprocess
import sys
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

SCREEN_W = 640
SCREEN_H = 480
MAX_COMMANDS = 500
MAX_SLEEP_MS = 300_000
PROTOCOL_VERSION = "2026-07-28"

# Smalltalk-80 mouse button codes (Xerox V2 corrected: Red=130, Yellow=129, Blue=128)
BTN_LEFT = 130
BTN_MIDDLE = 129
BTN_RIGHT = 128

KEY_SHIFT_L = 136
KEY_SHIFT_R = 137
KEY_CTRL = 138
KEY_CAPS = 139
KEY_ALT_L = 140
KEY_ALT_R = 141
KEY_SUPER = 142

# X11 keysym name -> Smalltalk-80 physical keycode (matching window.rs)
KEYSYMS: dict[str, int] = {
    "return": 13, "enter": 13, "kp_enter": 13,
    "tab": 9,
    "backspace": 8,
    "escape": 27, "esc": 27,
    "delete": 127,
    "space": 32,
    "shift_l": KEY_SHIFT_L, "shift": KEY_SHIFT_L,
    "shift_r": KEY_SHIFT_R,
    "control_l": KEY_CTRL, "control_r": KEY_CTRL, "ctrl": KEY_CTRL, "control": KEY_CTRL,
    "caps_lock": KEY_CAPS, "capslock": KEY_CAPS,
    "alt_l": KEY_ALT_L, "alt": KEY_ALT_L, "option": KEY_ALT_L,
    "alt_r": KEY_ALT_R,
    "super_l": KEY_SUPER, "super_r": KEY_SUPER, "command_l": KEY_SUPER, "command": KEY_SUPER,
    "minus": ord("-"), "equal": ord("="), "bracketleft": ord("["), "bracketright": ord("]"),
    "backslash": ord("\\"), "semicolon": ord(";"), "apostrophe": ord("'"), "grave": ord("`"),
    "comma": ord(","), "period": ord("."), "slash": ord("/"),
}

# Shifted US keyboard symbols -> unshifted physical keycode
SHIFTED_CHARS: dict[str, int] = {
    "!": ord("1"), "@": ord("2"), "#": ord("3"), "$": ord("4"), "%": ord("5"),
    "^": ord("6"), "&": ord("7"), "*": ord("8"), "(": ord("9"), ")": ord("0"),
    "_": ord("-"), "+": ord("="), "{": ord("["), "}": ord("]"), "|": ord("\\"),
    ":": ord(";"), '"': ord("'"), "~": ord("`"), "<": ord(","), ">": ord("."),
    "?": ord("/"),
}


def resolve_keysym(name: str) -> int:
    low = name.lower()
    if low in KEYSYMS:
        return KEYSYMS[low]
    if len(name) == 1:
        ch = name
        if "A" <= ch <= "Z":
            return ord(ch.lower())
        if 32 <= ord(ch) <= 126:
            return ord(ch)
    raise ValueError(f"unknown keysym {name!r}")


def parse_duration_ms(raw: str, verb: str) -> int:
    s = raw.strip()
    if s.endswith("ms"):
        val, scale = s[:-2], 1.0
    elif s.endswith("s"):
        val, scale = s[:-1], 1000.0
    else:
        val, scale = s, 1000.0
    try:
        f = float(val)
    except ValueError as exc:
        raise ValueError(f"{verb}: bad duration {raw!r}") from exc
    if not math.isfinite(f) or f < 0:
        raise ValueError(f"{verb}: bad duration {raw!r}")
    ms = int(round(f * scale))
    if ms > MAX_SLEEP_MS:
        raise ValueError(f"{verb}: {raw} exceeds {MAX_SLEEP_MS // 1000}s maximum")
    return ms


def parse_coord(tok: str, name: str, verb: str) -> int:
    try:
        v = int(tok, 10)
    except ValueError as exc:
        raise ValueError(f"{verb}: {name} {tok!r} is not an integer") from exc
    if not (0 <= v <= 65535):
        raise ValueError(f"{verb}: {name} {v} out of range")
    return v


def parse_delta(tok: str, name: str, verb: str) -> int:
    try:
        v = int(tok, 10)
    except ValueError as exc:
        raise ValueError(f"{verb}: {name} {tok!r} is not an integer") from exc
    if not (-32768 <= v <= 32767):
        raise ValueError(f"{verb}: {name} {v} out of range")
    return v


def parse_scancode(raw: str, verb: str) -> int:
    try:
        v = int(raw, 16) if raw.lower().startswith("0x") else int(raw, 10)
    except ValueError as exc:
        raise ValueError(f"{verb}: bad scancode {raw!r}") from exc
    if not (0 <= v <= 255):
        raise ValueError(f"{verb}: scancode {v} must be 0..255")
    return v


def unquote(s: str) -> str:
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ('"', "'"):
        return s[1:-1]
    return s


def parse_line(line: str) -> tuple[str, dict[str, Any]]:
    parts = line.split(None, 1)
    verb = parts[0].lower()
    rest = parts[1].strip() if len(parts) > 1 else ""
    toks = rest.split() if rest else []

    if verb == "type":
        if not rest:
            raise ValueError("type: missing text")
        return ("type", {"text": unquote(rest)})

    if verb in ("click", "middleclick", "rightclick"):
        btn = {"click": BTN_LEFT, "middleclick": BTN_MIDDLE, "rightclick": BTN_RIGHT}[verb]
        if len(toks) == 0:
            return ("click_here", {"button": btn, "times": 1, "hold": 60})
        if len(toks) in (2, 3):
            x = parse_coord(toks[0], "X", verb)
            y = parse_coord(toks[1], "Y", verb)
            hold = parse_duration_ms(toks[2], verb) if len(toks) == 3 else 60
            return ("click", {"button": btn, "x": x, "y": y, "times": 1, "hold": hold})
        raise ValueError(f"{verb}: expected [X Y [DURATION]]")

    if verb in ("doubleclick", "tripleclick"):
        times = 2 if verb == "doubleclick" else 3
        if len(toks) == 0:
            return ("click_here", {"button": BTN_LEFT, "times": times, "hold": 50})
        if len(toks) == 2:
            return ("click", {
                "button": BTN_LEFT,
                "x": parse_coord(toks[0], "X", verb),
                "y": parse_coord(toks[1], "Y", verb),
                "times": times,
                "hold": 50,
            })
        raise ValueError(f"{verb}: expected [X Y]")

    if verb in ("mousedown", "mouseup", "middledown", "middleup", "rightdown", "rightup"):
        down = verb.endswith("down")
        btn = BTN_MIDDLE if verb.startswith("middle") else BTN_RIGHT if verb.startswith("right") else BTN_LEFT
        if len(toks) == 0:
            return ("mouse_btn", {"button": btn, "down": down, "at": None})
        if len(toks) == 2:
            return ("mouse_btn", {
                "button": btn, "down": down,
                "at": (parse_coord(toks[0], "X", verb), parse_coord(toks[1], "Y", verb)),
            })
        raise ValueError(f"{verb}: expected [X Y]")

    if verb in ("move", "warp", "dragwarp"):
        if len(toks) != 2:
            raise ValueError(f"{verb}: expected X Y")
        return (verb, {"x": parse_coord(toks[0], "X", verb), "y": parse_coord(toks[1], "Y", verb)})

    if verb == "moveby":
        if len(toks) != 2:
            raise ValueError("moveby: expected DX DY")
        return ("moveby", {"dx": parse_delta(toks[0], "DX", verb), "dy": parse_delta(toks[1], "DY", verb)})

    if verb == "drag":
        if len(toks) != 4:
            raise ValueError("drag: expected X1 Y1 X2 Y2")
        return ("drag", {
            "x1": parse_coord(toks[0], "X1", verb),
            "y1": parse_coord(toks[1], "Y1", verb),
            "x2": parse_coord(toks[2], "X2", verb),
            "y2": parse_coord(toks[3], "Y2", verb),
        })

    if verb in ("key", "keydown", "keyup"):
        if len(toks) != 1:
            raise ValueError(f"{verb}: expected NAME")
        return (verb, {"code": resolve_keysym(toks[0])})

    if verb == "chord":
        if len(toks) != 2:
            raise ValueError("chord: expected MOD NAME")
        return ("chord", {"mod": resolve_keysym(toks[0]), "code": resolve_keysym(toks[1])})

    if verb == "scancode":
        if len(toks) not in (1, 2):
            raise ValueError("scancode: expected N [DURATION]")
        hold = parse_duration_ms(toks[1], verb) if len(toks) == 2 else 50
        return ("scancode", {"code": parse_scancode(toks[0], verb), "hold": hold})

    if verb in ("scancodedown", "scancodeup"):
        if len(toks) != 1:
            raise ValueError(f"{verb}: expected N")
        return (verb, {"code": parse_scancode(toks[0], verb)})

    if verb == "sleep":
        if len(toks) != 1:
            raise ValueError("sleep: expected DURATION")
        return ("sleep", {"ms": parse_duration_ms(toks[0], verb)})

    if verb == "status":
        if toks:
            raise ValueError("status: takes no arguments")
        return ("status", {})

    raise ValueError(f"unknown command {verb!r}")


def parse_script(script: str) -> tuple[list[tuple[int, str, dict[str, Any]]], list[str]]:
    parsed: list[tuple[int, str, dict[str, Any]]] = []
    errors: list[str] = []
    for lineno, raw in enumerate(script.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        try:
            op, args = parse_line(line)
            parsed.append((lineno, op, args))
        except ValueError as e:
            errors.append(f"line {lineno}: error {e}")
    return parsed, errors


class SerialLink:
    """Direct POSIX serial link to Arty Z7-20 UART0 (/dev/ttyUSB1 at 115200 8N1)."""

    def __init__(self, device: str = "/dev/ttyUSB1") -> None:
        self.device = device
        self.fd = os.open(device, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        attrs = termios.tcgetattr(self.fd)
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[3] = 0
        attrs[4] = termios.B115200
        attrs[5] = termios.B115200
        termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
        termios.tcflush(self.fd, termios.TCIOFLUSH)
        self.cur_x: int | None = None
        self.cur_y: int | None = None

    def close(self) -> None:
        os.close(self.fd)

    def send(self, cmd: str, timeout: float = 5.0) -> str:
        os.write(self.fd, (cmd + "\n").encode("ascii"))
        buf = b""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.fd], [], [], min(0.2, max(0.01, deadline - time.monotonic())))
            if r:
                chunk = os.read(self.fd, 512)
                if chunk:
                    buf += chunk
                    if b"\n" in buf:
                        break
        if b"\n" not in buf:
            raise RuntimeError(f"UART timeout waiting for reply to {cmd!r}")
        reply = buf.split(b"\n", 1)[0].decode("ascii", errors="replace").strip()
        if reply.startswith("ERR"):
            raise RuntimeError(f"firmware rejected {cmd!r}: {reply}")
        return reply

    def sync_pos(self) -> tuple[int, int]:
        if self.cur_x is not None and self.cur_y is not None:
            return self.cur_x, self.cur_y
        st = self.send("S")
        toks = st.split()
        if len(toks) >= 5 and toks[0] == "ST":
            self.cur_x = int(toks[3], 16)
            self.cur_y = int(toks[4], 16)
        else:
            self.cur_x, self.cur_y = 0, 0
        return self.cur_x, self.cur_y

    def warp(self, x: int, y: int) -> None:
        x = max(0, min(SCREEN_W - 1, x))
        y = max(0, min(SCREEN_H - 1, y))
        self.send(f"W {x} {y}")
        self.cur_x, self.cur_y = x, y

    def move_rel(self, dx: int, dy: int, steps: int = 8) -> None:
        cx, cy = self.sync_pos()
        steps = max(1, min(steps, max(abs(dx), abs(dy), 1)))
        sent_x = 0
        sent_y = 0
        for i in range(1, steps + 1):
            tx = round(dx * i / steps)
            ty = round(dy * i / steps)
            step_x = tx - sent_x
            step_y = ty - sent_y
            sent_x, sent_y = tx, ty
            if step_x or step_y:
                self.send(f"M {step_x} {step_y}")
                cx = max(0, min(SCREEN_W - 1, cx + step_x))
                cy = max(0, min(SCREEN_H - 1, cy + step_y))
            if steps > 1:
                self.send("D 12")
        self.cur_x, self.cur_y = cx, cy

    def move_to(self, x: int, y: int) -> None:
        cx, cy = self.sync_pos()
        x = max(0, min(SCREEN_W - 1, x))
        y = max(0, min(SCREEN_H - 1, y))
        self.move_rel(x - cx, y - cy, steps=10)
        # Final exact sync in case clamping occurred
        self.cur_x, self.cur_y = x, y

    def key_event(self, code: int, down: bool) -> None:
        self.send(f"K {code} {1 if down else 0}")

    def delay(self, ms: int) -> None:
        if ms <= 0:
            return
        # Send in <= 1000ms slices so UART read timeout never trips on long sleeps
        rem = ms
        while rem > 0:
            chunk = min(rem, 1000)
            self.send(f"D {chunk}", timeout=5.0)
            rem -= chunk


def execute_local(script: str, device: str) -> tuple[bool, list[str]]:
    parsed, errors = parse_script(script)
    if errors:
        return True, ["nothing was executed:"] + errors
    if not parsed:
        return True, ["no commands: the script was empty or all comments"]
    if len(parsed) > MAX_COMMANDS:
        return True, [f"{len(parsed)} commands exceeds the {MAX_COMMANDS} per call; split the take"]

    link = SerialLink(device)
    replies: list[str] = []
    failed = False
    try:
        for lineno, op, args in parsed:
            try:
                if op == "warp" or op == "dragwarp":
                    link.warp(args["x"], args["y"])
                    replies.append(f"line {lineno}: ok")
                elif op == "move":
                    link.move_to(args["x"], args["y"])
                    replies.append(f"line {lineno}: ok")
                elif op == "moveby":
                    link.move_rel(args["dx"], args["dy"])
                    replies.append(f"line {lineno}: ok")
                elif op in ("click", "click_here"):
                    if op == "click":
                        link.warp(args["x"], args["y"])
                        link.delay(30)
                    for i in range(args["times"]):
                        link.key_event(args["button"], True)
                        link.delay(args["hold"])
                        link.key_event(args["button"], False)
                        if i + 1 < args["times"]:
                            link.delay(60)
                    replies.append(f"line {lineno}: ok")
                elif op == "mouse_btn":
                    if args["at"] is not None:
                        link.warp(*args["at"])
                        link.delay(20)
                    link.key_event(args["button"], args["down"])
                    replies.append(f"line {lineno}: ok")
                elif op == "drag":
                    link.warp(args["x1"], args["y1"])
                    link.delay(30)
                    link.key_event(BTN_LEFT, True)
                    link.delay(40)
                    link.move_to(args["x2"], args["y2"])
                    link.delay(40)
                    link.key_event(BTN_LEFT, False)
                    replies.append(f"line {lineno}: ok")
                elif op == "type":
                    for ch in args["text"]:
                        if ch == "\n":
                            link.key_event(13, True)
                            link.delay(25)
                            link.key_event(13, False)
                            link.delay(25)
                        elif ch == "\t":
                            link.key_event(9, True)
                            link.delay(25)
                            link.key_event(9, False)
                            link.delay(25)
                        elif "A" <= ch <= "Z":
                            link.key_event(KEY_SHIFT_L, True)
                            link.delay(15)
                            link.key_event(ord(ch.lower()), True)
                            link.delay(25)
                            link.key_event(ord(ch.lower()), False)
                            link.delay(15)
                            link.key_event(KEY_SHIFT_L, False)
                            link.delay(20)
                        elif ch in SHIFTED_CHARS:
                            base = SHIFTED_CHARS[ch]
                            link.key_event(KEY_SHIFT_L, True)
                            link.delay(15)
                            link.key_event(base, True)
                            link.delay(25)
                            link.key_event(base, False)
                            link.delay(15)
                            link.key_event(KEY_SHIFT_L, False)
                            link.delay(20)
                        elif 32 <= ord(ch) <= 126:
                            link.key_event(ord(ch), True)
                            link.delay(25)
                            link.key_event(ord(ch), False)
                            link.delay(20)
                    replies.append(f"line {lineno}: ok")
                elif op == "key":
                    link.key_event(args["code"], True)
                    link.delay(40)
                    link.key_event(args["code"], False)
                    replies.append(f"line {lineno}: ok")
                elif op == "keydown" or op == "scancodedown":
                    link.key_event(args["code"], True)
                    replies.append(f"line {lineno}: ok")
                elif op == "keyup" or op == "scancodeup":
                    link.key_event(args["code"], False)
                    replies.append(f"line {lineno}: ok")
                elif op == "chord":
                    link.key_event(args["mod"], True)
                    link.delay(25)
                    link.key_event(args["code"], True)
                    link.delay(40)
                    link.key_event(args["code"], False)
                    link.delay(25)
                    link.key_event(args["mod"], False)
                    replies.append(f"line {lineno}: ok")
                elif op == "scancode":
                    link.key_event(args["code"], True)
                    link.delay(args["hold"])
                    link.key_event(args["code"], False)
                    replies.append(f"line {lineno}: ok")
                elif op == "sleep":
                    link.delay(args["ms"])
                    replies.append(f"line {lineno}: ok")
                elif op == "status":
                    st = link.send("S")
                    replies.append(f"line {lineno}: ok {st}")
                else:
                    raise ValueError(f"unhandled op {op}")
            except Exception as e:
                failed = True
                replies.append(f"line {lineno}: error {e}")
    finally:
        link.close()
    return failed, replies


def execute_script(script: str, device: str, ssh_host: str | None) -> tuple[bool, list[str]]:
    if not ssh_host:
        return execute_local(script, device)
    # Validate locally first so typos fail fast without an SSH round-trip
    parsed, errors = parse_script(script)
    if errors:
        return True, ["nothing was executed:"] + errors
    if not parsed:
        return True, ["no commands: the script was empty or all comments"]
    if len(parsed) > MAX_COMMANDS:
        return True, [f"{len(parsed)} commands exceeds the {MAX_COMMANDS} per call; split the take"]

    remote_cmd = f"python3 ~/src/rekursiv/board/artyz7/rekursiv_ctl.py --device {shlex.quote(device)}"
    proc = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", ssh_host, remote_cmd],
        input=script.encode("utf-8"),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=120,
    )
    out = proc.stdout.decode("utf-8", errors="replace").splitlines()
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        if err:
            out.append(f"error: {err}")
        return True, out or ["error: remote execution failed"]
    return False, out


TOOL_SPEC = {
    "name": "command",
    "description": (
        "Drive Rekursiv running 1983 Xerox Smalltalk-80 on the Arty Z7-20 FPGA over UART "
        "by sending a script in the CMCU command language. One command per line; blank lines "
        "and lines starting with # are ignored. The screen is 640x480 with 0,0 at top left.\n\n"
        "Every line gets one reply line back: `ok`, or `error <reason>`. If any line fails "
        "to parse, nothing is executed.\n\n"
        "Pointer (Smalltalk-80 3-button mouse: left=Red, middle=Yellow pane menu, right=Blue window menu):\n"
        "  click X Y [MS]          left (Red) click; MS holds button down (default 60ms)\n"
        "  middleclick X Y [MS]    middle (Yellow) click\n"
        "  rightclick X Y [MS]     right (Blue) click\n"
        "  doubleclick X Y / tripleclick X Y\n"
        "  click / middleclick / rightclick / doubleclick / tripleclick  (where pointer is)\n"
        "  move X Y                animated move\n"
        "  moveby DX DY            relative animated move\n"
        "  warp X Y                instant absolute move\n"
        "  drag X1 Y1 X2 Y2        left-button drag\n"
        "  mousedown [X Y] / mouseup [X Y] / middledown / middleup / rightdown / rightup\n\n"
        "Keyboard:\n"
        "  type TEXT               typed string (auto-shifts uppercase & symbols); quotes optional\n"
        "  key NAME                one keystroke (Return, Tab, BackSpace, Escape, Shift_L, Control_L)\n"
        "  keydown NAME / keyup NAME\n"
        "  chord MOD NAME          e.g. `chord Control_L d` (DoIt) or `chord Control_L p` (PrintIt)\n"
        "  scancode N [MS]         raw Smalltalk keycode 0..255 (decimal or 0x hex)\n\n"
        "Timing & Status:\n"
        "  sleep DURATION          e.g. `sleep 500ms` or `sleep 1.5`\n"
        "  status                  live PL status, served page count, and cursor position"
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "commands": {
                "type": "string",
                "description": "CMCU-format script, one command per line.",
            }
        },
        "required": ["commands"],
    },
}


def serve_mcp(host: str, port: int, device: str, ssh_host: str | None) -> None:
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            sys.stderr.write(f"[rekursiv-mcp] {fmt % args}\n")

        def _send_sse(self, payload: dict[str, Any]) -> None:
            body = f"event: message\ndata: {json.dumps(payload)}\n\n".encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache, no-transform")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            try:
                req = json.loads(raw.decode("utf-8"))
            except Exception as e:
                self._send_sse({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(e)}})
                return

            req_id = req.get("id")
            method = req.get("method", "")
            params = req.get("params") or {}
            meta = {"io.modelcontextprotocol/serverInfo": {"name": "rekursiv-artyz7", "version": "0.1.0"}}

            if method == "initialize":
                res: dict[str, Any] = {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "rekursiv-artyz7", "version": "0.1.0"},
                    "resultType": "complete",
                    "_meta": meta,
                }
                self._send_sse({"jsonrpc": "2.0", "id": req_id, "result": res})
            elif method == "tools/list":
                res = {"tools": [TOOL_SPEC], "cacheScope": "private", "ttlMs": 0, "resultType": "complete", "_meta": meta}
                self._send_sse({"jsonrpc": "2.0", "id": req_id, "result": res})
            elif method == "tools/call":
                name = params.get("name", "")
                arguments = params.get("arguments") or {}
                script = arguments.get("commands")
                if name != "command":
                    call_res = {"content": [{"type": "text", "text": f"unknown tool {name!r}"}], "isError": True}
                elif not isinstance(script, str):
                    call_res = {"content": [{"type": "text", "text": "missing required string argument `commands`"}], "isError": True}
                else:
                    with lock:
                        failed, lines = execute_script(script, device, ssh_host)
                    call_res = {"content": [{"type": "text", "text": "\n".join(lines)}], "isError": failed}
                call_res["resultType"] = "complete"
                call_res["_meta"] = meta
                self._send_sse({"jsonrpc": "2.0", "id": req_id, "result": call_res})
            elif method == "ping":
                self._send_sse({"jsonrpc": "2.0", "id": req_id, "result": {"resultType": "complete", "_meta": meta}})
            else:
                self._send_sse({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}})

    srv = ThreadingHTTPServer((host, port), Handler)
    sys.stderr.write(f"rekursiv-mcp listening on http://{host}:{port}/mcp/\n")
    srv.serve_forever()


def main() -> int:
    ap = argparse.ArgumentParser(description="CMCU-protocol UART driver & MCP server for Rekursiv Arty Z7-20")
    ap.add_argument("--device", default="/dev/ttyUSB1", help="Serial device on FPGA host (default: /dev/ttyUSB1)")
    ap.add_argument("--ssh", default=None, help="SSH host where Arty Z7-20 is attached (e.g. pop-os.local)")
    ap.add_argument("--commands", "-c", default=None, help="CMCU command script string (reads stdin if omitted)")
    ap.add_argument("--mcp", action="store_true", help="Run stateless HTTP/SSE MCP server")
    ap.add_argument("--host", default="127.0.0.1", help="MCP bind host (default: 127.0.0.1)")
    ap.add_argument("--port", type=int, default=8765, help="MCP port (default: 8765)")
    args = ap.parse_args()

    if args.mcp:
        serve_mcp(args.host, args.port, args.device, args.ssh)
        return 0

    script = args.commands if args.commands is not None else sys.stdin.read()
    failed, lines = execute_script(script, args.device, args.ssh)
    print("\n".join(lines))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
