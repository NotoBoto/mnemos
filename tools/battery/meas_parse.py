"""Parses Android dumps for tools/battery/meas and appends a row to
docs/measurements.md, comparing it with the previous row of the same scenario.

Usage: python meas_parse.py <dump_dir> <uid> <scenario> <minutes> <commit> <md> [note]
<dump_dir> holds checkin.txt (dumpsys batterystats --checkin), meminfo.txt,
gfxinfo.txt, start.txt (am start -W outputs) and lab.txt (MNEMOS_LAB lines).
Only numbers are written: no names, paths, ids or account data.
"""
import datetime
import json
import os
import re
import statistics
import sys

COLUMNS = [
    ("mah", "mAh"),
    ("cpu_ms", "CPU, мс"),
    ("wakelock_ms", "wakelock, мс"),
    ("alarms", "будильники"),
    ("radio_wakeups", "пробуждения радио"),
    ("jobs", "задания"),
    ("mobile_active_ms", "моб. радио, мс"),
    ("wifi_rx_kb", "Wi-Fi rx, КБ"),
    ("wifi_tx_kb", "Wi-Fi tx, КБ"),
    ("mobile_kb", "моб. rx+tx, КБ"),
    ("cold_start_ms", "холодный старт, мс"),
    ("janky_pct", "пропущ. кадры, %"),
    ("pss_mb", "память PSS, МБ"),
    ("reopen_ms", "TDLib готов, мс"),
    ("reopen_kb", "TDLib переподкл., КБ"),
]


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except FileNotFoundError:
        return ""


def parse_checkin(text, uid):
    r = {k: 0 for k in ("cpu_ms", "wakelock_ms", "alarms", "radio_wakeups",
                        "jobs", "mobile_active_ms", "wifi_rx_kb", "wifi_tx_kb",
                        "mobile_kb")}
    r["mah"] = 0.0
    for line in text.splitlines():
        f = line.split(",")
        if len(f) < 4:
            continue
        if f[1] == uid and f[2] == "l":
            kind = f[3]
            try:
                if kind == "cpu":
                    r["cpu_ms"] += int(f[4]) + int(f[5])
                elif kind == "wl":
                    # name, <time>,f,<count>,..., <time>,p,<count>,...:
                    # the partial wakelock time stands right before "p".
                    r["wakelock_ms"] += int(f[f.index("p") - 1])
                elif kind == "pwi":
                    # uid, <mAh>, ... (estimated power use of this uid)
                    r["mah"] += float(f[5])
                elif kind == "wua":
                    r["alarms"] += int(f[5])
                elif kind == "jb":
                    r["jobs"] += int(f[6])
                elif kind == "nt":
                    mrx, mtx, wrx, wtx = (int(x) for x in f[4:8])
                    r["mobile_kb"] += (mrx + mtx) // 1024
                    r["wifi_rx_kb"] += wrx // 1024
                    r["wifi_tx_kb"] += wtx // 1024
                    if len(f) > 13:
                        r["mobile_active_ms"] += int(f[12]) // 1000
                    if len(f) > 17:
                        r["radio_wakeups"] += int(f[16]) + int(f[17])
            except (ValueError, IndexError):
                pass
    r["mah"] = round(r["mah"], 2)
    return r


def parse_start(text):
    times = [int(m) for m in re.findall(r"TotalTime:\s*(\d+)", text)]
    return int(statistics.median(times)) if times else None


def parse_gfx(text):
    total = re.search(r"Total frames rendered:\s*(\d+)", text)
    janky = re.search(r"Janky frames:\s*(\d+)", text)
    if not total or not janky or int(total.group(1)) == 0:
        return None
    return round(100 * int(janky.group(1)) / int(total.group(1)), 1)


def parse_mem(text):
    m = re.search(r"TOTAL PSS:\s*(\d+)", text) or \
        re.search(r"TOTAL\s+(\d+)", text)
    return round(int(m.group(1)) / 1024, 1) if m else None


def parse_lab(text):
    r = {}
    for line in text.splitlines():
        if "MNEMOS_LAB c19 " not in line:
            continue
        data = json.loads(line.split("MNEMOS_LAB c19 ", 1)[1])
        if data.get("event") == "reopened":
            r["reopen_ms"] = data["ready_ms"]
            r["reopen_kb"] = (data["sent_bytes"] + data["received_bytes"]) // 1024
    return r


def previous_row(md, scenario):
    if not os.path.exists(md):
        return None
    last = None
    for line in read(md).splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) == len(COLUMNS) + 5 and cells[2] == scenario:
            last = cells
    return last


def fmt(v):
    return "—" if v is None else str(v)


def main():
    dump, uid, scenario, minutes, commit, md = (a.strip() for a in sys.argv[1:7])
    note = sys.argv[7] if len(sys.argv) > 7 else ""
    row = parse_checkin(read(os.path.join(dump, "checkin.txt")), uid)
    row["cold_start_ms"] = parse_start(read(os.path.join(dump, "start.txt")))
    row["janky_pct"] = parse_gfx(read(os.path.join(dump, "gfxinfo.txt")))
    row["pss_mb"] = parse_mem(read(os.path.join(dump, "meminfo.txt")))
    row.update(parse_lab(read(os.path.join(dump, "lab.txt"))))

    prev = previous_row(md, scenario)
    cells = []
    flagged = []
    for i, (key, title) in enumerate(COLUMNS):
        value = row.get(key)
        text = fmt(value)
        if prev is not None and value is not None:
            try:
                old = float(prev[4 + i])
                if old != 0 and abs(float(value) - old) / abs(old) > 0.10:
                    text += " ⚠"
                    flagged.append(title)
            except ValueError:
                pass
        cells.append(text)

    if not os.path.exists(md):
        with open(md, "w", encoding="utf-8", newline="\n") as f:
            f.write("# Замеры энергии и производительности\n\n")
            f.write("Строки добавляет `tools/battery/meas` (`plan/README.md`, "
                    "шаг 4; `MNEMOS_REQUIREMENTS.md`, 3.7–3.8). ⚠ — отклонение "
                    "больше ±10% от прошлой строки того же сценария.\n\n")
            f.write("| Дата | Коммит | Сценарий | Минут | " +
                    " | ".join(t for _, t in COLUMNS) + " | Заметки |\n")
            f.write("|" + "---|" * (len(COLUMNS) + 5) + "\n")
    date = datetime.date.today().isoformat()
    with open(md, "a", encoding="utf-8", newline="\n") as f:
        f.write(f"| {date} | {commit} | {scenario} | {minutes} | " +
                " | ".join(cells) + f" | {note} |\n")
    print(json.dumps({"scenario": scenario, **row}, ensure_ascii=False))
    if flagged:
        print("deviation > 10%: " + ", ".join(flagged))


if __name__ == "__main__":
    main()
