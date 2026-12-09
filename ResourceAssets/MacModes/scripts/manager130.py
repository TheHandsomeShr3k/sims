"""Bounded 1.130 mode management using signed, file-level transactions."""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import sys
import unicodedata
import uuid

from file_transaction import FileChange, FileTransaction, FileTransactionError
from native130_candidate import display_name, prepare as prepare_candidate

VERSION = "1.130.60.1230"
SUBDIRECTORY = VERSION + "-arm64"
MODES = ("offline-local", "online-original", "online-local")


class Manager130:
    def __init__(self, app, state_dir, packs_dir, base):
        self.base = base
        self.app = Path(os.path.abspath(app))
        self.root = Path(os.path.abspath(state_dir))
        self.directory = self.root / SUBDIRECTORY
        self.packs = Path(os.path.abspath(packs_dir if packs_dir is not None else self.app.parent / "The Sims 4 Packs"))
        self.assets_root = base.ROOT / "versions" / VERSION
        self.profile = base.read_json(base.ROOT / "profiles" / (SUBDIRECTORY + ".json"))
        if not self.profile or self.profile.get("game_version") != VERSION:
            raise base.Refused("Versionsprofil 1.130 fehlt")
        self.transaction_dir = self.directory / "transaction"
        self.prepared_dir = self.directory / "prepared"
        self.index_path = self.directory / "prepared.json"
        self.operation_path = self.directory / "operation.json"
        identifier = hashlib.sha256(unicodedata.normalize("NFC", str(self.app)).casefold().encode()).hexdigest()
        self.installation_lock = self.app.parent / (".Sims4MacModes-" + identifier + ".lock")
        if self.directory == self.app or self.directory.is_relative_to(self.app) or self.app.is_relative_to(self.directory):
            raise base.Refused("Statusordner und Spiel müssen getrennt sein")
        base.no_link_parents(self.app)
        base.no_link_parents(self.directory)

    def transaction(self):
        return FileTransaction(self.app, self.transaction_dir, self.profile["allowed_changes"], guard=self.base.require_idle)

    def mode_allowed_changes(self, mode):
        return self.profile.get("mode_allowed_changes", {}).get(mode, self.profile["allowed_changes"])

    def preflight(self, local=True):
        errors = []
        try:
            self.base.no_link_parents(self.app)
            self.base.no_link_parents(self.directory)
            if not self.app.is_dir():
                raise self.base.Refused("Spiel-App fehlt")
            parent = self.base.existing_parent(self.directory)
            if parent.stat().st_dev != self.app.stat().st_dev or self.base.filesystem_name(self.app) != "apfs":
                raise self.base.Refused("Spiel und Status müssen auf demselben APFS-Volume liegen")
            if not os.access(self.app, os.R_OK | os.X_OK) or not os.access(self.app.parent, os.W_OK | os.X_OK):
                raise self.base.Refused("Spiel oder Installationsordner ist nicht zugänglich")
            if not os.access(parent, os.W_OK | os.X_OK):
                raise self.base.Refused("Statusordner ist nicht beschreibbar")
            if self.directory.exists() and (self.directory.stat().st_uid != os.getuid() or self.directory.stat().st_mode & 0o077):
                raise self.base.Refused("1.130-Statusordner muss privat sein")
            if self.transaction_dir.is_symlink() or self.prepared_dir.is_symlink():
                raise self.base.Refused("Statuspfad ist eine Verknüpfung")
            if local:
                if self.packs != self.app.parent / "The Sims 4 Packs":
                    raise self.base.Refused("Lokale Packs müssen neben der Spiel-App liegen")
                self.base.no_link_parents(self.packs)
                if self.packs.exists() and not self.packs.is_dir():
                    raise self.base.Refused("Pack-Pfad ist kein Ordner")
        except Exception as error:
            errors.append(str(error))
        return {"ok": not errors, "errors": errors}

    def require_preflight(self, local=True):
        result = self.preflight(local)
        if not result["ok"]:
            raise self.base.Refused("; ".join(result["errors"]))

    def require_platform(self):
        if sys.platform != "darwin" or platform.machine() != "arm64":
            raise self.base.Refused("1.130 benötigt einen nativen Apple-Silicon-Mac")

    def check_assets(self):
        for relative, expected in self.profile["assets"].items():
            path = self.assets_root / relative
            if self.base.file_digest(path) != expected:
                raise self.base.Refused("1.130-Werkzeugdatei fehlt oder wurde verändert: " + relative)

    def original_identity(self, signature=False):
        checks = {self.profile["main_rel"]: self.profile["main_sha256"],
                  **self.profile["critical"], **self.profile.get("original_resources", {})}
        for relative, expected in checks.items():
            if self.base.file_digest(self.app / relative) != expected:
                raise self.base.Refused("Unbekannte oder veränderte 1.130-Originaldatei: " + relative)
        for relative in ("Contents/Frameworks/SimsMacLocal.dylib", "Contents/Resources/SimsPackManifest.json", "Contents/Resources/SimsMacMode.json"):
            if (self.app / relative).exists() or (self.app / relative).is_symlink():
                raise self.base.Refused("Lokale Datei ohne 1.130-Transaktion vorhanden: " + relative)
        if signature:
            self.base.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", self.app])

    def index(self):
        value = self.base.read_json(self.index_path, {"schema": 1, "modes": {}})
        if value.get("schema") != 1 or not isinstance(value.get("modes"), dict):
            raise self.base.Refused("Ungültiger 1.130-Vorbereitungsindex")
        return value

    def preparation(self, mode):
        record = self.index()["modes"].get(mode)
        if not record:
            return None
        if (not isinstance(record, dict) or not isinstance(record.get("id"), str) or
                not re.fullmatch(re.escape(mode) + r"-[0-9a-f]{32}", record["id"])):
            raise self.base.Refused("Vorbereitungspfad ist ungültig")
        folder = self.prepared_dir / record["id"]
        self.base.no_link_parents(folder)
        if folder.is_symlink() or not folder.is_dir():
            raise self.base.Refused("Vorbereitungspfad ist ungültig")
        report_path = folder / "preparation.json"
        if self.base.file_digest(report_path) != record["sha256"]:
            raise self.base.Refused("Vorbereitungsbericht wurde verändert")
        report = self.base.read_json(report_path)
        if report.get("mode") != mode:
            raise self.base.Refused("Vorbereitung gehört zu anderem Modus")
        if report.get("native_patch_revision") != self.profile["native_patch_revision"]:
            # A new app release can replace the patch while preserving cached
            # preparations. Keep the old files, but allow a fresh preparation.
            return None
        changes = report.get("changes")
        if not isinstance(changes, list) or {row["relative"] for row in changes} != set(self.mode_allowed_changes(mode)):
            raise self.base.Refused("Vorbereitung enthält nicht die erwarteten Dateien")
        for row in changes:
            relative = row["relative"]
            source = folder / relative
            if source.is_symlink() or self.base.file_digest(source) != row["source_sha256"]:
                raise self.base.Refused("Vorbereitete Datei wurde verändert: " + relative)
        return folder, report

    def phase(self):
        if not self.transaction_dir.exists():
            return None
        return self.transaction().status()

    def operation(self):
        return self.base.read_json(self.operation_path, {})

    def current(self, phase):
        if phase == "applied":
            operation = self.operation()
            if operation.get("mode") not in ("offline-local", "online-local"):
                raise self.base.Refused("Aktiver 1.130-Modus ist nicht dokumentiert")
            marker = self.base.read_json(self.app / "Contents/Resources/SimsMacMode.json")
            if marker.get("mode") != operation["mode"] or marker.get("original_main_sha256") != self.profile["main_sha256"]:
                raise self.base.Refused("Installierter Modusmarker stimmt nicht überein")
            if operation["mode"] == "offline-local" and marker.get("display_name") != operation.get("display_name"):
                raise self.base.Refused("Aktiver lokaler Spielname stimmt nicht überein")
            for relative, expected in self.profile["critical"].items():
                if relative != "Contents/_CodeSignature/CodeResources" and self.base.file_digest(self.app / relative) != expected:
                    raise self.base.Refused("Unveränderte Spieldatei wurde geändert: " + relative)
            return operation["mode"]
        if phase in (None, "prepared", "restored"):
            self.original_identity()
            return "online-original"
        return "unknown"

    def status(self):
        blockers = []
        current = "unknown"
        phase = None
        supported = True
        local = self.preflight()
        original = self.preflight(False)
        try:
            self.require_platform()
            phase = self.phase()
            current = self.current(phase)
        except Exception as error:
            supported = False
            blockers.append(str(error))
        busy = self.base.processes()
        if busy:
            blockers.append("Spiel/EA-Prozesse laufen: " + ", ".join(item["name"] for item in busy))
        if phase in ("applying", "restoring"):
            blockers.append("Unterbrochener 1.130-Wechsel muss wiederhergestellt werden")
        try:
            self.check_assets()
        except Exception as error:
            local = {"ok": False, "errors": [*local["errors"], str(error)]}
        prepared = []
        prepared_names = {}
        for mode in ("offline-local", "online-local"):
            try:
                preparation = self.preparation(mode)
                if preparation:
                    prepared.append(mode)
                    if mode == "offline-local" and isinstance(preparation[1].get("display_name"), str):
                        prepared_names[mode] = preparation[1]["display_name"]
            except Exception as error:
                local = {"ok": False, "errors": [*local["errors"], str(error)]}
        if current == "online-original":
            prepared.append("online-original")
        can_restore = current in ("offline-local", "online-local") and phase == "applied"
        return {"ok": True, "current_mode": current, "supported": supported,
                "state_health": "managed" if phase else "original", "can_adopt_original": False,
                "version": VERSION, "code_version": self.profile["code_version"],
                "app_path": str(self.app), "backup_path": str(self.transaction_dir) if can_restore else "",
                "state_path": str(self.directory), "packs_path": str(self.packs),
                "blockers": blockers, "processes": busy, "can_restore": can_restore,
                "can_recover": phase in ("applying", "restoring"), "prepared_modes": prepared,
                "prepared_display_names": prepared_names,
                "active_display_name": self.operation().get("display_name") if current == "offline-local" else None,
                "original_identity_verified": current == "online-original" and supported,
                "platform": {"system": sys.platform, "machine": platform.machine(),
                             "macos_version": platform.mac_ver()[0], "python_version": platform.python_version(),
                             "frozen": bool(getattr(sys, "frozen", False))},
                "preflight": {"prepare": local, "apply": local, "restore": original, "adopt-original": original},
                "preflight_errors": local["errors"],
                "modes": {mode: {"available": supported and (original if mode == "online-original" else local)["ok"],
                                 "prepared": mode in prepared, "runtime_verified": False,
                                 "reason": "" if supported else "Installation oder Werkzeug prüfen"} for mode in MODES},
                "message": "1.130-Originalzustand erkannt" if current == "online-original" else "Manueller Spieltest steht aus",
                "timings": self.timings(), "transaction_phase": phase}

    @contextlib.contextmanager
    def locked(self, local=True):
        self.require_platform()
        self.require_preflight(local)
        self.base.no_link_parents(self.installation_lock)
        lock = os.open(self.installation_lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise self.base.Refused("Ein anderer Moduswechsel läuft") from error
            self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            if self.directory.stat().st_mode & 0o077:
                raise self.base.Refused("1.130-Statusordner muss privat sein")
            self.prepared_dir.mkdir(mode=0o700, exist_ok=True)
            yield
        finally:
            os.close(lock)

    def prepare(self, mode, local_display_name="Spieler"):
        self.base.require_idle()
        self.require_preflight(local=mode != "online-original")
        self.check_assets()
        if mode == "online-original":
            return dict(self.status(), message="Originalzustand geprüft")
        name = display_name(local_display_name) if mode == "offline-local" else None
        if self.phase() not in (None, "prepared", "restored"):
            raise self.base.Refused("Vor dem Vorbereiten das Original oder eine unterbrochene Transaktion wiederherstellen")
        self.original_identity(signature=True)
        existing = self.preparation(mode)
        if existing and (mode != "offline-local" or existing[1].get("display_name") == name):
            return dict(self.status(), message="Dieser Modus ist bereits vorbereitet")
        identifier = mode + "-" + uuid.uuid4().hex
        folder = self.prepared_dir / identifier
        try:
            self.base.progress("prepare", "Signierten 1.130-Kandidaten vorbereiten")
            report = prepare_candidate(self.app, self.assets_root / "native/mac-original-text.bin", folder,
                                       self.assets_root, mode, local_display_name=name or "Spieler")
            if {row["relative"] for row in report["changes"]} != set(self.mode_allowed_changes(mode)):
                raise self.base.Refused("Signierter Kandidat hat unerwartete Änderungen")
            self.base.require_idle()
            self.original_identity(signature=True)
            index = self.index()
            index["modes"][mode] = {"id": identifier, "sha256": self.base.file_digest(folder / "preparation.json")}
            self.base.atomic_json(self.index_path, index)
            return dict(self.status(), message="1.130-Kandidat vorbereitet; Spiel unverändert", preparation=report)
        except BaseException:
            # Keep failed files for inspection; only indexed preparations can apply.
            raise

    def apply(self, mode, local_display_name="Spieler"):
        self.base.require_idle()
        self.require_preflight(local=mode != "online-original")
        self.check_assets()
        if mode == "online-original":
            return self.restore()
        name = display_name(local_display_name) if mode == "offline-local" else None
        phase = self.phase()
        if phase in ("applying", "restoring"):
            raise self.base.Refused("Unterbrochene Transaktion zuerst wiederherstellen")
        if phase == "applied" and self.current(phase) == mode and (mode != "offline-local" or self.operation().get("display_name") == name):
            return dict(self.status(), message="Modus ist bereits aktiv")
        prepared = self.preparation(mode)
        if not prepared:
            raise self.base.Refused("Modus zuerst vorbereiten")
        folder, report = prepared
        if mode == "offline-local" and report.get("display_name") != name:
            raise self.base.Refused("Vorbereitung gehört zu anderem lokalen Spielnamen; erneut vorbereiten")
        if phase == "applied":
            self.transaction().restore()
            phase = "restored"
        if phase in ("prepared", "restored"):
            self.transaction().discard()
        self.original_identity(signature=True)
        changes = [FileChange(row["relative"], row["original_sha256"], folder / row["relative"],
                              row["source_sha256"]) for row in report["changes"]]
        operation = {"schema": 1, "mode": mode, "preparation_sha256":
                     self.base.file_digest(folder / "preparation.json")}
        if name is not None:
            operation["display_name"] = name
        self.base.atomic_json(self.operation_path, operation)
        transaction = self.transaction()
        try:
            transaction.prepare(changes)
            self.base.require_idle()
            transaction.apply()
            self.base.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", self.app])
            if self.current("applied") != mode:
                raise self.base.Refused("Installierter Modus weicht vom Plan ab")
        except BaseException:
            if self.transaction_dir.exists():
                transaction.restore()
                self.original_identity(signature=True)
            raise
        return dict(self.status(), message="1.130-Modus angewendet")

    def restore(self):
        self.base.require_idle()
        self.require_preflight(False)
        phase = self.phase()
        if phase is None:
            self.original_identity(signature=True)
        else:
            self.transaction().restore()
            self.original_identity(signature=True)
        return dict(self.status(), message="1.130-Original wiederhergestellt")

    def recover(self):
        self.base.require_idle()
        self.require_preflight(False)
        if self.transaction_dir.exists():
            self.transaction().recover()
        self.original_identity(signature=True)
        return dict(self.status(), message="1.130-Transaktion wiederhergestellt")

    def validate(self):
        self.check_assets()
        phase = self.phase()
        self.current(phase)
        self.base.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", self.app])
        return dict(self.status(), message="1.130-Dateien und Signatur geprüft")

    def timings(self):
        return self.base.read_json(self.directory / "timings.json", {"schema": 1, "records": []})["records"]

    def timing_add(self, mode, stage, seconds, notes):
        if mode not in MODES or stage not in ("menu", "save") or not math.isfinite(seconds) or not 0 < seconds <= 86400 or len(notes) > 1000:
            raise self.base.Refused("Ungültige manuelle Zeitmessung")
        records = self.timings()
        records.append({"at": self.base.stamp(), "mode": mode, "stage": stage, "seconds": seconds,
                        "notes": notes, "version": VERSION, "manual": True})
        self.base.atomic_json(self.directory / "timings.json", {"schema": 1, "records": records})
        return {"ok": True, "timings": records, "message": "Manuelle Messung gespeichert"}
