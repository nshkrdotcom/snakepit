"""Small independent model of serial execution and scheduler authority.

Two callers and two physical members. This models permission, evidence and
publication, not OS scheduling or protocol encoding. Event labels are mapped to
production Guest.State events in guest_history_test.exs. Finite exploration is
bounded evidence, not a proof of the real distributed implementation.
"""
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Job:
    live: bool = True
    state: str = "queued"
    member: int = -1
    sent: bool = False
    receipt: str = ""
    replies: int = 0
    published: bool = False
    confirmed: bool = False
    scope: int = -1


@dataclass(frozen=True)
class Member:
    custody: int
    lane: str = "idle"
    job: int = -1
    ack: bool = False
    renewal: bool = False
    native_renewed: bool = False
    excluded: bool = False
    cleanup: str = "unresolved"


@dataclass(frozen=True)
class State:
    jobs: tuple = (Job(), Job())
    members: tuple = (Member(101), Member(202))
    queue: tuple = (0, 1)
    debt: frozenset = frozenset()
    dispatched: tuple = ()


def put(values, i, value):
    return values[:i] + (value,) + values[i + 1:]


def release(s, m):
    worker = s.members[m]
    if worker.ack or worker.renewal:
        return s
    return replace(s, members=put(s.members, m, replace(worker, lane="idle", job=-1)))


def retire(s, m):
    worker = s.members[m]
    return replace(s, members=put(s.members, m, replace(worker, lane="retiring", excluded=True)),
                   debt=s.debt | {(worker.job, m)})


def reply(s, j):
    job = s.jobs[j]
    if job.replies:
        return s
    return replace(s, jobs=put(s.jobs, j, replace(job, replies=1)))


def step(s, event):
    name, j, m = event
    if name == "exclude":
        worker = s.members[m]
        s = replace(s, members=put(s.members, m, replace(worker, excluded=True)))
        for n in s.queue:
            if s.jobs[n].scope == m:
                s = reply(s, n)
                s = replace(s, jobs=put(s.jobs, n, replace(s.jobs[n], state="rejected")),
                            queue=tuple(k for k in s.queue if k != n))
        return s
    job = s.jobs[j]
    if name == "reserve":
        worker = s.members[m]
        if job.live and job.state == "queued" and worker.lane == "idle" and not worker.excluded and job.scope in (-1, m):
            return replace(s, queue=tuple(k for k in s.queue if k != j),
                           jobs=put(s.jobs, j, replace(job, state="reserved", member=m)),
                           members=put(s.members, m, replace(worker, lane="reserved", job=j)))
        return s
    if name in ("death", "deadline", "withdraw"):
        if job.state == "queued":
            out = replace(job, live=name != "death", state="rejected", replies=int(name != "death"))
            return replace(s, jobs=put(s.jobs, j, out), queue=tuple(k for k in s.queue if k != j))
        if job.member < 0 or job.state in ("rejected", "retired"):
            return s
        m = job.member
        worker = s.members[m]
        if worker.job != j:
            return s
        if name == "withdraw" and worker.lane != "reserved":
            return s
        out = replace(job, live=False if name == "death" else job.live, state="canceled")
        s = replace(s, jobs=put(s.jobs, j, out))
        if name != "death":
            s = reply(s, j)
        if job.sent or worker.lane == "publishing":
            return retire(s, m)
        if worker.renewal:
            return s
        return release(s, m)
    if job.member != m or m < 0:
        return s
    worker = s.members[m]
    if worker.job != j:
        return s
    if name == "claim" and worker.lane == "reserved" and job.live:
        return replace(s, members=put(s.members, m, replace(worker, lane="claimed")),
                       jobs=put(s.jobs, j, replace(job, state="claimed")))
    if name == "native_renew" and worker.lane in ("claimed", "executing", "publishing") and not worker.renewal:
        return replace(s, members=put(s.members, m, replace(worker, renewal=True, native_renewed=True,
                       lane="refreshing" if worker.lane == "claimed" else worker.lane)))
    if name == "guest_renew" and worker.renewal and worker.native_renewed and worker.lane != "retiring":
        lane = "claimed" if job.state == "claimed" else worker.lane
        s = replace(s, members=put(s.members, m, replace(worker, renewal=False, native_renewed=False, lane=lane)))
        return release(s, m) if job.state in ("canceled", "completed") else s
    if name == "send_accepted" and worker.lane == "claimed" and job.live and not worker.renewal and not job.sent:
        return replace(s, jobs=put(s.jobs, j, replace(job, sent=True, state="executing")),
                       members=put(s.members, m, replace(worker, lane="executing")), dispatched=s.dispatched + ((j, m),))
    if name == "send_unsent" and worker.lane == "claimed" and not job.sent:
        s = reply(replace(s, jobs=put(s.jobs, j, replace(job, state="rejected"))), j)
        return release(s, m)
    if name in ("terminal_copy", "terminal_handle") and worker.lane == "executing" and not job.receipt:
        handle = name == "terminal_handle"
        receipt = "handle" if handle else "copy"
        s = replace(s, jobs=put(s.jobs, j, replace(job, receipt=receipt,
                    state="publishing" if handle else "completed")),
                    members=put(s.members, m, replace(worker, lane="publishing" if handle else "executing", ack=True)))
        return s if handle else reply(s, j)
    if name == "publish" and worker.lane == "publishing" and job.live and job.receipt == "handle":
        s = replace(s, jobs=put(s.jobs, j, replace(job, state="completed", confirmed=True, published=True)))
        return release(reply(s, j), m)
    if name == "ack" and worker.ack:
        s = replace(s, members=put(s.members, m, replace(worker, ack=False)))
        return release(s, m) if job.state == "completed" else s
    if name == "ack_fail" and worker.ack:
        return retire(s, m)
    if name in ("retire_proof", "retire_unresolved") and worker.lane == "retiring":
        proof = name == "retire_proof"
        worker = replace(worker, lane="idle", job=-1, ack=False, renewal=False,
                         native_renewed=False, cleanup="confirmed" if proof else "unresolved")
        debt = s.debt - {(j, m)} if proof else s.debt
        return replace(s, members=put(s.members, m, worker),
                       jobs=put(s.jobs, j, replace(job, state="retired")), debt=debt)
    return s


