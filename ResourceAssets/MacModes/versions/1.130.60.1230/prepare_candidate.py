"""Standalone entry point for shared 1.130 candidate preparation; no installation."""
import argparse
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "scripts"))
from native130_candidate import prepare

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--capture", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", choices=("online-local", "offline-local"), default="online-local")
    parser.add_argument("--display-name", default="Spieler")
    args = parser.parse_args()
    print(json.dumps(prepare(args.app, args.capture, args.output, HERE, args.mode, args.display_name), indent=2))
