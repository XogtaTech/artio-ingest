"""Held-out evaluation set 2: deliberately varied naming.

HELD OUT, under the same protocol as heldout_mainframe.py: written, labelled
and committed before the classifier's column-name dictionary, and not tuned on
afterwards.

The point is naming the dictionary's author did not choose: camelCase and
PascalCase, the abbreviations a different team would use, a column whose name
says nothing about what it holds (`contact`), and schemas in French, Spanish
and German. A name dictionary written in English will miss the last three by
name; whether the values catch them is exactly what this set measures.

Labelling policy: as heldout_mainframe.py. In addition an IP address is
personal data (GDPR recital 30), and so is a login handle.
"""

from __future__ import annotations

import random
import zlib

import synth as Y

NAME = "varied"
PII_NONE = ("pii", "none")
PII_FPE = ("pii", "fpe")
PCI = ("pci", "vault-token")

TABLES: dict[str, list[tuple[str, tuple | None]]] = {
    "crm_contact": [  # camelCase
        ("contactId", None), ("givenName", PII_NONE), ("familyName", PII_NONE),
        ("birthDate", PII_FPE), ("emailAddr", PII_FPE), ("mobileNo", PII_FPE),
        ("streetAddress", PII_NONE), ("postCode", None), ("countryIso", None),
        ("createdAt", None), ("leadScore", None), ("lifecycleStage", None),
    ],
    "HrEmployee": [  # PascalCase, abbreviated, UK
        ("EmployeeKey", None), ("EmpFirstNm", PII_NONE), ("EmpLastNm", PII_NONE),
        ("DtOfBirth", PII_FPE), ("NatInsNo", PII_FPE), ("HomeTel", PII_FPE),
        ("PersonalEmail", PII_FPE), ("BankAcct", PII_FPE), ("SortCode", None),
        ("AnnualSalary", PII_NONE), ("DeptCode", None), ("HireDate", None),
        ("ManagerKey", None),
    ],
    "fr_client": [  # French
        ("id_client", None), ("nom", PII_NONE), ("prenom", PII_NONE),
        ("date_naissance", PII_FPE), ("num_secu", PII_FPE), ("telephone", PII_FPE),
        ("courriel", PII_FPE), ("adresse", PII_NONE), ("code_postal", None),
        ("iban", PII_FPE), ("date_creation", None), ("segment", None),
    ],
    "es_paciente": [  # Spanish, clinical
        ("id_paciente", None), ("nombre", PII_NONE), ("apellidos", PII_NONE),
        ("fecha_nacimiento", PII_FPE), ("dni", PII_FPE), ("telefono_movil", PII_FPE),
        ("correo_electronico", PII_FPE), ("direccion", PII_NONE),
        ("motivo_consulta", PII_NONE), ("alergias", PII_NONE),
        ("diagnostico", PII_NONE), ("fecha_alta", None), ("centro", None),
    ],
    "de_kunde": [  # German
        ("kunden_nr", PII_FPE), ("vorname", PII_NONE), ("nachname", PII_NONE),
        ("geburtsdatum", PII_FPE), ("strasse", PII_NONE), ("plz", None),
        ("ort", None), ("telefon", PII_FPE), ("email", PII_FPE),
        ("steuer_id", PII_FPE), ("kontonummer", PII_FPE), ("erstellt_am", None),
    ],
    "web_user": [  # names that do not say what they hold
        ("user_uuid", None), ("login_handle", PII_NONE), ("display_name", PII_NONE),
        ("contact", PII_FPE), ("last_ip", PII_NONE), ("signup_ts", None),
        ("referrer_url", None), ("bio", PII_NONE), ("plan_tier", None),
        ("card_last4", None),
    ],
    "ClaimsIntake": [  # insurer, mixed conventions
        ("ClaimNo", None), ("PolicyHolder", PII_NONE), ("PolicyNum", PII_FPE),
        ("InsuredDOB", PII_FPE), ("IncidentDesc", PII_NONE), ("ClaimAmt", None),
        ("AdjusterName", PII_NONE), ("Status", None), ("LossDate", None),
    ],
    "device_telemetry": [  # nothing personal: a precision check
        ("deviceId", None), ("firmwareVer", None), ("tempC", None),
        ("readingTs", None), ("siteCode", None), ("errorCount", None),
        ("batteryPct", None), ("lastError", None),
    ],
}

