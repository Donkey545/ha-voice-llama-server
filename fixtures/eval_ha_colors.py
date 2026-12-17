#!/usr/bin/env python3
"""Colour / colour-temperature / area-scoping eval for HassLightSet.

Separate from eval_ha.py on purpose: the 8-case regression eval must keep
measuring the same behaviours, and these 4 cases measure the schema patch
(enum colour, kelvin temperature, brightness percent) plus room-wide targeting.

Usage:
    python3 fixtures/eval_ha_colors.py [fixture.json]

Default fixture is fixtures/ha_prompt_colors.json: the patched schema plus the
instruction block and a four-light Master Bedroom area, i.e. production shape.
Pass fixtures/ha_prompt.json to measure the schema alone.
"""
import copy
import json
import sys
import time
import urllib.request

URL = "http://127.0.0.1:8090/v1/chat/completions"
FIXTURE_PATH = "fixtures/ha_prompt_colors.json"


def post_chat(payload):
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(URL, data=data, headers={"Content-Type": "application/json"})
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return body, elapsed_ms


def check_warm_white(name, args):
    if name != "HassLightSet":
        return False, "expected HassLightSet"
    if "color" in args:
        return False, "color key present; warm white must not be sent as a colour"
    t = args.get("temperature")
    if not isinstance(t, (int, float)) or isinstance(t, bool):
        return False, "no numeric temperature"
    if not 2400 <= t <= 3000:
        return False, f"temperature {t} outside 2400-3000 K"
    return True, "ok"


def check_red(name, args):
    if name != "HassLightSet":
        return False, "expected HassLightSet"
    if "temperature" in args:
        return False, "temperature key present; color and temperature are exclusive"
    if str(args.get("color", "")).lower() != "red":
        return False, "color is not 'red'"
    return True, "ok"


def check_room_off(name, args):
    if not name:
        return False, "no tool call"
    if "name" in args:
        return False, "name present; room-wide command must not name a device"
    if not args.get("area"):
        return False, "no area"
    return True, "ok"


def check_one_percent(name, args):
    if name != "HassLightSet":
        return False, "expected HassLightSet"
    if "brightness_pct" in args:
        return False, "brightness_pct present; intent slot is brightness"
    if args.get("brightness") != 1:
        return False, "brightness is not integer 1"
    return True, "ok"


CASES = [
    ("Set the master bedroom lights to warm white", check_warm_white),
    ("Set the master bedroom lights to red", check_red),
    ("Turn off the master bedroom lights", check_room_off),
    ("Set the master bedroom lights to one percent", check_one_percent),
]


def main():
    fixture = sys.argv[1] if len(sys.argv) > 1 else FIXTURE_PATH
    with open(fixture, "r", encoding="utf-8") as f:
        base_payload = json.load(f)

    _, cold_ms = post_chat(base_payload)
    print(f"Fixture: {fixture}")
    print(f"Cold prefix pass: {cold_ms:.1f} ms\n")

    passed = 0
    latencies = []

    for utterance, check in CASES:
        payload = copy.deepcopy(base_payload)
        payload["messages"][-1]["content"] = utterance
        resp, ms = post_chat(payload)
        latencies.append(ms)

        msg = resp["choices"][0]["message"]
        tool_calls = msg.get("tool_calls") or []
        if not tool_calls:
            print(f"[FAIL] '{utterance}' -> no tool_calls returned ({ms:.1f} ms)")
            continue

        fn = tool_calls[0]["function"]
        name = fn.get("name")
        raw = fn.get("arguments", "{}")
        try:
            args = json.loads(raw)
        except json.JSONDecodeError:
            print(f"[FAIL] '{utterance}' -> invalid JSON args: {raw} ({ms:.1f} ms)")
            continue

        ok, why = check(name, args)
        if ok:
            passed += 1
            print(f"[PASS] '{utterance}' -> {name}({json.dumps(args, sort_keys=True)}) [{ms:.1f} ms]")
        else:
            print(f"[FAIL] '{utterance}' -> {name}({json.dumps(args, sort_keys=True)}) : {why} [{ms:.1f} ms]")

    avg_ms = sum(latencies) / len(latencies)
    print(f"\nSummary: {passed}/{len(CASES)} passed | Avg warm latency: {avg_ms:.1f} ms")
    sys.exit(0 if passed == len(CASES) else 1)


if __name__ == "__main__":
    main()
