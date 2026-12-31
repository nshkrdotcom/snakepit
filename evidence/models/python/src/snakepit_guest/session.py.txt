"""Post-handshake session contract. Admission and policy stay at the host."""
from dataclasses import dataclass
from typing import Literal, Protocol

Initiator = Literal["host", "guest"]


@dataclass(frozen=True)
class Lane:
    id: str
    max_in_flight: int
    max_pending_bytes: int
    affinity: str
    on_cancel: str


@dataclass(frozen=True)
class Selection:
    epoch: bytes
    release_id: str
    lanes: tuple[Lane, ...]
    codec: str
    representations: tuple[str, ...]
    attachments: tuple[str, ...]
    initiators: tuple[Initiator, ...]
    max_frame_bytes: int
    max_pending_bytes: int
    max_items: int
    control_bytes: int


@dataclass(frozen=True)
class Chunk:
    id: str
    representation: str
    total_bytes: int
    offset: int
    final_chunk: bool
    raw: bytes


@dataclass(frozen=True)
class Frame:
    epoch: bytes
    initiator: Initiator
    stream_id: int
    sequence: int
    kind: Literal["open", "credit", "data", "gap", "attachment", "cancel",
                  "cancel_ack", "terminal", "quiescent", "release", "lease", "revoke", "close"]
    lane: str = ""
    attempt_id: str = ""
    items: int = 0
    byte_credit: int = 0
    body: bytes | Chunk = b""


class SessionPort(Protocol):
    """Bounded nonblocking handoff. Cancel acknowledgement never releases capacity."""

    def ready(self, selection: Selection) -> None: ...
    def enqueue(self, frame: Frame) -> None: ...
    def poll_output(self) -> Frame | None: ...