def actions():
    names = ("claim", "withdraw", "death", "deadline", "send_accepted", "send_unsent",
             "terminal_copy", "terminal_handle", "publish", "ack", "ack_fail",
             "native_renew", "guest_renew", "retire_proof", "retire_unresolved")
    return ([('reserve', j, m) for j in range(2) for m in range(2)] +
            [(name, j, m) for name in names for j in range(2) for m in range(2)] +
            [('exclude', 0, m) for m in range(2)])


def invariant(s):
    assert tuple(m.custody for m in s.members) == (101, 202), "original custody changed"
    assert len(s.queue) == len(set(s.queue)) <= 2
    assert len(s.dispatched) == len(set(j for j, _ in s.dispatched)), "execution replay"
    assert all(j.replies <= 1 for j in s.jobs), "duplicate terminal"
    assert all(not j.published or (j.confirmed and j.receipt == "handle") for j in s.jobs)
    assert all(not s.jobs[j].sent for j in s.queue), "possibly executed job requeued"
    occupied = [m.job for m in s.members if m.job >= 0]
    assert len(occupied) == len(set(occupied)), "second claimed member"
    for j, m in s.dispatched:
        assert s.jobs[j].member == m
    for j, m in s.debt:
        assert s.members[m].excluded and s.members[m].cleanup == "unresolved"


def explore(depth=7):
    initial = State()
    seen = {initial}
    frontier = {initial}
    covered = set()
    edges = 0
    for _ in range(depth):
        following = set()
        for state in frontier:
            invariant(state)
            for action in actions():
                new = step(state, action)
                if new != state:
                    covered.add(action[0])
                    edges += 1
                    invariant(new)
                    if new not in seen:
                        following.add(new)
        seen.update(following)
        frontier = following
    return len(seen), edges, covered