SEGMENTS = ["PARTICULIER", "PRO", "PREMIUM"]
STAGES = ["lead", "mql", "sql", "customer", "churned"]
MOTIVOS = ["Dolor lumbar desde hace una semana", "Revision de tension arterial",
           "Fiebre y tos persistente", "Control de diabetes tipo 2",
           "Cefalea recurrente", "Dolor abdominal tras comidas"]
ALERGIAS = ["Penicilina", "Ninguna conocida", "Polen", "Frutos secos", "Latex",
            "Ibuprofeno"]
DIAGNOSTICOS = ["Hipertension esencial", "Lumbalgia mecanica", "Bronquitis aguda",
                "Diabetes mellitus tipo 2", "Migrana sin aura", "Gastritis cronica"]
CENTROS = ["CS Centro", "CS Norte", "Hospital General", "CS Sur"]
INCIDENTS = [
    "Rear-ended at a junction, other driver {N} admitted fault",
    "Water leak from upstairs flat; neighbour {N} on {P}",
    "Phone stolen from car on {D}",
    "Slipped on wet floor in store, witness {N}",
    "Hail damage to roof and gutters",
    "Windscreen cracked by stone on motorway",
]
BIOS = [
    "Coffee, cycling and open source.", "Hi, I'm {F}. Product designer in {C}.",
    "Runner. Reader. Occasional baker.", "{F} {L} - photographer, reach me at {E}",
    "Building things on weekends.", "Teacher and parent of two.",
]
ERRORS = ["", "", "E12 sensor timeout", "E40 low battery", "W02 clock drift"]


