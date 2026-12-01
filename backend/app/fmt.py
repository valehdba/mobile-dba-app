from __future__ import annotations


def fmt_duration(seconds: float) -> str:
    t = int(seconds)
    if t >= 3600:
        return f"{t // 3600}h {t % 3600 // 60}m"
    if t >= 60:
        return f"{t // 60}m {t % 60}s"
    return f"{t}s"
