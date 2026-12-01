#!/usr/bin/env python3
"""Parses the XML configs embedded as strings in values files and fails on values a strict parser would reject.

yamllint can't see inside a block scalar. A past change wrapped a ClickHouse merge_tree number over three lines in a `|`
block, which kept the line breaks: the ConfigMap held "\\n      2\\n    " and the pod crash-looped with Code: 27.
This check fails on any XML leaf element or attribute value with leading or trailing whitespace.

A string counts as XML when its key ends in `.xml` (a mounted config file) or it starts with an XML declaration or an
element that is closed later in the string, so `<your-token-here>`-style placeholders are left alone. Malformed XML
is only an error under a `.xml` key; anywhere else it is probably an HTML fragment and is skipped.

Every file is also scanned as text, so a chart template that is not valid YAML is still checked. A template that
fails to parse as YAML is not an error by itself.

Usage: ./scripts/check-embedded-config.py [file ...]
       With no arguments, checks values.yaml and templates/clickhouse/configmap.yaml.
"""
import re
import sys
import xml.etree.ElementTree as ET

import yaml

XML_START = re.compile(r"\s*<(\?xml\b|([A-Za-z_][\w.:-]*)[\s>/])")


def looks_like_xml(key, text):
    if str(key).endswith(".xml"):
        return True
    m = XML_START.match(text)
    return bool(m) and (m.group(1) == "?xml" or f"</{m.group(2)}>" in text or "/>" in text)


def walk(node, path, key=""):
    if isinstance(node, dict):
        for k, value in node.items():
            yield from walk(value, f"{path}.{k}" if path else str(k), k)
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from walk(value, f"{path}[{i}]", key)
    elif isinstance(node, str) and looks_like_xml(key, node):
        yield path, node, str(key).endswith(".xml")


def padded(value):
    return value.strip() != "" and value != value.strip()


LEAF = re.compile(r"<([A-Za-z_][\w.:-]*)>([^<]*)</\1>")


def scan_raw(text):
    problems = []
    for match in LEAF.finditer(text):
        value = match.group(2)
        if padded(value):
            problems.append(f"<{match.group(1)}> value {value!r} has surrounding whitespace; put it on one line")
    return problems


def check_xml(text, is_config_file):
    try:
        root = ET.fromstring(text)
    except ET.ParseError as e:
        return [f"not well-formed XML: {e}"] if is_config_file else []
    problems = []
    for el in root.iter():
        if len(el) == 0 and el.text and padded(el.text):
            problems.append(f"<{el.tag}> value {el.text!r} has surrounding whitespace; put it on one line")
        for name, value in el.attrib.items():
            if padded(value):
                problems.append(f"<{el.tag} {name}=...> value {value!r} has surrounding whitespace")
    return problems


def main(files):
    failed = False
    for file in files:
        try:
            with open(file) as f:
                raw = f.read()
        except OSError as e:
            print(f"::error file={file}::cannot load: {' '.join(str(e).split())}")
            failed = True
            continue
        for problem in scan_raw(raw):
            print(f"::error file={file}::{problem}")
            failed = True
        try:
            data = yaml.safe_load(raw)
        except yaml.YAMLError:
            # Chart templates are not YAML. The text scan above is the check for those files.
            if "/templates/" in file or file.startswith("templates/"):
                continue
            print(f"::error file={file}::cannot load: not valid YAML")
            failed = True
            continue
        for path, text, is_config_file in walk(data, ""):
            for problem in check_xml(text, is_config_file):
                print(f"::error file={file}::{path}: {problem}")
                failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:] or ["values.yaml", "templates/clickhouse/configmap.yaml"]))
