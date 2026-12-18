#!/usr/bin/env python3
"""
저장소 YAML vs 실가동 오브젝트 드리프트 점검.

"저장소를 믿고 apply 하면 사고 나는" 파일을 찾는 것이 목적이다.
2026-11-16 에 두 건이 실제로 확인되어 전수 점검을 하게 됐다:
  - k8s/cronjobs/retrain-xgboost.yaml : 없어진 레지스트리 10.100.230.6:5000 를 가리킴
  - k8s/pue-load/deployment.yaml      : replicas: 0 (apply 하면 PUE 부하가 꺼진다)
"""
import json
import subprocess
import sys
from pathlib import Path

import yaml

REPO = Path("/home/mlcommons/failure_prediction")

# 드리프트가 사고로 이어지는 필드만 본다. 전체 diff 는 노이즈가 너무 많다.
#   (경로, 라벨)  — 경로는 오브젝트 루트 기준
WATCH = [
    (("spec", "replicas"), "replicas"),
    (("spec", "suspend"), "suspend"),
    (("spec", "schedule"), "schedule"),
    (("spec", "template", "spec", "nodeSelector"), "nodeSelector"),
    (("spec", "jobTemplate", "spec", "template", "spec", "nodeSelector"), "nodeSelector"),
]


def benign(repo_val, live_val):
    """apply 해도 동작이 바뀌지 않는 차이는 무시한다.

    저장소에 필드가 없으면 API 가 기본값을 채워 넣는다 (suspend: false 등).
    client-side apply 는 last-applied 에 없던 필드를 건드리지 않으므로
    이런 차이는 사고로 이어지지 않는다. 진짜 드리프트만 남긴다.
    """
    if repo_val == live_val:
        return True
    if repo_val is None and live_val in (False, 0, {}, [], ""):
        return True
    return False


def dig(obj, path):
    cur = obj
    for k in path:
        if not isinstance(cur, dict) or k not in cur:
            return None
        cur = cur[k]
    return cur


def images(obj):
    """어느 깊이에 있든 컨테이너 이미지를 모두 긁어온다 (Deployment/CronJob/DaemonSet 혼재)."""
    found = []

    def walk(o):
        if isinstance(o, dict):
            for k, v in o.items():
                if k in ("containers", "initContainers") and isinstance(v, list):
                    for c in v:
                        if isinstance(c, dict) and "image" in c:
                            found.append((c.get("name", "?"), c["image"]))
                else:
                    walk(v)
        elif isinstance(o, list):
            for i in o:
                walk(i)

    walk(o=obj)
    return found


def kubectl_get(kind, name, ns):
    cmd = ["kubectl", "get", kind, name, "-o", "json"]
    if ns:
        cmd = ["kubectl", "-n", ns, "get", kind, name, "-o", "json"]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        return None
    return json.loads(p.stdout)


def main():
    rows = []
    for f in sorted(REPO.glob("k8s/**/*.y*ml")):
        rel = f.relative_to(REPO)
        try:
            docs = list(yaml.safe_load_all(f.read_text()))
        except Exception as e:
            rows.append((str(rel), "-", "-", "PARSE_FAIL", str(e)[:60], ""))
            continue

        for doc in docs:
            if not isinstance(doc, dict) or "kind" not in doc:
                continue
            kind = doc["kind"]
            meta = doc.get("metadata") or {}
            name = meta.get("name")
            if not name:
                continue
            ns = meta.get("namespace")

            live = kubectl_get(kind.lower(), name, ns)
            if live is None:
                rows.append((str(rel), kind, name, "NOT_LIVE", "-", "-"))
                continue

            # 이미지 대조
            ri = dict(images(doc))
            li = dict(images(live))
            for cname, rimg in ri.items():
                limg = li.get(cname)
                if limg is None:
                    rows.append((str(rel), kind, f"{name}/{cname}", "image", rimg, "(컨테이너 없음)"))
                elif limg != rimg:
                    rows.append((str(rel), kind, f"{name}/{cname}", "image", rimg, limg))

            # 감시 필드 대조
            for path, label in WATCH:
                rv = dig(doc, path)
                lv = dig(live, path)
                if benign(rv, lv):
                    continue
                if rv != lv:
                    rows.append((str(rel), kind, name, label, repr(rv), repr(lv)))

    if not rows:
        print("드리프트 없음")
        return

    print(f"{'파일':<44} {'종류':<12} {'이름':<34} {'필드':<13} {'저장소':<44} 실가동")
    print("-" * 185)
    for r in rows:
        print(f"{r[0]:<44} {r[1]:<12} {r[2]:<34} {r[3]:<13} {str(r[4]):<44} {r[5]}")
    print()
    print(f"총 {len(rows)} 건")


if __name__ == "__main__":
    sys.exit(main())
