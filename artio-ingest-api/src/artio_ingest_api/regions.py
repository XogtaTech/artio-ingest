"""The jurisdictions a classification run covers, and what each one adds.

Region selection is a *user* decision, made in the UI, and it is the highest-
impact knob in the whole classifier. Presidio's default registry is US-only, so
a Canadian deployment that never chooses gets no CA_SIN — and the failure is
invisible, because a column that returns nothing looks exactly like a column
with nothing in it.

It cuts the other way too. Registering every available region maximises recall
and manufactures cross-jurisdiction collisions: AU_TFN fires on Canadian SINs,
because both are nine-digit checksummed identifiers and nothing in the value
distinguishes them. Measured at 10% of rows on the test bed.

So this is not a setting with a safe default. Whoever authors the contract knows
which jurisdictions the data actually spans; the tool does not, and should ask
rather than guess.

The catalogue is derived from Presidio at import time rather than transcribed,
so a Presidio upgrade that adds a region shows up in the UI without anyone
editing a list.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field

from presidio_analyzer import predefined_recognizers as pr

# Recognisers that are NLP engines or cloud services rather than pattern
# matchers. They are not per-region and must not appear in a region picker.
_NOT_REGIONAL = {
    "SpacyRecognizer", "StanzaRecognizer", "TransformersRecognizer",
    "GLiNERRecognizer", "HuggingFaceNerRecognizer", "MedicalNERRecognizer",
    "AzureAILanguageRecognizer", "AzureHealthDeidRecognizer",
    "AzureOpenAILangExtractRecognizer", "BasicLangExtractRecognizer",
    "LangExtractRecognizer",
}

_PREFIX = re.compile(r"^(Ca|Uk|Au|In|Us|De|Es|It|Fi|Kr|Ng|Ph|Pl|Se|Sg|Th|Tr|Za)([A-Z])")

REGION_NAMES = {
    "GLOBAL": "Global (always on)",
    "CA": "Canada", "US": "United States", "UK": "United Kingdom",
    "AU": "Australia", "IN": "India", "DE": "Germany", "ES": "Spain",
    "IT": "Italy", "FI": "Finland", "KR": "Korea", "NG": "Nigeria",
    "PH": "Philippines", "PL": "Poland", "SE": "Sweden", "SG": "Singapore",
    "TH": "Thailand", "TR": "Turkey", "ZA": "South Africa",
}

# Entity -> (class, mode). An entity absent from this map is detectable but not
# actionable: nothing maps it to a tokenization mode, so surfacing it would only
# fill a review screen with rows a human must dismiss.
#
# Every national identifier here is pii/fpe rather than pci/vault-token. Only
# payment card data descopes under PCI; a tax number is personal data whose
# protection is a custody argument, not a scope exit. See
# secure-ingestion-design.md §6.4.
# Entity -> (data class, default protection). A None protection means the
# entity is personal data but has no sensible default protection, so the column
# is proposed as classified-and-in-the-clear and the author decides.
#
# Names are the case that forced this distinction. Presidio detects PERSON
# perfectly well, and a person's name is PII on any reading — but almost nobody
# tokenizes it, because a warehouse full of encrypted names cannot be joined,
# searched, or supported. Previously such entities were simply absent from this
# map, which meant the detection was discarded at classifier.py's filter and the
# contract ended up saying nothing about the column at all. Silence read as
# "not personal data" when it meant "we had no box to put it in".
ENTITY_CLASS: dict[str, tuple[str, str | None]] = {
    "CREDIT_CARD": ("pci", "vault-token"),
    # Canada
    "CA_SIN": ("pii", "fpe"),
    # United States
    "US_SSN": ("pii", "fpe"), "US_ITIN": ("pii", "fpe"),
    "US_PASSPORT": ("pii", "fpe"), "US_BANK_NUMBER": ("pii", "fpe"),
    "US_DRIVER_LICENSE": ("pii", "fpe"), "ABA_ROUTING_NUMBER": ("pii", "fpe"),
    # United Kingdom
    "UK_NINO": ("pii", "fpe"), "UK_NHS": ("pii", "fpe"),
    "UK_PASSPORT": ("pii", "fpe"),
    # Australia
    "AU_TFN": ("pii", "fpe"), "AU_MEDICARE": ("pii", "fpe"),
    "AU_ABN": ("pii", "fpe"), "AU_ACN": ("pii", "fpe"),
    # India
    "IN_AADHAAR": ("pii", "fpe"), "IN_PAN": ("pii", "fpe"),
    "IN_PASSPORT": ("pii", "fpe"), "IN_VOTER": ("pii", "fpe"),
    # Europe
    "DE_ID_CARD": ("pii", "fpe"), "DE_TAX_ID": ("pii", "fpe"),
    "DE_SOCIAL_SECURITY": ("pii", "fpe"), "DE_PASSPORT": ("pii", "fpe"),
    "ES_NIF": ("pii", "fpe"), "ES_NIE": ("pii", "fpe"),
    "ES_PASSPORT": ("pii", "fpe"),
    "IT_FISCAL_CODE": ("pii", "fpe"), "IT_IDENTITY_CARD": ("pii", "fpe"),
    "IT_PASSPORT": ("pii", "fpe"), "IT_DRIVER_LICENSE": ("pii", "fpe"),
    "FI_PERSONAL_IDENTITY_CODE": ("pii", "fpe"),
    "PL_PESEL": ("pii", "fpe"),
    "SE_PERSONNUMMER": ("pii", "fpe"),
    # Asia-Pacific, Africa
    "KR_RRN": ("pii", "fpe"), "SG_NRIC_FIN": ("pii", "fpe"),
    "TH_TNIN": ("pii", "fpe"), "TR_NATIONAL_ID": ("pii", "fpe"),
    "ZA_ID_NUMBER": ("pii", "fpe"), "NG_NIN": ("pii", "fpe"),
    "PH_TIN": ("pii", "fpe"), "PH_UMID": ("pii", "fpe"),
    # Global, always available
    "EMAIL_ADDRESS": ("pii", "fpe"), "PHONE_NUMBER": ("pii", "fpe"),
    "IBAN_CODE": ("pii", "fpe"), "MEDICAL_LICENSE": ("pii", "fpe"),

    # Personal data with no default protection. Detected and reported so the
    # contract records where personal data lives; left unprotected by default
    # because tokenizing them breaks the ordinary use of the table, and a
    # default nobody would accept is a default that trains people to ignore
    # proposals.
    "PERSON": ("pii", None),
    "LOCATION": ("pii", None),
    # Nationality, religious or political affiliation — a special category
    # under GDPR Article 9, so worth flagging even though nothing is done to it.
    "NRP": ("pii", None),

    # Deliberately absent: DATE_TIME. A date of birth is personal data, but the
    # recognizer matches every timestamp column in the warehouse, and a
    # classifier that flags updated_ts on every table teaches people to dismiss
    # it. The classifier keeps a DATE_TIME match only under a birth-like column
    # name, and proposes it as DATE_OF_BIRTH below.

    # Labels the column-name dictionary proposes (classifier.NAME_RULES). No
    # Presidio recogniser emits these; they say what a *name* indicates, where
    # the value entities above say what a value looks like.
    "DATE_OF_BIRTH": ("pii", "fpe"),
    "NATIONAL_ID": ("pii", "fpe"),      # ssn, sin, nino... named, any region
    "PERSONAL_ID": ("pii", "fpe"),      # mrn, member, subscriber, policy numbers
    "BANK_ACCOUNT": ("pii", "fpe"),
    # Health information is a special category (GDPR Art. 9) and PHI under
    # HIPAA, but there is no default protection that leaves a diagnosis or a
    # complaint usable, so it is proposed classified and in the clear.
    "HEALTH_DATA": ("pii", None),
    "FREE_TEXT": ("pii", None),         # notes, comments, remarks
}


@dataclass
class Region:
    code: str
    name: str
    recognizers: list[str] = field(default_factory=list)
    entities: list[str] = field(default_factory=list)

    @property
    def actionable_entities(self) -> list[str]:
        """Entities that map to a tokenization mode.

        A region whose entities are all unmapped can still be selected, and will
        detect nothing this platform acts on. The UI shows the count so that is
        visible before the run rather than puzzling after it.
        """
        return [e for e in self.entities if e in ENTITY_CLASS]


def catalogue() -> dict[str, Region]:
    """Every selectable region, derived from the installed Presidio."""
    out: dict[str, Region] = {}
    for name in sorted(n for n in dir(pr) if n.endswith("Recognizer")):
        if name in _NOT_REGIONAL:
            continue
        cls = getattr(pr, name)
        try:
            entities = list(getattr(cls(), "supported_entities", []) or [])
        except Exception:
            continue  # a recogniser needing config it has not been given
        m = _PREFIX.match(name)
        code = m.group(1).upper() if m else "GLOBAL"
        region = out.setdefault(code, Region(code=code, name=REGION_NAMES.get(code, code)))
        region.recognizers.append(name)
        for e in entities:
            if e not in region.entities:
                region.entities.append(e)
    return out


def recognizers_for(codes: list[str]) -> list[str]:
    """Recogniser class names for the selected regions.

    GLOBAL is always included: credit cards, email, phone and IBAN are not
    jurisdictional, and a run that omitted them because nobody ticked a box
    would miss the one entity the whole platform exists for.
    """
    cat = catalogue()
    wanted = {"GLOBAL", *(c.upper() for c in codes)}
    names: list[str] = []
    for code in sorted(wanted):
        if code in cat:
            names.extend(cat[code].recognizers)
    return names
