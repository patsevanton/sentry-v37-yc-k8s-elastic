#!/usr/bin/env python3
"""Сводка нагрузочной пробы по фазам теста отказа зоны.

Читает CSV от `sentry-load-probe.py` (`epoch,status,latency_ms`) и печатает
JSON с принятым темпом, p99 и долей 429 отдельно для окон «до», «во время» и
«после» отказа. Границы окон передаются абсолютными epoch-секундами:

  ./scripts/load-summary.py load.csv --before-end 1000 \\
      --during-start 1000 --during-end 1600
"""

import argparse
import json
import statistics


def phase(samples, window):
    accepted = [s for s in samples if 200 <= s[1] < 300]
    rejected = [s for s in samples if s[1] == 429]
    errors = [s for s in samples if s[1] == 0 or s[1] >= 500]
    latencies = sorted(s[2] for s in accepted)
    p99 = 0
    if latencies:
        idx = min(len(latencies) - 1, round(0.99 * (len(latencies) - 1)))
        p99 = latencies[idx]
    return {
        "samples": len(samples),
        "window_s": round(window, 1),
        "accepted": len(accepted),
        "accepted_rps": round(len(accepted) / window, 2) if window > 0 else 0,
        "rejected_429": len(rejected),
        "share_429": round(len(rejected) / len(samples), 4) if samples else 0,
        "errors": len(errors),
        "share_errors": round(len(errors) / len(samples), 4) if samples else 0,
        "p99_ms": p99,
        "p50_ms": int(statistics.median(latencies)) if latencies else 0,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("csv")
    ap.add_argument("--before-end", type=float, required=True)
    ap.add_argument("--during-start", type=float, required=True)
    ap.add_argument("--during-end", type=float, required=True)
    ap.add_argument("--after-end", type=float, default=0.0)
    args = ap.parse_args()

    samples = []
    with open(args.csv, encoding="utf-8") as handle:
        for line in handle:
            parts = line.strip().split(",")
            if len(parts) != 3:
                continue
            try:
                samples.append((float(parts[0]), int(parts[1]), int(parts[2])))
            except ValueError:
                continue

    first = samples[0][0] if samples else args.before_end
    last = samples[-1][0] if samples else args.during_end
    after_end = args.after_end or last
    # Окна не пересекаются: событие на границе относится к следующей фазе.
    before = [s for s in samples if s[0] < args.before_end]
    during = [s for s in samples if args.during_start <= s[0] < args.during_end]
    after = [s for s in samples if s[0] >= args.during_end]
    print(
        json.dumps(
            {
                "started_at": first,
                "finished_at": last,
                "before": phase(before, max(0.0, args.before_end - first)),
                "during": phase(during, max(0.0, args.during_end - args.during_start)),
                "after": phase(after, max(0.0, after_end - args.during_end)),
            },
            ensure_ascii=False,
        )
    )


if __name__ == "__main__":
    main()
