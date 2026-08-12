"""Data quality rules: the shapes, and the ones worth suggesting.

# What the engine checks, and what it does not

`contract.go` validates two things about a DQ rule: that `check` is one of the
eight known names, and that `on_fail` is `fail` or `warn`. It does not check that
the rule carries the fields its check needs.

So `{check: accepted_values, on_fail: fail}` with no column and no values is a
*valid contract*. It passes `snook-run validate`, ships, runs, and quietly checks
nothing — a data quality gate that exists on paper and enforces nothing is worse
than no gate at all, because somebody is relying on it.

That gap is closed here rather than in the engine, because the engine's job is to
run what it is given and the authoring tool's job is to not give it nonsense.

# Two tiers

Column checks take a column and assert something about its values. Aggregate
checks assert something about the whole table and take no column — the engine
keeps them in a separate closed set (`AggregateChecks`) because they run at a
different point in the pipeline.
"""

from __future__ import annotations

from dataclasses import dataclass

# Every check the engine knows, with the fields it actually needs.
#   needs_column   one column name
#   needs_columns  a list of column names
#   needs_values   a list of accepted values
#   needs_pattern  a regex
#   needs_value    a single number
#   needs_bounds   min and/or max
COLUMN_CHECKS = {
    "not_null":        {"needs_columns": True},
    "accepted_values": {"needs_column": True, "needs_values": True},
    "accepted_range":  {"needs_column": True, "needs_bounds": True},
    "matches_pattern": {"needs_column": True, "needs_pattern": True},
    "max_length":      {"needs_column": True, "needs_value": True},
}

AGGREGATE_CHECKS = {
    "unique":                  {"needs_columns": True},
    "row_count_min":           {"needs_value": True},
    "row_count_delta_pct_max": {"needs_value": True},
}

ALL_CHECKS = {**COLUMN_CHECKS, **AGGREGATE_CHECKS}


@dataclass
class RuleProblem:
    index: int
    check: str
    problem: str


def validate_rules(rules: list[dict], known_columns: set[str] | None = None
                   ) -> list[RuleProblem]:
    """Check each rule carries what its check needs.

    known_columns, when given, also catches a rule naming a column the schema
    does not have — a typo that would otherwise ship as a rule checking nothing.
    """
    problems: list[RuleProblem] = []

    for i, rule in enumerate(rules):
        check = rule.get("check", "")
        spec = ALL_CHECKS.get(check)
        if spec is None:
            problems.append(RuleProblem(i, check, f"unknown check {check!r}"))
            continue

        on_fail = rule.get("on_fail")
        if on_fail not in ("fail", "warn"):
            problems.append(RuleProblem(i, check, "on_fail must be fail or warn"))

        named: list[str] = []
        if spec.get("needs_column"):
            col = rule.get("column")
            if not col:
                problems.append(RuleProblem(
                    i, check, f"{check} needs a column; without one it checks nothing "
                              f"and still passes snook-run validate"))
            else:
                named.append(col)
        if spec.get("needs_columns"):
            cols = rule.get("columns") or []
            if not cols:
                problems.append(RuleProblem(i, check, f"{check} needs at least one column"))
            named.extend(cols)
        if spec.get("needs_values") and not (rule.get("values") or []):
            problems.append(RuleProblem(
                i, check, "accepted_values with no values accepts everything"))
        if spec.get("needs_pattern") and not rule.get("pattern"):
            problems.append(RuleProblem(i, check, "matches_pattern needs a pattern"))
        if spec.get("needs_value") and rule.get("value") is None:
            problems.append(RuleProblem(i, check, f"{check} needs a value"))
        if spec.get("needs_bounds") and rule.get("min") is None and rule.get("max") is None:
            problems.append(RuleProblem(
                i, check, "accepted_range needs at least one of min or max"))

        if known_columns is not None:
            for col in named:
                if col not in known_columns:
                    problems.append(RuleProblem(
                        i, check, f"column {col!r} is not in the discovered schema"))

    return problems


def suggest(fields: list[dict], proposals: list[dict] | None = None) -> list[dict]:
    """Rules the schema and the classification obviously imply.

    Suggestions, not rules — nothing is added to a contract without someone
    choosing it, for the same reason classification proposals are not
    auto-accepted.

    Two sources:

    * The **source schema**. A column the database declares NOT NULL should stay
      not-null downstream; if it ever arrives empty, something upstream broke and
      the run should say so rather than load it.
    * The **classification**. A free-text column carrying occasional card numbers
      is what §6.2's Luhn scan exists for — the classifier already identified it
      and said "DLP rule, not tokenization", so the rule is one click away rather
      than something to remember.
    """
    out: list[dict] = []

    not_null = [f["name"] for f in fields if not f.get("nullable", True)]
    if not_null:
        out.append({
            "rule": {"check": "not_null", "columns": not_null, "on_fail": "fail"},
            "why": f"the source declares {len(not_null)} column(s) NOT NULL. If one "
                   f"arrives empty, something upstream broke and the run should say so.",
        })

    out.append({
        "rule": {"check": "row_count_min", "value": 1, "on_fail": "fail"},
        "why": "an empty extract is almost always a broken query or an outage, not a "
               "day with no data. Cheap to assert, and it catches a whole class of "
               "silent failure.",
    })

    for p in proposals or []:
        if p.get("free_text") and not p.get("name_entities"):
            out.append({
                "rule": {"check": "matches_pattern", "column": p["column"],
                         "pattern": r"^(?!.*\b\d{13,19}\b).*$", "on_fail": "warn"},
                "why": f"the classifier found {p.get('entity')} in "
                       f"{round(100 * p.get('hit_rate', 0))}% of sampled rows of "
                       f"{p['column']} — free text with card numbers pasted into it. "
                       f"This is what §6.2's DLP scan is for. Start at warn: on real "
                       f"data it will fire, and failing the run before anyone has seen "
                       f"how often is how a gate gets switched off.",
            })

    return out
