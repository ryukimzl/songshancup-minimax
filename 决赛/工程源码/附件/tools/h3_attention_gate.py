"""Require real-input verification and an active optimized path on each TP device."""
import json
from pathlib import Path
import re
import sys


def verify(output, code_sha):
    records = {"real_checks": [], "active_devices": []}
    errors = []
    labels = {"H3_MHA_REAL_CHECK": "real_checks", "H3_MHA_CANDIDATE_ACTIVE": "active_devices"}
    marker = re.compile(r"\b(H3_MHA_REAL_CHECK|H3_MHA_CANDIDATE_ACTIVE|H3_MHA_CANDIDATE_ERROR) ")
    with (output / "generation.log").open(errors="replace") as log:
        for line in log:
            found = marker.search(line)
            if not found:
                continue
            label = found[1]
            payload = line[found.end():]
            if label in labels:
                try:
                    records[labels[label]].append(json.loads(payload))
                except json.JSONDecodeError:
                    errors.append(line.strip())
            elif label == "H3_MHA_CANDIDATE_ERROR":
                errors.append(payload.strip())
    valid_device_set = set(range(8))
    passed = (
        not errors
        and all(len(rows) == 8 and {row["device"] for row in rows} == valid_device_set
            and all(row["code_sha256"] == code_sha for row in rows)
            for rows in records.values())
        and all(row["status"] == "PASS" and row["outside_tolerance"] == 0
                and 0 <= row["relative_rmse"] <= 0.01 for row in records["real_checks"])
    )
    report = dict(status="PASS" if passed else "FAIL", **records, errors=errors,
                  timing_scope="Includes initial real-QKV validation on each device")
    (output / "h3-attention-runtime.json").write_text(json.dumps(report, indent=2) + "\n")
    print("H3_MHA_RUNTIME_GATE", json.dumps(report), flush=True)
    return passed


if __name__ == "__main__":
    directory, digest = sys.argv[1:]
    raise SystemExit(0 if verify(Path(directory), digest) else 6)
