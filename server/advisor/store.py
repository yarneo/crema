"""SQLite store for shots and the advice generated for them."""

import json
import sqlite3
import threading
from datetime import datetime, timezone
from pathlib import Path

DB_PATH = Path(__file__).resolve().parent.parent / "data" / "advisor.db"

_lock = threading.Lock()


def _connect() -> sqlite3.Connection:
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    with _lock, _connect() as conn:
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS shots (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at TEXT NOT NULL,
                payload TEXT NOT NULL,
                advice TEXT,
                status TEXT NOT NULL DEFAULT 'pending',
                error TEXT
            )
            """
        )


def insert_shot(payload: dict) -> int:
    with _lock, _connect() as conn:
        cur = conn.execute(
            "INSERT INTO shots (created_at, payload) VALUES (?, ?)",
            (datetime.now(timezone.utc).isoformat(), json.dumps(payload)),
        )
        return cur.lastrowid


def archive_shot(payload: dict, key: str) -> int:
    """A tablet can retry a save after losing the response."""
    with _lock, _connect() as conn:
        conn.execute("BEGIN IMMEDIATE")
        existing = conn.execute(
            "SELECT id FROM shots WHERE json_extract(payload, '$.answers.crema_archive_key') = ?",
            (key,),
        ).fetchone()
        if existing:
            return existing["id"]
        return conn.execute(
            "INSERT INTO shots (created_at, payload, status) VALUES (?, ?, 'saved')",
            (datetime.now(timezone.utc).isoformat(), json.dumps(payload)),
        ).lastrowid


def set_advice(shot_id: int, advice: dict) -> None:
    with _lock, _connect() as conn:
        conn.execute(
            "UPDATE shots SET advice = ?, status = 'done', error = NULL WHERE id = ?",
            (json.dumps(advice), shot_id),
        )


def set_error(shot_id: int, error: str) -> None:
    with _lock, _connect() as conn:
        conn.execute(
            "UPDATE shots SET status = 'error', error = ? WHERE id = ?",
            (error[:2000], shot_id),
        )


def set_answers(shot_id: int, answers: dict) -> dict | None:
    """Merge a rating into a shot already in history.

    Shots could only ever be rated in the moments right after pulling them, so
    any shot you walked away from stayed unscored forever - and an unscored
    shot teaches the advisor nothing. Merging (not replacing) keeps whatever
    was answered at the time.
    """
    with _lock, _connect() as conn:
        row = conn.execute("SELECT * FROM shots WHERE id = ?", (shot_id,)).fetchone()
        if row is None:
            return None
        payload = json.loads(row["payload"])
        merged = dict(payload.get("answers") or {})
        merged.update({k: v for k, v in answers.items() if v not in ("", None)})
        payload["answers"] = merged
        conn.execute(
            "UPDATE shots SET payload = ? WHERE id = ?",
            (json.dumps(payload), shot_id),
        )
    return get_shot(shot_id)


def get_shot(shot_id: int) -> dict | None:
    with _lock, _connect() as conn:
        row = conn.execute("SELECT * FROM shots WHERE id = ?", (shot_id,)).fetchone()
    return _row_to_dict(row) if row else None


def recent_shots(limit: int = 20, bean: str | None = None) -> list[dict]:
    """Most recent shots, newest first, optionally filtered by bean name."""
    with _lock, _connect() as conn:
        rows = conn.execute(
            "SELECT * FROM shots ORDER BY id DESC LIMIT ?", (max(limit * 5, limit),)
        ).fetchall()
    shots = [_row_to_dict(r) for r in rows]
    if bean:
        shots = [s for s in shots if s["payload"].get("bean", {}).get("name") == bean]
    return shots[:limit]


def previous_for_bag(shot_id: int, bean: dict, limit: int = 8) -> list[dict]:
    if not bean.get("name"):
        return []
    with _lock, _connect() as conn:
        rows = conn.execute(
            """SELECT * FROM shots WHERE id < ?
               AND coalesce(cast(json_extract(payload, '$.answers.skip_dial_in') AS integer), 0) = 0
               AND json_extract(payload, '$.bean.name') = ?
               AND coalesce(json_extract(payload, '$.bean.roaster'), '') = ?
               AND coalesce(json_extract(payload, '$.bean.roast_date'), '') = ?
               AND coalesce(cast(json_extract(payload, '$.bean.bag_id') AS text), '') = ?
               ORDER BY id DESC LIMIT ?""",
            (shot_id, bean["name"], bean.get("roaster") or "", bean.get("roast_date") or "",
             str(bean.get("bag_id") or ""), limit),
        ).fetchall()
        skipped = {str(row[0]) for row in conn.execute(
            """SELECT json_extract(payload, '$.answers.crema_local_id') FROM shots
               WHERE cast(json_extract(payload, '$.answers.skip_dial_in') AS integer) = 1
               AND json_extract(payload, '$.bean.name') = ?""", (bean["name"],)
        )}
    history = [_row_to_dict(row) for row in rows]
    for shot in history:
        answers = shot["payload"].get("answers", {})
        if str(answers.get("comparison_previous_id", "")) in skipped:
            shot["payload"]["answers"] = {k: v for k, v in answers.items() if not k.startswith("comparison_")}
    return history


def _row_to_dict(row: sqlite3.Row) -> dict:
    return {
        "id": row["id"],
        "created_at": row["created_at"],
        "payload": json.loads(row["payload"]),
        "advice": json.loads(row["advice"]) if row["advice"] else None,
        "status": row["status"],
        "error": row["error"],
    }
