"""What keyring-day-box.sh knows from outside, each day after the day's run.

It opens every dump that a target keeps, with the private key, and looks for the wrapped keys of the
people themselves. From that alone it says who is in which dump. Then it compares:

- with what the 30 days promise, on days on which nothing went wrong;
- with the day that the vault itself states for each erasure;
- with the day before: no whole dump may go without a new one.
"""
import concurrent.futures, json, os, subprocess, sys

DAY = 86400
day, base, state = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
KEEP = 30
targets = ["/srv/t1", "/srv/t2"]
old = json.load(open(state)) if os.path.exists(state) else {"kept": {}, "gone": {}, "sigs": []}
people = {}  # name -> key; one line for each: name, key, day of the erasure or -, before or after the dump
for line in open("/tmp/people"):
    name, key = line.split()
    people[name] = key
erased = {}
for line in open("/tmp/erased"):
    name, d, when = line.split()
    erased[name] = (int(d), when)  # the last one counts: after a restore a person is erased again
faults = []


def bad(what):
    faults.append(what)


def opened(directory):
    text = b""
    for piece in sorted(p for p in os.listdir(directory) if p.startswith("piece.")):
        text += subprocess.run(["openssl", "cms", "-decrypt", "-binary", "-inform", "DER", "-in", f"{directory}/{piece}", "-inkey", "/root/holder.key"],
                               check=True, capture_output=True).stdout
    plain = subprocess.run(["/usr/lib/postgresql/17/bin/pg_restore", "-f", "-"], input=text, check=True, capture_output=True).stdout
    return {name for name, key in people.items() if key.encode() in plain}


kept, holds = {}, {}
for t in targets:
    kept[t] = sorted((n for n in os.listdir(t) if n.isdigit()), key=int)
jobs = [(t, n) for t in targets for n in kept[t]]
false = open("/tmp/false").read().split() if os.path.exists("/tmp/false") else []  # that the test sent itself
jobs = [j for j in jobs if f"{j[0]}/{j[1]}" not in false]
with concurrent.futures.ThreadPoolExecutor(6) as pool:
    for (t, n), who in zip(jobs, pool.map(lambda j: opened(f"{j[0]}/{j[1]}"), jobs)):
        holds[t, n] = who

for t in targets:
    if t in os.environ.get("ROBBED", "").split():
        continue  # a false dump drove a good one out, and was deleted by hand
    was, now = old["kept"].get(t, []), kept[t]
    new = [n for n in now if n not in was]
    went = [n for n in was if n not in now]
    if went and not new:
        bad(f"{t}: {len(went)} dumps went and no new one came")
    if len(now) > KEEP:
        bad(f"{t}: keeps {len(now)}")
    if len(new) > 1:
        bad(f"{t}: {len(new)} dumps in one day")
    if went and len(now) < KEEP:
        bad(f"{t}: a dump went although only {len(now)} are left")

inside = {name: any(name in who for who in holds.values()) for name in erased}
for name, there in inside.items():
    if not there and name not in old["gone"]:
        old["gone"][name] = day
    if there:
        old["gone"].pop(name, None)

# What the vault says: a line for each erasure, the person and the day or nothing.
said = {}
rows = subprocess.run(["su", "postgres", "-c", f"psql -p {os.environ['PORT']} -d keyring -XqAt"], check=True, capture_output=True, text=True,
                      input="SELECT DISTINCT ON (e.subject_id) e.subject_id, coalesce(extract(epoch FROM d.older_gone_at)::bigint::text, '') FROM erasure_event e LEFT JOIN vault_dump d ON e.id = ANY (d.erasures) ORDER BY e.subject_id, e.id DESC").stdout
for line in rows.splitlines():
    name, at = line.split("|")
    if name in erased:
        said[name] = (int(at) - base) // DAY if at else None
for name, (d, when) in erased.items():
    states = said.get(name)
    if states is not None and inside[name]:
        bad(f"{name}: the vault says that no dump has the key since day {states}, and one has it")
    if states is not None and not inside[name] and states < old["gone"][name]:
        bad(f"{name}: the vault says day {states}, and it was gone on day {old['gone'][name]}")
    if os.environ.get("STRICT"):
        # erased on day d before the dump: all but that day's have the key then, and on the 30th day
        # none has. Erased after it: one day later.
        last = d + KEEP - (1 if when == "before" else 0)
        # Of people erased again after a restore the older dumps can lack the key already.
        if (day >= last) == inside[name] and not (day < last and name in os.environ.get("REDONE", "").split()):
            bad(f"{name}: erased on day {d} {when} the dump; on day {day} a dump {'has' if inside[name] else 'has not'} the key")
        if when == "before" and day == d and name not in os.environ.get("REDONE", "").split():
            for t in targets:
                n = sum(name in holds[t, k] for k in kept[t])
                if n != len(kept[t]) - 1:
                    bad(f"{name}: on its first day {n} of {len(kept[t])} dumps at {t} have the key")
        due = last + (1 if name in os.environ.get("LATER", "").split() else 0)
        if states != (due if day >= due else None):
            bad(f"{name}: the vault states day {states}, and it is due on {due}")
    elif not inside[name]:
        # It is stated on the first day on which nothing keeps the vault from knowing it.
        trouble = [int(t) for t in os.environ.get("TROUBLE", "").split()]
        # Recorded while the clock was ahead, it gets no date from before that.
        ahead = max((int(until) for names, _, until in (x.rpartition(":") for x in [os.environ.get("AHEAD", "")] if x) if name in names.split()), default=0)
        first = next(x for x in range(max(old["gone"][name], ahead), max(day, ahead) + 2) if x not in trouble)
        if states != (first if first <= day else None):
            bad(f"{name}: in no dump since day {old['gone'][name]}, the vault can know it on day {first}, and states {states}")

old["kept"] = kept
json.dump(old, open(state, "w"))
waiting = [n for n in erased if inside[n]]
print(f"day {day}: {len(kept[targets[0]])} and {len(kept[targets[1]])} dumps, {len(erased)} erased, {len(waiting)} of them in a dump, {len(erased) - len(waiting)} in none"
      + (f", {sum(1 for v in said.values() if v is not None)} dated" if said else ""))
for f in faults[:6]:
    print("  FAULT " + f)
sys.exit(1 if faults else 0)
