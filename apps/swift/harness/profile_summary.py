#!/usr/bin/env python3
"""Summarizes an `xctrace export` time-profile table.

  profile_summary.py profile.xml [top=25]

xctrace dedupes repeated elements with id/ref, so frames and backtraces are
resolved through those ids.
"""
import collections
import sys
import xml.etree.ElementTree as ET

path = sys.argv[1]
top = int(sys.argv[2]) if len(sys.argv) > 2 else 25
root = ET.parse(path).getroot()
by_id = {}
for element in root.iter():
    if "id" in element.attrib:
        by_id[element.attrib["id"]] = element


def resolve(element):
    return by_id.get(element.attrib.get("ref"), element)


self_time = collections.Counter()
inclusive = collections.Counter()
threads = collections.Counter()
modules = collections.Counter()
total = 0
for row in root.iter("row"):
    weight_el = row.find("weight")
    backtrace = row.find("backtrace")
    thread = row.find("thread")
    if weight_el is None or backtrace is None:
        continue
    weight = int(resolve(weight_el).text) / 1e6
    backtrace = resolve(backtrace)
    frames = [resolve(f) for f in backtrace.findall("frame")]
    names = [f.attrib.get("name", "?") for f in frames]
    if not names:
        continue
    total += weight
    thread_name = resolve(thread).attrib.get("fmt", "?").split(" 0x")[0] if thread is not None else "?"
    threads[thread_name] += weight
    self_time[names[0]] += weight
    binary = frames[0].find("binary")
    modules[resolve(binary).attrib.get("name", "?") if binary is not None else "?"] += weight
    for name in set(names):
        inclusive[name] += weight

print(f"total sampled CPU: {total:.0f} ms")
print("\nby thread:")
for name, ms in threads.most_common(8):
    print(f"  {ms:8.0f} ms  {name}")
print("\nself time by binary:")
for name, ms in modules.most_common(10):
    print(f"  {ms:8.0f} ms  {name}")
print(f"\nself time (top {top}):")
for name, ms in self_time.most_common(top):
    print(f"  {ms:8.0f} ms  {name[:140]}")
print(f"\ninclusive time (top {top}):")
for name, ms in inclusive.most_common(top):
    print(f"  {ms:8.0f} ms  {100 * ms / total:5.1f}%  {name[:130]}")
