"""Standalone entry point for the shared, tested 1.130 reconstruction."""
import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from native130_reconstruct import reconstruct

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--capture", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--mode", choices=("online-local", "offline-local"), default="online-local")
    args = parser.parse_args()
    print(json.dumps(reconstruct(args.source, args.capture, args.output, args.mode), indent=2))
