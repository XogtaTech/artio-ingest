#!/usr/bin/env python3
"""The keyring's day on real hosts, night after night, with what goes wrong on some of them.

The clocks of the hosts are moved, so that a night takes some minutes; systemd's own timer fires, and nobody
starts anything. Each morning every dump that is kept is opened with the holder's private key, and what is in it is
compared with the dates that the vault states. This program shares nothing with the run: it has its own way
to the dumps and to the vault.

For a bed that is thrown away or put back to a snapshot afterwards, never for an estate that anybody uses:
the vault's rows have dates in the future then, and power is cut.

    keyring-day-nights.py --op <directory with estate.sh> --key <holder's private key> --vault <host> --standby <host>
        --target <host> [--target <host>] --out <directory> [--nights 31] [--events <file>] [--power <program>]

Hosts are named as SSH knows them, all as root ($SSH for another command than "ssh"). The estate is installed with
KEYRING_DUMPS_TO, its logins are at the targets, and "estate.sh keyring-dumps run" has gone through once.

--power is called as "<program> off <host>" and "<program> on <host>", and cuts the power, without a shutdown.

A line of the events' file is "<night> <event> [<argument>...] [! <words that verify has to say the next morning>]":

    failover                the vault goes to the other side, by "estate.sh promote"
    lost                    the primary's host loses its power before the run, the other side takes over by force, and
                            the lost one is taken back the next evening, by "estate.sh rejoin"
    back                    the same, but the lost host comes back by itself before the hour of the run, with its database as the
                            primary that it was. Its own run has to do nothing then
    cut-dump                the vault's host loses its power while the dump is made
    cut-dates               the same, right after the last target has the dump
    cut-target <host>       a target loses its power while it receives
    off <host>              a host has no power at the hour of the run, and is back 40 minutes later. The vault's primary makes no dump while its
                            standby is away. What looks every half hour whether today's run has to begin again is started by this program then
    away <host>             a target has no power that night
    reboot <host>           a host restarts in the middle of the run
    update <host> <package>...  the packages are installed again during the run, as an automatic update does
    full <host>             a target's disk is full that night. Its directory for dumps has to be a file system of its own
    do <command>            anything else, by the operator's shell in the directory with estate.sh: a restore on new
                            hosts, a target taken out and another added as docs/ESTATE.md says
    knows <host>            from this night on this host is a target as well
    emptied <host>          and this one was emptied, and is no target any more

A night without an event is a calm one: verify has to be silent about the keyring's day then, and the dates have to go on.
In <out> are a file for the whole ("nights.log") and a directory for each night: what verify said, the
result and the clean-up's log of both hosts, how long the run took, and the disk of each target.

What a clock that jumps does besides, and is no fault of the day: the estate's certificates are good for a year from "init", so an older estate
needs "init" and "push" first; the tokens of a vault on a host with another clock end or are not good yet; the standby's connection
can end once. Put the bed back to its snapshot afterwards, as rows have dates in the future.

No night starts with less than --free GB free on this machine's disk, as beds in containers share it with others.

--clock file is for a rehearsal on hosts that share one clock, as containers do. The day's programs have to read
/var/lib/nights-clock then, and the run is started by this program.
"""
import argparse
import datetime
import hashlib
import json
import os
import pathlib
import random
import shutil
import shlex
import subprocess
import sys
import tempfile
import threading
import time

DAY = 86400
KDS = "/var/lib/xogta/keyring-day"
KEPT = "/srv/keyring-dumps"
BED = f"nights-{int(time.time())}"  # a name of its own for each time, as nobody who was erased is taken in again
# What a night's event is allowed to disturb: how many nights later the dates may still wait.
LINGERS = {"lost": 2, "back": 2, "off": 1, "away": 1, "full": 1, "cut-dump": 1, "cut-dates": 1, "cut-target": 1, "reboot": 1, "update": 0,
           "failover": 1, "do": 45}

args = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
args.add_argument("--op", required=True, type=pathlib.Path)
args.add_argument("--key", required=True, type=pathlib.Path)
args.add_argument("--vault", required=True)
args.add_argument("--standby", required=True)
args.add_argument("--target", required=True, action="append")
args.add_argument("--out", required=True, type=pathlib.Path)
args.add_argument("--nights", type=int, default=31)
args.add_argument("--events", type=pathlib.Path)
args.add_argument("--power")
args.add_argument("--clock", choices=["move", "file"], default="move")
args.add_argument("--wait", type=int, default=1200, help="seconds for a run to end")
args.add_argument("--load", type=int, default=50, help="people taken in at once, over and over, while a night goes on; 0 for none")
args.add_argument("--free", type=int, default=10, help="GB that have to be free here before each night")
args.add_argument("--seed", type=int, default=1)
o = args.parse_args()
SSH = shlex.split(os.environ.get("SSH", "ssh"))
OPENSSL = os.environ.get("OPENSSL", "openssl")
chance = random.Random(o.seed)  # nosec B311 # when somebody is erased, and no secret
o.out.mkdir(parents=True, exist_ok=True)
faults = 0
lock = threading.Lock()


def say(text):
    with lock, open(o.out / "nights.log", "a", encoding="utf-8") as log:
        print(text, flush=True)
        print(text, file=log)


def fault(text):
    global faults
    faults += 1
    say(f"FAULT {text}")


why = {}  # the last thing that a host said against a command


def on(host, command, data=None, limit=600, raw=False):
    """What a command says on a host, or None when it failed or did not answer."""
    try:
        r = subprocess.run([*SSH, host, command], input=data if data is not None else b"", capture_output=True, timeout=limit)
    except subprocess.TimeoutExpired:
        why[host] = f"no answer in {limit} s"
        return None
    if r.returncode != 0:
        why[host] = r.stderr.decode(errors="replace").strip()[-300:] or f"ended with {r.returncode}"
        return None
    return r.stdout if raw else r.stdout.decode(errors="replace").strip()


