OPTIONS (DIRECT=TRUE, ERRORS=0)
UNRECOVERABLE
LOAD DATA
CHARACTERSET UTF8
APPEND INTO TABLE customer_profile
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
TRAILING NULLCOLS
(
  customer_id, cust_type, title, first_name, middle_name, last_name, suffix, gender,
  dob DATE "YYYY-MM-DD", ssn, nationality, marital_status, email, phone_mobile, phone_home, phone_work,
  addr_line1, addr_line2, city, state_cd, postal_cd, country_cd, residence_since DATE "YYYY-MM-DD",
  employer, occupation, income_band, employment_status, id_doc_type, id_doc_number, id_doc_expiry DATE "YYYY-MM-DD",
  id_issuing_country, kyc_status, kyc_reviewed_on DATE "YYYY-MM-DD", kyc_risk_rating, pep_flag, sanctions_flag,
  aml_risk_score, source_of_funds, branch_code, relationship_mgr_id, onboarded_on DATE "YYYY-MM-DD",
  channel, segment, credit_score, preferred_lang, consent_marketing,
  last_login_ts TIMESTAMP "YYYY-MM-DD HH24:MI:SS", status,
  updated_ts TIMESTAMP "YYYY-MM-DD HH24:MI:SS", created_ts TIMESTAMP "YYYY-MM-DD HH24:MI:SS"
)
