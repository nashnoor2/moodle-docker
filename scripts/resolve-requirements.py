#!/usr/bin/env python3
"""Preflight requirement resolver for updatable Moodle Docker builds.

Inspects the target Moodle release's composer.json and environment.xml from
GitHub, validates the Moodle upgrade hop, resolves a compatible PHP X.Y
Docker tag, checks MariaDB minimum version against the live DB, and writes
resolved shell variables to an output env file.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from typing import Optional


GITHUB_RAW_BASE = "https://raw.githubusercontent.com/moodle/moodle"
DOCKER_HUB_PHP_TAGS = (
    "https://hub.docker.com/v2/repositories/library/php/tags?page_size=100&name=-apache"
)
DOCKER_HUB_MARIADB_TAGS = (
    "https://hub.docker.com/v2/repositories/library/mariadb/tags?page_size=100"
)
DEFAULT_PHP_SERIES = ["8.2", "8.3", "8.4", "8.5", "8.6"]
DEFAULT_MARIADB_SERIES = ["11.4", "11.8", "12.3", "13.1"]


def fetch_text(url: str, timeout: int = 20) -> Optional[str]:
    """Fetch UTF-8 text from a URL, returning None on HTTP 404."""
    req = urllib.request.Request(
        url, headers={"User-Agent": "moodle-docker-updater/1.0"}
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8")
    except urllib.error.HTTPError as err:
        if err.code == 404:
            return None
        raise


def parse_ver(ver_str: str) -> tuple[int, ...]:
    """Parse numeric dot-separated version components into a comparable tuple."""
    nums = [int(p) for p in re.findall(r"\d+", ver_str)]
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums[:3])


def parse_major_minor(ver_str: str) -> Optional[tuple[int, int]]:
    """Extract (major, minor) from a version or tag string."""
    match = re.search(r"(\d+)\.(\d+)", ver_str)
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def satisfies_single_clause(cand: tuple[int, int], clause: str) -> bool:
    """Evaluate one Composer PHP constraint token against a (major, minor) series."""
    clause = clause.strip()
    if not clause or clause == "*":
        return True

    # Handle caret (^8.3 or ^8.3.0 -> >=8.3.0 <9.0.0)
    if clause.startswith("^"):
        base = parse_ver(clause[1:])
        upper = (base[0] + 1, 0, 0)
        return (cand[0], cand[1], 999) >= base and (cand[0], cand[1], 0) < upper

    # Handle tilde (~8.3 -> >=8.3.0 <9.0.0; ~8.3.1 -> >=8.3.1 <8.4.0)
    if clause.startswith("~"):
        raw = clause[1:]
        dot_count = raw.count(".")
        base = parse_ver(raw)
        upper = (base[0], base[1] + 1, 0) if dot_count >= 2 else (base[0] + 1, 0, 0)
        return (cand[0], cand[1], 999) >= base and (cand[0], cand[1], 0) < upper

    # Wildcard (8.4.*)
    if "*" in clause:
        prefix = clause.split("*", 1)[0].rstrip(".")
        parts = [int(x) for x in re.findall(r"\d+", prefix)]
        return list(cand[: len(parts)]) == parts

    match = re.match(r"^(>=|<=|!=|>|<|=)?\s*(\d+(?:\.\d+){0,2})$", clause)
    if not match:
        return True

    op = match.group(1) or "="
    target = parse_ver(match.group(2))
    cand_hi = (cand[0], cand[1], 999)
    cand_lo = (cand[0], cand[1], 0)

    if op == ">=":
        return cand_hi >= target
    if op == ">":
        return cand_hi > target
    if op == "<=":
        return cand_lo <= target
    if op == "<":
        return cand_lo < target
    if op == "!=":
        return cand != target[:2]
    return cand == target[:2]


def satisfies_php_constraint(cand: tuple[int, int], expr: str) -> bool:
    """Check whether a PHP (major, minor) series satisfies a Composer constraint."""
    or_branches = [b.strip() for b in re.split(r"\|\|", expr) if b.strip()]
    if not or_branches:
        return True

    for branch in or_branches:
        tokens = [t for t in re.split(r"[\s,]+", branch) if t]
        if all(satisfies_single_clause(cand, tok) for tok in tokens):
            return True
    return False


def fetch_available_php_series() -> list[str]:
    """Query Docker Hub for supported php:8.x-apache series."""
    try:
        raw = fetch_text(DOCKER_HUB_PHP_TAGS, timeout=10)
        if raw:
            data = json.loads(raw)
            found = sorted(
                {
                    m.group(1)
                    for item in data.get("results", [])
                    for m in [re.match(r"^(8\.\d+)-apache$", item.get("name", ""))]
                    if m
                },
                key=parse_ver,
            )
            if found:
                return found
    except Exception:
        pass
    return DEFAULT_PHP_SERIES


def fetch_available_mariadb_series() -> list[str]:
    """Query Docker Hub for supported MariaDB X.Y tags."""
    try:
        raw = fetch_text(DOCKER_HUB_MARIADB_TAGS, timeout=10)
        if raw:
            data = json.loads(raw)
            found = sorted(
                {
                    item["name"]
                    for item in data.get("results", [])
                    if re.match(r"^1\d\.\d+$", item.get("name", ""))
                },
                key=parse_ver,
            )
            if found:
                return found
    except Exception:
        pass
    return DEFAULT_MARIADB_SERIES


def select_environment_block(root: ET.Element, target_tag: str) -> ET.Element:
    """Select the <MOODLE> XML entry matching target_tag (or the latest entry)."""
    moodle_nodes = root.findall("MOODLE")
    if not moodle_nodes:
        raise ValueError("No <MOODLE> entries found in environment.xml")

    target_mm = parse_major_minor(target_tag)
    if target_mm:
        target_str = f"{target_mm[0]}.{target_mm[1]}"
        for node in moodle_nodes:
            if node.attrib.get("version") == target_str:
                return node

        # Fallback: highest entry <= target_mm, else last entry
        candidates = []
        for node in moodle_nodes:
            node_mm = parse_major_minor(node.attrib.get("version", ""))
            if node_mm and node_mm <= target_mm:
                candidates.append((node_mm, node))
        if candidates:
            candidates.sort(key=lambda pair: pair[0])
            return candidates[-1][1]

    return moodle_nodes[-1]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target-tag", required=True)
    parser.add_argument("--current-php", required=True)
    parser.add_argument("--current-mariadb-image", required=True)
    parser.add_argument("--running-mariadb-version", default="")
    parser.add_argument("--installed-moodle-release", default="")
    parser.add_argument("--output-env", required=True)
    args = parser.parse_args()

    tag = args.target_tag
    composer_raw = fetch_text(f"{GITHUB_RAW_BASE}/{tag}/composer.json")
    if not composer_raw:
        print(f"ERROR: Could not fetch composer.json for tag {tag}.", file=sys.stderr)
        return 1
    composer = json.loads(composer_raw)

    env_xml_raw = fetch_text(f"{GITHUB_RAW_BASE}/{tag}/public/admin/environment.xml")
    has_public_dir = True
    if not env_xml_raw:
        env_xml_raw = fetch_text(f"{GITHUB_RAW_BASE}/{tag}/admin/environment.xml")
        has_public_dir = False
    if not env_xml_raw:
        print(f"ERROR: Could not fetch environment.xml for tag {tag}.", file=sys.stderr)
        return 1

    env_root = ET.fromstring(env_xml_raw)
    moodle_node = select_environment_block(env_root, tag)
    moodle_block_ver = moodle_node.attrib.get("version", tag)
    requires_moodle = moodle_node.attrib.get("requires", "").strip()

    # Check intermediate upgrade hop requirement if Moodle is already installed
    if args.installed_moodle_release and requires_moodle:
        installed_v = parse_ver(args.installed_moodle_release)
        required_v = parse_ver(requires_moodle)
        if installed_v < required_v:
            print(
                f"ERROR: Direct upgrade from Moodle {args.installed_moodle_release} "
                f"to {tag} is blocked by Moodle environment.xml: version "
                f"{moodle_block_ver} requires upgrading to at least Moodle "
                f"{requires_moodle} first.",
                file=sys.stderr,
            )
            return 2

    # Combine PHP requirement from composer.json and environment.xml
    composer_php = composer.get("require", {}).get("php", ">=8.0.0")
    php_node = moodle_node.find("PHP")
    env_min_php = php_node.attrib.get("version", "8.0.0") if php_node is not None else "8.0.0"

    def php_ok(series: str) -> bool:
        mm = parse_major_minor(series)
        if not mm:
            return False
        if (mm[0], mm[1], 999) < parse_ver(env_min_php):
            return False
        return satisfies_php_constraint(mm, composer_php)

    available_php = fetch_available_php_series()
    if php_ok(args.current_php):
        resolved_php = args.current_php
    else:
        compatible = [s for s in available_php if php_ok(s)]
        if not compatible:
            print(
                f"ERROR: No available php:X.Y-apache image on Docker Hub matches "
                f"env_min_php={env_min_php} and composer={composer_php}. "
                f"Found tags: {available_php}",
                file=sys.stderr,
            )
            return 3
        cur_mm = parse_major_minor(args.current_php) or (0, 0)
        higher = [s for s in compatible if (parse_major_minor(s) or (0, 0)) >= cur_mm]
        resolved_php = higher[0] if higher else compatible[-1]

    # Resolve MariaDB requirement
    min_mariadb = "10.6.0"
    db_node = moodle_node.find("DATABASE")
    if db_node is not None:
        for vendor in db_node.findall("VENDOR"):
            if vendor.attrib.get("name") == "mariadb":
                min_mariadb = vendor.attrib.get("version", min_mariadb)
                break

    resolved_mariadb_image = args.current_mariadb_image
    need_db_pull = "false"
    if args.running_mariadb_version:
        if parse_ver(args.running_mariadb_version) < parse_ver(min_mariadb):
            need_db_pull = "true"
            # If user pinned a specific mariadb:X.Y tag older than min_mariadb, bump it
            pinned_match = re.match(r"^mariadb:(\d+\.\d+)$", resolved_mariadb_image)
            if pinned_match and parse_ver(pinned_match.group(1)) < parse_ver(min_mariadb):
                db_series = fetch_available_mariadb_series()
                compat_db = [
                    s for s in db_series if (parse_ver(s)[:2] + (999,)) >= parse_ver(min_mariadb)
                ]
                resolved_mariadb_image = f"mariadb:{compat_db[0]}" if compat_db else "mariadb:lts"

    # Collect required & optional extensions for reporting
    exts = set()
    for pkg in list(composer.get("require", {})) + list(composer.get("suggest", {})):
        if pkg.startswith("ext-"):
            ext_name = pkg[4:]
            if ext_name not in {"pgsql", "sqlsrv", "oci8"}:
                exts.add(ext_name)
    for ext_node in moodle_node.findall("./PHP_EXTENSIONS/PHP_EXTENSION"):
        name = ext_node.attrib.get("name", "").strip()
        if name:
            exts.add(name)

    lines = [
        f"TARGET_MOODLE_BLOCK={moodle_block_ver}",
        f"TARGET_REQUIRES_MOODLE={requires_moodle}",
        f"TARGET_HAS_PUBLIC_DIR={'true' if has_public_dir else 'false'}",
        f"TARGET_COMPOSER_PHP={json.dumps(composer_php)}",
        f"TARGET_ENV_MIN_PHP={env_min_php}",
        f"RESOLVED_PHP_VERSION={resolved_php}",
        f"TARGET_MIN_MARIADB={min_mariadb}",
        f"RESOLVED_MARIADB_IMAGE={resolved_mariadb_image}",
        f"NEED_DB_PULL={need_db_pull}",
        f"TARGET_EXTENSIONS={json.dumps(','.join(sorted(exts)))}",
    ]

    with open(args.output_env, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")

    return 0


if __name__ == "__main__":
    sys.exit(main())