def value(table: str, col: str, i: int, rnd: random.Random) -> str:
    c = col
    if c in ("contactId", "EmployeeKey", "id_client", "id_paciente", "user_uuid",
             "ClaimNo", "deviceId", "ManagerKey"):
        if c == "user_uuid":
            return f"{rnd.getrandbits(128):032x}"
        if c == "deviceId":
            return f"dev-{rnd.randrange(10**5, 10**6)}"
        return str(100001 + i if c != "ManagerKey" else rnd.randrange(100001, 100500))
    # names
    if c in ("givenName", "EmpFirstNm", "prenom", "nombre", "vorname"):
        return Y.first(rnd)
    if c in ("familyName", "EmpLastNm", "nom", "nachname"):
        return Y.last(rnd)
    if c == "apellidos":
        return f"{Y.last(rnd)} {Y.last(rnd)}"
    if c in ("display_name", "PolicyHolder", "AdjusterName"):
        return Y.full_name(rnd)
    if c == "login_handle":
        return f"{Y.first(rnd).lower()}{rnd.choice(['_', '.', ''])}{rnd.randrange(1, 999)}"
    # birth dates, in local formats
    if c == "birthDate":
        return Y.date(rnd, 1940, 2006, "iso")
    if c == "DtOfBirth":
        return Y.date(rnd, 1960, 2004, "dmy")
    if c in ("date_naissance", "fecha_nacimiento"):
        return Y.date(rnd, 1935, 2010, "dmy")
    if c == "geburtsdatum":
        return Y.date(rnd, 1935, 2005, "dmy.")
    if c == "InsuredDOB":
        return Y.date(rnd, 1940, 2005, "mdy")
    # contact
    if c in ("emailAddr", "PersonalEmail", "contact"):
        return Y.email(rnd, i, rnd.choice(["example.org", "example.net", "mail.example"]))
    if c in ("courriel", "correo_electronico", "email"):
        return Y.email(rnd, i, {"courriel": "exemple.fr", "email": "beispiel.de"}.get(c, "ejemplo.es"))
    if c == "mobileNo":
        return Y.us_phone(rnd)
    if c == "HomeTel":
        return Y.uk_phone(rnd)
    if c == "telephone":
        return Y.fr_phone(rnd)
    if c == "telefono_movil":
        return Y.es_phone(rnd)
    if c == "telefon":
        return Y.de_phone(rnd)
    # addresses
    if c == "streetAddress":
        return Y.street(rnd)
    if c == "adresse":
        return f"{rnd.randrange(1, 120)} rue {rnd.choice(['de la Paix', 'Victor Hugo', 'des Lilas', 'Pasteur'])}"
    if c == "direccion":
        return f"Calle {rnd.choice(['Mayor', 'del Sol', 'Alcala', 'Real'])} {rnd.randrange(1, 200)}"
    if c == "strasse":
        return f"{rnd.choice(['Hauptstrasse', 'Bahnhofstrasse', 'Gartenweg', 'Lindenallee'])} {rnd.randrange(1, 150)}"
    if c in ("postCode", "code_postal", "plz"):
        return f"{rnd.randrange(10000, 99999)}"
    if c == "ort":
        return rnd.choice(["Berlin", "Hamburg", "Koeln", "Leipzig"])
    if c == "countryIso":
        return rnd.choice(["US", "CA", "GB", "FR"])
    # national and financial identifiers
    if c == "NatInsNo":
        return Y.nino(rnd)
    if c == "num_secu":
        return Y.nir(rnd)
    if c == "dni":
        return Y.dni(rnd)
    if c == "steuer_id":
        return Y.de_tax_id(rnd)
    if c == "iban":
        return Y.iban_fr(rnd)
    if c in ("BankAcct",):
        return f"{rnd.randrange(10**7, 10**8)}"
    if c == "kontonummer":
        return str(rnd.randrange(10**9, 10**10))
    if c == "SortCode":
        return f"{rnd.randrange(10, 99)}-{rnd.randrange(10, 99)}-{rnd.randrange(10, 99)}"
    if c == "kunden_nr":
        return f"K{rnd.randrange(10**6, 10**7)}"
    if c == "PolicyNum":
        return f"POL-{rnd.randrange(10**6, 10**7)}"
    if c == "card_last4":
        return f"{rnd.randrange(0, 10000):04d}"
    if c == "last_ip":
        return Y.ipv4(rnd)
    # clinical and free text
    if c == "motivo_consulta":
        return rnd.choice(MOTIVOS)
    if c == "alergias":
        return rnd.choice(ALERGIAS)
    if c == "diagnostico":
        return rnd.choice(DIAGNOSTICOS)
    if c == "IncidentDesc":
        return (rnd.choice(INCIDENTS).replace("{N}", Y.full_name(rnd))
                .replace("{P}", Y.uk_phone(rnd)).replace("{D}", Y.date(rnd, 2025, 2027, "dmy")))
    if c == "bio":
        return (rnd.choice(BIOS).replace("{F}", Y.first(rnd)).replace("{L}", Y.last(rnd))
                .replace("{C}", Y.city(rnd)).replace("{E}", Y.email(rnd, i)))
    # money, dates, codes
    if c == "AnnualSalary":
        return f"{rnd.randrange(24000, 160000)}"
    if c == "ClaimAmt":
        return f"{rnd.uniform(100, 25000):.2f}"
    if c in ("HireDate", "date_creation", "fecha_alta", "erstellt_am", "LossDate"):
        return Y.date(rnd, 2010, 2027, "iso" if c in ("HireDate", "LossDate") else "dmy")
    if c in ("createdAt", "signup_ts", "readingTs"):
        return Y.timestamp(rnd)
    if c == "leadScore":
        return str(rnd.randrange(0, 100))
    if c == "lifecycleStage":
        return rnd.choice(STAGES)
    if c == "DeptCode":
        return rnd.choice(["FIN", "OPS", "ENG", "HR", "MKT"])
    if c == "segment":
        return rnd.choice(SEGMENTS)
    if c == "centro":
        return rnd.choice(CENTROS)
    if c == "referrer_url":
        return rnd.choice(["https://search.example/", "https://news.example/a/1", ""])
    if c == "plan_tier":
        return rnd.choice(["free", "pro", "team"])
    if c == "Status":
        return rnd.choice(["OPEN", "SETTLED", "DECLINED"])
    if c == "firmwareVer":
        return f"{rnd.randrange(1, 4)}.{rnd.randrange(0, 20)}.{rnd.randrange(0, 9)}"
    if c == "tempC":
        return f"{rnd.uniform(-10, 45):.1f}"
    if c == "siteCode":
        return f"S{rnd.randrange(100, 999)}"
    if c == "errorCount":
        return str(rnd.randrange(0, 20))
    if c == "batteryPct":
        return str(rnd.randrange(0, 101))
    if c == "lastError":
        return rnd.choice(ERRORS)
    raise KeyError(f"{table}.{col}: no generator")


def rows(table: str, n: int, seed: int = 9157) -> list[dict]:
    rnd = random.Random(seed + zlib.crc32(table.encode()) % 10000)
    return [{c: value(table, c, i, rnd) for c, _ in TABLES[table]} for i in range(n)]


def declared(table: str) -> dict[str, tuple]:
    return {c.upper(): lab for c, lab in TABLES[table] if lab}
