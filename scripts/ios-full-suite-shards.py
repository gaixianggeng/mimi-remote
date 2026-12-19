#!/usr/bin/env python3
"""Split MimiRemoteTests into balanced shards and merge shard xcresult JSON."""
import argparse
import importlib.util
import json
import sys
from pathlib import Path


def inventory_module():
    path = Path(__file__).with_name("ios-test-inventory.py")
    spec = importlib.util.spec_from_file_location("ios_test_inventory", path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["ios_test_inventory"] = mod
    spec.loader.exec_module(mod)
    return mod


def plan(root: Path, shards: int, out_dir: Path) -> None:
    inv = inventory_module().Inventory(root)
    classes = inv.runnable_classes()
    # UIPasteboard.general 是宿主机共享的。两台模拟器同时读写会卡在 pasteboard.items。
    pinned = set()
    for name, files in inv.test_method_files.items():
        paths = set(files.values()) | set(inv.types[name].files)
        for rel in paths:
            text = (root / rel).read_text(encoding="utf-8")
            if "UIPasteboard" in text:
                pinned.add(name)
                break
    # 视觉快照要求 SIMULATOR_DEVICE_NAME 是 iPad Pro 13-inch (M5)。
    # 额外分片机用别的名字，避免 Studio 试验看到两台同名设备，所以快照只能放在第 0 片。
    for name, files in inv.test_method_files.items():
        paths = set(files.values()) | set(inv.types[name].files)
        for rel in paths:
            text = (root / rel).read_text(encoding="utf-8")
            if "requireFixedSimulator" in text or "SimplifiedChineseSnapshotTestCase" in text or "SnapshotTestEnvironment" in text:
                pinned.add(name)
                break
    items = []
    pinned_items = []
    for name, methods in classes.items():
        # 大类按方法切开，避免 ConversationDataFlowTests 独占一片。
        if name in pinned:
            pinned_items.append((len(methods), name))
            continue
        if len(methods) > 80:
            for method in methods:
                items.append((1, f"{name}/{method}"))
        else:
            items.append((max(len(methods), 1), name))
    buckets = [[] for _ in range(shards)]
    loads = [0] * shards
    for weight, selector in pinned_items:
        buckets[0].append(selector)
        loads[0] += weight
    for weight, selector in sorted(items, key=lambda item: (-item[0], item[1])):
        index = min(range(shards), key=lambda i: (loads[i], i))
        buckets[index].append(selector)
        loads[index] += weight
    out_dir.mkdir(parents=True, exist_ok=True)
    for index, bucket in enumerate(buckets):
        (out_dir / f"shard{index}.txt").write_text("\n".join(bucket) + "\n", encoding="utf-8")
    print(" ".join(str(load) for load in loads))


def iter_cases(node, cls, out):
    kind = node.get("nodeType")
    name = node.get("name", "")
    if kind == "Test Suite":
        cls = name
    if kind == "Test Case":
        out.append((cls, name, node))
        return
    for child in node.get("children") or []:
        iter_cases(child, cls, out)


def merge(paths, output: Path) -> None:
    docs = [json.loads(Path(path).read_text(encoding="utf-8")) for path in paths]
    if not docs:
        raise SystemExit("没有可合并的分片结果")
    base = docs[0]
    suites = {}
    order = []
    seen = set()
    for doc in docs:
        cases = []
        for node in doc.get("testNodes") or []:
            iter_cases(node, "", cases)
        for cls, name, node in cases:
            key = (cls, name)
            if key in seen:
                raise SystemExit(f"分片结果重复：{cls}/{name}")
            seen.add(key)
            if cls not in suites:
                suites[cls] = {
                    "name": cls,
                    "nodeType": "Test Suite",
                    "children": [],
                }
                order.append(cls)
            suites[cls]["children"].append(node)
    bundle = {
        "name": "MimiRemoteTests",
        "nodeType": "Unit test bundle",
        "children": [suites[name] for name in order],
    }
    merged = {
        "devices": base.get("devices", []),
        "testPlanConfigurations": base.get("testPlanConfigurations", []),
        "testNodes": [{
            "name": "MimiRemote",
            "nodeType": "Test Plan",
            "children": [bundle],
        }],
    }
    output.write_text(json.dumps(merged), encoding="utf-8")
    print(f"merged {len(seen)} cases")


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    plan_parser = sub.add_parser("plan")
    plan_parser.add_argument("--root", default=".")
    plan_parser.add_argument("--shards", type=int, required=True)
    plan_parser.add_argument("--out-dir", required=True)
    merge_parser = sub.add_parser("merge")
    merge_parser.add_argument("--output", required=True)
    merge_parser.add_argument("inputs", nargs="+")
    args = parser.parse_args()
    if args.command == "plan":
        if args.shards < 2:
            raise SystemExit("分片数至少为 2")
        plan(Path(args.root), args.shards, Path(args.out_dir))
    else:
        merge(args.inputs, Path(args.output))


if __name__ == "__main__":
    main()
