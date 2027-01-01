#!/usr/bin/env python3
"""Нагрузочная проба Sentry для теста отказа зоны.

Отправляет синтетические события на ingest-endpoint Sentry с заданным темпом
и пишет CSV: `epoch,status,latency_ms`. Это взгляд «со стороны клиента»:
статус 200 — событие принято, 429 — сработал rate limit, 0 — запрос не
дошёл (таймаут, сброс соединения). По этим строкам test-zone-failure.sh
считает принятый темп, p99 и долю 429 до, во время и после отказа зоны.

Использование:
  ./scripts/sentry-load-probe.py --dsn http://key@host/3 --rate 1 \\
      --duration 600 --out /tmp/load.csv

Без `--duration` работает до SIGINT/SIGTERM. Завершается по сигналу, чтобы
тест мог остановить нагрузку сразу после замера.
"""

import argparse
import json
import signal
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

STOP = False


def _stop(*_args):
    global STOP
    STOP = True


def parse_dsn(dsn):
    parts = urllib.parse.urlsplit(dsn)
    if not parts.scheme or not parts.hostname or not parts.username:
        raise SystemExit(f"ERROR: не разобрал DSN: {dsn}")
    project = parts.path.strip("/").split("/")[0]
    if not project:
        raise SystemExit(f"ERROR: в DSN нет project id: {dsn}")
    return parts.username, parts.hostname, parts.port, project, parts.scheme


def envelope(key, scheme, host, port, project, event_id):
    netloc = host if port is None else f"{host}:{port}"
    header = {
        "event_id": event_id,
        "dsn": f"{scheme}://{key}@{netloc}/{project}",
        "sent_at": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
    }
    event = {
        "event_id": event_id,
        "timestamp": time.time(),
        "platform": "python",
        "level": "info",
        "logger": "zone-failure-probe",
        "message": "zone-failure load probe",
        "extra": {"probe": True},
    }
    body = "\n".join(
        (
            json.dumps(header, separators=(",", ":")),
            json.dumps({"type": "event"}, separators=(",", ":")),
            json.dumps(event, separators=(",", ":")),
        )
    )
    url = f"{scheme}://{netloc}/api/{project}/envelope/?sentry_key={key}"
    return url, body.encode()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dsn", required=True)
    ap.add_argument("--rate", type=float, default=1.0, help="событий в секунду")
    ap.add_argument("--duration", type=float, default=0.0, help="0 — до сигнала")
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    key, host, port, project, scheme = parse_dsn(args.dsn)
    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)

    interval = 1.0 / args.rate if args.rate > 0 else 1.0
    started = time.time()
    next_at = started
    with open(args.out, "w", buffering=1, encoding="utf-8") as out:
        while not STOP:
            if args.duration and time.time() - started >= args.duration:
                break
            event_id = uuid.uuid4().hex
            url, body = envelope(key, scheme, host, port, project, event_id)
            request = urllib.request.Request(
                url,
                data=body,
                method="POST",
                headers={"Content-Type": "application/x-sentry-envelope"},
            )
            t0 = time.time()
            status = 0
            try:
                with urllib.request.urlopen(request, timeout=args.timeout) as resp:
                    status = resp.status
                    resp.read(1)
            except urllib.error.HTTPError as exc:
                status = exc.code
            except Exception:  # noqa: BLE001 — сеть может упасть целиком
                status = 0
            latency_ms = int((time.time() - t0) * 1000)
            out.write(f"{t0:.3f},{status},{latency_ms}\n")
            next_at += interval
            pause = next_at - time.time()
            if pause > 0:
                # Спящий сон прерывается сигналом не мгновенно; шаг 0.2 с даёт
                # остановку за доли секунды после SIGTERM.
                while pause > 0 and not STOP:
                    time.sleep(min(pause, 0.2))
                    pause = next_at - time.time()
            else:
                next_at = time.time()


if __name__ == "__main__":
    main()