def estate(*what, limit=3600):
    r = subprocess.run(["sh", "estate.sh", *what], cwd=o.op, capture_output=True, text=True, timeout=limit, stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout + r.stderr


def power(what, host):
    if not o.power:
        fault(f"no --power, and an event needs it: {what} {host}")
        return
    subprocess.run([*shlex.split(o.power), what, host], check=False)


def wait_up(host, limit=600):
    end = time.time() + limit
    while time.time() < end:
        if on(host, "true", limit=15) is not None:
            return True
        time.sleep(3)
    fault(f"{host} does not come back")
    return False


def primary():
    """The vault's. A host that was lost is a primary too when it is back, on an older timeline."""
    for _ in range(60):
        said = {h: on(h, "su postgres -c \"psql -XAtq -p $(pg_lsclusters -h | awk '$2 ~ /^keyring/ { print $3; exit }') -c 'SELECT CASE WHEN pg_is_in_recovery() THEN NULL ELSE left(pg_walfile_name(pg_current_wal_lsn()), 8) END'\"", limit=30) for h in (o.vault, o.standby)}
        leads = [h for h in said if said[h]]
        if leads:
            return max(leads, key=lambda h: said[h])
        time.sleep(3)
    return None


def sql(query):
    h = primary()
    if h is None:
        return None
    return on(h, "p=$(pg_lsclusters -h | awk '$2 ~ /^keyring/ { print $3; exit }'); su postgres -c \"psql -XAtq -v ON_ERROR_STOP=1 -p $p -U keyvault_app -d keyring\"", query.encode())


API = ("set -a; . /etc/xogta/keyring-operator.env; set +a; curl -sf --max-time 30 --cacert $ARTIO_KEYRING_CA --cert $ARTIO_KEYRING_CLIENT_CERT "
       "--key $ARTIO_KEYRING_CLIENT_KEY -H \"authorization: Bearer $(cat $ARTIO_KEYRING_API_TOKEN_FILE)\" -H 'content-type: application/json' ")
keys = {}    # name -> its wrapped key, as the dump has it
erased = {}  # name -> the night
seen = set()  # who was in a dump once
memory = {}  # a dump, by the hash of its list -> whose keys are in it


def take_in(names):
    body = json.dumps({"dataset": "nights", "subjects": [f"{BED}:{n}" for n in names], "values": ["x"] * len(names)})
    if on(o.vault, API + "-d @- $ARTIO_KEYRING_URI/v1/encrypt >/dev/null", body.encode()) is None:
        fault(f"not taken in: {names[0]} and {len(names) - 1} more")
        return
    listed = ", ".join(f"'{BED}:{n}'" for n in names)
    rows = sql(f"SELECT subject_id || ' ' || encode(dek_ct, 'hex') FROM subject WHERE subject_id IN ({listed})")  # nosec B608 # names of this program's own
    for row in (rows or "").splitlines():
        name, key = row.split(" ")
        keys[name.removeprefix(f"{BED}:")] = key


def erase(name, night):
    """An erasure is asked for until the vault confirms it, as a client does."""
    for n in range(120):
        if on(o.vault, f"set -a; . /etc/xogta/keyring-operator.env; set +a; /opt/xogta/keyring/current/bin/artio-keyring erase -subject {BED}:{name} -reason nights -evidence-dir /root/nights >/dev/null", limit=60) is not None:
            erased[name] = night
            return
        if n == 0:
            say(f"night {night}: {name} is not erased yet: {why.get(o.vault)}")
        time.sleep(5)
    fault(f"{name} was not erased: {why.get(o.vault)}")


def set_clocks(at, drift):
    def one(host):
        t = int(at + drift.get(host, 0))
        if o.clock == "file":
            on(host, f"echo {t} >/var/lib/nights-clock", limit=30)
        else:
            on(host, f"date -u -s @{t} >/dev/null", limit=30)
    crowd(one, hosts())


def crowd(work, items):
    threads = [threading.Thread(target=work, args=(i,)) for i in items]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


def hosts():
    return [o.vault, o.standby, *targets]


def load(stop):
    """People are taken in all the time, so that the clean-up and the dump have company."""
    n = 0
    while not stop.is_set() and o.load:
        n += 1
        body = json.dumps({"dataset": "load", "subjects": [f"load:{time.time_ns()}:{i}" for i in range(o.load)], "values": ["x"] * o.load})
        on(o.vault, API + "-d @- $ARTIO_KEYRING_URI/v1/encrypt >/dev/null", body.encode(), limit=60)
        stop.wait(0.2)


def opened(directory):
    """Whose keys are in a dump."""
    plain = b""
    for piece in sorted(p for p in directory.iterdir() if p.name.startswith("piece.")):
        plain += subprocess.run([OPENSSL, "cms", "-decrypt", "-binary", "-inform", "DER", "-in", piece, "-inkey", o.key], check=True, capture_output=True).stdout
    # On whichever of the two is there: on some nights one is not.
    here = o.vault if on(o.vault, "true", limit=60) is not None else o.standby
    text = on(here, "f=$(mktemp) && cat >$f && chmod 644 $f && su postgres -c \"$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -n 1)/pg_restore -f - $f\"; r=$?; rm -f $f; exit $r", plain, raw=True)
    if text is None:
        return None
    return {n for n, k in keys.items() if k.encode() in text}


def look_at_dumps(where):
    """Every dump at every target, opened once: {(target, place): people}. None for a target that does not answer."""
    held = {}
    for t in known:
        listing = on(t, f"cd {KEPT} && for n in $(ls | grep -x '[0-9]*' | sort -n); do echo \"$n $(sha256sum <$n/list | cut -d' ' -f1)\"; done", limit=60)
        if listing is None:
            held[t, ""] = None
            continue
        for row in listing.splitlines():
            place, mark = row.split(" ")
            if mark not in memory:
                with tempfile.TemporaryDirectory() as tmp:
                    data = on(t, f"cd {KEPT} && tar -cf - {place}", raw=True, limit=1800)
                    if data is None or subprocess.run(["tar", "-C", tmp, "-xf", "-"], input=data, check=False).returncode != 0:
                        fault(f"dump {place} at {t} could not be fetched")
                        continue
                    d = pathlib.Path(tmp, place)
                    if hashlib.sha256((d / "list").read_bytes()).hexdigest() != mark:
                        continue  # it was replaced meanwhile
                    rc, said = estate("keyring-dumps", "check", str(d), limit=600)
                    if rc != 0:
                        fault(f"dump {place} at {t} is not whole, or not ours: {said.strip().splitlines()[-1][:200]}")
                    who = opened(d)
                    if who is None:
                        fault(f"dump {place} at {t} does not open")
                        continue
                    memory[mark] = who
            held[t, place] = memory[mark]
    (where / "dumps.txt").write_text("".join(f"{t} {p}: {'no answer' if w is None else len(w)}\n" for (t, p), w in held.items()), encoding="utf-8")
    return held


def morning(night, events, calm, at):
    where = o.out / f"night-{night:03d}"
    where.mkdir(exist_ok=True)
    for h in (o.vault, o.standby):
        (where / f"result-{h}.txt").write_text(on(h, f"cat {KDS}/result") or "no answer\n", encoding="utf-8")
        (where / f"clean-{h}.txt").write_text(on(h, f"tail -n 40 {KDS}/clean.*") or "", encoding="utf-8")
        (where / f"times-{h}.txt").write_text(on(h, "systemctl show xogta-keyring-day.service -p ExecMainStartTimestamp -p ExecMainExitTimestamp -p Result -p NRestarts") or "", encoding="utf-8")
    (where / "disks.txt").write_text("".join(f"{t}: {on(t, f'df -Pm {KEPT} | tail -n 1') or 'no answer'}\n" for t in known), encoding="utf-8")
    rc, said = estate("verify")
    (where / "verify.txt").write_text(f"{said}\nended with {rc}\n", encoding="utf-8")
    about = [x.strip() for x in said.splitlines() if "keyring:" in x and any(w in x for w in ("dates:", "dump:", "clean:", "run:", "its day", "no whole dump", "NOT", "timer"))]
    if calm:
        odd = [x for x in about if not x.startswith("keyring: warning: nobody has opened")]
        if rc != 0 or odd:
            fault(f"night {night}: nothing was done to it, and verify says: {'; '.join(odd)[:600] or said.strip().splitlines()[-1][:300]}")
    for _, _, words in events:
        if words and words not in said:
            fault(f"night {night}: verify does not say \"{words}\"")

    # Whatever happened in the night: a dump of this day is at each target that was there and had room, also when the run was cut.
    for t in targets:
        if any(e in ("off", "away", "full", "cut-target") and (not a or a[0] == t) or e == "do" for e, a, _ in events):
            continue
        newest = on(t, f"cat {KEPT}/[0-9]*/arrived | sort -n | tail -n 1", limit=60)
        if not (newest or "").isdigit() or int(newest) < at - 120:
            fault(f"night {night}: there is no dump of this day at {t}")

    held = look_at_dumps(where)
    silent = [t for (t, _), who in held.items() if who is None]
    inside = {n for who in held.values() if who for n in who}
    seen.update(inside)
    rows = sql("SELECT DISTINCT ON (e.subject_id) e.subject_id || ' ' || coalesce((SELECT to_char(min(older_gone_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD') FROM vault_dump "
               f"WHERE number >= d.number), '-') FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures) WHERE e.subject_id LIKE '{BED}:%' ORDER BY e.subject_id, e.id DESC")  # nosec B608 # a name of this program's own
    if rows is None:
        fault(f"night {night}: the vault does not say which dates it states")
        return
    stated = {r.split(" ")[0].removeprefix(f"{BED}:"): r.split(" ")[1] for r in rows.splitlines()}
    late = []
    for name in erased:
        date = stated.get(name, "-")
        if date != "-" and name in inside:
            at = [f"{t} {p}" for (t, p), who in held.items() if who and name in who]
            fault(f"night {night}: TOO EARLY: the vault says that {name} is in no dump since {date}, and the key is in {', '.join(at)}")
        # Who was in none at any time was erased before the first dump that could have had the key: the vault cannot know that.
        if date == "-" and name in seen and name not in inside and not silent:
            late.append(name)
    if late and calm and night - max((erased[n] for n in late), default=0) > 1:
        fault(f"night {night}: {len(late)} people are in no dump any more, nothing holds it back, and the vault does not say so: {', '.join(late[:5])}")
    (where / "people.txt").write_text("".join(f"{n} erased in night {erased[n]}, {'in a dump' if n in inside else 'in none'}, stated {stated.get(n, '-')}\n" for n in sorted(erased, key=lambda x: (erased[x], x))), encoding="utf-8")
    took = {h: on(h, "d() { date -d \"$(systemctl show xogta-keyring-day.service -p $1 --value)\" +%s; }; echo $(($(d ExecMainExitTimestamp) - $(d ExecMainStartTimestamp)))") for h in (o.vault, o.standby)}
    say(f"night {night}: {'calm' if calm else ', '.join(' '.join([e, *a]) for e, a, _ in events) or 'after an event'}; "
        f"dumps {' '.join(str(sum(1 for (x, p), w in held.items() if x == t and w is not None)) for t in known)}; {len(erased)} erased, {sum(1 for n in erased if n not in inside)} in none, "
        f"{sum(1 for n in erased if stated.get(n, '-') != '-')} dated; the run took {'/'.join(str(v) for v in took.values())} s; verify {rc}")


def until(host, command, limit=900):
    """Waits on the host itself, so that a cut comes within a moment."""
    return on(host, f"n=0; until {command}; do sleep 0.1; n=$((n + 1)); [ $n -lt {limit * 10} ] || exit 1; done", limit=limit + 30) is not None


def after_boot(host, clock=None):
    """With clocks of their own the hosts do this themselves: a timer that a host missed fires when it is back."""
    up = wait_up(host)
    if clock is not None:
        set_clocks(clock, {})
    if up and o.clock == "file" and host not in known:
        on(host, "systemctl start --no-block xogta-keyring-day.service", limit=60)


def during(night, event, a, at):
    lead = primary()
    if event == "cut-dump":
        if not until(lead, f"ls {KDS}/out.*/piece.* >/dev/null 2>&1"):
            fault(f"night {night}: there was no dump to cut")
        power("off", lead)
        time.sleep(20)
        power("on", lead)
        after_boot(lead)
    elif event == "cut-dates":
        last = targets[-1]
        if not until(lead, f"grep -q 'dump ok .* is at .*@{last}' {KDS}/result.new 2>/dev/null || grep -c '^dump ok dump .* is at ' {KDS}/result.new 2>/dev/null | grep -qx {len(targets)}"):
            fault(f"night {night}: there were no dates to cut")
        power("off", lead)
        time.sleep(20)
        power("on", lead)
        after_boot(lead)
    elif event == "cut-target":
        if not until(a[0], f"ls {KEPT}/.new/* >/dev/null 2>&1"):
            fault(f"night {night}: {a[0]} received nothing that could be cut")
        power("off", a[0])
        time.sleep(20)
        power("on", a[0])
        wait_up(a[0])
    elif event == "reboot":
        until(lead, f"ls {KDS}/clean.* >/dev/null 2>&1")
        on(a[0], "systemctl reboot", limit=20)
        time.sleep(15)
        after_boot(a[0])
    elif event == "update":
        if on(a[0], f"DEBIAN_FRONTEND=noninteractive apt-get install -yq --reinstall {' '.join(shlex.quote(p) for p in a[1:])} >/dev/null", limit=900) is None:
            fault(f"night {night}: {' '.join(a[1:])} was not installed again")
    elif event == "off":
        time.sleep(30)
        set_clocks(at + 2400, {})
        power("on", a[0])
        after_boot(a[0], at + 2400)
        if a[0] not in known:
            again()


def again():
    """As the timer does that looks every half hour whether today's run has to begin again."""
    lead = primary()
    port = "$(pg_lsclusters -h | awk '$2 ~ /^keyring/ { print $3; exit }')"
    until(lead, f"su postgres -c \"psql -XAtq -p {port} -c \\\"SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'\\\"\" | grep -qx 1", limit=300)  # nosec B608 # port is the number that pg_lsclusters gives
    on(lead, "systemctl start xogta-keyring-day-again.service; until systemctl show xogta-keyring-day.service -p SubState --value | grep -qx \"dead\\|failed\"; do sleep 1; done", limit=o.wait)


def people_of(night):
    return [f"n{night}-{x}" for x in ("before", "after", "r1", "r2", "r3")]


def run_night(night, at, drift):
    events = plan.get(night, [])
    lead = primary()
    names = people_of(night)
    take_in(people_of(night + 1))
    erase(names[0], night)
    for event, a, _ in events:
        if event == "failover":
            rc, said = estate("promote", "keyring")
            if rc != 0:
                fault(f"night {night}: promote: {said.strip()[-300:]}")
        elif event in ("lost", "back"):
            power("off", lead)
            rc, said = estate("promote", "keyring", "--old-primary-is-down=powered-off")
            if rc != 0:
                fault(f"night {night}: promote by force: {said.strip()[-300:]}")
            lost.append((night, lead))
            if event == "back":
                power("on", lead)
                wait_up(lead)
        elif event in ("off", "away"):
            power("off", a[0])
        elif event == "full":
            # On the system's own disk it would take the room from whatever else is on it, and in a container from everybody.
            if on(a[0], f"cd {KEPT} && [ \"$(stat -c %d .)\" != \"$(stat -c %d /)\" ] && fallocate -l $(($(df -Pk . | awk 'NR == 2 {{ print $4 }}') - 512))K .fill") is None:
                fault(f"night {night}: {a[0]}'s disk was not filled, as {KEPT} is no file system of its own or fallocate failed: {why.get(a[0])}")
        elif event == "do":
            r = subprocess.run(["sh", "-c", " ".join(a)], cwd=o.op, capture_output=True, text=True, check=False)
            say(f"night {night}: did \"{' '.join(a)[:200]}\", which ended with {r.returncode}")
            if r.returncode != 0:
                fault(f"night {night}: {r.stdout[-200:]}{r.stderr[-400:]}")
        elif event == "knows":
            targets.append(a[0])
            known.append(a[0])
        elif event == "emptied":
            targets.remove(a[0])
            known.remove(a[0])
    # A run that failed is tried again after 15 minutes. By the next night all of its tries are over.
    crowd(lambda h: on(h, "systemctl stop xogta-keyring-day.service; systemctl reset-failed xogta-keyring-day.service 2>/dev/null; true"), (o.vault, o.standby))
    stop = threading.Event()
    work = [threading.Thread(target=load, args=(stop,))]
    set_clocks(at - 20, drift)

    def later(name, seconds):
        time.sleep(seconds)
        erase(name, night)
    # Some while the clean-up runs, some during the dump, and one whenever it comes. While a host of the pair is lost the vault has no standby, and erases
    # nobody: then all of them after it is back.
    nobody = any(e in ("lost", "back") for e, _, _ in events)
    work += [threading.Thread(target=later, args=(n, chance.uniform(0, 120))) for n in names[2:] if not nobody]
    work += [threading.Thread(target=during, args=(night, e, a, at)) for e, a, _ in events if e in ("cut-dump", "cut-dates", "cut-target", "reboot", "update", "off")]
    for t in work:
        t.start()
    if o.clock == "file":
        time.sleep(1)
        set_clocks(at + 5, drift)
        crowd(lambda h: on(h, "systemctl start xogta-keyring-day.service", limit=o.wait), (o.vault, o.standby))
    for h in (o.vault, o.standby):
        end = time.time() + o.wait
        done = False
        while time.time() < end and not done:
            got = on(h, f"sed -n 's/^at //p' {KDS}/result 2>/dev/null; systemctl show xogta-keyring-day.service -p SubState --value", limit=30)
            lines = (got or "").splitlines()
            # Its clock may be behind by the drift.
            done = len(lines) == 2 and lines[0].isdigit() and int(lines[0]) >= at - 120 and lines[1] in ("dead", "failed", "auto-restart")  # the last: it failed, and is tried again after a while
            if not done:
                time.sleep(5)
        if not done and not events:
            fault(f"night {night}: the run on {h} did not end in {o.wait} s, or its timer did not fire")
    stop.set()
    for t in work:
        t.join()
    if not nobody:
        erase(names[1], night)
    if any(e == "back" for e, _, _ in events) and "no standby is connected to it" not in (on(lead, f"cat {KDS}/result") or ""):
        fault(f"night {night}: {lead} was lost and came back, and its run did not leave its old database alone")
    calm = not events and all(night - n > LINGERS.get(e, 0) for n, es in plan.items() if n < night for e, _, _ in es)
    morning(night, events, calm, at)
    for event, a, _ in events:
        if event == "full":
            on(a[0], f"rm -f {KEPT}/.fill")
    for event, a, _ in events:
        if event == "away":
            power("on", a[0])
            wait_up(a[0])
    for n, h in [x for x in lost if x[0] <= night]:
        power("on", h)
        wait_up(h)
        rc, said = estate("rejoin", "keyring")
        if rc != 0:
            fault(f"night {night}: rejoin of {h}: {said.strip()[-300:]}")
        lost.remove((n, h))
    if nobody:
        for n in names[1:]:
            erase(n, night)


targets = list(o.target)
known = list(o.target)  # those whose dumps are looked at, also when the inventory has them no more
lost = []
plan = {}
if o.events:
    for line in o.events.read_text(encoding="utf-8").splitlines():
        line = line.split("#")[0].strip()
        if line:
            what, _, words = line.partition(" ! ")
            number, event, *rest = what.split()
            if event not in (*LINGERS, "knows", "emptied"):
                sys.exit(f"there is no event \"{event}\"")
            plan.setdefault(int(number), []).append((event, rest, words.strip()))

ntp = {}
if o.clock == "move":
    for h in hosts():
        ntp[h] = on(h, "timedatectl show -p NTP --value")
        on(h, "timedatectl set-ntp false; systemctl stop chronyd systemd-timesyncd ntpsec qemu-guest-agent 2>/dev/null; true")
try:
    hour = on(o.vault, "cat /etc/xogta/keyring-day/time") or "02:30"
    # A bed that has had nights already goes on after the last of them.
    newest = [on(t, f"cat {KEPT}/[0-9]*/arrived 2>/dev/null | sort -n | tail -n 1") for t in targets]
    first = max([int(time.time()), *(int(x) for x in newest if x)]) // DAY * DAY + int(hour[:2]) * 3600 + int(hour[3:]) * 60
    # Without a time service each clock goes its own way.
    take_in(["at-the-start"])
    if on(o.vault, f"set -a; . /etc/xogta/keyring-operator.env; set +a; /opt/xogta/keyring/current/bin/artio-keyring erase -subject {BED}:at-the-start -reason nights -evidence-dir /root/nights") is None:
        sys.exit(f"nobody can be erased on {o.vault}: {why.get(o.vault)}")
    keys.clear()
    take_in(people_of(1))
    rates = {h: chance.uniform(-1.5, 1.5) for h in hosts()}
    say(f"{o.nights} nights from {datetime.datetime.fromtimestamp(first + DAY, datetime.timezone.utc):%Y-%m-%d}, at {hour} UTC, seed {o.seed}")
    for d in range(1, o.nights + 1):
        free = shutil.disk_usage("/").free >> 30
        if free < o.free:
            fault(f"night {d} was not begun: {free} GB are free here, and --free asks for {o.free}")
            break
        run_night(d, first + d * DAY, {h: rates.get(h, 0) * d for h in hosts()})
finally:
    for h, _ in {(a[0], e) for es in plan.values() for e, a, _ in es if e == "full"}:
        on(h, f"rm -f {KEPT}/.fill")
    if o.clock == "move":
        for h in hosts():
            on(h, f"date -u -s @{int(time.time())} >/dev/null; [ '{ntp.get(h)}' != yes ] || timedatectl set-ntp true; rm -f /var/lib/systemd/timers/stamp-xogta-keyring-day.timer")
        say("the clocks are back. Put the bed back to its snapshot, or restart both databases: rows have dates in the future")
say(f"{faults} faults in {o.nights} nights")
sys.exit(1 if faults else 0)
