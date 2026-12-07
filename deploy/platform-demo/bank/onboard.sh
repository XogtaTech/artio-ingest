#!/bin/sh
# The bank set: a retail bank's debit business, 16 tables (customers,
# accounts, debit cards and their transactions, ATM withdrawals, direct debits
# and mandates, disputes, fraud alerts, fees, statements), onboarded the way
# the EHR set is: each database's schema through the Onboard schema page,
# confirmed, registered in Artio Orchestra and run by it, once in full and
# then incrementally after a day of changes. The schema is
# deploy/scale/bank_schema.py; the procedure is ehr/onboard.sh's.
#
#   ./bank/onboard.sh <kind>...     sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb
#   ./bank/onboard.sh all
#
# Card numbers go to Artio Custody for a token; account, identity and contact
# numbers are enciphered with format-preserving encryption; names are
# classified and carried in the clear. Evidence lands in evidence/onboard-bank/.
ARTIO_DATASET=bank exec "$(dirname "$0")/../ehr/onboard.sh" "$@"
